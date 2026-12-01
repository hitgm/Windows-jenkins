@echo off
chcp 65001 >nul
setlocal EnableExtensions DisableDelayedExpansion
rem Use native 64-bit Windows PowerShell even when the Jenkins Agent is 32-bit.
set "PS_EXE=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
if exist "%SystemRoot%\Sysnative\WindowsPowerShell\v1.0\powershell.exe" set "PS_EXE=%SystemRoot%\Sysnative\WindowsPowerShell\v1.0\powershell.exe"
if not exist "%PS_EXE%" (
    echo [ERROR] Windows PowerShell was not found.
    exit /b 1
)
"%PS_EXE%" -NoLogo -NoProfile -NonInteractive -Command "if ($PSVersionTable.PSVersion -lt [version]'4.0') { exit 1 }"
if errorlevel 1 (
    echo [ERROR] Windows PowerShell 4.0 or later is required.
    exit /b 1
)
set "ACTION=%~1"
if not defined ACTION set "ACTION=%MAINT_ACTION%"
if not defined ACTION set "ACTION=Check"
rem Argument 2 overrides the Jenkins MAX_CLOCK_SKEW_MINUTES parameter.
if not "%~2"=="" set "MAX_CLOCK_SKEW_MINUTES=%~2"
if not defined MAX_CLOCK_SKEW_MINUTES set "MAX_CLOCK_SKEW_MINUTES=5"
if not defined ASSETS_DIR set "ASSETS_DIR=%~dp0.."
rem Use the NTP reference unless TIME_SERVER is explicitly supplied.
if not defined TIME_SERVER set "TIME_SERVER=time.windows.com"
if not exist "%~dp0maintain-assets.ps1" (
    echo [ERROR] maintain-assets.ps1 was not found beside this BAT.
    exit /b 1
)
rem Start, Restart and Update-Restart check master time before maintenance.
if not defined MASTER_TIME_URL if defined JENKINS_URL set "MASTER_TIME_URL=%JENKINS_URL%"
set "OPTIONS="
if /I "%UPDATE_SVN%"=="false" set "OPTIONS=%OPTIONS% -SkipSvn"
if /I "%HEADLESS%"=="true" set "OPTIONS=%OPTIONS% -Headless"
"%PS_EXE%" -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "%~dp0maintain-assets.ps1" -Action "%ACTION%" -AssetsDir "%ASSETS_DIR%" -MaxClockSkewMinutes "%MAX_CLOCK_SKEW_MINUTES%" %OPTIONS%
set "RESULT=%errorlevel%"
exit /b %RESULT%
