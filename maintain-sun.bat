@echo off
setlocal EnableExtensions
chcp 65001 >nul

rem 保留 Jenkins 进程标记，让启动的游戏窗口在构建结束后继续运行
set "BUILD_ID=dontKillMe"
set "JENKINS_NODE_COOKIE=dontKillMe"

set "SERVER_DIR=D:\qjsjserver_dev"
set "LOG_DIR=%SERVER_DIR%"

rem 兼容尚未添加新参数的旧作业，默认执行重启
if not defined RESTART_SERVERS set "RESTART_SERVERS=true"

echo [CONFIG] UPDATE_SVN=%UPDATE_SVN% RESTART_SERVERS=%RESTART_SERVERS%

if /I "%RESTART_SERVERS%"=="true" goto prepare
if /I not "%RESTART_SERVERS%"=="false" (
    echo [ERROR] RESTART_SERVERS must be true or false.
    exit /b 1
)
if /I not "%UPDATE_SVN%"=="true" (
    echo [SKIP] Neither SVN update nor restart was selected.
    exit /b 0
)

:prepare
cd /d "%SERVER_DIR%" || exit /b 1

rem 如果需要更新，在停服前确认 SVN 可用且当前目录是工作副本
if /I "%UPDATE_SVN%"=="true" (
    where svn.exe >nul 2>&1
    if errorlevel 1 (
        echo [ERROR] svn.exe was not found on PATH.
        exit /b 1
    )
    svn.exe info --non-interactive . >nul
    if errorlevel 1 (
        echo [ERROR] Cannot read the SVN working copy at "%SERVER_DIR%".
        exit /b 1
    )
)

if /I "%RESTART_SERVERS%"=="false" goto update

echo [1/4] Stop servers
cmd /d /c "call stopAll.bat" <nul >"%LOG_DIR%\jenkins-stop.log" 2>&1
set "STOP_RC=%ERRORLEVEL%"
type "%LOG_DIR%\jenkins-stop.log"
if not "%STOP_RC%"=="0" (
    echo [ERROR] stopAll.bat returned %STOP_RC%.
    exit /b %STOP_RC%
)

:update
if /I "%UPDATE_SVN%"=="true" (
    echo [2/4] Update SVN including externals
    svn.exe cleanup .
    if errorlevel 1 (
        echo [ERROR] SVN cleanup failed.
        exit /b 1
    )
    svn.exe update --depth infinity --non-interactive --trust-server-cert --accept theirs-full .
    if errorlevel 1 (
        echo [ERROR] SVN update failed.
        exit /b 1
    )
)

if /I "%RESTART_SERVERS%"=="false" (
    echo [SUCCESS] SVN update completed. Server restart was skipped.
    exit /b 0
)

echo [3/4] Start servers
cmd /d /c "call startAll.bat all" <nul >"%LOG_DIR%\jenkins-start.log" 2>&1
set "START_RC=%ERRORLEVEL%"
type "%LOG_DIR%\jenkins-start.log"
if not "%START_RC%"=="0" (
    echo [ERROR] startAll.bat returned %START_RC%.
    exit /b %START_RC%
)

echo Waiting for servers to initialize...
ping 127.0.0.1 -n 7 >nul

echo [4/4] Verify server status
call checkAll.bat
if errorlevel 1 (
    echo [FATAL] One or more server processes are missing.
    exit /b 1
)

echo [SUCCESS] Server restart and process verification completed.
exit /b 0