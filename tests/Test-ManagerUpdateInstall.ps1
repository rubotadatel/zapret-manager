$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$fixture = Join-Path ([IO.Path]::GetTempPath()) ('zm-manager-update-' + [guid]::NewGuid().ToString('N'))
$null = [IO.Directory]::CreateDirectory($fixture)
$source = @'
using System;
using System.Diagnostics;
using System.IO;
using System.Reflection;
using System.Security.Cryptography;
using System.Threading;
[assembly: AssemblyTitle("Zapret Manager")]
[assembly: AssemblyProduct("Zapret Manager")]
[assembly: AssemblyVersion("VERSION.0")]
[assembly: AssemblyFileVersion("VERSION.0")]
internal static class UpdateFixture {
    static int Main(string[] args) {
        string path = Assembly.GetExecutingAssembly().Location;
        string dir = Path.GetDirectoryName(path);
        if (args[0] == "--apply-update") {
            try { return ZapretUpdateApply.Run(path, args); }
            catch (Exception error) {
                File.WriteAllText(Path.Combine(Path.GetDirectoryName(dir), "apply-error.txt"), error.Message);
                return 1;
            }
        }
        if (args[0] == "--validate") return File.Exists(Path.Combine(dir,"fail-validation")) ? 8 : 0;
        if (args[0] == "--after-update") {
            File.WriteAllText(Path.Combine(dir,"restarted.txt"), Assembly.GetExecutingAssembly().GetName().Version.ToString());
            return 0;
        }
        if (args[0] == "--transfer-tests") {
            int calls = 0;
            using (var output = new MemoryStream()) {
                ZapretUpdateDownload.TransferWithRetry(output, CancellationToken.None, () => {
                    calls++;
                    if (calls == 1) {
                        output.WriteByte(70);
                        throw new ZapretUpdateDownload.NetworkFailure("temporary", true);
                    }
                    output.WriteByte(71);
                });
                if (calls != 2 || output.Length != 1 || output.ToArray()[0] != 71) return 3;
                foreach (string kind in new[]{"permanent","mismatch","disk","repeated","cancelled"}) {
                    calls = 0;
                    using (var cancel = new CancellationTokenSource()) {
                        try {
                            ZapretUpdateDownload.TransferWithRetry(output, cancel.Token, () => {
                                calls++;
                                if (kind == "cancelled") cancel.Cancel();
                                if (kind == "disk") throw new IOException();
                                if (kind == "mismatch") throw new InvalidDataException();
                                throw new ZapretUpdateDownload.NetworkFailure(kind, kind != "permanent");
                            });
                            return 4;
                        } catch (IOException) { }
                        catch (InvalidDataException) { }
                        catch (OperationCanceledException) { if (kind != "cancelled") throw; }
                        if (calls != (kind == "repeated" ? 2 : 1)) return 5;
                    }
                }
            }
            try { ZapretUpdateController.EnsureSpace(@"Q:\", 10*1048576L, 12*1048576L); return 6; }
            catch (IOException error) { if (!error.Message.Contains("12") || !error.Message.Contains("10")) return 7; }
            return 0;
        }
        // Supply a locally built candidate at the same boundary as a verified network download.
        string stage = ZapretUpdateApply.StagePath(path, Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(stage);
        string candidate = Path.Combine(stage, ZapretUpdateApply.CandidateName);
        string payload = Path.Combine(dir, "payload.exe");
        long size = new FileInfo(payload).Length;
        string helper = Path.Combine(stage, ZapretUpdateApply.HelperName);
        File.Copy(path, helper);
        File.Copy(payload, candidate);
        string hash;
        using (var input = File.OpenRead(candidate))
        using (var sha = SHA256.Create()) hash = BitConverter.ToString(sha.ComputeHash(input)).Replace("-","");
        ZapretUpdateDownload.Validate(candidate, "2.0.0", hash, size);
        if (File.Exists(Path.Combine(dir, "invalid-original"))) {
            using (var output = File.Open(helper,FileMode.Append)) output.WriteByte(0);
        }
        using (var controller = new ZapretUpdateController(path, new Version("1.0.0.0"))) {
            var ready = typeof(ZapretUpdateController).GetField("ready", BindingFlags.Instance | BindingFlags.NonPublic);
            object prepared = Activator.CreateInstance(ready.FieldType, BindingFlags.Instance | BindingFlags.NonPublic,
                null, new object[] {stage,"2.0.0",hash,size}, null);
            ready.SetValue(controller, prepared);
            controller.Apply(prepared);
        }
        return 0;
    }
}
'@
function Run-Fixture([string]$Exe, [string]$Argument) {
    $process = Start-Process -FilePath $Exe -ArgumentList $Argument -WindowStyle Hidden -PassThru
    try {
        if (-not $process.WaitForExit(12000)) { throw 'Fixture did not exit.' }
        if ($process.ExitCode -ne 0) { throw "Fixture returned $($process.ExitCode) for $Argument." }
    } finally { $process.Dispose() }
}
try {
    $compiler = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
    if (-not [IO.File]::Exists($compiler)) { $compiler = Join-Path $env:WINDIR 'Microsoft.NET\Framework\v4.0.30319\csc.exe' }
    $impl = @('AppUpdateApply.cs','AppUpdateDownload.cs','AppUpdateController.cs') | ForEach-Object { Join-Path $root $_ }
    $harness = Join-Path $fixture 'Fixture.cs'
    foreach ($version in '1.0.0','2.0.0') {
        $compiled = Join-Path $fixture ($version + '.exe')
        [IO.File]::WriteAllText($harness, $source.Replace('VERSION.0', $version+'.0'), [Text.UTF8Encoding]::new($true))
        & $compiler /nologo /target:winexe "/out:$compiled" $harness @impl
        if ($LASTEXITCODE) { throw 'Fixture compilation failed.' }
    }
    Run-Fixture (Join-Path $fixture '1.0.0.exe') '--transfer-tests'
    # Verify the actual Windows replacement preserves downloaded-file metadata using inert files.
    $plain = Join-Path $fixture 'target.dat'
    $incoming = Join-Path $fixture 'download.dat'
    [IO.File]::WriteAllText($plain,'old')
    [IO.File]::WriteAllText($incoming,'new')
    Set-Content -LiteralPath $incoming -Stream Zone.Identifier -Value "[ZoneTransfer]`r`nZoneId=3"
    $assembly = [Reflection.Assembly]::Load([IO.File]::ReadAllBytes((Join-Path $fixture '1.0.0.exe')))
    $replace = $assembly.GetType('ZapretUpdateApply').GetMethod('ReplaceWhenAvailable', [Reflection.BindingFlags]'NonPublic, Static')
    $null = $replace.Invoke($null, [string[]]@($incoming,$plain,(Join-Path $fixture 'old.dat')))
    if ((Get-Content -LiteralPath $plain -Stream Zone.Identifier -Raw) -notmatch 'ZoneId=3') {throw 'Internet zone lost.'}
    foreach ($scenario in 'locked','rollback','original-changed') {
        $dir = Join-Path $fixture $scenario
        $null = [IO.Directory]::CreateDirectory($dir)
        $target = Join-Path $dir 'Zapret Manager.exe'
        $payload = Join-Path $dir 'payload.exe'
        Copy-Item -LiteralPath (Join-Path $fixture '1.0.0.exe') -Destination $target
        Copy-Item -LiteralPath (Join-Path $fixture '2.0.0.exe') -Destination $payload
        $hold = $null
        if ($scenario -eq 'locked') { $hold = [IO.File]::Open($target,'Open','Read','Read') }
        if ($scenario -eq 'rollback') { [IO.File]::WriteAllText((Join-Path $dir 'fail-validation'),'') }
        if ($scenario -eq 'original-changed') { [IO.File]::WriteAllText((Join-Path $dir 'invalid-original'),'') }
        try {
            Run-Fixture $target '--prepare'
            if ($hold) { Start-Sleep -Milliseconds 1100 }
        } finally { if ($hold) { $hold.Dispose() } }
        $restarted = Join-Path $dir 'restarted.txt'
        $failed = Join-Path $dir 'apply-error.txt'
        $clock = [Diagnostics.Stopwatch]::StartNew()
        do {
            if ($scenario -eq 'original-changed' -and [IO.File]::Exists($failed)) { break }
            if ([IO.File]::Exists($restarted)) { break }
            Start-Sleep -Milliseconds 80
        } while ($clock.Elapsed.TotalSeconds -lt 12)
        $expected = if ($scenario -eq 'locked') {'2.0.0'} else {'1.0.0'}
        if ((Get-FileHash -LiteralPath $target).Hash -cne (Get-FileHash -LiteralPath (Join-Path $fixture "$expected.exe")).Hash) {
            throw "Wrong installed bytes in $scenario."
        }
        if ($scenario -eq 'original-changed') {
            if ([IO.File]::Exists($restarted) -or -not [IO.File]::Exists($failed)) { throw 'Snapshot mismatch not rejected.' }
        } elseif (-not [IO.File]::Exists($restarted) -or [IO.File]::ReadAllText($restarted) -cne ($expected+'.0')) {
            throw "Incorrect restart in $scenario."
        }
    }
    'PASS: transient transfer retry, space preflight, running helper, temporary target lock, MOTW, restart, rollback and source snapshot.'
} finally {
    $safeRoot = [IO.Path]::GetFullPath($fixture)
    if ((Split-Path -Parent $safeRoot) -ne [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\') -or
        (Split-Path -Leaf $safeRoot) -notmatch '^zm-manager-update-[0-9a-f]{32}$') { throw 'Unexpected fixture path.' }
    # The helper can exit just after writing its final result.
    for ($i=0; $i -lt 20 -and [IO.Directory]::Exists($safeRoot); $i++) {
        try { [IO.Directory]::Delete($safeRoot, $true) }
        catch [IO.IOException], [UnauthorizedAccessException] { if ($i -eq 19) {throw}; Start-Sleep -Milliseconds 100 }
    }
}
