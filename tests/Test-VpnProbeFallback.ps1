$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0
$project = Split-Path $PSScriptRoot -Parent
Import-Module (Join-Path $project 'ZapretManager.VpnUrlLatency.psm1') -Force
Initialize-VpnUrlTransport

# Reject each SOCKS request locally before DNS. No external network is used.
Add-Type -TypeDefinition @"
using System;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Threading.Tasks;
using System.Collections.Generic;

public sealed class ProbeFixture : IDisposable {
    private readonly TcpListener listener = new TcpListener(IPAddress.Loopback, 0);
    public readonly List<string> Names = new List<string>();
    private readonly Task task;
    public readonly int Port;
    public ProbeFixture(bool deny) {
        listener.Start();
        Port = ((IPEndPoint)listener.LocalEndpoint).Port;
        task = Task.Run(() => {
            try {
                while (true) {
                    using (var client = listener.AcceptTcpClient())
                    using (var stream = client.GetStream())
                    using (var reader = new BinaryReader(stream)) {
                        stream.ReadTimeout = 2500;
                        reader.ReadBytes(3);
                        stream.Write(new byte[]{5,2},0,2);
                        reader.ReadByte();
                        reader.ReadBytes(reader.ReadByte());
                        reader.ReadBytes(reader.ReadByte());
                        if (deny) {
                            Names.Add("denied");
                            stream.Write(new byte[]{1,1},0,2);
                            continue;
                        }
                        stream.Write(new byte[]{1,0},0,2);
                        byte[] connect = reader.ReadBytes(4);
                        if (connect[3] == 3) Names.Add(Encoding.ASCII.GetString(reader.ReadBytes(reader.ReadByte())));
                        else if (connect[3] == 1) Names.Add(new IPAddress(reader.ReadBytes(4)).ToString());
                        else throw new IOException("Unexpected ATYP");
                        if (reader.ReadByte() != 1 || reader.ReadByte() != 187) throw new IOException("Expected port 443");
                        stream.Write(new byte[]{5,5,0,1},0,4);
                    }
                }
            } catch (SocketException) {} catch (InvalidOperationException) {}
        });
    }
    public void Dispose() {
        listener.Stop();
        if (!task.Wait(4000)) throw new TimeoutException("Fixture did not close");
    }
}
"@
$read = [ZapretManager.VpnUrlTransport].GetMethod('ReadHttpResponse', [Reflection.BindingFlags]'Static,NonPublic')
foreach ($reply in "HTTP/1.1 204 No Content`r`n", "HTTP/1.0 200 OK`r`n", "HTTP/1.1 302 Found`r`n",
                    "HTTP/1.1 403 Forbidden`r`n","HTTP/1.1 103 Early Hints`r`n`r`nHTTP/1.1 503 Busy`r`n",
                    "Bad data`r`n","HTTP/1.1 200", "HTTP/1.1 100 Continue`r`n`r`n") {
    $stream=[IO.MemoryStream]::new([Text.Encoding]::ASCII.GetBytes($reply))
    $clock=[Diagnostics.Stopwatch]::StartNew()
    $success=$false
    try { $null=$read.Invoke($null, @($stream,$clock,2000,$clock)); $success=$true }
    catch { if ($_.Exception.GetBaseException() -isnot [IO.IOException]) {throw} }
    finally { $stream.Dispose() }
    if ($success -ne ($reply -match 'HTTP/1\.[01] [2-5]\d\d [^\r\n]*\r\n')) { throw "Status line classification: $reply" }
}
$original = 'https://cp.cloudflare.com/generate_204'
$core = [Diagnostics.Process]::GetCurrentProcess()
try {
    foreach ($case in @(
        @{ Url=$original; Deny=$false; Expected='cp.cloudflare.com,www.gstatic.com,1.1.1.1,www.apple.com' }
        @{ Url='https://test.invalid/'; Deny=$false; Expected='test.invalid' }
        @{ Url=$original; Deny=$true; Expected='denied' }
    )) {
        $peer = [ProbeFixture]::new($case.Deny)
        $failure = $null
        try {
            $null = [ZapretManager.VpnUrlTransport]::Measure($core,$peer.Port,'test','fixture',[uri]$case.Url,2500,2500)
        } catch { $failure = $_.Exception.GetBaseException() }
        finally { $peer.Dispose() }
        $actual = $peer.Names -join ','
        if ($actual -cne $case.Expected) { throw "Expected $($case.Expected), got $actual ($failure)" }
        if (-not $failure -or ($failure -is [ZapretManager.VpnEndpointException]) -eq $case.Deny) {
            throw 'Local and remote failures were not distinguished.'
        }
    }
    'PASS: same-proxy fallback, custom target isolation and local authentication failure.'
} finally { $core.Dispose() }
