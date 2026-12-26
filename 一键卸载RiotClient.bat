@echo off
setlocal
set "SCRIPT_PATH=%~dp0uninstall_riot.ps1"
if not exist "%SCRIPT_PATH%" (
    echo Error: uninstall_riot.ps1 not found in "%~dp0".
    pause
    exit /b 1
)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%SCRIPT_PATH%"
if errorlevel 1 (
    echo.
    echo Script exited with an error. If blocked by antivirus or Windows policy, allow it and retry.
    pause
)
endlocal
