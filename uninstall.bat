@echo off
rem Use UTF-8 code page so Chinese output displays properly
chcp 65001 >nul
setlocal
set "SCRIPT_DIR=%~dp0"
set "PS1_PATH=%SCRIPT_DIR%install.ps1"

if not exist "%PS1_PATH%" (
    echo [ERROR] Installer script not found: "%PS1_PATH%"
    pause
    exit /b 1
)

powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%PS1_PATH%" -Uninstall %*
set "EXIT_CODE=%ERRORLEVEL%"

echo.
echo Uninstall finished with exit code: %EXIT_CODE%
pause
endlocal & exit /b %EXIT_CODE%
