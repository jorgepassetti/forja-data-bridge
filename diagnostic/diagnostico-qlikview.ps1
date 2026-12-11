<#
.SYNOPSIS
  Forja Data Bridge - Diagnóstico de la PC con QlikView (SOLO LECTURA).

.DESCRIPTION
  Averigua CÓMO QlikView obtiene los datos y si desde esta PC se podrían obtener también:
    - Instalación de QlikView (Desktop/Server), servicios y tareas programadas de recarga.
    - Conexiones ODBC (DSN) y drivers: servidor, puerto y base (nunca contraseñas).
    - Archivos .qvw / .qvd / .qvs / .qvx en carpetas habituales y unidades de red.
    - Cabecera de cada .qvd: tabla, campos, cantidad de registros, fecha de creación y
      "lineage" = la conexión y el SQL que usó QlikView para generarlo.
    - Scripts de carga en texto (.qvs y carpetas -prj): líneas CONNECT y tablas usadas.
    - Prueba TCP a cada servidor PostgreSQL encontrado y HTTPS a las APIs de Google.
  Las contraseñas (PWD=, Password=, XPassword is ...) se ocultan antes de guardar.
  No modifica nada, no abre QlikView, no recarga documentos y no envía el reporte a ningún lado.

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\diagnostico-qlikview.ps1
.EXAMPLE
  .\diagnostico-qlikview.ps1 -Carpetas 'D:\Tableros','\\servidor\qlik'      # carpetas extra
.EXAMPLE
  .\diagnostico-qlikview.ps1 -Carpetas 'D:\Tableros' -SoloCarpetas          # solo esas carpetas
#>
[CmdletBinding()]
param(
    [string]$Salida,
    # Carpetas adicionales donde buscar documentos de QlikView (locales o \\servidor\recurso)
    [string[]]$Carpetas = @(),
    # Buscar solo en -Carpetas (no recorrer discos)
    [switch]$SoloCarpetas,
    # Límite de tiempo para la búsqueda de archivos, en segundos
    [int]$TiempoBusqueda = 120,
    [int]$MaxArchivos = 2000,
    # Cuántos .qvd (los más recientes) se analizan en detalle
    [int]$MaxQvd = 300,
    [int]$TimeoutMs = 5000,
    [switch]$SinRed,
    [switch]$AbrirCarpeta
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Off
$script:Version = '0.1.0'
$script:Inicio = Get-Date
$script:Hallazgos = New-Object System.Collections.ArrayList
$script:ErroresInternos = New-Object System.Collections.ArrayList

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

# Oculta contraseñas en cadenas de conexión de ODBC/OLE DB y en el formato de QlikView.
function Protect-Texto {
    param([string]$Texto)
    if ([string]::IsNullOrEmpty($Texto)) { return $Texto }
    $t = $Texto -replace '(?i)(XPassword\s+is\s+)[^,\)\];]+', '$1***'
    $t = $t -replace '(?i)((password|passwd|pwd|secret|token)\s*=\s*)("[^"]*"|[^;,\)\]"\s]+)', '$1***'
    $t = $t -replace '(//)[^/\s:@]+:[^@\s/]+@', '$1***:***@'
    return $t
}

# Extrae servidor/puerto/base/DSN de una cadena de conexión o de una línea CONNECT de QlikView.
function Get-DestinoConexion {
    param([string]$Texto)
    if (-not $Texto) { return $null }
    $d = [ordered]@{ tipo = $null; dsn = $null; servidor = $null; puerto = $null; base = $null; usuario = $null; driver = $null }
    if ($Texto -match '(?i)\b(ODBC|OLEDB|CUSTOM|LIB)\s+CONNECT') { $d.tipo = $Matches[1].ToUpper() }
    if ($Texto -match '(?i)CONNECT(?:32|64)?\s+TO\s+\[([^;\]]+)') {
        $primero = $Matches[1].Trim()
        if ($primero -notmatch '=') { $d.dsn = $primero }
    }
    if ($Texto -match '(?i)\b(?:DSN|Data Source)\s*=\s*([^;\]"]+)') { if (-not $d.dsn) { $d.dsn = $Matches[1].Trim() } }
    if ($Texto -match '(?i)\b(?:SERVER|SERVERNAME|HOST)\s*=\s*([^;\]"]+)') { $d.servidor = $Matches[1].Trim() }
    if ($Texto -match '(?i)\bPORT\s*=\s*(\d+)') { $d.puerto = [int]$Matches[1] }
    if ($Texto -match '(?i)\b(?:DATABASE|Initial Catalog)\s*=\s*([^;\]"]+)') { $d.base = $Matches[1].Trim() }
    if ($Texto -match '(?i)\b(?:UID|User ID)\s*=\s*([^;\]"]+)') { $d.usuario = $Matches[1].Trim() }
    if ($Texto -match '(?i)XUserId\s+is\s+([^,\)\]]+)') { $d.usuario = '(cifrado por QlikView)' }
    if ($Texto -match '(?i)\b(?:DRIVER|Provider)\s*=\s*\{?([^;\]}]+)') { $d.driver = $Matches[1].Trim() }
    if (-not ($d.dsn -or $d.servidor)) { return $null }
    return $d
}

function Format-MB { param($Bytes) [math]::Round([double]$Bytes / 1MB, 2) }

# ============================================================================
# 1. Instalación de QlikView
# ============================================================================

function Get-InstalacionQlik {
    $programas = @(foreach ($clave in 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*', 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*') {
        Get-ItemProperty -Path $clave -ErrorAction SilentlyContinue | Where-Object { $_.DisplayName -match 'Qlik|PostgreSQL|psqlODBC|Npgsql' } | ForEach-Object {
            [ordered]@{ nombre = $_.DisplayName; version = $_.DisplayVersion; carpeta = $_.InstallLocation }
        }
    })
    $ejecutables = @(foreach ($ruta in "$env:ProgramFiles\QlikView\Qv.exe", "${env:ProgramFiles(x86)}\QlikView\Qv.exe") {
        if ($ruta -and (Test-Path $ruta)) {
            $vi = (Get-Item $ruta).VersionInfo
            [ordered]@{ ruta = $ruta; version = $vi.FileVersion; bits = $(if ($ruta -match 'x86') { 32 } else { 64 }) }
        }
    })
    $servicios = @(Get-Seguro {
        Get-CimInstance Win32_Service | Where-Object { $_.Name -match 'Qlik|^QV' -or $_.DisplayName -match 'Qlik' } | ForEach-Object {
            [ordered]@{ nombre = $_.Name; nombreVisible = $_.DisplayName; estado = $_.State; inicio = $_.StartMode; cuenta = $_.StartName }
        }
    } -PorDefecto @() -Que 'servicios Qlik')
    $procesos = @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -match '^(Qv|QVS|QVB|QVDistributionService|QlikView)' } | ForEach-Object { $_.ProcessName } | Sort-Object -Unique)

    # Carpetas de documentos configuradas en QlikView Server (si existe)
    $carpetasServidor = New-Object System.Collections.ArrayList
    foreach ($ini in "$env:ProgramData\QlikTech\QlikViewServer\Settings.ini") {
        if (Test-Path $ini) {
            foreach ($l in (Get-Content $ini -ErrorAction SilentlyContinue)) {
                if ($l -match '^\s*\w*(Directory|Folder|Root)\w*\s*=\s*(.+)$') {
                    foreach ($p in ($Matches[2] -split ';')) { if ($p.Trim()) { [void]$carpetasServidor.Add($p.Trim()) } }
                }
            }
        }
    }

    $tipo = 'No detectado'
    if ($servicios | Where-Object { $_.nombre -match 'QlikviewServer|QVS' }) { $tipo = 'QlikView Server' }
    elseif ($servicios | Where-Object { $_.nombre -match 'Distribution|Publisher|QDS' }) { $tipo = 'QlikView Publisher' }
    elseif ($ejecutables.Count -or ($programas | Where-Object { $_.nombre -match 'QlikView' })) { $tipo = 'QlikView Desktop' }

    Write-Estado $(if ($tipo -ne 'No detectado') { 'OK' } else { 'WARNING' }) "Tipo: $tipo"
    foreach ($p in $programas) { Write-Estado 'INFO' ("Instalado: {0} {1}" -f $p.nombre, $p.version) }
    foreach ($e in $ejecutables) { Write-Estado 'INFO' ("Qv.exe {0} ({1} bits) en {2}" -f $e.version, $e.bits, $e.ruta) }
    foreach ($s in $servicios) { Write-Estado 'INFO' ("Servicio {0}: {1}" -f $s.nombre, $s.estado) }
    if ($tipo -eq 'No detectado') {
        Add-Hallazgo 'qlikview' 'WARNING' 'No se encontró QlikView instalado en esta PC.' 'Confirmar que es la PC correcta (puede estar instalado solo para otro usuario o en otra máquina).'
    }
    return [ordered]@{ tipo = $tipo; programas = $programas; ejecutables = $ejecutables; servicios = $servicios; procesos = $procesos; carpetasServidor = @($carpetasServidor) }
}

# Tareas programadas que recargan documentos (qv.exe /r documento.qvw es lo típico en QlikView Desktop)
function Get-TareasRecarga {
    if (-not (Get-Command Get-ScheduledTask -ErrorAction SilentlyContinue)) { Write-Estado 'INFO' 'Get-ScheduledTask no disponible en este Windows'; return @() }
    $lista = @(Get-ScheduledTask -ErrorAction SilentlyContinue | ForEach-Object {
        $t = $_
        foreach ($a in @($t.Actions)) {
            $texto = "$($a.Execute) $($a.Arguments)"
            if ($texto -match '(?i)qv\.exe|\.qvw|qlik') {
                $info = Get-Seguro { Get-ScheduledTaskInfo -TaskName $t.TaskName -TaskPath $t.TaskPath } -Que 'ScheduledTaskInfo'
                [ordered]@{
                    tarea = "$($t.TaskPath)$($t.TaskName)"; estado = [string]$t.State; usuario = $t.Principal.UserId
                    ejecuta = $a.Execute; argumentos = (Protect-Texto $a.Arguments)
                    ultimaEjecucion = $(if ($info -and $info.LastRunTime) { $info.LastRunTime.ToString('s') } else { $null })
                    ultimoResultado = $(if ($info) { $info.LastTaskResult } else { $null })
                    proximaEjecucion = $(if ($info -and $info.NextRunTime) { $info.NextRunTime.ToString('s') } else { $null })
                }
            }
        }
    })
    foreach ($t in $lista) { Write-Estado 'OK' ("Tarea {0}: {1} {2} (última: {3})" -f $t.tarea, $t.ejecuta, $t.argumentos, $t.ultimaEjecucion) }
    if (-not $lista.Count) { Write-Estado 'INFO' 'No hay tareas programadas que recarguen QlikView en esta PC' }
    return $lista
}

# ============================================================================
# 2. ODBC
# ============================================================================

function Get-Odbc {
    $drivers = New-Object System.Collections.ArrayList
    foreach ($par in @(@{ c = 'HKLM:\SOFTWARE\ODBC\ODBCINST.INI\ODBC Drivers'; b = 64 }, @{ c = 'HKLM:\SOFTWARE\WOW6432Node\ODBC\ODBCINST.INI\ODBC Drivers'; b = 32 })) {
        $props = Get-ItemProperty -Path $par.c -ErrorAction SilentlyContinue
        if ($props) {
            $props.PSObject.Properties | Where-Object { $_.Name -notlike 'PS*' } | ForEach-Object {
                [void]$drivers.Add([ordered]@{ nombre = $_.Name; bits = $par.b; postgres = ($_.Name -match 'PostgreSQL') })
            }
        }
    }
    $permitidos = @('Servername', 'Server', 'Host', 'Hostname', 'Port', 'Database', 'Username', 'UID', 'Description', 'SSLmode', 'ReadOnly')
    $dsns = New-Object System.Collections.ArrayList
    foreach ($f in @(@{ c = 'HKLM:\SOFTWARE\ODBC\ODBC.INI'; t = 'Sistema'; b = 64 }, @{ c = 'HKLM:\SOFTWARE\WOW6432Node\ODBC\ODBC.INI'; t = 'Sistema'; b = 32 }, @{ c = 'HKCU:\SOFTWARE\ODBC\ODBC.INI'; t = 'Usuario'; b = 0 })) {
        $mapa = Get-ItemProperty -Path (Join-Path $f.c 'ODBC Data Sources') -ErrorAction SilentlyContinue
        Get-ChildItem -Path $f.c -ErrorAction SilentlyContinue | Where-Object { $_.PSChildName -ne 'ODBC Data Sources' } | ForEach-Object {
            $nombre = $_.PSChildName
            $vals = Get-ItemProperty -Path $_.PSPath -ErrorAction SilentlyContinue
            $d = [ordered]@{ nombre = $nombre; tipo = $f.t; bits = $(if ($f.b) { $f.b } else { 'segun proceso' }); driver = $(if ($mapa) { $mapa.$nombre } else { $null }) }
            foreach ($campo in $permitidos) { if ($vals -and $vals.PSObject.Properties[$campo]) { $d[$campo.ToLower()] = [string]$vals.$campo } }
            $d.postgres = [bool](($d.driver -match 'PostgreSQL') -or ($vals -and [string]$vals.Driver -match 'psqlodbc'))
            $d.servidorEfectivo = @($d.servername, $d.server, $d.host, $d.hostname) | Where-Object { $_ } | Select-Object -First 1
            [void]$dsns.Add($d)
        }
    }
    foreach ($d in $drivers | Where-Object { $_.postgres }) { Write-Estado 'OK' ("Driver ODBC: {0} ({1} bits)" -f $d.nombre, $d.bits) }
    foreach ($d in $dsns) { Write-Estado 'INFO' ("DSN {0} [{1}, {2} bits] {3} -> {4}:{5} base={6} usuario={7}" -f $d.nombre, $d.tipo, $d.bits, $d.driver, $d.servidorEfectivo, $d.port, $d.database, $(if ($d.username) { $d.username } else { $d.uid })) }
    if (-not $dsns.Count) { Write-Estado 'INFO' 'No hay DSN ODBC configurados (QlikView puede conectarse con cadena de conexión completa u OLE DB)' }
    return [ordered]@{ drivers = @($drivers); dsn = @($dsns) }
}

# ============================================================================
# 3. Búsqueda de archivos de QlikView
# ============================================================================

function Get-RaicesBusqueda {
    param($CarpetasServidor, $Tareas)
    $raices = New-Object System.Collections.ArrayList
    $agregar = { param($ruta, $prof) if ($ruta -and -not ($raices | Where-Object { $_.ruta -eq $ruta })) { [void]$raices.Add(@{ ruta = $ruta; profundidad = $prof }) } }
    foreach ($c in $Carpetas) { & $agregar $c 8 }
    if ($SoloCarpetas) { return $raices }
    foreach ($c in $CarpetasServidor) { & $agregar $c 8 }
    foreach ($t in $Tareas) {
        if ($t.argumentos -match '"?([A-Za-z]:\\[^"]+?\.qvw|\\\\[^"]+?\.qvw)"?') { & $agregar (Split-Path $Matches[1]) 3 }
    }
    & $agregar "$env:ProgramData\QlikTech" 6
    & $agregar (Join-Path $env:SystemDrive 'Users') 7
    # Raíz de cada disco fijo y de red (sin Windows/Program Files/Users, que se tratan aparte)
    $discos = @(Get-Seguro { Get-CimInstance Win32_LogicalDisk | Where-Object { $_.DriveType -in 3, 4 } } -PorDefecto @() -Que 'discos')
    foreach ($d in $discos) { & $agregar ($d.DeviceID + '\') $(if ($d.DriveType -eq 4) { 3 } else { 5 }) }
    return $raices
}

function Find-ArchivosQlik {
    param($Raices)
    $extensiones = @{ '.qvw' = 'documento'; '.qvd' = 'datos'; '.qvs' = 'script'; '.qvx' = 'datos-qvx'; '.qvf' = 'qlik-sense' }
    $omitir = '^(Windows|Program Files|Program Files \(x86\)|\$Recycle\.Bin|System Volume Information|Recovery|PerfLogs|AppData|node_modules|\.git|Microsoft|WinSxS)$'
    $encontrados = New-Object System.Collections.ArrayList
    $proyectos = New-Object System.Collections.ArrayList
    $reloj = [Diagnostics.Stopwatch]::StartNew()
    $visitados = @{}
    $cortado = $false
    foreach ($r in $Raices) {
        if (-not (Test-Path -LiteralPath $r.ruta)) { continue }
        Write-Estado 'INFO' ("Buscando en {0} (profundidad {1})" -f $r.ruta, $r.profundidad)
        $pila = New-Object System.Collections.Stack
        $pila.Push(@{ dir = (Get-Item -LiteralPath $r.ruta).FullName; nivel = 0 })
        while ($pila.Count -gt 0) {
            if ($reloj.Elapsed.TotalSeconds -gt $TiempoBusqueda -or $encontrados.Count -ge $MaxArchivos) { $cortado = $true; break }
            $actual = $pila.Pop()
            if ($visitados[$actual.dir]) { continue }
            $visitados[$actual.dir] = $true
            try {
                $di = New-Object IO.DirectoryInfo $actual.dir
                foreach ($f in $di.GetFiles()) {
                    $tipo = $extensiones[$f.Extension.ToLower()]
                    if ($tipo) {
                        [void]$encontrados.Add([ordered]@{ ruta = $f.FullName; tipo = $tipo; mb = (Format-MB $f.Length); modificado = $f.LastWriteTime.ToString('s'); horasDesdeModificacion = [math]::Round(((Get-Date) - $f.LastWriteTime).TotalHours, 1) })
                    }
                }
                if ($actual.nivel -lt $r.profundidad) {
                    foreach ($sub in $di.GetDirectories()) {
                        if (($sub.Attributes -band [IO.FileAttributes]::ReparsePoint) -or ($sub.Name -match $omitir)) { continue }
                        # Carpetas "-prj" de QlikView: guardan el script de carga en texto
                        if ($sub.Name -match '-prj$') {
                            $ls = Join-Path $sub.FullName 'LoadScript.txt'
                            if (Test-Path -LiteralPath $ls) { [void]$proyectos.Add($ls) }
                        }
                        $pila.Push(@{ dir = $sub.FullName; nivel = $actual.nivel + 1 })
                    }
                }
            } catch { }   # carpetas sin permiso: se saltean
        }
        if ($cortado) { break }
    }
    if ($cortado) {
        Add-Hallazgo 'busqueda' 'WARNING' "La búsqueda se cortó por tiempo o cantidad ($($encontrados.Count) archivos, $([math]::Round($reloj.Elapsed.TotalSeconds)) s)." 'Si faltan documentos, volver a correr con -Carpetas <carpeta de QlikView> -SoloCarpetas.'
    }
    $porTipo = $encontrados | Group-Object { $_.tipo } | ForEach-Object { "$($_.Count) $($_.Name)" }
    Write-Estado $(if ($encontrados.Count) { 'OK' } else { 'WARNING' }) ("Encontrados: " + $(if ($porTipo) { $porTipo -join ', ' } else { 'ningún archivo de QlikView' }))
    return [ordered]@{ archivos = @($encontrados); scriptsProyecto = @($proyectos); segundos = [math]::Round($reloj.Elapsed.TotalSeconds, 1); cortado = $cortado }
}

# ============================================================================
# 4. Análisis de QVD y scripts
# ============================================================================

# Lee solo la cabecera XML del .qvd (los datos vienen después, en binario; no se leen).
function Read-CabeceraQvd {
    param([string]$Ruta)
    $fs = [IO.File]::Open($Ruta, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    try {
        $ms = New-Object IO.MemoryStream
        $buf = New-Object byte[] 65536
        $texto = $null
        $fin = -1
        while ($ms.Length -lt 8MB) {
            $n = $fs.Read($buf, 0, $buf.Length)
            if ($n -le 0) { break }
            $ms.Write($buf, 0, $n)
            $texto = [Text.Encoding]::UTF8.GetString($ms.ToArray())
            $fin = $texto.IndexOf('</QvdTableHeader>')
            if ($fin -ge 0) { break }
        }
        if ($fin -lt 0) { throw 'No se encontró la cabecera QVD' }
        $inicio = $texto.IndexOf('<QvdTableHeader')
        [xml]$xml = $texto.Substring($inicio, $fin + '</QvdTableHeader>'.Length - $inicio)
        $h = $xml.QvdTableHeader
        $linaje = @(foreach ($li in @($h.Lineage.LineageInfo)) {
            if (-not $li) { continue }
            $disc = Protect-Texto ([string]$li.Discriminator)
            $sql = Protect-Texto ([string]$li.Statement)
            if ($sql.Length -gt 4000) { $sql = $sql.Substring(0, 4000) + ' ...(recortado)' }
            [ordered]@{ origen = $disc; sentencia = $sql; conexion = (Get-DestinoConexion $disc) }
        })
        return [ordered]@{
            tabla           = [string]$h.TableName
            registros       = [long]$h.NoOfRecords
            creadoUtc       = [string]$h.CreateUtcTime
            documentoOrigen = [string]$h.CreatorDoc
            campos          = @($h.Fields.QvdFieldHeader | ForEach-Object { [string]$_.FieldName })
            linaje          = $linaje
        }
    } finally { $fs.Close() }
}

# Del texto de un script de carga extrae las conexiones y las tablas que lee con SQL.
function Read-ScriptCarga {
    param([string]$Ruta)
    $fi = Get-Item -LiteralPath $Ruta
    if ($fi.Length -gt 5MB) { throw 'Archivo demasiado grande' }
    $texto = [IO.File]::ReadAllText($Ruta)
    $conexiones = @(([regex]::Matches($texto, '(?im)^[^/\r\n]*\b(?:ODBC|OLEDB|CUSTOM|LIB)\s+CONNECT[^\r\n]*')) | ForEach-Object {
        $linea = Protect-Texto $_.Value.Trim()
        [ordered]@{ linea = $linea; conexion = (Get-DestinoConexion $linea) }
    })
    $tablas = @(([regex]::Matches($texto, '(?is)\bSQL\s+SELECT\b.*?\bFROM\s+([\w\."\[\]]+)')) | ForEach-Object { $_.Groups[1].Value.Trim('"[]') } | Sort-Object -Unique)
    $qvdUsados = @(([regex]::Matches($texto, '(?i)(?:STORE\b[^;]*?\bINTO|FROM)\s*\[?([^\]\s;]+\.qvd)')) | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique)
    return [ordered]@{ ruta = $Ruta; conexiones = $conexiones; tablasSql = $tablas; qvdLeidosOGuardados = $qvdUsados }
}

function Get-AnalisisQlik {
    param($Busqueda)
    $qvds = @($Busqueda.archivos | Where-Object { $_.tipo -eq 'datos' } | Sort-Object { $_.horasDesdeModificacion } | Select-Object -First $MaxQvd)
    $detalle = New-Object System.Collections.ArrayList
    foreach ($q in $qvds) {
        $cab = Get-Seguro { Read-CabeceraQvd $q.ruta } -Que "qvd $($q.ruta)"
        $item = [ordered]@{ ruta = $q.ruta; mb = $q.mb; modificado = $q.modificado; horasDesdeModificacion = $q.horasDesdeModificacion }
        if ($cab) { foreach ($k in $cab.Keys) { $item[$k] = $cab[$k] } }
        [void]$detalle.Add($item)
    }
    $scripts = New-Object System.Collections.ArrayList
    foreach ($s in @($Busqueda.archivos | Where-Object { $_.tipo -eq 'script' } | ForEach-Object { $_.ruta }) + @($Busqueda.scriptsProyecto)) {
        $r = Get-Seguro { Read-ScriptCarga $s } -Que "script $s"
        if ($r) { [void]$scripts.Add($r) }
    }

    # Resumen de orígenes: cada conexión distinta, con las tablas que se cargan por ella
    $origenes = @{}
    foreach ($q in $detalle) {
        foreach ($l in @($q.linaje)) {
            if (-not $l -or -not $l.conexion) { continue }
            $clave = "$($l.conexion.tipo)|$($l.conexion.dsn)|$($l.conexion.servidor)|$($l.conexion.puerto)|$($l.conexion.base)"
            if (-not $origenes[$clave]) { $origenes[$clave] = [ordered]@{ conexion = $l.conexion; qvd = New-Object System.Collections.ArrayList; ejemploSql = $l.sentencia } }
            [void]$origenes[$clave].qvd.Add($q.tabla)
        }
    }
    foreach ($s in $scripts) {
        foreach ($c in @($s.conexiones)) {
            if (-not $c.conexion) { continue }
            $clave = "$($c.conexion.tipo)|$($c.conexion.dsn)|$($c.conexion.servidor)|$($c.conexion.puerto)|$($c.conexion.base)"
            if (-not $origenes[$clave]) { $origenes[$clave] = [ordered]@{ conexion = $c.conexion; qvd = New-Object System.Collections.ArrayList; ejemploSql = $null } }
        }
    }
    $listaOrigenes = @($origenes.Values | ForEach-Object { [ordered]@{ conexion = $_.conexion; tablasQvd = @($_.qvd | Sort-Object -Unique); ejemploSql = $_.ejemploSql } })

    foreach ($q in ($detalle | Select-Object -First 25)) {
        $o = $q.linaje | Where-Object { $_.conexion } | Select-Object -First 1
        $desde = $(if ($o) { "<- $(@($o.conexion.dsn, $o.conexion.servidor) | Where-Object { $_ } | Select-Object -First 1)" } else { '' })
        Write-Estado 'INFO' ("QVD {0}: {1} registros, hace {2} h {3}" -f $q.tabla, $q.registros, $q.horasDesdeModificacion, $desde)
    }
    foreach ($o in $listaOrigenes) {
        $c = $o.conexion
        Write-Estado 'OK' ("Origen de datos: {0} DSN={1} servidor={2}:{3} base={4} ({5} tablas)" -f $c.tipo, $c.dsn, $c.servidor, $c.puerto, $c.base, $o.tablasQvd.Count)
    }
    if (-not $listaOrigenes.Count -and $detalle.Count) {
        Add-Hallazgo 'qlikview' 'WARNING' 'Los QVD no muestran de qué base salen (sin lineage).' 'Abrir el .qvw en QlikView, Ctrl+E (editor de script) y copiar las líneas CONNECT, o guardar el script (Archivo > Guardar todo el script) como .qvs en reports\.'
    }
    return [ordered]@{ qvd = @($detalle); scripts = @($scripts); origenes = $listaOrigenes }
}

# ============================================================================
# 5. Conectividad desde esta PC
# ============================================================================

function Test-Tcp {
    param([string]$Servidor, [int]$Puerto)
    $tcp = New-Object System.Net.Sockets.TcpClient
    try {
        $ar = $tcp.BeginConnect($Servidor, $Puerto, $null, $null)
        return ($ar.AsyncWaitHandle.WaitOne($TimeoutMs) -and $tcp.Connected)
    } catch { return $false } finally { $tcp.Close() }
}

function Get-Conectividad {
    param($Odbc, $Analisis)
    # Servidores a probar: los de los DSN PostgreSQL y los que aparecen en el lineage/scripts
    $destinos = @{}
    foreach ($d in @($Odbc.dsn | Where-Object { $_.postgres -and $_.servidorEfectivo })) {
        $destinos["$($d.servidorEfectivo):$(if ($d.port) { $d.port } else { 5432 })"] = "DSN $($d.nombre)"
    }
    foreach ($o in @($Analisis.origenes)) {
        $c = $o.conexion
        $srv = $c.servidor
        $pto = $c.puerto
        if (-not $srv -and $c.dsn) {
            $dsn = $Odbc.dsn | Where-Object { $_.nombre -eq $c.dsn } | Select-Object -First 1
            if ($dsn) { $srv = $dsn.servidorEfectivo; if (-not $pto -and $dsn.port) { $pto = $dsn.port } }
        }
        if ($srv) { $destinos["${srv}:$(if ($pto) { $pto } else { 5432 })"] = "QlikView ($($c.tipo))" }
    }
    $bd = @(foreach ($k in $destinos.Keys) {
        $srv = $k.Substring(0, $k.LastIndexOf(':'))
        $pto = [int]$k.Substring($k.LastIndexOf(':') + 1)
        $ok = Test-Tcp $srv $pto
        Write-Estado $(if ($ok) { 'OK' } else { 'ERROR' }) ("Base {0} ({1}): {2}" -f $k, $destinos[$k], $(if ($ok) { 'responde desde esta PC' } else { 'NO responde' }))
        [ordered]@{ servidor = $srv; puerto = $pto; visto = $destinos[$k]; tcp = $(if ($ok) { 'OK' } else { 'ERROR' }) }
    })

    $google = @()
    if (-not $SinRed) {
        Get-Seguro { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } -Que 'TLS 1.2' | Out-Null
        $google = @(foreach ($h in 'oauth2.googleapis.com', 'firestore.googleapis.com', 'nodejs.org') {
            $estado = 'ERROR'; $detalle = $null
            try {
                $req = [System.Net.HttpWebRequest]::Create("https://$h/")
                $req.Timeout = $TimeoutMs * 2; $req.AllowAutoRedirect = $false
                try { $req.GetResponse().Close(); $estado = 'OK' }
                catch {
                    $ex = $_.Exception
                    while ($ex -and -not ($ex -is [System.Net.WebException])) { $ex = $ex.InnerException }
                    if ($ex -and $ex.Response) { $estado = 'OK' } elseif ($ex) { $detalle = $ex.Status.ToString() } else { $detalle = $_.Exception.Message }
                }
            } catch { $detalle = $_.Exception.Message }
            Write-Estado $estado ("HTTPS {0} {1}" -f $h, $detalle)
            [ordered]@{ host = $h; estado = $estado; detalle = $detalle }
        })
    }
    return [ordered]@{ basesDeDatos = $bd; internet = $google }
}

# ============================================================================
# 6. Conclusiones
# ============================================================================

function Get-Conclusiones {
    param($R)
    $rec = New-Object System.Collections.ArrayList
    $bdOk = @($R.conectividad.basesDeDatos | Where-Object { $_.tcp -eq 'OK' })
    $googleOk = -not $R.sinRed -and -not ($R.conectividad.internet | Where-Object { $_.host -match 'googleapis' -and $_.estado -ne 'OK' })
    $qvdFrescos = @($R.analisis.qvd | Where-Object { $_.horasDesdeModificacion -le 26 })
    $pgOrigen = @($R.analisis.origenes | Where-Object { $_.conexion.driver -match 'PostgreSQL|psql' -or $_.conexion.puerto -eq 5432 })
    $dsnPg = @($R.odbc.dsn | Where-Object { $_.postgres })

    $opciones = New-Object System.Collections.ArrayList
    if ($bdOk.Count) {
        [void]$opciones.Add([ordered]@{ opcion = 'A'; viable = $true; descripcion = "Leer directo de PostgreSQL desde esta PC ($(($bdOk | ForEach-Object { "$($_.servidor):$($_.puerto)" }) -join ', ')), igual que QlikView." })
        foreach ($d in $dsnPg) { [void]$rec.Add("Probar login con el mismo DSN que usa QlikView: diagnostic\test-postgres.ps1 -Dsn `"$($d.nombre)`" -Usuario <usuario> -Explorar") }
    } else {
        [void]$opciones.Add([ordered]@{ opcion = 'A'; viable = $false; descripcion = 'Leer directo de PostgreSQL desde esta PC: no se encontró una base que responda.' })
    }
    if ($qvdFrescos.Count) {
        [void]$opciones.Add([ordered]@{ opcion = 'B'; viable = $true; descripcion = "Leer los .qvd que QlikView actualiza ($($qvdFrescos.Count) modificados en las últimas 26 h). Sirve si PostgreSQL no es accesible, pero los datos tienen el atraso de la recarga de QlikView." })
    } elseif (@($R.analisis.qvd).Count) {
        [void]$opciones.Add([ordered]@{ opcion = 'B'; viable = $false; descripcion = 'Hay .qvd, pero ninguno se actualizó en las últimas 26 h.' })
    }
    if (-not $R.sinRed) {
        if ($googleOk) { [void]$rec.Add('Esta PC llega a las APIs de Google: el sincronizador podría correr acá.') }
        else { Add-Hallazgo 'internet' 'ERROR' 'Esta PC no llega a las APIs de Google.' 'El sincronizador no podría enviar datos desde esta PC sin una excepción en el firewall/proxy.' }
    }
    if ($R.sistema.tipo -eq 'Workstation') {
        [void]$rec.Add('Es una PC (no un servidor): si se usa para sincronizar, tiene que quedar prendida y sin suspenderse. Preferible instalar el sincronizador en el servidor de PostgreSQL si tiene Internet.')
    }
    if ($pgOrigen.Count -eq 0 -and @($R.analisis.origenes).Count) {
        [void]$rec.Add('QlikView no parece leer de PostgreSQL directamente: revisar los orígenes (puede ser SQL Server, archivos u otra base).')
    }
    if (-not @($R.analisis.origenes).Count) {
        [void]$rec.Add('Para ver la conexión exacta: abrir el documento en QlikView, Ctrl+E, y copiar las líneas CONNECT (sin la contraseña).')
    }
    [void]$rec.Add('Compartir reports\diagnostico-qlikview-*.json: tiene las tablas y consultas SQL que usa QlikView, que sirven de base para definir qué sincronizar.')

    $estados = @($script:Hallazgos | ForEach-Object { $_.estado })
    $general = $(if ($estados -contains 'ERROR') { 'ERROR' } elseif ($estados -contains 'WARNING') { 'WARNING' } else { 'OK' })
    return [ordered]@{ estadoGeneral = $general; opciones = @($opciones); recomendaciones = @($rec) }
}

function Write-Resumen {
    param($R, [string]$Ruta)
    $s = New-Object System.Text.StringBuilder
    $L = { param($t) [void]$s.AppendLine($t) }
    & $L 'FORJA DATA BRIDGE - DIAGNÓSTICO DE LA PC CON QLIKVIEW'
    & $L ("Fecha: {0}   Equipo: {1}   Estado general: {2}" -f $R.fecha, $R.sistema.equipo, $R.estadoGeneral)
    & $L ''
    & $L '--- QLIKVIEW ---'
    & $L ("Tipo: {0}" -f $R.qlikview.tipo)
    foreach ($e in $R.qlikview.ejecutables) { & $L ("Qv.exe {0} ({1} bits)" -f $e.version, $e.bits) }
    foreach ($t in $R.tareasRecarga) { & $L ("Recarga programada: {0} -> {1} {2} (última {3}, resultado {4})" -f $t.tarea, $t.ejecuta, $t.argumentos, $t.ultimaEjecucion, $t.ultimoResultado) }
    & $L ''
    & $L '--- CÓMO SE CONECTA ---'
    foreach ($d in $R.odbc.dsn) { & $L ("DSN {0} ({1} bits): {2} -> {3}:{4} base={5}" -f $d.nombre, $d.bits, $d.driver, $d.servidorEfectivo, $d.port, $d.database) }
    foreach ($o in $R.analisis.origenes) {
        $c = $o.conexion
        & $L ("Origen usado por QlikView: {0} DSN={1} servidor={2}:{3} base={4}" -f $c.tipo, $c.dsn, $c.servidor, $c.puerto, $c.base)
        if ($o.tablasQvd.Count) { & $L ("  Tablas generadas: {0}" -f ($o.tablasQvd -join ', ')) }
        if ($o.ejemploSql) { & $L ("  SQL de ejemplo: {0}" -f (($o.ejemploSql -replace '\s+', ' ').Substring(0, [math]::Min(300, ($o.ejemploSql -replace '\s+', ' ').Length)))) }
    }
    if (-not @($R.analisis.origenes).Count) { & $L 'No se pudo determinar el origen desde los archivos.' }
    & $L ''
    & $L '--- ARCHIVOS ---'
    foreach ($g in ($R.busqueda.archivos | Group-Object { $_.tipo })) { & $L ("{0}: {1}" -f $g.Name, $g.Count) }
    foreach ($q in ($R.analisis.qvd | Select-Object -First 30)) { & $L ("QVD {0,-30} {1,10} registros  hace {2} h  {3}" -f $q.tabla, $q.registros, $q.horasDesdeModificacion, $q.ruta) }
    foreach ($d in ($R.busqueda.archivos | Where-Object { $_.tipo -eq 'documento' } | Select-Object -First 20)) { & $L ("QVW {0}  (modificado {1})" -f $d.ruta, $d.modificado) }
    & $L ''
    & $L '--- CONECTIVIDAD DESDE ESTA PC ---'
    foreach ($b in $R.conectividad.basesDeDatos) { & $L ("{0,-6} base {1}:{2} ({3})" -f $b.tcp, $b.servidor, $b.puerto, $b.visto) }
    foreach ($i in $R.conectividad.internet) { & $L ("{0,-6} {1} {2}" -f $i.estado, $i.host, $i.detalle) }
    & $L ''
    & $L '--- ¿SE PUEDEN OBTENER LOS DATOS DESDE ESTA PC? ---'
    foreach ($o in $R.opciones) { & $L ("{0} Opción {1}: {2}" -f $(if ($o.viable) { 'OK   ' } else { 'NO   ' }), $o.opcion, $o.descripcion) }
    if (-not @($R.opciones).Count) { & $L 'No hay datos suficientes para decidirlo.' }
    & $L ''
    & $L '--- PROBLEMAS ---'
    $prob = @($R.hallazgos | Where-Object { $_.estado -ne 'OK' })
    if (-not $prob.Count) { & $L 'Ninguno.' }
    foreach ($h in $prob) { & $L ("[{0}] {1}" -f $h.estado, $h.mensaje); if ($h.recomendacion) { & $L ("        -> {0}" -f $h.recomendacion) } }
    & $L ''
    & $L '--- PRÓXIMOS PASOS ---'
    $n = 1
    foreach ($r in $R.recomendaciones) { & $L ("{0}. {1}" -f $n, $r); $n++ }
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
Write-Host "Forja Data Bridge - Diagnóstico de la PC con QlikView v$script:Version (solo lectura)" -ForegroundColor White
Write-Host 'No se instala ni se modifica nada. El reporte queda solo en este equipo.' -ForegroundColor Gray

$reporte = [ordered]@{
    herramienta   = [ordered]@{ nombre = 'forja-data-bridge/diagnostico-qlikview'; version = $script:Version }
    fecha         = $script:Inicio.ToString('yyyy-MM-ddTHH:mm:sszzz')
    estadoGeneral = 'UNKNOWN'
    sinRed        = [bool]$SinRed
}
$reporte.sistema = Invoke-Seccion 'Equipo' {
    $os = Get-Seguro { Get-CimInstance Win32_OperatingSystem } -Que 'os'
    $info = [ordered]@{
        equipo = $env:COMPUTERNAME
        usuario = ('{0}\{1}' -f [Environment]::UserDomainName, [Environment]::UserName)
        sistemaOperativo = $(if ($os) { $os.Caption.Trim() } else { $null })
        tipo = $(if ($os) { switch ([int]$os.ProductType) { 1 { 'Workstation' } default { 'Server' } } } else { $null })
        esAdministrador = (Get-Seguro { ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator) } -Que 'admin')
    }
    Write-Estado 'INFO' ("{0} | {1} | {2} | admin: {3}" -f $info.equipo, $info.sistemaOperativo, $info.usuario, $info.esAdministrador)
    $info
}
$reporte.qlikview = Invoke-Seccion 'QlikView' { Get-InstalacionQlik }
$reporte.tareasRecarga = @(Invoke-Seccion 'Recargas programadas' { Get-TareasRecarga })
$reporte.odbc = Invoke-Seccion 'ODBC' { Get-Odbc }
$reporte.busqueda = Invoke-Seccion 'Archivos de QlikView' {
    Find-ArchivosQlik (Get-RaicesBusqueda $reporte.qlikview.carpetasServidor $reporte.tareasRecarga)
}
$reporte.analisis = Invoke-Seccion 'Origen de los datos (QVD y scripts)' { Get-AnalisisQlik $reporte.busqueda }
$reporte.conectividad = Invoke-Seccion 'Conectividad desde esta PC' { Get-Conectividad $reporte.odbc $reporte.analisis }

$conc = Get-Seguro { Get-Conclusiones $reporte } -PorDefecto ([ordered]@{ estadoGeneral = 'UNKNOWN'; opciones = @(); recomendaciones = @() }) -Que 'conclusiones'
$reporte.estadoGeneral = $conc.estadoGeneral
$reporte.opciones = $conc.opciones
$reporte.recomendaciones = $conc.recomendaciones
$reporte.hallazgos = @($script:Hallazgos)
$reporte.erroresInternos = @($script:ErroresInternos)
$reporte.duracionSegundos = [math]::Round(((Get-Date) - $script:Inicio).TotalSeconds, 1)

$carpeta = Get-CarpetaSalida
$equipo = $(if ($env:COMPUTERNAME) { $env:COMPUTERNAME } else { 'equipo' })
$sello = $script:Inicio.ToString('yyyyMMdd-HHmmss')
$rutaJson = Join-Path $carpeta "diagnostico-qlikview-$equipo-$sello.json"
$rutaTxt = Join-Path $carpeta "resumen-qlikview-$equipo-$sello.txt"
[IO.File]::WriteAllText($rutaJson, (Protect-Texto ($reporte | ConvertTo-Json -Depth 12)), (New-Object System.Text.UTF8Encoding $false))
Write-Resumen $reporte $rutaTxt

# Mostrar el resumen en la terminal
Write-Host ''
Write-Host '================ RESUMEN ================' -ForegroundColor Cyan
foreach ($linea in (Get-Content $rutaTxt -Encoding UTF8)) {
    $color = 'Gray'
    if ($linea -match '^---') { $color = 'Cyan' }
    elseif ($linea -match '^\[ERROR\]|^ERROR |^NO ') { $color = 'Red' }
    elseif ($linea -match '^\[WARNING\]') { $color = 'Yellow' }
    elseif ($linea -match '^OK ') { $color = 'Green' }
    Write-Host $linea -ForegroundColor $color
}
Write-Host ''
Write-Host "Reporte JSON : $rutaJson"
Write-Host "Resumen      : $rutaTxt"
Write-Host ''
if ($AbrirCarpeta) { Get-Seguro { Start-Process explorer.exe $carpeta } -Que 'abrir carpeta' | Out-Null }
exit 0
