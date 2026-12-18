@echo off
setlocal EnableExtensions DisableDelayedExpansion
for /f "tokens=2 delims=:" %%C in ('chcp') do set "previousCodePage=%%C"
chcp 65001 >nul

rem Configure the local external SVN checkout or its qjsjserver directory.
set "checkoutDir=D:\work\SUN\server\external_svn-qjsjserver"

rem Set includeMServer to 1 to copy NewMServer and KFNewMServer, or 0 to skip them.
set "includeMServer=1"
set "mServerOption="
if "%includeMServer%"=="1" set "mServerOption=-IncludeMServer"

rem Set gameDataScope to Db for DB XML only, or All for db, map and npcscript.
set "gameDataScope=Db"

set "logFile=%TEMP%\qjsjserver-copy-%RANDOM%-%RANDOM%.log"
echo [进行中] 正在复制打包内容...
if "%gameDataScope%"=="All" (echo gamedata: db、map、npcscript) else (echo gamedata: 仅 DB XML 配置)
if defined mServerOption (echo MServer: 包含 NewMServer 和 KFNewMServer) else (echo MServer: 跳过)
echo 目标工作副本: "%checkoutDir%"
echo 日志文件: "%logFile%"

call "%~dp0package.bat" -Destination "%checkoutDir%" -GameDataScope "%gameDataScope%" %mServerOption% > "%logFile%" 2>&1
set "result=%errorlevel%"

echo(
if exist "%logFile%" type "%logFile%"
echo(
if "%result%"=="0" (
    echo [成功] 打包内容复制完成。
) else (
    echo [失败] 打包内容复制未完成，退出码 %result%。请查看上方错误或日志。
)
echo 目标工作副本: "%checkoutDir%"
echo 日志文件: "%logFile%"
echo(
pause
if defined previousCodePage chcp %previousCodePage% >nul
exit /b %result%
