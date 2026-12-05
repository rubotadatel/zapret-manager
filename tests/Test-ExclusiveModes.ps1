$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2
$project = Split-Path -Parent $PSScriptRoot
$m = Import-Module (Join-Path $project 'ZapretManager.ModeSwitch.psm1') -Force -PassThru
$state = @{ Vpn=$false; Zapret=$false; External=$false; OtherEngine=$false; FailStop=$false; FailStart=$false; Calls=@(); Command='original'; Status='Stopped' }
& $m {
    param($fixture)
    $script:f = $fixture
    function script:Get-ZapretManagedVpnState { [pscustomobject]@{Running=$f.Vpn; InterfaceName='own-tun'; ProfileId='test-profile'; ServerId='server-id'; ServerName='London'} }
    function script:Get-ZapretVpnState { param($ExcludeInterfaceName)
        if ($f.Vpn -and $ExcludeInterfaceName -cne 'own-tun') { throw 'Manager tunnel was misidentified as external' }
        [pscustomobject]@{Connected=$f.External; Name='ThirdParty'}
    }
    function script:Get-ZapretState { [pscustomobject]@{Running=$f.Zapret; ServiceStatus=if ($f.Zapret) {'Running'} else {$f.Status}; ServiceCommand=$f.Command; ActiveProfile='general.bat'} }
    function script:Assert-ZapretTrustedServiceCommand { param($Command,$Profile) if ($Command -cne 'original') {throw 'untrusted'} }
    function script:Assert-ZapretNoOtherEngine { param([switch]$AllowManaged) if ($f.OtherEngine) { throw 'standalone' } }
    function script:Get-PreviousVpnServer { [pscustomobject]@{Outbound='saved'} }
    function script:Stop-ZapretManagedVpn { $f.Calls += 'stop-vpn'; if ($f.FailStop) { throw 'stop failure' }; $f.Vpn=$false; Get-ZapretManagedVpnState }
    function script:Start-ZapretManagedVpn { param($ProfileId,$ServerId,$ServerName,$Outbound)
        if ($f.Zapret -or $ServerId -cne 'server-id' -or $Outbound -cne 'saved') { throw 'unexpected VPN restore' }
        $f.Calls += 'restore-vpn'; $f.Vpn=$true
    }
    function script:Set-ZapretServiceRunning { param($Running,$Profile)
        if ($Running) { if ($f.Vpn -or $Profile -cne 'general.bat') { throw 'unexpected service restore' }; $f.Calls+='restore-zapret' }
        else { $f.Calls+='stop-zapret'; if ($f.FailStop) {throw 'stop failure'} }
        $f.Zapret = $Running
    }
} $state
function Reset-Fixture {
    $state.Vpn=$false; $state.Zapret=$false; $state.External=$false; $state.OtherEngine=$false
    $state.FailStop=$false; $state.FailStart=$false; $state.Calls=@(); $state.Command='original'; $state.Status='Stopped'
}
function Check([bool]$condition,[string]$explanation) { if (-not $condition) { throw $explanation } }
function Expect-Failure([scriptblock]$operation,[string]$contains) {
    $problem = ''
    try { & $operation | Out-Null } catch { $problem=$_.Exception.Message }
    Check ($problem.Contains($contains)) ("Expected '$contains'; received '$problem'")
}
$startZapret = {
    $state.Calls+='start-zapret'
    if ($state.Vpn -or $state.External) { throw 'overlap' }
    if ($state.FailStart) { throw 'profile failed' }
    $state.Zapret=$true
}
$startVpn = {
    $state.Calls+='start-vpn'
    if ($state.Zapret -or $state.OtherEngine) { throw 'overlap' }
    if ($state.FailStart) { throw 'tunnel failed' }
    $state.Vpn=$true
}
$state.Vpn=$true
Check (Invoke-ZapretWithVpnStopped $startZapret) 'Zapret did not report disconnecting the VPN'
Check ($state.Zapret -and -not $state.Vpn -and ($state.Calls -join ',') -ceq 'stop-vpn,start-zapret') 'Invalid VPN to Zapret sequence'
Reset-Fixture; $state.Zapret=$true
Check (Invoke-VpnWithZapretStopped $startVpn) 'VPN did not report stopping Zapret'
Check ($state.Vpn -and -not $state.Zapret -and ($state.Calls -join ',') -ceq 'stop-zapret,start-vpn') 'Invalid Zapret to VPN sequence'

Reset-Fixture; $state.Zapret=$true; $state.FailStart=$true
Expect-Failure { Invoke-VpnWithZapretStopped $startVpn } 'снова'
Check ($state.Zapret -and -not $state.Vpn -and ($state.Calls -join ',') -ceq 'stop-zapret,start-vpn,restore-zapret') 'Failed VPN did not restore original Zapret'
Reset-Fixture; $state.Vpn=$true; $state.FailStart=$true
Expect-Failure { Invoke-ZapretWithVpnStopped $startZapret } 'снова'
Check ($state.Vpn -and -not $state.Zapret -and ($state.Calls -join ',') -ceq 'stop-vpn,start-zapret,restore-vpn') 'Failed Zapret did not restore original server'

Reset-Fixture; $state.Vpn=$true; $state.FailStop=$true
Expect-Failure { Invoke-ZapretWithVpnStopped $startZapret } 'stop failure'
Check (($state.Calls -join ',') -ceq 'stop-vpn') 'Started Zapret after an unconfirmed shutdown'
Reset-Fixture; $state.Zapret=$true; $state.FailStop=$true
Expect-Failure { Invoke-VpnWithZapretStopped $startVpn } 'stop failure'
Check (($state.Calls -join ',') -ceq 'stop-zapret') 'Started VPN after an unconfirmed shutdown'
Reset-Fixture; $state.Vpn=$true; $state.External=$true
Expect-Failure { Invoke-ZapretWithVpnStopped $startZapret } 'ThirdParty'
Check ($state.Vpn -and -not $state.Calls.Count) 'External tunnel did not block switch before changing the managed VPN'
Reset-Fixture; $state.Zapret=$true; $state.External=$true
Expect-Failure { Invoke-VpnWithZapretStopped $startVpn } 'ThirdParty'
Check ($state.Zapret -and -not $state.Calls.Count) 'External tunnel did not block switch before changing Zapret'
Check (Stop-ZapretForExternalVpn) 'External VPN did not pause the managed service'
Check (-not $state.Zapret -and $state.External) 'External client was affected'
$state.Zapret=$true; $state.External=$false
Check (-not (Stop-ZapretForExternalVpn)) 'A stale external VPN event stopped the service'
Reset-Fixture; $state.OtherEngine=$true
Expect-Failure { Invoke-VpnWithZapretStopped $startVpn } 'standalone'
Check (-not $state.Calls.Count) 'Foreign winws was disturbed'
Reset-Fixture; $state.Zapret=$true
Expect-Failure { Invoke-VpnWithZapretStopped { $state.Command='other'; throw 'tunnel failed' } } 'изменились'
Check (-not $state.Zapret -and $state.Command -ceq 'other') 'A different service command was restarted'
Reset-Fixture; $state.Status='StartPending'
Expect-Failure { Invoke-VpnWithZapretStopped $startVpn } 'Дождитесь'
Check (-not $state.Calls.Count) 'Transitioning service was disturbed'
Reset-Fixture
Check (-not (Invoke-VpnWithZapretStopped $startVpn)) 'Clean VPN start reported a switch'
Reset-Fixture
Check (-not (Invoke-ZapretWithVpnStopped $startZapret)) 'Clean Zapret start reported a switch'
'PASS: VPN and Zapret handovers, order, rollback, standalone/third-party VPN and stale notifications.'

$workers = Import-Module (Join-Path $project 'ZapretManager.WorkerFiles.psm1') -PassThru -Force
$function = (& $workers { (Get-Command Enter-ZapretMachineAction).Definition })
$name = 'Local\ZMTest_' + [Guid]::NewGuid().ToString('N')
$enter = [scriptblock]::Create($function.Replace('Global\ZapretManagerMachineAction',$name))
$lock = & $enter
$other = [powershell]::Create()
try {
    $null=$other.AddScript($enter.ToString())
    $denied=$false
    try { $null=$other.Invoke(); $denied=$other.HadErrors } catch { $denied=$true }
    Check $denied 'Two independent workers acquired the same switch lock'
} finally {
    $other.Dispose()
    $lock.ReleaseMutex(); $lock.Dispose()
}
$lock=& $enter
$lock.ReleaseMutex(); $lock.Dispose()
'PASS: simultaneous machine actions excluded; a later request can retry.'

# Execute the real UI observer with an in-memory view and a recording worker.
$parser = [Management.Automation.Language.Parser]
$tree = $parser::ParseFile((Join-Path $project 'Start-ZapretManager.ps1'), [ref]$null, [ref]$null)
$uiFunction = $tree.Find({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq 'Update-VpnStatus'}, $false)
. ([scriptblock]::Create($uiFunction.Extent.Text))
$script:events = @()
$script:run = $null
$script:appUpdateInstallTask = $null
$script:vpnConnected = $false
$script:externalVpnConnected = $false
$script:externalVpnStopAttempted = $false
$script:externalVpnRetryAt = [datetime]::MinValue
$script:external = $true
$AdminSession = @{IsConnected=$false}
$script:managedVpn = @{Running=$false; InterfaceName='own-tun'}
$script:state = @{Running=$true}
$script:components = @{Zapret=$script:state; TgWsProxy=@{Running=$true}}
$script:controls = @{}
foreach ($key in 'VpnBadge','ExternalVpnDetails','VpnBanner','VpnBannerText','StopBothButton') { $script:controls[$key] = @{} }
function Get-PropertyValue($obj,$field) { if ($obj) { $obj[$field] } }
function Update-ManagedVpnStatus {}
function Get-ZapretVpnState { param($ExcludeInterfaceName) @{Connected=$script:external;Name='other'} }
function Test-StrategyTestOperation { $false }
function Show-VpnNotice {}
function Start-ManagerAction { param($Action) $script:events += $Action }
Update-VpnStatus
Check (-not $script:events.Count) 'The observer prompted for unsolicited elevation'
$AdminSession.IsConnected=$true; $script:run=@{Action='busy'}
Update-VpnStatus
Check (-not $script:events.Count) 'The observer overlapped another operation'
$script:run=$null
Update-VpnStatus; Update-VpnStatus
Check (($script:events -join ',') -ceq 'StopZapretForExternalVpn') 'Expected one elevated stop for the external VPN connection'
$script:external=$false
Update-VpnStatus
$script:external=$true
Update-VpnStatus
Check ($script:events.Count -eq 2 -and $script:events[1] -ceq 'StopZapretForExternalVpn') 'External VPN reconnect did not reset the observer'
$script:state.Running=$false
Update-VpnStatus
$script:state.Running=$true
Update-VpnStatus
Check ($script:events.Count -eq 3) 'A later service start was missed during the same external VPN connection'
$script:externalVpnStopAttempted=$false
$script:externalVpnRetryAt=[datetime]::UtcNow.AddSeconds(15)
Update-VpnStatus
Check ($script:events.Count -eq 3) 'A busy worker was retried before backoff elapsed'
$script:externalVpnRetryAt=[datetime]::UtcNow.AddSeconds(-1)
Update-VpnStatus
Check ($script:events.Count -eq 4) 'Transient contention was never retried'
'PASS: external VPN observer waits for the helper, deduplicates, backs off when busy and handles renewed conflicts.'

$network = Import-Module (Join-Path $project 'ZapretManager.Network.psm1') -Force -PassThru
& $network {
    $script:adaptersFail = $true
    $script:rasMode = 'failed'
    function script:Get-NetAdapter { [CmdletBinding()] param([switch]$IncludeHidden)
        if ($script:adaptersFail) { throw 'adapter inventory unavailable' }
        [pscustomobject]@{Name='Ethernet'; Status='Up'; HardwareInterface=$true; ifIndex=1}
    }
    function script:Get-VpnConnection { [CmdletBinding()] param([switch]$AllUserConnection)
        if ($script:rasMode -eq 'failed') { throw 'RAS unavailable' }
        if ($script:rasMode -eq 'connected') { [pscustomobject]@{Name='Windows VPN';ConnectionStatus='Connected'} }
    }
}
Expect-Failure { & $network { Get-ZapretVpnState } } 'Windows'
& $network { $script:rasMode = 'empty' }
Expect-Failure { & $network { Get-ZapretVpnState } } 'Windows'
& $network { $script:rasMode = 'connected' }
Check ((& $network { Get-ZapretVpnState }).Connected) 'A known Windows VPN was lost when route inspection failed'
& $network { $script:rasMode = 'empty'; $script:adaptersFail = $false }
Check (-not (& $network { Get-ZapretVpnState }).Connected) 'Healthy providers could not report that VPN is off'
'PASS: network discovery distinguishes unavailable, connected and disconnected.'
