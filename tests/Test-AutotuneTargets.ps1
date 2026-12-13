param([string]$Executable)

# Exercise the real WPF form and pre-DNS endpoint selection without opening a browser or contacting a server.
Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName PresentationFramework
$root = Split-Path -Parent $PSScriptRoot
$ui = Import-Module (Join-Path $root 'ZapretManager.AutotuneUi.psm1') -Force -PassThru
$owner = [Windows.Markup.XamlReader]::Parse([IO.File]::ReadAllText((Join-Path $root 'MainWindow.xaml')))
$null = [Windows.Interop.WindowInteropHelper]::new($owner).EnsureHandle()
try {
    $dialog = & $ui { param($owner) New-ZmAutotuneTargetDialog $owner } $owner
    $boxes = @($dialog.FindName('Targets').Children | Where-Object { $_ -is [Windows.Controls.CheckBox] })
    $start = $dialog.FindName('Start')
    if ($boxes.Count -ne 4 -or (@($boxes | Where-Object IsChecked | ForEach-Object Tag) -join ',') -cne 'Video,Voice') { throw 'Defaults changed' }
    foreach ($box in $boxes) { $box.IsChecked = $false }
    if ($start.IsEnabled) { throw 'Empty selection is allowed' }
    $boxes[0].IsChecked = $true
    if (-not $start.IsEnabled) { throw 'One selected target must suffice' }
    $dialog.Close()
    $image = [pscustomobject]@{ Status='Pass'; Detail='Image details' }
    $candidate = [pscustomobject]@{ Profile='fixture'; Images=$image; Detail='' }
    $summary = [pscustomobject]@{ Targets=@('Images'); Message='Result'; Error=$null; Candidates=@($candidate); Compositions=@() }
    $outcome = & $ui { param($owner,$summary) New-ZmAutotuneOutcomeDialog $owner $summary } $owner $summary
    $results = $outcome.FindName('Results')
    $visible = $results.Columns | Where-Object Visibility -eq 'Visible' | ForEach-Object { $_.Binding.Path.Path }
    if (($visible -join ',') -cne 'Profile,Images' -or $results.Items[0].Images -cne 'Прошёл') { throw 'Report contained unselected targets' }
    $outcome.Close()
} finally { $owner.Close() }

$ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $root 'Measure-ZapretProfiles.ps1'),[ref]$null,[ref]$null)
foreach ($node in $ast.EndBlock.Statements) {
    if ($node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Get-MeasurementEndpoints') {
        . ([scriptblock]::Create($node.Extent.Text))
    }
}
$endpoints = @(Get-MeasurementEndpoints)
if ($endpoints.Count -ne 10) { throw 'The general strategy test must retain every target.' }
$expected = @{
    Video='YouTube,YouTubeThumbnail'
    Discord='DiscordApi,DiscordGateway'
    Voice=''
    Images='DiscordCdn,DiscordMedia,DiscordExternal,DiscordExternal'
}
foreach ($name in $expected.Keys) {
    $selected = @(Get-MeasurementEndpoints $name)
    $probes = @($selected | Where-Object Probe -ne Control | ForEach-Object { $_.Probe })
    if (($probes -join ',') -cne $expected[$name] -or $selected.Count -ne ($probes.Count + 2)) {
        throw "Unexpected network endpoints for $name"
    }
}
if ($Executable) {
    $launcher = [Reflection.Assembly]::LoadFrom((Resolve-Path -LiteralPath $Executable).Path).GetType('Launcher', $true)
    $broker = $launcher.GetMethod('TryBuildAdminWorkerArguments', [Reflection.BindingFlags]'NonPublic,Static')
    $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User
    foreach ($selection in 'Video','Discord,Images,Voice','Video,Discord,Images,Voice','Video,Fake','Video,-Command','Voice,') {
        $fields = [string[]]@('Autotune',[guid]::NewGuid().ToString('N'),'','','0','','','',$selection)
        $params = [object[]]@($fields,$sid,$null,$null,$null)
        $accepted = $broker.Invoke($null,$params)
        if ($selection -in 'Video','Discord,Images,Voice','Video,Discord,Images,Voice') {
            if (-not $accepted -or $params[2] -cne 'Invoke-ZapretManagerAction.ps1' -or $params[3][6] -cne '-AutotuneTargets' -or
                $params[3][7] -cne $selection -or $null -ne $params[4]) { throw "Wrong broker routing for $selection" }
        } elseif ($accepted) { throw "Unsafe selection accepted by broker: $selection" }
    }
}
'PASS: target dialog, selected report columns and pre-DNS filtering.'
