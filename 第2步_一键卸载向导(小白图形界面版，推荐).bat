@echo off
setlocal
set "SCRIPT_PATH=%~dp0scripts\uninstall_riot_gui.ps1"
if not exist "%SCRIPT_PATH%" (
    echo Error: scripts\uninstall_riot_gui.ps1 not found.
    pause
    exit /b 1
)
powershell.exe -STA -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "%SCRIPT_PATH%"
endlocal
