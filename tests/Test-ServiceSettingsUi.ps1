$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0
Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase
$root = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $root 'ZapretManager.Profiles.psm1') -Force
$window = [Windows.Markup.XamlReader]::Parse([IO.File]::ReadAllText((Join-Path $root 'MainWindow.xaml')))
$script:controls = @{}
$names = 'PageTitle','YoutubeWsPanel','YoutubeWsModePicker','FlowsealAutoCheckPanel','ServiceSettingsNav','ServiceSettingsForm','GameModePicker','GamePortRanges','GameTcpPorts','GameUdpPorts',
    'IpSetModePicker','IpSetLoadedOption','IpSetListHint','FlowsealAutoCheck','ServiceSettingsHint',
    'SaveServiceSettingsButton','ReloadServiceSettingsButton'
foreach ($name in $names) {
    $script:controls[$name] = $window.FindName($name)
    if (-not $script:controls[$name]) { throw "Missing $name" }
}
$tokens = $errors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $root 'Start-ZapretManager.ps1'), [ref]$tokens, [ref]$errors)
if ($errors) { throw $errors[0] }
foreach ($node in $ast.EndBlock.Statements) {
    if ($node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -in
        'Read-ServiceSettingsForm','Get-ServiceSettingsDraft','Update-ServiceSettingsControls','Get-PropertyValue') {
        . ([scriptblock]::Create($node.Extent.Text))
    } elseif ($node.Extent.Text -match '^\$script:controls\.(GameModePicker|YoutubeWsModePicker|IpSetModePicker|GameTcpPorts|GameUdpPorts|FlowsealAutoCheck|ReloadServiceSettingsButton|SaveServiceSettingsButton)\.Add_') {
        . ([scriptblock]::Create($node.Extent.Text))
    }
}
$script:fixture = [pscustomobject]@{
    Engine = 'Zapret1'; YoutubeWsMode = $null; GameMode = 'all'; TcpPorts = '80,443'; UdpPorts = '1024-65535'; SupportsPortRanges = $true
    IpSetMode = 'any'; CanLoadIpSet = $false; AutoUpdateCheck = $true; Revision = 'a' * 64
}
$script:state = [pscustomobject]@{ Engine = 'Zapret1'; Running = $true }
$script:run = $script:appUpdateInstallTask = $null
$script:hasInstall = $true
function Get-ZapretServiceSettings { $script:fixture }
function Get-ZapretFolder { if ($script:hasInstall) { $root } }
function Start-ManagerAction {
    param([string]$Action, [string]$FileText)
    if ($Action -ne 'SetZapretServiceSettings') { throw "Unexpected action: $Action" }
    $script:sent = $FileText | ConvertFrom-Json
}
Read-ServiceSettingsForm
if ($controls.GameModePicker.SelectedValue -ne 'all' -or $controls.IpSetLoadedOption.IsEnabled -or
    -not $controls.FlowsealAutoCheck.IsChecked -or $controls.SaveServiceSettingsButton.IsEnabled) { throw 'Incorrect initial form.' }
$controls.GameModePicker.SelectedValue = 'udp'
if (-not $controls.SaveServiceSettingsButton.IsEnabled) { throw 'Game mode change not detected.' }
$controls.GameUdpPorts.Text = '80-79'
if ($controls.SaveServiceSettingsButton.IsEnabled -or $controls.ServiceSettingsHint.Text -notmatch 'UDP') {
    throw 'Invalid ports were accepted.'
}
$controls.GameUdpPorts.Text = ' 80, 443 '
$controls.IpSetModePicker.SelectedValue = 'none'
$controls.FlowsealAutoCheck.IsChecked = $false
$controls.SaveServiceSettingsButton.RaiseEvent([Windows.RoutedEventArgs]::new([Windows.Controls.Primitives.ButtonBase]::ClickEvent))
if (@($script:sent.PSObject.Properties).Count -ne 6 -or $sent.GameMode -ne 'udp' -or $sent.IpSetMode -ne 'none' -or
    $sent.TcpPorts -ne '80,443' -or $sent.UdpPorts -ne '80,443' -or $sent.AutoUpdateCheck -ne $false -or
    $sent.ExpectedRevision -cne $fixture.Revision) { throw 'Wrong settings request.' }
$script:run = [pscustomobject]@{ Action = 'TestAll' }
Update-ServiceSettingsControls
if ($controls.ServiceSettingsForm.IsEnabled -or $controls.SaveServiceSettingsButton.IsEnabled) { throw 'Busy form is editable.' }
$script:run = $null
$fixture.SupportsPortRanges = $false
$fixture.CanLoadIpSet = $true
$fixture.IpSetMode = 'loaded'
$controls.ReloadServiceSettingsButton.RaiseEvent([Windows.RoutedEventArgs]::new([Windows.Controls.Primitives.ButtonBase]::ClickEvent))
if ($controls.GamePortRanges.Visibility -ne 'Collapsed' -or $controls.IpSetModePicker.SelectedValue -ne 'loaded' -or
    $script:serviceSettingsDirty -or $controls.SaveServiceSettingsButton.IsEnabled) { throw 'Legacy package was shown incorrectly.' }
$fixture.Engine = $state.Engine = 'Zapret2'
$fixture.YoutubeWsMode = 'ws-disorder'
$fixture.SupportsPortRanges = $true
$fixture.AutoUpdateCheck = $false
Read-ServiceSettingsForm
if ($controls.PageTitle.Text -notmatch 'Zapret 2' -or $controls.YoutubeWsPanel.Visibility -ne 'Visible' -or
    $controls.YoutubeWsModePicker.SelectedValue -ne 'ws-disorder' -or $controls.FlowsealAutoCheckPanel.Visibility -ne 'Collapsed' -or
    $controls.SaveServiceSettingsButton.IsEnabled) { throw 'Incorrect Flowseal Zapret 2 settings.' }
$controls.YoutubeWsModePicker.SelectedValue = 'ws-fake'
if (-not $controls.SaveServiceSettingsButton.IsEnabled) { throw 'Changing YouTube WS did not enable Apply.' }
$controls.SaveServiceSettingsButton.RaiseEvent([Windows.RoutedEventArgs]::new([Windows.Controls.Primitives.ButtonBase]::ClickEvent))
if ($script:sent.YoutubeWsMode -ne 'ws-fake' -or $script:sent.AutoUpdateCheck -or @($script:sent.PSObject.Properties).Count -ne 7) { throw 'Incorrect Zapret 2 broker request.' }
$script:hasInstall = $false
Read-ServiceSettingsForm
if ($controls.ServiceSettingsForm.Visibility -ne 'Collapsed' -or $controls.SaveServiceSettingsButton.IsEnabled -or
    -not $controls.ServiceSettingsHint.Text) { throw 'Missing installation is editable.' }
'Settings UI, validation, broker payload, legacy package and busy states passed.'
