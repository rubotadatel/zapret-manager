$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0
$root = Split-Path -Parent $PSScriptRoot
Add-Type -AssemblyName PresentationFramework
$window = [Windows.Markup.XamlReader]::Parse([IO.File]::ReadAllText((Join-Path $root 'MainWindow.xaml')))
$script:controls = @{}
foreach ($prefix in 'Zapret','Tg') {
    foreach ($id in (($prefix+'InstalledText'),($prefix+'LatestText'),($prefix+'ReleaseButton'),('Install'+$prefix+'Button'))) {
        $script:controls[$id] = $window.FindName($id)
    }
}
$ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $root 'Start-ZapretManager.ps1'), [ref]$null, [ref]$null)
$functions = 'Get-PropertyValue','Update-ReleasesDisplay','Get-OfficialReleaseLink','Test-ReleaseAvailable'
foreach ($node in $ast.EndBlock.Statements) {
    if ($node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -in $functions) { . ([scriptblock]::Create($node.Extent.Text)) }
}
try {
    $script:releases = @{
        Zapret = [pscustomobject]@{ Version='1.10.4'; InstallSupported=$true; Bundled=$true; Url='https://github.com/Flowseal/zapret-discord-youtube/releases/tag/1.10.4' }
        TgWsProxy = [pscustomobject]@{ Version='1.12.0'; InstallSupported=$true; Bundled=$true }
    }
    $classic = [pscustomobject]@{ Installed=$false; Version=$null }
    $script:components = [pscustomobject]@{
        Zapret = [pscustomobject]@{ Installed=$true; Version='2.0.0'; Engine='Zapret2' }
        Packages = [pscustomobject]@{ Zapret=$classic; TgWsProxy=[pscustomobject]@{ Installed=$true; Version='1.12.0' } }
    }
    Update-ReleasesDisplay
    if ($controls.ZapretInstalledText.Text -cne 'Не установлен' -or $controls.InstallZapretButton.Content -cne 'Установить' -or
        -not (Test-ReleaseAvailable Zapret) -or $controls.ZapretLatestText.Text -notlike '*1.10.4*') { throw 'Selected Zapret 2 obscured the absent classic package' }
    $classic.Version = '1.10.4'
    $classic.Installed = $true
    Update-ReleasesDisplay
    if ($controls.ZapretInstalledText.Text -notlike '*1.10.4*' -or (Test-ReleaseAvailable Zapret)) { throw 'Wrong installed 1.x release' }
    $classic.Version = '1.10.3'
    Update-ReleasesDisplay
    if (-not (Test-ReleaseAvailable Zapret) -or $controls.InstallZapretButton.Content -cne 'Обновить' -or
        $controls.ZapretReleaseButton.ToolTip -notlike '*/1.10.4') { throw 'Classic update unavailable while Zapret 2 selected' }
    'PASS: independent installed version, download, upgrade, release page and current classic package while Zapret 2 is selected.'
} finally { $window.Close() }
