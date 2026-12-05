[CmdletBinding()]
param([string]$ManagerExecutable)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
$project = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $project 'ZapretManager.Offline.psm1') -Force
$packageModule = Import-Module (Join-Path $project 'ZapretManager.Zapret2.psm1') -PassThru
Import-Module (Join-Path $project 'ZapretManager.Profiles.psm1') -ErrorAction Stop
$release = Get-ZapretBundledRelease -Product Zapret2
if ($release.Tag -cne 'v1.0.8' -or $release.AssetSize -ne 9956238) { throw 'Unexpected bundled release.' }

$scratchBase = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
$scratch = [IO.Directory]::CreateDirectory((Join-Path $scratchBase ('Zapret2-qa-' + [guid]::NewGuid().ToString('N'))))
try {
    $zip = Join-Path $scratch.FullName 'original.zip'
    if (-not (Save-ZapretBundledAsset -Product Zapret2 -Destination $zip)) { throw 'Offline archive missing.' }
    $pack = Join-Path $scratch.FullName 'package with spaces'
    & $packageModule { param($zipFile, $target) Expand-Zapret2Package $zipFile $target } $zip $pack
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
    if ('ZapretManager.Offline.Zapret2' -notin $assembly.GetManifestResourceNames()) { throw 'Missing embedded zapret2 archive.' }
    Write-Output 'Verified packaged EXE resources and worker routing for both engines.'
}
