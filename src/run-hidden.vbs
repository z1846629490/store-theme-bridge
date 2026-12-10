Option Explicit
' Silent launcher for Convert-StoreThemes.ps1
' wscript itself has no console; Run(..., 0, False) starts PowerShell with a hidden window.
Dim fso, shell, base, cmd
Set fso = CreateObject("Scripting.FileSystemObject")
Set shell = CreateObject("WScript.Shell")
base = fso.GetParentFolderName(WScript.ScriptFullName)
cmd = "powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File """ & base & "\Convert-StoreThemes.ps1"""
shell.Run cmd, 0, False
