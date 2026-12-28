@echo off
setlocal
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0WorkspaceGate.ps1" -Action Install
echo.
pause
