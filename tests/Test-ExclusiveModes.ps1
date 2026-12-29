$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2
$project = Split-Path -Parent $PSScriptRoot
function Check([bool]$condition,[string]$explanation) { if (-not $condition) { throw $explanation } }
function Expect-Failure([scriptblock]$operation,[string]$contains) {
    $problem = ''
    try { & $operation | Out-Null } catch { $problem=$_.Exception.Message }
    Check ($problem.Contains($contains)) ("Expected '$contains'; received '$problem'")
}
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
$button = $tree.Find({
    param($node)
    $node -is [Management.Automation.Language.InvokeMemberExpressionAst] -and $node.Expression.Extent.Text -eq '$script:controls.StopBothButton' -and
        $node.Member.Value -eq 'Add_Click'
}, $true)
$click = $button.Arguments[0].ScriptBlock.GetScriptBlock()
$script:events = @()
$script:run = $null
$script:vpnConnected = $false
$script:vpnWarningActive = $false
$script:external = $false
$script:notices = 0
$script:managedVpn = @{Running=$false; InterfaceName='own-tun'}
$script:components = @{Zapret=@{Running=$false}; TgWsProxy=@{Running=$false}}
$script:controls = @{}
foreach ($key in 'VpnBadge','ExternalVpnDetails','VpnBanner','VpnBannerText','StopBothButton') { $script:controls[$key] = @{} }
function Get-PropertyValue($obj,$field) { if ($obj) { $obj[$field] } }
function Update-ManagedVpnStatus {}
function Get-ZapretVpnState {
    param($ExcludeInterfaceName)
    if ($script:managedVpn.Running -and $ExcludeInterfaceName -cne 'own-tun') { throw 'Managed tunnel was not excluded' }
    @{Connected=$script:external;Name=if ($script:external) {'ThirdParty'} else {''}}
}
function Test-StrategyTestOperation { $false }
function Show-VpnNotice { $script:notices++ }
function Start-ManagerAction { param($Action) $script:events += $Action }
function Stop-ZapretManagedVpn { $script:events += 'StopVpn' }
function Set-ZapretServiceRunning { $script:events += 'ChangeZapret' }
function Stop-ManagedTgWsProxy { $script:events += 'StopTgWs' }

function Test-VpnObserverState {
    param([int]$ExpectedNotices, [string]$StopLabel = '')
    # Poll several times so a notification repeated by the timer cannot go unnoticed.
    1..3 | ForEach-Object { Update-VpnStatus }
    $view = $script:controls
    $expectedBanner = if ($StopLabel) { 'Visible' } else { 'Collapsed' }
    $expectedExternal = if ($script:external) { 'Visible' } else { 'Collapsed' }
    $context = "managed=$($script:managedVpn.Running) external=$($script:external) zapret=$($script:components.Zapret.Running) tgws=$($script:components.TgWsProxy.Running)"
    Check $script:testVpnStateKnown "VPN observer failed ($context) $($view.VpnBadge.ToolTip)"
    Check ($script:vpnConnected -eq ($script:external -or $script:managedVpn.Running)) "Incorrect VPN state ($context)"
    Check ($view.ExternalVpnDetails.Visibility -ceq $expectedExternal) "Wrong external client indication ($context)"
    Check ($view.VpnBanner.Visibility -ceq $expectedBanner) "Wrong conflict banner visibility ($context)"
    if ($StopLabel) {
        Check ($view.StopBothButton.Content -ceq $StopLabel) "Wrong manual action ($context)"
        Check (($view.VpnBannerText.Text.Contains('Zapret') -eq $script:components.Zapret.Running) -and
            ($view.VpnBannerText.Text.Contains('TgWs') -eq $script:components.TgWsProxy.Running)) "Wrong affected components ($context)"
    }
    Check ($script:notices -eq $ExpectedNotices) "Expected $ExpectedNotices notices, got $script:notices ($context)"
    Check ($script:events.Count -eq 0) "Observer launched actions without a click ($context)"
    if ($StopLabel) {
        $action = if ($script:components.Zapret.Running -and $script:components.TgWsProxy.Running) { 'StopBoth' }
            elseif ($script:components.Zapret.Running) { 'StopZapret' } else { 'StopTgWsProxy' }
        & $click
        Check (($script:events -join ',') -ceq $action) "Manual stop sent the wrong command ($context)"
        $script:events = @()
    }
}

foreach ($mode in 'managed','external','both') {
    $script:notices = 0
    $script:components.Zapret.Running = $false
    $script:components.TgWsProxy.Running = $false
    $script:external = $mode -in 'external','both'
    $script:managedVpn.Running = $mode -in 'managed','both'
    Test-VpnObserverState 0

    $script:components.Zapret.Running = $true
    Test-VpnObserverState 1 'Остановить Zapret'
    $script:components.TgWsProxy.Running = $true
    Test-VpnObserverState 1 'Остановить оба'
    $script:components.Zapret.Running = $false
    Test-VpnObserverState 1 'Остановить TgWs Proxy'
    $script:components.TgWsProxy.Running = $false
    Test-VpnObserverState 1

    $script:components.TgWsProxy.Running = $true
    Test-VpnObserverState 2 'Остановить TgWs Proxy'
    $script:external = $false
    $script:managedVpn.Running = $false
    Test-VpnObserverState 2
    $script:components.Zapret.Running = $true
    Test-VpnObserverState 2
    $script:external = $mode -in 'external','both'
    $script:managedVpn.Running = $mode -in 'managed','both'
    Test-VpnObserverState 3 'Остановить оба'
    $script:external = $false
    $script:managedVpn.Running = $false
    Test-VpnObserverState 3
}
'PASS: managed and external VPN coexistence, optional stops and one notice per continuous conflict.'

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

& $network {
    $script:targetIndex = 42
    function script:Get-NetAdapter { [CmdletBinding()] param([switch]$IncludeHidden)
        [pscustomobject]@{Name='Ethernet'; Status='Up'; HardwareInterface=$true; ifIndex=1}
        [pscustomobject]@{Name='Test'; InterfaceDescription='sing-tun Tunnel'; Status='Up'; HardwareInterface=$false; ifIndex=42}
    }
    function script:Get-NetRoute { [CmdletBinding()] param($DestinationPrefix)
        [pscustomobject]@{DestinationPrefix='0.0.0.0/0'; InterfaceIndex=1; State='Alive'; RouteMetric=10; InterfaceMetric=15}
    }
    function script:Find-NetRoute { [CmdletBinding()] param($RemoteIPAddress)
        if ($RemoteIPAddress -ne '1.1.1.1') { throw 'Unexpected endpoint' }
        [pscustomobject]@{DestinationPrefix='0.0.0.0/2'; InterfaceIndex=$script:targetIndex}
    }
}
Check ((& $network { Get-ZapretVpnState }).InterfaceIndex -eq 42) 'Missed a split tunnel used by the HTTPS test'
Check (-not (& $network { Get-ZapretVpnState -ExcludeInterfaceName Test }).Connected) 'Counted the managed tunnel as external'
& $network { $script:targetIndex=1 }
Check (-not (& $network { Get-ZapretVpnState }).Connected) 'Counted an idle VPN adapter without a route'
'PASS: split tunnel lookup detects a routed VPN and excludes idle or managed interfaces.'
