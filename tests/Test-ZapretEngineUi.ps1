param([string]$Executable)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0
Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase
$root = Split-Path $PSScriptRoot -Parent
$layout = [IO.File]::ReadAllText((Join-Path $root 'MainWindow.xaml'))
$window = [Windows.Markup.XamlReader]::Parse($layout)
$script:controls = @{}
$xml = [xml]$layout
$namespaces = [Xml.XmlNamespaceManager]::new($xml.NameTable)
$namespaces.AddNamespace('x', 'http://schemas.microsoft.com/winfx/2006/xaml')
foreach ($attribute in $xml.SelectNodes('//@x:Name', $namespaces)) {
    $control = $window.FindName($attribute.Value)
    if ($control) { $controls[$attribute.Value] = $control }
}
$errors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $root 'Start-ZapretManager.ps1'), [ref]$null, [ref]$errors)
if ($errors) { throw $errors[0] }
foreach ($node in $ast.EndBlock.Statements) {
    if (($node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -in
        'Update-ManagerStatus','Start-ManagerAction','Receive-ManagerAction','Set-DashboardButtons','Get-PropertyValue','Set-ZapretLockState',
        'Get-ZapretFolder','Test-StrategyTestOperation','Get-ProfileDisplayName') -or
        $node.Extent.Text -match '^\$script:(?:testActions|adminActions|operationMessages)\s*=' -or
        $node.Extent.Text -match '^\$script:controls\.(?:SelectZapret[12]|InstallZapret2)Button\.Add_Click') {
        . ([scriptblock]::Create($node.Extent.Text))
    }
}

# Intercept only the system-facing boundaries. Button events, the dashboard's
# refresh/action functions, broker allowlist and worker parameter metadata are real.
$fixture = [pscustomobject]@{ Engine = 'Zapret1'; InstallPath = ''; Zapret2Path = ''; Profiles = @(); ActiveProfile = ''; Running = $false; ServiceStatus = 'Missing' }
function Get-ZapretState { $fixture }
function Get-ZapretManagerHomeState {
    [pscustomobject]@{
        Zapret = [pscustomobject]@{ Engine = $fixture.Engine; Installed = [bool]$fixture.InstallPath; Running = $false }
        TgWsProxy = [pscustomobject]@{ Installed = $false; Running = $false }
    }
}
function Set-UiStatus { param([string]$Text, [switch]$Failure) $script:failure = [bool]$Failure; $script:message = $Text }
function Get-ZapretWorkerResultPath { param($RunId, [switch]$Protected) if (-not $Protected) { throw 'Unprotected action.' }; 'result.json' }
function Update-ReleasesDisplay {}
function Test-ReleaseAvailable { $false }
function Test-DnsChange { $false }
function Update-AppUpdateControls {}
function Set-VpnButtons {}

$script:run = $script:appUpdateInstallTask = $script:lastAutotune = $null
$script:releases = @{}
$script:page = 'Tests'
$script:vpnConnected = $script:failure = $false
$portableExecutable = 'fixture.exe'
$AdminSession = [pscustomobject]@{ IsConnected = $true; Fields = $null }
$AdminSession | Add-Member ScriptMethod Begin {
    param($action, $runId, $profile, $tag, $index, $provider, $vpn, $server)
    $this.Fields = [string[]]@($action, $runId, $profile, $tag, $index, $provider, $vpn, $server, '')
    'fixture task'
}

if ($Executable) {
    $assembly = [Reflection.Assembly]::LoadFrom((Resolve-Path -LiteralPath $Executable).ProviderPath)
} else {
    $stub = @'
internal static partial class Launcher {
    private const string OperationsWorker = "Invoke-ZapretManagerOperations.ps1", ActionWorker = "Invoke-ZapretManagerAction.ps1", AppPath = "fixture.exe";
    private static int RunWorker(byte[] a, Dictionary<string,byte[]> b, string s, string[] args, string p) { throw new InvalidOperationException(); }
}
'@
    $types = Add-Type -TypeDefinition ([IO.File]::ReadAllText((Join-Path $root 'AdminSession.cs')) + [Environment]::NewLine + $stub) -PassThru
    $assembly = $types[0].Assembly
}
$broker = $assembly.GetType('Launcher').GetMethod('TryBuildAdminWorkerArguments', [Reflection.BindingFlags]'NonPublic,Static')
$worker = Get-Command (Join-Path $root 'Invoke-ZapretManagerOperations.ps1')
$validEngines = $worker.Parameters['Engine'].Attributes | Where-Object { $_ -is [Management.Automation.ValidateSetAttribute] }
if (($validEngines.ValidValues -join ',') -cne 'Zapret1,Zapret2') { throw 'Worker engine values differ from the two selectors.' }
function Read-Route([string[]]$Fields) {
    $call = [object[]]::new(5)
    $call[0] = $Fields
    $call[1] = [Security.Principal.SecurityIdentifier]::new('S-1-5-18')
    $ok = $broker.Invoke($null, $call)
    [pscustomobject]@{ Accepted = $ok; Script = $call[2]; Arguments = $call[3]; Text = $call[4] }
}
function Test-ClickRoute([string]$Engine) {
    $button = $controls["Select$($Engine)Button"]
    if (-not $button.IsEnabled) { throw "Selector disabled for $Engine." }
    $button.RaiseEvent([Windows.RoutedEventArgs]::new([Windows.Controls.Primitives.ButtonBase]::ClickEvent))
    if ($script:failure -or $null -eq $script:run -or -not $script:run.ProtectedResult) { throw 'UI did not submit a protected request.' }
    $route = Read-Route $AdminSession.Fields
    if (-not $route.Accepted -or $route.Script -cne $worker.Name -or $route.Text -or $route.Arguments.Count -ne 8 -or
        $route.Arguments[0] -cne '-Action' -or $route.Arguments[1] -cne 'SelectZapretEngine' -or
        $route.Arguments[6] -cne '-Engine' -or $route.Arguments[7] -cne $Engine) { throw "Wrong worker route for $Engine." }
    if ($controls.SelectZapret1Button.IsEnabled -or $controls.SelectZapret2Button.IsEnabled) { throw 'Selector enabled during pending operation.' }
    $script:run = $null
    Set-DashboardButtons
}
try {
    Update-ManagerStatus
    if (-not $controls.SelectZapret1Button.IsEnabled -or -not $controls.SelectZapret2Button.IsEnabled -or
        $controls.TestsImportStrategyButton.IsEnabled -or $controls.TestAllButton.IsEnabled -or
        $controls.TestsEmptyPanel.Visibility -ne 'Visible') { throw 'Unexpected new installation state.' }
    if (-not $controls.InstallZapret2Button.IsEnabled -or $controls.AutotuneButton.IsEnabled) { throw 'Wrong install controls on a clean machine.' }
    $controls.InstallZapret2Button.RaiseEvent([Windows.RoutedEventArgs]::new([Windows.Controls.Primitives.ButtonBase]::ClickEvent))
    $install = Read-Route $AdminSession.Fields
    if (-not $install.Accepted -or $install.Arguments[1] -cne 'InstallZapret2' -or $install.Arguments.Count -ne 6 -or
        $controls.InstallZapret2Button.IsEnabled) { throw 'Standalone install did not use its dedicated broker route.' }
    $script:run = $null
    $AdminSession.Fields[0] = 'RemoveZapret2'
    $delete = Read-Route $AdminSession.Fields
    if (-not $delete.Accepted -or $delete.Arguments[1] -cne 'RemoveZapret2') { throw 'Remove route missing.' }
    $AdminSession.Fields[0] = 'AutoUpdateZapret2'
    $AdminSession.Fields[3] = '2.0.1'
    $auto = Read-Route $AdminSession.Fields
    if (-not $auto.Accepted -or $auto.Arguments[7] -cne '2.0.1') { throw 'Automatic update route missing.' }
    $AdminSession.Fields[3] = 'file.exe'
    if ((Read-Route $AdminSession.Fields).Accepted) { throw 'Invalid tag accepted.' }
    $fixture.Zapret2Path = $root
    Update-ManagerStatus
    if (-not $controls.RemoveZapret2Button.IsEnabled -or $controls.InstallZapret2Button.Content -cne 'Обновить' -or $controls.HomeEngineTitle.Text -cne 'Zapret') {
        throw 'Installing the alternate engine should keep the selected engine.'
    }
    $controls.InstallZapret2Button.RaiseEvent([Windows.RoutedEventArgs]::new([Windows.Controls.Primitives.ButtonBase]::ClickEvent))
    $update = Read-Route $AdminSession.Fields
    if (-not $update.Accepted -or $update.Arguments[1] -cne 'UpdateZapret2') { throw 'Update button bypassed the approved worker route.' }
    $script:run = $null
    Set-DashboardButtons
    Test-ClickRoute Zapret1
    Test-ClickRoute Zapret2
    $fixture.InstallPath = $root
    $fixture.Profiles = @('general.bat')
    foreach ($engine in 'Zapret1','Zapret2') {
        $fixture.Engine = $engine
        Update-ManagerStatus
        $classic = $engine -eq 'Zapret1'
        $expected = if ($classic) { 'Zapret' } else { 'Zapret 2' }
        if ($controls.HomeEngineTitle.Text -cne $expected -or -not $controls.EngineStatusText.Text.EndsWith($expected) -or
            $controls.SelectZapret1Button.IsEnabled -eq $classic -or $controls.SelectZapret2Button.IsEnabled -ne $classic -or
            -not $controls.TestsImportStrategyButton.IsEnabled -or -not $controls.TestAllButton.IsEnabled -or
            -not $controls.AutotuneButton.IsEnabled -or $controls.AutotuneButton.Visibility -ne 'Visible') { throw "Wrong installed controls for $engine." }
        if ($classic) { Test-ClickRoute Zapret2 } else { Test-ClickRoute Zapret1 }
    }
    foreach ($pending in 'StopPending','StartPending') {
        $fixture.ServiceStatus = $pending
        $script:run = [pscustomobject]@{
            AdminTask = [Threading.Tasks.Task]::FromResult(1460)
            ProtectedResult = $true
            Action = 'Switch'
        }
        Receive-ManagerAction
        if ($script:run -or -not $script:failure -or $script:message -notlike '*Остальные функции доступны*' -or
            $controls.BusyProgress.Visibility -ne 'Collapsed' -or $controls.ZapretToggleButton.IsEnabled -or
            $controls.SelectZapret1Button.IsEnabled -or $controls.SelectZapret2Button.IsEnabled -or
            $controls.TestAllButton.IsEnabled -or -not $controls.TgToggleButton.IsEnabled -or
            -not $controls.RefreshDnsButton.IsEnabled -or $controls.ServiceText.Text -notlike 'Windows*') {
            throw "UI did not release a timed out operation safely: $pending / $script:message"
        }
        $fixture.ServiceStatus = 'Stopped'
        Update-ManagerStatus
        if (-not $controls.ZapretToggleButton.IsEnabled -or -not $controls.TestAllButton.IsEnabled) { throw 'Buttons stayed locked after transition' }
        $script:failure = $false
    }
    $fixture | Add-Member NoteProperty LegacyZapret2Selected $true
    Update-ManagerStatus
    if (-not $controls.SelectZapret2Button.IsEnabled) { throw 'Cannot migrate an active legacy Zapret 2 folder.' }
    $fixture.LegacyZapret2Selected = $false
    $fixture.Profiles = @()
    Update-ManagerStatus
    if (-not $controls.AutotuneButton.IsEnabled -or $controls.TestsActions.Visibility -ne 'Visible' -or $controls.TestAllButton.IsEnabled) {
        throw 'Zapret 2 with no profiles should still offer generation.'
    }
    $AdminSession.Fields[5] = 'unknown'
    if ((Read-Route $AdminSession.Fields).Accepted) { throw 'The broker accepted an unknown engine.' }
    $AdminSession.Fields = $null
    Start-ManagerAction -Action SelectZapretEngine -Provider 'unknown'
    if (-not $script:failure -or $AdminSession.Fields -or $script:run) { throw 'Invalid selector reached the broker.' }
    'PASS: standalone installation, both engine selectors, autotune on both engines and empty Zapret 2, busy state, broker routing and invalid input.'
} finally { $window.Close() }
