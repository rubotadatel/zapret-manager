[CmdletBinding()]
param()
Set-StrictMode -Version 2
$ErrorActionPreference = 'Stop'
$appDirectory = Split-Path -Parent $PSScriptRoot
$entry = Join-Path $appDirectory 'Start-ZapretManager.ps1'
$code = [IO.File]::ReadAllText($entry)
$ast = [Management.Automation.Language.Parser]::ParseFile($entry,[ref]$null,[ref]$null)
function Check($ok, $what) { if (-not $ok) { throw $what } }
function Dispatch-Layout {
    $script:window.Dispatcher.Invoke([action]{},[Windows.Threading.DispatcherPriority]::ApplicationIdle)
    $script:window.Content.UpdateLayout()
}
function Load-Section($start,$end) {
    $i = $code.IndexOf($start,[StringComparison]::Ordinal)
    $j = $code.IndexOf($end,$i,[StringComparison]::Ordinal)
    [scriptblock]::Create($code.Substring($i,$j-$i).Replace('$appDirectory = $PSScriptRoot',''))
}
. (Load-Section 'Add-Type -AssemblyName PresentationFramework' "Import-Module (Join-Path $([char]36)appDirectory 'ZapretManager.WorkerFiles.psm1')")
foreach ($func in 'Get-PropertyValue','Set-UiStatus','Test-VpnSubscription','Test-VpnServerList','Get-VpnLatencyLabel',
    'Get-FastestVpnServer','Set-VpnButtons','Save-VpnLocation','Update-VpnServers','Update-VpnProfiles',
    'Connect-SelectedVpn','Close-LiveVpnProbe','Show-LiveVpnReading','Update-LiveVpnProbe') {
    $def = $ast.Find({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $func},$false)
    . ([scriptblock]::Create($def.Extent.Text))
}
# Use a private registry stand-in to verify the quoted login command without
# changing Windows startup entries, including on a machine with a prior release.
$source=[IO.File]::ReadAllText((Join-Path $appDirectory 'ZapretManager.Preferences.psm1'))
$memory = [pscustomobject]@{ Value=''; Name=''; Path='' }
$memory | Add-Member ScriptMethod CreateSubKey { param($path) $this.Path=$path; $this }
$memory | Add-Member ScriptMethod OpenSubKey { param($path) if ($this.Path -eq $path) { $this } }
$memory | Add-Member ScriptMethod SetValue { param($name,$value,$kind) $this.Name=$name; $this.Value=$value }
$memory | Add-Member ScriptMethod GetValue { param($name,$default) if ($name -eq $this.Name) { $this.Value } else { $default } }
$memory | Add-Member ScriptMethod DeleteValue { param($name,$missing) if ($name -eq $this.Name) { $this.Value='' } }
$memory | Add-Member ScriptMethod Dispose {}
$scriptCode=$source.Replace('[Microsoft.Win32.Registry]::CurrentUser','$script:registry')
$mock = New-Module -ScriptBlock ([scriptblock]::Create($scriptCode))
& $mock {
    param($fixture)
    $script:registry=$fixture
    $exe = [Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
    Set-ManagerStartup $exe $true
    if (-not (Get-ManagerStartup $exe) -or $fixture.Value -cne ('"'+$exe+'"') -or
        $fixture.Path -cne 'Software\Microsoft\Windows\CurrentVersion\Run') { throw 'Incorrect startup command' }
    Set-ManagerStartup $exe $false
    if (Get-ManagerStartup $exe) { throw 'Failed to disable automatic startup' }
    $fixture.Value='another installation'
    Set-ManagerStartup $exe $false
    if ($fixture.Value -ne 'another installation') { throw 'Replaced unrelated command' }
} $memory
Remove-Module $mock
$mod = Import-Module (Join-Path $appDirectory 'ZapretManager.Preferences.psm1') -PassThru -Force
& $mod {
    $script:values = @{}
    function script:Get-ManagerPreference($Name) { $script:values[$Name] }
    function script:Set-ManagerPreference($Name,$Value) { $script:values[$Name]=$Value }
}
$ManagerExecutable = ''
$script:run = $script:appUpdateInstallTask = $null
$script:vpnEngineLoaded = $script:vpnStorageLoaded = $true
$script:updatingLocations = $script:updatingVpnProfiles = $false
$script:vpnLatencies = @{}
$script:managedVpn = [pscustomobject]@{Running=$false;ProfileId='';ServerId='';ServerName=''}
function Get-ZapretVpnProfiles {
    [pscustomobject]@{ Id='a'*32; Name='Работа'; Scheme='yaml' }
    [pscustomobject]@{ Id='b'*32; Name='Подписка'; Scheme='https' }
}
function Get-ZapretVpnServers($Id) {
    [pscustomobject]@{Id='1'*64; Name='Амстердам'; Protocol='vless'}
    [pscustomobject]@{Id='2'*64; Name='Франкфурт'; Protocol='trojan'}
}
$script:actions = @()
function Start-ManagerAction($Action,$VpnProfileId,$VpnServerId) {
    $script:actions += "$Action/$VpnProfileId/$VpnServerId"
}
. (Load-Section '$preferences = Get-ManagerSettings' '$script:controls.PreferencesNav.Add_Checked')
. (Load-Section '$script:controls.VpnServerPicker.Add_SelectionChanged' '$script:controls.VpnRefreshButton.Add_Click')
$ui=$script:controls
$size=[Windows.Size]::new(1100,720)
$window.Content.Measure($size)
$window.Content.Arrange([Windows.Rect]::new($size))
Dispatch-Layout
Check ($ui.LivePingInterval.SelectedValue -eq '15' -and $script:pingSeconds -eq 15) 'Wrong default interval'
Check (-not $ui.LaunchAtLogin.IsEnabled -and -not $ui.LaunchAtLogin.IsChecked) 'Startup must be disabled outside EXE'
$light = $window.Background.ToString()
$ui.DarkTheme.IsChecked=$true
Dispatch-Layout
Check ($window.Background.ToString() -ne $light -and (Get-ManagerSettings).Theme -eq 'Dark') 'Dark theme did not apply'
$dlg=[Windows.Window]::new()
$null=[Windows.Interop.WindowInteropHelper]::new($window).EnsureHandle()
$dlg.Owner=$window
Set-ManagerDialogTheme $dlg
Check ($dlg.Background.ToString() -eq $window.Background.ToString()) 'Dialog did not follow the theme'
$dlg.Close()
$ui.LightTheme.IsChecked=$true
Check ($window.Background.ToString() -eq $light -and (Get-ManagerSettings).Theme -eq 'Light') 'Light theme did not restore'
Set-ManagerVpnChoice ('b'*32) ('2'*64)
. (Load-Section '$initialProfile = [string]' 'Initialize-AutomaticUpdatePreferences')
Dispatch-Layout
Check ($ui.VpnProfileList.SelectedIndex -eq 1 -and $ui.VpnServerPicker.SelectedIndex -eq 1 -and $ui.HomeServerPicker.SelectedIndex -eq 1) 'Startup lost the last location'
$ui.HomeServerPicker.SelectedIndex = 0
Dispatch-Layout
Check ($ui.VpnServerPicker.SelectedIndex -eq 0 -and (Get-ManagerVpnChoice).ServerId -ceq ('1'*64)) 'Home selection did not persist'
$ui.VpnServerPicker.SelectedIndex = 1
Dispatch-Layout
Check ($ui.HomeServerPicker.SelectedIndex -eq 1 -and (Get-ManagerVpnChoice).ServerId -ceq ('2'*64)) 'VPN selection did not persist'
Update-VpnProfiles ('a'*32)
Dispatch-Layout
Check ($ui.HomeRefreshServers.Visibility -eq 'Collapsed' -and $ui.HomeServerPicker.SelectedIndex -eq 0) 'Local YAML settings wrong'
Update-VpnProfiles ('b'*32)
Dispatch-Layout
Check ($ui.HomeServerPicker.SelectedIndex -eq 1 -and $ui.HomeRefreshServers.IsEnabled) 'Lost profile-specific location'
$script:managedVpn = [pscustomobject]@{Running=$true;ProfileId='b'*32;ServerId='1'*64;ServerName='Амстердам'}
Set-VpnButtons
Dispatch-Layout
Check ($ui.HomeSwitchServer.Visibility -eq 'Visible' -and $ui.VpnDisconnectButton.IsEnabled -and $ui.HomeSwitchServer.IsEnabled) 'Cannot switch online'
foreach ($button in $ui.HomeRefreshServers,$ui.HomeSwitchServer) {
    $button.RaiseEvent([Windows.RoutedEventArgs]::new([Windows.Controls.Button]::ClickEvent))
}
Check ($actions.Count -eq 2 -and $actions[0] -eq ('VpnRefresh/'+'b'*32+'/') -and $actions[1] -eq ('VpnConnect/'+'b'*32+'/'+'2'*64)) 'Unexpected actions'
$ui.HomeServerPicker.SelectedIndex = 0
Dispatch-Layout
Check (-not $ui.VpnConnectButton.IsEnabled -and $ui.HomeSwitchServer.Visibility -eq 'Collapsed') 'Connected location should not need a switch'
'PASS: WPF themes, location persistence, profile isolation, subscription refresh and switching commands.'
$dir = Join-Path ([IO.Path]::GetTempPath()) ('vpn-ui-'+[guid]::NewGuid().ToString('N'))
$null = [IO.Directory]::CreateDirectory($dir)
$fake = Join-Path $dir 'ZapretManager.VpnEngine.psm1'
try {
    $appDirectory = $dir
    [IO.File]::WriteAllText($fake,'function Measure-ZapretActiveVpnLatency { 43 }')
    $script:managedVpn | Add-Member NoteProperty NeedsReconnect $true
    $script:managedVpn | Add-Member NoteProperty ProbeSession ''
    $ui.LivePingInterval.SelectedValue = '30'
    Dispatch-Layout
    Update-LiveVpnProbe
    Check (-not $script:liveProbe -and $ui.HomeVpnPing.Text -like '*переподключите VPN*' -and
        $ui.LiveVpnPing.ToolTip -like '*старой версии*') 'A legacy session must explain how to enable measurement without making requests'
    $script:managedVpn.NeedsReconnect = $false
    $script:managedVpn.ProbeSession = 'current'
    Update-LiveVpnProbe
    Check ($script:liveProbe -and (Get-ManagerSettings).Interval -eq 30) 'Live probe did not start'
    Check ($script:liveProbe.Handle.AsyncWaitHandle.WaitOne(5000)) 'Live probe timeout'
    Update-LiveVpnProbe
    Check ($ui.HomeVpnPing.Text -like '*43 мс' -and $ui.LiveVpnPing.Text -eq $ui.HomeVpnPing.Text -and -not $script:liveProbe) 'Missing result or extra probe'
    Import-Module (Join-Path (Split-Path -Parent $PSScriptRoot) 'ZapretManager.VpnUrlLatency.psm1') -ErrorAction Stop
    Initialize-VpnUrlTransport
    [IO.File]::WriteAllText($fake,'function Measure-ZapretActiveVpnLatency { throw [ZapretManager.VpnEndpointException]::new($true) }')
    $script:nextLivePing = [datetime]::MinValue
    Update-LiveVpnProbe
    Check ($script:liveProbe.Handle.AsyncWaitHandle.WaitOne(5000)) 'Timeout simulation stalled'
    $script:nextLivePing = [datetime]::MinValue
    Update-LiveVpnProbe
    Check ($ui.LiveVpnPing.Text -like 'Было 43 мс в *' -and $ui.HomeVpnPing.ToolTip -like '*тестового сайта*' -and
        -not $script:liveProbe) 'A single timeout hid the previous success, or caused immediate retries'
    $script:managedVpn.ProbeSession = 'other'
    foreach ($case in @(
        @{ Code='throw [InvalidOperationException]::new("private data")'; Label='Замер недоступен' }
        @{ Code='throw [ZapretManager.VpnEndpointException]::new($true)'; Label='HTTPS · нет замера' }
        @{ Code='throw [ZapretManager.VpnEndpointException]::new($false)'; Label='HTTPS · нет замера' }
    )) {
        [IO.File]::WriteAllText($fake,('function Measure-ZapretActiveVpnLatency { ' + $case.Code + ' }'))
        $script:nextLivePing = [datetime]::MinValue
        Update-LiveVpnProbe
        Check ($script:liveProbe.Handle.AsyncWaitHandle.WaitOne(5000)) 'Error probe timeout'
        Update-LiveVpnProbe
        Check ($ui.HomeVpnPing.Text -ceq $case.Label -and $ui.LiveVpnPing.ToolTip -notlike '*private data*') ("Incorrect measurement status: " + $ui.HomeVpnPing.Text)
    }
    [IO.File]::WriteAllText($fake,'function Measure-ZapretActiveVpnLatency { 54 }')
    $script:managedVpn.ProbeSession = 'restarted'
    Update-LiveVpnProbe
    Check ($script:liveProbe -and $ui.HomeVpnPing.Visibility -eq 'Collapsed') 'Reconnecting to the same server did not invalidate its previous measurement'
    Check ($script:liveProbe.Handle.AsyncWaitHandle.WaitOne(5000)) 'Recovery probe timeout'
    Update-LiveVpnProbe
    Check ($ui.HomeVpnPing.Text -like '*54 мс') 'Probe did not recover'
    $script:managedVpn.ServerId='2'*64
    Update-LiveVpnProbe
    Check ($script:liveProbe -and $ui.HomeVpnPing.Visibility -eq 'Collapsed') 'Old server measurement visible'
    $ui.LivePingInterval.SelectedValue='0'
    Dispatch-Layout
    if ($script:liveProbe) { $null = $script:liveProbe.Handle.AsyncWaitHandle.WaitOne(5000) }
    Update-LiveVpnProbe
    Check ((Get-ManagerSettings).Interval -eq 0 -and -not $script:liveProbe -and $ui.HomeVpnPing.Visibility -eq 'Collapsed') 'Disabled probe still active'
    'PASS: legacy hint, local and network errors, recovery, interval preferences, stale results and disable.'
} finally {
    Close-LiveVpnProbe
    [IO.File]::Delete($fake)
    [IO.Directory]::Delete($dir)
    $window.Close()
}
