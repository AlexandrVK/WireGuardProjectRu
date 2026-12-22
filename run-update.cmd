@echo off
setlocal

:: test for admin rights
net session >nul 2>&1
if %errorlevel% neq 0 (
    echo Requesting administrator privileges...
    powershell -NoProfile -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
    exit /b
)

if exist "%~dp0ru-last-run.txt" del /f /q "%~dp0ru-last-run.txt"
if exist "C:\WireGuardProject\ru-last-run.txt" del /f /q "C:\WireGuardProject\ru-last-run.txt"

set "PS=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
set "PS1=C:\WireGuardProject\Update-Warp-RU.ps1"
if not exist "%PS1%" set "PS1=%~dp0Update-Warp-RU.ps1"

if not exist "%PS1%" (
    echo [ERROR] PowerShell script not found:
    echo %PS1%
    pause
    exit /b 1
)

"%PS%" -NoProfile -ExecutionPolicy Bypass -File "%PS1%"
set "RC=%errorlevel%"
pause
exit /b %RC%
