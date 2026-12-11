<#
.SYNOPSIS
  Forja Data Bridge - Extrae y analiza los scripts de carga de QlikView (SOLO LECTURA).

.DESCRIPTION
  Responde: ¿de dónde saca QlikView los datos y cómo llevamos esos mismos datos a Firebase?

  1. Script de carga de cada .qvw: lo obtiene por automatización (COM) de QlikView
     sobre una COPIA temporal del documento. El original nunca se abre ni se guarda.
     No recarga datos: solo abre la copia, lee el script y la cierra.
     Alternativa sin abrir QlikView: -Scripts <archivo.qvs> con el script copiado a mano (Ctrl+E).
  2. Analiza el script: conexiones (ODBC/OLE DB), consultas SQL, archivos que lee (FROM),
     BINARY, DIRECTORY, STORE y tablas que arma.
  3. Comprueba cada origen: si los archivos existen y cuándo se actualizaron, y si los
     servidores de base de datos responden desde esta PC.
  4. Lista los proveedores OLE DB instalados (32 y 64 bits).
  5. Hace un inventario de archivos de datos (.dbf, .csv, .txt, .xls, .mdb, .qvd...) en las
     unidades de red y en las carpetas que usa QlikView, agrupado por carpeta.
  6. Propone cómo replicar esos datos en Firebase.

  Las contraseñas (PWD=, Password=, XPassword is ...) se ocultan en todo lo que se guarda.
  Requisito para el paso 1: QlikView CERRADO (el script avisa y espera).

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\extraer-qlikview.ps1
.EXAMPLE
  .\extraer-qlikview.ps1 -Documentos 'Z:\Qlikview\Pablo\AnalisisVentasFinal.qvw'
.EXAMPLE
  .\extraer-qlikview.ps1 -Scripts 'C:\Temp\script-ventas.qvs' -SinCom      # script copiado a mano
#>
[CmdletBinding()]
param(
    # .qvw a analizar. Por defecto: se buscan en unidades de red y en Documentos/Escritorio.
    [string[]]$Documentos = @(),
    # Scripts de carga en texto (copiados con Ctrl+E) para analizar sin abrir QlikView
    [string[]]$Scripts = @(),
    # No abrir QlikView (solo analizar -Scripts e inventario)
    [switch]$SinCom,
    # No recorrer discos buscando archivos de datos
    [switch]$SinInventario,
    # Carpetas extra para el inventario de archivos de datos
    [string[]]$Carpetas = @(),
    [int]$MaxDocumentos = 10,
    # Segundos máximos por documento (si QlikView muestra un diálogo, se corta)
    [int]$TimeoutDocumento = 180,
    [int]$TiempoBusqueda = 90,
    [int]$TimeoutMs = 4000,
    [string]$Salida,
    [switch]$AbrirCarpeta
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Off
$script:Version = '0.2.0'
$script:Inicio = Get-Date
$script:Hallazgos = New-Object System.Collections.ArrayList
$script:ErroresInternos = New-Object System.Collections.ArrayList
$script:ExtDatos = '\.(qvd|qvx|csv|txt|dbf|xls|xlsx|xlsm|mdb|accdb|db|dat|prn|tab|xml)$'

# ============================================================================
# Utilidades
# ============================================================================

function Write-Estado {
    param([string]$Estado, [string]$Texto)
    $color = switch ($Estado) { 'OK' { 'Green' } 'WARNING' { 'Yellow' } 'ERROR' { 'Red' } 'INFO' { 'Gray' } default { 'DarkYellow' } }
    Write-Host ('  [{0,-7}] {1}' -f $Estado, $Texto) -ForegroundColor $color
}

function Add-Hallazgo {
    param([string]$Area, [string]$Estado, [string]$Mensaje, [string]$Recomendacion = '')
    [void]$script:Hallazgos.Add([ordered]@{ area = $Area; estado = $Estado; mensaje = $Mensaje; recomendacion = $Recomendacion })
    Write-Estado $Estado $Mensaje
}

function Get-Seguro {
    param([scriptblock]$Bloque, $PorDefecto = $null, [string]$Que = '')
    try { & $Bloque }
    catch {
        [void]$script:ErroresInternos.Add([ordered]@{ comprobacion = $Que; error = (Protect-Texto $_.Exception.Message) })
        $PorDefecto
    }
}

function Invoke-Seccion {
    param([string]$Nombre, [scriptblock]$Bloque)
    Write-Host ''
    Write-Host ("== $Nombre ==") -ForegroundColor Cyan
    try { & $Bloque }
    catch {
        Add-Hallazgo $Nombre 'UNKNOWN' ("No se pudo completar la sección: " + (Protect-Texto $_.Exception.Message))
        $null
    }
}

function Protect-Texto {
    param([string]$Texto)
    if ([string]::IsNullOrEmpty($Texto)) { return $Texto }
    $t = $Texto -replace '(?i)(XPassword\s+is\s+)[^,\)\];\r\n]+', '$1***'
    $t = $t -replace '(?i)((password|passwd|pwd|secret|token)\s*=\s*)("[^"]*"|[^;,\)\]"\s]+)', '$1***'
    $t = $t -replace '(//)[^/\s:@]+:[^@\s/]+@', '$1***:***@'
    return $t
}

function Get-DestinoConexion {
    param([string]$Texto)
    if (-not $Texto) { return $null }
    $d = [ordered]@{ tipo = $null; dsn = $null; servidor = $null; puerto = $null; base = $null; usuario = $null; driver = $null }
    if ($Texto -match '(?i)\b(ODBC|OLEDB|CUSTOM)\s+CONNECT') { $d.tipo = $Matches[1].ToUpper() }
    if ($Texto -match '(?i)CONNECT(?:32|64)?\s+TO\s+\[?([^;\]\r\n]+)') {
        $primero = $Matches[1].Trim()
        if ($primero -notmatch '=') { $d.dsn = $primero.Trim('[', ']', ' ') }
    }
    if ($Texto -match '(?i)\b(?:DSN|Data Source)\s*=\s*([^;\]"]+)') { if (-not $d.dsn) { $d.dsn = $Matches[1].Trim() } }
    if ($Texto -match '(?i)\b(?:SERVER|SERVERNAME|HOST|SERVIDOR|NombreServidor)\s*=\s*([^;\]"]+)') { $d.servidor = $Matches[1].Trim() }
    if ($Texto -match '(?i)\bPORT\s*=\s*(\d+)') { $d.puerto = [int]$Matches[1] }
    if ($Texto -match '(?i)\b(?:DATABASE|Initial Catalog|DBQ|BaseDatos|BaseDeDatos)\s*=\s*([^;\]"]+)') { $d.base = $Matches[1].Trim() }
    if ($Texto -match '(?i)\b(?:UID|User ID)\s*=\s*([^;\]"]+)') { $d.usuario = $Matches[1].Trim() }
    if ($Texto -match '(?i)\b(?:DRIVER|Provider)\s*=\s*\{?([^;\]}]+)') { $d.driver = $Matches[1].Trim() }
    return $d
}

function Test-Tcp {
    param([string]$Servidor, [int]$Puerto)
    $tcp = New-Object System.Net.Sockets.TcpClient
    try {
        $ar = $tcp.BeginConnect($Servidor, $Puerto, $null, $null)
        return ($ar.AsyncWaitHandle.WaitOne($TimeoutMs) -and $tcp.Connected)
    } catch { return $false } finally { $tcp.Close() }
}

# Puerto por defecto según el motor que sugiere el driver/proveedor
function Get-PuertoProbable {
    param([string]$Driver)
    switch -Regex ($Driver) {
        'PostgreSQL|PGNP|Npgsql' { return 5432 }
        'SQL Server|SQLOLEDB|SQLNCLI|MSOLEDBSQL' { return 1433 }
        'MySQL|MariaDB' { return 3306 }
        'Oracle|OraOLEDB' { return 1521 }
        'Firebird|Interbase|IBProvider' { return 3050 }
        default { return $null }
    }
}

# ============================================================================
# 1. Proveedores OLE DB (QlikView 8 suele conectarse por OLE DB)
# ============================================================================

function Get-ProveedoresOleDb {
    $lista = New-Object System.Collections.ArrayList
    $vistos = @{}
    foreach ($vista in 'Registry64', 'Registry32') {
        try {
            $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::$vista)
            $clsid = $base.OpenSubKey('SOFTWARE\Classes\CLSID')
            foreach ($n in $clsid.GetSubKeyNames()) {
                $marca = $clsid.OpenSubKey("$n\OLE DB Provider")
                if (-not $marca) { continue }
                $k = $clsid.OpenSubKey($n)
                $progId = $(if ($k.OpenSubKey('ProgID')) { [string]$k.OpenSubKey('ProgID').GetValue('') } else { $null })
                $desc = [string]$marca.GetValue('')
                if (-not $desc) { $desc = [string]$k.GetValue('') }
                $bits = $(if ($vista -eq 'Registry64') { 64 } else { 32 })
                $clave = "$progId|$bits"
                if ($vistos[$clave]) { continue }
                $vistos[$clave] = $true
                [void]$lista.Add([ordered]@{ progId = $progId; descripcion = $desc; bits = $bits; relevante = [bool]("$progId $desc" -match 'PostgreSQL|PGNP|Npgsql|SQLOLEDB|SQLNCLI|MSOLEDBSQL|Oracle|Jet|ACE|MSDASQL|Firebird|MySQL|FoxPro|VFPOLEDB|Advantage|Pervasive|Btrieve|Informix|DB2|Sybase|Paradox|dBase') })
            }
        } catch { }
    }
    foreach ($p in ($lista | Where-Object { $_.relevante })) { Write-Estado 'INFO' ("{0} ({1} bits) - {2}" -f $p.progId, $p.bits, $p.descripcion) }
    Write-Estado 'INFO' ("{0} proveedores OLE DB en total" -f $lista.Count)
    return @($lista)
}

# ============================================================================
# 2. Documentos y extracción del script por COM
# ============================================================================

# Recorre carpetas con .NET, carpeta por carpeta: una carpeta sin permiso se saltea sin cortar nada.
function Find-ArchivosSeguro {
    param([string[]]$Raices, [string]$Patron, [int]$Profundidad = 4, [int]$Segundos = 60)
    $encontrados = New-Object System.Collections.ArrayList
    $reloj = [Diagnostics.Stopwatch]::StartNew()
    $visitados = @{}
    foreach ($r in $Raices) {
        $pila = New-Object System.Collections.Stack
        $pila.Push(@{ dir = $r; nivel = 0 })
        while ($pila.Count -and $reloj.Elapsed.TotalSeconds -lt $Segundos) {
            $a = $pila.Pop()
            if ($visitados[$a.dir]) { continue }
            $visitados[$a.dir] = $true
            try {
                $di = New-Object IO.DirectoryInfo $a.dir
                foreach ($f in $di.GetFiles()) { if ($f.Name -match $Patron) { [void]$encontrados.Add($f) } }
                if ($a.nivel -lt $Profundidad) {
                    foreach ($sd in $di.GetDirectories()) {
                        if (($sd.Attributes -band [IO.FileAttributes]::ReparsePoint) -or $sd.Name -match '^(\$Recycle\.Bin|System Volume Information|Windows|AppData|\.git|node_modules)$') { continue }
                        $pila.Push(@{ dir = $sd.FullName; nivel = $a.nivel + 1 })
                    }
                }
            } catch { }
        }
    }
    return @($encontrados)
}

function Find-Documentos {
    if ($Documentos.Count) { return @($Documentos | Where-Object { Test-Path -LiteralPath $_ } | ForEach-Object { (Get-Item -LiteralPath $_).FullName }) }
    # 1) Los .qvw que ya encontró diagnostico-qlikview.ps1 (si se corrió antes en esta PC)
    $previos = @()
    $carpetaReportes = Join-Path (Split-Path $PSScriptRoot -Parent) 'reports'
    $ultimo = Get-ChildItem $carpetaReportes -Filter 'diagnostico-qlikview-*.json' -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if ($ultimo) {
        $previos = @(Get-Seguro { ([IO.File]::ReadAllText($ultimo.FullName) | ConvertFrom-Json).busqueda.archivos | Where-Object { $_.tipo -eq 'documento' } | ForEach-Object { $_.ruta } } -PorDefecto @() -Que 'reporte previo')
        if ($previos.Count) { Write-Estado 'INFO' ("Usando los {0} .qvw del reporte {1}" -f $previos.Count, $ultimo.Name) }
    }
    # 2) Búsqueda propia en unidades de red y Documentos/Escritorio
    $raices = New-Object System.Collections.ArrayList
    foreach ($d in @(Get-Seguro { Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=4' } -PorDefecto @() -Que 'unidades de red')) { [void]$raices.Add($d.DeviceID + '\') }
    $perfil = [Environment]::GetFolderPath('UserProfile')
    foreach ($sub in 'Documents', 'Desktop', 'Documentos', 'Escritorio') { $p = Join-Path $perfil $sub; if (Test-Path -LiteralPath $p) { [void]$raices.Add($p) } }
    $hallados = @(Find-ArchivosSeguro $raices '\.qvw$' 4 60 | ForEach-Object { $_.FullName })
    $todos = @($previos + $hallados | Where-Object { $_ } | Sort-Object -Unique | Where-Object { Get-Seguro { Test-Path -LiteralPath $_ } -PorDefecto $false -Que "existe $_" })
    return @($todos | Sort-Object { (Get-Item -LiteralPath $_).LastWriteTime } -Descending | Select-Object -First $MaxDocumentos)
}

# Lo que corre dentro del trabajo de 32 bits: abre la copia, lee el script y la cierra sin guardar.
$script:TrabajoCom = {
    param([string]$Copia)
    $ErrorActionPreference = 'Stop'
    $app = $null; $doc = $null
    try {
        $app = New-Object -ComObject QlikTech.QlikView
        try { $doc = $app.OpenDoc($Copia, '', '') } catch { $doc = $app.OpenDoc($Copia) }
        $texto = [string]$doc.GetScript()
        $campos = @()
        try {
            $desc = $doc.GetFieldDescriptions()
            for ($i = 0; $i -lt $desc.Count; $i++) {
                $f = $desc.Item($i)
                if (-not $f.IsSystem) { $campos += [string]$f.Name }
            }
        } catch { }
        return [pscustomobject]@{ ok = $true; script = $texto; campos = $campos; error = $null }
    } catch {
        return [pscustomobject]@{ ok = $false; script = $null; campos = @(); error = $_.Exception.Message }
    } finally {
        try { if ($doc) { $doc.CloseDoc() } } catch { }
        try { if ($app) { $app.Quit() } } catch { }
    }
}

function Stop-QlikPropio {
    # Solo se llega acá con QlikView cerrado por el usuario: cualquier Qv.exe es el que abrió este script.
    Get-Process -Name Qv -ErrorAction SilentlyContinue | ForEach-Object { try { $_.Kill() } catch { } }
}

function Export-ScriptsCom {
    param([string[]]$Docs, [string]$CarpetaScripts)
    $resultados = New-Object System.Collections.ArrayList
    if (-not $Docs.Count) { Write-Estado 'WARNING' 'No se encontraron documentos .qvw'; return @() }
    if (-not (Get-Seguro { [type]::GetTypeFromProgID('QlikTech.QlikView') } -Que 'ProgID QlikView')) {
        Add-Hallazgo 'qlikview' 'WARNING' 'QlikView no está registrado para automatización (COM).' 'Copiar el script a mano: abrir el .qvw, Ctrl+E, Ctrl+A, Ctrl+C, pegar en un .txt y correr este script con -Scripts <archivo> -SinCom.'
        return @()
    }
    while (Get-Process -Name Qv -ErrorAction SilentlyContinue) {
        Write-Host ''
        Write-Host '  QlikView está abierto. Guardá lo que estés haciendo y CERRALO.' -ForegroundColor Yellow
        $r = Read-Host '  Enter para continuar cuando esté cerrado, o escribí "saltar" para no extraer los scripts'
        if ($r -match '^s') { Write-Estado 'WARNING' 'Extracción de scripts omitida'; return @() }
    }
    Write-Estado 'INFO' 'Se va a abrir QlikView unos segundos por documento, sobre una copia. No tocar la ventana.'
    $tmp = Join-Path ([IO.Path]::GetTempPath()) ('fdb-qv-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory $tmp | Out-Null
    try {
        $n = 0
        foreach ($d in $Docs) {
            $n++
            $nombre = [IO.Path]::GetFileNameWithoutExtension($d)
            $item = [ordered]@{ documento = $d; modificado = (Get-Item -LiteralPath $d).LastWriteTime.ToString('s'); ok = $false; archivoScript = $null; campos = @(); error = $null; texto = $null }
            Write-Estado 'INFO' ("[{0}/{1}] {2}" -f $n, $Docs.Count, $d)
            $copia = Join-Path $tmp ("{0}-{1}.qvw" -f $n, $nombre)
            try {
                Copy-Item -LiteralPath $d -Destination $copia
                $job = Start-Job -RunAs32 -ScriptBlock $script:TrabajoCom -ArgumentList $copia
                if (Wait-Job $job -Timeout $TimeoutDocumento) {
                    $res = Receive-Job $job | Select-Object -Last 1
                    if ($res -and $res.ok) {
                        $item.ok = $true
                        $item.texto = Protect-Texto $res.script
                        $item.campos = @($res.campos)
                        $archivo = Join-Path $CarpetaScripts ("{0}.qvs" -f ($nombre -replace '[^\w\-]', '_'))
                        [IO.File]::WriteAllText($archivo, $item.texto, (New-Object System.Text.UTF8Encoding $true))
                        $item.archivoScript = $archivo
                        Write-Estado 'OK' ("Script extraído ({0} líneas, {1} campos) -> {2}" -f (($item.texto -split "`n").Count), $item.campos.Count, $archivo)
                    } else {
                        $item.error = $(if ($res) { Protect-Texto $res.error } else { 'Sin respuesta' })
                        Write-Estado 'ERROR' ("No se pudo leer el script: {0}" -f $item.error)
                    }
                } else {
                    Stop-Job $job
                    $item.error = "QlikView no respondió en $TimeoutDocumento s (¿pidió usuario/contraseña o mostró un diálogo?)"
                    Write-Estado 'ERROR' $item.error
                }
                Remove-Job $job -Force
            } catch {
                $item.error = Protect-Texto $_.Exception.Message
                Write-Estado 'ERROR' $item.error
            } finally {
                Stop-QlikPropio
                Start-Sleep -Milliseconds 500
                Remove-Item -LiteralPath $copia -Force -ErrorAction SilentlyContinue
            }
            [void]$resultados.Add($item)
        }
    } finally { Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue }
    return @($resultados)
}

# ============================================================================
# 3. Análisis del script de carga
# ============================================================================

function Resolve-RutaQlik {
    param([string]$Ruta, [string]$Directorio, [string]$CarpetaDoc)
    $r = $Ruta.Trim().Trim('[', ']', "'", '"', ' ')
    if ($r -match '^(lib|https?)://') { return $r }
    if ([IO.Path]::IsPathRooted($r)) { return $r }
    $baseDir = $CarpetaDoc
    if ($Directorio) { $baseDir = $(if ([IO.Path]::IsPathRooted($Directorio)) { $Directorio } else { Join-Path $CarpetaDoc $Directorio }) }
    if (-not $baseDir) { return $r }
    $unida = Join-Path $baseDir $r
    # GetFullPath no acepta comodines (FROM ventas_*.csv es común en QlikView)
    if ($unida -match '[\*\?]') { return $unida }
    return [IO.Path]::GetFullPath($unida)
}

function Get-EstadoArchivo {
    param([string]$Ruta)
    $e = [ordered]@{ ruta = $Ruta; existe = $false; archivos = 0; mb = 0; ultimaModificacion = $null; horasDesdeModificacion = $null }
    if ($Ruta -match '^(lib|https?)://') { $e.existe = $null; return $e }
    $hallados = @(Get-Seguro { Get-ChildItem -Path $Ruta -File -ErrorAction Stop } -PorDefecto @() -Que "archivo $Ruta")
    if ($hallados.Count) {
        $ultimo = $hallados | Sort-Object LastWriteTime -Descending | Select-Object -First 1
        $e.existe = $true
        $e.archivos = $hallados.Count
        $e.mb = [math]::Round((($hallados | Measure-Object Length -Sum).Sum) / 1MB, 2)
        $e.ultimaModificacion = $ultimo.LastWriteTime.ToString('s')
        $e.horasDesdeModificacion = [math]::Round(((Get-Date) - $ultimo.LastWriteTime).TotalHours, 1)
    }
    return $e
}

function Get-AnalisisScript {
    param([string]$Texto, [string]$CarpetaDoc, [string]$Origen)
    # Sin comentarios /* */, // y REM (los // de URLs y rutas UNC se respetan)
    $t = [regex]::Replace($Texto, '(?s)/\*.*?\*/', '')
    $t = [regex]::Replace($t, '(?m)(?<![:\\/])//[^\r\n]*', '')
    $t = [regex]::Replace($t, '(?im)^\s*REM\b[^;]*;', '')

    $conexiones = @([regex]::Matches($t, '(?is)\b(?:ODBC|OLEDB|CUSTOM)\s+CONNECT(?:32|64)?\s+TO\b[^;]*') | ForEach-Object {
        $linea = Protect-Texto (($_.Value -replace '\s+', ' ').Trim())
        [ordered]@{ linea = $linea; conexion = (Get-DestinoConexion $linea) }
    })
    $directorio = $null
    $m = [regex]::Matches($t, '(?im)^\s*DIRECTORY\s+([^;]*);')
    if ($m.Count) { $directorio = $m[$m.Count - 1].Groups[1].Value.Trim().Trim('[', ']', "'", '"') }
    $binary = @([regex]::Matches($t, '(?im)^\s*BINARY\s+\[?([^\];\r\n]+)') | ForEach-Object { Resolve-RutaQlik $_.Groups[1].Value $null $CarpetaDoc })
    $sql = @([regex]::Matches($t, '(?is)\bSQL\s+((?:SELECT|WITH|EXEC|EXECUTE)\b.*?);') | ForEach-Object { Protect-Texto (($_.Groups[1].Value -replace '\s+', ' ').Trim()) })
    $tablasSql = @($sql | ForEach-Object { [regex]::Matches($_, '(?i)\b(?:FROM|JOIN)\s+([\w\.\"\[\]#$]+)') | ForEach-Object { $_.Groups[1].Value.Trim('"', '[', ']') } } | Where-Object { $_ -and $_ -notmatch '^\(' } | Sort-Object -Unique)
    # Archivos leídos con LOAD ... FROM
    $rutas = @([regex]::Matches($t, '(?is)\bFROM\s*\[?([^\]\r\n;\(\)]+?\.(?:qvd|qvx|csv|txt|dbf|xls|xlsx|xlsm|mdb|accdb|db|dat|prn|tab|xml|html?))(?!\w)\]?') | ForEach-Object { $_.Groups[1].Value.Trim() } | Sort-Object -Unique)
    $archivos = @(foreach ($r in $rutas) {
        $abs = Resolve-RutaQlik $r $directorio $CarpetaDoc
        $e = Get-EstadoArchivo $abs
        $e.enScript = $r
        $e.formato = ([IO.Path]::GetExtension($r)).TrimStart('.').ToLower()
        $e
    })
    $store = @([regex]::Matches($t, '(?is)\bSTORE\s+(.*?)\bINTO\s*\[?([^\];\(\r\n]+)') | ForEach-Object { [ordered]@{ que = $_.Groups[1].Value.Trim(); destino = (Resolve-RutaQlik $_.Groups[2].Value $directorio $CarpetaDoc) } })
    # Tablas que arma QlikView: "Etiqueta:" antes de LOAD / SQL / Mapping
    $tablasQlik = @([regex]::Matches($t, '(?im)^\s*\[?([A-Za-z_\u00C0-\u017F][\w \u00C0-\u017F\-]*)\]?\s*:\s*(?=(?:\s|//[^\r\n]*)*(?:MAPPING\s+)?(?:LOAD|SQL|SELECT|CROSSTABLE|NOCONCATENATE|CONCATENATE|JOIN|LEFT|RIGHT|INNER|OUTER|GENERIC|HIERARCHY|INTERVALMATCH|FIRST|BUFFER))') | ForEach-Object { $_.Groups[1].Value.Trim() } | Sort-Object -Unique)

    return [ordered]@{
        origen = $Origen; carpetaDocumento = $CarpetaDoc; directorio = $directorio
        conexiones = $conexiones; consultasSql = $sql; tablasSql = $tablasSql
        archivos = $archivos; binary = $binary; store = $store; tablasQlik = $tablasQlik
        lineas = (($Texto -split "`n").Count)
    }
}

# ============================================================================
# 4. Inventario de archivos de datos
# ============================================================================

function Get-InventarioDatos {
    param([string[]]$Extra)
    $raices = New-Object System.Collections.ArrayList
    foreach ($c in $Carpetas + $Extra) { if ($c -and (Test-Path -LiteralPath $c) -and -not ($raices -contains $c)) { [void]$raices.Add($c) } }
    foreach ($d in @(Get-Seguro { Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=4' } -PorDefecto @() -Que 'unidades de red')) { [void]$raices.Add($d.DeviceID + '\') }
    $carpetas = @{}
    $reloj = [Diagnostics.Stopwatch]::StartNew()
    $visitados = @{}
    $cortado = $false
    foreach ($r in $raices) {
        Write-Estado 'INFO' "Inventario en $r"
        $pila = New-Object System.Collections.Stack
        $pila.Push(@{ dir = $r; nivel = 0 })
        while ($pila.Count) {
            if ($reloj.Elapsed.TotalSeconds -gt $TiempoBusqueda) { $cortado = $true; break }
            $a = $pila.Pop()
            if ($visitados[$a.dir]) { continue }
            $visitados[$a.dir] = $true
            try {
                $di = New-Object IO.DirectoryInfo $a.dir
                foreach ($f in $di.GetFiles()) {
                    if ($f.Name -notmatch $script:ExtDatos -or $f.Name -match '^(Thumbs\.db|ehthumbs\.db|desktop\.ini)$') { continue }
                    if (-not $carpetas[$di.FullName]) { $carpetas[$di.FullName] = [ordered]@{ carpeta = $di.FullName; archivos = 0; mb = 0; extensiones = @{}; ultimaModificacion = [datetime]::MinValue; ejemplo = $null } }
                    $c = $carpetas[$di.FullName]
                    $c.archivos++
                    $c.mb += $f.Length / 1MB
                    $ext = $f.Extension.ToLower()
                    $c.extensiones[$ext] = 1 + [int]$c.extensiones[$ext]
                    if ($f.LastWriteTime -gt $c.ultimaModificacion) { $c.ultimaModificacion = $f.LastWriteTime; $c.ejemplo = $f.Name }
                }
                if ($a.nivel -lt 5) {
                    foreach ($s in $di.GetDirectories()) {
                        if (($s.Attributes -band [IO.FileAttributes]::ReparsePoint) -or $s.Name -match '^(\$Recycle\.Bin|System Volume Information|Windows|Program Files.*|AppData|\.git|node_modules)$') { continue }
                        $pila.Push(@{ dir = $s.FullName; nivel = $a.nivel + 1 })
                    }
                }
            } catch { }
        }
        if ($cortado) { break }
    }
    if ($cortado) { Write-Estado 'WARNING' "Inventario cortado a los $TiempoBusqueda s (usar -Carpetas para apuntar a una carpeta concreta)" }
    $lista = @($carpetas.Values | ForEach-Object {
        $c = $_
        [ordered]@{
            carpeta = $c.carpeta; archivos = $c.archivos; mb = [math]::Round($c.mb, 1)
            extensiones = (($c.extensiones.Keys | Sort-Object | ForEach-Object { "$_ x$($c.extensiones[$_])" }) -join ', ')
            ultimaModificacion = $c.ultimaModificacion.ToString('s'); archivoMasReciente = $c.ejemplo
            horasDesdeModificacion = [math]::Round(((Get-Date) - $c.ultimaModificacion).TotalHours, 1)
        }
    } | Sort-Object { $_.horasDesdeModificacion })
    foreach ($c in ($lista | Select-Object -First 15)) { Write-Estado 'INFO' ("{0}: {1} archivos ({2}), último hace {3} h" -f $c.carpeta, $c.archivos, $c.extensiones, $c.horasDesdeModificacion) }
    return [ordered]@{ carpetas = $lista; cortado = $cortado }
}

# ============================================================================
# 4b. Pistas del sistema de gestión: dónde está su base de datos
# ============================================================================

# Busca archivos .udl (conexiones OLE DB) y .ini/.config/.xml chicos con cadenas de conexión,
# en las unidades de red y en carpetas de programas no estándar del disco local.
function Find-PistasConexion {
    $raices = New-Object System.Collections.ArrayList
    foreach ($d in @(Get-Seguro { Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=4' } -PorDefecto @() -Que 'unidades de red')) { [void]$raices.Add($d.DeviceID + '\') }
    foreach ($c in @(Get-ChildItem ($env:SystemDrive + '\') -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -notmatch '^(Windows|Users|Program Files|Program Files \(x86\)|ProgramData|PerfLogs|Recovery|\$.*|System Volume Information|Intel|AMD|NVIDIA|Drivers)$' })) { [void]$raices.Add($c.FullName) }
    foreach ($c in @("${env:ProgramFiles(x86)}", "$env:ProgramFiles")) {
        if ($c) { foreach ($sub in @(Get-ChildItem $c -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -notmatch '^(Microsoft|Windows|Common Files|Internet Explorer|Google|Mozilla|Adobe|Reference Assemblies|MSBuild|dotnet|WindowsPowerShell|Uninstall Information|QlikView)' })) { [void]$raices.Add($sub.FullName) } }
    }
    $archivos = Find-ArchivosSeguro $raices '\.(udl|ini|config|cfg|conf|xml|dsn|properties)$' 4 60
    $patron = '(?i)(Provider\s*=|Data Source\s*=|Initial Catalog\s*=|Server\s*=|Servidor\s*=|Database\s*=|DSN\s*=|jdbc:|Host\s*=|BaseDatos|NombreServidor|ConnectionString)'
    $pistas = New-Object System.Collections.ArrayList
    $reloj = [Diagnostics.Stopwatch]::StartNew()
    $leidos = 0
    # Primero .udl/.ini/.config (los .xml pueden ser miles, por ejemplo comprobantes electrónicos)
    foreach ($f in @($archivos | Sort-Object { if ($_.Extension -eq '.xml') { 1 } else { 0 } })) {
        if ($reloj.Elapsed.TotalSeconds -gt 60 -or $leidos -ge 800) { Write-Estado 'WARNING' 'Lectura de configuraciones cortada por tiempo'; break }
        if ($f.Length -gt 200KB -or $f.Name -match '^(desktop\.ini)$') { continue }
        $leidos++
        $texto = Get-Seguro {
            if ($f.Extension -eq '.udl') { [IO.File]::ReadAllText($f.FullName, [Text.Encoding]::Unicode) } else { [IO.File]::ReadAllText($f.FullName) }
        } -Que "leer $($f.FullName)"
        if (-not $texto) { continue }
        $lineas = @($texto -split "`r?`n" | Where-Object { $_ -match $patron } | Select-Object -First 10 | ForEach-Object { Protect-Texto $_.Trim() })
        if ($lineas.Count) {
            [void]$pistas.Add([ordered]@{ archivo = $f.FullName; modificado = $f.LastWriteTime.ToString('s'); lineas = $lineas; conexion = (Get-DestinoConexion ($lineas -join ';')) })
            Write-Estado 'OK' ("{0}: {1}" -f $f.FullName, ($lineas | Select-Object -First 1))
        }
    }
    if (-not $pistas.Count) { Write-Estado 'INFO' 'No se encontraron archivos con cadenas de conexión' }
    return @($pistas)
}

# Instancias de SQL Server que se anuncian en la red (servicio SQL Browser). Solo consulta, no se conecta.
function Find-ServidoresSql {
    $job = Start-Job -ScriptBlock {
        $t = [System.Data.Sql.SqlDataSourceEnumerator]::Instance.GetDataSources()
        foreach ($r in $t.Rows) { [pscustomobject]@{ servidor = [string]$r.ServerName; instancia = [string]$r.InstanceName; version = [string]$r.Version } }
    }
    $lista = @()
    if (Wait-Job $job -Timeout 40) { $lista = @(Receive-Job $job -ErrorAction SilentlyContinue | ForEach-Object { [ordered]@{ servidor = $_.servidor; instancia = $_.instancia; version = $_.version } }) }
    else { Stop-Job $job }
    Remove-Job $job -Force
    foreach ($x in $lista) { Write-Estado 'OK' ("SQL Server en la red: {0}{1} (versión {2})" -f $x.servidor, $(if ($x.instancia) { "\$($x.instancia)" } else { '' }), $x.version) }
    if (-not $lista.Count) { Write-Estado 'INFO' 'No se anuncia ningún SQL Server en la red (puede existir con SQL Browser apagado)' }
    return $lista
}

function Get-ProgramasInstalados {
    $lista = @(foreach ($clave in 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*', 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*') {
        Get-ItemProperty -Path $clave -ErrorAction SilentlyContinue | Where-Object { $_.DisplayName -and -not $_.SystemComponent -and $_.DisplayName -notmatch '^(Microsoft Visual C\+\+|Microsoft \.NET|Update for|Security Update|Hotfix)' } | ForEach-Object {
            [ordered]@{ nombre = $_.DisplayName; version = $_.DisplayVersion; editor = $_.Publisher; carpeta = $_.InstallLocation }
        }
    } | Sort-Object { $_.nombre } -Unique)
    Write-Estado 'INFO' ("{0} programas instalados (lista completa en el JSON)" -f $lista.Count)
    foreach ($p in ($lista | Where-Object { "$($_.nombre) $($_.editor)" -match 'Softech|SQL|Postgre|Firebird|Oracle|MySQL|Gesti|ERP|Tango|Bejerman|Holistor|Calipso|Flexxus|Factur|Sistema' })) { Write-Estado 'INFO' ("  {0} {1} ({2})" -f $p.nombre, $p.version, $p.editor) }
    return $lista
}

# ============================================================================
# 5. Plan para Firebase
# ============================================================================

function Get-Plan {
    param($Analisis, $Dsns, $Proveedores, $Pistas, $ServidoresSql)
    $plan = New-Object System.Collections.ArrayList
    $bases = New-Object System.Collections.ArrayList
    foreach ($a in $Analisis) {
        foreach ($c in @($a.conexiones)) {
            $x = $c.conexion
            $srv = $x.servidor; $pto = $x.puerto
            $dsnLocal = $null
            if ($x.dsn) { $dsnLocal = $Dsns | Where-Object { $_.nombre -eq $x.dsn } | Select-Object -First 1 }
            if (-not $srv -and $dsnLocal) { $srv = $dsnLocal.servidor; if (-not $pto) { $pto = $dsnLocal.puerto } }
            $motor = "$($x.driver) $(if ($dsnLocal) { $dsnLocal.driver })"
            if (-not $pto) { $pto = Get-PuertoProbable $motor }
            $tcp = $null
            if ($srv -and $pto) { $tcp = Test-Tcp ($srv -replace '\\.*$', '') $pto }
            $b = [ordered]@{ documento = $a.origen; tipo = $x.tipo; dsn = $x.dsn; dsnExisteEnEstaPC = [bool]$dsnLocal; servidor = $srv; puerto = $pto; base = $x.base; motor = $motor.Trim(); tcp = $tcp }
            [void]$bases.Add($b)
            $txt = "Base de datos ($($x.tipo)) DSN=$($x.dsn) servidor=$srv puerto=$pto base=$($x.base) motor=$($b.motor)"
            if ($x.dsn -and -not $dsnLocal -and -not $x.servidor) {
                Add-Hallazgo 'origen' 'WARNING' "$txt : el DSN no existe en esta PC." 'La recarga de ese documento se hace desde otra PC: correr este script también ahí.'
            } elseif ($tcp -eq $true) { Write-Estado 'OK' "$txt : responde desde esta PC" }
            elseif ($tcp -eq $false) { Add-Hallazgo 'origen' 'ERROR' "$txt : NO responde desde esta PC." 'Verificar si la recarga se hace desde otra PC o si hay VPN.' }
            else { Write-Estado 'INFO' $txt }
        }
    }

    # Conexiones encontradas en archivos de configuración del sistema de gestión
    foreach ($p in @($Pistas)) {
        $x = $p.conexion
        if (-not $x -or -not $x.servidor) { continue }
        $pto = $(if ($x.puerto) { $x.puerto } else { Get-PuertoProbable "$($x.driver) $($p.lineas -join ' ')" })
        $tcp = $null
        if ($pto) { $tcp = Test-Tcp ($x.servidor -replace '\\.*$', '' -replace ',.*$', '') $pto }
        [void]$bases.Add([ordered]@{ documento = $p.archivo; tipo = 'config'; dsn = $x.dsn; dsnExisteEnEstaPC = $null; servidor = $x.servidor; puerto = $pto; base = $x.base; motor = [string]$x.driver; tcp = $tcp })
        Write-Estado $(if ($tcp -eq $true) { 'OK' } elseif ($tcp -eq $false) { 'WARNING' } else { 'INFO' }) ("Config {0}: servidor={1} puerto={2} base={3}" -f (Split-Path $p.archivo -Leaf), $x.servidor, $pto, $x.base)
    }
    foreach ($q in @($ServidoresSql)) {
        $nombre = $q.servidor + $(if ($q.instancia) { "\$($q.instancia)" } else { '' })
        [void]$bases.Add([ordered]@{ documento = 'SQL Browser'; tipo = 'SQL Server'; dsn = $null; dsnExisteEnEstaPC = $null; servidor = $nombre; puerto = $null; base = $null; motor = "SQL Server $($q.version)"; tcp = $null })
    }

    $sqlTotal = @($Analisis | ForEach-Object { $_.consultasSql }).Count
    if ($bases.Count) {
        $motores = ($bases | ForEach-Object { $_.motor } | Where-Object { $_ } | Sort-Object -Unique) -join ', '
        $soporte = $(if ($motores -match 'PostgreSQL|PGNP|Npgsql' -or -not $motores) { 'El sincronizador ya soporta PostgreSQL.' } else { "Hay que sumar al sincronizador el conector para: $motores (librería de Node, no se instala nada en Windows)." })
        [void]$plan.Add([ordered]@{ opcion = 'A'; nombre = 'Mismas consultas SQL, directo a la base'; detalle = "El sincronizador ejecuta las $sqlTotal consultas SQL del script contra la misma base y sube el resultado a Firestore. Datos más frescos que QlikView (cada 5 min). $soporte Las transformaciones que hace QlikView después (LOAD, JOIN, cálculos) se reescriben en SQL o en el agente." })
    }
    $archivos = @($Analisis | ForEach-Object { $_.archivos } | Where-Object { $_.formato -ne 'qvd' })
    if ($archivos.Count) {
        $formatos = ($archivos | ForEach-Object { $_.formato } | Sort-Object -Unique) -join ', '
        $frescos = @($archivos | Where-Object { $_.horasDesdeModificacion -ne $null -and $_.horasDesdeModificacion -le 48 }).Count
        [void]$plan.Add([ordered]@{ opcion = 'B'; nombre = 'Leer los mismos archivos'; detalle = "QlikView lee $($archivos.Count) archivos ($formatos); $frescos se actualizaron en las últimas 48 h. El sincronizador puede leer esos archivos directamente (hay que sumar lectura de $formatos) y subirlos a Firestore cuando cambian." })
    }
    $tablas = @($Analisis | ForEach-Object { $_.tablasQlik } | Sort-Object -Unique)
    [void]$plan.Add([ordered]@{ opcion = 'C'; nombre = 'Exportar desde QlikView las tablas ya armadas'; detalle = "Agregar al final del script STORE <tabla> INTO <carpeta>\<tabla>.csv (txt); para cada tabla ($(if ($tablas.Count) { ($tablas | Select-Object -First 15) -join ', ' } else { 'ver script' })). Cada recarga deja los datos EXACTAMENTE como los muestra QlikView y el sincronizador los sube. Es lo más fiel y simple, pero los datos se actualizan solo cuando alguien recarga QlikView." })
    if (@($Analisis | ForEach-Object { $_.binary }).Count) {
        Add-Hallazgo 'origen' 'WARNING' 'Algún documento hace BINARY de otro .qvw: los datos vienen de ese otro documento.' 'Extraer también el script del documento referenciado.'
    }
    foreach ($p in $plan) { Write-Estado 'INFO' ("Opción {0} - {1}" -f $p.opcion, $p.nombre) }
    return [ordered]@{ basesDeDatos = @($bases); opciones = @($plan) }
}

# ============================================================================
# Salida
# ============================================================================

function Write-Resumen {
    param($R, [string]$Ruta)
    $s = New-Object System.Text.StringBuilder
    $L = { param($t) [void]$s.AppendLine($t) }
    & $L 'FORJA DATA BRIDGE - EXTRACCIÓN Y ANÁLISIS DE QLIKVIEW'
    & $L ("Fecha: {0}   Equipo: {1}" -f $R.fecha, $R.equipo)
    & $L ''
    & $L '--- SCRIPTS ---'
    if (-not @($R.extracciones | Where-Object { $_ }).Count) { & $L 'No se extrajo ningún script (ver PROBLEMAS). Alternativa: copiarlo a mano con Ctrl+E y usar -Scripts <archivo> -SinCom.' }
    foreach ($e in ($R.extracciones | Where-Object { $_ })) { & $L ("{0} {1} {2}" -f $(if ($e.ok) { 'OK   ' } else { 'ERROR' }), $e.documento, $(if ($e.ok) { "-> $($e.archivoScript)" } else { $e.error })) }
    foreach ($a in $R.analisis) {
        & $L ''
        & $L ("--- ORIGEN DE DATOS: {0} ---" -f $a.origen)
        if ($a.directorio) { & $L ("DIRECTORY {0}" -f $a.directorio) }
        foreach ($c in $a.conexiones) { & $L ("Conexión: {0}" -f $c.linea) }
        foreach ($b in $a.binary) { & $L ("BINARY: {0}" -f $b) }
        if ($a.tablasSql.Count) { & $L ("Tablas SQL: {0}" -f ($a.tablasSql -join ', ')) }
        foreach ($q in ($a.consultasSql | Select-Object -First 10)) { & $L ("  SQL {0}" -f $(if ($q.Length -gt 250) { $q.Substring(0, 250) + '...' } else { $q })) }
        foreach ($f in $a.archivos) { & $L ("Archivo {0,-5} {1}  {2}" -f $f.formato, $f.ruta, $(if ($f.existe) { "($($f.archivos) arch., $($f.mb) MB, modificado hace $($f.horasDesdeModificacion) h)" } elseif ($f.existe -eq $false) { '(NO ENCONTRADO desde esta PC)' } else { '' })) }
        foreach ($st in $a.store) { & $L ("STORE {0} -> {1}" -f $st.que, $st.destino) }
        if ($a.tablasQlik.Count) { & $L ("Tablas que arma QlikView: {0}" -f ($a.tablasQlik -join ', ')) }
    }
    & $L ''
    & $L '--- BASES DE DATOS USADAS ---'
    if (-not @($R.plan.basesDeDatos).Count) { & $L 'Ninguna conexión a base de datos en los scripts.' }
    foreach ($b in $R.plan.basesDeDatos) { & $L ("{0} {1} DSN={2} {3}:{4} base={5} motor={6}" -f $(if ($b.tcp -eq $true) { 'OK   ' } elseif ($b.tcp -eq $false) { 'ERROR' } else { '?    ' }), $b.tipo, $b.dsn, $b.servidor, $b.puerto, $b.base, $b.motor) }
    & $L ''
    & $L '--- PISTAS DE CONEXIÓN EN CONFIGURACIONES ---'
    if (-not @($R.pistasConexion).Count) { & $L 'Ninguna.' }
    foreach ($p in $R.pistasConexion) { & $L $p.archivo; foreach ($l in $p.lineas) { & $L ("    {0}" -f $l) } }
    & $L ''
    & $L '--- SQL SERVER ANUNCIADOS EN LA RED ---'
    if (-not @($R.servidoresSqlEnRed).Count) { & $L 'Ninguno.' }
    foreach ($q in $R.servidoresSqlEnRed) { & $L ("{0} {1} {2}" -f $q.servidor, $q.instancia, $q.version) }
    & $L ''
    & $L '--- PROVEEDORES OLE DB RELEVANTES ---'
    foreach ($p in ($R.proveedoresOleDb | Where-Object { $_.relevante })) { & $L ("{0} ({1} bits) {2}" -f $p.progId, $p.bits, $p.descripcion) }
    & $L ''
    & $L '--- CARPETAS CON ARCHIVOS DE DATOS (más recientes primero) ---'
    foreach ($c in ($R.inventario.carpetas | Select-Object -First 25)) { & $L ("{0}  {1} arch. {2} MB [{3}] último: {4} (hace {5} h)" -f $c.carpeta, $c.archivos, $c.mb, $c.extensiones, $c.archivoMasReciente, $c.horasDesdeModificacion) }
    & $L ''
    & $L '--- CÓMO LLEVAR ESTOS DATOS A FIREBASE ---'
    foreach ($o in $R.plan.opciones) { & $L ("Opción {0}: {1}" -f $o.opcion, $o.nombre); & $L ("   {0}" -f $o.detalle) }
    & $L ''
    & $L '--- PROBLEMAS ---'
    $prob = @($R.hallazgos | Where-Object { $_.estado -ne 'OK' })
    if (-not $prob.Count) { & $L 'Ninguno.' }
    foreach ($h in $prob) { & $L ("[{0}] {1}" -f $h.estado, $h.mensaje); if ($h.recomendacion) { & $L ("        -> {0}" -f $h.recomendacion) } }
    & $L ''
    & $L 'Compartir el .json y la carpeta de scripts (.qvs): no contienen contraseñas.'
    [IO.File]::WriteAllText($Ruta, $s.ToString(), (New-Object System.Text.UTF8Encoding $true))
}

function Get-CarpetaSalida {
    $candidatas = @()
    if ($Salida) { $candidatas += $Salida }
    $candidatas += (Join-Path (Split-Path $PSScriptRoot -Parent) 'reports')
    $candidatas += (Join-Path ([IO.Path]::GetTempPath()) 'ForjaDataBridge')
    foreach ($c in $candidatas) {
        try {
            if (-not (Test-Path $c)) { New-Item -ItemType Directory -Path $c -Force | Out-Null }
            $prueba = Join-Path $c '.escritura'
            [IO.File]::WriteAllText($prueba, 'ok'); Remove-Item $prueba -Force
            return (Resolve-Path $c).Path
        } catch { }
    }
    throw 'No hay ninguna carpeta con permiso de escritura para guardar el reporte.'
}

# ============================================================================
# Programa principal
# ============================================================================

Write-Host ''
Write-Host "Forja Data Bridge - Extracción de scripts de QlikView v$script:Version (solo lectura)" -ForegroundColor White
Write-Host 'Trabaja sobre copias: los documentos originales no se abren ni se modifican.' -ForegroundColor Gray

$carpeta = Get-CarpetaSalida
$equipo = $(if ($env:COMPUTERNAME) { $env:COMPUTERNAME } else { 'equipo' })
$sello = $script:Inicio.ToString('yyyyMMdd-HHmmss')
$carpetaScripts = Join-Path $carpeta "scripts-qlikview-$equipo-$sello"
New-Item -ItemType Directory $carpetaScripts -Force | Out-Null

$reporte = [ordered]@{
    herramienta = [ordered]@{ nombre = 'forja-data-bridge/extraer-qlikview'; version = $script:Version }
    fecha = $script:Inicio.ToString('yyyy-MM-ddTHH:mm:sszzz'); equipo = $equipo
}

$reporte.proveedoresOleDb = @(Invoke-Seccion 'Proveedores OLE DB' { Get-ProveedoresOleDb })

# DSN de esta PC (solo campos no sensibles), para resolver los DSN que nombra el script
$dsns = @(Get-Seguro {
    foreach ($raiz in 'HKLM:\SOFTWARE\ODBC\ODBC.INI', 'HKLM:\SOFTWARE\WOW6432Node\ODBC\ODBC.INI', 'HKCU:\SOFTWARE\ODBC\ODBC.INI') {
        $mapa = Get-ItemProperty (Join-Path $raiz 'ODBC Data Sources') -ErrorAction SilentlyContinue
        Get-ChildItem $raiz -ErrorAction SilentlyContinue | Where-Object { $_.PSChildName -ne 'ODBC Data Sources' } | ForEach-Object {
            $v = Get-ItemProperty $_.PSPath
            [ordered]@{ nombre = $_.PSChildName; driver = $(if ($mapa) { $mapa.($_.PSChildName) } else { $null }); servidor = [string](@($v.Servername, $v.Server, $v.Host) | Where-Object { $_ } | Select-Object -First 1); puerto = $v.Port; base = $v.Database }
        }
    }
} -PorDefecto @() -Que 'DSN')
$reporte.dsn = $dsns

$reporte.extracciones = @()
if (-not $SinCom) {
    $reporte.extracciones = @(Invoke-Seccion 'Scripts de los documentos (QlikView por COM)' {
        $docs = @()
        try { $docs = @(Find-Documentos) } catch { throw ("buscando los .qvw: " + $_.Exception.Message) }
        Write-Estado 'INFO' ("{0} documento(s) a analizar" -f $docs.Count)
        foreach ($d in $docs) { Write-Estado 'INFO' ("  " + $d) }
        Export-ScriptsCom $docs $carpetaScripts
    })
}

$reporte.analisis = @(Invoke-Seccion 'Análisis de los scripts' {
    foreach ($e in ($reporte.extracciones | Where-Object { $_.ok })) {
        Get-AnalisisScript $e.texto (Split-Path $e.documento) $e.documento
    }
    foreach ($s in $Scripts) {
        if (-not (Test-Path -LiteralPath $s)) { Write-Estado 'ERROR' "No existe $s"; continue }
        $texto = Protect-Texto ([IO.File]::ReadAllText((Resolve-Path -LiteralPath $s).Path))
        [IO.File]::WriteAllText((Join-Path $carpetaScripts ((Split-Path $s -Leaf) -replace '\.\w+$', '.qvs')), $texto, (New-Object System.Text.UTF8Encoding $true))
        Get-AnalisisScript $texto (Split-Path (Resolve-Path -LiteralPath $s).Path) $s
    }
})
foreach ($a in ($reporte.analisis | Where-Object { $_ })) {
    Write-Estado 'OK' ("{0}: {1} conexiones, {2} consultas SQL, {3} archivos, {4} tablas" -f (Split-Path $a.origen -Leaf), @($a.conexiones).Count, @($a.consultasSql).Count, @($a.archivos).Count, @($a.tablasQlik).Count)
}
# Quitar el texto completo del reporte JSON (ya está en los .qvs)
foreach ($e in ($reporte.extracciones | Where-Object { $_ })) { $e.Remove('texto') }

if ($SinInventario) { $reporte.inventario = [ordered]@{ carpetas = @(); cortado = $false } }
else {
    $carpetasScript = @($reporte.analisis | ForEach-Object { $_.archivos } | Where-Object { $_.existe } | ForEach-Object { Split-Path $_.ruta } | Sort-Object -Unique)
    $reporte.inventario = Invoke-Seccion 'Inventario de archivos de datos' { Get-InventarioDatos $carpetasScript }
}
$reporte.pistasConexion = @(Invoke-Seccion 'Configuración del sistema de gestión (cadenas de conexión)' { Find-PistasConexion })
$reporte.servidoresSqlEnRed = @(Invoke-Seccion 'SQL Server en la red' { Find-ServidoresSql })
$reporte.programasInstalados = @(Invoke-Seccion 'Programas instalados' { Get-ProgramasInstalados })
$reporte.plan = Invoke-Seccion 'Bases de datos y plan para Firebase' { Get-Plan $reporte.analisis $dsns $reporte.proveedoresOleDb $reporte.pistasConexion $reporte.servidoresSqlEnRed }
$reporte.hallazgos = @($script:Hallazgos)
$reporte.erroresInternos = @($script:ErroresInternos)
$reporte.duracionSegundos = [math]::Round(((Get-Date) - $script:Inicio).TotalSeconds, 1)

$rutaJson = Join-Path $carpeta "extraer-qlikview-$equipo-$sello.json"
$rutaTxt = Join-Path $carpeta "resumen-extraer-qlikview-$equipo-$sello.txt"
[IO.File]::WriteAllText($rutaJson, (Protect-Texto ($reporte | ConvertTo-Json -Depth 12)), (New-Object System.Text.UTF8Encoding $false))
Write-Resumen $reporte $rutaTxt

Write-Host ''
Write-Host '================ RESUMEN ================' -ForegroundColor Cyan
foreach ($linea in (Get-Content $rutaTxt -Encoding UTF8)) {
    $color = 'Gray'
    if ($linea -match '^---') { $color = 'Cyan' }
    elseif ($linea -match '^ERROR|^\[ERROR\]|NO ENCONTRADO') { $color = 'Red' }
    elseif ($linea -match '^\[WARNING\]') { $color = 'Yellow' }
    elseif ($linea -match '^OK ') { $color = 'Green' }
    elseif ($linea -match '^Opción') { $color = 'White' }
    Write-Host $linea -ForegroundColor $color
}
Write-Host ''
Write-Host "Reporte JSON : $rutaJson"
Write-Host "Resumen      : $rutaTxt"
Write-Host "Scripts      : $carpetaScripts"
Write-Host ''
if ($AbrirCarpeta) { Get-Seguro { Start-Process explorer.exe $carpeta } -Que 'abrir carpeta' | Out-Null }
exit 0
