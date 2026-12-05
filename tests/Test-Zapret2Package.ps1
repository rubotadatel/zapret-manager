[CmdletBinding()]
param([string]$ManagerExecutable)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
$project = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $project 'ZapretManager.Offline.psm1') -Force
$packageModule = Import-Module (Join-Path $project 'ZapretManager.Zapret2.psm1') -PassThru
Import-Module (Join-Path $project 'ZapretManager.Profiles.psm1') -ErrorAction Stop
$release = Get-ZapretBundledRelease -Product Zapret2
if ($release.Tag -cne 'v1.0.8' -or $release.AssetName -cne 'zapret2-v1.0.8-windows-x64.zip' -or $release.AssetUrl -or
    $release.AssetSize -ne 3904135 -or $release.Digest -cne 'sha256:a56c545617a100edb79a2f871d7e2f680c6f794d2902fe99235cf08ed47a4aea') { throw 'Unexpected bundled release.' }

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
    $command = Read-ZapretProfileArguments $pack 'general.bat'
    if ($command -notmatch '--wf-tcp-out=443' -or $command -notmatch '--lua-desync=multisplit:pos=1,midsld' -or
        [regex]::Matches($command, '--lua-init=').Count -ne 2) { throw 'Incorrect command in bundled general.bat.' }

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
    $managed = Join-Path $scratch.FullName 'Manager\zapret2-1.0.8'
    & $packageModule {
        param($path, $boundary)
        $script:fixtureInstallPath = $path
        $script:fixtureBoundary = $boundary
        function script:Get-Zapret2InstallPath { $script:fixtureInstallPath }
        function script:Assert-Zapret2ProtectedItem ([string]$Path) {
            $full = [IO.Path]::GetFullPath($Path)
            $item = Get-Item -LiteralPath $full -Force -ErrorAction Stop
            if (($full -ine $script:fixtureBoundary -and -not $full.StartsWith($script:fixtureBoundary + '\', [StringComparison]::OrdinalIgnoreCase)) -or
                ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw "Outside fixture: $Path" }
        }
    } $managed $scratch.FullName
    if ((Install-Zapret2Package) -cne $managed) { throw 'Unexpected first installation path.' }
    $installedExe = Join-Path $managed 'bin\winws2.exe'
    $installedTime = [IO.File]::GetLastWriteTimeUtc($installedExe)
    $custom = Join-Path $managed 'custom.bat'
    $userList = Join-Path $managed 'lists\list-general-user.txt'
    [IO.File]::WriteAllText($custom, '@rem User strategy')
    [IO.File]::WriteAllText($userList, 'example.org')
    if ((Install-Zapret2Package) -cne $managed -or [IO.File]::GetLastWriteTimeUtc($installedExe) -ne $installedTime) {
        throw 'A repeated installation replaced working binaries.'
    }
    [IO.File]::Delete((Join-Path $managed 'docs\LICENSE.txt'))
    [IO.Directory]::Delete((Join-Path $managed 'docs'))
    [IO.File]::Delete((Join-Path $managed 'lua\zapret-lib.lua'))
    if ((Install-Zapret2Package) -cne $managed) { throw 'Incomplete install did not recover.' }
    Assert-Zapret2Package $managed
    if ([IO.File]::ReadAllText($custom) -cne '@rem User strategy' -or [IO.File]::ReadAllText($userList) -cne 'example.org') {
        throw 'Repair changed custom profiles or lists.'
    }
    $tampered = Join-Path $managed 'lua\zapret-lib.lua'
    [IO.File]::AppendAllText($tampered, 'changed')
    [IO.File]::Delete($installedExe)
    $rejected = $false
    try { $null = Install-Zapret2Package } catch { if ($_.Exception.Message -notmatch 'zapret-lib\.lua') { throw }; $rejected = $true }
    if (-not $rejected -or [IO.File]::Exists($installedExe)) { throw 'Repair proceeded with an altered Lua runtime.' }
    Write-Output 'Verified first install, idempotence, repair of missing files/directories, custom data preservation and refusal of modified runtime.'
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
