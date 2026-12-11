@echo off
rem Forja Data Bridge - Paso 1: diagnostico del servidor (solo lectura)
title Forja Data Bridge - Diagnostico
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0diagnostic\diagnostico.ps1" -AbrirCarpeta
echo.
pause
