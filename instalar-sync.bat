@echo off
rem Forja Data Bridge - instalar el sincronizador QVD -> Firestore (requiere administrador)
title Forja Data Bridge - Instalar sincronizador
net session >nul 2>&1
if errorlevel 1 (
  echo Este paso requiere permisos de administrador.
  echo Clic derecho sobre instalar-sync.bat y elegir "Ejecutar como administrador".
  echo.
  pause
  exit /b 1
)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0installer\install-sync.ps1" %*
echo.
pause
