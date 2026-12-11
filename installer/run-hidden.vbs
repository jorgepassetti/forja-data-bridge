' Forja Data Bridge - lanza run-sync.ps1 sin mostrar ninguna ventana.
' Lo usa la tarea programada cuando corre en la sesion del usuario (usuario sin contrasena).
Option Explicit
Dim sh, carpeta, codigo
Set sh = CreateObject("WScript.Shell")
carpeta = CreateObject("Scripting.FileSystemObject").GetParentFolderName(WScript.ScriptFullName)
codigo = sh.Run("powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File """ & carpeta & "\run-sync.ps1""", 0, True)
WScript.Quit codigo
