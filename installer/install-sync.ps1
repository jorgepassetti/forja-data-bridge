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
  .\install-sync.ps1                        # tarea como SYSTEM (carpeta de QVD local)
.EXAMPLE
  .\install-sync.ps1 -Usuario EQUIPO\usuario  # tarea con un usuario (carpeta de QVD en la red)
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
    [int]$IntervaloMinutos = 5,
    # Usuario de Windows para la tarea (por defecto SYSTEM). Ej: DOMINIO\svc_forja
    [string]$Usuario,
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

    Write-Host ''
    Write-Paso 'Resumen:' White
    Write-Paso "  Carpeta de instalación : $Destino"
    if ($cfg.qvdFolder -match 'COMPLETAR') { Write-Paso 'Falta completar "qvdFolder" en el config (carpeta de los .qvd).' Red; exit 1 }
    if ($cfg.qvdFolder) {
        Write-Paso "  Carpeta de QVD         : $($cfg.qvdFolder)"
        if (-not (Test-Path -LiteralPath $cfg.qvdFolder)) { Write-Paso '  Atención: esa carpeta no existe o no es accesible desde esta sesión.' Yellow }
        # Una tarea como SYSTEM no ve unidades mapeadas (Z:) y en carpetas de red entra con la cuenta
        # del equipo, que normalmente no tiene permiso en el recurso compartido.
        $esRed = $cfg.qvdFolder.StartsWith('\\')
        if (-not $esRed -and $cfg.qvdFolder -match '^[A-Za-z]:') {
            try { $esRed = ([IO.DriveInfo]$cfg.qvdFolder.Substring(0, 2)).DriveType -eq 'Network' } catch { $esRed = $false }
        }
        if ($esRed -and $cfg.qvdFolder -match '^[A-Za-z]:') {
            Write-Paso '  Atención: es una unidad de red mapeada; la tarea no la verá. Usar la ruta UNC (\\SERVIDOR\carpeta) en qvdFolder.' Yellow
        }
        if ($esRed -and -not $Usuario) {
            Write-Paso '  Atención: carpeta de red + tarea como SYSTEM: probablemente no tenga permiso. Recomendado: -Usuario EQUIPO\usuario.' Yellow
        }
    }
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
if (-not $SoloActualizar) {
    # Transformaciones ("archivo.cjs#funcion", relativas al config): se copian junto al config instalado.
    $cfgDir = Split-Path (Resolve-Path $Config).Path -Parent
    foreach ($j in @($cfg.jobs)) {
        if (-not $j.transform) { continue }
        $partes = ([string]$j.transform).Split('#')
        $origen = $partes[0]
        if (-not [IO.Path]::IsPathRooted($origen)) { $origen = Join-Path $cfgDir $origen }
        if (-not (Test-Path -LiteralPath $origen)) { Write-Paso "Falta el archivo de transformación $origen" Red; exit 1 }
        $nombre = Split-Path $origen -Leaf
        Copy-Item -LiteralPath $origen (Join-Path $Destino $nombre) -Force
        $j.transform = $nombre + $(if ($partes.Length -gt 1) { '#' + $partes[1] } else { '' })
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

Save-Clave -Carpeta $secrets -Email $cfg.firebase.email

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
    $cred = Get-Credential -UserName $Usuario -Message 'Contraseña de Windows del usuario que ejecutará la tarea'
    Register-ScheduledTask -TaskName $tarea -TaskPath $rutaTarea -Action $accion -Trigger $disparador -Settings $ajustes `
        -User $cred.UserName -Password $cred.GetNetworkCredential().Password -RunLevel Limited -Description $descripcion -Force | Out-Null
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
