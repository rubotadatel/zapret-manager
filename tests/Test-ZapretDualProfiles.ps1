param([string]$LegacyArchive)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0
$project = Split-Path $PSScriptRoot -Parent
Import-Module (Join-Path $project 'ZapretManager.Profiles.psm1') -Force
Import-Module (Join-Path $project 'ZapretManager.Offline.psm1') -Force
$module = Import-Module (Join-Path $project 'ZapretManager.Zapret2.psm1') -PassThru

function Assert-Rejected([scriptblock]$Action, [string]$Case) {
    try { $null = & $Action } catch { return }
    throw "Expected rejection: $Case"
}

$tempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
$scratch = Join-Path $tempRoot ('zapret-profiles-' + [guid]::NewGuid().ToString('N'))
$first = Join-Path $scratch 'classic'
$second = Join-Path $scratch 'second engine'
try {
    [void][IO.Directory]::CreateDirectory((Join-Path $first 'bin'))
    $zip = Join-Path $scratch 'windows.zip'
    if (-not (Save-ZapretBundledAsset -Product Zapret2 -Destination $zip)) { throw 'Bundled Zapret 2 package missing.' }
    & $module { param($archive,$target) Expand-Zapret2Package $archive $target } $zip $second
    $v1 = 'winws.exe --wf-tcp=443 --filter-tcp=443 --dpi-desync=fake'
    $capture = '--wf-tcp-out=443'
    $rules = '--filter-tcp=443 --payload=tls_client_hello --lua-desync=multisplit:pos=1,midsld'
    $v2 = '"%~dp0bin\winws2.exe" ' + $capture + ' --lua-init=@"%~dp0lua\zapret-lib.lua" --lua-init=@"%~dp0lua\zapret-antidpi.lua" ' + $rules
    foreach ($path in $first, $second) {
        [IO.File]::WriteAllText((Join-Path $path 'first.bat'), $v1)
        [IO.File]::WriteAllText((Join-Path $path 'second.bat'), $v2)
        [IO.File]::WriteAllText((Join-Path $path 'mixed.bat'), ($v1, $v2 -join [Environment]::NewLine))
    }
    $manifest = [IO.File]::ReadAllText((Join-Path $project 'FlowsealZapret2.json')) | ConvertFrom-Json
    $expected = @($manifest.CommandHashes.PSObject.Properties.Name) + 'second.bat'
    $detected = @(Get-ZapretProfileFiles $second | ForEach-Object Name)
    if (@(Get-ZapretProfileFiles $first | ForEach-Object Name) -join ',' -ne 'first.bat' -or
        (Compare-Object $expected $detected)) { throw 'Discovery did not isolate the engines.' }
    Assert-Rejected { ConvertTo-ZapretImportedProfile $first 'wrong.bat' $v2 } 'v2 on v1'
    Assert-Rejected { ConvertTo-ZapretImportedProfile $second 'wrong.bat' $v1 } 'v1 on v2'
    Assert-Rejected { Read-ZapretProfileArguments $second 'mixed.bat' } 'mixed engines'
    $options = '# zapret2 options', $capture, $rules -join [Environment]::NewLine
    $portable = ConvertTo-ZapretImportedProfile $second 'options.bat' $options -OptionFile
    if (-not $portable.StartsWith("@exit /b$([Environment]::NewLine)winws2.exe ")) { throw 'Imported options are not an inert strategy.' }
    if ((ConvertTo-ZapretImportedProfile $second 'options.bat' $portable) -cne $portable) { throw 'Worker revalidation changed the profile.' }
    [IO.File]::WriteAllText((Join-Path $second 'options.bat'), $portable)
    $cmd = Read-ZapretProfileArguments $second 'second.bat'
    if ($cmd -cne (Read-ZapretProfileArguments $second 'options.bat') -or ([regex]::Matches($cmd, '--lua-init=').Count -ne 2)) {
        throw 'Native scripts and imported options must resolve to the same two pinned libraries.'
    }
    $probe = Read-ZapretProfileArguments $second 'second.bat' -ForProbe
    if ($probe.Contains('--wf-') -or -not $probe.EndsWith($rules)) { throw 'Probe did not preserve the same strategy with a separate capture filter.' }

    $start = [Diagnostics.ProcessStartInfo]::new()
    $start.FileName = Join-Path $second 'bin\winws2.exe'
    $start.WorkingDirectory = $second
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    # Validate arguments at the current user's integrity level. The native
    # executable otherwise requests elevation even when only parsing options.
    $start.EnvironmentVariables['__COMPAT_LAYER'] = 'RunAsInvoker'
    $start.Arguments = "--dry-run $cmd"
    $process = [Diagnostics.Process]::Start($start)
    try {
        if (-not $process.WaitForExit(15000)) { $process.Kill(); throw 'winws2 --dry-run timed out.' }
        if ($process.ExitCode -ne 0) { throw "winws2 --dry-run failed: $($process.ExitCode)." }
    } finally { $process.Dispose() }

    foreach ($option in '--lua-init=print(1)', '--lua-init=@..\untrusted.lua', '--lua-desync=luaexec',
        '--lua-desync=fake:blob=_G', '--lua-desync=multisplit:fool=other', '--lua-desync=multisplit:pos=invalid',
        '--blob=print:0x0001', '--blob=tls1:@..\outside.bin', '--wf-save=output.txt', '--dpi-desync=fake') {
        Assert-Rejected { ConvertTo-ZapretImportedProfile $second 'unsafe.bat' "$v2 $option" } $option
    }
    $extra = '--blob=tls1:0x0001 --lua-desync=fake:blob=tls1:repeats=2:tcp_md5'
    $null = ConvertTo-ZapretImportedProfile $second 'fake.bat' "$v2 $extra"
    if ($LegacyArchive) {
        $legacy = Join-Path $scratch 'legacy engine'
        [IO.Compression.ZipFile]::ExtractToDirectory((Resolve-Path -LiteralPath $LegacyArchive).Path, $legacy)
        [IO.File]::WriteAllText((Join-Path $legacy 'second.bat'), $v2)
        $old = Read-ZapretProfileArguments $legacy 'second.bat'
        if ($old.Replace($legacy, $second) -cne $cmd) { throw 'Legacy and Flowseal generic profile expansion diverged.' }
        Copy-Item -LiteralPath (Join-Path $second 'lua/zapret-lib.lua') -Destination (Join-Path $legacy 'lua/zapret-lib.lua') -Force
        Assert-Rejected { Read-ZapretProfileArguments $legacy 'second.bat' } 'mixing legacy and Flowseal libraries'
    }
    $outside = Join-Path $scratch 'outside.txt'
    [IO.File]::WriteAllText($outside, 'example.org')
    $null = New-Item -ItemType HardLink -Path (Join-Path $second 'inside.txt') -Value $outside -ErrorAction Stop
    Assert-Rejected { ConvertTo-ZapretImportedProfile $second 'linked.bat' "$v2 --hostlist=inside.txt" } 'hard-linked input'
    [IO.File]::AppendAllText((Join-Path $second 'lua\zapret-lib.lua'), ' ')
    Assert-Rejected { Read-ZapretProfileArguments $second 'options.bat' } 'altered library'
    'PASS: engine isolation, BAT/option import, broker round-trip, real winws2 dry-run, probe arguments and Lua trust.'
} finally {
    $target = [IO.Path]::GetFullPath($scratch)
    if ([IO.Path]::GetDirectoryName($target) -ieq $tempRoot -and [IO.Path]::GetFileName($target) -match '^zapret-profiles-[0-9a-f]{32}$' -and
        [IO.Directory]::Exists($target)) { Remove-Item -LiteralPath $target -Recurse -Force }
}
