# 少女庭园 E 服自动更新启动器实施计划

> 本计划按已确认的方案 A 执行，运行时文件全部位于 `autoUpdate`。

**目标**：双击 `启动少女庭园.cmd`，先查询 EROLABS Windows 包，有新版本时下载、检查、覆盖并清理临时目录，最后启动游戏。

**架构**：CMD 只负责启动 PowerShell。PowerShell 以自身目录的上一级作为游戏根目录，使用官网 API 的 Windows 下载地址、ETag、长度和修改时间判断更新。更新过程在 `autoUpdate\update_temp` 中准备，通过事务记录和备份支持中断恢复。

**技术栈**：Windows PowerShell 5.1、自带 .NET `HttpClient`、`System.IO.Compression.ZipArchive`、Windows 进程和文件系统 API。运行时不依赖 7-Zip、Python 或第三方模块。

**全局约束**：

- 更新器、状态、日志、测试和临时文件都位于 `autoUpdate`。
- 游戏根目录是 `autoUpdate` 的上一级。
- 永久保护 `autoUpdate`、`BepInEx`、`dotnet`、`doorstop_config.ini` 和 `winhttp.dll`。
- 更新成功后删除整个 `autoUpdate\update_temp`。
- 只有更新成功或检查到无需更新时才启动游戏。
- 游戏已运行时不覆盖文件，也不强制结束进程。

## 任务

### Task 1：路径与版本纯函数

- `Update-GirlsGardenX.ps1` 提供 `Test-SafeArchivePath`、`Test-ProtectedPath` 和 `Compare-RemoteState`。
- `tests\Test-UpdateFunctions.ps1` 通过点源脚本测试绝对路径、`..` 路径、受保护目录和 ETag/长度比较。

### Task 2：官网查询、下载和 ZIP 清单

- 请求 `POST https://www.ero-labs.com/api/getSingleHGame`，参数 `id=283`、`lang=cn`。
- 将下载内容写入 `update_temp\download\game.zip.part`，完成后改名为 `game.zip`。
- 将 ZIP 解压到 `update_temp\extracted`，拒绝越界路径并生成 `manifest.json`。

### Task 3：事务覆盖、校验、恢复和清理

- 在覆盖前创建 `backup` 与 `transaction.json`。
- 跳过受保护路径，复制官方文件，校验文件数量和长度。
- 失败时恢复旧文件并删除新增文件。成功时写入 `state.json` 并删除 `update_temp`。

### Task 4：启动入口和运行模式

- `启动少女庭园.cmd` 调用 PowerShell 的 `-LaunchGame` 模式。
- 无更新时直接启动，有更新时完成更新后启动，错误时不启动。
- 提供 `-CheckOnly`、`-CleanupOnly`、`-Rollback` 和 `-KeepConsole` 参数。

## Review Focus

- 官网字段缺失或接口返回非预期 JSON 时不能修改游戏目录。
- ZIP 内出现绝对路径或 `..` 路径时必须拒绝解压。
- ZIP 试图写入 `autoUpdate` 或 BepInEx 时必须跳过并记录。
- 覆盖中断后下一次启动必须先恢复事务。
- 游戏已经运行时必须停止更新。

