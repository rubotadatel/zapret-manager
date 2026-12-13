$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0
$root = Split-Path -Parent $PSScriptRoot
Add-Type -AssemblyName PresentationFramework
$window = [Windows.Markup.XamlReader]::Parse([IO.File]::ReadAllText((Join-Path $root 'MainWindow.xaml')))
$script:controls = @{}
if ($window.FindName('InstallZapretButton') -or $window.FindName('RemoveZapretButton') -or $window.FindName('ZapretReleaseButton')) {
    throw 'Legacy update card still visible'
}
foreach ($prefix in 'Zapret2','Tg') {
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
        Zapret2 = [pscustomobject]@{ Version='2.0.0'; InstallSupported=$true; Bundled=$true; Url='https://github.com/Flowseal/zapret-discord-youtube/releases/tag/2.0.0' }
        TgWsProxy = [pscustomobject]@{ Version='1.12.0'; InstallSupported=$true; Bundled=$true }
    }
    $modern = [pscustomobject]@{ Installed=$false; Version=$null }
    $script:components = [pscustomobject]@{
        Zapret = [pscustomobject]@{ Installed=$true; Version='1.10.4'; Engine='Zapret1' }
        Packages = [pscustomobject]@{ Zapret2=$modern; TgWsProxy=[pscustomobject]@{ Installed=$true; Version='1.12.0' } }
    }
    Update-ReleasesDisplay
    if ($controls.Zapret2InstalledText.Text -cne 'Не установлен' -or $controls.InstallZapret2Button.Content -cne 'Установить' -or
        -not (Test-ReleaseAvailable Zapret2) -or $controls.Zapret2LatestText.Text -notlike '*2.0.0*') { throw 'Selected Zapret 1 obscured absent Zapret 2' }
    $modern.Version = '2.0.0'
    $modern.Installed = $true
    Update-ReleasesDisplay
    if ($controls.Zapret2InstalledText.Text -notlike '*2.0.0*' -or (Test-ReleaseAvailable Zapret2)) { throw 'Wrong installed 2.x release' }
    $script:releases.Zapret2.Version = '2.0.1'
    $script:releases.Zapret2.Url = 'https://github.com/Flowseal/zapret-discord-youtube/releases/tag/2.0.1'
    Update-ReleasesDisplay
    if (-not (Test-ReleaseAvailable Zapret2) -or $controls.InstallZapret2Button.Content -cne 'Обновить' -or
        $controls.Zapret2ReleaseButton.ToolTip -notlike '*/2.0.1') { throw 'Zapret 2 update unavailable while classic selected' }
    'PASS: independent installed version, download, upgrade, release page and Zapret 2 package while classic is selected.'
} finally { $window.Close() }
