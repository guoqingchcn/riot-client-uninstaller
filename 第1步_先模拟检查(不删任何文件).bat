@echo off
setlocal
set "SCRIPT_PATH=%~dp0scripts\uninstall_riot.ps1"
if not exist "%SCRIPT_PATH%" (
    echo Error: scripts\uninstall_riot.ps1 not found.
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
