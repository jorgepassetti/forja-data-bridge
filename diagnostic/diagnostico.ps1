<#
.SYNOPSIS
  Forja Data Bridge - Diagnóstico de servidor Windows (SOLO LECTURA).

.DESCRIPTION
  Releva sistema, herramientas, PostgreSQL, ODBC/QlikView, red, proxy, firewall y
  servicios, y genera dos archivos en la carpeta reports\:
    - diagnostico-EQUIPO-FECHA.json  (para analizar con Claude Code)
    - resumen-EQUIPO-FECHA.txt       (para leer)

  Qué NO hace: no instala nada, no cambia configuraciones, no abre puertos, no
  modifica PostgreSQL, no lee contraseñas y no envía el reporte a ningún lado.
  Lo único que "sale" del equipo son conexiones HTTPS de prueba a sitios públicos
  (google.com, github.com, nodejs.org y APIs de Google), que se pueden omitir con -SinRed.

  Compatible con Windows PowerShell 5.1 (Windows Server 2016+ / Windows 10+, o
  Server 2012 R2 con WMF 5.1).

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\diagnostico.ps1
.EXAMPLE
  .\diagnostico.ps1 -SinRed            # sin pruebas de Internet
#>
[CmdletBinding()]
param(
    # Carpeta donde guardar los reportes (por defecto ..\reports)
    [string]$Salida,
    # Sitios a probar por HTTPS
    [string[]]$Destinos = @('google.com', 'github.com', 'nodejs.org', 'registry.npmjs.org', 'oauth2.googleapis.com', 'firestore.googleapis.com'),
    # Timeout de cada prueba de red, en milisegundos
    [int]$TimeoutMs = 5000,
    # No hacer ninguna prueba de red hacia Internet
    [switch]$SinRed,
    # Abrir la carpeta de reportes al terminar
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

# Registra un hallazgo (problema o recomendación) y lo muestra en consola.
function Add-Hallazgo {
    param([string]$Area, [string]$Estado, [string]$Mensaje, [string]$Recomendacion = '')
    [void]$script:Hallazgos.Add([ordered]@{ area = $Area; estado = $Estado; mensaje = $Mensaje; recomendacion = $Recomendacion })
    Write-Estado $Estado $Mensaje
}

# Ejecuta un bloque y, si falla, devuelve un valor por defecto sin cortar el diagnóstico.
function Get-Seguro {
    param([scriptblock]$Bloque, $PorDefecto = $null, [string]$Que = '')
    try { & $Bloque }
    catch {
        [void]$script:ErroresInternos.Add([ordered]@{ comprobacion = $Que; error = (Protect-Texto $_.Exception.Message) })
        $PorDefecto
    }
}

# Ejecuta una sección completa; una sección que falla queda como UNKNOWN y se sigue con la próxima.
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

# Oculta credenciales que pudieran aparecer en textos (proxies, cadenas de conexión, etc.)
function Protect-Texto {
    param([string]$Texto)
    if ([string]::IsNullOrEmpty($Texto)) { return $Texto }
    $t = $Texto -replace '(?i)((password|passwd|pwd|secret|token|apikey|api_key)\s*[=:]\s*)[^;,"\s]+', '$1***'
    $t = $t -replace '(//)[^/\s:@]+:[^@\s/]+@', '$1***:***@'
    return $t
}

# Ejecuta un programa externo con timeout y devuelve código + salida (nunca cuelga el diagnóstico).
function Invoke-Externo {
    param([string]$Exe, [string]$Argumentos = '', [int]$Timeout = 15000)
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    if ($Exe -match '\.(cmd|bat)$') {
        $psi.FileName = "$env:SystemRoot\System32\cmd.exe"
        $psi.Arguments = '/d /c ""' + $Exe + '" ' + $Argumentos + '"'
    } else {
        $psi.FileName = $Exe
        $psi.Arguments = $Argumentos
    }
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $p = [System.Diagnostics.Process]::Start($psi)
    $out = $p.StandardOutput.ReadToEndAsync()
    $err = $p.StandardError.ReadToEndAsync()
    if (-not $p.WaitForExit($Timeout)) {
        try { $p.Kill() } catch { }
        return [pscustomobject]@{ ok = $false; codigo = $null; salida = ''; timeout = $true }
    }
    return [pscustomobject]@{ ok = ($p.ExitCode -eq 0); codigo = $p.ExitCode; salida = ($out.Result + "`n" + $err.Result).Trim(); timeout = $false }
}

function Format-GB { param($Bytes) if ($null -eq $Bytes) { return $null } [math]::Round([double]$Bytes / 1GB, 1) }

# ============================================================================
# 1. Sistema
# ============================================================================

function Get-InfoSistema {
    $os = Get-Seguro { Get-CimInstance Win32_OperatingSystem } -Que 'Win32_OperatingSystem'
    $cs = Get-Seguro { Get-CimInstance Win32_ComputerSystem } -Que 'Win32_ComputerSystem'
    $esAdmin = Get-Seguro {
        ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    } -Que 'admin'
    $dotnet = Get-Seguro { (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\NET Framework Setup\NDP\v4\Full' -Name Release).Release } -Que '.NET'
    $discos = @(Get-Seguro {
        Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3' | ForEach-Object {
            [ordered]@{ unidad = $_.DeviceID; totalGB = (Format-GB $_.Size); libreGB = (Format-GB $_.FreeSpace) }
        }
    } -PorDefecto @() -Que 'discos')

    $tipo = $null
    if ($os) { $tipo = switch ([int]$os.ProductType) { 1 { 'Workstation' } 2 { 'Domain Controller' } 3 { 'Server' } default { 'Desconocido' } } }

    $info = [ordered]@{
        equipo           = $env:COMPUTERNAME
        usuario          = ('{0}\{1}' -f [Environment]::UserDomainName, [Environment]::UserName)
        esAdministrador  = $esAdmin
        sistemaOperativo = $(if ($os) { $os.Caption.Trim() } else { $null })
        version          = $(if ($os) { $os.Version } else { $null })
        build            = $(if ($os) { $os.BuildNumber } else { $null })
        tipo             = $tipo
        arquitectura     = $(if ($os) { $os.OSArchitecture } else { $env:PROCESSOR_ARCHITECTURE })
        proceso64bits    = [Environment]::Is64BitProcess
        idioma           = (Get-Culture).Name
        zonaHoraria      = (Get-Seguro { [TimeZoneInfo]::Local.Id } -Que 'zona horaria')
        ultimoArranque   = $(if ($os -and $os.LastBootUpTime) { $os.LastBootUpTime.ToString('s') } else { $null })
        enDominio        = $(if ($cs) { [bool]$cs.PartOfDomain } else { $null })
        dominio          = $(if ($cs -and $cs.PartOfDomain) { $cs.Domain } else { $null })
        memoriaGB        = $(if ($cs) { Format-GB $cs.TotalPhysicalMemory } else { $null })
        memoriaLibreGB   = $(if ($os) { [math]::Round($os.FreePhysicalMemory / 1MB, 1) } else { $null })
        powershell       = $PSVersionTable.PSVersion.ToString()
        dotnetRelease    = $dotnet
        modoLenguajePS   = $ExecutionContext.SessionState.LanguageMode.ToString()
        discos           = $discos
    }

    Write-Estado 'INFO' ("{0} | {1} | {2}" -f $info.equipo, $info.sistemaOperativo, $info.arquitectura)
    Write-Estado 'INFO' ("Usuario {0} | Admin: {1} | PowerShell {2}" -f $info.usuario, $esAdmin, $info.powershell)

    if ($esAdmin -eq $false) {
        Add-Hallazgo 'sistema' 'WARNING' 'El diagnóstico corre SIN permisos de administrador: algunos datos (configuración de PostgreSQL, firewall) pueden faltar.' 'Si es posible, repetir con "Ejecutar como administrador". La instalación del sincronizador sí requiere administrador.'
    }
    if ($tipo -eq 'Workstation') {
        Add-Hallazgo 'sistema' 'WARNING' 'El equipo es una PC (no Windows Server).' 'Verificar que no se suspenda ni se apague: si está apagada, no sincroniza.'
    }
    if ($info.modoLenguajePS -ne 'FullLanguage') {
        Add-Hallazgo 'sistema' 'WARNING' "PowerShell está en modo $($info.modoLenguajePS) (AppLocker/WDAC)." 'Hay políticas de seguridad que restringen scripts: hablar con el área de sistemas del cliente.'
    }
    if ($dotnet -and $dotnet -lt 379893) {
        Add-Hallazgo 'sistema' 'WARNING' '.NET Framework anterior a 4.5.2: las pruebas HTTPS pueden fallar por TLS 1.2.' 'No afecta al sincronizador (Node trae su propio TLS).'
    }
    $sistemaLibre = $discos | Where-Object { $_.unidad -eq $env:SystemDrive } | Select-Object -First 1
    if ($sistemaLibre -and $sistemaLibre.libreGB -lt 2) {
        Add-Hallazgo 'sistema' 'WARNING' ("Poco espacio libre en {0}: {1} GB." -f $env:SystemDrive, $sistemaLibre.libreGB) 'El sincronizador necesita ~150 MB más logs.'
    }
    return $info
}

# ============================================================================
# 2. Herramientas y programas instalados
# ============================================================================

function Find-Herramienta {
    param([string]$Nombre, [string]$Comando, [string]$ArgVersion = '--version', [string[]]$RutasExtra = @())
    $ruta = $null
    $cmd = Get-Command $Comando -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) { $ruta = $cmd.Path }
    if (-not $ruta) {
        foreach ($patron in $RutasExtra) {
            $hallado = Get-ChildItem -Path $patron -ErrorAction SilentlyContinue | Sort-Object FullName -Descending | Select-Object -First 1
            if ($hallado) { $ruta = $hallado.FullName; break }
        }
    }
    $r = [ordered]@{ nombre = $Nombre; instalado = [bool]$ruta; ruta = $ruta; version = $null; enPath = [bool]$cmd; nota = $null }
    if ($ruta -and $ruta -match '\\WindowsApps\\') {
        # El "python.exe" de WindowsApps es un acceso directo a la Microsoft Store, no un Python real.
        $r.instalado = $false
        $r.nota = 'Alias de Microsoft Store (no instalado realmente)'
    } elseif ($ruta) {
        $v = Get-Seguro { Invoke-Externo $ruta $ArgVersion 10000 } -Que "version $Nombre"
        if ($v -and $v.timeout) { $r.nota = 'No respondió a la consulta de versión (timeout)' }
        elseif ($v) { $r.version = (($v.salida -split "`r?`n") | Where-Object { $_ } | Select-Object -First 1) }
    }
    $estado = $(if ($r.instalado) { 'OK' } else { 'INFO' })
    $texto = $(if ($r.instalado) { "$Nombre $($r.version)" } else { "$Nombre no encontrado" })
    Write-Estado $estado $texto
    return $r
}

function Get-ProgramasInstalados {
    # Lee la lista de "Programas y características" (solo nombre/versión/editor).
    $patron = 'PostgreSQL|psqlODBC|pgAdmin|Npgsql|Qlik|Node\.js|^Git( version|$| )|Python \d|SQL Server \d|MySQL|MariaDB|Firebird|Oracle|DBeaver|Tango|Bejerman|Flexxus|Holistor|Calipso'
    $claves = @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*',
        'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*'
    )
    $lista = foreach ($clave in $claves) {
        Get-ItemProperty -Path $clave -ErrorAction SilentlyContinue |
            Where-Object { $_.DisplayName -and $_.DisplayName -match $patron } |
            ForEach-Object {
                [ordered]@{ nombre = $_.DisplayName; version = $_.DisplayVersion; editor = $_.Publisher; carpeta = $_.InstallLocation; bits = $(if ($clave -match 'WOW6432') { 32 } else { 64 }) }
            }
    }
    $unicos = @($lista | Sort-Object { $_.nombre } -Unique)
    foreach ($p in $unicos) { Write-Estado 'INFO' ("Instalado: {0} {1}" -f $p.nombre, $p.version) }
    return $unicos
}

# ============================================================================
# 3. ODBC (QlikView suele conectarse a PostgreSQL por ODBC)
# ============================================================================

function Get-InfoOdbc {
    $drivers = New-Object System.Collections.ArrayList
    foreach ($par in @(@{ c = 'HKLM:\SOFTWARE\ODBC\ODBCINST.INI\ODBC Drivers'; b = 64 }, @{ c = 'HKLM:\SOFTWARE\WOW6432Node\ODBC\ODBCINST.INI\ODBC Drivers'; b = 32 })) {
        $props = Get-ItemProperty -Path $par.c -ErrorAction SilentlyContinue
        if ($props) {
            $props.PSObject.Properties | Where-Object { $_.Name -notlike 'PS*' } | ForEach-Object {
                [void]$drivers.Add([ordered]@{ nombre = $_.Name; bits = $par.b; postgres = ($_.Name -match 'PostgreSQL') })
            }
        }
    }

    # DSN configurados: SOLO campos de una lista blanca (nunca contraseñas).
    $permitidos = @('Driver', 'Servername', 'Server', 'Host', 'Hostname', 'Port', 'Database', 'Description', 'SSLmode', 'Protocol', 'ReadOnly')
    $dsns = New-Object System.Collections.ArrayList
    $fuentes = @(
        @{ c = 'HKLM:\SOFTWARE\ODBC\ODBC.INI'; t = 'Sistema'; b = 64 },
        @{ c = 'HKLM:\SOFTWARE\WOW6432Node\ODBC\ODBC.INI'; t = 'Sistema'; b = 32 },
        @{ c = 'HKCU:\SOFTWARE\ODBC\ODBC.INI'; t = 'Usuario'; b = 0 }
    )
    foreach ($f in $fuentes) {
        $mapa = Get-ItemProperty -Path (Join-Path $f.c 'ODBC Data Sources') -ErrorAction SilentlyContinue
        Get-ChildItem -Path $f.c -ErrorAction SilentlyContinue | Where-Object { $_.PSChildName -ne 'ODBC Data Sources' } | ForEach-Object {
            $nombre = $_.PSChildName
            $vals = Get-ItemProperty -Path $_.PSPath -ErrorAction SilentlyContinue
            $d = [ordered]@{ nombre = $nombre; tipo = $f.t; bits = $(if ($f.b) { $f.b } else { 'segun proceso' }); driver = $null }
            if ($mapa -and $mapa.$nombre) { $d.driver = $mapa.$nombre }
            foreach ($campo in $permitidos) {
                if ($vals -and $vals.PSObject.Properties[$campo] -and $campo -ne 'Driver') { $d[$campo.ToLower()] = [string]$vals.$campo }
            }
            $d.postgres = [bool](($d.driver -match 'PostgreSQL') -or ($vals -and [string]$vals.Driver -match 'psqlodbc'))
            [void]$dsns.Add($d)
        }
    }

    $pgDrivers = @($drivers | Where-Object { $_.postgres })
    if ($pgDrivers.Count) { Write-Estado 'OK' ("Drivers ODBC PostgreSQL: " + (($pgDrivers | ForEach-Object { "$($_.nombre) ($($_.bits) bits)" }) -join ', ')) }
    else { Write-Estado 'INFO' 'No hay drivers ODBC de PostgreSQL' }
    foreach ($d in $dsns) {
        $destino = @($d.servername, $d.server, $d.host) | Where-Object { $_ } | Select-Object -First 1
        Write-Estado 'INFO' ("DSN {0} [{1}, {2}] -> {3} {4} base={5}" -f $d.nombre, $d.tipo, $d.bits, $d.driver, $destino, $d.database)
    }
    return [ordered]@{ drivers = @($drivers); dsn = @($dsns) }
}

function Get-InfoQlik {
    $servicios = @(Get-Seguro { Get-CimInstance Win32_Service | Where-Object { $_.Name -match 'Qlik|^QV' -or $_.DisplayName -match 'Qlik' } | ForEach-Object { [ordered]@{ nombre = $_.Name; estado = $_.State; inicio = $_.StartMode } } } -PorDefecto @() -Que 'servicios Qlik')
    $procesos = @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -match '^(Qv|QVS|QVB|qlik)' } | ForEach-Object { $_.ProcessName } | Sort-Object -Unique)
    $carpetas = @("$env:ProgramFiles\QlikView", "${env:ProgramFiles(x86)}\QlikView", "$env:ProgramData\QlikTech") | Where-Object { $_ -and (Test-Path $_) }
    $detectado = ($servicios.Count -gt 0) -or ($procesos.Count -gt 0) -or ($carpetas.Count -gt 0)
    Write-Estado $(if ($detectado) { 'OK' } else { 'INFO' }) $(if ($detectado) { 'QlikView detectado en este equipo' } else { 'QlikView no detectado en este equipo' })
    return [ordered]@{ detectado = $detectado; servicios = $servicios; procesos = $procesos; carpetas = @($carpetas) }
}

# ============================================================================
# 4. PostgreSQL local
# ============================================================================

function Read-ConfPostgres {
    param([string]$DirDatos)
    $r = [ordered]@{ directorioDatos = $DirDatos; legible = $false; postgresqlConf = [ordered]@{}; pgHba = @(); pgVersion = $null; nota = $null }
    try {
        $pv = Join-Path $DirDatos 'PG_VERSION'
        if (Test-Path $pv) { $r.pgVersion = (Get-Content $pv -TotalCount 1).Trim() }
        $conf = Join-Path $DirDatos 'postgresql.conf'
        $claves = 'port|listen_addresses|ssl|password_encryption|max_connections|timezone|log_timezone|shared_buffers'
        foreach ($linea in (Get-Content $conf)) {
            if ($linea -match "^\s*($claves)\s*=\s*('?[^'#]*'?)") { $r.postgresqlConf[$Matches[1]] = $Matches[2].Trim().Trim("'") }
        }
        # pg_hba.conf define quién puede conectarse desde dónde (no contiene contraseñas).
        $hba = Join-Path $DirDatos 'pg_hba.conf'
        $r.pgHba = @(Get-Content $hba | Where-Object { $_ -match '^\s*[^#\s]' } | ForEach-Object {
            $c = ($_ -replace '#.*$', '').Trim() -split '\s+'
            # Solo tipo/base/usuario/dirección/método: las opciones (ej. ldapbindpasswd=) se descartan.
            $metodo = $c | Select-Object -Skip 3 | Where-Object { $_ -match '^(trust|reject|scram-sha-256|md5|password|gss|sspi|ident|peer|ldap|radius|cert|pam|bsd)$' } | Select-Object -First 1
            if ($c[0] -eq 'local') { [ordered]@{ tipo = $c[0]; base = $c[1]; usuario = $c[2]; direccion = $null; metodo = $metodo } }
            else { [ordered]@{ tipo = $c[0]; base = $c[1]; usuario = $c[2]; direccion = $c[3]; metodo = $metodo } }
        })
        $r.legible = $true
    } catch {
        $r.nota = 'Sin permiso para leer la configuración (ejecutar como administrador para verla)'
    }
    return $r
}

function Get-InfoPostgres {
    $servicios = @(Get-Seguro {
        Get-CimInstance Win32_Service | Where-Object { $_.Name -match 'postgres|pgsql' -or $_.PathName -match 'pg_ctl|postgres\.exe' }
    } -PorDefecto @() -Que 'servicios postgres')

    $instancias = New-Object System.Collections.ArrayList
    foreach ($s in $servicios) {
        # De la línea de comando del servicio solo se extraen el ejecutable y la carpeta de datos (-D).
        $exe = $null; $datos = $null
        if ($s.PathName -match '^\s*"([^"]+)"' -or $s.PathName -match '^\s*(\S+)') { $exe = $Matches[1] }
        if ($s.PathName -match '-D\s+"([^"]+)"' -or $s.PathName -match '-D\s+(\S+)') { $datos = $Matches[1] }
        $version = $null
        if ($exe) {
            $pgexe = Join-Path (Split-Path $exe) 'postgres.exe'
            if (Test-Path $pgexe) {
                $v = Get-Seguro { Invoke-Externo $pgexe '--version' 10000 } -Que 'postgres --version'
                if ($v) { $version = $v.salida }
            }
        }
        $inst = [ordered]@{
            servicio = $s.Name; nombreVisible = $s.DisplayName; estado = $s.State; inicio = $s.StartMode; cuenta = $s.StartName
            carpetaBin = $(if ($exe) { Split-Path $exe } else { $null }); version = $version; config = $null
        }
        if ($datos) { $inst.config = Read-ConfPostgres $datos }
        [void]$instancias.Add($inst)
        $color = $(if ($s.State -eq 'Running') { 'OK' } else { 'WARNING' })
        Write-Estado $color ("Servicio {0} ({1}) {2}" -f $s.Name, $s.State, $version)
        if ($inst.config -and $inst.config.legible) {
            Write-Estado 'INFO' ("  port={0} listen_addresses={1}" -f $inst.config.postgresqlConf['port'], $inst.config.postgresqlConf['listen_addresses'])
        } elseif ($inst.config) { Write-Estado 'INFO' ("  " + $inst.config.nota) }
    }

    # Instalaciones registradas por el instalador de EnterpriseDB
    $registro = @(Get-ChildItem 'HKLM:\SOFTWARE\PostgreSQL\Installations' -ErrorAction SilentlyContinue | ForEach-Object {
        $p = Get-ItemProperty $_.PSPath
        [ordered]@{ version = $p.Version; carpeta = $p.'Base Directory'; datos = $p.'Data Directory'; servicio = $p.'Service ID' }
    })

    $procesos = @(Get-Process -Name postgres -ErrorAction SilentlyContinue)
    $puertos = @(Get-PuertosEscuchando)
    $puertosPg = @($puertos | Where-Object { $_.proceso -match 'postgres' -or ($_.puerto -ge 5432 -and $_.puerto -le 5440) })

    if ($servicios.Count -eq 0 -and $procesos.Count -eq 0) {
        Write-Estado 'INFO' 'PostgreSQL no está instalado en este equipo (puede estar en otro servidor de la red: ver DSN ODBC)'
    } else {
        Write-Estado 'INFO' ("Procesos postgres.exe: {0}" -f $procesos.Count)
        foreach ($p in $puertosPg) { Write-Estado 'INFO' ("Escuchando {0}:{1} ({2})" -f $p.direccion, $p.puerto, $p.proceso) }
        $soloLocal = $puertosPg | Where-Object { $_.direccion -notin @('127.0.0.1', '::1') }
        if ($puertosPg.Count -and -not $soloLocal) { Write-Estado 'INFO' 'PostgreSQL solo acepta conexiones locales (bien para un agente instalado en este mismo equipo)' }
    }

    return [ordered]@{
        instaladoLocal     = ($servicios.Count -gt 0)
        instancias         = @($instancias)
        registroInstalador = $registro
        procesosPostgres   = $procesos.Count
        puertosPostgres    = $puertosPg
        puertosEscuchando  = $puertos
    }
}

function Get-PuertosEscuchando {
    # Puertos TCP en escucha con el nombre del proceso (sin modificar nada).
    $nombres = @{}
    Get-Process -ErrorAction SilentlyContinue | ForEach-Object { $nombres[[int]$_.Id] = $_.ProcessName }
    $lista = $null
    if (Get-Command Get-NetTCPConnection -ErrorAction SilentlyContinue) {
        $lista = Get-Seguro {
            Get-NetTCPConnection -State Listen | ForEach-Object {
                [ordered]@{ direccion = $_.LocalAddress; puerto = [int]$_.LocalPort; pid = [int]$_.OwningProcess; proceso = $nombres[[int]$_.OwningProcess] }
            }
        } -Que 'Get-NetTCPConnection'
    }
    if (-not $lista) {
        $ns = Get-Seguro { Invoke-Externo "$env:SystemRoot\System32\netstat.exe" '-ano -p TCP' 20000 } -Que 'netstat'
        if ($ns) {
            $lista = foreach ($l in ($ns.salida -split "`r?`n")) {
                if ($l -match '^\s*TCP\s+(\S+):(\d+)\s+\S+\s+LISTEN\w*\s+(\d+)') {
                    [ordered]@{ direccion = $Matches[1]; puerto = [int]$Matches[2]; pid = [int]$Matches[3]; proceso = $nombres[[int]$Matches[3]] }
                }
            }
        }
    }
    return @($lista | Sort-Object { $_.puerto } -Unique)
}

# ============================================================================
# 5. Red, proxy e Internet
# ============================================================================

function Get-InfoRed {
    $interfaces = @(Get-Seguro {
        Get-CimInstance Win32_NetworkAdapterConfiguration -Filter 'IPEnabled=TRUE' | ForEach-Object {
            [ordered]@{
                adaptador = $_.Description
                ipv4      = @($_.IPAddress | Where-Object { $_ -notmatch ':' })
                gateway   = @($_.DefaultIPGateway | Where-Object { $_ -notmatch ':' })
                dns       = @($_.DNSServerSearchOrder)
                dhcp      = [bool]$_.DHCPEnabled
                dominioDns = $_.DNSDomain
            }
        }
    } -PorDefecto @() -Que 'interfaces')
    foreach ($i in $interfaces) { Write-Estado 'INFO' ("{0}: IP {1} GW {2} DNS {3}" -f $i.adaptador, ($i.ipv4 -join ','), ($i.gateway -join ','), ($i.dns -join ',')) }
    if (-not ($interfaces | Where-Object { $_.gateway.Count -gt 0 })) {
        Add-Hallazgo 'red' 'WARNING' 'No hay gateway por defecto: probablemente el equipo no tiene salida a Internet.' 'Confirmar con sistemas cómo sale a Internet (proxy, otro equipo, etc.).'
    }
    return $interfaces
}

function Get-InfoProxy {
    $ie = Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings' -ErrorAction SilentlyContinue
    $winhttp = Get-Seguro { (Invoke-Externo "$env:SystemRoot\System32\netsh.exe" 'winhttp show proxy' 10000).salida } -Que 'netsh winhttp'
    $sistema = Get-Seguro {
        $u = New-Object Uri 'https://firestore.googleapis.com/'
        $p = [System.Net.WebRequest]::GetSystemWebProxy().GetProxy($u)
        if ($p.Authority -ne $u.Authority) { $p.GetLeftPart([UriPartial]::Authority) } else { $null }
    } -Que 'proxy del sistema'
    $envProxy = [ordered]@{}
    foreach ($n in 'HTTP_PROXY', 'HTTPS_PROXY', 'NO_PROXY', 'http_proxy', 'https_proxy') {
        $v = [Environment]::GetEnvironmentVariable($n)
        if ($v) { $envProxy[$n] = Protect-Texto $v }
    }
    $r = [ordered]@{
        usuarioHabilitado = $(if ($ie) { [bool]$ie.ProxyEnable } else { $null })
        usuarioServidor   = $(if ($ie) { Protect-Texto $ie.ProxyServer } else { $null })
        usuarioExcepciones = $(if ($ie) { $ie.ProxyOverride } else { $null })
        scriptPac         = $(if ($ie) { Protect-Texto $ie.AutoConfigURL } else { $null })
        winhttp           = $(if ($winhttp) { Protect-Texto (($winhttp -split "`r?`n" | Where-Object { $_.Trim() }) -join ' | ') } else { $null })
        proxyEfectivoGoogle = Protect-Texto $sistema
        variablesEntorno  = $envProxy
    }
    if ($sistema) {
        Add-Hallazgo 'proxy' 'WARNING' "Las conexiones a Google salen por proxy: $($r.proxyEfectivoGoogle)" 'El sincronizador debe configurarse con ese proxy (HTTPS_PROXY). Si pide usuario/clave, coordinar con sistemas una excepción para *.googleapis.com.'
    } else {
        Write-Estado 'INFO' 'Sin proxy configurado para este usuario'
    }
    return $r
}

# Prueba DNS -> TCP directo -> HTTPS (con el proxy del sistema) para distinguir dónde falla.
function Test-Destino {
    param([string]$Nombre)
    $r = [ordered]@{ host = $Nombre; estado = 'UNKNOWN'; dns = $null; ips = @(); tcp443Directo = $null; https = $null; codigoHttp = $null; viaProxy = $false; emisorCertificado = $null; posibleInspeccionTls = $false; ms = $null; fechaServidor = $null; diagnostico = $null }
    $reloj = [Diagnostics.Stopwatch]::StartNew()

    # DNS con timeout
    try {
        $ar = [System.Net.Dns]::BeginGetHostAddresses($Nombre, $null, $null)
        if ($ar.AsyncWaitHandle.WaitOne($TimeoutMs)) {
            $r.ips = @([System.Net.Dns]::EndGetHostAddresses($ar) | Where-Object { $_.AddressFamily -eq 'InterNetwork' } | ForEach-Object { $_.IPAddressToString } | Select-Object -First 3)
            $r.dns = 'OK'
        } else { $r.dns = 'TIMEOUT' }
    } catch { $r.dns = 'ERROR' }

    # TCP directo al 443 (si hay proxy obligatorio, es normal que falle)
    if ($r.dns -eq 'OK') {
        $tcp = New-Object System.Net.Sockets.TcpClient
        try {
            $ar = $tcp.BeginConnect($Nombre, 443, $null, $null)
            $r.tcp443Directo = $(if ($ar.AsyncWaitHandle.WaitOne($TimeoutMs) -and $tcp.Connected) { 'OK' } else { 'TIMEOUT' })
        } catch { $r.tcp443Directo = 'ERROR' }
        finally { $tcp.Close() }
    }

    # HTTPS usando el proxy del sistema (como lo haría un navegador)
    try {
        $req = [System.Net.HttpWebRequest]::Create("https://$Nombre/")
        $req.Method = 'GET'
        $req.Timeout = $TimeoutMs * 2
        $req.ReadWriteTimeout = $TimeoutMs * 2
        $req.AllowAutoRedirect = $false
        $req.UserAgent = "ForjaDataBridge-Diagnostico/$script:Version"
        if ($req.Proxy) {
            $px = $req.Proxy.GetProxy($req.RequestUri)
            $r.viaProxy = ($px.Authority -ne $req.RequestUri.Authority)
        }
        $resp = $null
        try { $resp = $req.GetResponse() }
        catch {
            $ex = $_.Exception
            while ($ex -and -not ($ex -is [System.Net.WebException])) { $ex = $ex.InnerException }
            if ($ex -and $ex.Response) { $resp = $ex.Response }
            elseif ($ex) { $r.https = $ex.Status.ToString(); $r.diagnostico = Protect-Texto $ex.Message }
            else { throw }
        }
        if ($resp) {
            $r.https = 'OK'
            $r.codigoHttp = [int]$resp.StatusCode
            $r.fechaServidor = $resp.Headers['Date']
            $resp.Close()
        }
        $cert = $req.ServicePoint.Certificate
        if ($cert) {
            $r.emisorCertificado = $cert.Issuer
            # Si un sitio de Google no presenta un certificado de Google, hay un equipo de la red
            # (firewall/proxy) "abriendo" el HTTPS. Node necesitará confiar en ese certificado.
            if ($Nombre -match 'google' -and $cert.Issuer -notmatch 'Google|GTS|GlobalSign') { $r.posibleInspeccionTls = $true }
        }
    } catch {
        $r.https = 'ERROR'
        $r.diagnostico = Protect-Texto $_.Exception.Message
    }
    $r.ms = $reloj.ElapsedMilliseconds

    # Conclusión legible
    if ($r.https -eq 'OK') {
        $r.estado = 'OK'
        if (-not $r.diagnostico) { $r.diagnostico = $(if ($r.viaProxy) { 'Accesible a través del proxy' } else { 'Accesible' }) }
        if ($r.posibleInspeccionTls) { $r.estado = 'WARNING'; $r.diagnostico = "Accesible, pero el certificado lo emite '$($r.emisorCertificado)': hay inspección TLS" }
    } elseif ($r.dns -ne 'OK') {
        $r.estado = 'ERROR'; $r.diagnostico = 'No resuelve DNS (sin Internet o DNS interno que no resuelve nombres externos)'
    } elseif ($r.tcp443Directo -ne 'OK' -and -not $r.viaProxy) {
        $r.estado = 'ERROR'; $r.diagnostico = 'DNS OK pero el puerto 443 está bloqueado (firewall de salida) y no hay proxy configurado'
    } elseif ($r.https -eq 'TrustFailure') {
        $r.estado = 'ERROR'; $r.diagnostico = 'El certificado HTTPS no es de confianza: probable inspección TLS de un firewall/proxy'
    } else {
        $r.estado = 'ERROR'; if (-not $r.diagnostico) { $r.diagnostico = "Falla HTTPS ($($r.https))" }
    }
    Write-Estado $r.estado ("{0,-26} {1} ({2} ms)" -f $Nombre, $r.diagnostico, $r.ms)
    return $r
}

function Get-InfoInternet {
    # Solo para esta sesión de PowerShell: habilita TLS 1.2 (no cambia la configuración del sistema).
    Get-Seguro { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } -Que 'TLS 1.2' | Out-Null
    $resultados = @(foreach ($d in $Destinos) { Test-Destino $d })

    # Desfase de reloj: Google rechaza la autenticación si el reloj está corrido más de ~5 minutos.
    $reloj = [ordered]@{ desfaseSegundos = $null; estado = 'UNKNOWN'; referencia = $null }
    $conFecha = $resultados | Where-Object { $_.fechaServidor } | Select-Object -First 1
    if ($conFecha) {
        $servidor = [DateTime]::ParseExact($conFecha.fechaServidor, 'r', [Globalization.CultureInfo]::InvariantCulture)
        $desfase = [math]::Round(([DateTime]::UtcNow - $servidor).TotalSeconds)
        $reloj.desfaseSegundos = $desfase
        $reloj.referencia = $conFecha.host
        $reloj.estado = $(if ([math]::Abs($desfase) -gt 300) { 'ERROR' } elseif ([math]::Abs($desfase) -gt 60) { 'WARNING' } else { 'OK' })
        if ($reloj.estado -ne 'OK') {
            Add-Hallazgo 'reloj' $reloj.estado "El reloj del equipo está desfasado $desfase segundos." 'Corregir la hora (servicio W32Time). Con más de 5 minutos, Google rechaza las credenciales del sincronizador.'
        } else { Write-Estado 'OK' "Reloj sincronizado (desfase $desfase s)" }
    }
    return [ordered]@{ destinos = $resultados; reloj = $reloj }
}

# Prueba solo TCP (sin enviar credenciales) a los servidores PostgreSQL que aparecen en los DSN.
function Test-ServidoresDsn {
    param($Dsns)
    $res = New-Object System.Collections.ArrayList
    $vistos = @{}
    foreach ($d in ($Dsns | Where-Object { $_.postgres })) {
        $srv = @($d.servername, $d.server, $d.host) | Where-Object { $_ } | Select-Object -First 1
        if (-not $srv) { continue }
        $puerto = $(if ($d.port) { [int]$d.port } else { 5432 })
        $clave = "${srv}:$puerto"
        if ($vistos[$clave]) { continue }
        $vistos[$clave] = $true
        $ok = $false
        $tcp = New-Object System.Net.Sockets.TcpClient
        try { $ar = $tcp.BeginConnect($srv, $puerto, $null, $null); $ok = ($ar.AsyncWaitHandle.WaitOne($TimeoutMs) -and $tcp.Connected) } catch { } finally { $tcp.Close() }
        $estado = $(if ($ok) { 'OK' } else { 'ERROR' })
        Write-Estado $estado ("PostgreSQL de DSN {0} -> {1} {2}" -f $d.nombre, $clave, $(if ($ok) { 'responde (TCP)' } else { 'NO responde' }))
        [void]$res.Add([ordered]@{ dsn = $d.nombre; servidor = $srv; puerto = $puerto; tcp = $estado })
    }
    return @($res)
}

# ============================================================================
# 6. Firewall, servicios y seguridad
# ============================================================================

function Get-InfoFirewall {
    $perfiles = @(Get-Seguro {
        Get-NetFirewallProfile | ForEach-Object {
            [ordered]@{ perfil = $_.Name; activo = [bool]($_.Enabled -eq $true -or $_.Enabled -eq 'True'); entrada = [string]$_.DefaultInboundAction; salida = [string]$_.DefaultOutboundAction }
        }
    } -PorDefecto @() -Que 'Get-NetFirewallProfile')
    $texto = $null
    if (-not $perfiles.Count) {
        $texto = Get-Seguro { (Invoke-Externo "$env:SystemRoot\System32\netsh.exe" 'advfirewall show allprofiles state' 10000).salida } -Que 'netsh advfirewall'
    }
    $activos = Get-Seguro { @(Get-NetConnectionProfile | ForEach-Object { [ordered]@{ red = $_.Name; categoria = [string]$_.NetworkCategory } }) } -PorDefecto @() -Que 'perfil de red'
    foreach ($p in $perfiles) { Write-Estado 'INFO' ("Firewall {0}: activo={1} salida={2}" -f $p.perfil, $p.activo, $p.salida) }
    if ($perfiles | Where-Object { $_.activo -and $_.salida -eq 'Block' }) {
        Add-Hallazgo 'firewall' 'WARNING' 'El firewall bloquea por defecto las conexiones salientes.' 'Hará falta una regla de salida para node.exe hacia *.googleapis.com:443 (la crea sistemas, este kit no toca el firewall).'
    }
    return [ordered]@{ perfiles = $perfiles; netsh = $texto; redesActivas = $activos }
}

function Get-InfoServicios {
    $patron = 'postgres|pgsql|pgbouncer|Qlik|^QV|MSSQL|SQLAgent|MySQL|MariaDB|Firebird|^Oracle|^Schedule$|^W32Time$|^WinDefend$|^WinHttpAutoProxySvc$'
    $lista = @(Get-Seguro {
        Get-CimInstance Win32_Service | Where-Object { $_.Name -match $patron -or $_.DisplayName -match 'Qlik|PostgreSQL' } | Sort-Object Name | ForEach-Object {
            # No se incluye la línea de comando completa: podría contener parámetros sensibles.
            [ordered]@{ nombre = $_.Name; nombreVisible = $_.DisplayName; estado = $_.State; inicio = $_.StartMode; cuenta = $_.StartName }
        }
    } -PorDefecto @() -Que 'servicios')
    foreach ($s in $lista) { Write-Estado $(if ($s.estado -eq 'Running') { 'OK' } else { 'INFO' }) ("{0} ({1}, {2})" -f $s.nombre, $s.estado, $s.inicio) }
    $sched = $lista | Where-Object { $_.nombre -eq 'Schedule' }
    if ($sched -and $sched.estado -ne 'Running') {
        Add-Hallazgo 'servicios' 'ERROR' 'El Programador de tareas (Schedule) no está corriendo.' 'El sincronizador usa el Programador de tareas: hay que habilitarlo.'
    }
    $w32 = $lista | Where-Object { $_.nombre -eq 'W32Time' }
    if ($w32 -and $w32.estado -ne 'Running') {
        Add-Hallazgo 'servicios' 'WARNING' 'El servicio de hora de Windows (W32Time) está detenido.' 'Si el reloj se desfasa, Google rechaza las credenciales.'
    }
    return $lista
}

function Get-InfoSeguridad {
    $politicas = @(Get-Seguro { Get-ExecutionPolicy -List | ForEach-Object { [ordered]@{ ambito = [string]$_.Scope; politica = [string]$_.ExecutionPolicy } } } -PorDefecto @() -Que 'ExecutionPolicy')
    $gpo = $politicas | Where-Object { $_.ambito -match 'Policy' -and $_.politica -ne 'Undefined' }
    if ($gpo) {
        Add-Hallazgo 'seguridad' 'WARNING' ('La política de ejecución de scripts está fijada por GPO: ' + (($gpo | ForEach-Object { "$($_.ambito)=$($_.politica)" }) -join ', ')) 'La GPO tiene prioridad sobre "-ExecutionPolicy Bypass": puede impedir correr el sincronizador. Consultar con sistemas.'
    }
    $antivirus = @(Get-Seguro { Get-CimInstance -Namespace 'root/SecurityCenter2' -ClassName AntiVirusProduct | ForEach-Object { $_.displayName } } -PorDefecto @() -Que 'antivirus (solo en PCs)')
    $tareas = [bool](Get-Command Register-ScheduledTask -ErrorAction SilentlyContinue)
    if ($antivirus.Count) { Write-Estado 'INFO' ('Antivirus: ' + ($antivirus -join ', ')) }
    return [ordered]@{ executionPolicy = $politicas; antivirus = $antivirus; cmdletsTareasProgramadas = $tareas }
}

# ============================================================================
# 7. Conclusiones y archivos de salida
# ============================================================================

function Get-Conclusiones {
    param($R)
    $rec = New-Object System.Collections.ArrayList
    $node = $R.herramientas | Where-Object { $_.nombre -eq 'Node.js' }
    $nodeMayor = $null
    if ($node.version -match 'v?(\d+)\.') { $nodeMayor = [int]$Matches[1] }
    $dest = @{}
    foreach ($d in @($R.internet.destinos)) { $dest[$d.host] = $d }
    $googleOk = ($dest['oauth2.googleapis.com'].estado -in 'OK', 'WARNING') -and ($dest['firestore.googleapis.com'].estado -in 'OK', 'WARNING')
    $nodeOrgOk = $dest['nodejs.org'].estado -in 'OK', 'WARNING'
    $psql = $R.herramientas | Where-Object { $_.nombre -eq 'psql' }
    $odbcPg = @($R.odbc.drivers | Where-Object { $_.postgres })
    $dsnPg = @($R.odbc.dsn | Where-Object { $_.postgres })

    if ($R.sinRed) { [void]$rec.Add('Se omitieron las pruebas de Internet (-SinRed): repetir sin ese parámetro para validar el acceso a Firebase.') }
    elseif (-not $googleOk) {
        Add-Hallazgo 'internet' 'ERROR' 'No hay acceso a las APIs de Google (oauth2/firestore.googleapis.com).' 'Sin esto el sincronizador no puede funcionar desde este equipo. Pedir a sistemas salida HTTPS a *.googleapis.com o elegir otro equipo de la red.'
    } else { [void]$rec.Add('Hay acceso a las APIs de Google: el sincronizador puede enviar datos a Firestore desde este equipo.') }

    if ($nodeMayor -ge 20) { [void]$rec.Add("Node.js $($node.version) ya instalado. Igual se recomienda el node portable del kit para no depender de la versión del sistema.") }
    elseif ($nodeOrgOk) { [void]$rec.Add('Node.js no está (o es viejo): installer\install-node.ps1 descarga una versión portable de nodejs.org, verifica hash y firma, y no requiere administrador.') }
    elseif (-not $R.sinRed) { [void]$rec.Add('nodejs.org no es accesible: descargar el zip de Node en otra PC y usar install-node.ps1 -ZipLocal <ruta>.') }

    if ($R.postgres.instaladoLocal) { [void]$rec.Add('PostgreSQL está en este equipo: correr diagnostic\test-postgres.ps1 -Servidor 127.0.0.1 -Base <base> -Usuario <usuario>.') }
    elseif ($dsnPg.Count) { [void]$rec.Add('PostgreSQL está en otro equipo (ver DSN ODBC): correr test-postgres.ps1 con ese servidor, o -Dsn <nombre>.') }
    else {
        Add-Hallazgo 'postgres' 'WARNING' 'No se encontró PostgreSQL local ni DSN ODBC hacia PostgreSQL.' 'Averiguar dónde está la base (preguntar a sistemas o mirar la conexión que usa QlikView).'
    }
    if (-not $psql.instalado -and -not $odbcPg.Count) {
        [void]$rec.Add('No hay psql ni driver ODBC de PostgreSQL: test-postgres.ps1 solo podrá probar la red. Alternativa: instalar el node portable y usar el comando "test" del sincronizador (no necesita psql).')
    }
    [void]$rec.Add('Pedir al DBA un usuario de SOLO LECTURA para el sincronizador (ver docs\visita-cliente.md).')

    $estados = @($script:Hallazgos | ForEach-Object { $_.estado })
    $general = $(if ($estados -contains 'ERROR') { 'ERROR' } elseif ($estados -contains 'WARNING') { 'WARNING' } elseif ($estados -contains 'UNKNOWN') { 'UNKNOWN' } else { 'OK' })
    return [ordered]@{ estadoGeneral = $general; recomendaciones = @($rec) }
}

function Get-CarpetaSalida {
    $candidatas = @()
    if ($Salida) { $candidatas += $Salida }
    $candidatas += (Join-Path (Split-Path $PSScriptRoot -Parent) 'reports')
    $candidatas += (Join-Path $env:TEMP 'ForjaDataBridge')
    foreach ($c in $candidatas) {
        try {
            if (-not (Test-Path $c)) { New-Item -ItemType Directory -Path $c -Force | Out-Null }
            $prueba = Join-Path $c '.escritura'
            [IO.File]::WriteAllText($prueba, 'ok')
            Remove-Item $prueba -Force
            return (Resolve-Path $c).Path
        } catch { }
    }
    throw 'No hay ninguna carpeta con permiso de escritura para guardar el reporte.'
}

function Write-Resumen {
    param($R, [string]$Ruta)
    $s = New-Object System.Text.StringBuilder
    $L = { param($t) [void]$s.AppendLine($t) }
    & $L "FORJA DATA BRIDGE - RESUMEN DEL DIAGNÓSTICO"
    & $L ("Fecha: {0}   Estado general: {1}" -f $R.fecha, $R.estadoGeneral)
    & $L ''
    & $L '--- SERVIDOR ---'
    & $L ("Equipo: {0} ({1})" -f $R.sistema.equipo, $R.sistema.tipo)
    & $L ("Windows: {0} {1} build {2}" -f $R.sistema.sistemaOperativo, $R.sistema.arquitectura, $R.sistema.build)
    & $L ("Usuario: {0}   Administrador: {1}" -f $R.sistema.usuario, $R.sistema.esAdministrador)
    & $L ("Dominio: {0}   Zona horaria: {1}" -f $(if ($R.sistema.enDominio) { $R.sistema.dominio } else { 'no (grupo de trabajo)' }), $R.sistema.zonaHoraria)
    & $L ("Memoria: {0} GB   Discos: {1}" -f $R.sistema.memoriaGB, (($R.sistema.discos | ForEach-Object { "$($_.unidad) $($_.libreGB)/$($_.totalGB) GB libres" }) -join '; '))
    & $L ''
    & $L '--- HERRAMIENTAS ---'
    foreach ($h in $R.herramientas) { & $L ("{0,-12} {1}" -f $h.nombre, $(if ($h.instalado) { "SI  $($h.version)" } else { "NO  $($h.nota)" })) }
    foreach ($p in $R.programasInstalados) { & $L ("Programa: {0} {1}" -f $p.nombre, $p.version) }
    & $L ''
    & $L '--- POSTGRESQL / ODBC / QLIKVIEW ---'
    if ($R.postgres.instaladoLocal) {
        foreach ($i in $R.postgres.instancias) {
            & $L ("Servicio {0}: {1} - {2}" -f $i.servicio, $i.estado, $i.version)
            if ($i.config -and $i.config.legible) { & $L ("  port={0} listen_addresses={1} ssl={2}" -f $i.config.postgresqlConf['port'], $i.config.postgresqlConf['listen_addresses'], $i.config.postgresqlConf['ssl']) }
        }
    } else { & $L 'PostgreSQL no instalado en este equipo.' }
    foreach ($d in $R.odbc.dsn) { & $L ("DSN {0} ({1}): {2} {3}:{4} base={5}" -f $d.nombre, $d.bits, $d.driver, (@($d.servername, $d.server, $d.host) | Where-Object { $_ } | Select-Object -First 1), $d.port, $d.database) }
    foreach ($t in $R.servidoresDsn) { & $L ("Conexión TCP a {0}:{1} -> {2}" -f $t.servidor, $t.puerto, $t.tcp) }
    & $L ("QlikView en este equipo: {0}" -f $(if ($R.qlikview.detectado) { 'SI' } else { 'NO' }))
    & $L ''
    & $L '--- INTERNET ---'
    if ($R.sinRed) { & $L 'Pruebas omitidas (-SinRed).' }
    foreach ($d in $R.internet.destinos) { & $L ("{0,-8} {1,-26} {2}" -f $d.estado, $d.host, $d.diagnostico) }
    if ($R.internet.reloj.desfaseSegundos -ne $null) { & $L ("Desfase del reloj: {0} s" -f $R.internet.reloj.desfaseSegundos) }
    if ($R.proxy.proxyEfectivoGoogle) { & $L ("Proxy: {0}" -f $R.proxy.proxyEfectivoGoogle) }
    & $L ''
    & $L '--- PROBLEMAS DETECTADOS ---'
    $prob = @($R.hallazgos | Where-Object { $_.estado -ne 'OK' })
    if (-not $prob.Count) { & $L 'Ninguno.' }
    foreach ($h in $prob) {
        & $L ("[{0}] {1}" -f $h.estado, $h.mensaje)
        if ($h.recomendacion) { & $L ("        -> {0}" -f $h.recomendacion) }
    }
    & $L ''
    & $L '--- PRÓXIMOS PASOS ---'
    $n = 1
    foreach ($r in $R.recomendaciones) { & $L ("{0}. {1}" -f $n, $r); $n++ }
    & $L ''
    & $L 'Este reporte no contiene contraseñas. Compartir el .json (no el resumen) para el análisis técnico.'
    [IO.File]::WriteAllText($Ruta, $s.ToString(), (New-Object System.Text.UTF8Encoding $true))
}

# ============================================================================
# Programa principal
# ============================================================================

Write-Host ''
Write-Host "Forja Data Bridge - Diagnóstico v$script:Version (solo lectura)" -ForegroundColor White
Write-Host 'No se instala ni se modifica nada. El reporte queda solo en este equipo.' -ForegroundColor Gray

if ($PSVersionTable.PSVersion.Major -lt 3) {
    Write-Host 'Se necesita PowerShell 3.0 o superior (ideal 5.1).' -ForegroundColor Red
    exit 2
}

$reporte = [ordered]@{
    herramienta = [ordered]@{ nombre = 'forja-data-bridge/diagnostico'; version = $script:Version }
    fecha       = $script:Inicio.ToString('yyyy-MM-ddTHH:mm:sszzz')
    estadoGeneral = 'UNKNOWN'
    sinRed      = [bool]$SinRed
}

$reporte.sistema = Invoke-Seccion 'Sistema' { Get-InfoSistema }

$reporte.herramientas = @(Invoke-Seccion 'Herramientas' {
    @(
        (Find-Herramienta 'Node.js' 'node' '--version' @("$env:ProgramFiles\nodejs\node.exe")),
        (Find-Herramienta 'npm' 'npm.cmd' '--version' @("$env:ProgramFiles\nodejs\npm.cmd")),
        (Find-Herramienta 'psql' 'psql' '--version' @("$env:ProgramFiles\PostgreSQL\*\bin\psql.exe", "${env:ProgramFiles(x86)}\PostgreSQL\*\bin\psql.exe", "$env:ProgramFiles\pgAdmin 4\runtime\psql.exe", "$env:ProgramFiles\pgAdmin 4\*\runtime\psql.exe")),
        (Find-Herramienta 'Git' 'git' '--version' @("$env:ProgramFiles\Git\cmd\git.exe")),
        (Find-Herramienta 'Python' 'python' '--version'),
        [ordered]@{ nombre = 'PowerShell'; instalado = $true; version = $PSVersionTable.PSVersion.ToString(); ruta = $PSHOME }
    )
})
$reporte.programasInstalados = @(Invoke-Seccion 'Programas relevantes instalados' { Get-ProgramasInstalados })
$reporte.odbc = Invoke-Seccion 'ODBC' { Get-InfoOdbc }
$reporte.qlikview = Invoke-Seccion 'QlikView' { Get-InfoQlik }
$reporte.postgres = Invoke-Seccion 'PostgreSQL' { Get-InfoPostgres }
$reporte.red = @(Invoke-Seccion 'Red' { Get-InfoRed })
$reporte.proxy = Invoke-Seccion 'Proxy' { Get-InfoProxy }
if ($SinRed) {
    $reporte.internet = [ordered]@{ destinos = @(); reloj = [ordered]@{ estado = 'UNKNOWN' } }
    $reporte.servidoresDsn = @()
} else {
    $reporte.internet = Invoke-Seccion 'Internet' { Get-InfoInternet }
    $reporte.servidoresDsn = @(Invoke-Seccion 'Servidores PostgreSQL de los DSN' { Test-ServidoresDsn $reporte.odbc.dsn })
}
$reporte.firewall = Invoke-Seccion 'Firewall' { Get-InfoFirewall }
$reporte.servicios = @(Invoke-Seccion 'Servicios' { Get-InfoServicios })
$reporte.seguridad = Invoke-Seccion 'Seguridad' { Get-InfoSeguridad }

Write-Host ''
Write-Host '== Conclusiones ==' -ForegroundColor Cyan
$conc = Get-Seguro { Get-Conclusiones $reporte } -PorDefecto ([ordered]@{ estadoGeneral = 'UNKNOWN'; recomendaciones = @() }) -Que 'conclusiones'
$reporte.estadoGeneral = $conc.estadoGeneral
$reporte.recomendaciones = $conc.recomendaciones
$reporte.hallazgos = @($script:Hallazgos)
$reporte.erroresInternos = @($script:ErroresInternos)
$reporte.duracionSegundos = [math]::Round(((Get-Date) - $script:Inicio).TotalSeconds, 1)

# Guardado
$carpeta = Get-CarpetaSalida
$equipo = $(if ($env:COMPUTERNAME) { $env:COMPUTERNAME } else { 'equipo' })
$sello = $script:Inicio.ToString('yyyyMMdd-HHmmss')
$rutaJson = Join-Path $carpeta "diagnostico-$equipo-$sello.json"
$rutaTxt = Join-Path $carpeta "resumen-$equipo-$sello.txt"

$json = Protect-Texto ($reporte | ConvertTo-Json -Depth 12)
[IO.File]::WriteAllText($rutaJson, $json, (New-Object System.Text.UTF8Encoding $false))
Write-Resumen $reporte $rutaTxt

# Mostrar en la terminal el mismo resumen que queda en el .txt
Write-Host ''
Write-Host '================ RESUMEN ================' -ForegroundColor Cyan
foreach ($linea in (Get-Content $rutaTxt -Encoding UTF8)) {
    $color = 'Gray'
    if ($linea -match '^---') { $color = 'Cyan' }
    elseif ($linea -match '^\[ERROR\]|^ERROR ') { $color = 'Red' }
    elseif ($linea -match '^\[WARNING\]|^WARNING ') { $color = 'Yellow' }
    elseif ($linea -match '^OK ') { $color = 'Green' }
    Write-Host $linea -ForegroundColor $color
}
Write-Host ''
$colorFinal = switch ($reporte.estadoGeneral) { 'OK' { 'Green' } 'WARNING' { 'Yellow' } 'ERROR' { 'Red' } default { 'DarkYellow' } }
Write-Host ("Estado general: {0}" -f $reporte.estadoGeneral) -ForegroundColor $colorFinal
Write-Host "Reporte JSON : $rutaJson"
Write-Host "Resumen      : $rutaTxt"
Write-Host ''
if ($AbrirCarpeta) { Get-Seguro { Start-Process explorer.exe $carpeta } -Que 'abrir carpeta' | Out-Null }
exit 0
