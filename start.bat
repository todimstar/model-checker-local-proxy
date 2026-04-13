@echo off
setlocal
cd /d "%~dp0"
where pwsh.exe >nul 2>nul
if %errorlevel%==0 (
  pwsh.exe -ExecutionPolicy Bypass -File "%~dp0server.ps1"
) else (
  powershell.exe -ExecutionPolicy Bypass -File "%~dp0server.ps1"
)
