@echo off
setlocal

net session >nul 2>&1
if %errorlevel% neq 0 (
    echo Requesting administrator privileges...
    powershell -NoProfile -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
    exit /b
)

set "PS=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
set "PS1=%~dp0WarpRU.ps1"

if not exist "%PS1%" (
    echo [ERROR] WarpRU.ps1 not found in %~dp0
    pause
    exit /b 1
)

"%PS%" -NoProfile -ExecutionPolicy Bypass -File "%PS1%" -Force
set "RC=%errorlevel%"
pause
exit /b %RC%
