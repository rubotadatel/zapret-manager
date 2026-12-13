$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0
$project = Split-Path $PSScriptRoot -Parent
Import-Module (Join-Path $project 'ZapretManager.ProfileComposition.psm1') -Force
Import-Module (Join-Path $project 'ZapretManager.Profiles.psm1') -Force
Import-Module (Join-Path $project 'ZapretManager.Offline.psm1') -Force
$module = Import-Module (Join-Path $project 'ZapretManager.Zapret2.psm1') -Force -PassThru
$temp = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
$scratch = Join-Path $temp ('zapret2-composition-' + [guid]::NewGuid().ToString('N'))
$pack = Join-Path $scratch 'test pack'
function Save-Profile([string]$Name,[string]$Text) {
    [IO.File]::WriteAllText((Join-Path $pack $Name), $Text)
}
function Assert-Generated($Profile) {
    if (-not $Profile.Supported) { throw $Profile.Reason }
    if ($Profile.Text -notmatch '^@exit /b\r?\nwinws2\.exe ' -or $Profile.ProfileName -notmatch '^Autotune2-[0-9A-F]{16}\.bat$') {
        throw 'Invalid generated profile format'
    }
    Save-Profile $Profile.ProfileName $Profile.Text
    $arguments = Read-ZapretProfileArguments $pack $Profile.ProfileName
    # Validate the final native argument string, including the Windows paths
    # containing spaces. No capture, driver installation or UAC interaction.
    $start = [Diagnostics.ProcessStartInfo]::new((Join-Path $pack 'bin\winws2.exe'), "--dry-run $arguments")
    $start.WorkingDirectory = $pack
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.EnvironmentVariables['__COMPAT_LAYER'] = 'RunAsInvoker'
    $proc = [Diagnostics.Process]::Start($start)
    try {
        if (-not $proc.WaitForExit(15000)) { $proc.Kill(); throw 'Native dry run timed out.' }
        if ($proc.ExitCode -ne 0) { throw "Native dry run failed ($($proc.ExitCode)) for $($Profile.ProfileName)." }
    } finally { $proc.Dispose() }
    $arguments
}
try {
    [void][IO.Directory]::CreateDirectory($scratch)
    $zip = Join-Path $scratch 'windows.zip'
    if (-not (Save-ZapretBundledAsset -Product Zapret2 -Destination $zip)) { throw 'Bundled Zapret 2 package missing.' }
    & $module { param($archive,$target) Expand-Zapret2Package $archive $target } $zip $pack
    $seeds = @(Get-Zapret2AutotuneSeeds $pack)
    if ($seeds.Count -lt 2 -or @($seeds.ProfileName | Select-Object -Unique).Count -ne $seeds.Count) { throw 'Expected distinct candidates on a clean installation.' }
    $firstArgs = Assert-Generated $seeds[0]
    $secondArgs = Assert-Generated $seeds[1]
    $again = @(Get-Zapret2AutotuneSeeds $pack)
    if (($again.Text -join ';') -cne ($seeds.Text -join ';')) { throw 'Candidate generation is not stable.' }

    foreach ($goal in 'Video','Discord','Images','Voice') {
        $scoped = @(Get-Zapret2AutotuneSeeds $pack -Targets $goal)
        if ($scoped.Count -ne 2) { throw "Missing seeds for $goal." }
        foreach ($seed in $scoped) {
            $options = Assert-Generated $seed
            $voiceOnly = $goal -eq 'Voice'
            if (($options.Contains('--wf-tcp-out=') -eq $voiceOnly) -or
                ($options.Contains('--wf-udp-out=') -ne $voiceOnly) -or
                ($options.Contains('discord,stun') -ne $voiceOnly)) {
                throw "Generated profile includes an unselected transport for $goal."
            }
        }
    }

    $mixed = New-ZapretComposedProfile $pack $seeds[0].ProfileName $seeds[1].ProfileName
    $mixedArgs = Assert-Generated $mixed
    $expected = ($firstArgs -split ' --new ')[0] + ' --new ' + ($secondArgs -split ' --new ')[1]
    if ($mixedArgs -cne $expected) { throw 'Composition modified video filters or reordered the voice block.' }
    Save-Profile 'tcp-only.bat' '@exit /b
winws2.exe --wf-tcp-out=443 --filter-tcp=443 --payload=tls_client_hello --lua-desync=multisplit:pos=1,midsld'
    $grown = New-ZapretComposedProfile $pack 'tcp-only.bat' $seeds[1].ProfileName
    $grownArgs = Assert-Generated $grown
    if ($grownArgs -notmatch '--wf-udp-out=19294-19344,50000-50100' -or
        $grownArgs -notmatch '--lua-desync=multisplit:pos=1,midsld' -or
        ($grownArgs -split ' --new ')[1] -cne ($secondArgs -split ' --new ')[1]) { throw 'Failed to compose with a TCP-only profile.' }
    $donor = $seeds[1].Text
    $cases = @{
        'shadows.bat' = $donor.Replace('--filter-tcp=443','--filter-udp=50000')
        'partial-capture.bat' = $donor.Replace('--wf-udp-out=19294-19344,50000-50100','--wf-udp-out=50000')
        'external-data.bat' = $donor.Replace('blob=0x00000000000000000000000000000000','blob=tls1')
        'mixed-payload.bat' = $donor.Replace('--payload=discord_ip_discovery,stun','--payload=stun,quic_initial')
        'early-action.bat' = $donor.Replace('--payload=discord_ip_discovery,stun','--lua-desync=fake:blob=0x00 --payload=stun')
        'wide-voice.bat' = $donor.Replace('--filter-udp=19294-19344,50000-50100','--filter-udp=*')
        'foreign-engine.bat' = $donor.Replace('winws2.exe','winws.exe')
        'untrusted.bat' = $donor.Replace('--filter-tcp=443','--lua-init=@extra.lua --filter-tcp=443')
    }
    foreach ($name in $cases.Keys) { Save-Profile $name $cases[$name] }
    foreach ($name in @($cases.Keys) + @('general.bat',$seeds[0].ProfileName)) {
        $denied = New-ZapretComposedProfile $pack $seeds[0].ProfileName $name
        if ($denied.Supported -or -not $denied.Reason -or $denied.Text) { throw "Unsafe or unusable composition accepted: $name" }
    }
    [IO.File]::AppendAllText((Join-Path $pack 'lua\zapret-lib.lua'), '--changed')
    $denied = $false
    try { $null = Get-Zapret2AutotuneSeeds $pack } catch { $denied = $true }
    if (-not $denied) { throw 'Damaged stock Lua library accepted.' }
    'PASS: stock Zapret 2 seeds, separate voice composition, scoped extension of TCP-only profile, native dry runs and rejected ambiguous inputs.'
} finally {
    $path = [IO.Path]::GetFullPath($scratch)
    if ([IO.Path]::GetDirectoryName($path) -ieq $temp -and [IO.Path]::GetFileName($path) -match '^zapret2-composition-[a-f0-9]{32}$' -and
        [IO.Directory]::Exists($path)) { Remove-Item -LiteralPath $path -Recurse -Force }
}
