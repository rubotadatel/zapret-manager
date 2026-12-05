$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0
Add-Type -AssemblyName PresentationFramework
$root = Split-Path $PSScriptRoot -Parent
$window = [Windows.Markup.XamlReader]::Parse([IO.File]::ReadAllText((Join-Path $root 'MainWindow.xaml')))
$script:controls = @{}
foreach ($id in 'VpnRoutingMode','VpnRoutingPathsPanel','VpnRoutingPaths','VpnRoutingRemove','VpnRoutingSave','VpnRoutingReload') {
    $script:controls[$id] = $window.FindName($id)
}
$ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $root 'Start-ZapretManager.ps1'), [ref]$null, [ref]$null)
$script:saved = [pscustomobject]@{ Mode='All'; Include=@('C:\Apps\Game.exe','C:\Apps\Browser.exe'); Exclude=@('C:\Apps\Voice.exe'); Revision='test' }
function Get-ZapretVpnRouting { $script:saved.PSObject.Copy() }
function Set-ZapretVpnRouting { param($Mode,$Include,$Exclude,$Revision)
    if ($Revision -ne $script:saved.Revision) { throw 'Stale revision' }
    $script:saved = [pscustomobject]@{Mode=$Mode;Include=@($Include);Exclude=@($Exclude);Revision='saved'}
    Get-ZapretVpnRouting
}
function Set-UiStatus { param($Text,[switch]$Failure) if ($Failure) { throw $Text } }
try {
    foreach ($node in $ast.EndBlock.Statements) {
        if (($node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -in 'Read-VpnRoutingForm','Save-VpnRoutingForm','Show-VpnRoutingPaths') -or
                $node.Extent.Text -match '^\$script:controls\.VpnRouting(?:Mode|Paths|Remove|Reload|Save)\.Add_') {
            . ([scriptblock]::Create($node.Extent.Text))
        }
    }
    Read-VpnRoutingForm
    if ($controls.VpnRoutingPathsPanel.Visibility -ne 'Collapsed' -or $controls.VpnRoutingMode.SelectedValue -ne 'All') { throw 'Wrong default form' }
    $controls.VpnRoutingMode.SelectedValue = 'Include'
    if ($controls.VpnRoutingPaths.Items.Count -ne 2 -or $controls.VpnRoutingPathsPanel.Visibility -ne 'Visible') { throw "Missing include list; mode=$($controls.VpnRoutingMode.SelectedValue); visible=$($controls.VpnRoutingPathsPanel.Visibility); count=$($controls.VpnRoutingPaths.Items.Count); store=$($script:vpnRouting.Include.Count)" }
    $controls.VpnRoutingPaths.SelectedIndex = 0
    if (-not $controls.VpnRoutingRemove.IsEnabled) { throw 'Selected path must enable removal.' }
    $click = [Windows.Controls.Primitives.ButtonBase]::ClickEvent
    $controls.VpnRoutingRemove.RaiseEvent([Windows.RoutedEventArgs]::new($click))
    $controls.VpnRoutingMode.SelectedValue = 'Exclude'
    if ($controls.VpnRoutingPaths.Items[0] -cne 'C:\Apps\Voice.exe') { throw 'Lists mixed' }
    $controls.VpnRoutingSave.RaiseEvent([Windows.RoutedEventArgs]::new($click))
    if ($script:saved.Mode -cne 'Exclude' -or $script:saved.Include.Count -ne 1 -or $script:saved.Include[0] -cne 'C:\Apps\Browser.exe') { throw 'Save lost changes' }
    $controls.VpnRoutingMode.SelectedValue = 'All'
    $controls.VpnRoutingReload.RaiseEvent([Windows.RoutedEventArgs]::new($click))
    if ($controls.VpnRoutingMode.SelectedValue -cne 'Exclude' -or $controls.VpnRoutingPaths.Items.Count -ne 1) { throw 'Reload lost saved mode' }
    'PASS: WPF VPN routing default, both lists, removal, save and reload.'
} finally { $window.Close() }
