Set-StrictMode -Version 2.0
$script:dark = @{
    Page='#0E1623'; Surface='#172336'; Text='#E9F1FC'; Muted='#B2C4DD'; Line='#344960'
    Input='#203148'; Focus='#294D79'; Link='#92C2FF'; Danger='#FF9BAF'; Success='#72DEB3'
}
$script:darkMode = $false

function Set-ManagerTheme {
    param([Windows.Window]$Window, [ValidateSet('Dark','Light')][string]$Theme)
    $script:darkMode = $Theme -eq 'Dark'
    foreach ($name in $script:dark.Keys) {
        $key = 'Manager' + $name
        if (-not $Window.Resources.Contains("Light$key")) { $Window.Resources.Add("Light$key", $Window.Resources[$key]) }
        if ($script:darkMode) { $Window.Resources[$key] = [Windows.Media.BrushConverter]::new().ConvertFromString($script:dark[$name]) }
        else { $Window.Resources[$key] = $Window.Resources["Light$key"] }
    }
}

function Set-ManagerDialogTheme {
    param([Windows.Window]$Dialog)
    if (-not $script:darkMode) { return }
    $Dialog.Background = $script:dark.Page
    $Dialog.Foreground = $script:dark.Text
    if (-not $Dialog.Owner) { return }
    $parent = $Dialog.Owner.Resources
    foreach ($name in $script:dark.Keys) {
        $key = 'Manager' + $name
        $Dialog.Resources[$key] = $parent[$key]
    }
    foreach ($type in [Windows.Controls.Label], [Windows.Controls.CheckBox], [Windows.Controls.RadioButton],
            [Windows.Controls.TextBox], [Windows.Controls.ListBox], [Windows.Controls.ListBoxItem],
            [Windows.Controls.ComboBox], [Windows.Controls.ComboBoxItem], [Windows.Controls.DataGrid],
            [Windows.Controls.DataGridRow], [Windows.Controls.DataGridCell], [Windows.Controls.Primitives.DataGridColumnHeader]) {
        if ($parent.Contains($type)) { $Dialog.Resources[$type] = $parent[$type] }
    }
    $Dialog.Resources[[Windows.Controls.Button]] = $parent['ActionButton']
    $panel = $Dialog.FindName('StrategyPanel')
    if ($panel) {
        $panel.Background = $parent['ManagerInput']
        $panel.BorderBrush = $parent['ManagerLine']
    }
    $status = $Dialog.FindName('ListStatus')
    if ($status) { $status.Foreground = $parent['ManagerDanger'] }
}
Export-ModuleMember -Function Set-ManagerTheme, Set-ManagerDialogTheme
