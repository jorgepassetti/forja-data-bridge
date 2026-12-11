@echo off
rem Forja Data Bridge - Paso 1b: diagnostico de la PC que tiene QlikView (solo lectura)
title Forja Data Bridge - Diagnostico QlikView
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0diagnostic\diagnostico-qlikview.ps1" -AbrirCarpeta %*
echo.
pause
