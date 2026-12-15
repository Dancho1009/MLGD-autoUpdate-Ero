$ErrorActionPreference = 'Stop'
$production = Join-Path (Split-Path -Parent $PSScriptRoot) 'Update-GirlsGardenX.ps1'
. $production -SkipMain
Add-Type -AssemblyName System.Net.Http

$root = Join-Path ([IO.Path]::GetTempPath()) ('GirlsGardenResumeTest-' + [guid]::NewGuid().ToString('N'))
$script:TempRoot = Join-Path $root 'update_temp'
$script:LogPath = Join-Path $root 'update.log'
$script:Config = [pscustomobject]@{ downloadTimeoutMinutes = 1; downloadRetryCount = 3; downloadRetryDelaySeconds = 0 }
New-Item -ItemType Directory -Path (Join-Path $script:TempRoot 'download') -Force | Out-Null

$payload = [Text.Encoding]::UTF8.GetBytes('0123456789')
$fullLength = [int64]$payload.Length

function New-FakeResponse {
    param([byte[]]$Bytes, [int64]$ContentLength, [int64]$TotalLength, [bool]$Partial)
    $range = $null
    if ($Partial) { $range = [pscustomobject]@{ Length = $TotalLength } }
    $stream = New-Object IO.MemoryStream(,$Bytes)
    $content = [pscustomobject]@{ Headers = [pscustomobject]@{ ContentLength = $ContentLength; ContentRange = $range }; TestStream = $stream }
    $content | Add-Member -MemberType ScriptMethod -Name ReadAsStreamAsync -Value { [pscustomobject]@{ Result = $this.TestStream } } -Force
    $code = [System.Net.HttpStatusCode]::OK
    if ($Partial) { $code = [System.Net.HttpStatusCode]::PartialContent }
    $response = [pscustomobject]@{ Content = $content; StatusCode = $code }
    $response | Add-Member -MemberType ScriptMethod -Name EnsureSuccessStatusCode -Value { return $this } -Force
    $response | Add-Member -MemberType ScriptMethod -Name Dispose -Value {} -Force
    return $response
}

$client = [pscustomobject]@{ Timeout = $null; Attempts = 0 }
$client | Add-Member -MemberType NoteProperty -Name First -Value (New-FakeResponse -Bytes ([byte[]]$payload[0..3]) -ContentLength $fullLength -TotalLength 0 -Partial $false)
$client | Add-Member -MemberType NoteProperty -Name Second -Value (New-FakeResponse -Bytes ([byte[]]$payload[4..9]) -ContentLength 6 -TotalLength $fullLength -Partial $true)
$client | Add-Member -MemberType ScriptMethod -Name SendAsync -Value {
    param($request, $mode)
    $this.Attempts = $this.Attempts + 1
    if ($this.Attempts -eq 1) {
        if ($null -ne $request.Headers.Range) { throw 'first request should not carry a Range header' }
        return [pscustomobject]@{ Result = $this.First }
    }
    if ($this.Attempts -eq 2) {
        if ($null -eq $request.Headers.Range) { throw 'resume request must carry a Range header' }
        $from = [int64]$request.Headers.Range.Ranges[0].From
        if ($from -ne 4) { throw ('resume offset should be 4, actual ' + $from) }
        return [pscustomobject]@{ Result = $this.Second }
    }
    throw ('unexpected attempt ' + $this.Attempts)
} -Force
$client | Add-Member -MemberType ScriptMethod -Name Dispose -Value {} -Force

function New-DownloadHttpClient { return $client }

$remote = [pscustomobject]@{ downloadUrl = 'https://example.invalid/test.zip'; contentLength = '10'; etag = 'tag-1'; lastModified = 'Mon, 01 Jan 2026 00:00:00 GMT' }

if (-not (Test-SameDownloadSource -Remote $remote -State ([pscustomobject]@{ downloadUrl = $remote.downloadUrl; etag = 'tag-1' }))) { throw 'same ETag should resume' }
if (Test-SameDownloadSource -Remote $remote -State ([pscustomobject]@{ downloadUrl = $remote.downloadUrl; etag = 'tag-2' })) { throw 'different ETag should restart' }
if ((ConvertTo-Int64Length '10') -ne 10) { throw 'numeric length should parse' }
if ((ConvertTo-Int64Length '1.2 GB') -ne 0) { throw 'non numeric length should be zero' }

$result = Download-GameArchive $remote
$text = [Text.Encoding]::UTF8.GetString([IO.File]::ReadAllBytes($result))
if ($text -ne '0123456789') { throw ('resumed file content was ' + $text) }
if ($client.Attempts -ne 2) { throw ('expected 2 attempts, actual ' + $client.Attempts) }
if (Test-Path -LiteralPath (Get-DownloadStatePath)) { throw 'download state file should be removed after success' }

Remove-Item -LiteralPath $root -Recurse -Force
Write-Output 'PASS: download retry and resume'
