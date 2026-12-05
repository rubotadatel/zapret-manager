$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0
$project = Split-Path $PSScriptRoot -Parent
$components = Import-Module (Join-Path $project 'ZapretManager.Components.psm1') -PassThru
Import-Module (Join-Path $project 'ZapretManager.Offline.psm1')
$release = Get-ZapretBundledRelease -Product Zapret
if (-not $release) { throw 'Bundled classic release missing' }
$zip = Join-Path (Join-Path $project 'offline-assets') ('zapret-discord-youtube-' + $release.Version + '.zip')
$originalHash = (Get-FileHash $zip).Hash
$tempBase = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
# Windows PowerShell's ZIP extractor observes MAX_PATH on some hosts.
if ($tempBase.Length -gt $project.Length) { $tempBase = $project }
$testDir = [IO.Directory]::CreateDirectory((Join-Path $tempBase ('classic-selection-' + [guid]::NewGuid().ToString('N'))))
function Assert($condition, $message) { if (-not $condition) { throw $message } }
try {
    $v2 = [IO.Directory]::CreateDirectory((Join-Path $testDir.FullName 'zapret2')).FullName
    $v2Lists = [IO.Directory]::CreateDirectory((Join-Path $v2 'lists')).FullName
    $sentinel = Join-Path $v2Lists 'list-general-user.txt'
    [IO.File]::WriteAllText($sentinel, 'zapret2-fixture.example')
    $initialV2Hash = (Get-FileHash $sentinel).Hash
    $fixture = @{ State=$null; ProgramFiles=$null; Validations=0 }
    & $components {
        param($fixture)
        $script:classicFixture=$fixture
        function script:Get-ZapretState { $script:classicFixture.State }
        function script:Get-ZapretProgramFiles { $script:classicFixture.ProgramFiles }
        function script:Get-ZapretServiceCommandLine {
            param($root,$profile)
            if ([IO.Path]::GetDirectoryName($root) -ne $script:classicFixture.ProgramFiles) { throw 'Unexpected executable root' }
            $script:classicFixture.Validations++
            Read-ZapretProfileArguments $root $profile
        }
        function script:Get-ZapretStandaloneProcess { }
        function script:Set-ItemProperty {
            param($LiteralPath, $Name, $Value)
            if ($Name -cne 'ZapretManager.Zapret1.Path' -or $Value -notlike ($script:classicFixture.ProgramFiles + '\*')) { throw 'Unexpected registry write' }
            $script:classicFixture.State.Zapret1Path = $Value
            $script:classicFixture.State.Zapret1Version = '1.10.4'
        }
        function script:Set-ZapretServiceRunning { throw 'Unexpected SCM call' }
        function script:Set-ZapretServiceCommand { throw 'Unexpected SCM call' }
        function script:Set-ZapretProfileLabel { throw 'Unexpected SCM call' }
        function script:Unregister-ZapretService { throw 'Unexpected SCM call' }
        function script:Register-ZapretService { throw 'Unexpected SCM call' }
        function script:Stop-ManagedZapret { throw 'Unexpected stop' }
        function script:Move-ZapretPackageToArchive {
            param($Path)
            if ($Path -cne $script:classicFixture.State.Zapret1Path) { throw 'Archived the wrong package' }
            $script:classicFixture.Archived = $Path
        }
        function script:Save-FlowsealArchive { throw 'Unexpected network download' }
    } $fixture
    foreach ($engine in 'Zapret2','Zapret1') {
        $fixture.ProgramFiles = [IO.Directory]::CreateDirectory((Join-Path $testDir.FullName ("Program Files $engine"))).FullName
        $fixture.State = [pscustomobject]@{ Engine=$engine; InstallPath=$null; Version=$null; Zapret1Path=$null; Zapret1Version=$null; ActiveProfile=$null; ServiceCommand=$null; Running=$false }
        if ($engine -eq 'Zapret2') {
            $fixture.State.InstallPath=$v2
            $fixture.State.Version='1.0.8'
            $fixture.State.ActiveProfile='v2-only.bat'
            $fixture.State.ServiceCommand='active zapret2 fixture'
            $fixture.State.Running=$true
            Remove-ManagedZapret
            Install-ZapretManagerRelease -Product Zapret -Tag $release.Tag
            Assert ($fixture.State.Zapret1Version -ceq $release.Version) 'Classic card did not stage the 1.x release'
            Install-ZapretManagerRelease -Product Zapret -Tag $release.Tag
            Remove-ManagedZapret
            Assert ($fixture.Archived -ceq $fixture.State.Zapret1Path -and $fixture.State.Running -and $fixture.State.InstallPath -ceq $v2) 'Removal affected the selected engine'
        }
        $expected=Join-Path $fixture.ProgramFiles ('zapret-discord-youtube-' + $release.Version)
        $result=@(Install-ZapretClassicForSelection)
        Assert ($result.Count -eq 1 -and $result[0] -ceq $expected) 'Wrapper returned unexpected output'
        Assert ([IO.File]::Exists((Join-Path $expected 'bin\winws.exe'))) 'Classic binary not installed'
        Assert ([IO.File]::Exists((Join-Path $expected 'general.bat'))) 'Classic default profile missing'
        Assert ([IO.File]::ReadAllText((Join-Path $expected 'lists\list-general-user.txt')) -notmatch 'zapret2-fixture') 'Classic installation merged zapret2 data'
        Assert (@(Get-ChildItem -LiteralPath $fixture.ProgramFiles -Force).Count -eq 1) 'Stage or backup remained'
    }
    Assert ($fixture.Validations -eq 2) 'Destination was not validated'
    Assert ((Get-FileHash $sentinel).Hash -ceq $initialV2Hash) 'Installation modified the zapret2 list'
    Assert ((Get-FileHash $zip).Hash -ceq $originalHash) 'Installation modified the bundled archive'
} finally {
    if ($testDir.Parent.FullName -ieq $tempBase -and $testDir.Name -match '^classic-selection-[a-f0-9]{32}$' -and
        -not ($testDir.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        Remove-Item -LiteralPath $testDir.FullName -Force -Recurse
    }
}
'Bundled classic staging from zapret2 and first use, output path and independent classic installation, retry and removal passed.'
