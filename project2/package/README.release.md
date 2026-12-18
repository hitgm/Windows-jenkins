# 奇迹服务器打包

Jenkins 和本地共用 `tools/package/package.ps1`。打包源是 SVN 项目根目录下的 `qjsjserver`。

| 选项 | 默认值 | 包含内容 |
| --- | --- | --- |
| GameServer | 勾选 | GameServer、GameServer1、GameServer2、KFGameServer10 |
| 全量打包 | GameServer 默认模式 | 每个 GameServer 的主程序 EXE、对应 PDB 和所选范围的 gamedata |
| 仅 apps | | 每个 GameServer 的主程序 EXE 和对应 PDB |
| 仅 gamedata 配置 | | 每个 GameServer 所选范围的 gamedata |
| MServer | 不勾选 | NewMServer 和 KFNewMServer 的主程序 EXE 和对应 PDB |

包含 gamedata 时，默认只收录 gamedata/db 下的 XML 文件（含子目录）。选择全量范围时收录 db、map 和 npcscript 的全部文件。Jenkins 使用 GAME_DATA_SCOPE 选择范围。

常规打包的压缩包保留 `qjsjserver/` 顶层目录以及 `update_version.txt`。包含 gamedata 时，也会生成 `GameServer/gamedata/update_version.txt`。打包前检查源工作副本和 SVN externals 的状态，发现本地修改、未跟踪或忽略项、冲突时会报错。

## Jenkins 配置和下载

1. 将 `tools/package` 下的打包文件提交到内网 SVN。用现有 Jenkins 新建或配置一个 Pipeline 任务，定义选 **Pipeline script from SCM**，SCM 选 **Subversion**。Repository URL 指向包含 `qjsjserver` 和 `tools` 的项目根目录，本地目录填 `.`，Script Path 填 `tools/package/Jenkinsfile`。
2. 在打包节点上提前 checkout 项目及所需的 SVN externals，并按下节设置工作副本目录。节点使用 `SUN-packager` 标签，Jenkins 服务账号需能读取该副本并运行 SVN 命令行、Windows PowerShell 和 WinRAR。
3. 保存后首次运行任务以注册参数，后续使用 **Build with Parameters**。构建成功后，从该次构建的 **Artifacts** 下载 `qjsjserver_yyyyMMddHHmm.rar`，例如 `qjsjserver_202611041656.rar`。控制台也会输出带实际文件名的 HTTP(S) 链接。下载沿用当前 Jenkins 的访问权限。

```text
http(s)://<jenkins地址>/job/<任务名>/<构建号>/artifact/jenkins-artifacts/qjsjserver_202611041656.rar
```

### 使用节点上已有的 SVN 工作副本

在负责打包的 `SUN-packager` 节点属性中添加环境变量 `SUN_PACKAGE_SVN_WORKING_COPY`。值填写节点上的项目绝对路径，例如 `D:\SVN\openServerTemplate-dev`，也可以填它的 `qjsjserver` 子目录。该项目需要包含 `tools/package/package.ps1` 和当前构建所需的 SVN externals。

每次构建都使用这个已有工作副本。打包前先检查 SVN 状态，再运行 svn update 更新 qjsjserver 及其 externals，更新后再次检查。任何未提交的改动或更新失败都会停止出包。Jenkins 节点的运行账号需要能通过 SVN 命令行访问主仓库和 externals 仓库。常规和自定义打包均使用这个目录，RAR 从本次构建的 Artifacts 下载。节点未配置该变量时，构建会报错退出。

## 本地打包

双击 `tools\package\package.bat`，选 1。默认打包四个 GameServer 的 EXE、PDB 和 DB XML 配置。要包含 db、map 和 npcscript，在 gamedata 范围选 1，或传入 `-GameDataScope All`。脚本更新内网 SVN 源目录及 externals，将 `qjsjserver_yyyyMMddHHmm.rar` 输出到 `release\`，并在成功后更新 `release\qjsjserver\`。同一分钟已有同名包时，脚本会保留现有包，请等到下一分钟重试。

```bat
tools\package\package.bat -Package -GameContent Apps
tools\package\package.bat -Package -GameContent GameData -IncludeMServer
tools\package\package.bat -Package -SkipGameServer -IncludeMServer
```

## 自定义打包

本地运行 `tools\package\package.bat` 并选 3，逐行输入文件路径，空行结束。也可以将列表保存为 UTF-8 文本文件，运行 `tools\package\package.bat -Package -FileList "D:\temp\files.txt"`。Jenkins 中将 `PACKAGE_MODE` 设为「自定义打包」，在 `CUSTOM_FILES` 中粘贴列表。

一行填写一个文件，首尾空格会去除。下面三行均可作为输入示例。

```text
qjsjserver/GameServer/GameServer.exe
D:\other-checkout\openServerTemplate\qjsjserver\GameServer\GameServer.pdb
^/dev_branches/server_dev/openServerTemplate/qjsjserver/GameServer/gamedata/example.xml
```

路径从 `qjsjserver` 目录开始匹配当前打包工作副本内的文件。压缩包保留目录结构，只包含列表中的文件。路径无效或文件不存在时会显示出错行并停止出包。

## 复制全量打包内容到外网 SVN 工作副本

先从外网 SVN checkout，在 `tools\package\copy_to_external_svn.bat` 中修改 `checkoutDir` 为实际的本地 checkout 目录，再双击该批处理开始复制全量打包内容。 专用批处理默认包含两个 MServer，将 `includeMServer` 改为 `0` 即可跳过。窗口暂停前会显示成功或失败，失败时会显示退出码。每次运行的日志保存在系统临时目录，窗口会显示完整日志路径。

先从外网 SVN checkout，再运行批处理选 2，输入目标工作副本中对应的 **服务器目录**（例如 `D:\外网SVN\openServerTemplate\qjsjserver`）。也可以输入其项目根目录，脚本会使用已有的 `qjsjserver` 子目录。 交互菜单可选是否复制 MServer，默认跳过。

```bat
tools\package\package.bat -Destination "D:\外网SVN\openServerTemplate\qjsjserver" -IncludeMServer
```

此模式从当前本地工作副本准备「全量打包」的文件，复制四个 GameServer 的主程序 EXE、对应 PDB、所选范围的 gamedata 和版本文件。专用批处理中将 `gameDataScope` 设为 `All` 可以复制完整 gamedata，默认值 `Db` 只复制 DB XML。通过 `-IncludeMServer` 还会复制 NewMServer 和 KFNewMServer 的主程序 EXE 和对应 PDB。复制时覆盖同路径文件并排除各级 `.svn`。目标中已有的其他文件会保留，包括此前全量复制留下的内容。复制完成后，在目标工作副本使用 `svn status` 检查应新增或提交的文件。
