$ErrorActionPreference = 'Stop'
$production = Join-Path (Split-Path -Parent $PSScriptRoot) 'Update-GirlsGardenX.ps1'
Add-Type -AssemblyName System.IO.Compression

# Use the real startup code in a disposable installation. Only the network and game are simulated.
$suiteRoot = Join-Path ([IO.Path]::GetTempPath()) ('GirlsGarden SelfUpdate ' + [guid]::NewGuid().ToString('N'))
$candidate = @'
param([switch]$LaunchGame,[switch]$WaitForGame,[switch]$KeepConsole,[switch]$SkipMain)
$script:UpdaterVersion = [version]'1.10.0'
if (-not $SkipMain) { throw 'recursive startup' }
function Initialize-Config { $script:Config = [pscustomobject]@{ keepConsoleOpen = $false } }
function Invoke-GameWorkflow {
    try {
        $unexpected = [IO.File]::Open((Join-Path $PSScriptRoot 'update.lock'), 'Open', 'ReadWrite', 'None')
        $unexpected.Dispose()
        throw 'lock released during handoff'
    } catch [IO.IOException] {}
    [IO.File]::AppendAllText((Join-Path $PSScriptRoot 'events.txt'), "new:$LaunchGame/$WaitForGame/$KeepConsole;")
}
'@

function New-TestReleaseZip {
    param([string]$Source, [string]$Entry = 'Update-GirlsGardenX.ps1', [switch]$Duplicate)
    $stream = [IO.MemoryStream]::new()
    try {
        $zip = [IO.Compression.ZipArchive]::new($stream, [IO.Compression.ZipArchiveMode]::Create, $true)
        try {
            $entries = @($Entry, 'config.json', 'state.json', 'update_temp/download/game.zip.part', '../outside.txt')
            if ($Duplicate) { $entries += $Entry }
            foreach ($name in $entries) {
                $writer = [IO.StreamWriter]::new($zip.CreateEntry($name).Open(), [Text.UTF8Encoding]::new($true))
                try { $writer.Write($Source) } finally { $writer.Dispose() }
            }
        } finally { $zip.Dispose() }
        return ,$stream.ToArray()
    } finally { $stream.Dispose() }
}

function Test-StartupCase {
    param(
        [string]$Name, [string]$Expected, [string]$Tag = 'v1.10.0',
        [byte[]]$Package = (New-TestReleaseZip $candidate),
        [switch]$Check, [switch]$Cleanup, [switch]$Restore, [switch]$Offline, [switch]$Untrusted,
        [switch]$BadDigest, [switch]$MissingDigest, [switch]$DownloadFailure,
        [switch]$Prerelease, [switch]$ExpectFailure, [switch]$Upgrade
    )
    $game = Join-Path $suiteRoot $Name
    $tool = Join-Path $game 'autoUpdate'
    $part = Join-Path $tool 'update_temp\download\game.zip.part'
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $part))
    $entry = Join-Path $tool 'Update-GirlsGardenX.ps1'
    Copy-Item -LiteralPath $production -Destination $entry
    $before = [IO.File]::ReadAllText($entry)
    [IO.File]::WriteAllText((Join-Path $game 'muv_luv_girlsgardenx_cl.exe'), 'fixture')
    [IO.File]::WriteAllText((Join-Path $tool 'config.json'), '{"keepConsoleOpen":false}')
    [IO.File]::WriteAllText((Join-Path $tool 'state.json'), '{"fixture":true}')
    [IO.File]::WriteAllText($part, 'saved download')
    $trace = Join-Path $tool 'events.txt'
    [IO.File]::WriteAllText($trace, '')

    $hasher = [Security.Cryptography.SHA256]::Create()
    try { $hex = [BitConverter]::ToString($hasher.ComputeHash($Package)).Replace('-','').ToLowerInvariant() }
    finally { $hasher.Dispose() }
    $assetName = "MLGD-autoUpdate-Ero-$Tag.zip"
    $url = "https://github.com/Dancho1009/MLGD-autoUpdate-Ero/releases/download/$Tag/$assetName"
    if ($Untrusted) { $url = "https://example.invalid/$assetName" }
    if ($BadDigest) { $hex = '0' * 64 }
    $asset = @{ name = $assetName; browser_download_url = $url; size = $Package.Length; digest = "sha256:$hex" }
    if ($MissingDigest) { $asset.Remove('digest') }
    $response = @{
        tag_name = $Tag; draft = $false; prerelease = [bool]$Prerelease
        assets = @($asset)
    } | ConvertTo-Json -Depth 5
    . $entry -SkipMain -LaunchGame -WaitForGame -KeepConsole -CheckOnly:$Check -CleanupOnly:$Cleanup -Rollback:$Restore
    $script:UpdaterVersion = [version]'1.9.0'
    function Request-UpdaterBytes {
        param([string]$Uri)
        if ($Uri -ceq 'https://api.github.com/repos/Dancho1009/MLGD-autoUpdate-Ero/releases/latest') {
            [IO.File]::AppendAllText($trace, 'check;')
            if ($Offline) { throw 'unreachable GitHub' }
            return ,([Text.Encoding]::UTF8.GetBytes($response))
        }
        [IO.File]::AppendAllText($trace, 'download;')
        if ($Uri -cne $url) { throw 'unexpected asset URL' }
        if ($DownloadFailure) { throw 'asset timed out' }
        return ,$Package
    }
    function Test-GameRunning { return $false }
    function Get-RemoteGameInfo {
        [IO.File]::AppendAllText($trace, 'game;')
        return [pscustomobject]@{ fileName='test.zip'; contentLength='2'; downloadUrl='test'; etag='ok'; lastModified='' }
    }
    function Get-LocalState { return [pscustomobject]@{contentLength='2'; downloadUrl='test'; etag='ok'; lastModified=''} }
    function Start-Game { [IO.File]::AppendAllText($trace, 'launch;') }
    function Invoke-Update { throw 'unexpected game download' }
    $failure = $null
    try { Invoke-Main } catch { $failure = $_.Exception.Message }
    $actual = [IO.File]::ReadAllText($trace)
    if ($actual -cne $Expected -or ([bool]$failure -ne [bool]$ExpectFailure)) {
        throw "$Name expected '$Expected', got '$actual', error='$failure'"
    }
    if ($MissingDigest -and $failure -notmatch 'SHA-256') { throw "unhelpful digest error: $failure" }
    if ($DownloadFailure -and $failure -notmatch 'v1\.10\.0.*asset timed out') { throw "unclear download error: $failure" }
    if (Get-ChildItem -LiteralPath $tool -Force -File | Where-Object { $_.Name -match '\.tmp\.ps1$|\.failed$' }) {
        throw "$Name left self-update temporary files"
    }
    $expectedSource = if ($Upgrade) { $candidate } else { $before }
    if ([IO.File]::ReadAllText($entry) -cne $expectedSource) { throw "$Name left the wrong installed script" }
    if ([IO.File]::ReadAllText((Join-Path $tool 'config.json')) -cne '{"keepConsoleOpen":false}' -or
        [IO.File]::ReadAllText((Join-Path $tool 'state.json')) -cne '{"fixture":true}' -or
        (-not $Cleanup -and -not $Restore -and [IO.File]::ReadAllText($part) -cne 'saved download') -or
        (Test-Path -LiteralPath (Join-Path $game 'outside.txt'))) { throw "$Name overwrote a protected file" }
    $lockCheck = [IO.File]::Open((Join-Path $tool 'update.lock'), 'Open', 'ReadWrite', 'None')
    $lockCheck.Dispose()
}

function Test-SecondStartup {
    $tool = Join-Path $suiteRoot 'two launches\autoUpdate'
    [void][IO.Directory]::CreateDirectory($tool)
    $path = Join-Path $tool 'Update-GirlsGardenX.ps1'
    $trace = Join-Path $tool 'events.txt'
    [IO.File]::WriteAllText((Join-Path (Split-Path -Parent $tool) 'muv_luv_girlsgardenx_cl.exe'), 'fixture')
    # Run two full copies of the production script with isolated I/O at the boundaries.
    $source = [IO.File]::ReadAllText($production)
    $marker = [regex]::Match($source, '(?m)^\$script:UpdaterVersion = [^\r\n]+').Value
    $io = @'
function Read-Host { throw 'unexpected prompt during startup' }
function Request-UpdaterBytes {
    param($Uri)
    if ($Uri.EndsWith('/releases/latest')) {
        [IO.File]::AppendAllText($trace, 'check;')
        return ,([Text.Encoding]::UTF8.GetBytes($metadata))
    }
    [IO.File]::AppendAllText($trace, 'zip;')
    return ,$zipBytes
}
function Test-GameRunning { return $false }
function Get-RemoteGameInfo {
    [IO.File]::AppendAllText($trace, "game-$script:UpdaterVersion;")
    return [pscustomobject]@{fileName='test.zip'; downloadUrl='url';contentLength='1';etag='a';lastModified=''}
}
function Get-LocalState { return [pscustomobject]@{downloadUrl='url';contentLength='1';etag='a';lastModified=''} }
function Start-Game { [IO.File]::AppendAllText($trace, "launch-$WaitForGame;") }
function Invoke-Update { throw 'unexpected game update' }
'@
    $start = $source.LastIndexOf('if (-not $SkipMain) {', [StringComparison]::Ordinal)
    if ($start -lt 0 -or -not $marker) { throw 'startup markers not found' }
    $source = $source.Insert($start, $io + [Environment]::NewLine)
    $old = $source.Replace($marker, '$script:UpdaterVersion = [version]''1.9.0''')
    $next = $source.Replace($marker, '$script:UpdaterVersion = [version]''1.10.0''')
    [IO.File]::WriteAllText($path, $old, [Text.UTF8Encoding]::new($true))
    $zipBytes = New-TestReleaseZip $next
    $hash = [Security.Cryptography.SHA256]::Create()
    try { $digest = [BitConverter]::ToString($hash.ComputeHash($zipBytes)).Replace('-','').ToLowerInvariant() }
    finally { $hash.Dispose() }
    $metadata = @{
        tag_name='v1.10.0'; draft=$false; prerelease=$false
        assets=@(@{name='MLGD-autoUpdate-Ero-v1.10.0.zip'; size=$zipBytes.Length; digest="sha256:$digest"
            browser_download_url='https://github.com/Dancho1009/MLGD-autoUpdate-Ero/releases/download/v1.10.0/MLGD-autoUpdate-Ero-v1.10.0.zip'})
    } | ConvertTo-Json -Depth 5
    [IO.File]::WriteAllText("$path.previous", 'older backup')
    & $path -LaunchGame -WaitForGame
    & $path -LaunchGame
    $events = [IO.File]::ReadAllText($trace)
    if ($events -cne 'check;zip;game-1.10.0;launch-True;check;game-1.10.0;launch-False;') {
        throw "unexpected startup sequence: $events"
    }
    if ([IO.File]::ReadAllText("$path.previous") -cne $old) { throw 'missing original script backup' }
}

try {
    Test-SecondStartup
    Test-StartupCase -Name 'upgrade' -Expected 'check;download;new:True/True/True;' -Upgrade
    Test-StartupCase -Name 'current' -Tag 'v1.9.0' -Expected 'check;game;launch;'
    Test-StartupCase -Name 'older' -Tag 'v1.0.0' -Expected 'check;game;launch;'
    Test-StartupCase -Name 'preview' -Prerelease -Expected 'check;game;launch;'
    Test-StartupCase -Name 'offline' -Offline -Expected 'check;game;launch;'
    Test-StartupCase -Name 'checkOnly' -Check -Expected 'check;game;'
    Test-StartupCase -Name 'cleanup' -Cleanup -Expected ''
    Test-StartupCase -Name 'rollback' -Restore -Expected ''
    Test-StartupCase -Name 'wrongHost' -Untrusted -Expected 'check;' -ExpectFailure
    Test-StartupCase -Name 'missingDigest' -MissingDigest -Expected 'check;' -ExpectFailure
    Test-StartupCase -Name 'downloadFailure' -DownloadFailure -Expected 'check;download;' -ExpectFailure
    Test-StartupCase -Name 'badHash' -BadDigest -Expected 'check;download;' -ExpectFailure
    Test-StartupCase -Name 'noScript' -Package (New-TestReleaseZip $candidate '../Update-GirlsGardenX.ps1') -Expected 'check;download;' -ExpectFailure
    Test-StartupCase -Name 'duplicate' -Package (New-TestReleaseZip $candidate -Duplicate) -Expected 'check;download;' -ExpectFailure
    Test-StartupCase -Name 'syntaxError' -Package (New-TestReleaseZip ($candidate + ' {')) -Expected 'check;download;' -ExpectFailure
    $wrong = $candidate.Replace('1.10.0','1.9.0') + [Environment]::NewLine + '[IO.File]::AppendAllText($trace, "ran-wrong-version;")'
    Test-StartupCase -Name 'wrongVersion' -Package (New-TestReleaseZip $wrong) -Expected 'check;download;' -ExpectFailure
    Test-StartupCase -Name 'initFailure' -Package (New-TestReleaseZip ($candidate + "`nthrow 'broken release'")) -Expected 'check;download;' -ExpectFailure
} finally {
    if (Test-Path -LiteralPath $suiteRoot) { Remove-Item -LiteralPath $suiteRoot -Recurse -Force }
}
Write-Output 'PASS: updater release check, verified installation, startup handoff and rollback'
