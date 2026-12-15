$ErrorActionPreference = 'Stop'
$production = Join-Path (Split-Path -Parent $PSScriptRoot) 'Update-GirlsGardenX.ps1'
. $production -SkipMain
Add-Type -AssemblyName System.Net.Http

$root = Join-Path ([IO.Path]::GetTempPath()) ('GirlsGardenDownloadTest-' + [guid]::NewGuid().ToString('N'))
$script:TempRoot = Join-Path $root 'update_temp'
$script:LogPath = Join-Path $root 'update.log'
$script:Config = [pscustomobject]@{ downloadTimeoutMinutes = 1; downloadRetryCount = 0; downloadRetryDelaySeconds = 0 }
New-Item -ItemType Directory -Path (Join-Path $script:TempRoot 'download') -Force | Out-Null

$payload = [Text.Encoding]::UTF8.GetBytes('test')
$memory = New-Object IO.MemoryStream(,$payload)
$content = [pscustomobject]@{ Headers = [pscustomobject]@{ ContentLength = [int64]$payload.Length; ContentRange = $null }; TestStream = $memory }
$content | Add-Member -MemberType ScriptMethod -Name ReadAsStreamAsync -Value { [pscustomobject]@{ Result = $this.TestStream } } -Force
$response = [pscustomobject]@{ Content = $content; StatusCode = [System.Net.HttpStatusCode]::OK }
$response | Add-Member -MemberType ScriptMethod -Name EnsureSuccessStatusCode -Value { return $this } -Force
$response | Add-Member -MemberType ScriptMethod -Name Dispose -Value {} -Force
$client = [pscustomobject]@{ Timeout = $null; RequestResult = [pscustomobject]@{ Result = $response } }
$client | Add-Member -MemberType ScriptMethod -Name SendAsync -Value { param($request, $mode) return $this.RequestResult } -Force
$client | Add-Member -MemberType ScriptMethod -Name Dispose -Value {} -Force

function New-DownloadHttpClient { return $client }
$remote = [pscustomobject]@{ downloadUrl = 'https://example.invalid/test.zip'; contentLength = '4' }
$result = Download-GameArchive $remote
if ($result -isnot [string]) { throw 'Download-GameArchive 必须只返回 ZIP 路径字符串' }
if (-not (Test-Path -LiteralPath $result)) { throw '下载结果文件不存在' }
if ((Get-Content -LiteralPath $result -Raw) -ne 'test') { throw '下载结果内容不正确' }

$memory.Dispose()
Remove-Item -LiteralPath $root -Recurse -Force
Write-Output 'PASS: download return contract'
