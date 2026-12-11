<#
.SYNOPSIS
  Forja Data Bridge - Prueba de conexión a PostgreSQL (SOLO LECTURA).

.DESCRIPTION
  1. Resuelve el nombre (DNS) y prueba el puerto (TCP).
  2. Verifica que del otro lado responde un PostgreSQL (sin enviar credenciales).
  3. Pide la contraseña de forma segura y se conecta con psql o, si no hay psql,
     con el driver ODBC de PostgreSQL (el que suele usar QlikView).
  4. Ejecuta consultas de lectura: version(), current_database(), current_user, etc.
     La sesión se abre en modo READ ONLY: no puede modificar datos.
  5. Con -Explorar, exporta la ESTRUCTURA de la base (tablas, columnas, índices,
     filas estimadas). No exporta datos de las tablas.

  La contraseña no se guarda, no se imprime y no queda en ningún archivo.

.EXAMPLE
  .\test-postgres.ps1 -Servidor 127.0.0.1 -Base ventas -Usuario lectura
.EXAMPLE
  .\test-postgres.ps1 -Servidor 192.168.1.20 -Base erp -Usuario lectura -Explorar
.EXAMPLE
  .\test-postgres.ps1 -Dsn "PostgreSQL ERP" -Usuario lectura      # usa un DSN ODBC existente
#>
[CmdletBinding()]
param(
    [string]$Servidor = '127.0.0.1',
    [int]$Puerto = 5432,
    [string]$Base,
    [string]$Usuario,
    # Nombre de un DSN ODBC ya configurado (alternativa a Servidor/Puerto/Base)
    [string]$Dsn,
    # Ruta a psql.exe si no está en el PATH ni en la carpeta estándar
    [string]$Psql,
    # Forzar ODBC aunque haya psql
    [switch]$UsarOdbc,
    # Exportar la estructura de la base (sin datos)
    [switch]$Explorar,
    # Solo pruebas de red, sin pedir contraseña
    [switch]$SoloRed,
    [int]$TimeoutMs = 5000,
    [string]$Salida
)

$ErrorActionPreference = 'Stop'
$script:Resultados = New-Object System.Collections.ArrayList
$script:Inicio = Get-Date

function Write-Estado {
    param([string]$Estado, [string]$Texto)
    $color = switch ($Estado) { 'OK' { 'Green' } 'WARNING' { 'Yellow' } 'ERROR' { 'Red' } default { 'Gray' } }
    Write-Host ('  [{0,-7}] {1}' -f $Estado, $Texto) -ForegroundColor $color
}

function Add-Resultado {
    param([string]$Paso, [string]$Estado, [string]$Detalle)
    [void]$script:Resultados.Add([ordered]@{ paso = $Paso; estado = $Estado; detalle = $Detalle })
    Write-Estado $Estado ("{0}: {1}" -f $Paso, $Detalle)
}

# Traduce los errores más comunes de PostgreSQL a una explicación accionable.
function Get-Pista {
    param([string]$Mensaje)
    switch -Regex ($Mensaje) {
        'password authentication failed|autentificaci.n password fall|autenticaci.n password fall' { return 'Usuario o contraseña incorrectos.' }
        'no pg_hba.conf entry|no hay una l.nea en pg_hba.conf' { return 'El servidor no acepta conexiones de este equipo/usuario: el DBA debe agregar una línea en pg_hba.conf.' }
        'database ".*" does not exist|no existe la base de datos' { return 'La base no existe: revisar el nombre exacto (mayúsculas incluidas).' }
        'role ".*" does not exist|no existe el rol' { return 'El usuario no existe en PostgreSQL.' }
        'timeout|timed out|could not connect|no se pudo conectar|Connection refused' { return 'No hay conexión de red con el servidor (firewall, IP o puerto incorrectos, o el servicio está detenido).' }
        'SSL' { return 'Problema de SSL: probar si el servidor exige o rechaza conexiones cifradas.' }
        'permission denied|permiso denegado' { return 'El usuario no tiene permiso de lectura sobre ese objeto.' }
        default { return $null }
    }
}

# ---------------------------------------------------------------------------
# Pruebas de red (no envían credenciales)
# ---------------------------------------------------------------------------

function Test-Red {
    $ips = $null
    try {
        $ar = [System.Net.Dns]::BeginGetHostAddresses($Servidor, $null, $null)
        if (-not $ar.AsyncWaitHandle.WaitOne($TimeoutMs)) { throw 'timeout' }
        $ips = @([System.Net.Dns]::EndGetHostAddresses($ar) | ForEach-Object { $_.IPAddressToString })
        Add-Resultado 'DNS' 'OK' ("{0} -> {1}" -f $Servidor, ($ips -join ', '))
    } catch {
        Add-Resultado 'DNS' 'ERROR' "No se pudo resolver '$Servidor' ($($_.Exception.Message))"
        return $false
    }

    $tcp = New-Object System.Net.Sockets.TcpClient
    try {
        $ar = $tcp.BeginConnect($Servidor, $Puerto, $null, $null)
        if (-not ($ar.AsyncWaitHandle.WaitOne($TimeoutMs) -and $tcp.Connected)) { throw 'sin respuesta' }
        Add-Resultado 'TCP' 'OK' "Puerto $Puerto abierto"

        # SSLRequest: 8 bytes del protocolo de PostgreSQL. Un PostgreSQL responde 'S' o 'N'.
        # No se envía usuario ni contraseña; después se cierra la conexión.
        $st = $tcp.GetStream()
        $st.ReadTimeout = $TimeoutMs
        $paquete = [byte[]](0, 0, 0, 8, 4, 210, 22, 47)
        $st.Write($paquete, 0, 8)
        $resp = $st.ReadByte()
        switch ($resp) {
            83 { Add-Resultado 'Protocolo' 'OK' 'Responde un PostgreSQL (acepta conexiones SSL)' }
            78 { Add-Resultado 'Protocolo' 'OK' 'Responde un PostgreSQL (sin SSL)' }
            default { Add-Resultado 'Protocolo' 'WARNING' "El puerto responde pero no parece PostgreSQL (byte $resp)" }
        }
        return $true
    } catch {
        Add-Resultado 'TCP' 'ERROR' "No se pudo conectar a ${Servidor}:$Puerto ($($_.Exception.Message)). Firewall, servicio detenido o PostgreSQL escuchando solo en localhost."
        return $false
    } finally { $tcp.Close() }
}

# ---------------------------------------------------------------------------
# Clientes: psql u ODBC
# ---------------------------------------------------------------------------

function Find-Psql {
    if ($Psql -and (Test-Path $Psql)) { return (Resolve-Path $Psql).Path }
    $cmd = Get-Command psql -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) { return $cmd.Path }
    foreach ($patron in @("$env:ProgramFiles\PostgreSQL\*\bin\psql.exe", "${env:ProgramFiles(x86)}\PostgreSQL\*\bin\psql.exe", "$env:ProgramFiles\pgAdmin 4\runtime\psql.exe", "$env:ProgramFiles\pgAdmin 4\*\runtime\psql.exe")) {
        $f = Get-ChildItem $patron -ErrorAction SilentlyContinue | Sort-Object FullName -Descending | Select-Object -First 1
        if ($f) { return $f.FullName }
    }
    return $null
}

function Find-DriverOdbc {
    $clave = $(if ([Environment]::Is64BitProcess) { 'HKLM:\SOFTWARE\ODBC\ODBCINST.INI\ODBC Drivers' } else { 'HKLM:\SOFTWARE\WOW6432Node\ODBC\ODBCINST.INI\ODBC Drivers' })
    $props = Get-ItemProperty $clave -ErrorAction SilentlyContinue
    if (-not $props) { return $null }
    $nombres = @($props.PSObject.Properties | Where-Object { $_.Name -match 'PostgreSQL' } | ForEach-Object { $_.Name })
    # Preferir el driver Unicode
    return ($nombres | Sort-Object { if ($_ -match 'Unicode') { 0 } else { 1 } } | Select-Object -First 1)
}

function Test-Driver32Solo {
    if (-not [Environment]::Is64BitProcess) { return $false }
    $p32 = Get-ItemProperty 'HKLM:\SOFTWARE\WOW6432Node\ODBC\ODBCINST.INI\ODBC Drivers' -ErrorAction SilentlyContinue
    return [bool]($p32 -and ($p32.PSObject.Properties | Where-Object { $_.Name -match 'PostgreSQL' }))
}

function Escape-Odbc { param([string]$v) return '{' + ($v -replace '\}', '}}') + '}' }

# Devuelve un objeto con un método para ejecutar consultas que devuelven un único valor de texto.
function New-ConexionPsql {
    param([string]$Exe, [string]$Clave)
    # Copias locales: GetNewClosure solo captura variables locales de esta función.
    $srv = $Servidor; $pto = $Puerto; $db = $Base; $usr = $Usuario
    return @{
        tipo   = "psql ($Exe)"
        cerrar = { }
        query  = {
            param([string]$Sql)
            $tmp = [IO.Path]::GetTempFileName()
            try {
                $psi = New-Object System.Diagnostics.ProcessStartInfo
                $psi.FileName = $Exe
                $psi.Arguments = ('-X -w -A -t -q -h "{0}" -p {1} -d "{2}" -U "{3}" -o "{4}" -c "{5}"' -f $srv, $pto, $db, $usr, $tmp, ($Sql -replace '"', '\"'))
                $psi.UseShellExecute = $false
                $psi.RedirectStandardError = $true
                $psi.RedirectStandardOutput = $true
                $psi.CreateNoWindow = $true
                # La contraseña viaja solo en el entorno del proceso hijo, nunca en la línea de comandos.
                $psi.EnvironmentVariables['PGPASSWORD'] = $Clave
                $psi.EnvironmentVariables['PGCONNECT_TIMEOUT'] = '10'
                $psi.EnvironmentVariables['PGCLIENTENCODING'] = 'UTF8'
                $psi.EnvironmentVariables['PGAPPNAME'] = 'forja-data-bridge-test'
                $psi.EnvironmentVariables['PGOPTIONS'] = '-c default_transaction_read_only=on -c statement_timeout=60000'
                $p = [System.Diagnostics.Process]::Start($psi)
                $err = $p.StandardError.ReadToEndAsync()
                [void]$p.StandardOutput.ReadToEndAsync()
                if (-not $p.WaitForExit(90000)) { try { $p.Kill() } catch { }; throw 'psql no respondió en 90 segundos' }
                if ($p.ExitCode -ne 0) { throw ($err.Result.Trim()) }
                return ([IO.File]::ReadAllText($tmp, [Text.Encoding]::UTF8)).Trim()
            } finally { Remove-Item $tmp -Force -ErrorAction SilentlyContinue }
        }.GetNewClosure()
    }
}

function New-ConexionOdbc {
    param([string]$Driver, [string]$Clave)
    if ($Dsn) { $cs = "DSN=$(Escape-Odbc $Dsn);" } else { $cs = "Driver={$Driver};Server=$(Escape-Odbc $Servidor);Port=$Puerto;Database=$(Escape-Odbc $Base);" }
    if ($Usuario) { $cs += "Uid=$(Escape-Odbc $Usuario);" }
    if ($Clave) { $cs += "Pwd=$(Escape-Odbc $Clave);" }
    $cn = New-Object System.Data.Odbc.OdbcConnection $cs
    $cs = $null
    $cn.ConnectionTimeout = 15
    $cn.Open()
    $c = $cn.CreateCommand()
    $c.CommandText = 'SET SESSION CHARACTERISTICS AS TRANSACTION READ ONLY'
    [void]$c.ExecuteNonQuery()
    return @{
        tipo   = $(if ($Dsn) { "ODBC (DSN $Dsn)" } else { "ODBC ($Driver)" })
        cerrar = { $cn.Close() }.GetNewClosure()
        query  = {
            param([string]$Sql)
            $cmd = $cn.CreateCommand()
            $cmd.CommandText = $Sql
            $cmd.CommandTimeout = 60
            $v = $cmd.ExecuteScalar()
            if ($v -is [DBNull]) { return '' }
            return [string]$v
        }.GetNewClosure()
    }
}

# ---------------------------------------------------------------------------
# Programa principal
# ---------------------------------------------------------------------------

Write-Host ''
Write-Host 'Forja Data Bridge - Prueba de conexión a PostgreSQL (solo lectura)' -ForegroundColor White

if ($Dsn) {
    # Con DSN, servidor/puerto salen de la configuración ODBC (solo campos no sensibles).
    foreach ($raiz in 'HKLM:\SOFTWARE\ODBC\ODBC.INI', 'HKLM:\SOFTWARE\WOW6432Node\ODBC\ODBC.INI', 'HKCU:\SOFTWARE\ODBC\ODBC.INI') {
        $v = Get-ItemProperty (Join-Path $raiz $Dsn) -ErrorAction SilentlyContinue
        if ($v) {
            $srv = @($v.Servername, $v.Server, $v.Host) | Where-Object { $_ } | Select-Object -First 1
            if ($srv) { $Servidor = $srv }
            if ($v.Port) { $Puerto = [int]$v.Port }
            if (-not $Base -and $v.Database) { $Base = $v.Database }
            if (-not $Usuario -and $v.Username) { $Usuario = $v.Username }
            break
        }
    }
}

Write-Host ''
Write-Host '== Red ==' -ForegroundColor Cyan
$redOk = Test-Red

$info = [ordered]@{}
$conexion = $null
if (-not $redOk) {
    Write-Estado 'INFO' 'Sin conexión de red no tiene sentido probar credenciales.'
} elseif ($SoloRed) {
    Write-Estado 'INFO' 'Modo -SoloRed: no se prueban credenciales.'
} else {
    if (-not $Base -or -not $Usuario) {
        if (-not $Base) { $Base = Read-Host 'Base de datos' }
        if (-not $Usuario) { $Usuario = Read-Host 'Usuario' }
    }
    Write-Host ''
    Write-Host '== Conexión ==' -ForegroundColor Cyan
    $exePsql = $(if ($UsarOdbc) { $null } else { Find-Psql })
    $driver = $(if ($Dsn) { $null } else { Find-DriverOdbc })

    if (-not $exePsql -and -not $driver -and -not $Dsn) {
        Add-Resultado 'Cliente' 'WARNING' 'No hay psql ni driver ODBC de PostgreSQL en este equipo.'
        if (Test-Driver32Solo) {
            Write-Estado 'INFO' 'Hay un driver ODBC de 32 bits: volver a correr con PowerShell de 32 bits:'
            Write-Estado 'INFO' "  $env:SystemRoot\SysWOW64\WindowsPowerShell\v1.0\powershell.exe -ExecutionPolicy Bypass -File `"$PSCommandPath`" ..."
        }
        Write-Estado 'INFO' 'Alternativas (no se instala nada automáticamente):'
        Write-Estado 'INFO' '  a) Instalar el Node portable del kit (installer\install-node.ps1) y usar "sync.cjs test": no necesita psql.'
        Write-Estado 'INFO' '  b) Bajar los "binaries" zip de PostgreSQL (EDB) en otra PC, descomprimir y usar -Psql <ruta>\bin\psql.exe.'
        Write-Estado 'INFO' '  c) Instalar el driver psqlODBC (requiere autorización del cliente).'
    } else {
        $segura = Read-Host -AsSecureString "Contraseña de '$Usuario' (no se muestra ni se guarda)"
        $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($segura)
        try {
            $clave = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr)
            if ($exePsql) { $conexion = New-ConexionPsql $exePsql $clave }
            else { $conexion = New-ConexionOdbc $driver $clave }
            # psql abre una conexión por consulta: la primera valida las credenciales.
            $v = & $conexion.query 'SELECT version()'
            $info.version = $v
            Add-Resultado 'Login' 'OK' ("Conectado con {0} como {1}" -f $conexion.tipo, $Usuario)
        } catch {
            $msg = $_.Exception.Message
            Add-Resultado 'Login' 'ERROR' $msg
            $pista = Get-Pista $msg
            if ($pista) { Write-Estado 'INFO' $pista }
            if ($conexion) { try { & $conexion.cerrar } catch { } }
            $conexion = $null
        } finally {
            [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
        }
        # La variable con la contraseña en texto se descarta. La versión psql la conserva solo dentro
        # de la clausura de esta sesión, que termina al salir del script.
        $clave = $null
    }
}

if ($conexion) {
    Write-Host ''
    Write-Host '== Consultas de lectura ==' -ForegroundColor Cyan
    $consultas = [ordered]@{
        version          = 'SELECT version()'
        base             = 'SELECT current_database()'
        usuario          = 'SELECT current_user'
        zonaHoraria      = "SELECT current_setting('TimeZone')"
        codificacion     = "SELECT current_setting('server_encoding')"
        esSuperusuario   = 'SELECT rolsuper::text FROM pg_roles WHERE rolname = current_user'
        esReplica        = 'SELECT pg_is_in_recovery()::text'
        tablasVisibles   = "SELECT count(*)::text FROM information_schema.tables WHERE table_schema NOT IN ('pg_catalog','information_schema')"
        tablasLegibles   = "SELECT count(*)::text FROM information_schema.table_privileges WHERE grantee IN (current_user, 'PUBLIC') AND privilege_type = 'SELECT'"
        sesionSoloLectura = "SELECT current_setting('transaction_read_only')"
    }
    foreach ($k in $consultas.Keys) {
        try {
            $v = & $conexion.query $consultas[$k]
            $info[$k] = $v
            Add-Resultado $k 'OK' $v
        } catch {
            $info[$k] = $null
            Add-Resultado $k 'WARNING' $_.Exception.Message
        }
    }
    if ($info.esSuperusuario -eq 'true') {
        Add-Resultado 'Seguridad' 'WARNING' "'$Usuario' es SUPERUSUARIO. Para el sincronizador pedir un usuario de solo lectura (ver docs\visita-cliente.md)."
    }
    if ($info.esReplica -eq 'true') { Write-Estado 'INFO' 'El servidor es una réplica de lectura: ideal para sincronizar sin cargar la base principal.' }

    if ($Explorar) {
        Write-Host ''
        Write-Host '== Estructura de la base (sin datos) ==' -ForegroundColor Cyan
        $sqlEsquema = @"
SELECT coalesce(json_agg(t ORDER BY t.esquema, t.tabla), '[]')::text FROM (
  SELECT n.nspname AS esquema, c.relname AS tabla,
    CASE c.relkind WHEN 'r' THEN 'tabla' WHEN 'p' THEN 'tabla particionada' WHEN 'v' THEN 'vista' WHEN 'm' THEN 'vista materializada' WHEN 'f' THEN 'tabla externa' END AS tipo,
    c.reltuples::bigint AS filas_estimadas,
    has_table_privilege(c.oid, 'SELECT') AS puede_leer,
    (SELECT json_agg(json_build_object('columna', a.attname, 'tipo', format_type(a.atttypid, a.atttypmod), 'admiteNulo', NOT a.attnotnull) ORDER BY a.attnum)
       FROM pg_attribute a WHERE a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped) AS columnas,
    (SELECT json_agg(a.attname) FROM pg_index i JOIN pg_attribute a ON a.attrelid = i.indrelid AND a.attnum = ANY(i.indkey)
       WHERE i.indrelid = c.oid AND i.indisprimary) AS clave_primaria,
    (SELECT json_agg(pg_get_indexdef(i.indexrelid)) FROM pg_index i WHERE i.indrelid = c.oid) AS indices
  FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE c.relkind IN ('r','p','v','m','f')
    AND n.nspname NOT IN ('pg_catalog','information_schema') AND n.nspname NOT LIKE 'pg_toast%' AND n.nspname NOT LIKE 'pg_temp%'
) t
"@
        $sqlCandidatas = @"
SELECT coalesce(string_agg(n.nspname || '.' || c.relname || '  (~' || c.reltuples::bigint || ' filas)', E'\n' ORDER BY c.reltuples DESC), '')
FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE c.relkind IN ('r','p','v','m') AND n.nspname NOT IN ('pg_catalog','information_schema')
  AND c.relname ~* '(venta|factur|comprob|pedido|remito|movim|item|detalle|cliente|articulo|producto|vendedor|cobranza|stock)'
"@
        try {
            $esquema = & $conexion.query ($sqlEsquema -replace "`r?`n", ' ')
            $carpeta = $(if ($Salida) { $Salida } else { Join-Path (Split-Path $PSScriptRoot -Parent) 'reports' })
            if (-not (Test-Path $carpeta)) { New-Item -ItemType Directory $carpeta -Force | Out-Null }
            $nombreBase = ($Base -replace '[^\w\-]', '_')
            $ruta = Join-Path $carpeta ("esquema-{0}-{1}.json" -f $nombreBase, (Get-Date -Format 'yyyyMMdd-HHmmss'))
            $meta = [ordered]@{ generado = (Get-Date).ToString('s'); servidor = $Servidor; puerto = $Puerto; base = $Base; usuario = $Usuario; version = $info.version } | ConvertTo-Json -Compress
            $contenido = $meta.Substring(0, $meta.Length - 1) + ',"tablas":' + $esquema + '}'
            [IO.File]::WriteAllText($ruta, $contenido, (New-Object System.Text.UTF8Encoding $false))
            Add-Resultado 'Estructura' 'OK' "Guardada en $ruta"
            $cand = & $conexion.query ($sqlCandidatas -replace "`r?`n", ' ')
            if ($cand) {
                Write-Estado 'INFO' 'Tablas que parecen de ventas/clientes/artículos (por nombre):'
                foreach ($l in ($cand -split "`n" | Select-Object -First 40)) { Write-Host "            $l" }
            }
        } catch {
            Add-Resultado 'Estructura' 'ERROR' $_.Exception.Message
            Write-Estado 'INFO' 'Si la versión de PostgreSQL es anterior a 9.4, json_build_object no existe: avisar para usar otra consulta.'
        }
    }
    try { & $conexion.cerrar } catch { }
}

# Guardar resultado (sin contraseña)
$estados = @($script:Resultados | ForEach-Object { $_.estado })
$general = $(if ($estados -contains 'ERROR') { 'ERROR' } elseif ($estados -contains 'WARNING') { 'WARNING' } else { 'OK' })
try {
    $carpeta = $(if ($Salida) { $Salida } else { Join-Path (Split-Path $PSScriptRoot -Parent) 'reports' })
    if (-not (Test-Path $carpeta)) { New-Item -ItemType Directory $carpeta -Force | Out-Null }
    $ruta = Join-Path $carpeta ("test-postgres-{0}.json" -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
    $rep = [ordered]@{
        fecha = $script:Inicio.ToString('yyyy-MM-ddTHH:mm:sszzz'); equipo = $env:COMPUTERNAME
        servidor = $Servidor; puerto = $Puerto; base = $Base; usuario = $Usuario; dsn = $Dsn
        estadoGeneral = $general; pasos = @($script:Resultados); servidorInfo = $info
    }
    [IO.File]::WriteAllText($ruta, ($rep | ConvertTo-Json -Depth 6), (New-Object System.Text.UTF8Encoding $false))
    Write-Host ''
    Write-Host "Resultado: $general   ($ruta)" -ForegroundColor $(if ($general -eq 'OK') { 'Green' } elseif ($general -eq 'WARNING') { 'Yellow' } else { 'Red' })
} catch {
    Write-Host "Resultado: $general (no se pudo guardar el archivo: $($_.Exception.Message))"
}
if ($general -eq 'ERROR') { exit 1 } else { exit 0 }
