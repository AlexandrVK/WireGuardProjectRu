@echo off
setlocal

:: test for admin rights
net session >nul 2>&1
if %errorlevel% neq 0 (
    echo Requesting administrator privileges...
    powershell -NoProfile -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
    exit /b
)

set "PS=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
set "PS1=%~dp0uninstall.ps1"

if not exist "%PS1%" (
    echo [ERROR] PowerShell script not found:
    echo %PS1%
    pause
    exit /b 1
)

cd /d "%TEMP%"
"%PS%" -NoProfile -ExecutionPolicy Bypass -File "%PS1%"
exit /b %errorlevel%
