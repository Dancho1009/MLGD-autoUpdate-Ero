$ErrorActionPreference = 'Stop'
$production = Join-Path (Split-Path -Parent $PSScriptRoot) 'Update-GirlsGardenX.ps1'
. $production -SkipMain
Add-Type -AssemblyName System.Net.Http

Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Threading;

public class GirlsGardenResumeServer : IDisposable {
    private readonly TcpListener listener;
    private readonly byte[] payload;
    private readonly int abortAfter;
    private readonly Thread thread;
    private int running;
    private int requests;
    private int aborted;

    public GirlsGardenResumeServer(byte[] payload, int abortAfter) {
        this.payload = payload;
        this.abortAfter = abortAfter;
        listener = new TcpListener(IPAddress.Loopback, 0);
        listener.Start();
        Port = ((IPEndPoint)listener.LocalEndpoint).Port;
        running = 1;
        thread = new Thread(Loop);
        thread.IsBackground = true;
        thread.Start();
    }

    public int Port { get; private set; }
    public int Requests { get { return requests; } }
    public int Aborted { get { return aborted; } }

    private void Loop() {
        while (Volatile.Read(ref running) == 1) {
            TcpClient client;
            try { client = listener.AcceptTcpClient(); }
            catch { return; }
            ThreadPool.QueueUserWorkItem(delegate(object state) { Handle((TcpClient)state); }, client);
        }
    }

    private void Handle(TcpClient client) {
        try {
            using (client) {
                NetworkStream stream = client.GetStream();
                StreamReader reader = new StreamReader(stream, Encoding.ASCII, false, 8192, true);
                long start = 0;
                bool hasRange = false;
                string line;
                while (!string.IsNullOrEmpty(line = reader.ReadLine())) {
                    if (line.StartsWith("Range:", StringComparison.OrdinalIgnoreCase)) {
                        hasRange = true;
                        string spec = line.Substring(6).Trim().Replace("bytes=", "");
                        int dash = spec.IndexOf('-');
                        if (dash > 0) { start = long.Parse(spec.Substring(0, dash)); }
                    }
                }

                Interlocked.Increment(ref requests);
                bool partial = hasRange && start > 0;
                long remaining = payload.Length - start;
                StringBuilder header = new StringBuilder();
                header.Append(partial ? "HTTP/1.1 206 Partial Content\r\n" : "HTTP/1.1 200 OK\r\n");
                header.Append("Content-Length: ").Append(remaining).Append("\r\n");
                if (partial) {
                    header.Append("Content-Range: bytes ").Append(start).Append("-").Append(payload.Length - 1).Append("/").Append(payload.Length).Append("\r\n");
                }
                header.Append("Accept-Ranges: bytes\r\n");
                header.Append("Connection: close\r\n\r\n");
                byte[] headerBytes = Encoding.ASCII.GetBytes(header.ToString());
                stream.Write(headerBytes, 0, headerBytes.Length);

                bool dropMidBody = abortAfter > 0 && remaining > abortAfter;
                long limit = dropMidBody ? abortAfter : remaining;
                long sent = 0;
                while (sent < limit) {
                    int chunk = (int)Math.Min(4096, limit - sent);
                    stream.Write(payload, (int)(start + sent), chunk);
                    sent += chunk;
                }
                // Reset the first connection, then return short responses even on Range requests.
                if (dropMidBody && Interlocked.Increment(ref aborted) == 1) {
                    client.Client.LingerState = new LingerOption(true, 0);
                    client.Client.Close();
                    return;
                }
                stream.Flush();
            }
        } catch { }
    }

    public void Dispose() {
        Interlocked.Exchange(ref running, 0);
        try { listener.Stop(); } catch { }
    }
}
'@

$root = Join-Path ([IO.Path]::GetTempPath()) ('GirlsGardenHttpResume-' + [guid]::NewGuid().ToString('N'))
$script:TempRoot = Join-Path $root 'update_temp'
$script:LogPath = Join-Path $root 'update.log'
$script:Config = [pscustomobject]@{ downloadTimeoutMinutes = 1; downloadRetryCount = 5; downloadRetryDelaySeconds = 0 }
New-Item -ItemType Directory -Path (Join-Path $script:TempRoot 'download') -Force | Out-Null

$payload = New-Object byte[] 300000
for ($index = 0; $index -lt $payload.Length; $index++) { $payload[$index] = [byte]($index % 251) }

$server = New-Object GirlsGardenResumeServer -ArgumentList (@($payload), 32768)
try {
    $remote = [pscustomobject]@{
        downloadUrl = ('http://127.0.0.1:' + $server.Port + '/test.zip')
        contentLength = [string]$payload.Length
        etag = 'tag-resume'
        lastModified = 'Mon, 01 Jan 2026 00:00:00 GMT'
    }

    $result = Download-GameArchive $remote
    $actual = [IO.File]::ReadAllBytes($result)
    if ($actual.Length -ne $payload.Length) { throw ('size mismatch: ' + $actual.Length) }
    for ($index = 0; $index -lt $payload.Length; $index++) {
        if ($actual[$index] -ne $payload[$index]) { throw ('content mismatch at offset ' + $index) }
    }
    if ($server.Aborted -le 6) { throw 'test must exceed the consecutive failure limit with real progress' }
    if ($server.Requests -ne ($server.Aborted + 1)) { throw 'unexpected request count' }
    $resets = @(Select-String -LiteralPath $script:LogPath -Pattern '0/6')
    if ($resets.Count -lt 7) { throw 'progress on repeated Range requests should reset the counter' }
} finally {
    $server.Dispose()
    if (Test-Path -LiteralPath $root) { Remove-Item -LiteralPath $root -Recurse -Force }
}

Write-Output 'PASS: real HTTP retry and resume'
