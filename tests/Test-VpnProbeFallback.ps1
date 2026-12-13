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
                        reader.ReadBytes(4);
                        Names.Add(Encoding.ASCII.GetString(reader.ReadBytes(reader.ReadByte())));
                        reader.ReadBytes(2);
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
$original = 'https://cp.cloudflare.com/generate_204'
$core = [Diagnostics.Process]::GetCurrentProcess()
try {
    foreach ($case in @(
        @{ Url=$original; Deny=$false; Expected='cp.cloudflare.com,www.gstatic.com' }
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
