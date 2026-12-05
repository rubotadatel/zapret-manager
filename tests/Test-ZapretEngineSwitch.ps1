$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0
$project = Split-Path $PSScriptRoot -Parent
Import-Module (Join-Path $project 'ZapretManager.Core.psm1') -Force
Import-Module (Join-Path $project 'ZapretManager.Service.psm1') -Force

function Assert($Condition, [string]$Message) { if (-not $Condition) { throw $Message } }
$service = Get-Module ZapretManager.Service
$fixture = @{
    Engine = 'Zapret1'; Command = 'Zapret1/second.bat'; Label = 'second.bat'
    Running = $true; Registered = $true; FailStart = $false; Installs = 0; Standalone = $false
    Registry = @{}; Events = [Collections.Generic.List[string]]::new(); StatusOverride = ''; FailurePoint = ''
}
& $service {
    param($fixture)
    $script:fixture = $fixture
    function script:Get-ZapretState {
        $f = $script:fixture
        [pscustomobject]@{
            Engine=$f.Engine; ActiveProfile=$f.Label; ServiceCommand=$f.Command; InstallPath=if ($f.Command -like 'LegacyV2/*') { 'LegacyV2' } else { $f.Engine }
            Running=$f.Running; Zapret1Path='Zapret1'; Profiles=@('general.bat','second.bat')
            ServiceStatus=if ($f.StatusOverride) { $f.StatusOverride } elseif (-not $f.Registered) { 'Missing' } elseif ($f.Running) { 'Running' } else { 'Stopped' }
        }
    }
    function script:Get-Zapret2LegacyPath { 'LegacyV2' }
    function script:Install-Zapret2Package { $script:fixture.Installs++; 'Zapret2' }
    function script:Get-ZapretProfileFiles {
        param($root)
        foreach ($name in 'general.bat','second.bat') { [pscustomobject]@{ Name=$name } }
    }
    function script:Get-ZapretServiceCommandLine { param($root,$profile) "$root/$profile" }
    function script:Assert-ZapretTrustedServiceCommand { param($command) if ($command -eq 'LegacyV2/changed') { throw 'legacy files have changed' } }
    function script:Assert-ZapretNoOtherEngine { param([switch]$AllowManaged) if ($script:fixture.Standalone) { throw 'fixture foreign process' } }
    function script:Get-ZapretServiceValue { param($Name) $script:fixture.Registry[$Name] }
    function script:Set-ItemProperty { param($LiteralPath,$Name,$Value,$ErrorAction) $script:fixture.Registry[$Name]=$Value }
    function script:Set-ZapretProfileLabel {
        param($profile)
        if ($script:fixture.FailurePoint -eq 'label') { $script:fixture.FailurePoint=''; throw 'fixture label failure' }
        $script:fixture.Label=$profile
    }
    function script:Set-ZapretServiceRunning {
        param($running)
        $f=$script:fixture
        $f.Events.Add("running=$running")
        if ($running -and $f.FailStart) { $f.FailStart=$false; throw 'fixture startup failure' }
        $f.Running=$running
    }
    function script:Set-ZapretServiceCommand {
        param($command)
        $f=$script:fixture
        Assert-ZapretTrustedServiceCommand $command
        if ($f.Running) { throw 'service reconfigured while running' }
        if ($f.FailurePoint -eq 'beforeWrite') { $f.FailurePoint=''; throw 'fixture SCM denied' }
        if ($f.FailurePoint -eq 'external') {
            $f.FailurePoint=''; $f.Command='Other/user.bat'; $f.Running=$true; throw 'fixture concurrent SCM change'
        }
        $f.Events.Add($command)
        $f.Command=$command
        $f.Engine=$command.Split('/')[0]
    }
    function script:Register-ZapretService {
        param($command,$profile)
        if ($script:fixture.Registered) { throw 'duplicate service registration' }
        Set-ZapretServiceCommand $command
        Set-ZapretProfileLabel $profile
        $script:fixture.Registered=$true
    }
} $fixture

Select-ZapretEngine Zapret2
Assert ($fixture.Running -and $fixture.Command -ceq 'Zapret2/general.bat') 'First switch failed'
Assert (($fixture.Events -join '|') -ceq 'running=False|Zapret2/general.bat|running=True') 'Incorrect switch order'
$fixture.Events.Clear()
Select-ZapretEngine Zapret2
Assert ($fixture.Events.Count -eq 0 -and $fixture.Installs -eq 1) 'Same-engine selection restarted the service'
$fixture.Standalone=$true
try { Select-ZapretEngine Zapret1; throw 'Expected standalone process failure' } catch {
    if ($_.Exception.Message -ne 'fixture foreign process') { throw }
}
Assert ($fixture.Events.Count -eq 0 -and $fixture.Running) 'Conflict stopped or replaced the original service'
$fixture.Standalone=$false
Switch-ZapretProfile 'second.bat' (& $service { Get-ZapretState })
$fixture.FailStart=$true
try { Select-ZapretEngine Zapret1; throw 'Expected startup failure' } catch {
    if ($_.Exception.Message -ne 'fixture startup failure') { throw }
}
Assert ($fixture.Engine -eq 'Zapret2' -and $fixture.Running -and $fixture.Label -eq 'second.bat' -and
    $fixture.Command -eq 'Zapret2/second.bat') 'Startup failure did not restore the previous service and profile'
$fixture.Running=$false
Select-ZapretEngine Zapret1
Assert (-not $fixture.Running -and $fixture.Command -eq 'Zapret1/second.bat') 'Stopped state or classic profile lost'
Select-ZapretEngine Zapret2
Assert (-not $fixture.Running -and $fixture.Command -eq 'Zapret2/second.bat') 'Remembered zapret2 profile lost'
$fixture.Command=$null; $fixture.Label=$null; $fixture.Registered=$false; $fixture.Engine='Zapret1'
Select-ZapretEngine Zapret2
Assert ($fixture.Registered -and -not $fixture.Running -and $fixture.Engine -eq 'Zapret2') 'First use with missing service failed'

$fixture.Engine='Zapret2'; $fixture.Command='LegacyV2/changed'; $fixture.Label='second.bat'; $fixture.Running=$true
$fixture.Events.Clear()
$rejected=$false
try { Select-ZapretEngine Zapret2 } catch { $rejected=$true }
Assert ($rejected -and $fixture.Events.Count -eq 0 -and $fixture.Running) 'A mixed running legacy package was interrupted'
$fixture.Running=$false
Select-ZapretEngine Zapret2
Assert ($fixture.Command -eq 'Zapret2/second.bat' -and -not $fixture.Running) 'Stopped legacy package did not migrate to the matching Flowseal profile'
$fixture.Command='LegacyV2/second.bat'; $fixture.Running=$true
Select-ZapretEngine Zapret2
Assert ($fixture.Command -eq 'Zapret2/second.bat' -and $fixture.Running) 'Trusted running legacy service did not migrate'

$fixture.Command='LegacyV2/changed'; $fixture.Label='old.bat'; $fixture.Running=$false
$installs=$fixture.Installs; $fixture.Events.Clear()
foreach ($status in 'StartPending','Paused','Unknown') {
    $fixture.StatusOverride=$status
    try { Select-ZapretEngine Zapret2; throw 'Expected unstable service rejection' }
    catch { if ($_.Exception.Message -notlike "*$status*") { throw } }
}
$fixture.StatusOverride=''
Assert ($fixture.Installs -eq $installs -and $fixture.Events.Count -eq 0) 'Unstable service state allowed an installation or service change'

$fixture.FailurePoint='beforeWrite'
try { Select-ZapretEngine Zapret2; throw 'Expected SCM failure' }
catch { if ($_.Exception.Message -cne 'fixture SCM denied') { throw } }
Assert ($fixture.Command -eq 'LegacyV2/changed' -and -not $fixture.Running -and $fixture.Label -eq 'old.bat') 'Failed SCM write changed the previous configuration'
$fixture.FailurePoint='label'
try { Select-ZapretEngine Zapret2; throw 'Expected metadata failure' }
catch { if ($_.Exception.Message -notlike '*fixture label failure*Служба остановлена*legacy files have changed*') { throw } }
Assert ($fixture.Command -eq "Zapret2/$($fixture.Label)" -and -not $fixture.Running) 'Failed migration restored an untrusted command or lost the target label'

$fixture.Command='LegacyV2/changed'; $fixture.Label='old.bat'; $fixture.FailurePoint='external'
try { Select-ZapretEngine Zapret2; throw 'Expected concurrent SCM change' }
catch { if ($_.Exception.Message -notlike '*fixture concurrent SCM change*другой процесс*') { throw } }
Assert ($fixture.Running -and $fixture.Command -eq 'Other/user.bat' -and $fixture.Label -eq 'old.bat') 'Recovery touched an independently reconfigured running service'

$scratch = [IO.Directory]::CreateDirectory((Join-Path ([IO.Path]::GetTempPath()) ('zapret-engine-results-' + [guid]::NewGuid().ToString('N'))))
try {
    $core = Get-Module ZapretManager.Core
    $dataPath = Join-Path $scratch.FullName 'results.json'
    & $core {
        param($path,$root)
        $script:testReportPath=$path
        $script:testState=[pscustomobject]@{ Engine='Zapret1'; InstallPath=$root; Version='1.0'; Profiles=@('general.bat') }
        function script:Get-ZapretState { $script:testState }
        function script:Get-ZapretDataPath { $script:testReportPath }
    } $dataPath $scratch.FullName
    [IO.File]::WriteAllText((Join-Path $scratch.FullName 'general.bat'),'fixture')
    $row=@{ Probe='Control'; Success=$true; ElapsedMs=7 }
    $classic=New-ZapretReportEntry general.bat @($row)
    $classic.PSObject.Properties.Remove('Engine')
    [IO.File]::WriteAllText($dataPath,(ConvertTo-Json -InputObject @{SchemaVersion=1;Profiles=@($classic)} -Depth 6))
    & $core { $script:testState.Engine='Zapret2' }
    $row.ElapsedMs=99
    Save-ZapretReport general.bat @($row)
    $report=@(Get-ZapretReport)
    Assert ($report.Count -eq 1 -and $report[0].ElapsedMs -eq 99) 'Zapret2 results mixed with classic results'
    & $core { $script:testState.Engine='Zapret1' }
    $report=@(Get-ZapretReport)
    Assert ($report.Count -eq 1 -and $report[0].ElapsedMs -eq 7) 'Saving a zapret2 result erased legacy classic history'
} finally {
    if ([IO.File]::Exists($dataPath)) { [IO.File]::Delete($dataPath) }
    [IO.File]::Delete((Join-Path $scratch.FullName 'general.bat'))
    $scratch.Delete()
}
'Engine selection, competing profiles, rollback and report isolation passed.'
