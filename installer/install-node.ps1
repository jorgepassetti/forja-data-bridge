<#
.SYNOPSIS
  Forja Data Bridge - Instala Node.js PORTABLE (zip oficial) para el sincronizador.

.DESCRIPTION
  - No usa el instalador MSI, no toca el PATH ni el registro y no requiere administrador:
    descomprime node.exe en una carpeta propia (por defecto runtime\node del kit).
  - Descarga SOLO desde https://nodejs.org/dist/.
  - Verifica el SHA-256 contra SHASUMS256.txt oficial y la firma digital (Authenticode)
    de node.exe emitida a "OpenJS Foundation". Si algo no coincide, borra y aborta.
  - Pide confirmación explícita antes de instalar (salvo -Confirmar).
  - Sin Internet: bajar en otra PC el zip y SHASUMS256.txt de nodejs.org/dist/vX.Y.Z/
    y usar -ZipLocal (con SHASUMS256.txt en la misma carpeta).

.EXAMPLE
  .\install-node.ps1                       # última LTS
  .\install-node.ps1 -Version 22.12.0
  .\install-node.ps1 -ZipLocal D:\node-v22.12.0-win-x64.zip
#>
[CmdletBinding()]
param(
    # 'lts' (última LTS) o una versión exacta, ej. 22.12.0
    [string]$Version = 'lts',
    [string]$Destino,
    [string]$ZipLocal,
    # Versión mínima aceptada (--use-system-ca y NODE_USE_ENV_PROXY)
    [string]$Minima = '22.21.0',
    # No preguntar (lo usa install-sync.ps1 después de que el usuario ya confirmó)
    [switch]$Confirmar
)

$ErrorActionPreference = 'Stop'
$base = 'https://nodejs.org/dist'
if (-not $Destino) { $Destino = Join-Path (Split-Path $PSScriptRoot -Parent) 'runtime\node' }

function Write-Paso { param([string]$t, [string]$c = 'Gray') Write-Host "  $t" -ForegroundColor $c }

Write-Host ''
Write-Host 'Forja Data Bridge - Node.js portable' -ForegroundColor White

# 1. ¿Qué hay instalado?
$sistema = Get-Command node -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
if ($sistema) { Write-Paso ("Node del sistema: {0} ({1})" -f (& $sistema.Path --version), $sistema.Path) }
else { Write-Paso 'Node no está instalado en el sistema (no hace falta: se usa uno portable).' }
$exeDestino = Join-Path $Destino 'node.exe'
if (Test-Path $exeDestino) {
    $actual = (& $exeDestino --version).Trim()
    Write-Paso "Node portable ya presente en ${Destino}: $actual"
    if ([version]$actual.TrimStart('v') -ge [version]$Minima -and $Version -eq 'lts' -and -not $ZipLocal) {
        Write-Paso 'Cumple la versión mínima: no se hace nada.' Green
        exit 0
    }
}

$arq = switch ($env:PROCESSOR_ARCHITECTURE) { 'AMD64' { 'x64' } 'ARM64' { 'arm64' } default { 'x86' } }
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
$ProgressPreference = 'SilentlyContinue'   # acelera Invoke-WebRequest en PS 5.1

$tmp = Join-Path $env:TEMP ("fdb-node-" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory $tmp | Out-Null
try {
    # 2. Resolver versión y obtener los hashes oficiales
    if ($ZipLocal) {
        $zip = (Resolve-Path $ZipLocal).Path
        if ((Split-Path $zip -Leaf) -notmatch '^node-v(\d+\.\d+\.\d+)-win-(x64|arm64|x86)\.zip$') { throw 'El archivo no tiene el nombre oficial node-vX.Y.Z-win-ARQ.zip' }
        $Version = $Matches[1]
        $shaFile = Join-Path (Split-Path $zip) 'SHASUMS256.txt'
        if (-not (Test-Path $shaFile)) { throw "Falta SHASUMS256.txt junto al zip (bajarlo de $base/v$Version/SHASUMS256.txt)" }
        $shasums = Get-Content $shaFile -Raw
    } else {
        if ($Version -eq 'lts') {
            $indice = Invoke-RestMethod -UseBasicParsing "$base/index.json" -TimeoutSec 30
            $Version = ($indice | Where-Object { $_.lts } | Select-Object -First 1).version.TrimStart('v')
        }
        $shasums = (Invoke-WebRequest -UseBasicParsing "$base/v$Version/SHASUMS256.txt" -TimeoutSec 30).Content
        if ($shasums -is [byte[]]) { $shasums = [Text.Encoding]::ASCII.GetString($shasums) }
    }
    if ([version]$Version -lt [version]$Minima) { throw "Node $Version es anterior a la mínima soportada ($Minima)" }
    $nombreZip = "node-v$Version-win-$arq.zip"
    $linea = ($shasums -split "`r?`n") | Where-Object { $_ -match "\s$([regex]::Escape($nombreZip))$" } | Select-Object -First 1
    if (-not $linea) { throw "SHASUMS256.txt no lista $nombreZip" }
    $hashEsperado = ($linea -split '\s+')[0].ToUpper()

    # 3. Confirmación explícita
    Write-Host ''
    Write-Paso "Se va a instalar Node.js v$Version ($arq) portable en: $Destino" White
    Write-Paso "Origen: $(if ($ZipLocal) { $zip } else { "$base/v$Version/$nombreZip" })"
    if (-not $Confirmar) {
        $r = Read-Host '  ¿Continuar? (s/N)'
        if ($r -notmatch '^[sSyY]') { Write-Paso 'Cancelado. No se instaló nada.' Yellow; exit 1 }
    }

    # 4. Descarga y verificación de hash
    if (-not $ZipLocal) {
        $zip = Join-Path $tmp $nombreZip
        Write-Paso "Descargando $nombreZip ..."
        Invoke-WebRequest -UseBasicParsing "$base/v$Version/$nombreZip" -OutFile $zip -TimeoutSec 600
    }
    $hash = (Get-FileHash $zip -Algorithm SHA256).Hash.ToUpper()
    if ($hash -ne $hashEsperado) { throw "El SHA-256 no coincide (esperado $hashEsperado, obtenido $hash). Archivo descartado." }
    Write-Paso 'SHA-256 verificado contra SHASUMS256.txt oficial' Green

    # 5. Descomprimir en temporal y verificar la firma de node.exe ANTES de dejarlo en destino
    $extraido = Join-Path $tmp 'x'
    Expand-Archive -Path $zip -DestinationPath $extraido -Force
    $carpeta = Get-ChildItem $extraido -Directory | Select-Object -First 1
    $exe = Join-Path $carpeta.FullName 'node.exe'
    $firma = Get-AuthenticodeSignature $exe
    if ($firma.Status -ne 'Valid' -or $firma.SignerCertificate.Subject -notmatch 'OpenJS Foundation') {
        throw "Firma digital inválida en node.exe (estado: $($firma.Status), firmante: $($firma.SignerCertificate.Subject))"
    }
    Write-Paso "Firma digital válida: $($firma.SignerCertificate.Subject -replace ',.*$', '')" Green

    # 6. Instalar (reemplaza una versión portable anterior en la misma carpeta)
    if (Test-Path $Destino) { Remove-Item $Destino -Recurse -Force }
    New-Item -ItemType Directory (Split-Path $Destino) -Force | Out-Null
    Move-Item $carpeta.FullName $Destino

    # 7. Verificación final
    $v = (& (Join-Path $Destino 'node.exe') --version).Trim()
    Write-Paso "Node $v instalado en $Destino" Green
    exit 0
} catch {
    Write-Paso ("ERROR: " + $_.Exception.Message) Red
    exit 1
} finally {
    Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
}
