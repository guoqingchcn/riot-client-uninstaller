@echo off
setlocal
set "SCRIPT_PATH=%~dp0scripts\monitor_riot_process.ps1"
if not exist "%SCRIPT_PATH%" (
    echo Error: scripts\monitor_riot_process.ps1 not found.
    pause
    exit /b 1
)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%SCRIPT_PATH%"
if errorlevel 1 (
    echo.
    echo Monitor script exited with an error.
    pause
)
endlocal
