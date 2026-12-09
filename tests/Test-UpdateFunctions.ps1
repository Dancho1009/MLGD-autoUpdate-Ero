$ErrorActionPreference = 'Stop'
$scriptPath = Join-Path (Split-Path -Parent $PSScriptRoot) 'Update-GirlsGardenX.ps1'
. $scriptPath -SkipMain
Initialize-Config

$httpClient = New-DownloadHttpClient
if ($httpClient.GetType().FullName -ne 'System.Net.Http.HttpClient') { throw 'HttpClient 类型加载失败' }
$httpClient.Dispose()

$progress = Get-DownloadProgress -DownloadedBytes 12345678 -TotalBytes 100000000 -SpeedBytesPerSecond 5242880
if ([math]::Abs([double]$progress.PercentComplete - 12.345678) -gt 0.01) { throw '下载进度百分比计算错误' }
if (-not $progress.Status.Contains('11.8 MB')) { throw '下载进度状态文本错误' }
if (-not (Test-ShouldHideConsoleBeforeLaunch -LaunchGame)) { throw '启动游戏时应默认隐藏窗口' }
if (Test-ShouldHideConsoleBeforeLaunch -LaunchGame -KeepConsole) { throw 'KeepConsole 应阻止隐藏窗口' }
if (Test-ShouldHideConsoleBeforeLaunch -LaunchGame -CheckOnly) { throw 'CheckOnly 不应隐藏窗口' }

function Assert-Equal {
    param([object]$Actual, [object]$Expected, [string]$Message)
    if ($Actual -ne $Expected) { throw "$Message. Actual='$Actual' Expected='$Expected'" }
}

Assert-Equal (Test-SafeArchivePath -RelativePath 'folder/file.dll') $true '普通相对路径应通过'
Assert-Equal (Test-SafeArchivePath -RelativePath '..\outside.dll') $false '上级路径应拒绝'
Assert-Equal (Test-SafeArchivePath -RelativePath 'C:\outside.dll') $false '绝对路径应拒绝'
Assert-Equal (Test-ProtectedPath -RelativePath 'BepInEx\plugins\x.dll') $true 'BepInEx 应保护'
Assert-Equal (Test-ProtectedPath -RelativePath 'GameAssembly.dll') $false '官方文件应允许覆盖'

$same = [pscustomobject]@{ downloadUrl = 'u'; etag = 'e'; contentLength = 10; lastModified = 't' }
$new = [pscustomobject]@{ downloadUrl = 'u2'; etag = 'e'; contentLength = 10; lastModified = 't' }
Assert-Equal (Compare-RemoteState -Remote $same -Local $same) $false '相同状态不应更新'
Assert-Equal (Compare-RemoteState -Remote $new -Local $same) $true '地址变化应更新'
$missingHeaders = [pscustomobject]@{ downloadUrl = 'u'; etag = ''; contentLength = '1.2 GB'; lastModified = '' }
Assert-Equal (Compare-RemoteState -Remote $missingHeaders -Local $same) $false '缺少 HEAD 元数据时不应重复更新'

Write-Output 'PASS: update helper tests'
