@echo off
rem ============================================================
rem  Enable RDP + OpenSSH Server on this Windows machine.
rem  Right-click -> Run as administrator (or run from an
rem  elevated prompt). Any argument is passed to the ps1.
rem ============================================================
setlocal
set "PS1=%~dp0Enable-RdpSsh.ps1"

net session >nul 2>&1
if errorlevel 1 (
    echo Requesting administrator rights ...
    powershell -NoProfile -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
    exit /b
)

powershell -NoProfile -ExecutionPolicy Bypass -File "%PS1%" %*
set "RC=%ERRORLEVEL%"
echo.
if "%RC%"=="0" (echo [OK] RDP and SSH are enabled and verified.) else (echo [FAIL] see the log in %%ProgramData%%\RdpSshSetup\)
if not defined NOPAUSE pause
exit /b %RC%
