@echo off
rem Forja Data Bridge - Paso 2: prueba de conexion a PostgreSQL (solo lectura)
title Forja Data Bridge - Prueba PostgreSQL
setlocal
set "SERVIDOR=127.0.0.1"
set "PUERTO=5432"
set /p "SERVIDOR=Servidor PostgreSQL [127.0.0.1]: "
set /p "PUERTO=Puerto [5432]: "
set /p "BASE=Base de datos: "
set /p "USUARIO=Usuario: "
set "EXPLORAR="
set /p "RESP=Exportar estructura de la base (tablas y columnas, sin datos)? (s/n) [s]: "
if /i not "%RESP%"=="n" set "EXPLORAR=-Explorar"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0diagnostic\test-postgres.ps1" -Servidor "%SERVIDOR%" -Puerto %PUERTO% -Base "%BASE%" -Usuario "%USUARIO%" %EXPLORAR%
echo.
pause
