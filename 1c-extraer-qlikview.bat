@echo off
rem Forja Data Bridge - Paso 1c: extraer y analizar los scripts de carga de QlikView (solo lectura)
rem Cerrar QlikView antes de ejecutar. Trabaja sobre copias de los .qvw.
title Forja Data Bridge - Scripts de QlikView
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0diagnostic\extraer-qlikview.ps1" -AbrirCarpeta %*
echo.
pause
