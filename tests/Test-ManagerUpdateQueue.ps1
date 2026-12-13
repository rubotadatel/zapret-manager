$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0
Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase
$root = Split-Path -Parent $PSScriptRoot
$layout = [Windows.Markup.XamlReader]::Parse([IO.File]::ReadAllText((Join-Path $root 'MainWindow.xaml')))
$script:controls = @{}
foreach ($name in 'InstallAppUpdateButton','CheckAppUpdateButton','AppUpdateStatus','AppUpdateDigest','AppReleaseButton',
    'AppUpdateNotice','AutoInstallZapret2Update','AutoInstallTgUpdate','AutoInstallAppUpdate','UpdatesSummary') {
    $script:controls[$name] = $layout.FindName($name)
}
$tokens = $errors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $root 'Start-ZapretManager.ps1'),[ref]$tokens,[ref]$errors)
if ($errors) { throw $errors[0] }
foreach ($node in $ast.EndBlock.Statements) {
    if ($node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -in
        'Get-PropertyValue','Test-ReleaseAvailable','Update-AppUpdateControls','Show-AppUpdate','Request-AppUpdateInstall',
        'Start-AppUpdateInstall','Receive-AppUpdateInstall','Test-AutomaticComponentUpdate','Get-AutomaticComponentUpdateTag',
        'Invoke-PendingAutomaticUpdates','Receive-ManagerAction') {
        . ([scriptblock]::Create($node.Extent.Text))
    } elseif ($node.Extent.Text -like '$script:controls.InstallAppUpdateButton.Add_Click(*)') {
        . ([scriptblock]::Create($node.Extent.Text))
    }
}

$script:autoUpdateControls = @{ Manager=$controls.AutoInstallAppUpdate; Zapret2=$controls.AutoInstallZapret2Update; TgWsProxy=$controls.AutoInstallTgUpdate }
$AdminSession = [pscustomobject]@{ IsConnected=$true }
$SkipAutomaticManagerUpdate = $false
$script:appUpdateRun = $script:appUpdateInstallTask = $script:run = $null
$script:startupComponentCheckPending = $script:manualAppInstallPending = $script:startupAppInstallPending = $false
$script:pendingComponentUpdates = @{}
$script:releases = @{}
$packages = [pscustomobject]@{
    Zapret2 = [pscustomobject]@{Installed=$true; Version='1.0.0'}
    TgWsProxy = [pscustomobject]@{Installed=$true; Version='1.0.0'}
}
$script:components = [pscustomobject]@{ Packages=$packages; Zapret=$packages.Zapret2; TgWsProxy=$packages.TgWsProxy }
$script:testActions = @()
$script:page = 'Updates'
$managerOffer = [pscustomobject]@{ Version='2.1.1'; Sha256=('b' * 64); Size=1024; Available=$true }
$script:window = [pscustomobject]@{ Closures=0 }
$window | Add-Member ScriptMethod Close { $this.Closures++ }
$UpdateController = [pscustomobject]@{ Attempts=0; Applied=0; Fail=$false }
$UpdateController | Add-Member ScriptMethod Prepare {
    param($version,$hash,$size)
    $this.Attempts++
    $completion = [Threading.Tasks.TaskCompletionSource[object]]::new()
    if ($this.Fail) { $completion.SetException([IO.IOException]::new('fixture download failure')) }
    else { $completion.SetResult('verified fixture') }
    $completion.Task
}
$UpdateController | Add-Member ScriptMethod Apply {
    param($prepared)
    if ($prepared -cne 'verified fixture') { throw 'Unexpected prepared value.' }
    $this.Applied++
}
function Set-DashboardButtons { Update-AppUpdateControls }
function Set-UiStatus { param($Text,[switch]$Failure) $script:lastStatus=$Text }
function Update-ManagerStatus {}
function Update-VpnStatus {}
function Update-Dashboard {}
function Test-StrategyTestOperation { $false }
function Update-ReleasesDisplay {}

$script:started = [Collections.Generic.List[string]]::new()
function Start-ManagerAction {
    param($Action,$Tag,[switch]$AutomaticStartupCheck)
    if ($script:run) { throw 'Overlapping component operations.' }
    $script:started.Add($Action)
    $result = [IO.Path]::GetTempFileName()
    $summary = @{ Success = ($Action -ne 'AutoUpdateZapret2'); Error = ''; Message = 'Fixture' }
    if ($Action -eq 'CheckUpdates') {
        $summary.Releases = @(foreach ($product in 'Zapret2','TgWsProxy') {
            @{Product=$product; InstallSupported=$true; UpdateAvailable=$true; OnlineChecked=$true; AutoUpdateSupported=$true; Version='2.1.0'; Tag='v2.1.0'}
        })
    } elseif (-not $summary.Success) { $summary.Error = 'fixture component failure' }
    [IO.File]::WriteAllText($result, (ConvertTo-Json $summary -Depth 4))
    $finished = [Threading.Tasks.TaskCompletionSource[int]]::new()
    $finished.SetResult([int](-not $summary.Success))
    $script:run = [pscustomobject]@{
        Action=$Action; Result=$result; Progress="$result.progress"; AdminTask=$finished.Task; ProtectedResult=$false
        AutomaticStartupCheck=[bool]$AutomaticStartupCheck
    }
    Update-AppUpdateControls
}
function Click-Install {
    $controls.InstallAppUpdateButton.RaiseEvent([Windows.RoutedEventArgs]::new([Windows.Controls.Primitives.ButtonBase]::ClickEvent))
}

try {
    foreach ($setting in $autoUpdateControls.Values) { $setting.IsChecked=$true }
    $startupComponentCheckPending=$true
    Show-AppUpdate ([pscustomobject]@{Success=$true; AppUpdate=$managerOffer}) -Startup
    foreach ($stage in 'CheckUpdates','AutoUpdateZapret2','AutoUpdateTgWsProxy') {
        Invoke-PendingAutomaticUpdates
        if ($UpdateController.Attempts -or -not $run -or $run.Action -cne $stage) { throw "Unexpected order at $stage." }
        Receive-ManagerAction
        if ($stage -eq 'AutoUpdateZapret2' -and $script:lastStatus -notlike '*fixture component failure*') { throw 'Component error lost.' }
    }
    Invoke-PendingAutomaticUpdates
    Receive-AppUpdateInstall
    Invoke-PendingAutomaticUpdates
    if ($UpdateController.Attempts -ne 1 -or $UpdateController.Applied -ne 1 -or $window.Closures -ne 1) { throw 'Manager update did not finish exactly once.' }

    foreach ($setting in $autoUpdateControls.Values) { $setting.IsChecked=$false }
    $run = [pscustomobject]@{Action='InstallTgWsProxy'}
    Update-AppUpdateControls
    if (-not $controls.InstallAppUpdateButton.IsEnabled) { throw 'Manual request unavailable during component update.' }
    Click-Install
    Click-Install
    if (-not $manualAppInstallPending -or $controls.InstallAppUpdateButton.IsEnabled -or $UpdateController.Attempts -ne 1) { throw 'Manual request was lost or started too early.' }
    $run = $null
    $UpdateController.Fail=$true
    Invoke-PendingAutomaticUpdates
    Receive-AppUpdateInstall
    Invoke-PendingAutomaticUpdates
    if ($UpdateController.Attempts -ne 2 -or $window.Closures -ne 1 -or -not $controls.InstallAppUpdateButton.IsEnabled -or
        $controls.AppUpdateStatus.Text -notlike '*fixture download failure*') { throw 'Failed download was not retryable.' }
    $UpdateController.Fail=$false
    Click-Install
    Receive-AppUpdateInstall
    if ($UpdateController.Attempts -ne 3 -or $window.Closures -ne 2) { throw 'Manual retry failed.' }

    $managerOffer.Size=70MB
    $pending=[Threading.Tasks.TaskCompletionSource[object]]::new()
    $script:appUpdateInstallTask=$pending.Task
    $controls.AppUpdateStatus.Text='Starting'
    Receive-AppUpdateInstall
    if ($controls.AppUpdateStatus.Text -cne 'Starting') { throw 'Missing progress getter broke the compatibility fallback.' }
    $UpdateController | Add-Member NoteProperty DownloadedBytes ([long]15MB)
    Receive-AppUpdateInstall
    if ($controls.AppUpdateStatus.Text -cne 'Скачано 15 из 70 МБ') { throw 'Wrong download progress.' }
    $UpdateController.DownloadedBytes=-1
    Receive-AppUpdateInstall
    if ($controls.AppUpdateStatus.Text -cne 'Скачано 0 из 70 МБ') { throw 'A new download attempt kept old progress.' }
    $UpdateController.DownloadedBytes=71MB
    Receive-AppUpdateInstall
    if ($controls.AppUpdateStatus.Text -notlike 'Проверяю*2.1.1*' -or $UpdateController.Applied -ne 2) { throw 'Expected verification before apply.' }
    $pending.SetResult('verified fixture')
    Receive-AppUpdateInstall
    if ($UpdateController.Applied -ne 3 -or $window.Closures -ne 3) { throw 'Completion after progress failed.' }
    'PASS: ordered startup updates, failed component, queued manual request, deduplication, download progress, verification, manager restart and retry.'
} finally {
    if ($script:run -and (Get-PropertyValue $script:run 'Result') -and [IO.File]::Exists($script:run.Result)) { [IO.File]::Delete($script:run.Result) }
}
