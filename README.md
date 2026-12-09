# Muv-Luv Girls Garden X EROLABS Updater

用于 EROLABS《Muv-Luv 少女庭园 X》Windows E 服版本的自动检查、下载、安装和启动。

本仓库只包含更新器脚本、测试和文档，不包含游戏本体、DLL、BepInEx、官方 ZIP 或游戏资源。

## 使用方式

将仓库中的文件整体放入游戏根目录下的 `autoUpdate` 文件夹。目录关系应为：

```text
MuvLuvGirlsGardenX/
├─ muv_luv_girlsgardenx_cl.exe
├─ muv_luv_girlsgardenx_cl_Data/
└─ autoUpdate/
   ├─ 启动少女庭园.cmd
   ├─ Update-GirlsGardenX.ps1
   └─ config.json
```

双击 `启动少女庭园.cmd` 后，脚本会查询 EROLABS 官方 Windows 包。无更新时直接启动游戏，有更新时完成下载、解压、校验和覆盖后启动游戏。

Steam 启动选项可以使用：

```text
"E:\你的游戏路径\MuvLuvGirlsGardenX\autoUpdate\启动少女庭园.cmd" %command%
```

从 Steam 启动时，脚本会等待游戏进程退出，Steam 页面会保持正在游戏状态。游戏启动后更新窗口会自动隐藏。更新失败时窗口会保留并显示错误。

## 环境要求

- Windows 10 或 Windows 11
- Windows PowerShell 5.1
- 能访问 `www.ero-labs.com` 和官方游戏下载站
- 当前用户对游戏目录有写入权限

脚本根据自身位置定位游戏目录，不依赖固定盘符或固定 Steam 安装路径。

## 文件说明

- `启动少女庭园.cmd` 是双击和 Steam 的启动入口。
- `Update-GirlsGardenX.ps1` 负责检查、下载、解压、事务覆盖、恢复和启动。
- `config.example.json` 是可选配置模板。脚本内置默认配置，没有 `config.json` 也可以运行。
- `tests/` 包含 PowerShell 5.1 下的路径、下载返回值、离线安装和事务恢复测试。

运行时生成的 `state.json`、`update.log`、`update.lock` 和 `update_temp/` 不应提交到仓库。

## 保护范围

更新器默认保护以下本地组件：

```text
autoUpdate/
BepInEx/
dotnet/
doorstop_config.ini
winhttp.dll
```

官方游戏文件会从 EROLABS Windows ZIP 中更新。游戏账号、存档和第三方插件不由本项目管理。

## 手动检查

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass `
  -File ".\autoUpdate\Update-GirlsGardenX.ps1" -CheckOnly
```

## 免责声明

本项目是非官方个人工具，与 EROLABS、游戏开发商、Steam 或插件作者没有隶属关系。使用前请确认你有权使用对应游戏和下载服务。
