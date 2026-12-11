<#
.SYNOPSIS
  Forja Data Bridge - Instala el sincronizador QVD -> Firestore como tarea programada.

.DESCRIPTION
  Requiere administrador (crea una carpeta en C:\ y una tarea que corre como SYSTEM).
  Pasos, cada uno visible y con confirmación:
    1. Crea C:\ForjaDataBridge\ {app, runtime, secrets, state, logs}
    2. Copia el sincronizador (sync\dist\sync.cjs), el lanzador, config.json y los
       archivos de transformación que el config use (ej. transform.cjs)
    3. Instala Node portable (install-node.ps1) si hace falta
    4. Pide la contraseña del usuario robot de Firebase (npm run seed:sync-user en el repo del CRM),
       la guarda cifrada con DPAPI en secrets\firebase-password.bin y restringe la carpeta secrets
       a SYSTEM y Administradores (+ el usuario de la tarea).
       El robot solo puede escribir las colecciones erp_* y _bridge (lo imponen las reglas de Firestore).
    5. Ejecuta "test" (archivos .qvd + Firestore) antes de programar nada
    6. Registra la tarea \Forja\ForjaDataBridge-Sync cada N minutos

  No abre puertos ni toca el firewall. Los .qvd solo se leen.

.EXAMPLE
  .\install-sync.ps1        # busca la carpeta de los .qvd y propone el usuario de Windows
.EXAMPLE
  .\install-sync.ps1 -CarpetaQvd \\192.168.0.103\datos\QVD_Extract -Usuario EQUIPO\usuario
.EXAMPLE
  .\install-sync.ps1 -CambiarClave          # después de regenerar la contraseña del robot
.EXAMPLE
  .\install-sync.ps1 -SoloActualizar        # reemplaza solo el programa (después de bajar una versión nueva)
.EXAMPLE
  .\install-sync.ps1 -Desinstalar
#>
[CmdletBinding()]
param(
    [string]$Destino = 'C:\ForjaDataBridge',
    # config.json ya editado (por defecto sync\clients\hd\config.json del kit)
    [string]$Config,
    [ValidateRange(1, 1440)]
    [int]$IntervaloMinutos = 30,
    # Usuario de Windows para la tarea. Si la carpeta está en la red y no se indica, se propone
    # el usuario con la sesión abierta en la PC. Si la carpeta es local, por defecto SYSTEM.
    [string]$Usuario,
    # Carpeta de los .qvd. Si no se indica, se usa la del config o se busca (ver "qvdBuscar" en el config).
    [string]$CarpetaQvd,
    [switch]$SoloActualizar,
    [switch]$CambiarClave,
    [switch]$Desinstalar
)

$ErrorActionPreference = 'Stop'
$kit = Split-Path $PSScriptRoot -Parent
$tarea = 'ForjaDataBridge-Sync'
$rutaTarea = '\Forja\'
$entropia = [Text.Encoding]::UTF8.GetBytes('ForjaDataBridge/firebase')

function Write-Paso { param([string]$t, [string]$c = 'Gray') Write-Host "  $t" -ForegroundColor $c }
# Pide la contraseña del robot y la guarda cifrada con DPAPI de la máquina (copiada a otro equipo no sirve).
function Save-Clave {
    param([string]$Carpeta, [string]$Email)
    $clave = Read-Host -AsSecureString "  Contraseña del usuario robot $Email"
    if ($clave.Length -eq 0) { Write-Paso 'No se ingresó la contraseña.' Red; exit 1 }
    Add-Type -AssemblyName System.Security
    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($clave)
    try {
        $bytes = [Text.Encoding]::UTF8.GetBytes([Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr))
        $cifrado = [Security.Cryptography.ProtectedData]::Protect($bytes, $entropia, 'LocalMachine')
        [IO.File]::WriteAllBytes((Join-Path $Carpeta 'firebase-password.bin'), $cifrado)
        [Array]::Clear($bytes, 0, $bytes.Length)
    } finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
    Write-Paso 'Contraseña guardada cifrada (solo se puede descifrar en este equipo).' Green
}
# ¿Esta carpeta tiene los .qvd? (se reconoce por un archivo que siempre está)
function Test-CarpetaQvd {
    param([string]$Ruta, [string]$Clave)
    if (-not $Ruta) { return $false }
    try { return [IO.File]::Exists([IO.Path]::Combine($Ruta, $Clave)) } catch { return $false }
}

# Busca la carpeta de los .qvd: rutas conocidas en cada carpeta compartida de los servidores
# indicados y en las unidades de red, y si no aparece, una búsqueda corta (3 niveles, máx. 90 s).
# Solo lee nombres de carpetas.
function Find-CarpetaQvd {
    param($Buscar, [string]$Clave)
    $candidatas = New-Object System.Collections.Generic.List[string]
    foreach ($l in @($Buscar.local)) { if ($l) { $candidatas.Add([string]$l) } }

    $raices = New-Object System.Collections.Generic.List[string]
    foreach ($srv in @($Buscar.servidores)) {
        if (-not $srv) { continue }
        Write-Paso "  Carpetas compartidas de \\$srv ..."
        foreach ($linea in @(& net.exe view "\\$srv" 2>$null)) {
            if ($linea -match '^(.+?)\s{2,}(Disco|Disk)\b') { $raices.Add("\\$srv\" + $Matches[1].Trim()) }
        }
        $raices.Add("\\$srv\E$")   # recurso administrativo del disco E: (solo si hay permiso)
    }
    foreach ($linea in @(& net.exe use 2>$null)) {
        if ($linea -match '(\\\\[^\s]+)') { $raices.Add($Matches[1]) }
    }
    $raices = @($raices | Select-Object -Unique)
    if ($raices.Count) { Write-Paso ("  Recursos: " + ($raices -join ', ')) }

    foreach ($r in $raices) { foreach ($rel in @($Buscar.rutas)) { if ($rel) { $candidatas.Add([IO.Path]::Combine($r, [string]$rel)) } } }
    foreach ($c in ($candidatas | Select-Object -Unique)) {
        if (Test-CarpetaQvd $c $Clave) { return $c }
    }

    Write-Paso '  No está en las rutas conocidas; buscando carpetas (hasta 90 segundos)...'
    $limite = (Get-Date).AddSeconds(90)
    $cola = New-Object System.Collections.Queue
    foreach ($r in $raices) { $cola.Enqueue(@($r, 0)) }
    while ($cola.Count -and (Get-Date) -lt $limite) {
        $item = $cola.Dequeue()
        if (Test-CarpetaQvd $item[0] $Clave) { return $item[0] }
        if ($item[1] -ge 3) { continue }
        try { $hijas = [IO.Directory]::GetDirectories($item[0]) } catch { continue }
        foreach ($h in $hijas) { $cola.Enqueue(@($h, $item[1] + 1)) }
    }
    return $null
}

function Confirm-Paso {
    param([string]$Pregunta)
    $r = Read-Host "  $Pregunta (s/N)"
    return ($r -match '^[sSyY]')
}

Write-Host ''
Write-Host 'Forja Data Bridge - Instalación del sincronizador' -ForegroundColor White

$esAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $esAdmin) {
    Write-Paso 'Este paso necesita administrador: clic derecho en instalar-sync.bat -> "Ejecutar como administrador".' Red
    exit 1
}

# ---------------------------------------------------------------------------
# Desinstalar
# ---------------------------------------------------------------------------
if ($Desinstalar) {
    if (Get-ScheduledTask -TaskName $tarea -TaskPath $rutaTarea -ErrorAction SilentlyContinue) {
        Unregister-ScheduledTask -TaskName $tarea -TaskPath $rutaTarea -Confirm:$false
        Write-Paso 'Tarea programada eliminada.' Green
    } else { Write-Paso 'No había tarea programada.' }
    if ((Test-Path $Destino) -and (Confirm-Paso "¿Borrar también $Destino (programa, secretos, estado y logs)?")) {
        Remove-Item $Destino -Recurse -Force
        Write-Paso "$Destino eliminado." Green
    }
    Write-Paso 'Nota: los datos ya enviados a Firestore no se borran.'
    exit 0
}

# ---------------------------------------------------------------------------
# Cambiar la contraseña del robot (después de npm run seed:sync-user)
# ---------------------------------------------------------------------------
if ($CambiarClave) {
    $cfgInst = Join-Path $Destino 'config.json'
    if (-not (Test-Path $cfgInst)) { Write-Paso "No hay una instalación en $Destino." Red; exit 1 }
    $cfgActual = Get-Content $cfgInst -Raw -Encoding UTF8 | ConvertFrom-Json
    Save-Clave -Carpeta (Join-Path $Destino 'secrets') -Email $cfgActual.firebase.email
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $Destino 'app\run-sync.ps1') -Comando test
    exit $LASTEXITCODE
}

# ---------------------------------------------------------------------------
# Validaciones previas
# ---------------------------------------------------------------------------
$bundle = Join-Path $kit 'sync\dist\sync.cjs'
if (-not (Test-Path $bundle)) { Write-Paso "Falta $bundle (el kit está incompleto)." Red; exit 1 }

if (-not $SoloActualizar) {
    if (-not $Config) { $Config = Join-Path $kit 'sync\clients\hd\config.json' }
    if (-not (Test-Path $Config)) {
        Write-Paso "No existe $Config." Red
        exit 1
    }
    try { $cfg = Get-Content $Config -Raw -Encoding UTF8 | ConvertFrom-Json } catch { Write-Paso "config.json no es JSON válido: $($_.Exception.Message)" Red; exit 1 }
    if (-not $cfg.firebase.email -or -not $cfg.firebase.apiKey) { Write-Paso 'Faltan firebase.email y firebase.apiKey en el config.' Red; exit 1 }

    # --- Carpeta de los .qvd ---
    $clave = 'EncabezadoServer1.qvd'
    if ($cfg.qvdBuscar -and $cfg.qvdBuscar.archivoClave) { $clave = [string]$cfg.qvdBuscar.archivoClave }
    $carpeta = $CarpetaQvd
    if (-not $carpeta -and $cfg.qvdFolder -and $cfg.qvdFolder -notmatch 'COMPLETAR') { $carpeta = [string]$cfg.qvdFolder }
    if ($carpeta) { $carpeta = $carpeta.Trim().Trim('"').TrimEnd('\') }
    # Unidad mapeada (Z:) -> ruta de red: la tarea programada no ve las unidades mapeadas.
    if ($carpeta -match '^[A-Za-z]:') {
        $disco = Get-CimInstance Win32_LogicalDisk -Filter ("DeviceID='{0}'" -f $carpeta.Substring(0, 2).ToUpper()) -ErrorAction SilentlyContinue
        if ($disco -and $disco.DriveType -eq 4 -and $disco.ProviderName) { $carpeta = $disco.ProviderName + $carpeta.Substring(2) }
    }
    if (-not (Test-CarpetaQvd $carpeta $clave)) {
        Write-Host ''
        if ($carpeta) { Write-Paso "En $carpeta no está $clave." Yellow }
        Write-Paso 'Buscando la carpeta de los .qvd...' White
        $hallada = $null
        if ($cfg.qvdBuscar) { $hallada = Find-CarpetaQvd -Buscar $cfg.qvdBuscar -Clave $clave }
        if ($hallada) {
            Write-Paso "Encontrada: $hallada" Green
            if (-not (Confirm-Paso '¿Usar esta carpeta?')) { $hallada = $null }
        }
        if (-not $hallada) {
            Write-Paso 'No la encontré. En QlikView es la variable vQVDExtract; escribila como ruta de red (\\servidor\carpeta\...).' Yellow
            $hallada = (Read-Host '  Carpeta de los .qvd').Trim().Trim('"').TrimEnd('\')
            if (-not (Test-CarpetaQvd $hallada $clave)) { Write-Paso "En $hallada no está $clave (o no hay permiso para leerla)." Red; exit 1 }
        }
        $carpeta = $hallada
    }
    $cfg | Add-Member -NotePropertyName qvdFolder -NotePropertyValue $carpeta -Force

    # --- Usuario de la tarea ---
    # Como SYSTEM la tarea entra a la red con la cuenta del equipo, que normalmente no tiene permiso
    # en la carpeta compartida: hace falta un usuario de Windows que sí lo tenga.
    if ($carpeta.StartsWith('\\') -and -not $Usuario) {
        $sesion = [string](Get-CimInstance Win32_ComputerSystem).UserName   # quien tiene la sesión abierta, ej. EQUIPO\PC
        Write-Host ''
        Write-Paso 'La carpeta está en la red: la tarea tiene que correr con un usuario de Windows que pueda abrirla.' White
        if ($sesion) {
            $r = (Read-Host "  Usuario para la tarea (Enter = $sesion)").Trim()
            # "s"/"si" = aceptar el propuesto (todas las demás preguntas se contestan con s)
            if (-not $r -or $r -match '^(s|si|sí|y|yes)$') { $Usuario = $sesion } else { $Usuario = $r }
        } else {
            $Usuario = (Read-Host '  Usuario para la tarea (EQUIPO\usuario)').Trim()
        }
        if (-not $Usuario) { Write-Paso 'Sin usuario no se puede leer la carpeta de red.' Red; exit 1 }
    }
    if ($Usuario) {
        # El usuario tiene que existir (si no, fallan los permisos y la tarea).
        try { [void](New-Object Security.Principal.NTAccount($Usuario)).Translate([Security.Principal.SecurityIdentifier]) }
        catch { Write-Paso "No existe el usuario de Windows '$Usuario'. Volver a ejecutar y apretar Enter para usar el propuesto." Red; exit 1 }
    }

    Write-Host ''
    Write-Paso 'Resumen:' White
    Write-Paso "  Carpeta de instalación : $Destino"
    Write-Paso "  Carpeta de QVD         : $carpeta"
    Write-Paso "  Firebase               : proyecto $($cfg.firebase.projectId), usuario robot $($cfg.firebase.email)"
    Write-Paso "  Jobs                   : $(($cfg.jobs | ForEach-Object { "$($_.name) -> $($_.collection)" }) -join ', ')"
    Write-Paso "  Frecuencia             : cada $IntervaloMinutos minutos, como $(if ($Usuario) { $Usuario } else { 'SYSTEM' })"
    if (-not (Confirm-Paso '¿Instalar?')) { Write-Paso 'Cancelado.' Yellow; exit 1 }
}

# ---------------------------------------------------------------------------
# 1-2. Carpetas y archivos
# ---------------------------------------------------------------------------
foreach ($d in 'app', 'runtime', 'secrets', 'state', 'logs') { New-Item -ItemType Directory (Join-Path $Destino $d) -Force | Out-Null }
Copy-Item $bundle (Join-Path $Destino 'app\sync.cjs') -Force
Copy-Item (Join-Path $PSScriptRoot 'run-sync.ps1') (Join-Path $Destino 'app\run-sync.ps1') -Force
Copy-Item (Join-Path $PSScriptRoot 'run-hidden.vbs') (Join-Path $Destino 'app\run-hidden.vbs') -Force
if (-not $SoloActualizar) {
    # Transformaciones y generadores ("archivo.cjs#funcion", relativos al config): se copian junto al config instalado.
    $cfgDir = Split-Path (Resolve-Path $Config).Path -Parent
    foreach ($j in @($cfg.jobs)) {
        foreach ($campo in 'transform', 'generator') {
            if (-not $j.$campo) { continue }
            $partes = ([string]$j.$campo).Split('#')
            $origen = $partes[0]
            if (-not [IO.Path]::IsPathRooted($origen)) { $origen = Join-Path $cfgDir $origen }
            if (-not (Test-Path -LiteralPath $origen)) { Write-Paso "Falta el archivo de transformación $origen" Red; exit 1 }
            $nombre = Split-Path $origen -Leaf
            Copy-Item -LiteralPath $origen (Join-Path $Destino $nombre) -Force
            $j.$campo = $nombre + $(if ($partes.Length -gt 1) { '#' + $partes[1] } else { '' })
        }
    }
}
Write-Paso 'Programa copiado.' Green

# ---------------------------------------------------------------------------
# 3. Node portable
# ---------------------------------------------------------------------------
$nodeDestino = Join-Path $Destino 'runtime\node'
$nodeKit = Join-Path $kit 'runtime\node'
if (-not (Test-Path (Join-Path $nodeDestino 'node.exe'))) {
    if (Test-Path (Join-Path $nodeKit 'node.exe')) {
        $firma = Get-AuthenticodeSignature (Join-Path $nodeKit 'node.exe')
        if ($firma.Status -ne 'Valid') { Write-Paso 'El node.exe del kit no tiene firma válida.' Red; exit 1 }
        Copy-Item $nodeKit $nodeDestino -Recurse -Force
        Write-Paso 'Node portable copiado desde el kit.' Green
    } else {
        & (Join-Path $PSScriptRoot 'install-node.ps1') -Destino $nodeDestino -Confirmar
        if ($LASTEXITCODE -ne 0) { Write-Paso 'No se pudo instalar Node.' Red; exit 1 }
    }
}

if ($SoloActualizar) {
    Write-Paso 'Actualización lista. Probando...'
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $Destino 'app\run-sync.ps1') -Comando test
    exit $LASTEXITCODE
}

# ---------------------------------------------------------------------------
# 4. Secretos
# ---------------------------------------------------------------------------
$secrets = Join-Path $Destino 'secrets'
# Permisos: solo SYSTEM (S-1-5-18) y Administradores (S-1-5-32-544); se usan SIDs porque
# los nombres de grupo cambian según el idioma de Windows.
$permisos = @('/inheritance:r', '/grant:r', '*S-1-5-18:(OI)(CI)F', '/grant:r', '*S-1-5-32-544:(OI)(CI)F')
if ($Usuario) { $permisos += @('/grant:r', "${Usuario}:(OI)(CI)R") }
& icacls.exe $secrets @permisos | Out-Null
if ($LASTEXITCODE -ne 0) { Write-Paso 'No se pudieron restringir los permisos de la carpeta secrets.' Red; exit 1 }
if ($Usuario) {
    # El usuario de la tarea necesita escribir estado y logs.
    foreach ($d in 'state', 'logs') { & icacls.exe (Join-Path $Destino $d) /grant "${Usuario}:(OI)(CI)M" | Out-Null }
}

if ((Test-Path (Join-Path $secrets 'firebase-password.bin')) -and (Confirm-Paso 'Ya hay una contraseña del robot guardada. ¿Usar esa?')) {
    Write-Paso 'Se usa la contraseña guardada.' Green
} else {
    Save-Clave -Carpeta $secrets -Email $cfg.firebase.email
}

$cfgInst = Join-Path $Destino 'config.json'
[IO.File]::WriteAllText($cfgInst, ($cfg | ConvertTo-Json -Depth 10), (New-Object System.Text.UTF8Encoding $false))

# ---------------------------------------------------------------------------
# 5. Prueba
# ---------------------------------------------------------------------------
Write-Host ''
Write-Paso 'Probando archivos .qvd, transformaciones y Firestore...' White
& powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $Destino 'app\run-sync.ps1') -Comando test
if ($LASTEXITCODE -ne 0) {
    Write-Paso 'La prueba falló. Corregir y volver a ejecutar, o probar a mano con:' Red
    Write-Paso "  powershell -ExecutionPolicy Bypass -File $Destino\app\run-sync.ps1 -Comando test"
    if (-not (Confirm-Paso '¿Programar la tarea de todas formas?')) { exit 1 }
}

# ---------------------------------------------------------------------------
# 6. Tarea programada
# ---------------------------------------------------------------------------
$ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$accion = New-ScheduledTaskAction -Execute $ps -WorkingDirectory $Destino `
    -Argument ('-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}"' -f (Join-Path $Destino 'app\run-sync.ps1'))
$disparador = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes $IntervaloMinutos)
# Sin duración = se repite indefinidamente. En Server 2012 R2 hace falta indicarla:
if (-not $disparador.Repetition.Duration -and [Environment]::OSVersion.Version -lt [version]'10.0') {
    $disparador = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes $IntervaloMinutos) -RepetitionDuration (New-TimeSpan -Days 3650)
}
$ajustes = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 30) `
    -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
$descripcion = 'Forja Data Bridge: sincroniza los .qvd de QlikView hacia Firestore. Logs en ' + (Join-Path $Destino 'logs')

if ($Usuario) {
    $cred = Get-Credential -UserName $Usuario -Message "Contraseña de Windows de $Usuario (si no tiene, dejar vacío y Aceptar)"
    if (-not $cred) { Write-Paso 'Cancelado.' Yellow; exit 1 }
    $clave = $cred.GetNetworkCredential().Password
    try {
        if ($clave) {
            # Con contraseña: corre aunque nadie haya iniciado sesión.
            Register-ScheduledTask -TaskName $tarea -TaskPath $rutaTarea -Action $accion -Trigger $disparador -Settings $ajustes `
                -User $cred.UserName -Password $clave -RunLevel Limited -Description $descripcion -Force | Out-Null
        } else {
            # Sin contraseña Windows no deja guardar la tarea para que corra sola: corre mientras ese
            # usuario tenga la sesión abierta, en segundo plano (run-hidden.vbs evita que se vea una ventana).
            Write-Paso "$Usuario no tiene contraseña: la tarea va a correr mientras ese usuario tenga la sesión abierta (sin ventanas)." Yellow
            $accionOculta = New-ScheduledTaskAction -Execute (Join-Path $env:SystemRoot 'System32\wscript.exe') -WorkingDirectory $Destino `
                -Argument ('//B //NoLogo "{0}"' -f (Join-Path $Destino 'app\run-hidden.vbs'))
            $principal = New-ScheduledTaskPrincipal -UserId $Usuario -LogonType Interactive -RunLevel Limited
            Register-ScheduledTask -TaskName $tarea -TaskPath $rutaTarea -Action $accionOculta -Trigger $disparador -Settings $ajustes `
                -Principal $principal -Description $descripcion -Force | Out-Null
        }
    } catch {
        Write-Paso "No se pudo registrar la tarea con $Usuario : $($_.Exception.Message)" Red
        Write-Paso 'Causa típica: contraseña de Windows incorrecta.' Yellow
        exit 1
    }
} else {
    $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    Register-ScheduledTask -TaskName $tarea -TaskPath $rutaTarea -Action $accion -Trigger $disparador -Settings $ajustes `
        -Principal $principal -Description $descripcion -Force | Out-Null
}
Write-Paso "Tarea $rutaTarea$tarea registrada: cada $IntervaloMinutos minutos." Green

Write-Host ''
Write-Paso 'Listo. Para verificar:' White
Write-Paso "  - Logs:        $Destino\logs\sync-AAAA-MM-DD.log"
Write-Paso "  - Firestore:   documento $($cfg.firebase.statusCollection)/$($cfg.agentId) (último estado; colección _bridge si no se cambió)"
Write-Paso "  - Manual:      powershell -ExecutionPolicy Bypass -File $Destino\app\run-sync.ps1"
Write-Paso "  - Desinstalar: install-sync.ps1 -Desinstalar"
exit 0
