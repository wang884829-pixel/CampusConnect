@echo off
rem Use UTF-8 code page so Chinese log output displays properly
chcp 65001 >nul
setlocal
set "SCRIPT_DIR=%~dp0"
set "PS1_PATH=%SCRIPT_DIR%campus-connect.ps1"

if not exist "%PS1_PATH%" (
    echo [ERROR] Script not found: "%PS1_PATH%"
    pause
    exit /b 1
)

powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%PS1_PATH%" %*
set "EXIT_CODE=%ERRORLEVEL%"

echo.
echo Finished with exit code: %EXIT_CODE%
pause
endlocal & exit /b %EXIT_CODE%
