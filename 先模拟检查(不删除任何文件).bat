@echo off
setlocal
set "SCRIPT_PATH=%~dp0uninstall_riot.ps1"
if not exist "%SCRIPT_PATH%" (
    echo Error: uninstall_riot.ps1 not found in "%~dp0".
    pause
    exit /b 1
)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%SCRIPT_PATH%" -DryRun
if errorlevel 1 (
    echo.
    echo Dry-run exited with an error.
    pause
)
endlocal
