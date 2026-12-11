<#
.SYNOPSIS
  Forja Data Bridge - Lanza el sincronizador (lo ejecuta el Programador de tareas).

.DESCRIPTION
  Vive en <instalación>\app\. Descifra la contraseña del usuario robot de Firebase (DPAPI de la
  máquina, secrets\firebase-password.bin), se la pasa a Node SOLO como variable de entorno del
  proceso y ejecuta app\sync.cjs con el node portable de runtime\node.

.EXAMPLE
  .\run-sync.ps1                 # sincroniza (lo que hace la tarea programada)
  .\run-sync.ps1 -Comando test   # prueba los .qvd + Firebase sin sincronizar
  .\run-sync.ps1 -Comando dry-run
#>
[CmdletBinding()]
param(
    [ValidateSet('run', 'test', 'dry-run', 'reset')]
    [string]$Comando = 'run',
    [string]$Job
)

$ErrorActionPreference = 'Stop'
$raiz = Split-Path $PSScriptRoot -Parent
$logWrapper = Join-Path $raiz 'logs\wrapper.log'
$entropia = [Text.Encoding]::UTF8.GetBytes('ForjaDataBridge/firebase')

function Write-Log {
    param([string]$t)
    try {
        New-Item -ItemType Directory (Split-Path $logWrapper) -Force | Out-Null
        Add-Content -Path $logWrapper -Value ("{0} {1}" -f (Get-Date).ToString('s'), $t) -Encoding UTF8
    } catch { }
}

$codigo = 1
try {
    $node = Join-Path $raiz 'runtime\node\node.exe'
    $bundle = Join-Path $PSScriptRoot 'sync.cjs'
    $config = Join-Path $raiz 'config.json'
    foreach ($f in $node, $bundle, $config) { if (-not (Test-Path $f)) { throw "Falta $f" } }

    $bin = Join-Path $raiz 'secrets\firebase-password.bin'
    if (-not (Test-Path $bin)) { throw "Falta $bin (instalar o usar install-sync.ps1 -CambiarClave)" }
    Add-Type -AssemblyName System.Security
    $plano = [Security.Cryptography.ProtectedData]::Unprotect([IO.File]::ReadAllBytes($bin), $entropia, 'LocalMachine')
    $env:FORJA_FIREBASE_PASSWORD = [Text.Encoding]::UTF8.GetString($plano)
    [Array]::Clear($plano, 0, $plano.Length)

    # Proxy opcional definido en config.json ("proxy": "http://servidor:puerto")
    $cfg = Get-Content $config -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($cfg.proxy) {
        $env:HTTPS_PROXY = $cfg.proxy
        $env:NODE_USE_ENV_PROXY = '1'
    }

    # --use-system-ca: Node confía en los certificados del almacén de Windows
    # (necesario si un firewall corporativo inspecciona HTTPS).
    $argumentos = @('--use-system-ca', $bundle, $Comando, '--config', $config)
    if ($Job) { $argumentos += @('--job', $Job) }
    & $node @argumentos
    $codigo = $LASTEXITCODE
    if ($codigo -ne 0 -and $Comando -eq 'run') { Write-Log "sync terminó con código $codigo (ver logs\sync-*.log)" }
} catch {
    Write-Log ("ERROR wrapper: " + $_.Exception.Message)
    Write-Host ("ERROR: " + $_.Exception.Message) -ForegroundColor Red
    $codigo = 1
} finally {
    Remove-Item Env:\FORJA_FIREBASE_PASSWORD -ErrorAction SilentlyContinue
}
exit $codigo
