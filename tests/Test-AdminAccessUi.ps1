$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2
Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase
$root = Split-Path -Parent $PSScriptRoot
$layout = [Windows.Markup.XamlReader]::Parse([IO.File]::ReadAllText((Join-Path $root 'MainWindow.xaml')))
$script:controls = @{}
foreach ($name in 'AdminAccessPanel','RequestAdminAccessButton','AdminAccessReady','AdminAccessMessage') {
    $script:controls[$name] = $layout.FindName($name)
    if (-not $script:controls[$name]) { throw "Missing $name" }
}
$script:window = [pscustomobject]@{ RenderHandler = $null }
$script:window | Add-Member ScriptMethod Add_ContentRendered { param($handler) $this.RenderHandler = $handler }
$errors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $root 'Start-ZapretManager.ps1'),[ref]$null,[ref]$errors)
if ($errors) { throw $errors[0] }
foreach ($node in $ast.EndBlock.Statements) {
    if ($node -is [Management.Automation.Language.FunctionDefinitionAst] -and
        $node.Name -in 'Update-AdminAccess','Request-AdminAccess','Test-AutomaticComponentUpdate') {
        . ([scriptblock]::Create($node.Extent.Text))
    } elseif ($node.Extent.Text -like '$script:controls.RequestAdminAccessButton.Add_Click(*)' -or
              $node.Extent.Text -like '$script:window.Add_ContentRendered(*)') {
        . ([scriptblock]::Create($node.Extent.Text))
    }
}

$AdminSession = [pscustomobject]@{ IsConnected=$false; StatusMessage=''; Requests=0; Completion=$null }
$AdminSession | Add-Member ScriptMethod RequestAccessAsync {
    $this.Requests++
    $this.Completion = [Threading.Tasks.TaskCompletionSource[bool]]::new()
    $this.Completion.Task
}
$script:startupAppUpdateChecked = $false
$script:startupComponentCheckPending = $false
$script:adminAccessTask = $null
$script:adminAccessError = ''
$script:appUpdateInstallTask = $null
$script:autoUpdateControls = @{ Zapret2 = @{ IsChecked=$true }; TgWsProxy = @{ IsChecked=$true } }
$UpdateController = [object]::new()
function Start-ZapretSiteMonitorUi { param($Window) }
function Start-ManagerAction { param($Action,[switch]$AutomaticStartupCheck) }
function Click-Request {
    $controls.RequestAdminAccessButton.RaiseEvent([Windows.RoutedEventArgs]::new([Windows.Controls.Primitives.ButtonBase]::ClickEvent))
}

& $window.RenderHandler
& $window.RenderHandler
Click-Request
if ($AdminSession.Requests -ne 1 -or $controls.AdminAccessPanel.Visibility -ne 'Visible' -or
    $controls.RequestAdminAccessButton.IsEnabled -or -not $startupComponentCheckPending) { throw 'Duplicate or missing initial request.' }
if ((Test-AutomaticComponentUpdate Zapret2) -or -not (Test-AutomaticComponentUpdate TgWsProxy)) { throw 'Pending rights were treated as granted.' }
$AdminSession.StatusMessage = 'Windows отклонила запрос.'
$AdminSession.Completion.SetResult($false)
Update-AdminAccess
Update-AdminAccess
if ($AdminSession.Requests -ne 1 -or $controls.AdminAccessMessage.Text -cne $AdminSession.StatusMessage -or
    -not $controls.RequestAdminAccessButton.IsEnabled) { throw 'Denied request retried automatically or lost its explanation.' }

$script:appUpdateInstallTask = [object]::new()
Update-AdminAccess
Click-Request
if ($AdminSession.Requests -ne 1 -or $controls.RequestAdminAccessButton.IsEnabled) { throw 'Requested during manager installation.' }
$script:appUpdateInstallTask = $null
Update-AdminAccess
Click-Request
Click-Request
if ($AdminSession.Requests -ne 2) { throw 'Retry did not start exactly once.' }
$AdminSession.IsConnected = $true
$AdminSession.Completion.SetResult($true)
Update-AdminAccess
if ($controls.AdminAccessPanel.Visibility -ne 'Collapsed' -or $controls.AdminAccessReady.Visibility -ne 'Visible' -or
    -not (Test-AutomaticComponentUpdate Zapret2)) { throw 'Granted access was not reflected in the UI and update queue.' }
$AdminSession.IsConnected = $false
$AdminSession.StatusMessage = 'Соединение с помощником прервано.'
Update-AdminAccess
if ($controls.AdminAccessMessage.Text -cne $AdminSession.StatusMessage -or
    $controls.AdminAccessReady.Visibility -ne 'Collapsed' -or $AdminSession.Requests -ne 2) { throw 'A lost helper was not reflected in the UI.' }
$AdminSession = $null
Request-AdminAccess
Update-AdminAccess
'PASS: initial UAC request, explicit retries, cancellation details, ordinary actions, approved and disconnected states.'
