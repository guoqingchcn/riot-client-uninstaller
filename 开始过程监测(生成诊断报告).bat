@echo off
setlocal
set "SCRIPT_PATH=%~dp0monitor_riot_process.ps1"
if not exist "%SCRIPT_PATH%" (
    echo Error: monitor_riot_process.ps1 not found in "%~dp0".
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
