$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$fixture = Join-Path ([IO.Path]::GetTempPath()) ('zm-desktop-launch-' + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($fixture)
$harness = @'
using System;
using System.IO;
using System.Reflection;
using System.Security.Principal;

internal static class Fixture {
    [STAThread] private static int Main(string[] args) {
        string directory = Path.GetDirectoryName(Assembly.GetExecutingAssembly().Location);
        if (args.Length != 0 && args[0] == ZapretDesktopLaunch.Marker) {
            using (var identity = WindowsIdentity.GetCurrent()) {
                var ordinary = !new WindowsPrincipal(identity).IsInRole(WindowsBuiltInRole.Administrator);
                File.WriteAllText(Path.Combine(directory, "child"), String.Join(" ", args) + "|" + ordinary);
            }
            return 0;
        }
        try {
            if (args.Length != 0 && args[0] == "--test-elevated-again") {
                try { ZapretDesktopLaunch.OpenFromElevatedStart(true, null); }
                catch (InvalidOperationException error) { return error.Message.Contains("Совместимость") ? 0 : 1; }
                return 1;
            }
            ZapretDesktopLaunch.OpenFromElevatedStart(false, args.Length == 0 ? null : args[0]);
            return 0;
        } catch (Exception e) {
            File.WriteAllText(Path.Combine(directory, "error"), e.ToString());
            return 1;
        }
    }
}
'@
try {
    $compiler = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
    if (-not (Test-Path -LiteralPath $compiler)) { $compiler = Join-Path $env:WINDIR 'Microsoft.NET\Framework\v4.0.30319\csc.exe' }
    $source = Join-Path $fixture 'Fixture.cs'
    $exe = Join-Path $fixture 'Проверка рабочего стола.exe'
    $report = Join-Path $fixture 'child'
    [IO.File]::WriteAllText($source, $harness, [Text.UTF8Encoding]::new($true))
    & $compiler /nologo /target:winexe /codepage:65001 "/out:$exe" $source (Join-Path $root 'DesktopLaunch.cs')
    if ($LASTEXITCODE) { throw 'Fixture compilation failed.' }
    $id = [guid]::NewGuid().ToString('N')
    foreach ($afterUpdate in $false,$true) {
        $options = @{FilePath=$exe; WindowStyle='Hidden'; PassThru=$true}
        $expected = '--desktop-ui'
        if ($afterUpdate) {
            $options.ArgumentList = $id
            $expected += " --after-update $id"
        }
        $parent = Start-Process @options
        try {
            if (-not $parent.WaitForExit(15000)) { throw 'Explorer dispatch timed out.' }
            if ($parent.ExitCode -ne 0) { throw [IO.File]::ReadAllText((Join-Path $fixture 'error')) }
        } finally { $parent.Dispose() }
        $until = [DateTime]::UtcNow.AddSeconds(10)
        do {
            if ([IO.File]::Exists($report) -and (Get-Item -LiteralPath $report).Length) { break }
            Start-Sleep -Milliseconds 50
        } until ([DateTime]::UtcNow -gt $until)
        if ([IO.File]::ReadAllText($report) -cne ($expected + '|True')) { throw 'Unexpected desktop launch or privileges.' }
        [IO.File]::Delete($report)
    }
    $parent = Start-Process -FilePath $exe -ArgumentList '--test-elevated-again' -WindowStyle Hidden -PassThru
    try {
        if (-not $parent.WaitForExit(5000) -or $parent.ExitCode -ne 0 -or [IO.File]::Exists($report)) {
            throw 'Repeated elevation was not stopped.'
        }
    } finally { $parent.Dispose() }
    'PASS: Explorer launched an ordinary process, preserved post-update arguments and stopped on repeated elevation.'
} finally {
    foreach ($name in 'child','error','Fixture.cs','Проверка рабочего стола.exe') {
        $path = Join-Path $fixture $name
        for ($i = 0; $i -lt 20; $i++) {
            try { [IO.File]::Delete($path); break }
            catch [IO.IOException] { if ($i -eq 19) {throw}; Start-Sleep -Milliseconds 50 }
        }
    }
    [IO.Directory]::Delete($fixture, $false)
}
