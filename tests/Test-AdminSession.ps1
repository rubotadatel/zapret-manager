$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$fixture = Join-Path ([IO.Path]::GetTempPath()) ('zm-admin-session-' + [guid]::NewGuid().ToString('N'))
$null = [IO.Directory]::CreateDirectory($fixture)
$harness = @'
using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.IO.Pipes;
using System.Reflection;
using System.Threading;
using System.Threading.Tasks;

internal static partial class Launcher
{
    private static readonly string AppPath = Assembly.GetExecutingAssembly().Location;
    private const string OperationsWorker = "operations", ActionWorker = "action";
    private static int RunWorker(byte[] archive, Dictionary<string,byte[]> files, string script, string[] arguments, string text)
    { throw new Exception("Test must never run an administrative action."); }

    private static void Check(bool success, string message) { if (!success) throw new Exception(message); }
    private static Process Child(string arguments)
    {
        return Process.Start(new ProcessStartInfo(AppPath, arguments) {
            UseShellExecute = false, CreateNoWindow = true, WindowStyle = ProcessWindowStyle.Hidden
        });
    }

    private static int Main(string[] args)
    {
        if (args.Length != 0 && args[0] == "exit") return Int32.Parse(args[1]);
        if (args.Length != 0 && args[0] == "slow-worker") { Thread.Sleep(15000); return 99; }
        if (args.Length != 0 && args[0] == "pipe") {
            using (var pipe = new NamedPipeServerStream(ZapretAdminWire.PipePrefix + args[1], PipeDirection.InOut,
                1, PipeTransmissionMode.Byte, PipeOptions.Asynchronous)) {
                var accepted = pipe.BeginWaitForConnection(null, null);
                using (var wait = accepted.AsyncWaitHandle) {
                    if (!wait.WaitOne(5000)) return 4;
                    pipe.EndWaitForConnection(accepted);
                }
                if (pipe.ReadByte() != ZapretAdminWire.ProtocolVersion) return 2;
                pipe.WriteByte(ZapretAdminWire.ProtocolVersion);
                pipe.Flush();
                if (args.Length > 2 && args[2] == "stall") {
                    using (var input = new BinaryReader(pipe, ZapretAdminWire.Encoding, true)) {
                        if (ZapretAdminWire.ReadFields(input)[0] != "Switch") return 2;
                    }
                    Thread.Sleep(2200);
                    try { pipe.Write(BitConverter.GetBytes(99), 0, 4); }
                    catch (IOException) { }
                    return 0;
                }
                using (var reader = new BinaryReader(pipe, ZapretAdminWire.Encoding, true))
                using (var writer = new BinaryWriter(pipe, ZapretAdminWire.Encoding, true)) {
                    if (args.Length > 2) {
                        if (ZapretAdminWire.ReadFields(reader)[0] != "Switch") return 2;
                        writer.Write(ZapretAdminWire.WorkerTimeout);
                        writer.Flush();
                    }
                    if (ZapretAdminWire.ReadFields(reader)[0] != "fixture") return 2;
                    writer.Write(37);
                    writer.Flush();
                }
            }
            return 0;
        }
        try {
            foreach (int code in new[] {5, 1223, 1260}) {
                using (var session = new ZapretAdminSession(AppPath, opts => { throw new Win32Exception(code); })) {
                    Check(!session.RequestAccessAsync().Result && !session.IsConnected, "Rejected request reported as connected");
                    Check(session.StatusMessage.Contains(code.ToString()), "Windows error was lost");
                }
            }
            foreach (int code in new[] {ZapretAdminWire.OtherAccount, ZapretAdminWire.NotElevated}) {
                using (var session = new ZapretAdminSession(AppPath, opts => Child("exit " + code))) {
                    Check(!session.RequestAccessAsync().Result && !session.IsConnected, "Exited helper accepted");
                    Check(session.StatusMessage.Contains(code == ZapretAdminWire.OtherAccount ? "другой учётной" : "без прав"), "Wrong helper reason");
                }
            }
            int calls = 0;
            using (var entered = new ManualResetEvent(false))
            using (var release = new ManualResetEvent(false))
            using (var session = new ZapretAdminSession(AppPath, opts => {
                Check(opts.UseShellExecute && opts.Verb == "runas" && opts.FileName == AppPath, "Request did not use Windows elevation");
                string[] fields = opts.Arguments.Split(' ');
                Check(fields.Length == 5 && fields[0] == "--admin-session", "Wrong helper arguments");
                if (Interlocked.Increment(ref calls) == 1) {
                    entered.Set();
                    if (!release.WaitOne(5000)) throw new TimeoutException();
                    throw new Win32Exception(1223);
                }
                return Child("pipe " + fields[1]);
            })) {
                var first = session.RequestAccessAsync();
                Check(entered.WaitOne(5000), "Request did not start");
                Check(Object.ReferenceEquals(first, session.RequestAccessAsync()), "Double click launched two requests");
                release.Set();
                Check(!first.Result, "Cancellation reported as success");
                Check(session.RequestAccessAsync().Result && session.IsConnected, "Explicit retry after cancellation failed: " + session.StatusMessage);
                Check(session.RequestAccessAsync().Result && calls == 2, "Connected helper requested access twice");
                Check(session.Begin("fixture", "", "", "", 0, "", "", "").Result == 37, "Connected pipe is unusable");
                Check(SpinWait.SpinUntil(() => !session.IsConnected, 4000), "Exited helper still shows as connected");
                Check(session.RequestAccessAsync().Result && calls == 3, "Reconnect after helper exit failed");
                Check(session.Begin("fixture", "", "", "", 0, "", "", "").Result == 37, "Retry connected to wrong helper");
                session.Dispose();
                Check(!session.RequestAccessAsync().Result && calls == 3, "Closed session opened a prompt");
            }
            foreach (string action in new[] {"Switch", "StartZapret", "StopZapret", "StopBoth", "SelectZapretEngine"}) {
                int limit = ZapretAdminWire.WorkerTimeoutMs(action);
                Check(limit == (action == "SelectZapretEngine" ? 180000 : 70000), "Missing service deadline");
                Check(ZapretAdminWire.ResponseTimeoutMs(action) > limit + 2000, "Reply deadline leaves no cleanup time");
            }
            foreach (string action in new[] {"Autotune", "TestAll", "TestActive", "VpnConnect", "UpdateZapret2"}) {
                Check(ZapretAdminWire.WorkerTimeoutMs(action) == Timeout.Infinite &&
                      ZapretAdminWire.ResponseTimeoutMs(action) == Timeout.Infinite, "Unexpected service deadline");
            }
            bool exited;
            using (var worker = Child("exit 39")) {
                Check(ZapretAdminWire.WaitForWorker(worker,5000,out exited) == 39 && exited, "Normal child exit lost");
            }
            using (var worker = Child("slow-worker")) {
                Check(ZapretAdminWire.WaitForWorker(worker,150,out exited) == 1460 && exited && worker.HasExited,
                    "Hung test worker did not stop");
            }
            using (var session = new ZapretAdminSession(AppPath, opts => Child("pipe " + opts.Arguments.Split(' ')[1] + " worker-timeout"))) {
                Check(session.RequestAccessAsync().Result, "Could not start timeout fixture");
                Check(session.Begin("Switch", "", "", "", 0, "", "", "").Result == 1460 && session.IsConnected, "Worker timeout lost connection");
                Check(session.Begin("fixture", "", "", "", 0, "", "", "").Result == 37, "Helper could not handle next operation");
            }
            int launches = 0;
            Process stalled = null;
            using (var session = new ZapretAdminSession(AppPath, opts => {
                string argsPrefix = "pipe " + opts.Arguments.Split(' ')[1];
                var child = Child(argsPrefix + (Interlocked.Increment(ref launches) == 1 ? " stall" : ""));
                if (launches != 1) return child;
                stalled = child;
                return Process.GetProcessById(child.Id);
            }, action => action == "Switch" ? 300 : Timeout.Infinite)) {
                Check(session.RequestAccessAsync().Result, "Could not start stalled pipe");
                var slow = session.Begin("Switch", "", "", "", 0, "", "", "");
                bool refused = false;
                try { session.Begin("fixture", "", "", "", 0, "", "", ""); }
                catch (InvalidOperationException) { refused = true; }
                Check(refused, "Parallel requests were allowed on one pipe");
                Check(slow.Wait(1400) && slow.Result == 1460 && !session.IsConnected, "IPC deadline left UI waiting");
                Check(session.RequestAccessAsync().Result, "Reconnect after reply timeout failed");
                Check(session.Begin("fixture", "", "", "", 0, "", "", "").Result == 37 && launches == 2, "Old reply reused on fresh pipe");
            }
            using (stalled) {
                Check(stalled.WaitForExit(6000), "Mock server did not exit");
                Check(stalled.ExitCode == 0, "Mock server failed: " + stalled.ExitCode);
            }
            Console.WriteLine("PASS: elevation, retry, worker and IPC timeouts, concurrent request rejection, recovery and cleanup.");
            return 0;
        } catch (Exception error) { Console.Error.WriteLine(error); return 1; }
    }
}
'@
try {
    $src = Join-Path $fixture 'AdminSessionFixture.cs'
    $exe = Join-Path $fixture 'AdminSessionFixture.exe'
    [IO.File]::WriteAllText($src, $harness, [Text.UTF8Encoding]::new($true))
    $compiler = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
    if (-not [IO.File]::Exists($compiler)) { $compiler = Join-Path $env:WINDIR 'Microsoft.NET\Framework\v4.0.30319\csc.exe' }
    & $compiler /nologo /codepage:65001 "/out:$exe" $src (Join-Path $root 'AdminSession.cs')
    if ($LASTEXITCODE -ne 0) { throw 'Fixture compilation failed.' }
    & $exe
    if ($LASTEXITCODE -ne 0) { throw 'Admin session regression test failed.' }
} finally {
    foreach ($name in 'AdminSessionFixture.cs','AdminSessionFixture.exe') {
        $file = Join-Path $fixture $name
        for ($i=0; $i -lt 30 -and [IO.File]::Exists($file); $i++) {
            try { [IO.File]::Delete($file) }
            catch [UnauthorizedAccessException], [IO.IOException] {
                if ($i -eq 29) { throw }
                Start-Sleep -Milliseconds 100
            }
        }
    }
    [IO.Directory]::Delete($fixture)
}
