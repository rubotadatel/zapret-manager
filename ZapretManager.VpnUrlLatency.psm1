Set-StrictMode -Version 2.0

function Initialize-VpnUrlTransport {
    if ('ZapretManager.VpnUrlTransport' -as [type]) { return }
    Add-Type -TypeDefinition @'
using System;
using System.Diagnostics;
using System.IO;
using System.Net;
using System.Net.Security;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Security.Authentication;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;

namespace ZapretManager {
    // Do not mistake local startup, owner or SOCKS authentication failures
    // for an unavailable HTTPS target. Never echo proxy credentials to the UI.
    public sealed class VpnEndpointException : IOException {
        public readonly bool TimedOut;
        public VpnEndpointException(bool timedOut) : base("VPN HTTPS probe failed.") { TimedOut = timedOut; }
    }

    public static class VpnUrlTransport {
        private const int IPv4 = 2, OwnerPidAll = 5, BufferTooSmall = 122;
        private const int Listening = 2, Established = 5, RowSize = 24;
        private static readonly int Loopback = BitConverter.ToInt32(IPAddress.Loopback.GetAddressBytes(), 0);

        [DllImport("iphlpapi.dll")]
        private static extern uint GetExtendedTcpTable(
            IntPtr table, ref int size, [MarshalAs(UnmanagedType.Bool)] bool sort, int family, int tableClass, uint reserved);

        private static int ReadPort(IntPtr table, int offset) {
            return (Marshal.ReadByte(table, offset) << 8) | Marshal.ReadByte(table, offset + 1);
        }

        // Verify the actual accepted loopback TCP connection, as well as the initial listener.
        private static int FindOwner(int port, int peerPort) {
            int length = 0;
            if (GetExtendedTcpTable(IntPtr.Zero, ref length, false, IPv4, OwnerPidAll, 0) != BufferTooSmall)
                throw new IOException("Unable to verify socket ownership.");
            for (int attempt = 0; attempt < 3 && length >= 4 && length <= 16 * 1024 * 1024; attempt++) {
                var table = Marshal.AllocHGlobal(length);
                int allocated = length;
                try {
                    uint error = GetExtendedTcpTable(table, ref length, false, IPv4, OwnerPidAll, 0);
                    if (error == BufferTooSmall) continue;
                    if (error != 0) break;
                    int count = Marshal.ReadInt32(table);
                    if (count < 0 || count > (allocated - 4) / RowSize) break;
                    for (int row = 0; row < count; row++) {
                        int offset = 4 + row * RowSize;
                        int state = Marshal.ReadInt32(table, offset);
                        if (state != (peerPort == 0 ? Listening : Established) ||
                            Marshal.ReadInt32(table, offset + 4) != Loopback || ReadPort(table, offset + 8) != port)
                            continue;
                        if (peerPort != 0 &&
                            (Marshal.ReadInt32(table, offset + 12) != Loopback || ReadPort(table, offset + 16) != peerPort))
                            continue;
                        return Marshal.ReadInt32(table, offset + 20);
                    }
                    return 0;
                } finally {
                    Marshal.FreeHGlobal(table);
                }
            }
            throw new IOException("Unable to verify socket ownership.");
        }

        private static int Remaining(Stopwatch deadline, int budget) {
            int remaining = budget - (int)deadline.ElapsedMilliseconds;
            if (remaining <= 0) throw new TimeoutException();
            return remaining;
        }

        private static void Wait(Task task, Stopwatch deadline, int budget) {
            if (!task.Wait(Remaining(deadline, budget))) throw new TimeoutException();
        }

        private static void WaitForOwner(Process core, int port, int peerPort, Stopwatch deadline, int budget) {
            while (true) {
                try {
                    if (core.HasExited) throw new IOException("The VPN core stopped.");
                } catch (System.ComponentModel.Win32Exception error) {
                    // A standard user can enumerate the sockets of an elevated
                    // helper even when Windows denies opening a wait handle.
                    if (error.NativeErrorCode != 5) throw;
                }
                int owner = FindOwner(port, peerPort);
                if (owner == core.Id) return;
                if (owner != 0) throw new IOException("The loopback connection belongs to another process.");
                Thread.Sleep(Math.Min(20, Remaining(deadline, budget)));
            }
        }

        private static void Write(Stream stream, byte[] bytes, Stopwatch deadline, int budget) {
            Wait(stream.WriteAsync(bytes, 0, bytes.Length), deadline, budget);
        }

        private static byte[] ReadExactly(Stream stream, int length, Stopwatch deadline, int budget) {
            byte[] bytes = new byte[length];
            int offset = 0;
            while (offset < bytes.Length) {
                Task<int> next = stream.ReadAsync(bytes, offset, bytes.Length - offset);
                Wait(next, deadline, budget);
                int count = next.Result;
                if (count == 0) throw new EndOfStreamException();
                offset += count;
            }
            return bytes;
        }

        private static void AuthenticateProxy(Stream stream, string user, string password, Stopwatch deadline, int budget) {
            Write(stream, new byte[] { 5, 1, 2 }, deadline, budget);
            byte[] method = ReadExactly(stream, 2, deadline, budget);
            if (method[0] != 5 || method[1] != 2) throw new IOException("The SOCKS proxy did not require authentication.");
            byte[] name = Encoding.ASCII.GetBytes(user), secret = Encoding.ASCII.GetBytes(password);
            byte[] login = new byte[3 + name.Length + secret.Length];
            login[0] = 1;
            login[1] = (byte)name.Length;
            Buffer.BlockCopy(name, 0, login, 2, name.Length);
            login[2 + name.Length] = (byte)secret.Length;
            Buffer.BlockCopy(secret, 0, login, 3 + name.Length, secret.Length);
            try {
                Write(stream, login, deadline, budget);
                byte[] accepted = ReadExactly(stream, 2, deadline, budget);
                if (accepted[0] != 1 || accepted[1] != 0) throw new IOException("SOCKS authentication failed.");
            } finally {
                Array.Clear(secret, 0, secret.Length);
                Array.Clear(login, 0, login.Length);
            }
        }

        private static void ConnectProxy(Stream stream, Uri target, Stopwatch deadline, int budget) {
            // The final standard attempt can work even if the remote resolver
            // cannot resolve either site. TLS still validates the original name.
            bool fixedIp = target.AbsoluteUri == "https://cloudflare-dns.com/";
            byte[] host = fixedIp ? new byte[] {1,1,1,1} : Encoding.ASCII.GetBytes(target.IdnHost);
            int offset = fixedIp ? 4 : 5;
            byte[] request = new byte[offset + host.Length + 2];
            request[0] = 5;
            request[1] = 1;
            request[3] = fixedIp ? (byte)1 : (byte)3;
            if (!fixedIp) request[4] = (byte)host.Length;
            Buffer.BlockCopy(host, 0, request, offset, host.Length);
            request[offset + host.Length] = (byte)(target.Port >> 8);
            request[offset + host.Length + 1] = (byte)target.Port;
            Write(stream, request, deadline, budget);
            byte[] reply = ReadExactly(stream, 4, deadline, budget);
            if (reply[0] != 5 || reply[1] != 0 || reply[2] != 0) throw new IOException("The SOCKS proxy could not connect.");
            int addressLength;
            switch (reply[3]) {
                case 1: addressLength = 4; break;
                case 3: addressLength = ReadExactly(stream, 1, deadline, budget)[0]; break;
                case 4: addressLength = 16; break;
                default: throw new IOException("The SOCKS proxy returned an invalid address type.");
            }
            ReadExactly(stream, addressLength + 2, deadline, budget);
        }

        private static double ReadHttpResponse(Stream tls, Stopwatch deadline, int budget, Stopwatch measured) {
            var header = new StringBuilder();
            var buffer = new byte[1024];
            double firstByte = 0;
            int total = 0;
            while (total < 16384) {
                Task<int> read = tls.ReadAsync(buffer, 0, buffer.Length);
                Wait(read, deadline, budget);
                int length = read.Result;
                if (length == 0) break;
                if (header.Length == 0) firstByte = measured.Elapsed.TotalMilliseconds;
                total += length;
                header.Append(Encoding.ASCII.GetString(buffer, 0, length));
                while (true) {
                    string text = header.ToString();
                    if (text.IndexOf("\r\n", StringComparison.Ordinal) < 0) break;
                    // A valid final status, including a redirect or HTTP error,
                    // proves the TLS peer replied. Do not follow redirects.
                    if (Regex.IsMatch(text, @"^HTTP/1\.[01] [2-5]\d\d(?:[ \t][^\r\n]*)?\r\n")) return firstByte;
                    if (!Regex.IsMatch(text, @"^HTTP/1\.[01] 1\d\d(?:[ \t][^\r\n]*)?\r\n"))
                        throw new IOException("Malformed HTTPS response.");
                    int end = text.IndexOf("\r\n\r\n", StringComparison.Ordinal);
                    if (end < 0) break;
                    header.Remove(0, end + 4);
                }
            }
            throw new IOException("Missing final HTTPS response.");
        }

        public static void VerifyListener(Process core, int port, int timeoutMs) {
            WaitForOwner(core, port, 0, Stopwatch.StartNew(), timeoutMs);
        }

        // The OS may reuse a local port between requests. Authenticate the actual
        // accepted socket by PID before sending the controller's bearer token.
        public static string Selector(Process core, int port, string token, string slot) {
            const int timeoutMs = 3500;
            var deadline = Stopwatch.StartNew();
            WaitForOwner(core, port, 0, deadline, timeoutMs);
            using (var client = new TcpClient(AddressFamily.InterNetwork)) {
                Wait(client.ConnectAsync(IPAddress.Loopback, port), deadline, timeoutMs);
                WaitForOwner(core, port, ((IPEndPoint)client.Client.LocalEndPoint).Port, deadline, timeoutMs);
                using (var stream = client.GetStream()) {
                    string body = String.IsNullOrEmpty(slot) ? "" : "{\"name\":\"" + slot + "\"}";
                    string method = body.Length == 0 ? "GET" : "PUT";
                    string request = method + " /proxies/vpn HTTP/1.0\r\nHost: 127.0.0.1:" + port +
                        "\r\nAuthorization: Bearer " + token +
                        "\r\nConnection: close\r\nContent-Type: application/json\r\nContent-Length: " + body.Length + "\r\n\r\n" + body;
                    Write(stream, Encoding.ASCII.GetBytes(request), deadline, timeoutMs);
                    var bytes = new byte[16384];
                    int length = 0;
                    while (length < bytes.Length) {
                        Task<int> next = stream.ReadAsync(bytes, length, bytes.Length - length);
                        Wait(next, deadline, timeoutMs);
                        if (next.Result == 0) break;
                        length += next.Result;
                    }
                    string response = Encoding.UTF8.GetString(bytes, 0, length);
                    int offset = response.IndexOf("\r\n\r\n", StringComparison.Ordinal);
                    if (offset < 0 || !Regex.IsMatch(response, @"^HTTP/1\.[01] 20[04] "))
                        throw new IOException("The VPN selector rejected the request.");
                    return response.Substring(offset + 4);
                }
            }
        }

        private static Task StartTls(SslStream tls, string host) {
            // .NET Framework hosts without a target-framework declaration may
            // reject None synchronously before writing the first TLS packet.
            try { return tls.AuthenticateAsClientAsync(host, null, SslProtocols.None, false); }
            catch (ArgumentException) {
                return tls.AuthenticateAsClientAsync(host, null, SslProtocols.Tls12, false);
            }
        }

        public static double Measure(Process core, int port, string user, string password, Uri target, int startupMs, int timeoutMs) {
            try { return MeasureSite(core, port, user, password, target, startupMs, timeoutMs); }
            catch (VpnEndpointException) {
                // Retry only the standard target. Start a fresh authenticated
                // SOCKS connection via the same core and restart the timer.
                if (target.AbsoluteUri != "https://cp.cloudflare.com/generate_204") throw;
                try {
                    return MeasureSite(core, port, user, password, new Uri("https://www.gstatic.com/generate_204"), startupMs, Math.Min(4500, timeoutMs));
                } catch (VpnEndpointException) {
                    return MeasureSite(core, port, user, password, new Uri("https://cloudflare-dns.com/"), startupMs, Math.Min(3500, timeoutMs));
                }
            }
        }

        private static double MeasureSite(Process core, int port, string user, string password, Uri target, int startupMs, int timeoutMs) {
            var startup = Stopwatch.StartNew();
            WaitForOwner(core, port, 0, startup, startupMs);
            using (var client = new TcpClient(AddressFamily.InterNetwork)) {
                client.NoDelay = true;
                Wait(client.ConnectAsync(IPAddress.Loopback, port), startup, startupMs);
                WaitForOwner(core, port, ((IPEndPoint)client.Client.LocalEndPoint).Port, startup, startupMs);
                using (var stream = client.GetStream()) {
                    var deadline = Stopwatch.StartNew();
                    AuthenticateProxy(stream, user, password, deadline, timeoutMs);
                    try {
                        var measured = Stopwatch.StartNew();
                        ConnectProxy(stream, target, deadline, timeoutMs);
                        using (var tls = new SslStream(stream, false)) {
                            Wait(StartTls(tls, target.IdnHost), deadline, timeoutMs);
                            string request = "GET " + target.PathAndQuery + " HTTP/1.1\r\nHost: " + target.Authority +
                                "\r\nUser-Agent: ZapretManager\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\n";
                            Write(tls, Encoding.ASCII.GetBytes(request), deadline, timeoutMs);
                            return ReadHttpResponse(tls, deadline, timeoutMs, measured);
                        }
                    } catch (Exception error) {
                        var cause = error.GetBaseException();
                        var socket = cause as SocketException;
                        if (cause is TimeoutException || (socket != null && socket.SocketErrorCode == SocketError.TimedOut))
                            throw new VpnEndpointException(true);
                        if (cause is IOException || cause is AuthenticationException || socket != null)
                            throw new VpnEndpointException(false);
                        throw;
                    }
                }
            }
        }
    }
}
'@
}

function Measure-ZapretVpnUrlLatency {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Servers,
        [Parameter(Mandatory)][Collections.IDictionary]$Binaries,
        [uri]$ProbeUri = 'https://cp.cloudflare.com/generate_204',
        [ValidateRange(500, 15000)][int]$TimeoutMs = 6500,
        [ValidateRange(1, 4)][int]$ThrottleLimit = 4,
        [scriptblock]$OnProgress
    )

    if ($Servers.Count -eq 0) { return }
    if ($Servers.Count -gt 500) { throw 'More than 500 VPN latency targets were supplied.' }
    if (-not $ProbeUri.IsAbsoluteUri -or $ProbeUri.Scheme -ne 'https' -or $ProbeUri.UserInfo -or $ProbeUri.Fragment -or
        $ProbeUri.HostNameType -ne 'Dns' -or [Text.Encoding]::ASCII.GetByteCount($ProbeUri.IdnHost) -gt 255) {
        throw 'The VPN latency endpoint must be an HTTPS URL with a DNS hostname.'
    }

    $records = @(foreach ($server in $Servers) {
        if ($server -is [Collections.IDictionary]) {
            $id = [string]$server['Id']
            $outbound = $server['Outbound']
        } else {
            $id = [string]$server.Id
            $outbound = $server.Outbound
        }
        if ($id -notmatch '^[a-f0-9]{64}$') { throw 'A VPN server ID is invalid.' }
        [pscustomobject]@{ Id = $id; Outbound = $outbound; Result = $null }
    })
    Initialize-VpnUrlTransport
    $state = [Management.Automation.Runspaces.InitialSessionState]::CreateDefault()
    $state.ImportPSModule([string[]]@((Join-Path $PSScriptRoot 'ZapretManager.VpnEngine.psm1')))

    $probe = {
        param($Outbound, [Collections.IDictionary]$Engines, [uri]$Url, [int]$BudgetMs)

        $ErrorActionPreference = 'Stop'
        $reservation = $process = $bytes = $null
        $milliseconds = $null
        $status = 'Unsupported'
        try {
            if ($null -eq $Outbound) { throw 'Empty outbound.' }
            $status = 'ProbeError'
            $reservation = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
            $reservation.ExclusiveAddressUse = $true
            $reservation.Start()
            $port = $reservation.LocalEndpoint.Port
            $name = [guid]::NewGuid().ToString('N')
            $password = [guid]::NewGuid().ToString('N')
            $status = 'Unsupported'
            $prepared = New-ZapretVpnProbeConfiguration -Outbound $Outbound -Port $port -Username $name -Password $password
            if ($prepared.Core -notin 'SingBox', 'Xray') { throw 'Unsupported VPN core.' }
            $binary = [string]$Engines[$prepared.Core]
            if (-not $binary -or -not [IO.Path]::IsPathRooted($binary) -or -not [IO.File]::Exists($binary)) {
                throw 'The VPN core is unavailable.'
            }
            $json = $prepared.Configuration | ConvertTo-Json -Depth 30 -Compress -WarningAction Stop
            $bytes = [Text.UTF8Encoding]::new($false).GetBytes($json)
            if ($bytes.Length -gt 512KB) { throw 'The VPN probe configuration is too large.' }

            $status = 'ProbeError'
            $start = [Diagnostics.ProcessStartInfo]::new()
            $start.FileName = $binary
            $start.WorkingDirectory = [IO.Path]::GetDirectoryName($binary)
            $start.Arguments = if ($prepared.Core -eq 'Xray') { 'run -c stdin: -format json' } else { 'run -c stdin' }
            $start.UseShellExecute = $false
            $start.CreateNoWindow = $true
            $start.RedirectStandardInput = $true
            $start.RedirectStandardOutput = $true
            $start.RedirectStandardError = $true
            $startup = [Diagnostics.Stopwatch]::StartNew()
            $reservation.Stop()
            $reservation = $null
            $process = [Diagnostics.Process]::Start($start)
            $null = $process.StandardOutput.BaseStream.CopyToAsync([IO.Stream]::Null)
            $null = $process.StandardError.BaseStream.CopyToAsync([IO.Stream]::Null)
            $write = $process.StandardInput.BaseStream.WriteAsync($bytes, 0, $bytes.Length)
            $remaining = 3500 - [int]$startup.ElapsedMilliseconds
            if ($remaining -le 0 -or -not $write.Wait($remaining)) { throw [TimeoutException]::new() }
            $process.StandardInput.BaseStream.Close()
            [Array]::Clear($bytes, 0, $bytes.Length)
            $bytes = $null
            $remaining = 3500 - [int]$startup.ElapsedMilliseconds
            if ($remaining -le 0) { throw [TimeoutException]::new() }
            $elapsed = [ZapretManager.VpnUrlTransport]::Measure($process, $port, $name, $password, $Url, $remaining, $BudgetMs)
            $milliseconds = if ($elapsed -lt 1) { 0 } else { [int][Math]::Round($elapsed, [MidpointRounding]::AwayFromZero) }
            $status = 'Connected'
        } catch {
            $reason = $_.Exception.GetBaseException()
            if ($reason -is [ZapretManager.VpnEndpointException]) {
                $status = if ($reason.TimedOut) { 'Timeout' } else { 'Unreachable' }
            }
        } finally {
            if ($null -ne $reservation) { $reservation.Stop() }
            if ($null -ne $bytes) { [Array]::Clear($bytes, 0, $bytes.Length) }
            if ($null -ne $process) {
                try {
                    if (-not $process.HasExited) { $process.Kill() }
                    $null = $process.WaitForExit(1500)
                } catch {
                    # The child may have exited between the check and Kill.
                } finally {
                    $process.Dispose()
                }
            }
        }
        [pscustomobject]@{ Milliseconds = $milliseconds; Status = $status }
    }

    $active = [Collections.Generic.List[object]]::new()
    $pool = [runspacefactory]::CreateRunspacePool(1, $ThrottleLimit, $state, $Host)
    $next = 0
    $completed = 0
    try {
        $pool.Open()
        while ($completed -lt $records.Count) {
            while ($next -lt $records.Count -and $active.Count -lt $ThrottleLimit) {
                $worker = [powershell]::Create()
                $entry = [pscustomobject]@{ Record = $records[$next]; Worker = $worker; Handle = $null }
                $active.Add($entry)
                $worker.RunspacePool = $pool
                $null = $worker.AddScript($probe.ToString()).AddArgument($entry.Record.Outbound)
                $null = $worker.AddArgument($Binaries).AddArgument($ProbeUri).AddArgument($TimeoutMs)
                $entry.Handle = $worker.BeginInvoke()
                $next++
            }
            $previous = $completed
            for ($index = $active.Count - 1; $index -ge 0; $index--) {
                $entry = $active[$index]
                if (-not $entry.Handle.IsCompleted) { continue }
                try {
                    $entry.Record.Result = $entry.Worker.EndInvoke($entry.Handle) | Select-Object -First 1
                } catch {
                    # A failed invocation must never expose the private VPN settings.
                } finally {
                    $entry.Worker.Dispose()
                    $active.RemoveAt($index)
                    $completed++
                }
            }
            if ($completed -eq $previous) { Start-Sleep -Milliseconds 40 }
            elseif ($OnProgress) {
                try { & $OnProgress $completed $records.Count | Out-Null } catch { }
            }
        }
        foreach ($record in $records) {
            $measurement = $record.Result
            [pscustomobject]@{
                Id = $record.Id
                Milliseconds = if ($measurement) { $measurement.Milliseconds } else { $null }
                Status = if ($measurement) { $measurement.Status } else { 'ProbeError' }
            }
        }
    } finally {
        foreach ($entry in $active) { $entry.Worker.Dispose() }
        $pool.Dispose()
    }
}

Export-ModuleMember -Function Measure-ZapretVpnUrlLatency, Initialize-VpnUrlTransport
