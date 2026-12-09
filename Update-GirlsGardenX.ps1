[CmdletBinding()]
param(
    [switch]$LaunchGame,
    [switch]$WaitForGame,
    [switch]$CheckOnly,
    [switch]$CleanupOnly,
    [switch]$Rollback,
    [switch]$KeepConsole,
    [switch]$SkipMain
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0

$script:UpdateRoot = $PSScriptRoot
$script:GameRoot = Split-Path -Parent $script:UpdateRoot
$script:ConfigPath = Join-Path $script:UpdateRoot 'config.json'
$script:StatePath = Join-Path $script:UpdateRoot 'state.json'
$script:LogPath = Join-Path $script:UpdateRoot 'update.log'
$script:TempRoot = Join-Path $script:UpdateRoot 'update_temp'
$script:LockPath = Join-Path $script:UpdateRoot 'update.lock'
$script:GameExe = Join-Path $script:GameRoot 'muv_luv_girlsgardenx_cl.exe'
$script:LockStream = $null
$script:Config = $null

function Initialize-Config {
    $defaults = [ordered]@{
        gameExe = 'muv_luv_girlsgardenx_cl.exe'
        gameId = 283
        language = 'cn'
        apiUrl = 'https://www.ero-labs.com/api/getSingleHGame'
        keepConsoleOpen = $false
        downloadTimeoutMinutes = 60
        protectedPaths = @('autoUpdate', 'BepInEx', 'dotnet', 'doorstop_config.ini', 'winhttp.dll')
    }

    if (Test-Path -LiteralPath $script:ConfigPath) {
        $loaded = Get-Content -LiteralPath $script:ConfigPath -Raw | ConvertFrom-Json
        foreach ($property in $loaded.PSObject.Properties) {
            $defaults[$property.Name] = $property.Value
        }
    }

    $script:Config = [pscustomobject]$defaults
    $script:GameExe = Join-Path $script:GameRoot ([string]$script:Config.gameExe)
}

function Write-Log {
    param(
        [Parameter(Mandatory = $true)][string]$Message,
        [ValidateSet('INFO', 'WARN', 'ERROR')][string]$Level = 'INFO'
    )

    $line = '[{0}] [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    Write-Host $line
    Add-Content -LiteralPath $script:LogPath -Value $line -Encoding UTF8
}

function Normalize-RelativePath {
    param([Parameter(Mandatory = $true)][string]$RelativePath)
    return ($RelativePath -replace '/', '\').TrimStart('\')
}

function Test-SafeArchivePath {
    param([Parameter(Mandatory = $true)][AllowEmptyString()][string]$RelativePath)
    if ([string]::IsNullOrWhiteSpace($RelativePath)) { return $false }

    $normalized = Normalize-RelativePath $RelativePath
    if ([IO.Path]::IsPathRooted($normalized)) { return $false }
    if ($normalized -match '^[A-Za-z]:') { return $false }

    foreach ($segment in $normalized.Split([char]92)) {
        if ($segment -eq '..' -or $segment -eq '') { return $false }
    }

    return $true
}

function Test-ProtectedPath {
    param([Parameter(Mandatory = $true)][string]$RelativePath)
    $normalized = Normalize-RelativePath $RelativePath
    $lower = $normalized.ToLowerInvariant()

    foreach ($protected in @($script:Config.protectedPaths)) {
        $protectedNormalized = (Normalize-RelativePath ([string]$protected)).ToLowerInvariant().TrimEnd('\')
        if ($lower -eq $protectedNormalized -or $lower.StartsWith($protectedNormalized + '\')) {
            return $true
        }
    }
    return $false
}

function Compare-RemoteState {
    param(
        [Parameter(Mandatory = $true)]$Remote,
        $Local
    )

    if ($null -eq $Local) { return $true }
    if ([string]$Remote.downloadUrl -ne [string]$Local.downloadUrl) { return $true }
    if (-not [string]::IsNullOrWhiteSpace([string]$Remote.etag) -and [string]$Remote.etag -ne [string]$Local.etag) { return $true }
    if ([string]$Remote.contentLength -match '^\d+$' -and [string]$Remote.contentLength -ne [string]$Local.contentLength) { return $true }
    if (-not [string]::IsNullOrWhiteSpace([string]$Remote.lastModified) -and [string]$Remote.lastModified -ne [string]$Local.lastModified) { return $true }
    return $false
}

function Test-ShouldHideConsoleBeforeLaunch {
    param(
        [switch]$LaunchGame,
        [switch]$CheckOnly,
        [switch]$CleanupOnly,
        [switch]$Rollback,
        [switch]$KeepConsole
    )
    return $LaunchGame -and -not $CheckOnly -and -not $CleanupOnly -and -not $Rollback -and -not $KeepConsole -and -not [bool]$script:Config.keepConsoleOpen
}

function Hide-ConsoleWindow {
    if (-not ('GirlsGardenConsole.NativeMethods' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
namespace GirlsGardenConsole {
    public static class NativeMethods {
        [DllImport("kernel32.dll")]
        public static extern IntPtr GetConsoleWindow();
        [DllImport("user32.dll")]
        [return: MarshalAs(UnmanagedType.Bool)]
        public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
    }
}
'@
    }

    $handle = [GirlsGardenConsole.NativeMethods]::GetConsoleWindow()
    if ($handle -ne [IntPtr]::Zero) {
        [void][GirlsGardenConsole.NativeMethods]::ShowWindow($handle, 0)
    }
}

function Acquire-UpdateLock {
    try {
        $script:LockStream = New-Object IO.FileStream(
            $script:LockPath,
            [IO.FileMode]::OpenOrCreate,
            [IO.FileAccess]::ReadWrite,
            [IO.FileShare]::None
        )
    } catch {
        throw '已有另一个更新程序正在运行。'
    }
}

function Release-UpdateLock {
    if ($null -ne $script:LockStream) {
        $script:LockStream.Dispose()
        $script:LockStream = $null
    }
}

function Get-LocalState {
    if (-not (Test-Path -LiteralPath $script:StatePath)) { return $null }
    try {
        return Get-Content -LiteralPath $script:StatePath -Raw | ConvertFrom-Json
    } catch {
        Write-Log 'state.json 无法读取，将按首次安装处理。' 'WARN'
        return $null
    }
}

function Get-RemoteGameInfo {
    Write-Log '正在查询 EROLABS 官方 Windows 更新信息。'
    $body = @{ id = [int]$script:Config.gameId; lang = [string]$script:Config.language }
    $response = Invoke-RestMethod -Uri ([string]$script:Config.apiUrl) -Method Post -Body $body -TimeoutSec 30
    if ($null -eq $response.data -or [string]::IsNullOrWhiteSpace([string]$response.data.windows_url)) {
        throw '官网返回结果中没有 Windows 下载地址。'
    }

    $url = [string]$response.data.windows_url
    $etag = ''
    $length = ''
    $lastModified = ''
    try {
        $headers = Invoke-WebRequest -Uri $url -Method Head -UseBasicParsing -MaximumRedirection 5 -TimeoutSec 30
        $etag = [string]$headers.Headers['ETag']
        $length = [string]$headers.Headers['Content-Length']
        $lastModified = [string]$headers.Headers['Last-Modified']
    } catch {
        Write-Log '无法读取下载服务器的 HEAD 信息，将使用官网接口数据。' 'WARN'
    }

    $fileName = [IO.Path]::GetFileName(([Uri]$url).AbsolutePath)
    if ([string]::IsNullOrWhiteSpace($length)) {
        $sizeEntry = @($response.data.fileSizes) | Where-Object { $_.type -eq 'windows_size' } | Select-Object -First 1
        if ($null -ne $sizeEntry) { $length = [string]$sizeEntry.size }
    }

    return [pscustomobject]@{
        downloadUrl = $url
        etag = $etag
        contentLength = $length
        lastModified = $lastModified
        fileName = $fileName
    }
}

function Ensure-TempDirectories {
    if (Test-Path -LiteralPath $script:TempRoot) {
        Remove-Item -LiteralPath $script:TempRoot -Recurse -Force
    }
    New-Item -ItemType Directory -Path (Join-Path $script:TempRoot 'download') -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $script:TempRoot 'extracted') -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $script:TempRoot 'backup') -Force | Out-Null
}

function Download-GameArchive {
    param([Parameter(Mandatory = $true)]$Remote)
    $partPath = Join-Path $script:TempRoot 'download\game.zip.part'
    $archivePath = Join-Path $script:TempRoot 'download\game.zip'
    $client = New-DownloadHttpClient
    $client.Timeout = [TimeSpan]::FromMinutes([double]$script:Config.downloadTimeoutMinutes)
    $response = $null
    $inputStream = $null
    $outputStream = $null

    try {
        Write-Log '开始下载官方 ZIP。'
        $response = $client.GetAsync([string]$Remote.downloadUrl, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead).Result
        [void]$response.EnsureSuccessStatusCode()
        $expectedLength = [int64]$response.Content.Headers.ContentLength
        if ($expectedLength -le 0 -and [string]$Remote.contentLength -match '^\d+$') {
            $expectedLength = [int64]$Remote.contentLength
        }

        $inputStream = $response.Content.ReadAsStreamAsync().Result
        $outputStream = New-Object IO.FileStream($partPath, [IO.FileMode]::Create, [IO.FileAccess]::Write, [IO.FileShare]::None)
        $buffer = New-Object byte[] (1024 * 1024)
        $readTotal = [int64]0
        $lastReport = [DateTime]::UtcNow
        $lastBytes = [int64]0
        while (($read = $inputStream.Read($buffer, 0, $buffer.Length)) -gt 0) {
            $outputStream.Write($buffer, 0, $read)
            $readTotal += $read
            $now = [DateTime]::UtcNow
            if (($now - $lastReport).TotalMilliseconds -ge 500) {
                $speed = ($readTotal - $lastBytes) / [Math]::Max(0.001, ($now - $lastReport).TotalSeconds)
                $progress = Get-DownloadProgress -DownloadedBytes $readTotal -TotalBytes $expectedLength -SpeedBytesPerSecond $speed
                Write-Progress -Activity '下载官方 ZIP' -Status $progress.Status -PercentComplete $progress.PercentComplete
                $lastReport = $now
                $lastBytes = $readTotal
            }
        }
        Write-Progress -Activity '下载官方 ZIP' -Completed
        $outputStream.Flush()
        $outputStream.Dispose()
        $outputStream = $null
        if ($expectedLength -gt 0 -and $readTotal -ne $expectedLength) {
            throw "下载大小不正确，期望 $expectedLength 字节，实际 $readTotal 字节。"
        }
        Move-Item -LiteralPath $partPath -Destination $archivePath -Force
        Write-Log ('下载完成，文件大小 {0}。' -f (Format-Bytes $readTotal))
        return $archivePath
    } finally {
        if ($null -ne $inputStream) { $inputStream.Dispose() }
        if ($null -ne $outputStream) { $outputStream.Dispose() }
        if ($null -ne $response) { $response.Dispose() }
        $client.Dispose()
    }
}

function Format-Bytes {
    param([int64]$Bytes)
    if ($Bytes -ge 1GB) { return ('{0:N2} GB' -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ('{0:N1} MB' -f ($Bytes / 1MB)) }
    return ('{0:N0} KB' -f ($Bytes / 1KB))
}

function New-DownloadHttpClient {
    Add-Type -AssemblyName System.Net.Http -ErrorAction Stop
    return New-Object System.Net.Http.HttpClient
}

function Get-DownloadProgress {
    param(
        [int64]$DownloadedBytes,
        [int64]$TotalBytes,
        [double]$SpeedBytesPerSecond
    )
    $percent = 0.0
    if ($TotalBytes -gt 0) {
        $percent = [Math]::Min(100.0, [Math]::Max(0.0, $DownloadedBytes * 100.0 / $TotalBytes))
        $status = '{0} / {1}  {2:N1} MB/s' -f (Format-Bytes $DownloadedBytes), (Format-Bytes $TotalBytes), ($SpeedBytesPerSecond / 1MB)
    } else {
        $status = '{0}  {1:N1} MB/s' -f (Format-Bytes $DownloadedBytes), ($SpeedBytesPerSecond / 1MB)
    }
    return [pscustomobject]@{ PercentComplete = $percent; Status = $status }
}

function Extract-GameArchive {
    param([Parameter(Mandatory = $true)][string]$ArchivePath)
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $extractRoot = Join-Path $script:TempRoot 'extracted'
    $extractRootFull = [IO.Path]::GetFullPath($extractRoot).TrimEnd('\') + '\'
    $manifest = New-Object Collections.Generic.List[object]
    $archive = [IO.Compression.ZipFile]::OpenRead($ArchivePath)
    try {
        foreach ($entry in $archive.Entries) {
            $relative = Normalize-RelativePath $entry.FullName
            if ($relative.EndsWith('\')) { continue }
            if (-not (Test-SafeArchivePath $relative)) { throw "ZIP 包含不安全路径：$($entry.FullName)" }

            $destination = [IO.Path]::GetFullPath((Join-Path $extractRoot $relative))
            if (-not $destination.StartsWith($extractRootFull, [StringComparison]::OrdinalIgnoreCase)) {
                throw "ZIP 路径越界：$($entry.FullName)"
            }
            $parent = Split-Path -Parent $destination
            New-Item -ItemType Directory -Path $parent -Force | Out-Null
            $input = $entry.Open()
            $output = New-Object IO.FileStream($destination, [IO.FileMode]::Create, [IO.FileAccess]::Write, [IO.FileShare]::None)
            try { $input.CopyTo($output) } finally { $input.Dispose(); $output.Dispose() }
            $manifest.Add([pscustomobject]@{ relativePath = $relative; length = [int64]$entry.Length })
        }
    } finally { $archive.Dispose() }

    $required = @('muv_luv_girlsgardenx_cl.exe', 'muv_luv_girlsgardenx_cl_Data')
    if (-not (Test-Path -LiteralPath (Join-Path $extractRoot $required[0]))) { throw '更新包缺少游戏主程序。' }
    if (-not (Test-Path -LiteralPath (Join-Path $extractRoot $required[1]) -PathType Container)) { throw '更新包缺少游戏 Data 目录。' }

    $manifestPath = Join-Path $script:TempRoot 'manifest.json'
    $manifest | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $manifestPath -Encoding UTF8
    Write-Log ('ZIP 检查通过，共 {0} 个文件。' -f $manifest.Count)
    return $manifest
}

function Get-ManifestItems {
    $manifestPath = Join-Path $script:TempRoot 'manifest.json'
    return @(Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json)
}

function Test-GameRunning {
    $name = [IO.Path]::GetFileNameWithoutExtension($script:GameExe)
    return $null -ne (Get-Process -Name $name -ErrorAction SilentlyContinue | Select-Object -First 1)
}

function New-Transaction {
    param([Parameter(Mandatory = $true)]$Items)
    $backupRoot = Join-Path $script:TempRoot 'backup'
    $records = New-Object Collections.Generic.List[object]
    foreach ($item in $Items) {
        $relative = Normalize-RelativePath ([string]$item.relativePath)
        if (Test-ProtectedPath $relative) {
            Write-Log "跳过受保护路径 $relative。" 'WARN'
            continue
        }
        $target = Join-Path $script:GameRoot $relative
        $backup = Join-Path $backupRoot $relative
        $exists = Test-Path -LiteralPath $target -PathType Leaf
        if ($exists) {
            New-Item -ItemType Directory -Path (Split-Path -Parent $backup) -Force | Out-Null
            Copy-Item -LiteralPath $target -Destination $backup -Force
        }
        $backupPath = $null
        if ($exists) { $backupPath = $relative }
        $record = [pscustomobject]@{ relativePath = $relative; existedBefore = $exists; backupPath = $backupPath }
        [void]$records.Add($record)
    }
    $recordArray = $records.ToArray()
    $transaction = [pscustomobject]@{ phase = 'prepared'; startedAt = (Get-Date).ToString('o'); files = $recordArray }
    $transaction | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $script:TempRoot 'transaction.json') -Encoding UTF8
    return $transaction
}

function Set-TransactionPhase {
    param([Parameter(Mandatory = $true)][string]$Phase)
    $path = Join-Path $script:TempRoot 'transaction.json'
    $transaction = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
    $transaction.phase = $Phase
    $transaction | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $path -Encoding UTF8
}

function Install-GameFiles {
    param([Parameter(Mandatory = $true)]$Items, [Parameter(Mandatory = $true)]$Transaction)
    Set-TransactionPhase 'installing'
    $installed = 0
    foreach ($item in $Items) {
        $relative = Normalize-RelativePath ([string]$item.relativePath)
        if (Test-ProtectedPath $relative) { continue }
        $source = Join-Path (Join-Path $script:TempRoot 'extracted') $relative
        $target = Join-Path $script:GameRoot $relative
        New-Item -ItemType Directory -Path (Split-Path -Parent $target) -Force | Out-Null
        Copy-Item -LiteralPath $source -Destination $target -Force
        $installed++
        if (($installed % 25) -eq 0 -or $installed -eq $Transaction.files.Count) {
            Write-Host ("`r[替换] {0} / {1} 个文件" -f $installed, $Transaction.files.Count) -NoNewline
        }
    }
    Write-Host ''
}

function Verify-GameFiles {
    param([Parameter(Mandatory = $true)]$Items)
    foreach ($item in $Items) {
        $relative = Normalize-RelativePath ([string]$item.relativePath)
        if (Test-ProtectedPath $relative) { continue }
        $target = Join-Path $script:GameRoot $relative
        if (-not (Test-Path -LiteralPath $target -PathType Leaf)) { throw "更新后缺少文件：$relative" }
        $actualLength = (Get-Item -LiteralPath $target).Length
        if ([int64]$actualLength -ne [int64]$item.length) { throw "文件大小校验失败：$relative" }
    }
    Set-TransactionPhase 'verifying'
    Write-Log '更新后的文件校验通过。'
}

function Restore-Transaction {
    $transactionPath = Join-Path $script:TempRoot 'transaction.json'
    if (-not (Test-Path -LiteralPath $transactionPath)) { return $false }
    $transaction = Get-Content -LiteralPath $transactionPath -Raw | ConvertFrom-Json
    if ([string]$transaction.phase -eq 'completed') { return $false }
    Write-Log '检测到上次更新未完成，正在恢复原文件。' 'WARN'
    $backupRoot = Join-Path $script:TempRoot 'backup'
    foreach ($record in @($transaction.files)) {
        $target = Join-Path $script:GameRoot ([string]$record.relativePath)
        if ([bool]$record.existedBefore) {
            $backup = Join-Path $backupRoot ([string]$record.backupPath)
            if (Test-Path -LiteralPath $backup) { Copy-Item -LiteralPath $backup -Destination $target -Force }
        } elseif (Test-Path -LiteralPath $target -PathType Leaf) {
            Remove-Item -LiteralPath $target -Force
        }
    }
    Write-Log '原文件恢复完成。'
    return $true
}

function Recover-InterruptedUpdate {
    if (-not (Test-Path -LiteralPath $script:TempRoot)) { return }
    $transactionPath = Join-Path $script:TempRoot 'transaction.json'
    if (Test-Path -LiteralPath $transactionPath) { [void](Restore-Transaction) }
    Remove-Item -LiteralPath $script:TempRoot -Recurse -Force
}

function Save-RemoteState {
    param([Parameter(Mandatory = $true)]$Remote)
    $Remote | Select-Object downloadUrl, etag, contentLength, lastModified | ConvertTo-Json | Set-Content -LiteralPath $script:StatePath -Encoding UTF8
}

function Start-Game {
    param([switch]$HideConsole)
    if (-not (Test-Path -LiteralPath $script:GameExe -PathType Leaf)) { throw "找不到游戏主程序：$script:GameExe" }
    Write-Log '正在启动少女庭园。'
    $process = Start-Process -FilePath $script:GameExe -WorkingDirectory $script:GameRoot -PassThru
    if ($HideConsole) {
        Hide-ConsoleWindow
    }
    if ($WaitForGame) {
        Write-Log 'Steam 启动模式已启用，等待游戏进程结束。'
        $process.WaitForExit()
        Write-Log '游戏进程已退出。'
    }
}

function Invoke-Update {
    param([Parameter(Mandatory = $true)]$Remote)
    try {
        if (Test-GameRunning) { throw '检测到游戏正在运行，请先退出游戏。' }
        Ensure-TempDirectories
        $archive = Download-GameArchive $Remote
        [void](Extract-GameArchive $archive)
        $items = Get-ManifestItems
        if (Test-GameRunning) { throw '下载期间游戏被启动，已停止覆盖。' }
        $transaction = New-Transaction $items
        Install-GameFiles -Items $items -Transaction $transaction
        Verify-GameFiles $items
        Set-TransactionPhase 'completed'
        Save-RemoteState $Remote
        try {
            Remove-Item -LiteralPath $script:TempRoot -Recurse -Force
            Write-Log '更新成功，已删除 update_temp。'
        } catch {
            Write-Log '游戏已更新，但 update_temp 暂时无法删除，下次启动时会继续清理。' 'WARN'
        }
    } catch {
        $transactionPath = Join-Path $script:TempRoot 'transaction.json'
        if (Test-Path -LiteralPath $transactionPath) { [void](Restore-Transaction) }
        if (Test-Path -LiteralPath $script:TempRoot) { Remove-Item -LiteralPath $script:TempRoot -Recurse -Force }
        throw
    }
}

function Invoke-Main {
    Initialize-Config
    New-Item -ItemType Directory -Path $script:UpdateRoot -Force | Out-Null
    Acquire-UpdateLock
    try {
        if ($CleanupOnly) {
            if (Test-Path -LiteralPath $script:TempRoot) { Remove-Item -LiteralPath $script:TempRoot -Recurse -Force }
            Write-Log '临时目录清理完成。'
            return
        }
        if ($Rollback) {
            [void](Restore-Transaction)
            if (Test-Path -LiteralPath $script:TempRoot) { Remove-Item -LiteralPath $script:TempRoot -Recurse -Force }
            return
        }

        Recover-InterruptedUpdate
        if (-not (Test-Path -LiteralPath $script:GameExe -PathType Leaf)) { throw "找不到游戏主程序：$script:GameExe" }
        if (Test-GameRunning) { throw '检测到游戏已经运行，请勿重复启动更新器。' }

        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        [Net.ServicePointManager]::Expect100Continue = $false
        $remote = Get-RemoteGameInfo
        $local = Get-LocalState
        $needsUpdate = Compare-RemoteState -Remote $remote -Local $local
        Write-Log ('官网包：{0}，大小：{1}' -f $remote.fileName, $remote.contentLength)
        if ($CheckOnly) {
            if ($needsUpdate) { Write-Log '检查结果：需要更新。' } else { Write-Log '检查结果：当前已是最新版。' }
            return
        }
        $updated = $false
        if ($needsUpdate) {
            Invoke-Update $remote
            $updated = $true
        } else {
            Write-Log '当前已是官网最新版，无需更新。'
        }
        if ($LaunchGame) {
            $hideConsole = Test-ShouldHideConsoleBeforeLaunch -LaunchGame:$LaunchGame -CheckOnly:$CheckOnly -CleanupOnly:$CleanupOnly -Rollback:$Rollback -KeepConsole:$KeepConsole
            if ($hideConsole -and $updated) {
                Start-Sleep -Milliseconds 800
            }
            Start-Game -HideConsole:$hideConsole
        }
    } finally {
        Release-UpdateLock
    }
}

if (-not $SkipMain) {
    try {
        Invoke-Main
        if ($KeepConsole -or [bool]$script:Config.keepConsoleOpen) { Read-Host '按 Enter 键关闭窗口' }
    } catch {
        try { Write-Log $_.Exception.Message 'ERROR' } catch { Write-Host $_.Exception.Message }
        Write-Host '操作失败，游戏未启动。日志位置：' $script:LogPath
        Read-Host '按 Enter 键关闭窗口'
        exit 1
    }
}
