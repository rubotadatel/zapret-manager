[CmdletBinding()]
param()

# powershell.exe and a standalone Framework EXE do not necessarily have the
# same TLS defaults. Exercise the real module in the latter, without a network.
Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
$project = Split-Path -Parent $PSScriptRoot
$engine = Join-Path $project 'ZapretManager.VpnEngine.psm1'
$csc = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
if (-not [IO.File]::Exists($csc)) { $csc = Join-Path $env:WINDIR 'Microsoft.NET\Framework\v4.0.30319\csc.exe' }
$automation = Join-Path $env:WINDIR 'Microsoft.NET\assembly\GAC_MSIL\System.Management.Automation\v4.0_3.0.0.0__31bf3856ad364e35\System.Management.Automation.dll'
$fixture = Join-Path ([IO.Path]::GetTempPath()) ('zm-hosted-tls-' + [guid]::NewGuid().ToString('N'))
$source = Join-Path $fixture 'HostedProbe.cs'
$executable = Join-Path $fixture 'HostedProbe.exe'
$harness = @'
using System;
using System.IO;
using System.Management.Automation;
using System.Management.Automation.Runspaces;
using System.Net.Security;
using System.Reflection;
using System.Security.Authentication;
using System.Threading;
using System.Threading.Tasks;

public static class HostedProbe {
    // Record the ClientHello, then act as a peer that immediately closes.
    private sealed class Peer : MemoryStream {
        public override int Read(byte[] buffer, int offset, int count) { return 0; }
    }

    private static void VerifyHello(MethodInfo start) {
        const string host = "example.org";
        using (var peer = new Peer())
        using (var tls = new SslStream(peer, true)) {
            Task handshake = start == null
                ? tls.AuthenticateAsClientAsync(host, null, SslProtocols.None, false)
                : (Task)start.Invoke(null, new object[] { tls, host });
            if (!((IAsyncResult)handshake).AsyncWaitHandle.WaitOne(5000))
                throw new TimeoutException("TLS handshake stalled.");
            try {
                handshake.GetAwaiter().GetResult();
                throw new InvalidOperationException("Unexpected success without a server.");
            } catch (IOException) {
                // Expected EOF. It only counts if a TLS ClientHello was sent.
            }
            byte[] sent = peer.ToArray();
            if (sent.Length < 10 || sent[0] != 22 || sent[1] != 3 || sent[5] != 1)
                throw new InvalidDataException("No TLS ClientHello was written.");
        }
    }

    public static string Check(Type transport) {
        bool legacy = false;
        try { VerifyHello(null); }
        catch (ArgumentException) { legacy = true; }
        MethodInfo start = transport.GetMethod("StartTls", BindingFlags.NonPublic | BindingFlags.Static,
            null, new Type[] { typeof(SslStream), typeof(string) }, null);
        if (start == null) throw new MissingMethodException(transport.FullName, "StartTls");
        VerifyHello(start);
        return legacy ? "legacy Framework (None rejected)" : "system TLS defaults";
    }

    [STAThread]
    public static int Main(string[] args) {
        try {
            string modules = Path.Combine(Environment.SystemDirectory, "WindowsPowerShell", "v1.0", "Modules");
            Environment.SetEnvironmentVariable("PSModulePath", modules);
            var settings = InitialSessionState.CreateDefault2();
            settings.ExecutionPolicy = Microsoft.PowerShell.ExecutionPolicy.Bypass;
            settings.ImportPSModule(new[] { Path.Combine(modules, "Microsoft.PowerShell.Utility", "Microsoft.PowerShell.Utility.psd1") });
            using (var session = RunspaceFactory.CreateRunspace(settings))
            using (var shell = PowerShell.Create()) {
                session.ApartmentState = ApartmentState.STA;
                session.ThreadOptions = PSThreadOptions.UseCurrentThread;
                session.Open();
                shell.Runspace = session;
                shell.AddScript(@"
                    param($engine)
                    $ErrorActionPreference='Stop'
                    Import-Module $engine
                    $child = [PowerShell]::Create()
                    try {
                        $null = $child.AddCommand('Import-Module').AddParameter('Name', $engine).AddParameter('ErrorAction','Stop')
                        $null = $child.AddStatement().AddScript({
                            $ErrorActionPreference='Stop'
                            & (Get-Module ZapretManager.VpnEngine) {
                                Initialize-VpnSwitchTransport
                                [HostedProbe]::Check([ZapretManager.VpnUrlTransport])
                            }
                        })
                        $handle = $child.BeginInvoke()
                        $child.EndInvoke($handle)
                        if ($child.HadErrors) { throw $child.Streams.Error[0] }
                    } finally { $child.Dispose() }
                ").AddArgument(args[0]);
                var result = shell.Invoke();
                if (shell.HadErrors) throw shell.Streams.Error[0].Exception;
                if (result.Count != 1) throw new InvalidOperationException("Missing probe result.");
                Console.WriteLine("PASS: hosted asynchronous VPN probe sent a TLS ClientHello on " + result[0]);
                return 0;
            }
        } catch (Exception error) {
            Console.Error.WriteLine(error.GetBaseException().Message);
            return 1;
        }
    }
}
'@

$null = [IO.Directory]::CreateDirectory($fixture)
try {
    [IO.File]::WriteAllText($source, $harness, [Text.UTF8Encoding]::new($true))
    & $csc /nologo /platform:anycpu /codepage:65001 "/reference:$automation" "/out:$executable" $source
    if ($LASTEXITCODE) { throw 'Hosted TLS fixture compilation failed.' }
    & $executable $engine
    if ($LASTEXITCODE) { throw 'Hosted TLS probe did not start.' }
} finally {
    [IO.File]::Delete($source)
    [IO.File]::Delete($executable)
    [IO.Directory]::Delete($fixture)
}
