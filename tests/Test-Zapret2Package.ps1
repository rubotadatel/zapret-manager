[CmdletBinding()]
param([string]$ManagerExecutable)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
$project = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $project 'ZapretManager.Offline.psm1') -Force
$packageModule = Import-Module (Join-Path $project 'ZapretManager.Zapret2.psm1') -PassThru
Import-Module (Join-Path $project 'ZapretManager.Profiles.psm1') -ErrorAction Stop
$release = Get-ZapretBundledRelease -Product Zapret2
if ($release.Tag -cne '2.0.0' -or $release.AssetName -cne 'flowseal-zapret2-2.0.0-windows-x64.zip' -or $release.AssetUrl -or
    $release.AssetSize -ne 4619940 -or $release.Digest -cne 'sha256:ad02953143b6ac5cafff38062370626992e277b64f562d6c6e913e60496a9d80') { throw 'Unexpected bundled release.' }

$scratchBase = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
$scratch = [IO.Directory]::CreateDirectory((Join-Path $scratchBase ('Zapret2-qa-' + [guid]::NewGuid().ToString('N'))))
try {
    $zip = Join-Path $scratch.FullName 'original.zip'
    if (-not (Save-ZapretBundledAsset -Product Zapret2 -Destination $zip)) { throw 'Offline archive missing.' }
    $pack = Join-Path $scratch.FullName 'package with spaces'
    & $packageModule { param($zipFile, $target) Expand-Zapret2Package $zipFile $target } $zip $pack
    $regenerated = Join-Path $scratch.FullName 'regenerated.zip'
    & (Join-Path $project 'New-Zapret2WindowsPackage.ps1') -InstallPath $pack -OutputPath $regenerated
    if ((Get-FileHash -LiteralPath $regenerated).Hash -cne (Get-FileHash -LiteralPath $zip).Hash) { throw 'Windows package is not reproducible.' }
    $stock = @(Get-ChildItem -LiteralPath $pack -File -Filter 'general*.bat')
    if ($stock.Count -ne 24) { throw 'Expected all 24 upstream profiles.' }
    $inventory = Get-Zapret2WindowsFileHashes
    if ($inventory.Count -ne 67) { throw 'Unexpected inventory size.' }
    foreach ($relative in $inventory.Keys) {
        if ((Get-FileHash -LiteralPath (Join-Path $pack $relative)).Hash -ine $inventory[$relative]) { throw "Wrong upstream file: $relative" }
    }
    foreach ($profile in $stock) {
        $command = Read-ZapretProfileArguments $pack $profile.Name
        if (-not $command -or $command -notmatch '--lua-init=') { throw "Unusable bundled strategy $($profile.Name)." }
    }

    $binary = Join-Path $pack 'bin\winws2.exe'
    $backup = Join-Path $scratch.FullName 'missing.exe'
    [IO.File]::Move($binary, $backup)
    $rejected = $false
    try { & $packageModule { param($target) Assert-Zapret2Files $target } $pack } catch { $rejected = $true }
    if (-not $rejected) { throw 'Package with missing executable was accepted.' }
    [IO.File]::Move($backup, $binary)

    [IO.File]::AppendAllText((Join-Path $pack 'lua\zapret-lib.lua'), '-- changed')
    $detected = $false
    try { & $packageModule { param($target) Assert-Zapret2Files $target } $pack }
    catch { if ($_.Exception.Message -notmatch 'zapret-lib\.lua') { throw }; $detected = $true }
    if (-not $detected) { throw 'Modified Lua library was accepted.' }
    Write-Output 'Verified archive, runtime hashes, default profile and detection of modified Lua.'

    # Only the canonical Program Files path and its admin ACL are substituted.
    # The real installer, bundled archive, staging and final verification run.
    $managed = Join-Path $scratch.FullName 'Manager\zapret2-flowseal-2.0.0'
    $legacy = Join-Path $scratch.FullName 'Manager\zapret2-1.0.8'
    [void][IO.Directory]::CreateDirectory((Join-Path $legacy 'lists'))
    [void][IO.Directory]::CreateDirectory((Join-Path $legacy 'bin'))
    $legacyExe = Join-Path $legacy 'bin\winws2.exe'
    [IO.File]::WriteAllText($legacyExe, 'manually replaced legacy executable')
    $legacyHash = (Get-FileHash -LiteralPath $legacyExe).Hash
    [IO.File]::WriteAllText((Join-Path $legacy 'lists\list-general-user.txt'), 'legacy.example')
    & $packageModule {
        param($path, $boundary, $legacyPath)
        $script:fixtureInstallPath = $path
        $script:fixtureBoundary = $boundary
        $script:fixtureLegacyPath = $legacyPath
        $script:fixtureRunning = $false
        function script:Get-Zapret2LegacyPath { $script:fixtureLegacyPath }
        function script:Get-Zapret2InstallPath { $script:fixtureInstallPath }
        function script:Assert-Zapret2StoppedForRepair { if ($script:fixtureRunning) { throw 'Fixture engine is running.' } }
        function script:Assert-Zapret2ProtectedItem ([string]$Path) {
            $full = [IO.Path]::GetFullPath($Path)
            $item = Get-Item -LiteralPath $full -Force -ErrorAction Stop
            if (($full -ine $script:fixtureBoundary -and -not $full.StartsWith($script:fixtureBoundary + '\', [StringComparison]::OrdinalIgnoreCase)) -or
                ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw "Outside fixture: $Path" }
        }
    } $managed $scratch.FullName $legacy
    if ((Install-Zapret2Package) -cne $managed) { throw 'Unexpected first installation path.' }
    $installedExe = Join-Path $managed 'bin\winws2.exe'
    $installedTime = [IO.File]::GetLastWriteTimeUtc($installedExe)
    $goodExe = (Get-FileHash -LiteralPath $installedExe).Hash
    $legacyRejected = $false
    try { Assert-Zapret2LegacyPackage $legacy } catch { $legacyRejected = $true }
    if (-not $legacyRejected -or (Get-FileHash -LiteralPath $legacyExe).Hash -cne $legacyHash) { throw 'Legacy package was changed or trusted.' }
    $custom = Join-Path $managed 'custom.bat'
    $userList = Join-Path $managed 'lists\list-general-user.txt'
    if ([IO.File]::ReadAllText($userList) -cne 'legacy.example') { throw 'Legacy user list was not copied.' }
    [IO.File]::WriteAllText($custom, '@rem User strategy')
    [IO.File]::WriteAllText($userList, 'example.org')
    if ((Install-Zapret2Package) -cne $managed -or [IO.File]::GetLastWriteTimeUtc($installedExe) -ne $installedTime) {
        throw 'A repeated installation replaced working binaries.'
    }
    [IO.File]::Delete((Join-Path $managed 'general (ALT).bat'))
    [IO.Directory]::Delete((Join-Path $managed 'utils'))
    [IO.File]::Delete((Join-Path $managed 'lua\zapret-lib.lua'))
    if ((Install-Zapret2Package) -cne $managed) { throw 'Incomplete install did not recover.' }
    Assert-Zapret2Package $managed
    if (-not [IO.File]::Exists((Join-Path $managed 'general (ALT).bat')) -or -not [IO.Directory]::Exists((Join-Path $managed 'utils'))) {
        throw 'Missing profile or settings folder was not restored.'
    }
    if ([IO.File]::ReadAllText($custom) -cne '@rem User strategy' -or [IO.File]::ReadAllText($userList) -cne 'example.org') {
        throw 'Repair changed custom profiles or lists.'
    }
    $tampered = Join-Path $managed 'lua\zapret-lib.lua'
    [IO.File]::AppendAllText($tampered, 'changed')
    [IO.File]::AppendAllText($installedExe, 'changed')
    $badExe = (Get-FileHash -LiteralPath $installedExe).Hash
    $rejected = $false
    try { $null = Install-Zapret2Package } catch { if ($_.Exception.Message -notmatch 'winws2\.exe') { throw }; $rejected = $true }
    if (-not $rejected) { throw 'Normal selection silently replaced or accepted a modified runtime.' }
    & $packageModule { $script:fixtureRunning = $true }
    $rejected = $false
    try { $null = Install-Zapret2Package -Repair } catch { if ($_.Exception.Message -notlike '*running*') { throw }; $rejected = $true }
    if (-not $rejected -or (Get-FileHash -LiteralPath $installedExe).Hash -cne $badExe) { throw 'Modified a running engine.' }
    & $packageModule { $script:fixtureRunning = $false }

    # Replacement of the second modified file fails after the first has succeeded.
    $held = [IO.File]::Open($tampered, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
    try {
        $rejected = $false
        try { $null = Install-Zapret2Package -Repair } catch { $rejected = $true }
        if (-not $rejected -or (Get-FileHash -LiteralPath $installedExe).Hash -cne $badExe) { throw 'Repair failed to roll back a partial replacement.' }
    } finally { $held.Dispose() }
    $null = Install-Zapret2Package -Repair
    Assert-Zapret2Package $managed
    if ((Get-FileHash -LiteralPath $installedExe).Hash -cne $goodExe -or (Get-FileHash -LiteralPath $legacyExe).Hash -cne $legacyHash -or
        [IO.File]::ReadAllText($userList) -cne 'example.org' -or [IO.File]::ReadAllText($custom) -cne '@rem User strategy') { throw 'Repair restored the wrong bytes or changed user data.' }
    Write-Output 'Verified 24 stock profiles, isolated installation, legacy lists, strict normal launch, explicit repair, locked-file rollback and running guard.'
} finally {
    if ($scratch.Parent.FullName -ieq $scratchBase -and $scratch.Name -match '\AZapret2-qa-[a-f0-9]{32}\z' -and
        -not ($scratch.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        Remove-Item -LiteralPath $scratch.FullName -Force -Recurse
    }
}

if ($ManagerExecutable) {
    $assembly = [Reflection.Assembly]::LoadFrom((Get-Item -LiteralPath $ManagerExecutable).FullName)
    $method = $assembly.GetType('Launcher', $true).GetMethod('GetOfflineProduct', [Reflection.BindingFlags]'Static, NonPublic')
    foreach ($case in @(
        @{ Engine = 'Zapret1'; Admin = $true; Product = 'Zapret' },
        @{ Engine = 'Zapret2'; Admin = $true; Product = 'Zapret2' },
        @{ Engine = 'Unknown'; Admin = $true; Product = $null },
        @{ Engine = 'Zapret2'; Admin = $false; Product = $null }
    )) {
        $options = [string[]]@('-Action', 'SelectZapretEngine', '-Engine', $case.Engine)
        $product = $method.Invoke($null, [object[]]@('Invoke-ZapretManagerOperations.ps1', $options, $case.Admin))
        if ($product -cne $case.Product) { throw "Incorrect embedded resource selected for $($case.Engine)." }
    }
    foreach ($elevated in $false,$true) {
        $options = [string[]]@('-Action', 'InstallZapret2')
        $product = $method.Invoke($null, [object[]]@('Invoke-ZapretManagerOperations.ps1', $options, $elevated))
        if (($elevated -and $product -cne 'Zapret2') -or (-not $elevated -and $null -ne $product)) {
            throw 'Incorrect embedded resource for standalone installation.'
        }
    }
    $broker = $assembly.GetType('Launcher').GetMethod('TryBuildAdminWorkerArguments', [Reflection.BindingFlags]'NonPublic,Static')
    $fields = [string[]]@('InstallZapret2', [guid]::NewGuid().ToString('N'), '', '', '0', '', '', '', '')
    $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User
    $call = [object[]]@($fields, $sid, $null, $null, $null)
    if (-not $broker.Invoke($null, $call) -or $call[2] -cne 'Invoke-ZapretManagerOperations.ps1' -or
        $call[3].Count -ne 6 -or $call[3][1] -cne 'InstallZapret2' -or $null -ne $call[4]) { throw 'Wrong standalone install worker route.' }
    $payload = $assembly.GetManifestResourceStream('ZapretManager.Offline.Zapret2')
    if ($null -eq $payload) { throw 'Missing embedded zapret2 archive.' }
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $digest = [BitConverter]::ToString($sha.ComputeHash($payload)).Replace('-', '').ToLowerInvariant()
        if ($release.Digest -cne ('sha256:' + $digest)) { throw 'EXE contains a different zapret2 archive.' }
    } finally { $sha.Dispose(); $payload.Dispose() }
    Write-Output 'Verified packaged EXE resources and worker routing for both engines.'
}
