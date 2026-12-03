# Jenkins Assets 维护脚本

部署目录示例：E:\work\sro_svn\server\server_dev\Assets
入口脚本：jenkins\maintain-assets.bat
辅助脚本：jenkins\maintain-assets.ps1，需要 Windows PowerShell 4.0 或更高版本。

## 命令

在 jenkins 目录下执行：

  maintain-assets.bat Check
  maintain-assets.bat Status
  maintain-assets.bat Stop
  maintain-assets.bat Start
  maintain-assets.bat Restart
  maintain-assets.bat Update
  maintain-assets.bat Update-Restart
  maintain-assets.bat Sync-Time

未指定第一个参数时，脚本读取 MAINT_ACTION，缺省执行 Check。

  Check           检查 XML、文件名、启动间隔和源程序是否符合要求。仅执行本地只读检查，不发送 HTTP 请求、不操作进程，也不更新 SVN。
  Status          列出目标进程、其他目录下的同名进程、无法读取路径的进程和 ServerManage。
  Stop            按关闭清单强制终止当前部署目录内的目标进程。
  Start           执行启动前检查，运行 copy.bat，校验程序，获取新的启动令牌，将程序复制到临时目录后启动并观察进程。
  Restart         完成预检后停止目标进程，再执行启动流程。
  Update          仅更新 ASSETS_DIR 指定的 SVN 工作副本，保留当前服务运行状态。冲突时采用远端版本。UPDATE_SVN 只控制 Update-Restart。
  Update-Restart  完成预检后停止目标进程，更新 SVN，再执行启动流程。UPDATE_SVN=false 时跳过 SVN 更新。
  Sync-Time       使用 NTP 对 Agent 主机执行一次校时。

## Jenkins 自由风格项目配置

在构建步骤“Execute Windows batch command（执行 Windows 批处理命令）”中填写以下内容。将 ASSETS_DIR 改为实际部署目录，执行 Update 只需 SVN 工作副本；执行服务维护命令时，该目录必须包含 config.xml 和 pathlist.xml。

  @echo off
  chcp 65001 >nul
  set "ASSETS_DIR=E:\work\sro_svn\server\server_dev\Assets"
  call "%ASSETS_DIR%\jenkins\maintain-assets.bat" "%MAINT_ACTION%"
  exit /b %errorlevel%

将 MAINT_ACTION 配为选项参数，可选值为 Check、Status、Update、Update-Restart、Restart、Stop、Start、Sync-Time。将 UPDATE_SVN 配为布尔参数，默认值为 true。将作业绑定到部署目录所在的 Agent，并禁用并发构建。Agent 的 PATH 中必须包含 SVN 命令行工具，运行 Agent 的 Windows 账户需要具备相应的 SVN 访问权限。

如需显示服务器窗口，请在已登录的交互式桌面会话中运行 Agent，并确保 Agent 与服务器进程的账户和提权级别相互兼容。默认禁止在会话 0 中启动应用；设置 HEADLESS=true 可允许在该会话中启动。

维护期间请勿同时手动操作 ServerManage。先执行 watchdog\watchdog.bat stop 并等待现有 Assets 看门狗退出，维护脚本不会自动恢复它。脚本可通过进程名和路径识别使用现有绝对路径命令启动的 watchdog.bat。使用相对路径或其他监管程序启动时，需要另行确认看门狗已经退出。维护期间 ServerManage 保持运行，若 SVN 更新遇到被占用的 ServerManage 可执行文件，更新可能失败并中止部署。

## 启动前的时差检查

Start、Restart 和 Update-Restart 都会先比较 Agent 与 Jenkins 控制器的 UTC 时间。即使设置了 UPDATE_SVN=false，也会执行检查。默认允许相差 5 分钟，快慢两个方向均取绝对值。差值等于阈值时通过，超过阈值时返回退出码 1。检查在加锁、操作进程、请求启动令牌、运行 copy.bat 和更新 SVN 之前执行，仅比较时间。单独执行 Check、Status、Stop、Update 或 Sync-Time 不触发此检查。

  MASTER_TIME_URL         Jenkins 控制器的直连地址，例如 http://10.21.0.214:8080/。未设置时使用 JENKINS_URL。
  MAX_CLOCK_SKEW_MINUTES  允许的时差，单位为分钟。建议配置为 Jenkins 字符串参数，默认值为 5。

BAT 的第二个位置参数优先于环境变量。例如，以下命令允许相差 10 分钟：

  maintain-assets.bat Update-Restart 10

0 表示零容差。-1 表示完全跳过检查，此时无需配置控制器地址，也不会向控制器发起请求。小于 -1 的值无效。以下两种写法均可跳过检查：

  maintain-assets.bat Start -1
  powershell.exe -File maintain-assets.ps1 -Action Restart -MaxClockSkewMinutes -1

脚本向控制器发送新的 HTTP HEAD 请求，读取响应中的 Date 头。请使用直连地址，避免反向代理返回自身时间。此请求无需 API 令牌或 Script Console 权限。HTTP 401 和 403 响应中的有效 Date 头也可用于检查。脚本不跟随重定向。若响应来自缓存、Date 缺失或无效、地址不可达、响应耗时超过 5 秒，或 Agent 时钟在请求期间发生跳变，脚本会取消操作。Date 的精度为秒，脚本按往返耗时的一半估算传输延迟。

日志包含 time-guard=master-v3-config、双方的 UTC 时间、绝对时差及实际阈值。例如，limit=5 minutes (300 seconds) 表示 5 分钟阈值已生效。

## 进程、文件复制与故障处理

Stop 按 ServerManage 的行为强制终止进程，不执行数据库保存或优雅关闭。只有名称在清单内且可执行文件路径位于当前 Assets 目录树下的进程才会被终止。若同名进程路径不可读，操作将失败。其他部署目录的同名进程仅列入日志。

process-diag-v1 在停止和启动日志中记录 EXE 完整路径、PID 和会话。停止后观察 5 秒，若目标进程仍在运行或重新出现，操作失败。Status 及停止、启动后的进程清单可用于定位残留窗口。

Start、Restart 和 Update-Restart 在启动前均从 Assets 目录运行 Assets\copy.bat 并检查退出码，再次校验所有待启动的 EXE，并获取新令牌。Stop 和 Sync-Time 不执行 copy.bat。若 gameserver.exe 存在，复制前允许缺少 gameserver302 至 gameserver306 的五个副本；复制后，启动清单中列出的副本必须全部存在。copy.bat 保留原有复制目标，gateway 复制项仍停用。任一复制操作失败即返回非零退出码。

启动清单中的程序必须齐全。分析时，open/file 中列出了 idipserver.exe，但 Assets 中缺少该文件。请补齐文件；若该服务已停用，请从清单中明确移除对应条目。

脚本从 config/global/verifyurl 读取令牌地址。响应必须是单个可打印 ASCII 令牌，不能含空白、引号或反斜杠，也不能是 JSON 或 HTML。若预检时发现响应格式不符，脚本会在停止进程前报错，此时需根据实际响应调整解析逻辑。脚本不打印令牌，也不通过 cmd.exe 传递令牌。与 ServerManage 一样，令牌作为 EXE 的命令行参数传入，具备足够权限的进程检查工具仍可读取它。

Update 和启用 SVN 更新的 Update-Restart 会递归更新工作副本，包括通过 svn:externals 引入的外部项目。固定修订号的外部项目按定义检出，未固定的外部项目更新到其配置路径的最新修订。运行 Agent 的账户也需要能读取外部仓库。更新使用 theirs-full 处理已有冲突和本次更新产生的冲突。发生文本冲突时，整个冲突文件采用远端内容，本地对该文件的修改会丢失。未冲突的文件仍按 SVN 的正常规则更新。若 SVN 无法自动处理冲突（如部分树冲突），作业报错并输出路径；Update-Restart 在更新失败后不会启动服务。若部分进程已启动，后续启动失败时，已启动的进程保持运行，请先查看日志再重试。

启动后默认按 EXE 完整路径观察进程 20 秒，只能确认进程在此期间存活。登录、网络、数据库和业务就绪状态需要单独验证。维护进度直接输出到 Jenkins，服务器应用自身的运行日志请查看 Assets\log。

## 一次性校时

  maintain-assets.bat Sync-Time

通过 Jenkins 字符串参数或环境变量 TIME_SERVER 指定 NTP 服务器的 DNS 主机名或 IPv4 地址，默认使用 time.windows.com。Agent 需要允许出站 UDP 123，并以提升权限的管理员身份运行。校时可在会话 0 中执行。

脚本通过 w32tm /stripchart /dataonly 采集偏移量，取得至少三个有效样本后，用 Set-Date -Adjust 对执行时的本地时间进行一次相对调整，再重新采样验证。校时后与参考时间的偏差须在 2 秒以内。此命令只调整 Agent 主机时钟，不更改控制器时间、时区、W32Time 服务状态、时间源配置或自动同步设置，也不读取服务器 XML、请求启动令牌或重启服务器。

当前采样策略为 relative-v4-pooled：

  1. 每次查询请求五个样本。每个采样阶段最多查询三次，重试间隔为 2 秒。先查询配置的主机名；遇到临时故障时，可在 5 秒的解析时限内获取该主机名的 IPv4 地址并重试。
  2. 同一阶段内允许跨查询累积同一端点的样本。IPv4 端点返回有效样本后，后续重试固定使用该端点。不同端点的样本、校时前后的样本分别处理。
  3. 至少需要三个有效偏移量，最大值与最小值之差不得超过 2 秒。以中位数计算偏移；若有四个有效样本，取中间两个的平均值。部分样本超时且有效样本仍足够时，可以继续。
  4. 通过 Stopwatch 核对本地 UTC 的变化；两者相差超过 1 秒时拒绝样本。调整时扣除实际经过的时间，若测得的时钟调整量与预期相差超过 1 秒，则报错。

查询和验证采用相同的重试策略。持续超时、样本无效或不足、权限不足、验证失败时返回 1。如果 Set-Date 已成功，而后续所有验证尝试均失败，日志会说明时钟已经调整但验证未完成。重试不会再次调整时钟或回滚。若 UDP 123 持续被拦截或 NTP 服务不可达，采样重试无法解决连通性问题。

诊断日志记录查询目标、检测到的端点、样本数和错误码。w32tm 的原生错误以 ASCII 退出码或错误码报告，以免本地化输出出现编码问题。脚本无需 /rdtsc 参数，也不更改防火墙、DNS 配置或切换到其他时间提供方。

校时版本沿革：
  relative-v1          引入相对校时及实际调整量检查。日志记录脚本路径和修订标识，便于识别 Agent 上的旧副本。
  relative-v2-netdiag  增加同一主机名的 IPv4 回退和网络诊断。
  relative-v3-samples  每次查询取五个样本，要求单次查询内至少有三个有效样本。
  relative-v4-pooled   改为允许在同一阶段合并同一端点的样本，取代 v3 的单次查询限制。

## 兼容性与验证范围

  Windows 11 x64           Windows PowerShell 5.1
  Windows Server 2019 x64  Windows PowerShell 5.1
  Windows Server 2012 R2 x64  Windows PowerShell 4.0，.NET Framework 4.5.1 或更高版本

BAT 显式选择原生 64 位 Windows PowerShell，检查版本至少为 4.0，并检查辅助脚本是否存在。BAT 将 PowerShell 的退出码返回给 Jenkins。辅助脚本使用兼容 PowerShell 4.0 的语法和 .NET 4.5 时代的 API，无需安装 PowerShell 7 或升级到 WMF 5.1。

显示桌面窗口需要桌面体验组件，以及运行在已登录交互式会话中的 Agent。启用 HEADLESS 不代表图形应用兼容 Server Core。应用 EXE、JVM 和 SVN 各自的运行要求需单独满足。

原实现的验证包括本地语法、配置检查和模拟 NTP 解析，未在上述三个系统上逐一实测，也未执行实际停服、启动、更新或令牌请求。用户曾在 Windows Server 2012 R2 上实测通过 relative-v1；后续新增的 IPv4 回退逻辑使用模拟测试验证。

## ServerManage 二进制分析依据

分析对象为使用 wxWidgets 的原生 x64 PE 文件，未找到 ServerManage 源码。已核对 close-pseudocode.cpp、close-disasm.txt 与分析所用二进制文件的哈希。该文件的 SHA256 为：

  8E3FFFF38A5A29A17F19AE4E48C811797A7AD9DFA4F4AAEC53ED9726B541B5E9

以下地址基于首选映像基址，仅用于定位静态分析结果：

  0x140052100                 读取 pathlist.xml 的 config/open/file 条目及其 path、sleep 属性。
  0x140052470                 将可执行文件及可选 PDB 复制到 temp 后创建进程。工作目录为 .\，命令行格式为 %s %s（EXE 和输入令牌）。
  0x140052BD0、0x140052F40    读取关闭清单，匹配部署进程路径并强制终止匹配的进程。

辅助脚本直接执行上述核心操作，沿用启动令牌授权流程，无需点击菜单、修改 EXE 或调用未经确认的 HTTP 接口。
