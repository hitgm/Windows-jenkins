@echo off
chcp 65001 >nul

rem 必须保留，防止 Jenkins 任务结束时强杀你刚刚在桌面上弹出的游戏窗口
set BUILD_ID=dontKillMe
set JENKINS_NODE_COOKIE=dontKillMe

set "SERVER_DIR=D:\qjsjserver_dev"
cd /d "%SERVER_DIR%"
if %errorlevel% neq 0 exit /b 1

rem 更新前先检查 SVN，避免停服后才发现命令不存在
if /I "%UPDATE_SVN%"=="true" (
    where svn >nul 2>&1
    if errorlevel 1 (
        echo [ERROR] svn command not found.
        exit /b 1
    )
)

set "LOG_DIR=D:\qjsjserver_dev"

echo [1/4] Stop servers
rem 使用 </nul 强制切断内部对键盘输入的等待，并将日志临时存入本地
call stopAll.bat </nul > "%LOG_DIR%\jenkins-stop.log" 2>&1
rem 将停止日志完整打印在Jenkins网页上给你看
type "%LOG_DIR%\jenkins-stop.log"
rem del "%LOG_DIR%\jenkins-stop.log" 2>nul
ver >nul

echo.

echo [2/4] Update SVN
if /i "%UPDATE_SVN%"=="true" (
    svn cleanup >nul 2>&1
    svn up --non-interactive --trust-server-cert
)
ver >nul

echo.

echo [3/4] Start servers
rem 将 startAll.bat 包裹在 cmd /c 沙盒中运行并重定向到本地文本
cmd /c "call startAll.bat all </nul > "%LOG_DIR%\jenkins-start.log" 2>&1"
type "%LOG_DIR%\jenkins-start.log"
rem del "%LOG_DIR%\jenkins-start.log" 2>nul

rem 给游戏程序 5到10 秒的生成和初始化时间，否则立刻检查可能会误报 FAIL
echo Waiting for servers to initialize...
ping 127.0.0.1 -n 7 >nul

echo.

rem 调用检查脚本并验证进程状态
echo [4/4] Verifying server status
call checkAll.bat
if %errorlevel% neq 0 (
    echo [FATAL] Deployment verified failed! One or more processes are missing.
    exit /b 1
)

echo.

echo ===================================================
echo [SUCCESS] ALL DEPLOYMENT INSTRUCTIONS EXECUTED SUCCESSFULLY!
echo ===================================================
exit /b 0
