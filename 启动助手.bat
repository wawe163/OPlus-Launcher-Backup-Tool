@echo off
chcp 65001 >nul
cd /d "%~dp0"
set "PS="
where pwsh >nul 2>nul && set "PS=pwsh"
if not defined PS set "PS=powershell"
%PS% -NoProfile -ExecutionPolicy Bypass -File "%~dp0PhoneAssistant.ps1"
if errorlevel 1 pause
