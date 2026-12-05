$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0
Add-Type -AssemblyName System.IO.Compression.FileSystem
$project = Split-Path $PSScriptRoot -Parent
Import-Module (Join-Path $project 'ZapretManager.Profiles.psm1') -Force
$manifest = [IO.File]::ReadAllText((Join-Path $project 'FlowsealZapret2.json')) | ConvertFrom-Json
$bundle = [IO.File]::ReadAllText((Join-Path $project 'offline-assets/OfflineAssets.json')) | ConvertFrom-Json
$archive = Join-Path (Join-Path $project 'offline-assets') $bundle.Assets.Zapret2.FileName
$tempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
$work = Join-Path $tempRoot ('Flowseal-test-' + [guid]::NewGuid().ToString('N'))
$pack = Join-Path $work 'program files'

function Test-NativeArguments([string]$Arguments) {
    $start = [Diagnostics.ProcessStartInfo]::new((Join-Path $pack 'bin\winws2.exe'), "--dry-run $Arguments")
    # A service starts without the launcher's bin directory as its current folder.
    $start.WorkingDirectory = $work
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.EnvironmentVariables['__COMPAT_LAYER'] = 'RunAsInvoker'
    $start.EnvironmentVariables.Remove('EXEDIR')
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $proc = [Diagnostics.Process]::Start($start)
    try {
        $stdout = $proc.StandardOutput.ReadToEndAsync()
        $stderr = $proc.StandardError.ReadToEndAsync()
        if (-not $proc.WaitForExit(15000)) { $proc.Kill(); throw 'Native dry run timed out.' }
        if ($proc.ExitCode -ne 0) { throw "Native parser failed ($($proc.ExitCode)): $($stdout.Result) $($stderr.Result)" }
    } finally { $proc.Dispose() }
}

try {
    [void][IO.Directory]::CreateDirectory($work)
    [IO.Compression.ZipFile]::ExtractToDirectory($archive, $pack)
    foreach ($list in 'ipset-exclude-user.txt', 'list-exclude-user.txt', 'list-general-user.txt') {
        [IO.File]::WriteAllText((Join-Path $pack "lists\$list"), '')
    }
    [void][IO.Directory]::CreateDirectory((Join-Path $pack 'utils'))
    $profiles = @(Get-ZapretProfileFiles $pack)
    if ($profiles.Count -ne 24) { throw "Expected 24 Flowseal profiles; discovered $($profiles.Count)." }
    foreach ($file in $profiles) {
        $cmd = Read-ZapretProfileArguments $pack $file.Name
        $probe = Read-ZapretProfileArguments $pack $file.Name -ForProbe
        if (-not $manifest.CommandHashes.PSObject.Properties[$file.Name] -or $cmd.Contains('%') -or
            -not $cmd.Contains('--name=GooglevideoWS') -or $cmd -notlike '*--import=h*' -or
            [regex]::Matches($cmd, '--blob=\w+:@"').Count -ne 27 -or $probe.Contains('--wf-')) {
            throw "Incomplete or unscoped Flowseal profile: $($file.Name)"
        }
        Test-NativeArguments $cmd
        Test-NativeArguments ('--wf-raw="ip and tcp and !impostor and !loopback and ifIdx == 3 and remotePort == 443 and (remoteAddr == 192.0.2.1 or remoteAddr == 198.51.100.1)" ' + $probe)
    }
    $official = [IO.File]::ReadAllText((Join-Path $pack 'general.bat'))
    $inert = ConvertTo-ZapretImportedProfile $pack 'import.bat' $official
    if ($inert -notlike '@exit /b*') { throw 'BAT import was not made inert.' }
    [IO.File]::WriteAllText((Join-Path $pack 'import.bat'), $inert)
    if ((Read-ZapretProfileArguments $pack 'import.bat') -cne (Read-ZapretProfileArguments $pack 'general.bat')) { throw 'Imported arguments differ.' }
    foreach ($mode in 'disabled', 'ws-disorder2', 'ws-fake') {
        [IO.File]::WriteAllText((Join-Path $pack 'utils/youtube_ws.enabled'), "mode=$mode")
        $cmd = Read-ZapretProfileArguments $pack 'general.bat'
        if ($cmd.Contains('--name=GooglevideoWS') -eq ($mode -eq 'disabled')) { throw "Wrong WS mode: $mode" }
        Test-NativeArguments $cmd
    }
    [IO.File]::WriteAllLines((Join-Path $pack 'utils/game_filter.enabled'), [string[]]@('mode=all', 'tcp=1111-2222', 'udp=32123'))
    $cmd = Read-ZapretProfileArguments $pack 'general.bat'
    if ($cmd -notmatch '--wf-tcp-out=[^ ]+,1111-2222\b' -or $cmd -notmatch '--wf-udp-out=[^ ]+,32123\b') { throw 'Game-filter port ranges were lost.' }
    Test-NativeArguments $cmd
    $gameSettings = Join-Path $pack 'utils/game_filter.enabled'
    $linkedSettings = Join-Path $work 'outside.cfg'
    Move-Item -LiteralPath $gameSettings -Destination $linkedSettings
    [void](New-Item -ItemType HardLink -Path $gameSettings -Value $linkedSettings)
    $rejected = $false
    try { Read-ZapretProfileArguments $pack 'general.bat' | Out-Null } catch { $rejected = $true }
    if (-not $rejected) { throw 'A hardlinked settings file was accepted.' }
    Remove-Item -LiteralPath $gameSettings
    $rejected = $false
    try { ConvertTo-ZapretImportedProfile $pack 'edited.bat' ($inert.TrimEnd() + ' --lua-init=print(1)') | Out-Null }
    catch { $rejected = $true }
    if (-not $rejected) { throw 'An edited template received official privileges.' }
    [IO.File]::AppendAllText((Join-Path $pack 'lua/blobs.lua'), ' ')
    $rejected = $false
    try { Read-ZapretProfileArguments $pack 'general.bat' | Out-Null } catch { $rejected = $true }
    if (-not $rejected) { throw 'A modified Lua library was accepted.' }
    'PASS: 24 stock profiles and scoped probes, 27 absolute blobs, inert imports, four WS modes, tamper rejection.'
} finally {
    if ([IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($work)) -ieq $tempRoot -and
        [IO.Path]::GetFileName($work) -match '^Flowseal-test-[0-9a-f]{32}$' -and [IO.Directory]::Exists($work)) {
        Remove-Item -LiteralPath $work -Recurse -Force
    }
}
