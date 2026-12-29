$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2
$root = Split-Path $PSScriptRoot -Parent
Import-Module "$root/ZapretManager.VpnEngine.psm1" -Force
$latency = Import-Module "$root/ZapretManager.VpnUrlLatency.psm1" -PassThru -Force
Initialize-VpnUrlTransport

# Real sing-box sends CONNECT only to the loopback fixture. The fixture
# either hangs or refuses the request before any DNS / Internet traffic.
Add-Type -TypeDefinition @"
using System;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
public class VpnHttpFixture : IDisposable {
    readonly TcpListener listener = new TcpListener(IPAddress.Loopback, 0);
    readonly Task accept;
    readonly ManualResetEvent closed = new ManualResetEvent(false);
    public readonly int Port;
    public volatile bool Hang;
    public int Count;
    public VpnHttpFixture() {
        listener.Start();
        Port = ((IPEndPoint)listener.LocalEndpoint).Port;
        accept = Task.Factory.StartNew(() => {
            try {
                while (true) {
                    var socket = listener.AcceptTcpClient();
                    Interlocked.Increment(ref Count);
                    Task.Run(() => Serve(socket));
                }
            } catch (SocketException) {} catch (InvalidOperationException) {}
        }, TaskCreationOptions.LongRunning);
    }
    void Serve(TcpClient client) {
        try {
            using (client) using (var stream=client.GetStream()) {
                stream.ReadTimeout=2000;
                if (stream.ReadByte() == -1) return;
                if (Hang) { closed.WaitOne(12000); return; }
                byte[] reject = Encoding.ASCII.GetBytes("HTTP/1.1 403 Forbidden\r\nConnection: close\r\nContent-Length: 0\r\n\r\n");
                stream.Write(reject,0,reject.Length);
            }
        } catch (IOException) {} catch (SocketException) {}
    }
    public void Dispose() {
        closed.Set();
        listener.Stop();
        if (!accept.Wait(5000)) throw new TimeoutException("Fixture did not stop");
    }
}
"@
$server = [VpnHttpFixture]::new()
try {
    $outbound = @{type='http';server='127.0.0.1';server_port=$server.Port}
    $list = @(
        [pscustomobject]@{Id='1'*64;Outbound=$outbound}
        [pscustomobject]@{Id='2'*64;Outbound=@{type='unknown';server='127.0.0.1';server_port=$server.Port}}
    )
    & $latency {
        param($data)
        $valid = Get-VpnTcpEndpoint $data
        if ($valid.Port -ne $data.server_port) { throw 'Wrong TCP provider endpoint.' }
        foreach ($kind in 'tuic','hysteria2','unknown') {
            if (Get-VpnTcpEndpoint @{type=$kind;server='test.invalid';server_port=443}) { throw 'Guessed TCP on an unsupported protocol.' }
        }
        if (Get-VpnTcpEndpoint @{type='vless';server='test.invalid';server_port=443;network='udp'}) { throw 'Guessed TCP on UDP.' }
    } $outbound

    Invoke-ZapretVpnProbeEngines -Operation {
        param($engines)
        $report = [Collections.Generic.List[object]]::new()
        $items = @(Measure-ZapretVpnUrlLatency -Servers $list -Binaries $engines -OnProgress {
            param($done,$total,$result)
            $report.Add($result)
        })
        if ($items.Count -ne 2 -or $items[0].Status -ne 'Unreachable' -or $items[1].Status -ne 'Unsupported' -or
                $server.Count -lt 3 -or $report.Count -ne 2) {
            throw "Incorrect response classification or progress: $($items.Status -join ','), $($server.Count), $($report.Count)"
        }
        if (($report | ConvertTo-Json) -match 'Outbound|127\.0\.0\.1|password|server_port') { throw 'Progress leaked private data.' }
        $server.Hang = $true
        $before = $server.Count
        $clock = [Diagnostics.Stopwatch]::StartNew()
        $items = @(Measure-ZapretVpnUrlLatency -Servers @($list[0]) -TimeoutMs 1400 -Binaries $engines)
        if ($items[0].Status -ne 'Timeout' -or $server.Count -lt ($before+2) -or $clock.ElapsedMilliseconds -gt 4300) {
            throw "Hanging destinations did not share the deadline. $($items[0].Status), $($server.Count - $before) requests, $($clock.ElapsedMilliseconds) ms"
        }
        $before = $server.Count
        $clock.Restart()
        $items = @(Measure-ZapretVpnUrlLatency -Servers @($list[0]) -TimeoutMs 10000 -Binaries $engines -IsCancelled {
            $server.Count -gt $before
        })
        if ($items.Count -or $server.Count -le $before -or $clock.ElapsedMilliseconds -gt 4500) {
            throw "Cancelling a pending request did not release its worker: $($clock.ElapsedMilliseconds) ms."
        }
        'PASS: bulk probe results, shared deadline, loopback and UDP exclusion, private data isolation, active cancellation.'
    }
} finally { $server.Dispose() }

# Test the active branch inside the actual runspace pool. A dummy
# engine refuses to launch a second session and has no access to real profiles.
$fixture = Join-Path ([IO.Path]::GetTempPath()) ('zm-probe-test-'+[guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($fixture)
$fake = Join-Path $fixture 'ZapretManager.VpnEngine.psm1'
$transport = Join-Path $fixture 'ZapretManager.VpnUrlLatency.psm1'
try {
    [IO.File]::Copy((Join-Path $root 'ZapretManager.VpnUrlLatency.psm1'), $transport)
    [IO.File]::WriteAllText($fake, {
        function Get-ZapretManagedVpnState {
            [pscustomobject]@{Running=$true;ProfileId='a'*32;ServerId='b'*64;ProbeSession='12345'}
        }
        function Measure-ZapretActiveVpnLatency {
            param([switch]$Detailed,$Stop,$ExpectedSession)
            if (-not $Detailed -or $Stop.IsCancellationRequested -or $ExpectedSession -ne '12345') {throw 'Expected active session'}
            [pscustomobject]@{ Status='Connected'; Milliseconds=124 }
        }
        function New-ZapretVpnProbeConfiguration { throw 'Duplicate VPN session!' }
    }.ToString())
    $fixtureModule = Import-Module $transport -PassThru -Force
    & $fixtureModule {
        $state = [pscustomobject]@{ProfileId='a'*32;ServerId='b'*64;ProbeSession='12345'}
        $servers = @([pscustomobject]@{Id=$state.ServerId;Outbound=@{}})
        $result = Measure-ZapretVpnUrlLatency -Servers $servers -Binaries @{} -ActiveConnection $state
        if ($result.Status -ne 'Connected' -or $result.Milliseconds -ne 124) {throw 'Did not reuse the active connection'}
        $state.ProbeSession = 'other'
        $result = Measure-ZapretVpnUrlLatency -Servers $servers -Binaries @{} -ActiveConnection $state
        if ($result.Status -ne 'ProbeError' -or $result.Milliseconds) {throw 'Accepted a stale connection'}
    }
    'PASS: active connection re-used in pool, stale measurements discarded.'
} finally {
    [IO.File]::Delete($fake)
    [IO.File]::Delete($transport)
    [IO.Directory]::Delete($fixture)
}
