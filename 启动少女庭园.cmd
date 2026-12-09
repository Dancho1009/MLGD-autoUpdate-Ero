@echo off
setlocal
chcp 65001 >nul
set "SCRIPT_DIR=%~dp0"
if "%~1"=="" (
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%SCRIPT_DIR%Update-GirlsGardenX.ps1" -LaunchGame
) else (
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%SCRIPT_DIR%Update-GirlsGardenX.ps1" -LaunchGame -WaitForGame
)
if errorlevel 1 pause
endlocal
