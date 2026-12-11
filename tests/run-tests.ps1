<#
.SYNOPSIS
  Pruebas locales de los scripts de PowerShell (sin Pester, compatibles con PS 5.1 y 7).

  Verifica:
    1. Que todos los .ps1 se puedan parsear y tengan BOM (PS 5.1 lo necesita para los acentos).
    2. Que el diagnóstico genere JSON válido aunque Node.js no esté en el PATH.
    3. Que el diagnóstico funcione sin Internet (destino inexistente) y con -SinRed.
    4. Que un fallo en una comprobación no corte el resto (Get-Seguro).
    5. Que ningún secreto de variables de entorno aparezca en los reportes.
    6. Que test-postgres.ps1 termine bien contra un puerto cerrado.
    7. Que el diagnóstico QlikView lea QVD/scripts y oculte las contraseñas del lineage.

  Uso:  powershell -ExecutionPolicy Bypass -File tests\run-tests.ps1
#>
$ErrorActionPreference = 'Stop'
$raiz = Split-Path $PSScriptRoot -Parent
$psExe = (Get-Process -Id $PID).Path
$fallas = 0
$tmp = Join-Path ([IO.Path]::GetTempPath()) ("fdb-test-" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory $tmp | Out-Null

function Assert {
    param([bool]$Condicion, [string]$Nombre, [string]$Detalle = '')
    if ($Condicion) { Write-Host "  [OK]    $Nombre" -ForegroundColor Green }
    else { Write-Host "  [FALLA] $Nombre $Detalle" -ForegroundColor Red; $script:fallas++ }
}

function Invoke-Script {
    param([string]$Script, [string[]]$Argumentos, [hashtable]$Entorno = @{})
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $psExe
    $psi.Arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $Script + '" ' + ($Argumentos -join ' ')
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    foreach ($k in $Entorno.Keys) { $psi.EnvironmentVariables[$k] = $Entorno[$k] }
    $p = [System.Diagnostics.Process]::Start($psi)
    $o = $p.StandardOutput.ReadToEndAsync(); $e = $p.StandardError.ReadToEndAsync()
    if (-not $p.WaitForExit(600000)) { $p.Kill(); throw "Timeout ejecutando $Script" }
    return [pscustomobject]@{ codigo = $p.ExitCode; salida = $o.Result + $e.Result }
}

function Get-UltimoJson { param([string]$Carpeta, [string]$Patron) Get-ChildItem $Carpeta -Filter $Patron | Sort-Object LastWriteTime -Descending | Select-Object -First 1 }

Write-Host "`n== 1. Sintaxis y codificación ==" -ForegroundColor Cyan
foreach ($f in Get-ChildItem $raiz -Recurse -Filter *.ps1 | Where-Object { $_.FullName -notmatch 'node_modules' }) {
    $tokens = $null; $errores = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$tokens, [ref]$errores)
    Assert ($errores.Count -eq 0) "parsea $($f.Name)" (($errores | ForEach-Object { "$($_.Extent.StartLineNumber): $($_.Message)" }) -join '; ')
    $b = [IO.File]::ReadAllBytes($f.FullName)
    Assert ($b.Length -ge 3 -and $b[0] -eq 0xEF -and $b[1] -eq 0xBB -and $b[2] -eq 0xBF) "BOM UTF-8 en $($f.Name)"
}

Write-Host "`n== 2. Diagnóstico sin Node en el PATH, sin Internet y con secretos en el entorno ==" -ForegroundColor Cyan
$secreto = 'Sup3rSecreto' + (Get-Random)
$sinNode = @{
    PATH        = $(if ($env:SystemRoot) { "$env:SystemRoot\System32;$env:SystemRoot;$env:SystemRoot\System32\WindowsPowerShell\v1.0" } else { '/usr/bin:/bin' })
    HTTPS_PROXY = "http://usuario:${secreto}@proxy.invalid:8080"
    PGPASSWORD  = $secreto
}
$salida1 = Join-Path $tmp 'r1'
$r = Invoke-Script (Join-Path $raiz 'diagnostic\diagnostico.ps1') @('-Salida', "`"$salida1`"", '-Destinos', 'no-existe.invalid', '-TimeoutMs', '1500') $sinNode
Assert ($r.codigo -eq 0) 'el diagnóstico termina con código 0' $r.salida
$json = Get-UltimoJson $salida1 'diagnostico-*.json'
Assert ([bool]$json) 'genera el JSON'
if ($json) {
    $texto = [IO.File]::ReadAllText($json.FullName)
    $obj = $null
    try { $obj = $texto | ConvertFrom-Json } catch { }
    Assert ([bool]$obj) 'el JSON es válido'
    Assert ($obj.estadoGeneral -in 'OK', 'WARNING', 'ERROR', 'UNKNOWN') "estadoGeneral válido ($($obj.estadoGeneral))"
    $node = $obj.herramientas | Where-Object { $_.nombre -eq 'Node.js' }
    Assert ($node -and -not $node.enPath) 'Node.js no aparece en el PATH'
    $dest = $obj.internet.destinos | Select-Object -First 1
    Assert ($dest.estado -eq 'ERROR' -and $dest.dns -ne 'OK') 'un destino sin DNS queda como ERROR sin cortar el proceso'
    Assert ($texto -notmatch [regex]::Escape($secreto)) 'el secreto no aparece en el JSON'
    $txt = Get-UltimoJson $salida1 'resumen-*.txt'
    Assert ([bool]$txt) 'genera el resumen .txt'
    if ($txt) { Assert ((Get-Content $txt.FullName -Raw) -notmatch [regex]::Escape($secreto)) 'el secreto no aparece en el resumen' }
    Assert ($r.salida -notmatch [regex]::Escape($secreto)) 'el secreto no aparece en la consola'
}

Write-Host "`n== 3. Diagnóstico con -SinRed ==" -ForegroundColor Cyan
$salida2 = Join-Path $tmp 'r2'
$r = Invoke-Script (Join-Path $raiz 'diagnostic\diagnostico.ps1') @('-Salida', "`"$salida2`"", '-SinRed')
Assert ($r.codigo -eq 0) 'termina con código 0'
$json = Get-UltimoJson $salida2 'diagnostico-*.json'
if ($json) {
    $obj = [IO.File]::ReadAllText($json.FullName) | ConvertFrom-Json
    Assert ($obj.sinRed -eq $true -and @($obj.internet.destinos).Count -eq 0) 'no hace pruebas de Internet'
} else { Assert $false 'genera el JSON' }

Write-Host "`n== 4. Un fallo aislado no corta el diagnóstico ==" -ForegroundColor Cyan
# Se cargan solo las funciones del script (sin ejecutar el programa principal).
$ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $raiz 'diagnostic\diagnostico.ps1'), [ref]$null, [ref]$null)
$funciones = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $false)
foreach ($fn in $funciones) { . ([scriptblock]::Create($fn.Extent.Text)) }
$script:ErroresInternos = New-Object System.Collections.ArrayList
$v = Get-Seguro { Get-Service -Name 'ServicioQueNoExiste_FDB' } -PorDefecto 'sigue' -Que 'servicio inexistente'
Assert ($v -eq 'sigue') 'Get-Seguro devuelve el valor por defecto ante un servicio inexistente'
Assert ($script:ErroresInternos.Count -eq 1) 'y registra el error interno'
Assert ((Protect-Texto 'Server=x;Pwd=abc123;') -notmatch 'abc123') 'Protect-Texto oculta Pwd='
Assert ((Protect-Texto 'http://u:clave@proxy:80') -notmatch 'clave') 'Protect-Texto oculta credenciales de URL'

Write-Host "`n== 5. test-postgres.ps1 contra un puerto cerrado ==" -ForegroundColor Cyan
$salida3 = Join-Path $tmp 'r3'
$r = Invoke-Script (Join-Path $raiz 'diagnostic\test-postgres.ps1') @('-Servidor', '127.0.0.1', '-Puerto', '1', '-SoloRed', '-TimeoutMs', '1500', '-Salida', "`"$salida3`"")
Assert ($r.codigo -eq 1) 'devuelve código 1 (ERROR) sin colgarse' $r.salida
$json = Get-UltimoJson $salida3 'test-postgres-*.json'
Assert ([bool]$json -and ([IO.File]::ReadAllText($json.FullName) | ConvertFrom-Json).estadoGeneral -eq 'ERROR') 'guarda el resultado con estado ERROR'

Write-Host "`n== 6. Diagnóstico QlikView con un QVD y un script de prueba ==" -ForegroundColor Cyan
$docs = Join-Path $tmp 'qlik'
New-Item -ItemType Directory $docs | Out-Null
$claveQv = 'ClaveQlik' + (Get-Random)
$cabecera = @"
<?xml version="1.0" encoding="UTF-8" standalone="yes" ?>
<QvdTableHeader>
  <QvBuildNo>50689</QvBuildNo>
  <CreatorDoc>C:\Tableros\Ventas.qvw</CreatorDoc>
  <CreateUtcTime>2026-12-10 06:00:00</CreateUtcTime>
  <TableName>Ventas</TableName>
  <Fields>
    <QvdFieldHeader><FieldName>id</FieldName></QvdFieldHeader>
    <QvdFieldHeader><FieldName>total</FieldName></QvdFieldHeader>
  </Fields>
  <NoOfRecords>1234</NoOfRecords>
  <Lineage>
    <LineageInfo>
      <Discriminator>ODBC CONNECT32 TO [PG_ERP;SERVER=10.0.0.5;PORT=5432;DATABASE=erp;PWD=$claveQv] (XUserId is abcDEF, XPassword is $claveQv)</Discriminator>
      <Statement>SQL SELECT id, total FROM public.ventas</Statement>
    </LineageInfo>
  </Lineage>
</QvdTableHeader>
"@
$bytes = [Text.Encoding]::UTF8.GetBytes($cabecera) + [byte[]](0, 1, 2, 3, 255, 254)
[IO.File]::WriteAllBytes((Join-Path $docs 'Ventas.qvd'), $bytes)
[IO.File]::WriteAllText((Join-Path $docs 'carga.qvs'), "ODBC CONNECT TO [PG_ERP] (XUserId is a, XPassword is $claveQv);`r`nVentas: SQL SELECT * FROM public.ventas;`r`nSTORE Ventas INTO [Ventas.qvd] (qvd);")
$salida4 = Join-Path $tmp 'r4'
$r = Invoke-Script (Join-Path $raiz 'diagnostic\diagnostico-qlikview.ps1') @('-Carpetas', "`"$docs`"", '-SoloCarpetas', '-SinRed', '-TimeoutMs', '1500', '-Salida', "`"$salida4`"")
Assert ($r.codigo -eq 0) 'el diagnóstico QlikView termina con código 0' $r.salida
$json = Get-UltimoJson $salida4 'diagnostico-qlikview-*.json'
Assert ([bool]$json) 'genera el JSON'
if ($json) {
    $texto = [IO.File]::ReadAllText($json.FullName)
    $obj = $null
    try { $obj = $texto | ConvertFrom-Json } catch { }
    Assert ([bool]$obj) 'el JSON es válido'
    $q = @($obj.analisis.qvd)[0]
    Assert ($q.tabla -eq 'Ventas' -and $q.registros -eq 1234) 'lee la cabecera del QVD'
    Assert (@($obj.analisis.origenes | Where-Object { $_.conexion.servidor -eq '10.0.0.5' -and $_.conexion.base -eq 'erp' }).Count -eq 1) 'detecta servidor y base de origen'
    Assert (@($obj.analisis.scripts)[0].tablasSql -contains 'public.ventas') 'lee las tablas del script .qvs'
    Assert ($texto -notmatch [regex]::Escape($claveQv)) 'la contraseña del lineage no aparece en el JSON'
    $txt = Get-UltimoJson $salida4 'resumen-qlikview-*.txt'
    Assert ($txt -and (Get-Content $txt.FullName -Raw) -notmatch [regex]::Escape($claveQv)) 'ni en el resumen'
    Assert ($r.salida -notmatch [regex]::Escape($claveQv)) 'ni en la consola'
}

Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
Write-Host ''
if ($fallas) { Write-Host "$fallas prueba(s) fallaron" -ForegroundColor Red; exit 1 }
Write-Host 'Todas las pruebas pasaron' -ForegroundColor Green
exit 0
