@echo off
cd /d "%~dp0"
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0dsu.ps1" %*
if errorlevel 1 (pause & exit /b 1)
if "%~1"=="" pause
