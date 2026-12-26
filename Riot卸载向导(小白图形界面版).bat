@echo off
setlocal
set "SCRIPT_PATH=%~dp0uninstall_riot_gui.ps1"
if not exist "%SCRIPT_PATH%" (
    echo Error: uninstall_riot_gui.ps1 not found in "%~dp0".
    pause
    exit /b 1
)
powershell.exe -STA -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "%SCRIPT_PATH%"
endlocal
