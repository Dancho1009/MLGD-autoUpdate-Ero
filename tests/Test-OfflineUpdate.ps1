$ErrorActionPreference = 'Stop'
$production = Join-Path (Split-Path -Parent $PSScriptRoot) 'Update-GirlsGardenX.ps1'
. $production -SkipMain

$root = Join-Path ([IO.Path]::GetTempPath()) ('GirlsGardenUpdaterTest-' + [guid]::NewGuid().ToString('N'))
$game = Join-Path $root 'game'
$auto = Join-Path $game 'autoUpdate'
$staging = Join-Path $root 'staging'
New-Item -ItemType Directory -Path $auto, $staging -Force | Out-Null
New-Item -ItemType Directory -Path (Join-Path $game 'BepInEx\config') -Force | Out-Null
Set-Content -LiteralPath (Join-Path $game 'GameAssembly.dll') -Value 'old-game'
Set-Content -LiteralPath (Join-Path $game 'BepInEx\config\keep.cfg') -Value 'keep-me'

Set-Content -LiteralPath (Join-Path $staging 'muv_luv_girlsgardenx_cl.exe') -Value 'new-exe'
Set-Content -LiteralPath (Join-Path $staging 'GameAssembly.dll') -Value 'new-game'
New-Item -ItemType Directory -Path (Join-Path $staging 'muv_luv_girlsgardenx_cl_Data') -Force | Out-Null
Set-Content -LiteralPath (Join-Path $staging 'muv_luv_girlsgardenx_cl_Data\level0') -Value 'new-data'
New-Item -ItemType Directory -Path (Join-Path $staging 'BepInEx\config') -Force | Out-Null
Set-Content -LiteralPath (Join-Path $staging 'BepInEx\config\keep.cfg') -Value 'must-stay-old'

$script:UpdateRoot = $auto
$script:GameRoot = $game
$script:TempRoot = Join-Path $auto 'update_temp'
$script:LogPath = Join-Path $auto 'update.log'
$script:Config = [pscustomobject]@{ protectedPaths = @('autoUpdate', 'BepInEx', 'dotnet', 'doorstop_config.ini', 'winhttp.dll') }
New-Item -ItemType Directory -Path (Join-Path $script:TempRoot 'download'), (Join-Path $script:TempRoot 'extracted'), (Join-Path $script:TempRoot 'backup') -Force | Out-Null
$archivePath = Join-Path $script:TempRoot 'download\game.zip'
Compress-Archive -Path (Join-Path $staging '*') -DestinationPath $archivePath -Force

[void](Extract-GameArchive $archivePath)
$items = Get-ManifestItems
$transaction = New-Transaction $items
Install-GameFiles -Items $items -Transaction $transaction
Verify-GameFiles $items

if ((Get-Content -LiteralPath (Join-Path $game 'GameAssembly.dll') -Raw) -notmatch 'new-game') { throw '官方文件没有被覆盖' }
if ((Get-Content -LiteralPath (Join-Path $game 'BepInEx\config\keep.cfg') -Raw) -notmatch 'keep-me') { throw 'BepInEx 文件被错误覆盖' }
if (-not (Test-Path -LiteralPath (Join-Path $game 'muv_luv_girlsgardenx_cl.exe'))) { throw '主程序没有安装' }

Set-Content -LiteralPath (Join-Path $game 'GameAssembly.dll') -Value 'corrupted'
if (-not (Restore-Transaction)) { throw '事务恢复没有执行' }
if ((Get-Content -LiteralPath (Join-Path $game 'GameAssembly.dll') -Raw) -notmatch 'old-game') { throw '事务恢复没有还原旧文件' }

Remove-Item -LiteralPath $root -Recurse -Force
Write-Output 'PASS: offline update flow'
