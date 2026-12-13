Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$packages = Import-Module (Join-Path $root 'ZapretManager.Zapret2.psm1') -PassThru
$components = Import-Module (Join-Path $root 'ZapretManager.Components.psm1') -PassThru
$base = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
if ($base.Length -gt 88) { $base = $root }
$scratch = [IO.Directory]::CreateDirectory((Join-Path $base ('update-test-' + [guid]::NewGuid().ToString('N'))))
try {
    $homePath = Join-Path $scratch.FullName 'Manager\zapret2-flowseal-2.0.0'
    $fixture = @{
        Root=$scratch.FullName; Install=$homePath; Packages=$packages
        Zip=(Join-Path $scratch.FullName 'release.zip')
        Events=[Collections.Generic.List[string]]::new()
        FailStart=$false
        Release=[pscustomobject]@{ Product='Zapret2'; Tag='2.0.1'; Version='2.0.1'; Url=''; InstallSupported=$true; Digest='sha256:' + ('0' * 64) }
        State=[pscustomobject]@{ Engine='Zapret2'; InstallPath=$homePath; Zapret2Version='2.0.0'; ServiceStatus='Running'
            ServiceCommand='old-command'; ActiveProfile='general.bat'; Running=$true }
    }
    # Confine filesystem changes to the test folder. No requests to GitHub or SCM.
    & $packages {
        param($fixture)
        $script:f=$fixture
        function script:Import-Module {}
        function script:Get-Zapret2InstallPath { $script:f.Install }
        function script:Get-Zapret2LegacyPath { Join-Path $script:f.Root 'legacy' }
        function script:Assert-Zapret2StoppedForRepair { if ($script:f.State.Running) { throw 'Fixture service is still running.' } }
        function script:Assert-Zapret2ProtectedItem([string]$Path) {
            $resolved = [IO.Path]::GetFullPath($Path)
            if ($resolved -ine $script:f.Root -and -not $resolved.StartsWith($script:f.Root + '\')) { throw "Outside test root: $resolved" }
        }
        function script:Save-FlowsealArchive($Release,$Destination) {
            if ($Release -ne $script:f.Release) { throw 'Unexpected release.' }
            [IO.File]::Copy($script:f.Zip, $Destination)
        }
    } $fixture
    & $components {
        param($fixture)
        $script:f=$fixture
        function script:Import-Module {}
        function script:Get-Zapret2InstallPath { $script:f.Install }
        function script:Get-ZapretProgramFiles { $script:f.Root }
        function script:Get-ZapretState { $script:f.State }
        function script:Get-FlowsealRelease($Product) {
            if ($Product -ne 'Zapret2') { throw 'Unexpected product.' }
            $script:f.Release
        }
        function script:Install-Zapret2Package([switch]$Repair,$Release,$BeforeInstall,$OnInstalled) {
            & $script:f.Packages { param($options) Install-Zapret2Package @options } $PSBoundParameters
        }
        function script:Assert-Zapret2Package($Path) {
            & $script:f.Packages { param($path) Assert-Zapret2Package $path } $Path
        }
        function script:Get-DefaultZapretProfile { 'general.bat' }
        function script:Assert-ZapretTrustedServiceCommand { }
        function script:Get-ZapretServiceCommandLine { 'updated-command' }
        function script:Set-ZapretServiceCommand($Command) { $script:f.Events.Add($Command) }
        function script:Set-ZapretProfileLabel { }
        function script:Set-ZapretServiceRunning($Running) {
            $script:f.Events.Add([string]$Running)
            if ($Running -and $script:f.FailStart) { $script:f.FailStart=$false; throw 'Fixture startup failure.' }
            $script:f.State.Running=$Running
        }
        function script:Unregister-ZapretService { $script:f.Events.Add('unregister') }
        function script:Register-ZapretService { $script:f.Events.Add('register') }
        function script:Get-ZapretStandaloneProcess {}
        function script:Get-RegistryString {}
    } $fixture

    $official = Join-Path $root 'offline-assets\zapret-discord-youtube-2.0.0.zip'
    if ([IO.File]::Exists($official)) {
        $unpacked = Join-Path $scratch.FullName 'verified-official'
        $inventory = & $packages {
            param($archive,$target)
            Expand-FlowsealZapret2Release $archive $target (Get-ZapretBundledRelease -Product Zapret2)
        } $official $unpacked
        if ($inventory.Count -ne 67 -or [IO.File]::Exists((Join-Path $unpacked 'service.bat'))) { throw 'Unexpected upstream package inventory.' }
    }
    $null=Install-Zapret2Package
    if ((Get-Zapret2InstalledVersion) -cne '2.0.0') { throw 'Initial install failed.' }
    $original=Join-Path $homePath 'lists\list-general.txt'
    $originalHash=(Get-FileHash -LiteralPath $original).Hash
    $edited=Join-Path $homePath 'lists\list-exclude.txt'
    $source=Join-Path $scratch.FullName 'zapret-discord-youtube-2.0.1'
    Copy-Item -LiteralPath $homePath -Destination $source -Recurse
    [IO.File]::WriteAllText((Join-Path $source 'lists\list-general.txt'),'updated.example')
    [IO.File]::WriteAllText((Join-Path $source 'lists\list-exclude.txt'),'upstream.example')
    $extra='general (ALT 100).bat'
    $strategy='"%~dp0bin\winws2.exe" --wf-tcp-out=443 --filter-tcp=443 --payload=tls_client_hello --lua-desync=multisplit:pos=1,midsld'
    [IO.File]::WriteAllLines((Join-Path $source $extra),[string[]]@('@echo ignored',$strategy))
    [IO.File]::WriteAllText($edited,'mine.example')
    [IO.Compression.ZipFile]::CreateFromDirectory($source,$fixture.Zip,[IO.Compression.CompressionLevel]::Fastest,$true)
    $null=Update-ManagedZapret2 -Automatic -Tag '2.0.2'
    if ($fixture.Events.Count) { throw 'Stale automatic update was started.' }

    $fixture.FailStart=$true
    try { Update-ManagedZapret2 -Automatic -Tag '2.0.1'; throw 'Startup failure was ignored.' }
    catch { if ($_.Exception.Message -notlike '*Fixture startup failure*') { throw } }
    if ((Get-Zapret2InstalledVersion) -cne '2.0.0' -or (Get-FileHash -LiteralPath $original).Hash -cne $originalHash -or
        ($fixture.Events -join '/') -cne 'False/updated-command/True/old-command/True') { throw 'Rollback failed.' }
    $fixture.Events.Clear()
    $checked=$null
    $fixture.Release.Url='https://github.com/Flowseal/zapret-discord-youtube/releases/tag/2.0.1'
    $null=Update-ManagedZapret2 -Automatic -Tag '2.0.1' -CheckedRelease ([ref]$checked)
    if (-not $checked.OnlineChecked -or $checked.Bundled -or $checked.Version -cne '2.0.1') { throw 'Checked version not returned.' }
    $data=[IO.File]::ReadAllText((Join-Path $homePath $extra))
    if (-not $data.StartsWith('@exit /b') -or $data.Contains('echo ignored')) { throw 'Unexpected batch commands in new profile.' }
    if ((Get-Zapret2InstalledVersion) -cne '2.0.1' -or [IO.File]::ReadAllText($original) -cne 'updated.example' -or
        [IO.File]::ReadAllText($edited) -cne 'mine.example' -or
        ($fixture.Events -join '/') -cne 'False/updated-command/True') { throw 'Release or running state not preserved.' }

    $fixture.Events.Clear()
    [IO.File]::AppendAllText((Join-Path $source 'lua\zapret-lib.lua'),'-- changed')
    $fixture.Zip=Join-Path $scratch.FullName 'tampered.zip'
    [IO.Compression.ZipFile]::CreateFromDirectory($source,$fixture.Zip,[IO.Compression.CompressionLevel]::Fastest,$true)
    try { Update-ManagedZapret2; throw 'The changed runtime was accepted.' }
    catch { if ($_.Exception.Message -notlike '*zapret-lib.lua*') { throw } }
    if ($fixture.Events.Count) { throw 'Validation must run before stopping the service.' }

    $fixture.State.Engine='Zapret'
    Remove-ManagedZapret2
    if ([IO.Directory]::Exists($homePath) -or $fixture.Events.Count -or
        -not [IO.Directory]::Exists((Join-Path $scratch.FullName 'ZapretManager Backups'))) { throw 'Independent removal failed.' }
    'PASS: isolated Zapret 2 update, stale tag rejection, service rollback, user edits, Lua verification and removal while classic selected.'
} finally {
    $verified = Get-Item -LiteralPath $scratch.FullName -Force
    if ($verified.Parent.FullName -ieq $base -and $verified.Name -match '\Aupdate-test-[0-9a-f]{32}\z' -and
        -not ($verified.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        Remove-Item -LiteralPath $verified.FullName -Recurse -Force
    }
}
