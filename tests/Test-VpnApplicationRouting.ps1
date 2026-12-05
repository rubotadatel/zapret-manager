[CmdletBinding()]
param([switch]$Native, [switch]$LocalTraffic)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0
$project = Split-Path $PSScriptRoot -Parent
$profiles = Import-Module (Join-Path $project 'ZapretManager.VpnProfiles.psm1') -Force -PassThru
$engine = Import-Module (Join-Path $project 'ZapretManager.VpnEngine.psm1') -Force -PassThru
$base = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
$tmp = [IO.Directory]::CreateDirectory((Join-Path $base ('vpn-routing-' + [guid]::NewGuid().ToString('N'))))
function Assert([bool]$Ok,[string]$Message) { if (-not $Ok) { throw $Message } }
function Assert-Fails([scriptblock]$Test) { try { & $Test } catch { return }; throw 'Expected the input to be rejected.' }

function Test-LocalProcessRoutes {
    param($Core, $Outbound, $Binary, $Client, $OtherClient)
    # Both destinations and the VPN stand-in stay on loopback. Only the TUN inbound
    # is substituted with SOCKS so native process lookups can run without changing Windows routes.
    $direct = [VpnRoutingFixture]::new('local-direct')
    $proxy = [VpnRoutingFixture]::new('local-vpn')
    try {
        foreach ($mode in 'Include','Exclude') {
            $policy = [pscustomobject]@{ Mode = $mode; Include = @($Client); Exclude = @($Client) }
            $config = & $engine { param($c,$o,$p) New-VpnCoreConfiguration $c $o $p } $Core $Outbound $policy
            $port = [VpnRoutingFixture]::FreePort()
            if ($Core -ceq 'Xray') {
                $config.inbounds = @(@{ listen = '127.0.0.1'; port = $port; protocol = 'socks'; settings = @{ auth = 'noauth'; udp = $false } })
                $config.outbounds[0] = @{ tag = 'vpn'; protocol = 'http'; settings = @{ servers = @(@{ address = '127.0.0.1'; port = $proxy.Port }) } }
            } else {
                $config.inbounds = @(@{ type = 'socks'; listen = '127.0.0.1'; listen_port = $port })
                $config.outbounds[0] = @{ type = 'http'; tag = 'vpn'; server = '127.0.0.1'; server_port = $proxy.Port }
                $config.route.auto_detect_interface = $false
            }
            $process = & $engine { param($b,$config,$core) Invoke-VpnCoreInput $b run $config $core } $Binary $config $Core
            try {
                $ready = $false
                for ($attempt=0; $attempt -lt 35 -and -not $process.HasExited; $attempt++) {
                    $tcp = [Net.Sockets.TcpClient]::new()
                    try { $tcp.Connect('127.0.0.1', $port); $ready = $true; break }
                    catch { Start-Sleep -Milliseconds 120 } finally { $tcp.Dispose() }
                }
                Assert $ready "$Core did not open its loopback SOCKS listener."
                foreach ($path in $Client,$OtherClient) {
                    $info = [Diagnostics.ProcessStartInfo]::new($path)
                    $info.Arguments = "--silent --show-error --max-time 5 --noproxy """" --socks5 127.0.0.1:$port http://127.0.0.1:$($direct.Port)/"
                    $info.UseShellExecute = $false
                    $info.CreateNoWindow = $true
                    $info.RedirectStandardOutput = $true
                    $info.RedirectStandardError = $true
                    $curl = [Diagnostics.Process]::Start($info)
                    try {
                        if (-not $curl.WaitForExit(8000)) { $curl.Kill(); throw 'Local curl test timed out.' }
                        $result = $curl.StandardOutput.ReadToEnd()
                        $detail = $curl.StandardError.ReadToEnd()
                    } finally { $curl.Dispose() }
                    $want = if (($path -ceq $Client) -eq ($mode -ceq 'Include')) { 'local-vpn' } else { 'local-direct' }
                    Assert ($result -ceq $want) "$Core $mode path $path expected $want and received '$result' $detail"
                }
            } finally {
                if (-not $process.HasExited) { $process.Kill(); $null = $process.WaitForExit(4000) }
                $process.Dispose()
            }
        }
    } finally { $direct.Dispose(); $proxy.Dispose() }
}

try {
    & $profiles { param($file) $script:routingTestPath = $file; function script:Get-VpnRoutingFile { $script:routingTestPath } } (Join-Path $tmp.FullName 'routing.json')
    $browser = 'C:\Program Files\Example Browser\браузер.exe'
    $game = 'D:\Game\Game.exe'
    $default = Get-ZapretVpnRouting
    Assert ($default.Mode -ceq 'All' -and $default.Revision -ceq '') 'New and upgraded users should retain full-tunnel mode.'
    $include = Set-ZapretVpnRouting -Mode Include -Include @($browser,$browser) -Exclude @($game) -Revision ''
    Assert ($include.Include.Count -eq 1 -and $include.Exclude.Count -eq 1) 'Distinct lists or deduplication failed.'
    Assert-Fails { Set-ZapretVpnRouting -Mode All -Revision '' }
    Assert-Fails { Set-ZapretVpnRouting -Mode Include -Include @() -Revision $include.Revision }
    foreach ($bad in '..\App.exe','C:\A\..\B.exe','C:\apps\*.exe','\\server\apps\App.exe','C:\apps\app.exe:stream.exe') {
        Assert-Fails { Set-ZapretVpnRouting -Mode Exclude -Exclude @($bad) -Revision $include.Revision }
    }
    $exclude = Set-ZapretVpnRouting -Mode Exclude -Include $include.Include -Exclude $include.Exclude -Revision $include.Revision
    $again = Get-ZapretVpnRouting
    Assert ($again.Mode -ceq 'Exclude' -and $again.Include[0] -ceq $browser -and $again.Exclude[0] -ceq $game) 'Both lists should survive mode switches.'
    $file = Join-Path $tmp.FullName 'routing.json'
    $valid = [IO.File]::ReadAllBytes($file)
    $marker = 'PRIVATE-MARKER-MUST-STAY-IN-TEST-FILE'
    [IO.File]::WriteAllText($file, ('{"Schema":1,"Mode":"'+$marker+'"'))
    try { $null = Get-ZapretVpnRouting; throw 'Corrupt settings accepted.' } catch {
        Assert ($_.Exception.GetBaseException().Message -like 'Не удалось прочитать настройки маршрутизации VPN.*' -and
            $_.Exception.GetBaseException().Message -notlike "*$marker*") 'Corrupt input leaked in the worker error.'
    }
    [IO.File]::WriteAllBytes($file,$valid)
    $link = Join-Path $tmp.FullName 'second-link.json'
    $null = New-Item -ItemType HardLink -Path $link -Target $file -ErrorAction Stop
    try { Assert-Fails { Get-ZapretVpnRouting } } finally { [IO.File]::Delete($link) }
    $junction = Join-Path $tmp.FullName 'junction'
    $other = [IO.Directory]::CreateDirectory((Join-Path $tmp.FullName 'junction-target'))
    [IO.File]::WriteAllBytes((Join-Path $other.FullName 'routing.json'), $valid)
    $null = New-Item -ItemType Junction -Path $junction -Target $other.FullName -ErrorAction Stop
    try {
        & $profiles { param($p) $script:routingTestPath = $p } (Join-Path $junction 'routing.json')
        Assert-Fails { Get-ZapretVpnRouting }
    } finally {
        & $profiles { param($p) $script:routingTestPath = $p } $file
        [IO.Directory]::Delete($junction)
    }
    Assert ((Get-ZapretVpnRouting).Revision -ceq $again.Revision) 'Regular file should remain usable after link rejection.'
    $binaries = @{}
    if ($LocalTraffic) {
        $Native = $true
        Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Threading;
public sealed class VpnRoutingFixture : IDisposable {
    readonly TcpListener listener = new TcpListener(IPAddress.Loopback, 0);
    readonly string marker;
    readonly Thread thread;
    public int Port { get { return ((IPEndPoint)listener.LocalEndpoint).Port; } }
    public static int FreePort() {
        var socket = new TcpListener(IPAddress.Loopback, 0);
        socket.Start();
        try { return ((IPEndPoint)socket.LocalEndpoint).Port; } finally { socket.Stop(); }
    }
    public VpnRoutingFixture(string marker) {
        this.marker = marker;
        listener.Start();
        thread = new Thread(Serve) { IsBackground = true };
        thread.Start();
    }
    static string Request(StreamReader reader) {
        var method = reader.ReadLine() ?? "";
        while (!String.IsNullOrEmpty(reader.ReadLine())) {}
        return method;
    }
    void Serve() {
        for (;;) {
            TcpClient client;
            try { client = listener.AcceptTcpClient(); } catch (SocketException) { return; }
            using (client) try {
                client.ReceiveTimeout = 3000;
                var stream = client.GetStream();
                var read = new StreamReader(stream, Encoding.ASCII);
                var writer = new StreamWriter(stream, Encoding.ASCII);
                writer.NewLine = "\r\n";
                if (Request(read).StartsWith("CONNECT ")) {
                    writer.WriteLine("HTTP/1.1 200 Connection established\r\n");
                    writer.Flush();
                    Request(read);
                }
                writer.Write("HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: " + marker.Length + "\r\n\r\n" + marker);
                writer.Flush();
            } catch (IOException) {}
        }
    }
    public void Dispose() { listener.Stop(); thread.Join(4000); }
}
'@
        $systemClient = Get-ZapretVpnApplicationPath (Get-Command curl.exe -CommandType Application | Select-Object -First 1).Source
        Assert ((Get-ZapretVpnApplicationPath $systemClient.ToLowerInvariant()) -ceq $systemClient) 'Picker must canonicalize alternate casing.'
        $otherClient = Join-Path $tmp.FullName 'second-curl.exe'
        Copy-Item -LiteralPath $systemClient -Destination $otherClient
    }
    if ($Native) {
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $assets = (Get-Content (Join-Path $project 'offline-assets/OfflineAssets.json') -Raw -Encoding UTF8 | ConvertFrom-Json).Assets
        foreach ($core in 'SingBox','Xray') {
            $zip = Join-Path (Join-Path $project 'offline-assets') $assets.$core.FileName
            Assert ((Get-FileHash $zip).Hash -ieq $assets.$core.Sha256) "Unexpected $core archive."
            $target = Join-Path $tmp.FullName $core
            [IO.Compression.ZipFile]::ExtractToDirectory($zip, $target)
            $name = if ($core -eq 'Xray') { 'xray.exe' } else { 'sing-box.exe' }
            $binaries[$core] = (Get-ChildItem -LiteralPath $target -Filter $name -Recurse -File).FullName
        }
    }
    foreach ($core in 'SingBox','Xray') {
        $outbound = @{ type = 'vless'; server = '192.0.2.1'; server_port = 443; uuid = '072e7993-d83b-4c52-9368-435990e87305'; tls = @{ enabled = $true; server_name = 'example.org' } }
        if ($core -ceq 'Xray') { $outbound.transport = @{ type = 'xhttp' }; $outbound.encryption = 'none' }
        foreach ($policy in $default,$include,$exclude) {
            $config = & $engine { param($c,$o,$p) New-VpnCoreConfiguration $c $o $p } $core $outbound $policy
            if ($Native) { Assert (Test-ZapretVpnEngineConfiguration -Binary $binaries[$core] -Core $core -Outbound $outbound -Routing $policy) "$core config check" }
            if ($policy.Mode -ceq 'All') { Assert ($config.outbounds.Count -eq 1) 'Legacy full tunnel changed.'; continue }
            $expectedTarget = if ($policy.Mode -ceq 'Include') { 'vpn' } else { 'direct' }
            $file = $policy.($policy.Mode)[0]
            if ($core -ceq 'Xray') {
                $rules = $config.routing.rules
                Assert ($config.outbounds[0].tag -ceq 'vpn' -and $config.outbounds[1].protocol -ceq 'freedom') 'Xray default and physical outbounds.'
                Assert ($rules[0].port -eq 53 -and $rules[0].outboundTag -ceq 'vpn') 'Xray shared DNS.'
                Assert ($rules[1].process[0] -ceq $file.Replace('\','/') -and $rules[1].outboundTag -ceq $expectedTarget) 'Wrong Xray application route.'
                if ($policy.Mode -ceq 'Include') { Assert ('C:/' -in $rules[2].process -and 'D:/' -in $rules[2].process -and $rules[2].outboundTag -ceq 'direct') 'Known unlisted Xray apps should use direct.' }
            } else {
                $rules = $config.route.rules
                Assert ($config.route.final -ceq 'vpn' -and $config.outbounds[1].type -ceq 'direct') 'sing-box default and physical outbounds.'
                Assert ($rules[0].port -eq 53 -and $rules[0].action -ceq 'hijack-dns' -and $config.dns.final -ceq 'tunneled-dns') 'sing-box shared DNS.'
                Assert ($rules[1].process_path[0] -ceq $file -and $rules[1].outbound -ceq $expectedTarget) 'Wrong sing-box application route.'
                if ($policy.Mode -ceq 'Include') { Assert ($rules[2].process_path_regex[0] -ceq '.+' -and $rules[2].outbound -ceq 'direct') 'Known unlisted sing-box apps should use direct.' }
            }
        }
        if ($LocalTraffic) { Test-LocalProcessRoutes $core $outbound $binaries[$core] $systemClient $otherClient }
        $probe = New-ZapretVpnProbeConfiguration -Outbound $outbound -Port 25055 -Username probe -Password probe-pass
        Assert ($probe.Configuration.outbounds.Count -eq 1 -and ($probe.Configuration | ConvertTo-Json -Depth 14) -notmatch 'process_path|"process"\s*:') 'Latency probes must always use the selected VPN.'
    }
    if ($LocalTraffic) { 'PASS: both native cores routed two real EXE clients over loopback in both split modes.' }
    'PASS: modes, storage, validation, concurrency, both native config formats, shared DNS, default route and isolated URL probes.'
} finally {
    if ($tmp.Parent.FullName -ieq $base -and $tmp.Name -match '^vpn-routing-[a-f0-9]{32}$') { Remove-Item -LiteralPath $tmp.FullName -Recurse -Force }
}
