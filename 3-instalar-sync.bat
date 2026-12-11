@echo off
rem Forja Data Bridge - Paso 3: instalar el sincronizador (requiere administrador)
title Forja Data Bridge - Instalar sincronizador
net session >nul 2>&1
if errorlevel 1 (
  echo Este paso requiere permisos de administrador.
  echo Clic derecho sobre 3-instalar-sync.bat y elegir "Ejecutar como administrador".
  echo.
  pause
  exit /b 1
)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0installer\install-sync.ps1" %*
echo.
pause
