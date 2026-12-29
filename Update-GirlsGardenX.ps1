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
# 发布正式版时与 GitHub Release 的 vX.Y.Z 标签保持一致。
$script:UpdaterVersion = [version]'1.2.0'
$script:Config = $null

function Initialize-Config {
    $defaults = [ordered]@{
        gameExe = 'muv_luv_girlsgardenx_cl.exe'
        gameId = 283
        language = 'cn'
        apiUrl = 'https://www.ero-labs.com/api/getSingleHGame'
        keepConsoleOpen = $false
        downloadTimeoutMinutes = 60
        downloadRetryCount = 5
        downloadRetryDelaySeconds = 5
        downloadStallSeconds = 45
        downloadMinSpeedKBps = 30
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

function Get-ConfigValue {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        $Default
    )
    if ($null -eq $script:Config) { return $Default }
    $property = $script:Config.PSObject.Properties[$Name]
    if ($null -eq $property -or $null -eq $property.Value) { return $Default }
    return $property.Value
}

function Get-PropertyValue {
    param(
        $InputObject,
        [Parameter(Mandatory = $true)][string]$Name
    )
    if ($null -eq $InputObject) { return $null }
    $property = $InputObject.PSObject.Properties[$Name]
    if ($null -eq $property) { return $null }
    return $property.Value
}

function ConvertTo-Int64Length {
    param([AllowEmptyString()][AllowNull()][string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return [int64]0 }
    $trimmed = $Text.Trim()
    if ($trimmed -match '^\d+$') { return [int64]$trimmed }
    return [int64]0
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
        return New-Object IO.FileStream(
            $script:LockPath,
            [IO.FileMode]::OpenOrCreate,
            [IO.FileAccess]::ReadWrite,
            [IO.FileShare]::None
        )
    } catch {
        throw '已有另一个更新程序正在运行。'
    }
}

function Request-UpdaterBytes {
    param([string]$Uri, [int]$TimeoutSeconds, [int]$MaxBytes)
    $client = New-DownloadHttpClient
    try {
        $client.Timeout = [TimeSpan]::FromSeconds($TimeoutSeconds)
        $client.MaxResponseContentBufferSize = $MaxBytes
        $client.DefaultRequestHeaders.UserAgent.ParseAdd("MLGD-autoUpdate-Ero/$script:UpdaterVersion")
        $reply = $client.GetAsync($Uri).GetAwaiter().GetResult()
        try {
            [void]$reply.EnsureSuccessStatusCode()
            if ($reply.RequestMessage.RequestUri.Scheme -ne 'https') { throw 'GitHub 返回了非 HTTPS 地址。' }
            return ,$reply.Content.ReadAsByteArrayAsync().GetAwaiter().GetResult()
        } finally { $reply.Dispose() }
    } finally { $client.Dispose() }
}

function Get-UpdaterScriptBytes {
    param([byte[]]$Package, [string]$Digest)
    $sha = [Security.Cryptography.SHA256]::Create()
    try { $actual = [BitConverter]::ToString($sha.ComputeHash($Package)).Replace('-', '') }
    finally { $sha.Dispose() }
    if ("sha256:$actual" -ne $Digest) { throw '更新器 ZIP 的 SHA-256 校验失败，已保留当前版本。' }

    Add-Type -AssemblyName System.IO.Compression
    $stream = [IO.MemoryStream]::new($Package, $false)
    try {
        $zip = [IO.Compression.ZipArchive]::new($stream, [IO.Compression.ZipArchiveMode]::Read)
        try {
            # 只读取根目录的主脚本，包内的路径、配置和其他文件一律不落盘。
            $scripts = @($zip.Entries | Where-Object { $_.FullName -eq 'Update-GirlsGardenX.ps1' })
            if ($scripts.Count -ne 1 -or $scripts[0].Length -lt 1 -or $scripts[0].Length -gt 1MB) {
                throw '更新包必须包含唯一且有效的 Update-GirlsGardenX.ps1。'
            }
            $reader = [IO.BinaryReader]::new($scripts[0].Open())
            try { $bytes = $reader.ReadBytes([int]$scripts[0].Length + 1) }
            finally { $reader.Dispose() }
            if ($bytes.Length -ne $scripts[0].Length) { throw '更新器脚本大小不符。' }
            return ,$bytes
        } finally { $zip.Dispose() }
    } finally { $stream.Dispose() }
}

function Install-UpdaterScript {
    param([byte[]]$Bytes, [version]$Version)
    $target = Join-Path $script:UpdateRoot 'Update-GirlsGardenX.ps1'
    $previous = "$target.previous"
    $stage = Join-Path $script:UpdateRoot ('.updater-' + [guid]::NewGuid().ToString('N') + '.tmp.ps1')
    try {
        [IO.File]::WriteAllBytes($stage, $Bytes)
        $tokens = $null
        $errors = $null
        $tree = [Management.Automation.Language.Parser]::ParseFile($stage, [ref]$tokens, [ref]$errors)
        if ($errors.Count -gt 0 -or $null -eq $tree.ParamBlock) { throw '新版更新器未通过 PowerShell 语法检查。' }
        $parameters = @($tree.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath })
        $functions = @($tree.EndBlock.Statements | Where-Object {
            $_ -is [Management.Automation.Language.FunctionDefinitionAst]
        } | ForEach-Object { $_.Name })
        foreach ($required in @('SkipMain', 'LaunchGame', 'WaitForGame', 'KeepConsole')) {
            if ($parameters -notcontains $required) { throw "新版更新器缺少启动参数 -$required。" }
        }
        if ($functions -notcontains 'Invoke-GameWorkflow' -or $functions -notcontains 'Initialize-Config') {
            throw '新版更新器缺少兼容的启动入口。'
        }
        # 只读语法树中的版本常量，确认标签匹配后才替换和载入脚本。
        $declarations = @($tree.EndBlock.Statements | Where-Object {
            $_ -is [Management.Automation.Language.AssignmentStatementAst] -and
            $_.Left.Extent.Text -eq '$script:UpdaterVersion'
        })
        $literal = '\A\[version\]\s*[''"]' + [regex]::Escape($Version.ToString()) + '[''"]\z'
        if ($declarations.Count -ne 1 -or $declarations[0].Right.Extent.Text -notmatch $literal) {
            throw '更新包中的版本声明与 GitHub 标签不一致。'
        }
        [IO.File]::Replace($stage, $target, $previous)
        return [pscustomobject]@{ Path = $target; Backup = $previous; Version = $Version }
    } finally {
        if ([IO.File]::Exists($stage)) { [IO.File]::Delete($stage) }
    }
}

function Invoke-UpdaterCheck {
    param([switch]$CheckOnly)
    $repo = 'Dancho1009/MLGD-autoUpdate-Ero'
    Write-Log "检查 GitHub 更新器正式版，当前版本 v$script:UpdaterVersion。"
    try {
        $json = Request-UpdaterBytes -Uri "https://api.github.com/repos/$repo/releases/latest" -TimeoutSeconds 8 -MaxBytes 1MB
        $release = [Text.Encoding]::UTF8.GetString($json) | ConvertFrom-Json
        if ($release.draft -or $release.prerelease) { return }
        $tag = [string]$release.tag_name
        if ($tag -cnotmatch '\Av[0-9]+\.[0-9]+\.[0-9]+\z') { throw '无法识别正式版标签。' }
        $latest = [version]$tag.Substring(1)
    } catch {
        Write-Log ('无法检查 GitHub 更新，继续使用本地更新器。{0}' -f $_.Exception.Message) 'WARN'
        return
    }
    if ($latest -le $script:UpdaterVersion) {
        Write-Log '更新器已是最新版本。'
        return
    }
    Write-Log "发现更新器正式版 $tag。"
    if ($CheckOnly) { return }

    $name = "MLGD-autoUpdate-Ero-$tag.zip"
    $uri = "https://github.com/$repo/releases/download/$tag/$name"
    $assets = @(Get-PropertyValue $release 'assets' | Where-Object { (Get-PropertyValue $_ 'name') -ceq $name })
    if ($assets.Count -ne 1 -or (Get-PropertyValue $assets[0] 'browser_download_url') -cne $uri) {
        throw "GitHub 正式版 $tag 缺少唯一、来源正确的更新包 $name。"
    }
    $digest = [string](Get-PropertyValue $assets[0] 'digest')
    $size = ConvertTo-Int64Length (Get-PropertyValue $assets[0] 'size')
    if ($digest -notmatch '\Asha256:[a-f0-9]{64}\z' -or $size -le 0 -or $size -gt 4MB) {
        throw "GitHub 正式版 $tag 的更新包大小或 SHA-256 摘要无效。"
    }
    Write-Log "正在下载并验证更新器 $tag。"
    try {
        $package = Request-UpdaterBytes -Uri $uri -TimeoutSeconds 30 -MaxBytes 4MB
        if ($package.Length -ne $size) { throw 'ZIP 下载不完整。' }
    } catch {
        throw "更新器 $tag 下载失败，已保留当前版本。$($_.Exception.Message)"
    }
    $bytes = Get-UpdaterScriptBytes -Package $package -Digest $digest
    return Install-UpdaterScript -Bytes $bytes -Version $latest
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
    $retryCount = [int](Get-ConfigValue -Name 'downloadRetryCount' -Default 5)
    if ($retryCount -lt 0) { $retryCount = 0 }
    $retryDelay = [int](Get-ConfigValue -Name 'downloadRetryDelaySeconds' -Default 5)
    if ($retryDelay -lt 0) { $retryDelay = 0 }
    $maxAttempts = $retryCount + 1
    $lastError = $null

    for ($attempt = 1; $attempt -le $maxAttempts; $attempt++) {
        try {
            return Request-RemoteGameInfo
        } catch {
            $lastError = $_.Exception.Message
            if ($attempt -ge $maxAttempts) { break }
            Write-Log ('查询官网更新信息失败（第 {0}/{1} 次尝试）：{2}，{3} 秒后重试。' -f $attempt, $maxAttempts, $lastError, $retryDelay) 'WARN'
            if ($retryDelay -gt 0) { Start-Sleep -Seconds $retryDelay }
        }
    }

    throw ('查询官网更新信息失败，已尝试 {0} 次。最后一次错误：{1}' -f $maxAttempts, $lastError)
}

function Request-RemoteGameInfo {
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

function Clear-TempWorkingDirectories {
    foreach ($name in @('extracted', 'backup')) {
        $path = Join-Path $script:TempRoot $name
        if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Recurse -Force }
    }
    foreach ($name in @('transaction.json', 'manifest.json')) {
        $path = Join-Path $script:TempRoot $name
        if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Force }
    }
}

function Ensure-TempDirectories {
    New-Item -ItemType Directory -Path $script:TempRoot -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $script:TempRoot 'download') -Force | Out-Null
    Clear-TempWorkingDirectories
    New-Item -ItemType Directory -Path (Join-Path $script:TempRoot 'extracted') -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $script:TempRoot 'backup') -Force | Out-Null
}

function Get-DownloadPartPath {
    return (Join-Path $script:TempRoot 'download\game.zip.part')
}

function Get-DownloadArchivePath {
    return (Join-Path $script:TempRoot 'download\game.zip')
}

function Get-DownloadStatePath {
    return (Join-Path $script:TempRoot 'download\download-state.json')
}

function Read-DownloadState {
    $path = Get-DownloadStatePath
    if (-not (Test-Path -LiteralPath $path)) { return $null }
    try {
        return Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
    } catch {
        return $null
    }
}

function Save-DownloadState {
    param(
        [Parameter(Mandatory = $true)]$Remote,
        [Parameter(Mandatory = $true)][int64]$DownloadedBytes
    )
    $state = [pscustomobject]@{
        downloadUrl = [string](Get-PropertyValue -InputObject $Remote -Name 'downloadUrl')
        etag = [string](Get-PropertyValue -InputObject $Remote -Name 'etag')
        lastModified = [string](Get-PropertyValue -InputObject $Remote -Name 'lastModified')
        contentLength = [string](Get-PropertyValue -InputObject $Remote -Name 'contentLength')
        downloadedBytes = $DownloadedBytes
    }
    $state | ConvertTo-Json | Set-Content -LiteralPath (Get-DownloadStatePath) -Encoding UTF8
}

function Test-SameDownloadSource {
    param(
        [Parameter(Mandatory = $true)]$Remote,
        $State
    )
    if ($null -eq $State) { return $false }
    if ([string]$State.downloadUrl -ne [string](Get-PropertyValue -InputObject $Remote -Name 'downloadUrl')) { return $false }

    $remoteETag = [string](Get-PropertyValue -InputObject $Remote -Name 'etag')
    $remoteModified = [string](Get-PropertyValue -InputObject $Remote -Name 'lastModified')
    if (-not [string]::IsNullOrWhiteSpace($remoteETag)) {
        return ([string]$State.etag -eq $remoteETag)
    }
    if (-not [string]::IsNullOrWhiteSpace($remoteModified)) {
        return ([string]$State.lastModified -eq $remoteModified)
    }
    return $true
}

function New-DownloadRequest {
    param(
        [Parameter(Mandatory = $true)][string]$Url,
        [int64]$ResumeFrom = 0
    )
    $request = New-Object System.Net.Http.HttpRequestMessage([System.Net.Http.HttpMethod]::Get, $Url)
    if ($ResumeFrom -gt 0) {
        $rangeHeader = New-Object System.Net.Http.Headers.RangeHeaderValue
        $rangeItem = New-Object System.Net.Http.Headers.RangeItemHeaderValue([Nullable[int64]]$ResumeFrom, [Nullable[int64]]$null)
        $rangeHeader.Ranges.Add($rangeItem)
        $request.Headers.Range = $rangeHeader
    }
    return $request
}

function Get-DownloadResumeOffset {
    param(
        [Parameter(Mandatory = $true)]$Remote,
        [Parameter(Mandatory = $true)][string]$PartPath
    )
    if (-not (Test-Path -LiteralPath $PartPath -PathType Leaf)) { return [int64]0 }
    $length = [int64](Get-Item -LiteralPath $PartPath).Length
    $expectedTotal = ConvertTo-Int64Length ([string](Get-PropertyValue -InputObject $Remote -Name 'contentLength'))
    if ($expectedTotal -gt 0 -and $length -gt $expectedTotal) { return [int64]0 }
    if (-not (Test-SameDownloadSource -Remote $Remote -State (Read-DownloadState))) { return [int64]0 }
    return $length
}

function Invoke-DownloadAttempt {
    param(
        [Parameter(Mandatory = $true)]$Remote,
        [Parameter(Mandatory = $true)][string]$PartPath
    )
    $url = [string](Get-PropertyValue -InputObject $Remote -Name 'downloadUrl')
    $expectedTotal = ConvertTo-Int64Length ([string](Get-PropertyValue -InputObject $Remote -Name 'contentLength'))
    $resumeFrom = Get-DownloadResumeOffset -Remote $Remote -PartPath $PartPath
    if ($expectedTotal -gt 0 -and $resumeFrom -eq $expectedTotal) {
        return [pscustomobject]@{ Completed = $true; Stalled = $false; TotalBytes = $resumeFrom }
    }
    if ($resumeFrom -eq 0 -and (Test-Path -LiteralPath $PartPath -PathType Leaf)) {
        Write-Log '现有未完成更新包为空或与官网信息不一致，将重新下载。' 'WARN'
        Remove-Item -LiteralPath $PartPath -Force
    }

    $client = New-DownloadHttpClient
    $client.Timeout = [TimeSpan]::FromMinutes([double](Get-ConfigValue -Name 'downloadTimeoutMinutes' -Default 60))
    $request = $null
    $response = $null
    $inputStream = $null
    $outputStream = $null

    try {
        if ($resumeFrom -gt 0) {
            Write-Log ('检测到未完成下载，从 {0} 处继续。' -f (Format-Bytes $resumeFrom))
        } else {
            Write-Log '开始下载官方 ZIP。'
        }

        $request = New-DownloadRequest -Url $url -ResumeFrom $resumeFrom
        $response = $client.SendAsync($request, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead).Result
        [void]$response.EnsureSuccessStatusCode()

        $baseOffset = [int64]0
        $totalBytes = $expectedTotal
        if ($response.StatusCode -eq [System.Net.HttpStatusCode]::PartialContent) {
            # 在打开文件前校验分段，避免把重复内容或其他版本的数据追加到断点。
            $range = $response.Content.Headers.ContentRange
            if ($null -eq $range -or $null -eq $range.From -or $range.From -ne $resumeFrom) {
                throw '服务器返回的续传位置与本地断点不一致'
            }
            if ($null -ne $range.Length) {
                if ($expectedTotal -gt 0 -and $range.Length -ne $expectedTotal) {
                    throw '服务器返回的续传总大小与官网信息不一致'
                }
                $totalBytes = [int64]$range.Length
            }
            $baseOffset = $resumeFrom
        } elseif ($resumeFrom -gt 0) {
            Write-Log '下载服务器不支持断点续传，将重新下载整个文件。' 'WARN'
        }

        if ($totalBytes -le 0) {
            $totalBytes = ConvertTo-Int64Length ([string]$response.Content.Headers.ContentLength)
        }

        $fileMode = [IO.FileMode]::Create
        if ($baseOffset -gt 0) { $fileMode = [IO.FileMode]::Append }
        $outputStream = New-Object IO.FileStream($PartPath, $fileMode, [IO.FileAccess]::Write, [IO.FileShare]::None)
        $inputStream = $response.Content.ReadAsStreamAsync().Result
        $buffer = New-Object byte[] (1024 * 1024)
        $readTotal = $baseOffset
        $attemptStart = [DateTime]::UtcNow
        $stallSeconds = [int](Get-ConfigValue -Name 'downloadStallSeconds' -Default 45)
        if ($stallSeconds -lt 0) { $stallSeconds = 0 }
        $minSpeedBytes = [double](Get-ConfigValue -Name 'downloadMinSpeedKBps' -Default 30) * 1KB
        if ($minSpeedBytes -lt 0) { $minSpeedBytes = 0 }
        $windowStart = $attemptStart
        $windowStartBytes = $baseOffset
        $lastReport = [DateTime]::UtcNow
        $lastBytes = $baseOffset
        while (($read = $inputStream.Read($buffer, 0, $buffer.Length)) -gt 0) {
            $outputStream.Write($buffer, 0, $read)
            $readTotal += $read
            $now = [DateTime]::UtcNow
            if (($now - $lastReport).TotalMilliseconds -ge 500) {
                if ($stallSeconds -gt 0 -and $minSpeedBytes -gt 0) {
                    $windowSeconds = ($now - $windowStart).TotalSeconds
                    if ($windowSeconds -ge $stallSeconds) {
                        $windowSpeed = ($readTotal - $windowStartBytes) / $windowSeconds
                        if ($windowSpeed -lt $minSpeedBytes) {
                            Write-Log ('下载速度过低（最近 {0} 秒平均 {1}，低于 {2}）。' -f [int]$windowSeconds, (Format-DownloadSpeed $windowSpeed), (Format-DownloadSpeed $minSpeedBytes)) 'WARN'
                            return [pscustomobject]@{ Completed = $false; Stalled = $true; TotalBytes = $readTotal }
                        }
                        $windowStart = $now
                        $windowStartBytes = $readTotal
                    }
                }
                $speed = ($readTotal - $lastBytes) / [Math]::Max(0.001, ($now - $lastReport).TotalSeconds)
                $etaSeconds = -1.0
                $elapsedTotal = ($now - $attemptStart).TotalSeconds
                if ($elapsedTotal -gt 0) {
                    $averageSpeed = ($readTotal - $baseOffset) / $elapsedTotal
                    if ($totalBytes -gt 0 -and $averageSpeed -gt 0) {
                        $etaSeconds = ($totalBytes - $readTotal) / $averageSpeed
                    }
                }
                $progress = Get-DownloadProgress -DownloadedBytes $readTotal -TotalBytes $totalBytes -SpeedBytesPerSecond $speed -EtaSeconds $etaSeconds
                Write-Progress -Activity '下载官方 ZIP' -Status $progress.Status -PercentComplete $progress.PercentComplete
                $lastReport = $now
                $lastBytes = $readTotal
            }
        }
        Write-Progress -Activity '下载官方 ZIP' -Completed
        $outputStream.Flush()
        $outputStream.Dispose()
        $outputStream = $null

        if ($totalBytes -gt 0 -and $readTotal -ne $totalBytes) {
            return [pscustomobject]@{ Completed = $false; TotalBytes = $readTotal }
        }
        return [pscustomobject]@{ Completed = $true; TotalBytes = $readTotal }
    } finally {
        if ($null -ne $inputStream) { $inputStream.Dispose() }
        if ($null -ne $outputStream) { $outputStream.Dispose() }
        if ($null -ne $response) { $response.Dispose() }
        if ($null -ne $request) { $request.Dispose() }
        $client.Dispose()
        if (Test-Path -LiteralPath $PartPath -PathType Leaf) {
            Save-DownloadState -Remote $Remote -DownloadedBytes ([int64](Get-Item -LiteralPath $PartPath).Length)
        }
    }
}

function Download-GameArchive {
    param([Parameter(Mandatory = $true)]$Remote)
    $partPath = Get-DownloadPartPath
    $archivePath = Get-DownloadArchivePath
    $expectedTotal = ConvertTo-Int64Length ([string]$Remote.contentLength)
    $retryCount = [int](Get-ConfigValue -Name 'downloadRetryCount' -Default 5)
    if ($retryCount -lt 0) { $retryCount = 0 }
    $retryDelay = [int](Get-ConfigValue -Name 'downloadRetryDelaySeconds' -Default 5)
    if ($retryDelay -lt 0) { $retryDelay = 0 }
    $failureLimit = $retryCount + 1

    if (Test-Path -LiteralPath $archivePath -PathType Leaf) {
        $archiveLength = [int64](Get-Item -LiteralPath $archivePath).Length
        if ($expectedTotal -le 0 -or $archiveLength -eq $expectedTotal) {
            Write-Log ('发现已下载好的更新包，直接使用，大小 {0}。' -f (Format-Bytes $archiveLength))
            return $archivePath
        }
        Remove-Item -LiteralPath $archivePath -Force
    }

    # 以本轮最远有效断点为准。服务器忽略 Range 时，重复下载旧内容不能重置计数。
    $furthestBytes = Get-DownloadResumeOffset -Remote $Remote -PartPath $partPath
    $consecutiveFailures = 0
    while ($true) {
        try {
            $result = Invoke-DownloadAttempt -Remote $Remote -PartPath $partPath
            if ($result.Completed) {
                Move-Item -LiteralPath $partPath -Destination $archivePath -Force
                if (Test-Path -LiteralPath (Get-DownloadStatePath)) { Remove-Item -LiteralPath (Get-DownloadStatePath) -Force }
                Write-Log ('下载完成，文件大小 {0}。' -f (Format-Bytes $result.TotalBytes))
                return $archivePath
            }
            if (Get-PropertyValue -InputObject $result -Name 'Stalled') {
                $lastError = '下载速度持续过低'
            } else {
                $lastError = '连接提前结束，文件不完整'
            }
        } catch {
            $lastError = $_.Exception.Message
        }

        if ($retryCount -eq 0) {
            throw ('下载更新包失败，已禁用自动重试。最后一次错误：{0}。' -f $lastError)
        }

        # Read 抛异常前也可能已经写入了新数据，等流关闭并保存断点后再判断。
        $resumeFrom = Get-DownloadResumeOffset -Remote $Remote -PartPath $partPath
        if ($resumeFrom -gt $furthestBytes) {
            $furthestBytes = $resumeFrom
            $consecutiveFailures = 0
        } else {
            $consecutiveFailures++
        }
        if ($consecutiveFailures -ge $failureLimit) {
            throw ('下载更新包失败（连续无进展 {0}/{1}）。最后一次错误：{2}。未完成的下载已保留，下次运行会继续。' -f $consecutiveFailures, $failureLimit, $lastError)
        }
        $positionText = ''
        if ($resumeFrom -gt 0) { $positionText = ('，已保留 {0} 供断点续传' -f (Format-Bytes $resumeFrom)) }
        $delayText = ''
        if ($retryDelay -gt 0) { $delayText = ('，{0} 秒后自动重试' -f $retryDelay) }
        Write-Log ('下载中断（连续无进展 {0}/{1}）：{2}{3}{4}。' -f $consecutiveFailures, $failureLimit, $lastError, $positionText, $delayText) 'WARN'
        if ($retryDelay -gt 0) { Start-Sleep -Seconds $retryDelay }
    }
}

function Format-Bytes {
    param([int64]$Bytes)
    if ($Bytes -ge 1GB) { return ('{0:N2} GB' -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ('{0:N1} MB' -f ($Bytes / 1MB)) }
    if ($Bytes -lt 1KB) { return ('{0:N0} 字节' -f $Bytes) }
    return ('{0:N0} KB' -f ($Bytes / 1KB))
}

function Format-Duration {
    param([double]$Seconds)
    if (-not ($Seconds -ge 0) -or [double]::IsNaN($Seconds) -or [double]::IsInfinity($Seconds)) { return '' }
    $total = [int][Math]::Ceiling($Seconds)
    if ($total -lt 60) { return ('{0} 秒' -f $total) }
    if ($total -lt 3600) {
        $minutes = [int]($total / 60)
        $seconds = $total % 60
        if ($seconds -eq 0) { return ('{0} 分' -f $minutes) }
        return ('{0} 分 {1} 秒' -f $minutes, $seconds)
    }
    $hours = [int]($total / 3600)
    $minutes2 = [int](($total % 3600) / 60)
    if ($minutes2 -eq 0) { return ('{0} 小时' -f $hours) }
    return ('{0} 小时 {1} 分' -f $hours, $minutes2)
}

function New-DownloadHttpClient {
    Add-Type -AssemblyName System.Net.Http -ErrorAction Stop
    return New-Object System.Net.Http.HttpClient
}

function Format-DownloadSpeed {
    param([double]$BytesPerSecond)
    if ($BytesPerSecond -lt 1KB) { return ('{0:N0} B/s' -f $BytesPerSecond) }
    if ($BytesPerSecond -lt 1MB) { return ('{0:N1} KB/s' -f ($BytesPerSecond / 1KB)) }
    return ('{0:N1} MB/s' -f ($BytesPerSecond / 1MB))
}

function Get-DownloadProgress {
    param(
        [int64]$DownloadedBytes,
        [int64]$TotalBytes,
        [double]$SpeedBytesPerSecond,
        [double]$EtaSeconds = -1
    )
    $percent = 0.0
    $status = Format-Bytes $DownloadedBytes
    if ($TotalBytes -gt 0) {
        $percent = [Math]::Min(100.0, [Math]::Max(0.0, $DownloadedBytes * 100.0 / $TotalBytes))
        $status += ' / ' + (Format-Bytes $TotalBytes)
    }
    $status += '  ' + (Format-DownloadSpeed $SpeedBytesPerSecond)
    $etaText = Format-Duration $EtaSeconds
    if (-not [string]::IsNullOrEmpty($etaText)) { $status = $status + '  剩余 ' + $etaText }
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
    if (Test-Path -LiteralPath $transactionPath) {
        [void](Restore-Transaction)
        Remove-Item -LiteralPath $script:TempRoot -Recurse -Force
        return
    }
    Clear-TempWorkingDirectories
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
        if (Test-Path -LiteralPath $script:TempRoot) {
            try { Clear-TempWorkingDirectories } catch { Write-Log 'update_temp 暂时无法清理，下次启动时会继续清理。' 'WARN' }
        }
        throw
    }
}

function Invoke-GameWorkflow {
    Recover-InterruptedUpdate
    if (-not (Test-Path -LiteralPath $script:GameExe -PathType Leaf)) { throw "找不到游戏主程序：$script:GameExe" }
    if (Test-GameRunning) { throw '检测到游戏已经运行，请勿重复启动更新器。' }

    $remote = Get-RemoteGameInfo
    $local = Get-LocalState
    $needsUpdate = Compare-RemoteState -Remote $remote -Local $local
    Write-Log ('官网包：{0}，大小：{1}' -f $remote.fileName, $remote.contentLength)
    if ($CheckOnly) {
        if ($needsUpdate) { Write-Log '检查结果：需要更新。' } else { Write-Log '检查结果：当前已是最新版。' }
        return
    }
    if ($needsUpdate) {
        Invoke-Update $remote
    } else {
        Write-Log '当前已是官网最新版，无需更新。'
    }
    if ($LaunchGame) {
        $hideConsole = Test-ShouldHideConsoleBeforeLaunch -LaunchGame:$LaunchGame -CheckOnly:$CheckOnly -CleanupOnly:$CleanupOnly -Rollback:$Rollback -KeepConsole:$KeepConsole
        if ($hideConsole -and $needsUpdate) { Start-Sleep -Milliseconds 800 }
        Start-Game -HideConsole:$hideConsole
    }
}

function Invoke-Main {
    Initialize-Config
    New-Item -ItemType Directory -Path $script:UpdateRoot -Force | Out-Null
    $startupLock = Acquire-UpdateLock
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

        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        [Net.ServicePointManager]::Expect100Continue = $false
        $installed = Invoke-UpdaterCheck -CheckOnly:$CheckOnly
        if ($null -ne $installed) {
            # 同一进程持锁载入新版，只调用一次游戏流程，保留 Steam 等待和窗口参数。
            $options = @{ LaunchGame = $LaunchGame; WaitForGame = $WaitForGame; KeepConsole = $KeepConsole }
            try {
                . $installed.Path -SkipMain @options
                if ($script:UpdaterVersion -ne $installed.Version) { throw '脚本版本与 GitHub 标签不一致。' }
                Initialize-Config
            } catch {
                $reason = $_.Exception.Message
                $rejected = $installed.Path + '.' + [guid]::NewGuid().ToString('N') + '.failed'
                [IO.File]::Replace($installed.Backup, $installed.Path, $rejected)
                [IO.File]::Delete($rejected)
                throw "新版更新器初始化失败，已恢复原脚本。$reason"
            }
            Write-Log "更新器已更新至 v$script:UpdaterVersion，继续检查游戏。"
        }
        Invoke-GameWorkflow
    } finally {
        $startupLock.Dispose()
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
