[CmdletBinding()]
param(
    [switch]$ValidateOnly,
    [version]$AppVersion = '3.1.0',
    [string]$ManagerExecutable,
    [object]$AdminSession,
    [object]$UpdateController,
    [switch]$SkipAutomaticManagerUpdate
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Data
if ([Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') {
    throw 'Zapret Manager must run in an STA PowerShell process.'
}

$appDirectory = $PSScriptRoot
$layoutPath = Join-Path $appDirectory 'MainWindow.xaml'
$layout = [IO.File]::ReadAllText($layoutPath)
$script:window = [Windows.Markup.XamlReader]::Parse($layout)
$iconStream = [IO.File]::OpenRead((Join-Path $appDirectory 'ZapretManager.ico'))
try {
    $icon = [Windows.Media.Imaging.IconBitmapDecoder]::new($iconStream,
        [Windows.Media.Imaging.BitmapCreateOptions]::None, [Windows.Media.Imaging.BitmapCacheOption]::OnLoad)
    $script:window.Icon = $icon.Frames | Sort-Object PixelWidth -Descending | Select-Object -First 1
} finally {
    $iconStream.Dispose()
}
$script:controls = @{}
foreach ($name in @(
    'PreferencesNav', 'PreferencesPage', 'LightTheme', 'DarkTheme', 'LaunchAtLogin', 'LivePingInterval',
    'ManagerFrame','LocationPanel','LocationBackdrop','LocationProfile','LocationClose','LocationSearch','LocationSearchHint','LocationClear',
    'LocationAuto','LocationBestText','LocationBestArrow','LocationBestPing','LocationRows','LocationNone','LocationProgressText','LocationProgress',
    'LocationNotice','LocationChoice','LocationSelect','LocationConnect','LocationCount','LocationPingAll','LocationPingLabel','LocationPingIcon',
    'HomeVpnPing','LiveVpnPing','HomeLocationRow','HomeServerPicker','HomeSwitchServer','HomeRefreshServers',
    'PageTitle', 'HomeNav', 'VpnNav', 'TestsNav', 'SiteMonitorNav', 'UpdatesNav', 'DnsNav', 'FaqNav',
    'ServiceSettingsNav', 'ServiceSettingsPage', 'ServiceSettingsForm', 'GameModePicker', 'GamePortRanges', 'GameTcpPorts', 'GameUdpPorts',
    'IpSetModePicker', 'IpSetLoadedOption', 'IpSetListHint', 'FlowsealAutoCheckPanel', 'FlowsealAutoCheck', 'YoutubeWsPanel', 'YoutubeWsModePicker', 'ServiceSettingsHint', 'SaveServiceSettingsButton', 'ReloadServiceSettingsButton',
    'HomePage', 'VpnPage', 'TestsPage', 'SiteMonitorPage', 'UpdatesPage', 'DnsPage', 'FaqPage',
    'VersionText', 'ServiceDot', 'ServiceText', 'CurrentProfile',
    'ZapretToggleButton', 'ZapretToggleLabel', 'HomeProfilesButton', 'HomeOpenFolderButton', 'TgDot', 'TgStatusText', 'TgToggleButton', 'TgCopyButton',
    'HomeVpnDot', 'HomeVpnState', 'HomeVpnProfile', 'HomeVpnServer', 'HomeVpnToggleButton', 'HomeVpnToggleLabel', 'HomeVpnProfilesButton',
    'VpnBanner', 'VpnBannerText', 'VpnBadge', 'StopBothButton',
    'ManagedVpnPill', 'ManagedVpnStatus', 'ManagedVpnDetails', 'ExternalVpnDetails',
    'VpnProfileName', 'VpnProfileLink', 'VpnAddButton', 'VpnImportYamlButton', 'VpnProfileList', 'VpnProfilesEmpty',
    'VpnCopyButton', 'VpnRemoveButton', 'VpnServerPicker', 'VpnServerHint', 'VpnRefreshButton', 'VpnPingButton', 'VpnLatencyText',
    'VpnConnectButton', 'VpnConnectFastestButton', 'VpnDisconnectButton',
    'VpnRoutingEditor', 'VpnRoutingMode', 'VpnRoutingPathsPanel', 'VpnRoutingPaths', 'VpnRoutingAdd', 'VpnRoutingRemove', 'VpnRoutingSave', 'VpnRoutingReload',
    'TestActiveButton', 'TestAllButton', 'AutotuneButton', 'AutotuneResultsButton', 'StopStrategyTestButton', 'TestsConnectionHint', 'ProfilesGrid', 'SelectedTitle', 'SelectedDetails', 'SwitchButton',
    'SelectZapret1Button', 'SelectZapret2Button', 'EngineStatusText', 'HomeEngineTitle', 'TestsActions', 'StrategyFolderPanel', 'TestsOpenFolderButton', 'TestsImportStrategyButton', 'TestsEditListsButton', 'TestsResultsPanel',
    'TestsEmptyPanel', 'TestsEmptyTitle', 'TestsEmptyDetails', 'TestsInstallButton',
    'CheckUpdatesButton', 'ThirdPartyNoticesButton', 'UpdatesSummary', 'TgInstalledText', 'TgLatestText',
    'CheckAppUpdateButton', 'InstallAppUpdateButton', 'AutoInstallAppUpdate', 'AppReleaseButton',
    'AppVersionText', 'AppUpdateStatus', 'AppUpdateDigest', 'AppUpdateNotice', 'AutoInstallZapret2Update', 'AutoInstallTgUpdate',
    'InstallZapret2Button', 'Zapret2InstalledText', 'Zapret2LatestText', 'RemoveZapret2Button', 'InstallTgButton', 'RemoveTgButton', 'Zapret2ReleaseButton', 'TgReleaseButton',
    'DnsAdapterPicker', 'DnsCurrentText', 'DnsGoogle', 'DnsCloudflare', 'DnsYandex', 'DnsAutomatic',
    'DnsGoogleAddresses', 'DnsCloudflareAddresses', 'DnsYandexAddresses', 'ApplyDnsButton', 'RefreshDnsButton',
    'StatusText', 'BusyProgress', 'AdminAccessPanel', 'AdminAccessMessage', 'RequestAdminAccessButton', 'AdminAccessReady'
)) {
    $control = $script:window.FindName($name)
    if ($null -eq $control) { throw "The main window is missing $name." }
    $script:controls[$name] = $control
}

Import-Module (Join-Path $appDirectory 'ZapretManager.Preferences.psm1') -ErrorAction Stop
Import-Module (Join-Path $appDirectory 'ZapretManager.Theme.psm1') -Global -Force
Import-Module (Join-Path $appDirectory 'ZapretManager.VpnLocations.psm1') -ErrorAction Stop
$script:locations = New-ZmLocationModel '' @() $null
$script:vpnPingRun = $null
Import-Module (Join-Path $appDirectory 'ZapretManager.WorkerFiles.psm1') -Force
Import-Module (Join-Path $appDirectory 'ZapretManager.AutotuneUi.psm1') -ErrorAction Stop
Import-Module (Join-Path $appDirectory 'ZapretManager.SiteMonitorUi.psm1') -ErrorAction Stop
if ($ValidateOnly) {
    Import-Module (Join-Path $appDirectory 'ZapretManager.SiteMonitor.psm1') -ErrorAction Stop
    Import-Module (Join-Path $appDirectory 'ZapretManager.Core.psm1') -Force
    Import-Module (Join-Path $appDirectory 'ZapretManager.AppUpdates.psm1') -Force
    Import-Module (Join-Path $appDirectory 'ZapretManager.FileManagement.psm1') -Force
    Import-Module (Join-Path $appDirectory 'ZapretManager.ServiceSettings.psm1') -ErrorAction Stop
    Get-ZapretReport | Out-Null
    'Window layout and stored Zapret reports loaded successfully.'
    return
}
if (Test-ZapretWorkerElevated) {
    throw 'Запустите Zapret Manager обычным способом и подтвердите запрос Windows при запуске.'
}

$testWorkerPath = Join-Path $appDirectory 'Invoke-ZapretManagerAction.ps1'
$operationsPath = Join-Path $appDirectory 'Invoke-ZapretManagerOperations.ps1'
$powershellPath = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$portableExecutable = [Environment]::GetEnvironmentVariable('ZAPRET_MANAGER_EXE', [EnvironmentVariableTarget]::Process)
$script:state = $null
$script:components = $null
$script:serviceSettings = $null
$script:settingControlsLoading = $false
$script:serviceSettingsDirty = $false
$script:page = 'Home'
$script:releases = @{}
$script:appUpdate = $null
$script:appUpdateRun = $null
$script:appUpdateInstallTask = $null
$script:startupAppInstallPending = $false
$script:manualAppInstallPending = $false
$script:startupComponentCheckPending = $false
$script:pendingComponentUpdates = @{}
$script:autoUpdateControls = @{
    Manager = $script:controls.AutoInstallAppUpdate
    Zapret2 = $script:controls.AutoInstallZapret2Update
    TgWsProxy = $script:controls.AutoInstallTgUpdate
}
$script:startupAppUpdateChecked = $false
$script:adminAccessTask = $null
$script:adminAccessError = ''
$script:currentAppVersion = $AppVersion.ToString(3)
$script:controls.AppVersionText.Text = "Текущая версия $script:currentAppVersion"
$script:controls.VersionText.Text = "Zapret Manager $script:currentAppVersion"
$script:dnsState = $null
$script:updatingDns = $false
$script:vpnConnected = $false
$script:testVpnStateKnown = $false
$script:testExcludedProfiles = @{}
$script:closeAfterStrategyTest = $false
$script:vpnWarningActive = $false
$script:vpnStorageLoaded = $false
$script:vpnRouting = $null
$script:vpnEngineLoaded = $false
$script:managedVpn = $null
$script:updatingVpnProfiles = $false
$script:updatingLocations = $false
$script:vpnLatencies = @{}
$script:nextStatusRefresh = [datetime]::MinValue
$script:trayNotice = $null
$script:modulesLoaded = $false
$script:run = $null
$script:detail = @{}
$script:reportPath = $null
$script:reportStamp = ''
$script:probeNames = @{
    DiscordApi = 'API'; DiscordGateway = 'WebSocket'; DiscordCdn = 'CDN'; DiscordMedia = 'медиапрокси'
    DiscordExternal = 'внешние картинки'; DiscordStatic = 'статика'; YouTube = 'страница'; YouTubeThumbnail = 'миниатюры'
    YouTubeMedia = 'видео'; Control = 'контрольное соединение'
}
$script:categories = @{
    Discord = 'Discord'; Images = 'Изображения Discord'; YouTube = 'YouTube'
}
$script:pageTitles = @{ Preferences = 'Настройки менеджера'; Home = 'Главная'; Vpn = 'VPN'; Tests = 'Тесты'; SiteMonitor = 'Работа сайтов'; ServiceSettings = 'Настройки Zapret'; Updates = 'Обновления'; Dns = 'DNS'; Faq = 'FAQ' }
$script:lastAutotune = $null
$script:testActions = @('Switch', 'TestActive', 'TestAll', 'Autotune')
$script:adminActions = @('Switch', 'TestAll', 'Autotune', 'StartZapret', 'StopZapret', 'StopBoth',
    'InstallZapret2', 'UpdateZapret2', 'AutoUpdateZapret2', 'RemoveZapret2', 'SetDns', 'VpnConnect', 'VpnDisconnect', 'SaveZapretList', 'ImportZapretStrategy', 'SetZapretServiceSettings', 'SelectZapretEngine')
$script:operationMessages = @{
    SelectZapretEngine = 'Подготавливаю выбранный движок…'
    TestActive = 'Проверяю активный профиль через физический адаптер…'
    TestAll = 'Проверяю профили по очереди. После теста вернётся активный профиль…'
    Autotune = 'Начинаю подбор для выбранных сервисов…'
    StartZapret = 'Запускаю службу zapret…'
    StopZapret = 'Останавливаю службу zapret…'
    StartTgWsProxy = 'Запускаю TgWs Proxy…'
    StopTgWsProxy = 'Останавливаю TgWs Proxy…'
    StopBoth = 'Останавливаю zapret и TgWs Proxy…'
    CheckUpdates = 'Проверяю релизы Flowseal…'
    CheckAppUpdate = 'Проверяю выпуски Zapret Manager на GitHub…'
    UpdateZapret2 = 'Проверяю обновления Zapret 2…'
    InstallZapret2 = 'Проверяю и устанавливаю файлы Zapret 2…'
    InstallTgWsProxy = 'Устанавливаю релиз TgWs Proxy…'
    AutoUpdateZapret2 = 'Обновляю Zapret 2…'
    SaveZapretList = 'Сохраняю список Zapret…'
    ImportZapretStrategy = 'Проверяю и добавляю стратегию…'
    SetZapretServiceSettings = 'Применяю настройки Zapret…'
    AutoUpdateTgWsProxy = 'Обновляю TgWs Proxy…'
    RemoveZapret2 = 'Удаляю Zapret 2…'
    RemoveTgWsProxy = 'Удаляю TgWs Proxy…'
    SetDns = 'Обновляю адреса DNS выбранного адаптера…'
    VpnRefresh = 'Загружаю серверы из подписки…'
    VpnPing = 'Проверяю ответ сайта через VPN-серверы…'
    VpnConnect = 'Запускаю встроенный VPN…'
    VpnDisconnect = 'Отключаю встроенный VPN…'
}

function Get-PropertyValue {
    param($Object, [string]$Name)

    if ($null -ne $Object) {
        $property = $Object.PSObject.Properties[$Name]
        if ($null -ne $property) { $property.Value }
    }
}

function Set-UiStatus {
    param([string]$Text, [switch]$Failure)

    $script:controls.StatusText.Text = $Text
    $resource = if ($Failure) { 'ManagerDanger' } else { 'ManagerMuted' }
    $script:controls.StatusText.SetResourceReference([Windows.Controls.TextBlock]::ForegroundProperty, $resource)
}

function Update-AdminAccess {
    if ($null -eq $AdminSession) { return }
    if ($null -ne $script:adminAccessTask -and $script:adminAccessTask.IsCompleted) {
        try { $null = $script:adminAccessTask.GetAwaiter().GetResult() }
        catch { $script:adminAccessError = $_.Exception.GetBaseException().Message }
        finally { $script:adminAccessTask = $null }
    }

    $connected = $AdminSession.IsConnected
    $script:controls.AdminAccessReady.Visibility = if ($connected) { 'Visible' } else { 'Collapsed' }
    $script:controls.AdminAccessPanel.Visibility = if ($connected) { 'Collapsed' } else { 'Visible' }
    if ($connected) { return }

    $pending = $null -ne $script:adminAccessTask
    $message = if ($pending) { 'Ожидаем разрешения Windows на запуск административного помощника…' }
        elseif ($script:adminAccessError) { $script:adminAccessError }
        elseif ($AdminSession.StatusMessage) { $AdminSession.StatusMessage }
        else { 'Для управления службами, VPN и DNS нужны права администратора.' }
    if ($script:controls.AdminAccessMessage.Text -cne $message) { $script:controls.AdminAccessMessage.Text = $message }
    $script:controls.RequestAdminAccessButton.IsEnabled = -not $pending -and $null -eq $script:appUpdateInstallTask
}

function Request-AdminAccess {
    if ($null -eq $AdminSession -or $AdminSession.IsConnected -or $null -ne $script:adminAccessTask -or
        $null -ne $script:appUpdateInstallTask) { return }
    $script:adminAccessError = ''
    try { $script:adminAccessTask = $AdminSession.RequestAccessAsync() }
    catch { $script:adminAccessError = $_.Exception.GetBaseException().Message }
    Update-AdminAccess
}

function Get-VpnSafeMessage {
    param([string]$Text)

    $Text -replace '(?i)[a-z][a-z0-9+.-]*://[^\s"<>]+', '[ссылка VPN]'
}

function Test-VpnSubscription {
    param($Profile)

    (Get-PropertyValue $Profile 'Scheme') -eq 'https' -or
        [string](Get-PropertyValue $Profile 'Kind') -match '(?i)подпис|subscription|https'
}

function Test-VpnServerList {
    param($Profile)

    (Test-VpnSubscription $Profile) -or (Get-PropertyValue $Profile 'Scheme') -eq 'yaml'
}

function Get-VpnLatencyLabel {
    param($Latency)
    if ($Latency) { Get-ZmPingText $Latency.Status ([int]$Latency.Milliseconds) }
}

function Get-FastestVpnServer {
    if ($script:locations -and $script:locations.Best -and $script:locations.Best.Status -eq 'Connected') {
        $script:locations.Best
    }
}

function Get-LocationActiveId {
    if ((Get-PropertyValue $script:managedVpn 'Running') -and
        (Get-PropertyValue $script:managedVpn 'ProfileId') -eq $script:locations.ProfileId) {
        return [string](Get-PropertyValue $script:managedVpn 'ServerId')
    }
    ''
}

function Update-LocationActions {
    $ui = $script:controls
    $state = $script:locations
    $id = Get-LocationActiveId
    if ($state.ActiveId -ne $id) {
        if ($state.Index.ContainsKey($state.ActiveId)) {
            $old = $state.Index[$state.ActiveId]
            $old.Row.Active = $false
            if (-not $script:vpnPingRun) {
                $readings = $script:vpnLatencies[$state.ProfileId]
                $oldResult = if ($readings) { $readings[$state.ActiveId] }
                Set-ZmLocationResult $old $oldResult
                if ($state.Checked) { Update-ZmLocationOrder $state }
            }
        }
        $state.ActiveId = $id
        if ($state.Index.ContainsKey($id)) { $state.Index[$id].Row.Active = $true }
    }
    $job = $script:vpnPingRun
    $checking = $null -ne $job -and $job.VpnProfileId -eq $state.ProfileId
    $ui.VpnPingButton.Content = if ($checking) { if ($job.Stopping) { 'Остановка…' } else { 'Остановить проверку' } }
        else { 'Проверить пинг' }
    if ($job) { $ui.VpnPingButton.IsEnabled = $checking -and -not $job.Stopping }
    if ($ui.LocationPanel.Visibility -ne 'Visible') { return }
    $row = $ui.LocationRows.SelectedItem
    $canChoose = $null -ne $row -and $ui.VpnServerPicker.IsEnabled
    $connected = $row -and $row.Id -eq $id
    $ui.LocationChoice.Text = if ($row) { $row.DisplayName } else { '—' }
    $ui.LocationChoice.ToolTip = $ui.LocationChoice.Text
    $ui.LocationSelect.IsEnabled = $canChoose
    $ui.LocationConnect.IsEnabled = $canChoose -and $script:vpnEngineLoaded -and -not $connected
    $ui.LocationConnect.Content = if ($connected) { 'Подключён' }
        elseif (Get-PropertyValue $script:managedVpn 'Running') { 'Сменить сервер' } else { 'Подключить' }
    $ui.LocationClear.Visibility = if ($ui.LocationSearch.Text) { 'Visible' } else { 'Collapsed' }
    $ui.LocationSearchHint.Visibility = if ($ui.LocationSearch.Text) { 'Collapsed' } else { 'Visible' }
    $ui.LocationNone.Visibility = if ($state.View.Count) { 'Collapsed' } else { 'Visible' }
    $ui.LocationCount.Text = if ($state.Query) { "Найдено $($state.View.Count) из $($state.Index.Count)" } else { "Все серверы · $($state.Index.Count)" }
    $ui.LocationProgressText.Text = if ($checking) { "Проверено $($job.Results.Count) из $($job.Total)" }
        elseif ($state.Denied -and -not $state.Best) { "Нет доступа · $($state.Denied)" }
        elseif ($state.Checked) { 'По задержке · сначала HTTPS' } else { 'Задержка' }
    $ui.LocationPingLabel.Text = if ($checking) { if ($job.Stopping) { 'Остановка…' } else { 'Остановить' } } else { 'Проверить пинг' }
    $ui.LocationPingIcon.Text = if ($checking) { [char]0xE71A } else { [char]0xE72C }
    $ui.LocationPingAll.ToolTip = if ($checking) { 'Остановить проверку и оставить готовые результаты' }
        else { 'Проверить все серверы. Для повторного замера одного сервера нажмите на его задержку.' }
    $ui.LocationPingAll.IsEnabled = $ui.VpnPingButton.IsEnabled
    $ui.LocationProgress.Visibility = if ($checking) { 'Visible' } else { 'Collapsed' }
    if ($checking) {
        $ui.LocationProgress.Maximum = $job.Total
        $ui.LocationProgress.Value = $job.Results.Count
    }
    $best = Get-FastestVpnServer
    $ui.LocationBestPing.Visibility = if ($best) { 'Visible' } else { 'Collapsed' }
    $ui.LocationBestArrow.Visibility = if ($best -or $checking) { 'Collapsed' } else { 'Visible' }
    $ui.LocationBestPing.Content = $best
    $ui.LocationBestText.Text = if ($best) { $best.DisplayName }
        elseif ($checking) { 'Ищем лучший отклик через VPN…' }
        elseif ($state.Checked) { 'Нет ответа по HTTPS. Проверить ещё раз' }
        else { 'Проверить серверы и найти самый быстрый' }
    $ui.LocationNotice.Text = if (-not $checking -and $state.Denied -gt 0 -and -not $best) {
        if ($ui.ExternalVpnDetails.Visibility -eq 'Visible') {
            'Windows отклонила подключение (10013). Обнаружен другой VPN. Проверьте, повторяется ли ошибка без него.'
        } else {
            'Windows отклонила подключение (10013). Проверьте доступ к серверу в другой сети или выберите другую локацию.'
        }
    } elseif (-not $checking -and $state.TcpCount -and -not $best) {
        'По TCP измерена задержка до сервера. Для автоматического выбора нужен ответ сайта через VPN.'
    } else { '' }
    $ui.LocationNotice.Visibility = if ($ui.LocationNotice.Text) { 'Visible' } else { 'Collapsed' }
    $ui.LocationAuto.IsEnabled = [bool]$best -or (-not $job -and $ui.VpnPingButton.IsEnabled)
    $ui.LocationAuto.ToolTip = if ($best) { 'Выбрать сервер с наименьшей задержкой HTTPS' }
        else { 'Результаты TCP не участвуют в выборе оптимальной локации.' }
}

function Set-SelectedLocation {
    param([string]$Id)
    if (-not $script:locations.Index.ContainsKey($Id)) { return }
    $script:controls.VpnServerPicker.Content = $script:locations.Index[$Id]
    Save-VpnLocation
    Set-VpnButtons
}

function Show-LocationPicker {
    param($Origin)
    $ui = $script:controls
    $state = $script:locations
    if (-not $ui.VpnServerPicker.IsEnabled -or -not $state.Index.Count) { return }
    $state.Origin = $Origin
    $ui.LocationProfile.Text = $ui.VpnProfileList.SelectedItem.Name
    $ui.LocationSearch.Clear()
    $ui.LocationRows.ItemsSource = $state.View
    $ui.LocationRows.SelectedValue = $ui.VpnServerPicker.Content.Id
    $ui.ManagerFrame.IsHitTestVisible = $false
    $ui.LocationPanel.Visibility = 'Visible'
    Update-LocationActions
    $null = $ui.LocationSearch.Focus()
    if ($ui.LocationRows.SelectedItem) { $ui.LocationRows.ScrollIntoView($ui.LocationRows.SelectedItem) }
    if (-not $script:vpnPingRun -and -not $script:vpnLatencies.ContainsKey($state.ProfileId)) {
        Start-LocationPing
    }
}

function Close-LocationPicker {
    param([switch]$Apply, [switch]$Connect)
    $ui = $script:controls
    if ($ui.LocationPanel.Visibility -ne 'Visible') { return }
    $picked = $ui.LocationRows.SelectedItem
    if ($Apply -and (-not $picked -or -not $ui.LocationSelect.IsEnabled)) { return }
    if ($Connect -and -not $ui.LocationConnect.IsEnabled) { return }
    $ui.LocationPanel.Visibility = 'Collapsed'
    $ui.ManagerFrame.IsHitTestVisible = $true
    if ($Apply) { Set-SelectedLocation $picked.Id }
    if ($script:locations.Origin) { $null = $script:locations.Origin.Focus() }
    if ($Connect) { Connect-SelectedVpn }
}

function Start-LocationPing {
    param([string]$ServerId)
    $profile = $script:controls.VpnProfileList.SelectedItem
    if (-not $profile -or $script:vpnPingRun -or -not $script:controls.VpnPingButton.IsEnabled) { return }
    if ($ServerId -and -not $script:locations.Index.ContainsKey($ServerId)) { return }
    Start-ManagerAction -Action VpnPing -VpnProfileId $profile.Id -VpnServerId $ServerId
}

function Show-LocationProgress {
    param($Job)
    if ($Job.VpnProfileId -ne $script:locations.ProfileId) { return }
    $state = $script:locations
    $state.Best = $null
    $selectedId = $script:controls.LocationRows.SelectedValue
    $state.View.Sort = 'DisplayOrder ASC'
    if ($selectedId) { $script:controls.LocationRows.SelectedValue = $selectedId }
    foreach ($row in $state.Table.DefaultView) {
        if ($Job.VpnServerId -and $row.Id -ne $Job.VpnServerId) { continue }
        $next = if ($Job.Results.ContainsKey($row.Id)) { $Job.Results[$row.Id] }
            else { [pscustomobject]@{Status='Pending';Milliseconds=$null} }
        Set-ZmLocationResult $row $next
    }
}

function Request-StopVpnPing {
    param([switch]$Discard)
    $job = $script:vpnPingRun
    if (-not $job) { return }
    if ($Discard) { $job.Discard = $true }
    if ($job.Stopping) { return }
    try {
        [void][IO.Directory]::CreateDirectory((Split-Path -Parent $job.Result))
        [IO.File]::WriteAllText($job.CancelPath, '')
        $job.Stopping = $true
        Update-LocationActions
    } catch { Set-UiStatus 'Не удалось остановить проверку пинга.' -Failure }
}

function Receive-LocationPing {
    $job = $script:vpnPingRun
    if (-not $job) { return }
    $same = -not $job.Discard -and $job.VpnProfileId -eq $script:locations.ProfileId
    if (-not $job.Process.HasExited) {
        if (-not $same -or -not [IO.File]::Exists($job.Progress)) { return }
        try {
            $text = [IO.File]::ReadAllText($job.Progress)
            if ($text.Length -le $job.Offset) { return }
            $end = $text.LastIndexOf([char]10) + 1
            if ($end -le $job.Offset) { return }
            foreach ($line in ($text.Substring($job.Offset, $end-$job.Offset) -split '[\r\n]+')) {
                if ($line -cnotmatch '^([a-f0-9]{64}) (Connected|TcpOnly|AccessDenied|Timeout|Unreachable|ProbeError|Unsupported) (\d{0,6})$') { continue }
                $id = $Matches[1]
                $result = [pscustomobject]@{ Id=$id; Status=$Matches[2]; Milliseconds=if ($Matches[3]) { [int]$Matches[3] } }
                $job.Results[$id] = $result
                Set-ZmLocationResult $script:locations.Index[$id] $result
            }
            $job.Offset = $end
            if (-not $script:run -and -not $job.Stopping) { Set-UiStatus "Проверка VPN · $($job.Results.Count) из $($job.Total)" }
            Update-LocationActions
        } catch [IO.IOException] { }
        return
    }
    $script:vpnPingRun = $null
    try {
        if ($job.Discard) { return }
        $summary = [IO.File]::ReadAllText($job.Result) | ConvertFrom-Json -ErrorAction Stop
        if ($job.Process.ExitCode -ne 0 -or -not $summary.Success) { throw 'Measurement failed.' }
        # The final result is authoritative, also when the last line was still being written.
        $results = @{}
        if (($job.VpnServerId -or $summary.Cancelled) -and $script:vpnLatencies.ContainsKey($job.VpnProfileId)) {
            $results = $script:vpnLatencies[$job.VpnProfileId].Clone()
        }
        foreach ($sample in $summary.Latencies) { $results[$sample.Id] = $sample }
        $script:vpnLatencies[$job.VpnProfileId] = $results
        if ($same -and -not $script:run) { Set-UiStatus (Get-VpnSafeMessage $summary.Message) }
    } catch {
        if ($same) { Set-UiStatus 'Не удалось завершить проверку серверов VPN. Попробуйте ещё раз.' -Failure }
    } finally {
        $job.Process.Dispose()
        Remove-Item -LiteralPath @($job.Result, $job.Progress, $job.CancelPath, "$($job.Result).tmp") -ErrorAction SilentlyContinue
        if ($same) {
            $cache = $script:vpnLatencies[$job.VpnProfileId]
            $pick = $script:controls.LocationRows.SelectedValue
            foreach ($row in $script:locations.Table.DefaultView) {
                $saved = if ($cache) { $cache[$row.Id] }
                Set-ZmLocationResult $row $saved
            }
            Update-ZmLocationOrder $script:locations
            if ($pick) {
                $script:controls.LocationRows.SelectedValue = $pick
                if ($script:controls.LocationRows.SelectedItem) { $script:controls.LocationRows.ScrollIntoView($script:controls.LocationRows.SelectedItem) }
            }
        }
        Set-VpnButtons
    }
}

function Set-VpnButtons {
    $idle = $null -eq $script:run -and $null -eq $script:appUpdateInstallTask
    $profile = $script:controls.VpnProfileList.SelectedItem
    $subscription = Test-VpnSubscription $profile
    $serverList = Test-VpnServerList $profile
    $yaml = (Get-PropertyValue $profile 'Scheme') -eq 'yaml'
    $server = $script:controls.VpnServerPicker.Content
    $fastestServer = Get-FastestVpnServer
    $running = [bool](Get-PropertyValue $script:managedVpn 'Running')
    $activeProfile = [string](Get-PropertyValue $script:managedVpn 'ProfileId')
    $storageReady = $idle -and $script:vpnStorageLoaded
    $script:controls.VpnRoutingEditor.IsEnabled = $storageReady
    $engineReady = $storageReady -and $script:vpnEngineLoaded
    $secret = $script:controls.VpnProfileLink.SecurePassword
    try { $hasLink = $secret.Length -gt 0 } finally { $secret.Dispose() }
    $script:controls.VpnProfileName.IsEnabled = $storageReady
    $script:controls.VpnProfileLink.IsEnabled = $storageReady
    $script:controls.VpnAddButton.IsEnabled = $storageReady -and $hasLink
    $script:controls.VpnImportYamlButton.IsEnabled = $storageReady
    $script:controls.VpnProfileList.IsEnabled = $storageReady
    $script:controls.VpnCopyButton.IsEnabled = $storageReady -and $null -ne $profile -and -not $yaml
    $script:controls.VpnCopyButton.Visibility = if ($yaml) { 'Collapsed' } else { 'Visible' }
    $script:controls.VpnRemoveButton.IsEnabled = $storageReady -and $null -ne $profile -and
        (-not $running -or $activeProfile -ne (Get-PropertyValue $profile 'Id'))
    $script:controls.VpnServerPicker.IsEnabled = $storageReady -and $script:locations.Index.Count -gt 0
    $script:controls.VpnServerPicker.Visibility = if ($server) { 'Visible' } else { 'Collapsed' }
    $script:controls.VpnRefreshButton.IsEnabled = $engineReady -and $null -ne $profile -and $subscription
    $script:controls.VpnRefreshButton.Visibility = if ($subscription) { 'Visible' } else { 'Collapsed' }
    $canSelectServer = $null -ne $profile -and (-not $serverList -or $null -ne $server)
    $script:controls.VpnPingButton.IsEnabled = $storageReady -and $canSelectServer
    $activeServer = [string](Get-PropertyValue $script:managedVpn 'ServerId')
    $sameProfile = $running -and $activeProfile -eq (Get-PropertyValue $profile 'Id')
    $current = $sameProfile -and (-not $serverList -or $activeServer -eq (Get-PropertyValue $server 'Id'))
    $script:controls.VpnConnectButton.IsEnabled = $engineReady -and $canSelectServer -and -not $current
    $script:controls.VpnConnectButton.Content = if ($current) { 'Подключён' } elseif ($running) { 'Сменить сервер' } else { 'Подключить' }
    $script:controls.HomeLocationRow.Visibility = if ($serverList -or ($running -and -not $current -and $profile)) { 'Visible' } else { 'Collapsed' }
    $script:controls.HomeServerPicker.Visibility = if ($server) { 'Visible' } else { 'Collapsed' }
    $script:controls.HomeRefreshServers.Visibility = if ($subscription) { 'Visible' } else { 'Collapsed' }
    $script:controls.HomeRefreshServers.Content = if ($server) { [string][char]0xE72C } else { 'Загрузить серверы' }
    $script:controls.HomeRefreshServers.FontFamily = if ($server) { 'Segoe MDL2 Assets' } else { 'Segoe UI' }
    $script:controls.HomeRefreshServers.Width = if ($server) { 36 } else { 160 }
    $script:controls.HomeSwitchServer.Visibility = if ($running -and $canSelectServer -and -not $current) { 'Visible' } else { 'Collapsed' }
    $script:controls.HomeSwitchServer.IsEnabled = $script:controls.VpnConnectButton.IsEnabled
    $script:controls.VpnConnectFastestButton.Visibility = if ($serverList) { 'Visible' } else { 'Collapsed' }
    $script:controls.VpnConnectFastestButton.IsEnabled = $engineReady -and $null -ne $fastestServer -and
        (-not $sameProfile -or $fastestServer.Id -ne $activeServer)
    $script:controls.VpnConnectFastestButton.ToolTip = if ($fastestServer) { "$($fastestServer.DisplayName) · $($fastestServer.Latency) по последней проверке HTTPS" }
        else { 'Сначала получите результат проверки задержки.' }
    $script:controls.VpnDisconnectButton.IsEnabled = $idle -and $script:vpnEngineLoaded -and $running
    $script:controls.HomeVpnToggleButton.IsEnabled = $idle -and ($script:vpnStorageLoaded -or $running)
    $script:controls.HomeVpnProfilesButton.IsEnabled = $idle
    $script:controls.HomeVpnToggleLabel.Text = if ($running) { 'Отключить VPN' }
        elseif ($engineReady -and $canSelectServer) { 'Подключить VPN' }
        elseif ($serverList) { 'Выбрать сервер' } else { 'Настроить VPN' }
    $script:controls.HomeVpnState.Text = $script:controls.ManagedVpnStatus.Text
    $script:controls.HomeVpnDot.Fill = if ($running) { '#75E3C1' } else { '#B9C9DD' }
    if ($script:controls.HomeVpnToggleButton.Tag -ne $running) {
        $script:controls.HomeVpnToggleButton.Tag = $running
    }
    $shownServer = if ($sameProfile -and $script:locations.Index.ContainsKey($activeServer)) { $script:locations.Index[$activeServer].DisplayName }
        elseif ($running) { [string](Get-PropertyValue $script:managedVpn 'ServerName') }
        else { [string](Get-PropertyValue $server 'Name') }
    $script:controls.HomeVpnProfile.Text = if ($profile) { "Профиль: $($profile.Name)" }
        elseif ($running) { 'Профиль недоступен' } else { 'Профиль не выбран' }
    if ($running -and -not $sameProfile) {
        $active = $script:controls.VpnProfileList.Items | Where-Object Id -eq $activeProfile | Select-Object -First 1
        if ($active) { $shownServer = "$($active.Name) · $shownServer" }
    }
    $script:controls.HomeVpnServer.Text = if ($running -and $shownServer) { "Подключён: $shownServer" } else { '' }
    $script:controls.HomeVpnServer.Visibility = if ($running -and $shownServer) { 'Visible' } else { 'Collapsed' }
    $script:controls.HomeVpnToggleButton.ToolTip = (@(
        $script:controls.HomeVpnProfile.Text
        $script:controls.HomeVpnServer.Text
    ) | Where-Object { $_ }) -join [Environment]::NewLine

    $result = if ($profile -and $script:vpnLatencies.ContainsKey($profile.Id)) {
        $currentResults = $script:vpnLatencies[$profile.Id]
        if ($server) { $currentResults[$server.Id] }
        elseif (-not $serverList) { $currentResults.Values | Select-Object -First 1 }
    }
    $latencyText = Get-VpnLatencyLabel $result
    $script:controls.VpnLatencyText.Text = if ($latencyText) { "Последняя проверка · $latencyText" } else { '' }
    $script:controls.VpnLatencyText.ToolTip = if ($result) { Get-ZmPingHint $result.Status }
    $script:controls.VpnLatencyText.Visibility = if ($latencyText) { 'Visible' } else { 'Collapsed' }
    Update-LocationActions
}

function Save-VpnLocation {
    if ($script:updatingLocations -or $script:updatingVpnProfiles) { return }
    $selectedProfile = $script:controls.VpnProfileList.SelectedItem
    if (-not $selectedProfile) { return }
    $selectedServer = $script:controls.VpnServerPicker.Content
    try { Set-ManagerVpnChoice $selectedProfile.Id ([string](Get-PropertyValue $selectedServer 'Id')) }
    catch { Set-UiStatus 'Не удалось сохранить выбранную локацию VPN.' -Failure }
}

function Update-VpnServers {
    $ui = $script:controls
    $profile = $ui.VpnProfileList.SelectedItem
    $picker = $ui.VpnServerPicker
    $profileId = [string](Get-PropertyValue $profile 'Id')
    $previousItem = if ($script:locations.ProfileId -eq $profileId) { $picker.Content }
    $previous = [string](Get-PropertyValue $previousItem 'Id')
    if (-not $previous -and $profileId) {
        $choice = Get-ManagerVpnChoice $profileId
        $previous = [string](Get-PropertyValue $choice 'ServerId')
        if ($profileId -eq (Get-PropertyValue $script:managedVpn 'ProfileId')) {
            $previous = [string](Get-PropertyValue $script:managedVpn 'ServerId')
        }
    }
    if ($script:vpnPingRun -and $script:vpnPingRun.VpnProfileId -ne $profileId) { Request-StopVpnPing }
    $hint = $ui.VpnServerHint
    $servers = @()
    try {
        if (-not $profile) { $hint.Text = 'Выберите профиль.' }
        elseif (Test-VpnServerList $profile) {
            $servers = @(Get-ZapretVpnServers -Id $profile.Id)
            $hint.Text = if ($servers.Count) { "Серверов: $($servers.Count). Нажмите на локацию для выбора и проверки." }
                elseif (Test-VpnSubscription $profile) { 'Нажмите «Загрузить серверы», чтобы получить список подписки.' }
                else { 'Нет серверов в профиле YAML.' }
        } else { $hint.Text = 'Сервер указан в ссылке профиля.' }
        $model = New-ZmLocationModel $profileId $servers $script:vpnLatencies[$profileId]
    } catch {
        $hint.Text = 'Не удалось прочитать серверы профиля.'
        $model = New-ZmLocationModel $profileId @() $null
    }
    $script:locations = $model
    $ui.LocationRows.ItemsSource = $null
    Update-ZmLocationOrder $model
    $picker.Content = if ($model.Index.ContainsKey($previous)) { $model.Index[$previous] }
        elseif ($model.Index.Count) {
            $same = @(if ($previousItem) { $model.Table.DefaultView | Where-Object { $_.Name -ceq $previousItem.Name -and $_.Protocol -eq $previousItem.Protocol } })
            if ($same.Count -eq 1) { $same[0] } else { $model.View[0] }
        }
    if ($script:vpnPingRun -and $script:vpnPingRun.VpnProfileId -eq $profileId) { Show-LocationProgress $script:vpnPingRun }
    Save-VpnLocation
    $ui.VpnRefreshButton.Content = if ($servers.Count -gt 0) { 'Обновить серверы' } else { 'Загрузить серверы' }
    Set-VpnButtons
}

function Update-VpnProfiles {
    param([string]$SelectId)

    $list = $script:controls.VpnProfileList
    if (-not $SelectId) { $SelectId = [string]$list.SelectedValue }
    $script:updatingVpnProfiles = $true
    try {
        $profiles = if ($script:vpnStorageLoaded) { @(Get-ZapretVpnProfiles) }
        $list.ItemsSource = @($profiles | Where-Object { $null -ne $_ })
        if ($SelectId -and @($profiles | Where-Object Id -eq $SelectId).Count -eq 1) {
            $list.SelectedValue = $SelectId
        } elseif ($list.Items.Count -gt 0) { $list.SelectedIndex = 0 }
        $script:controls.VpnProfilesEmpty.Visibility = if ($list.Items.Count -eq 0) { 'Visible' } else { 'Collapsed' }
        $script:controls.VpnProfilesEmpty.Text = if ($script:vpnStorageLoaded) {
            'Здесь появятся добавленные профили.'
        } else { 'Хранилище VPN-профилей недоступно.' }
    } catch {
        Set-UiStatus 'Не удалось прочитать VPN-профили.' -Failure
    } finally {
        $script:updatingVpnProfiles = $false
        Update-VpnServers
    }
}

function Add-VpnProfileFromForm {
    if (-not $script:controls.VpnAddButton.IsEnabled) { return }
    try {
        $profile = Add-ZapretVpnProfile -Name $script:controls.VpnProfileName.Text -Link $script:controls.VpnProfileLink.Password
        $script:controls.VpnProfileLink.Clear()
        $script:controls.VpnProfileName.Clear()
        Update-VpnProfiles -SelectId $profile.Id
        Set-UiStatus 'VPN-профиль добавлен.'
    } catch {
        Set-UiStatus (Get-VpnSafeMessage ($_.Exception.GetBaseException().Message)) -Failure
    }
}

function Show-VpnProfileRename {
    param($Profile)

    if (-not $Profile -or -not $script:controls.VpnProfileList.IsEnabled) { return }
    $dialog = [Windows.Markup.XamlReader]::Parse(@'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Переименовать VPN-профиль" WindowStartupLocation="CenterOwner" ShowInTaskbar="False"
        SizeToContent="WidthAndHeight" ResizeMode="NoResize" FontFamily="Segoe UI" FontSize="13">
    <StackPanel Width="330" Margin="18">
        <Label Content="_Название профиля" Target="{Binding ElementName=ProfileName}" Padding="0,0,0,5"/>
        <TextBox x:Name="ProfileName" MaxLength="120" MinHeight="30" Padding="5,3"/>
        <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,14,0,0">
            <Button x:Name="SaveName" Content="Сохранить" IsDefault="True" MinWidth="85" Padding="8,4" Margin="0,0,7,0"/>
            <Button Content="Отмена" IsCancel="True" MinWidth="85" Padding="8,4"/>
        </StackPanel>
    </StackPanel>
</Window>
'@)
    $dialog.Owner = $script:window
    Set-ManagerDialogTheme $dialog
    $name = $dialog.FindName('ProfileName')
    $name.Text = $Profile.Name
    $name.Add_Loaded({
        param($sender)
        $null = $sender.Focus()
        $sender.SelectAll()
    })
    $name.Add_TextChanged({
        param($sender)
        $button = [Windows.Window]::GetWindow($sender).FindName('SaveName')
        $button.IsEnabled = -not [string]::IsNullOrWhiteSpace($sender.Text)
    })
    $dialog.FindName('SaveName').Add_Click({
        param($sender)
        [Windows.Window]::GetWindow($sender).DialogResult = $true
    })
    if ($dialog.ShowDialog() -ne $true) { return }
    try {
        $renamed = Rename-ZapretVpnProfile -Id $Profile.Id -Name $name.Text
        Update-VpnProfiles -SelectId $renamed.Id
        Set-UiStatus 'VPN-профиль переименован.'
    } catch {
        Set-UiStatus (Get-VpnSafeMessage ($_.Exception.GetBaseException().Message)) -Failure
    }
}

function Import-VpnYamlFromFile {
    if (-not $script:controls.VpnImportYamlButton.IsEnabled) { return }
    $dialog = [Microsoft.Win32.OpenFileDialog]::new()
    $dialog.Title = 'Выберите YAML-файл Clash или Mihomo'
    $dialog.Filter = 'Конфигурации YAML (*.yaml;*.yml)|*.yaml;*.yml'
    if ($dialog.ShowDialog($script:window) -ne $true) { return }
    try {
        $profile = Import-ZapretVpnYamlProfile -LiteralPath $dialog.FileName -Name $script:controls.VpnProfileName.Text
        $script:controls.VpnProfileName.Clear()
        Update-VpnProfiles -SelectId $profile.Id
        $message = "Серверов импортировано из YAML: $($profile.ServerCount)."
        if ($profile.Skipped -gt 0) { $message += " Пропущено записей: $($profile.Skipped)." }
        Set-UiStatus $message
    } catch {
        Set-UiStatus (Get-VpnSafeMessage ($_.Exception.GetBaseException().Message)) -Failure
    }
}

function Show-VpnRoutingPaths {
    # .NET Framework raises SelectionChanged before SelectedValue finishes updating.
    $item = $script:controls.VpnRoutingMode.SelectedItem
    $mode = if ($null -ne $item) { [string]$item.Tag }
    $editable = $mode -in 'Include', 'Exclude' -and $null -ne $script:vpnRouting
    $script:controls.VpnRoutingPathsPanel.Visibility = if ($editable) { 'Visible' } else { 'Collapsed' }
    $script:controls.VpnRoutingPaths.ItemsSource = if ($editable) { ,$script:vpnRouting.$mode } else { $null }
    $script:controls.VpnRoutingRemove.IsEnabled = $false
}

function Read-VpnRoutingForm {
    try {
        $script:vpnRouting = Get-ZapretVpnRouting
        $script:controls.VpnRoutingMode.SelectedValue = $script:vpnRouting.Mode
        Show-VpnRoutingPaths
    } catch {
        $script:vpnRouting = $null
        Set-UiStatus ("Не удалось прочитать настройки маршрутизации VPN. " + $_.Exception.GetBaseException().Message) -Failure
    }
}

function Add-VpnRoutingPaths {
    $mode = [string]$script:controls.VpnRoutingMode.SelectedValue
    if (-not $script:vpnRouting -or $mode -notin 'Include', 'Exclude') { return }
    $picker = [Microsoft.Win32.OpenFileDialog]::new()
    $picker.Filter = 'Приложения Windows (*.exe)|*.exe'
    $picker.Title = 'Выберите приложения для маршрутизации VPN'
    $picker.Multiselect = $true
    if ($picker.ShowDialog($script:window) -ne $true) { return }
    $list = @($script:vpnRouting.$mode)
    try {
        foreach ($choice in $picker.FileNames) {
            $file = Get-ZapretVpnApplicationPath $choice
            if ($file -notin $list) { $list += $file }
        }
    } catch { Set-UiStatus $_.Exception.GetBaseException().Message -Failure; return }
    if ($list.Count -gt 128) { Set-UiStatus 'В каждом списке VPN можно указать до 128 приложений.' -Failure; return }
    $script:vpnRouting.$mode = $list
    Show-VpnRoutingPaths
}

function Save-VpnRoutingForm {
    if (-not $script:vpnRouting) { return }
    try {
        $mode = [string]$script:controls.VpnRoutingMode.SelectedValue
        $script:vpnRouting = Set-ZapretVpnRouting -Mode $mode -Include $script:vpnRouting.Include -Exclude $script:vpnRouting.Exclude -Revision $script:vpnRouting.Revision
        Show-VpnRoutingPaths
        Set-UiStatus 'Маршрутизация приложений сохранена. Она будет применена при следующем подключении VPN.'
    } catch { Set-UiStatus $_.Exception.GetBaseException().Message -Failure }
}

function Connect-SelectedVpn {
    $profile = $script:controls.VpnProfileList.SelectedItem
    if ($script:controls.VpnConnectButton.IsEnabled -and $profile) {
        Start-ManagerAction -Action VpnConnect -VpnProfileId $profile.Id -VpnServerId ([string](Get-PropertyValue $script:controls.VpnServerPicker.Content 'Id'))
    }
}

function Close-LiveVpnProbe {
    if ($script:liveProbe) {
        $probe = $script:liveProbe
        $script:liveProbe = $null
        try {
            if (-not $probe.Handle.IsCompleted) { $probe.Stop.Cancel(); $probe.Shell.Stop() }
        } finally { $probe.Shell.Dispose(); $probe.Stop.Dispose() }
    }
}

function Show-LiveVpnReading {
    param([string]$Reading, [string]$Hint)
    foreach ($control in $script:controls.HomeVpnPing, $script:controls.LiveVpnPing) {
        $control.Visibility = if ($Reading) { 'Visible' } else { 'Collapsed' }
        $control.Text = $Reading
        if ($control -eq $script:controls.HomeVpnPing) {
            $control.Foreground = if ($Reading -like 'HTTPS · * мс') { '#75E3C1' }
                elseif ($Reading -like 'Нет доступа*') { '#FFD28B' } else { '#D2E6EE' }
        }
        $control.ToolTip = if ($Hint) { $Hint } elseif ($Reading) {
            'Время ответа HTTPS через активный сервер. Проверено в ' + (Get-Date -Format 'HH:mm:ss')
        } else { $null }
    }
}

function Update-LiveVpnProbe {
    $now = [datetime]::UtcNow
    $legacy = [bool](Get-PropertyValue $script:managedVpn 'NeedsReconnect')
    $key = if ($script:pingSeconds -and (Get-PropertyValue $script:managedVpn 'Running')) {
        $session = Get-PropertyValue $script:managedVpn 'ProbeSession'
        "$($script:managedVpn.ProfileId)/$($script:managedVpn.ServerId)/$session/$legacy"
    }
    if ($key -cne $script:liveTarget) {
        $script:liveTarget = $key
        $script:lastLiveSample = $null
        $script:nextLivePing = $now
        if ($script:liveProbe) { $script:liveProbe.Obsolete = $true; $script:liveProbe.Stop.Cancel() }
        if ($key -and $legacy) {
            Show-LiveVpnReading 'Для замера переподключите VPN' 'Соединение запущено в старой версии. Один раз отключите и включите VPN в менеджере. Во время переподключения трафик может пойти напрямую.'
        } else { Show-LiveVpnReading '' }
    }
    if ($script:liveProbe) {
        $probe = $script:liveProbe
        if (-not $probe.Handle.IsCompleted) { return }
        $hint = ''
        $measured = $false
        $reading = $null
        try {
            $elapsed = $probe.Shell.EndInvoke($probe.Handle)
            if ($probe.Shell.Streams.Error.Count) { throw $probe.Shell.Streams.Error[0].Exception }
            if ($probe.Shell.HadErrors -or $elapsed.Count -ne 1) { throw 'Missing latency result' }
            $reading = if ($elapsed[0] -is [int]) { [pscustomobject]@{Status='Connected';Milliseconds=$elapsed[0]} }
                else { $elapsed[0] }
            if ($reading.Status -eq 'AccessDenied') {
                $label = 'Нет доступа · 10013'
                $hint = Get-ZmPingHint 'AccessDenied'
            } elseif ($reading.Status -in 'Connected','TcpOnly' -and [int]$reading.Milliseconds -gt 0) {
                $method = if ($reading.Status -eq 'TcpOnly') { 'TCP' } else { 'HTTPS' }
                $label = "$method · $($reading.Milliseconds) мс"
                if ($method -eq 'TCP') { $hint = Get-ZmPingHint 'TcpOnly' }
                $measured = $true
            } else { throw 'Invalid measurement' }
        } catch {
            $reason = $_.Exception.GetBaseException()
            if ($reason.GetType().FullName -eq 'ZapretManager.VpnEndpointException') {
                $label = 'HTTPS · нет замера'
                $hint = if ($reason.TimedOut) { 'Истекло время ожидания тестового сайта.' }
                    else { 'Тестовые сайты не дали измерить задержку.' }
                $hint += ' Это не означает, что VPN отключён. Другие сайты могут работать.'
            } else {
                $label = 'Замер недоступен'
                $hint = 'Не удалось выполнить замер в приложении. Менеджер повторит попытку автоматически.'
            }
        } finally { Close-LiveVpnProbe }
        if (-not $probe.Obsolete -and $key -and $key -ceq $probe.Target) {
            if ($measured) {
                $script:lastLiveSample = [pscustomobject]@{ Ms = [int]$reading.Milliseconds; Time = (Get-Date -Format 'HH:mm:ss'); Method = $method }
            } elseif ($script:lastLiveSample -and -not $reading) {
                $last = $script:lastLiveSample
                $prefix = if ($last.Method -eq 'TCP') { 'TCP · ' } else { '' }
                $label = "$($prefix)Было $($last.Ms) мс в $($last.Time)"
                $hint += " Последний успешный замер в $($last.Time)."
            }
            Show-LiveVpnReading $label $hint
            $id = Get-LocationActiveId
            if ($reading -and -not $script:vpnPingRun -and $id -and $script:locations.Index.ContainsKey($id)) {
                Set-ZmLocationResult $script:locations.Index[$id] $reading
                if ($script:locations.Checked) { Update-ZmLocationOrder $script:locations }
                Set-VpnButtons
            }
            # A slow probe must not immediately launch another one on the same connection.
            if ($now -ge $script:nextLivePing) { $script:nextLivePing = $now.AddSeconds($script:pingSeconds) }
        }
    }
    if (-not $key -or $legacy -or $now -lt $script:nextLivePing -or (Get-PropertyValue $script:run 'Action') -in 'VpnConnect','VpnDisconnect') { return }
    if ($script:vpnPingRun -and $script:vpnPingRun.VpnProfileId -eq $script:managedVpn.ProfileId -and
            (-not $script:vpnPingRun.VpnServerId -or $script:vpnPingRun.VpnServerId -eq $script:managedVpn.ServerId) -and
            -not $script:vpnPingRun.Results.ContainsKey([string]$script:managedVpn.ServerId)) { return }
    $script:nextLivePing = $now.AddSeconds($script:pingSeconds)
    $shell = [PowerShell]::Create()
    $stop = [Threading.CancellationTokenSource]::new()
    try {
        $null = $shell.AddCommand('Import-Module').AddParameter('Name', (Join-Path $appDirectory 'ZapretManager.VpnEngine.psm1')).AddParameter('ErrorAction','Stop')
        $null = $shell.AddStatement().AddCommand('Measure-ZapretActiveVpnLatency').AddParameter('Detailed',$true).AddParameter('Stop',$stop.Token)
        $handle = $shell.BeginInvoke()
        $script:liveProbe = [pscustomobject]@{ Shell=$shell; Handle=$handle; Target=$key; Obsolete=$false; Stop=$stop }
    } catch {
        $stop.Dispose()
        $shell.Dispose()
        Show-LiveVpnReading 'Замер недоступен' 'Не удалось запустить фоновую проверку. Менеджер повторит попытку автоматически.'
    }
}

function Update-ManagedVpnStatus {
    $script:managedVpn = $null
    $status = $script:controls.ManagedVpnStatus
    $details = $script:controls.ManagedVpnDetails
    $status.Foreground = '#385471'
    $script:controls.ManagedVpnPill.Background = '#E6EEF8'
    try {
        if (-not $script:vpnEngineLoaded) { throw 'VPN engine unavailable.' }
        $script:managedVpn = Get-ZapretManagedVpnState
        $engineName = [string](Get-PropertyValue $script:managedVpn 'EngineName')
        $engineVersion = [string](Get-PropertyValue $script:managedVpn 'EngineVersion')
        $engineDetails = "$engineName $engineVersion".Trim()
        if (Get-PropertyValue $script:managedVpn 'Running') {
            $status.Text = 'Подключён'
            $status.Foreground = '#146047'
            $script:controls.ManagedVpnPill.Background = '#DDF5EA'
            $server = [string](Get-PropertyValue $script:managedVpn 'ServerName')
            $displayId = Get-LocationActiveId
            if ($displayId -and $script:locations.Index.ContainsKey($displayId)) { $server = $script:locations.Index[$displayId].DisplayName }
            $details.Text = if ($server) { "Сервер: $server" } else { 'Туннель работает.' }
            if ($engineDetails) { $details.Text += " · $engineDetails" }
            if (Get-PropertyValue $script:managedVpn 'NeedsReconnect') {
                $details.Text += [Environment]::NewLine + 'VPN запущен в старой версии. Для замера задержки и смены сервера один раз отключите и снова подключите VPN.'
            }
        } else {
            $status.Text = 'Отключён'
            $details.Text = if ($engineDetails) { $engineDetails } else { 'Движок sing-box или Xray выбирается по профилю.' }
        }
    } catch {
        $status.Text = 'Недоступен'
        $details.Text = 'Не удалось прочитать состояние встроенного VPN.'
    }
}

function Get-ProfileDisplayName {
    param([string]$Profile)

    if ($Profile -match '^general \((.+)\)\.bat$') { return $Matches[1] }
    if ($Profile -ieq 'general.bat') { return 'GENERAL' }
    [IO.Path]::GetFileNameWithoutExtension($Profile)
}

function Get-ZapretFolder {
    $component = Get-PropertyValue $script:components 'Zapret'
    $folder = [string](Get-PropertyValue $component 'Path')
    if (-not $folder) { $folder = [string](Get-PropertyValue $script:state 'InstallPath') }
    if ($folder -and [IO.Path]::IsPathRooted($folder) -and [IO.Directory]::Exists($folder)) {
        $folder
    }
}

function Open-ZapretFolder {
    $folder = Get-ZapretFolder
    if (-not $folder) {
        Set-UiStatus 'Папка zapret пока недоступна. Сначала установите zapret.' -Failure
        return
    }
    try {
        Start-Process -FilePath (Join-Path $env:SystemRoot 'explorer.exe') -ArgumentList ('"{0}"' -f $folder) -ErrorAction Stop
    } catch {
        Set-UiStatus "Не удалось открыть папку zapret. $($_.Exception.GetBaseException().Message)" -Failure
    }
}

function Get-ResultCategory {
    param([string]$Probe)

    switch -Wildcard ($Probe) {
        'DiscordCdn*' { return 'Images' }
        'DiscordMedia*' { return 'Images' }
        'DiscordExternal*' { return 'Images' }
        'DiscordStatic*' { return 'Images' }
        'Discord*' { return 'Discord' }
        'YouTube*' { return 'YouTube' }
    }
}

function Get-ProbeElapsedMs {
    param($Row)

    $elapsed = 0
    if ([int]::TryParse([string](Get-PropertyValue $Row 'ElapsedMs'), [ref]$elapsed) -and $elapsed -ge 0) {
        $elapsed
    }
}

function Get-DashboardResult {
    param([object[]]$Rows)

    $good = @($Rows | Where-Object { $_.Success -eq $true }).Count
    $appearance = if ($Rows.Count -eq 0) {
        @('Нет данных', '#EFF3F9', '#4B5D78')
    } elseif ($good -eq $Rows.Count) {
        @('Работает', '#E5F6EF', '#0B6444')
    } elseif ($good -eq 0) {
        @('Сбой', '#FBEAEF', '#A32439')
    } else {
        @('Частично', '#FFF3D9', '#80500E')
    }

    $attempts = foreach ($result in $Rows) {
        $label = $script:probeNames[$result.Probe]
        if (-not $label) { $label = $result.Probe }
        $hostname = Get-PropertyValue $result 'HostName'
        if ($hostname -and $result.Probe -eq 'DiscordExternal') { $label = $hostname }
        $address = Get-PropertyValue $result 'Address'
        if ($address) { $label = "$label ($address)" }
        $code = Get-PropertyValue $result 'StatusCode'
        $errorText = Get-PropertyValue $result 'Error'
        if ($result.Success -eq $true) {
            $status = if ($code) { "HTTP $code" } else { 'работает' }
            $elapsed = Get-ProbeElapsedMs $result
            if ($null -ne $elapsed) { "$label — $status, $elapsed мс" } else { "$label — $status" }
        } elseif ($errorText) {
            "$label — $errorText"
        } elseif ($code) {
            "$label — HTTP $code"
        } else {
            "$label — сбой"
        }
    }

    $groups = foreach ($group in @($Rows | Group-Object -Property Probe)) {
        $label = $script:probeNames[$group.Name]
        if (-not $label) { $label = $group.Name }
        $passed = @($group.Group | Where-Object { $_.Success -eq $true }).Count
        "$label $passed/$($group.Count)"
    }

    [pscustomobject]@{
        Label = $appearance[0]
        Background = $appearance[1]
        Color = $appearance[2]
        Attempts = if ($Rows.Count) { $attempts -join [Environment]::NewLine } else { 'Нет результатов проверки.' }
        Groups = $groups -join ', '
    }
}

function Set-DashboardButtons {
    $hasState = $null -ne $script:state
    $idle = $null -eq $script:run -and $null -eq $script:appUpdateInstallTask
    $hasProfiles = $hasState -and @($script:state.Profiles).Count -gt 0
    $zapretFolder = Get-ZapretFolder
    $selected = $script:controls.ProfilesGrid.SelectedItem
    $hasSelection = $selected -is [Data.DataRowView]
    $alreadyActive = $hasSelection -and $hasState -and $script:state.Running -and
        $selected.Row['BatchName'] -ieq $script:state.ActiveProfile
    $script:controls.SwitchButton.IsEnabled = $idle -and $hasSelection -and -not $alreadyActive
    $script:controls.TestActiveButton.IsEnabled = $idle -and $hasState -and $script:state.Running -and
        [bool]$script:state.ActiveProfile
    $script:controls.TestAllButton.IsEnabled = $idle -and $hasProfiles
    $classic = (Get-PropertyValue $script:state 'Engine') -ne 'Zapret2'
    $legacy = [bool](Get-PropertyValue $script:state 'LegacyZapret2Selected')
    $script:controls.SelectZapret1Button.IsEnabled = $idle -and $hasState -and (-not $classic -or -not $zapretFolder)
    $script:controls.SelectZapret2Button.IsEnabled = $idle -and $hasState -and ($classic -or $legacy -or -not $zapretFolder)
    $script:controls.EngineStatusText.Text = if ($legacy) { 'Выбран прежний пакет. Нажмите «Zapret 2», чтобы перейти на Flowseal.' } elseif (-not $zapretFolder) { 'Выберите движок для установки' } elseif ($classic) { 'Выбран Zapret' } else { 'Выбран Zapret 2' }
    $canAutotune = $hasProfiles -or (-not $classic -and [bool]$zapretFolder)
    $script:controls.AutotuneButton.IsEnabled = $idle -and $canAutotune
    $script:controls.AutotuneResultsButton.Visibility = if ($script:lastAutotune) { 'Visible' } else { 'Collapsed' }
    $script:controls.AutotuneResultsButton.IsEnabled = $idle
    $testing = Test-StrategyTestOperation $script:run
    $cancelPending = $testing -and [IO.File]::Exists([string](Get-PropertyValue $script:run 'CancelPath'))
    $script:controls.StopStrategyTestButton.Visibility = if ($testing) { 'Visible' } else { 'Collapsed' }
    $script:controls.StopStrategyTestButton.IsEnabled = $testing -and -not $cancelPending
    $script:controls.StopStrategyTestButton.Content = if ($cancelPending) { 'Останавливаю…' } else { 'Остановить тест' }
    $zapret = Get-PropertyValue $script:components 'Zapret'
    $tg = Get-PropertyValue $script:components 'TgWsProxy'
    $tgInstalled = Get-PropertyValue $tg 'Installed'
    $tgRunning = Get-PropertyValue $tg 'Running'
    $operationsReady = $idle -and $null -ne $script:components
    $script:controls.ZapretToggleButton.IsEnabled = $operationsReady
    $script:controls.HomeProfilesButton.IsEnabled = $hasProfiles
    $script:controls.HomeProfilesButton.Visibility = if ($zapretFolder) { 'Visible' } else { 'Collapsed' }
    $script:controls.HomeOpenFolderButton.IsEnabled = [bool]$zapretFolder
    $script:controls.HomeOpenFolderButton.Visibility = if ($zapretFolder) { 'Visible' } else { 'Collapsed' }
    $script:controls.HomeOpenFolderButton.ToolTip = $zapretFolder
    $script:controls.TestsOpenFolderButton.IsEnabled = [bool]$zapretFolder
    $script:controls.TestsOpenFolderButton.ToolTip = $zapretFolder
    $script:controls.TestsImportStrategyButton.IsEnabled = $idle -and [bool]$zapretFolder
    $script:controls.TestsEditListsButton.IsEnabled = $idle -and [bool]$zapretFolder
    $script:controls.TestsActions.Visibility = if ($canAutotune) { 'Visible' } else { 'Collapsed' }
    $script:controls.StrategyFolderPanel.Visibility = if ($zapretFolder) { 'Visible' } else { 'Collapsed' }
    $script:controls.TestsResultsPanel.Visibility = if ($hasProfiles) { 'Visible' } else { 'Collapsed' }
    $script:controls.TestsEmptyPanel.Visibility = if ($hasProfiles) { 'Collapsed' } else { 'Visible' }
    $script:controls.TestsEmptyTitle.Text = if ($zapretFolder) { 'Нет профилей для проверки' } else { 'Zapret ещё не установлен' }
    $script:controls.TestsEmptyDetails.Text = if (-not $classic -and $zapretFolder) { 'Импортируйте стратегию или запустите «Автоподбор и генерация», чтобы проверить встроенные варианты Zapret 2.' }
        elseif ($zapretFolder) { 'Откройте папку zapret и добавьте совместимый профиль .bat.' }
        else { 'Выберите движок вверху, чтобы установить его и открыть список стратегий.' }
    $script:controls.TestsInstallButton.Visibility = if ($zapretFolder) { 'Collapsed' } else { 'Visible' }
    $script:controls.TestsInstallButton.IsEnabled = $operationsReady -and -not $zapretFolder
    $script:controls.TgToggleButton.IsEnabled = $operationsReady
    $script:controls.TgCopyButton.IsEnabled = [bool]($tgRunning -and (Get-PropertyValue $tg 'ConnectUrl'))
    $script:controls.TgCopyButton.Visibility = if ($script:controls.TgCopyButton.IsEnabled) { 'Visible' } else { 'Hidden' }
    $script:controls.StopBothButton.IsEnabled = $operationsReady -and $script:vpnConnected -and
        ((Get-PropertyValue $zapret 'Running') -or $tgRunning)
    $script:controls.StopBothButton.Visibility = if ((Get-PropertyValue $zapret 'Running') -or $tgRunning) { 'Visible' } else { 'Collapsed' }
    $script:controls.CheckUpdatesButton.IsEnabled = $operationsReady
    $zapret2Installed = [bool](Get-PropertyValue $script:state 'Zapret2Path')
    $script:controls.InstallZapret2Button.IsEnabled = $operationsReady -and $hasState
    $script:controls.InstallZapret2Button.Content = if ($zapret2Installed) { 'Обновить' } else { 'Установить' }
    $script:controls.RemoveZapret2Button.IsEnabled = $operationsReady -and $zapret2Installed
    $script:controls.InstallTgButton.IsEnabled = $operationsReady -and (Test-ReleaseAvailable 'TgWsProxy')
    $script:controls.RemoveTgButton.IsEnabled = $operationsReady -and $tgInstalled
    $script:controls.DnsAdapterPicker.IsEnabled = $idle
    $script:controls.RefreshDnsButton.IsEnabled = $idle
    foreach ($id in @('Google', 'Cloudflare', 'Yandex', 'Automatic')) {
        $script:controls["Dns$id"].IsEnabled = $idle -and $null -ne $script:controls.DnsAdapterPicker.SelectedItem
    }
    $script:controls.ApplyDnsButton.IsEnabled = $operationsReady -and (Test-DnsChange)
    $script:controls.BusyProgress.Visibility = if ($idle) { 'Collapsed' } else { 'Visible' }
    Update-AppUpdateControls
    Set-VpnButtons
    if ($script:page -eq 'ServiceSettings') { Update-ServiceSettingsControls }
    $status = Get-PropertyValue $script:state 'ServiceStatus'
    if ($status -in 'StopPending','StartPending') {
        # The worker may have timed out while SCM still owns the transition.
        # Leave VPN, Telegram and DNS available until the next status refresh.
        $script:controls.EngineStatusText.Text = if ($status -eq 'StopPending') { 'Windows останавливает службу Zapret…' }
            else { 'Windows запускает службу Zapret…' }
        foreach ($name in 'ZapretToggleButton','SwitchButton','TestActiveButton','TestAllButton','AutotuneButton',
            'SelectZapret1Button','SelectZapret2Button','TestsInstallButton','InstallZapret2Button',
            'RemoveZapret2Button','SaveServiceSettingsButton','TestsImportStrategyButton','TestsEditListsButton') {
            $script:controls[$name].IsEnabled = $false
        }
        if (Get-PropertyValue $zapret 'Running') { $script:controls.StopBothButton.IsEnabled = $false }
    }
}

function Show-Page {
    param([ValidateSet('Home', 'Vpn', 'Tests', 'SiteMonitor', 'ServiceSettings', 'Updates', 'Dns', 'Preferences', 'Faq')][string]$Page)

    if ($Page -eq $script:page) { return }
    $script:page = $Page
    $script:controls.PageTitle.Text = $script:pageTitles[$Page]
    foreach ($pageName in $script:pageTitles.Keys) {
        $script:controls[($pageName + 'Page')].Visibility = if ($pageName -eq $Page) { 'Visible' } else { 'Collapsed' }
    }
    $selectedNav = $script:controls[($Page + 'Nav')]
    if (-not $selectedNav.IsChecked) { $selectedNav.IsChecked = $true }
    if ($Page -eq 'Dns' -and $null -eq $script:run) { Update-DnsPage }
    if ($Page -eq 'Vpn') { Update-VpnProfiles }
    if ($Page -eq 'ServiceSettings') {
        if ($script:serviceSettingsDirty) { Update-ServiceSettingsControls }
        else { Read-ServiceSettingsForm }
    }
}

function Read-ServiceSettingsForm {
    $script:settingControlsLoading = $true
    $script:serviceSettingsDirty = $false
    $script:serviceSettings = $null
    try {
        if (-not (Get-ZapretFolder)) { throw 'Сначала установите Zapret во вкладке «Обновления».' }
        $settings = Get-ZapretServiceSettings
        $script:controls.GameModePicker.SelectedValue = $settings.GameMode
        $script:controls.GameTcpPorts.Text = $settings.TcpPorts
        $script:controls.GameUdpPorts.Text = $settings.UdpPorts
        $script:controls.GamePortRanges.Visibility = if ($settings.SupportsPortRanges) { 'Visible' } else { 'Collapsed' }
        $canLoadList = $settings.CanLoadIpSet -or $settings.IpSetMode -eq 'loaded'
        $script:controls.IpSetLoadedOption.IsEnabled = $canLoadList
        $script:controls.IpSetListHint.Visibility = if ($canLoadList) { 'Collapsed' } else { 'Visible' }
        $script:controls.IpSetModePicker.SelectedValue = $settings.IpSetMode
        $v2 = $settings.Engine -eq 'Zapret2'
        $script:controls.YoutubeWsPanel.Visibility = if ($v2) { 'Visible' } else { 'Collapsed' }
        $script:controls.YoutubeWsModePicker.SelectedValue = $settings.YoutubeWsMode
        $script:controls.FlowsealAutoCheckPanel.Visibility = if ($v2) { 'Collapsed' } else { 'Visible' }
        $script:controls.FlowsealAutoCheck.IsChecked = $settings.AutoUpdateCheck
        $script:serviceSettings = $settings
    } catch {
        $script:controls.ServiceSettingsHint.Text = $_.Exception.GetBaseException().Message
    } finally {
        $script:settingControlsLoading = $false
        $script:controls.ServiceSettingsForm.Visibility = if ($script:serviceSettings) { 'Visible' } else { 'Collapsed' }
        Update-ServiceSettingsControls
    }
}

function Get-ServiceSettingsDraft {
    $settings = $script:serviceSettings
    if ($null -eq $settings) { return }
    $draft = [ordered]@{
        GameMode = [string](Get-PropertyValue $script:controls.GameModePicker.SelectedItem 'Tag')
        TcpPorts = ConvertTo-ZapretPortRanges -Value $script:controls.GameTcpPorts.Text
        UdpPorts = ConvertTo-ZapretPortRanges -Value $script:controls.GameUdpPorts.Text
        IpSetMode = [string](Get-PropertyValue $script:controls.IpSetModePicker.SelectedItem 'Tag')
        AutoUpdateCheck = [bool]$script:controls.FlowsealAutoCheck.IsChecked
        ExpectedRevision = $settings.Revision
    }
    if ($settings.Engine -eq 'Zapret2') {
        $draft.YoutubeWsMode = [string](Get-PropertyValue $script:controls.YoutubeWsModePicker.SelectedItem 'Tag')
    }
    $draft
}

function Update-ServiceSettingsControls {
    if ($script:settingControlsLoading) { return }
    $idle = $null -eq $script:run -and $null -eq $script:appUpdateInstallTask
    $script:controls.PageTitle.Text = if ((Get-PropertyValue $script:state 'Engine') -eq 'Zapret2') { 'Настройки Zapret 2' } else { 'Настройки классического Zapret' }
    $script:controls.ServiceSettingsForm.IsEnabled = $idle
    $script:controls.ReloadServiceSettingsButton.IsEnabled = $idle
    $script:controls.ReloadServiceSettingsButton.Content = 'Перечитать настройки'
    $script:controls.SaveServiceSettingsButton.IsEnabled = $false
    $settings = $script:serviceSettings
    if ($null -eq $settings) { return }
    $draft = Get-ServiceSettingsDraft
    $youtubeChanged = $settings.Engine -eq 'Zapret2' -and $draft.YoutubeWsMode -ne $settings.YoutubeWsMode
    $script:serviceSettingsDirty = $youtubeChanged -or $draft.GameMode -ne $settings.GameMode -or $draft.IpSetMode -ne $settings.IpSetMode -or
        $draft.TcpPorts -ne $settings.TcpPorts -or $draft.UdpPorts -ne $settings.UdpPorts -or $draft.AutoUpdateCheck -ne $settings.AutoUpdateCheck
    if ($script:serviceSettingsDirty) { $script:controls.ReloadServiceSettingsButton.Content = 'Сбросить изменения' }
    if (-not $draft.TcpPorts -or -not $draft.UdpPorts) {
        $protocol = if (-not $draft.TcpPorts) { 'TCP' } else { 'UDP' }
        $script:controls.ServiceSettingsHint.Text = "Проверьте порты ${protocol}. Допустимы числа от 1 до 65535 и диапазоны от меньшего к большему."
        return
    }
    $script:controls.ServiceSettingsHint.Text = if ($script:serviceSettingsDirty -and
        (Get-PropertyValue $script:state 'Running') -and ($youtubeChanged -or $draft.GameMode -ne $settings.GameMode -or
        $draft.IpSetMode -ne $settings.IpSetMode -or $draft.TcpPorts -ne $settings.TcpPorts -or $draft.UdpPorts -ne $settings.UdpPorts)) {
        'При применении фильтров менеджер перезапустит работающую службу Zapret.'
    } else { '' }
    $script:controls.SaveServiceSettingsButton.IsEnabled = $idle -and $script:serviceSettingsDirty -and
        (Get-PropertyValue $script:state 'ServiceStatus') -notin 'StopPending','StartPending'
}

function Show-ZapretInstallation {
    Show-Page Updates
    $release = $script:releases['Zapret2']
    if (-not $release -or (Get-PropertyValue $release 'Error')) {
        Start-ManagerAction -Action CheckUpdates
    }
}

function Show-VpnNotice {
    if (-not $script:window.IsVisible) { return }
    try {
        if ($null -eq $script:trayNotice) {
            Add-Type -AssemblyName System.Windows.Forms, System.Drawing
            $script:trayNotice = [Windows.Forms.NotifyIcon]::new()
            $script:trayNotice.Icon = [Drawing.SystemIcons]::Information
            $script:trayNotice.Text = 'Zapret Manager'
            $script:trayNotice.BalloonTipIcon = [Windows.Forms.ToolTipIcon]::Info
            $script:trayNotice.Add_BalloonTipClicked({
                $script:window.WindowState = 'Normal'
                $null = $script:window.Activate()
                Show-Page Home
                $script:trayNotice.Visible = $false
            })
            $script:trayNotice.Add_BalloonTipClosed({ $script:trayNotice.Visible = $false })
        }
        $script:trayNotice.BalloonTipTitle = 'Запущен VPN'
        $script:trayNotice.BalloonTipText = $script:controls.VpnBannerText.Text
        $script:trayNotice.Visible = $true
        $script:trayNotice.ShowBalloonTip(7000)
    } catch {
        # The in-app banner remains visible if the Windows notification area is unavailable.
    }
}

function Update-VpnStatus {
    $script:testVpnStateKnown = $false
    Update-ManagedVpnStatus
    try {
        $managedRunning = [bool](Get-PropertyValue $script:managedVpn 'Running')
        $managedInterface = [string](Get-PropertyValue $script:managedVpn 'InterfaceName')
        $vpn = if ($managedRunning -and $managedInterface) { Get-ZapretVpnState -ExcludeInterfaceName $managedInterface } else { Get-ZapretVpnState }
        $externalConnected = [bool](Get-PropertyValue $vpn 'Connected')
        $name = [string](Get-PropertyValue $vpn 'Name')
        $connected = $externalConnected -or $managedRunning
        $script:vpnConnected = $connected
        $script:testVpnStateKnown = $true
        $script:controls.VpnBadge.Text = if ($externalConnected -and $name) { "VPN · $name" }
            elseif ($managedRunning) { 'VPN · Zapret Manager' }
            elseif ($externalConnected) { 'VPN подключён' } else { 'VPN не обнаружен' }
        $script:controls.VpnBadge.ToolTip = $script:controls.VpnBadge.Text
        $script:controls.ExternalVpnDetails.Visibility = if ($externalConnected) { 'Visible' } else { 'Collapsed' }
        $script:controls.ExternalVpnDetails.Text = if ($name) { "Другой VPN: $name" } else { 'Обнаружен другой VPN.' }
        if ($connected -and (Test-StrategyTestOperation $script:run)) { Request-StopStrategyTest -ForVpn }
        $zapretRunning = Get-PropertyValue (Get-PropertyValue $script:components 'Zapret') 'Running'
        $tgRunning = Get-PropertyValue (Get-PropertyValue $script:components 'TgWsProxy') 'Running'
        $conflict = $connected -and ($zapretRunning -or $tgRunning)
        $script:controls.VpnBanner.Visibility = if ($conflict) { 'Visible' } else { 'Collapsed' }
        if ($conflict) {
            $script:controls.StopBothButton.Content = if ($zapretRunning -and $tgRunning) { 'Остановить оба' }
                elseif ($tgRunning) { 'Остановить TgWs Proxy' } else { 'Остановить Zapret' }
            $affected = if ($zapretRunning -and $tgRunning) { 'Zapret и TgWs Proxy могут' }
                elseif ($tgRunning) { 'TgWs Proxy может' } else { 'Zapret может' }
            $script:controls.VpnBannerText.Text = "При активном VPN $affected работать нестабильно."
            if (-not $script:vpnWarningActive) { Show-VpnNotice }
        }
        $script:vpnWarningActive = $conflict
    } catch {
        $script:controls.VpnBanner.Visibility = 'Collapsed'
        $script:controls.VpnBadge.Text = 'Состояние VPN недоступно'
        $script:controls.VpnBadge.ToolTip = $_.Exception.GetBaseException().Message
        $script:controls.ExternalVpnDetails.Visibility = 'Collapsed'
    }
}

function Test-StrategyTestOperation {
    param($Operation)

    (Get-PropertyValue $Operation 'Action') -in @('TestActive', 'TestAll', 'Autotune') -and
        [bool](Get-PropertyValue $Operation 'CancelPath')
}

function Request-StopStrategyTest {
    param([switch]$ForVpn)

    $operation = $script:run
    if (-not (Test-StrategyTestOperation $operation)) { return }
    $path = [string]$operation.CancelPath
    if ([IO.File]::Exists($path)) { return }
    try {
        [void][IO.Directory]::CreateDirectory((Split-Path -Parent $path))
        [IO.File]::Open($path, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::Read).Dispose()
        if ($ForVpn) {
            $script:controls.TestsConnectionHint.Text = 'Во время теста подключился VPN. Отключите его перед новым тестом.'
            Set-UiStatus 'Обнаружен VPN. Останавливаю тест. Отключите VPN перед повторной проверкой.'
        } else {
            Set-UiStatus 'Останавливаю тест и восстанавливаю исходное состояние…'
        }
    } catch {
        if (-not [IO.File]::Exists($path)) {
            Set-UiStatus "Не удалось запросить остановку теста. $($_.Exception.GetBaseException().Message)" -Failure
        }
    }
    Set-DashboardButtons
}

function Confirm-StrategyTestConnection {
    Update-VpnStatus
    if ($script:testVpnStateKnown -and -not $script:vpnConnected) { return $true }
    $message = if ($script:vpnConnected) {
        'Отключите VPN и запустите проверку снова. Тест должен измерить соединение через физический адаптер.'
    } else {
        'Состояние VPN сейчас недоступно. Убедитесь, что VPN выключен, и попробуйте снова.'
    }
    $null = [Windows.MessageBox]::Show($script:window, $message, 'Проверка стратегий',
        [Windows.MessageBoxButton]::OK, [Windows.MessageBoxImage]::Warning)
    return $false
}

function Select-StrategyTests {
    param([string[]]$Profiles)

    [xml]$layout = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Стратегии для проверки" Width="470" Height="462" ResizeMode="NoResize"
        WindowStartupLocation="CenterOwner" ShowInTaskbar="False" Background="#F8FAFE"
        FontFamily="Segoe UI" Foreground="#182B4D" FontSize="13">
    <Grid Margin="18">
        <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="*"/>
            <RowDefinition Height="Auto"/>
        </Grid.RowDefinitions>
        <StackPanel>
            <TextBlock Text="Выберите стратегии" FontSize="18" FontWeight="SemiBold"/>
            <StackPanel Orientation="Horizontal" Margin="0,12,0,12">
                <Button x:Name="SelectAll" Content="Выбрать все" MinWidth="104" Padding="9,4" Margin="0,0,8,0"/>
                <Button x:Name="ClearSelection" Content="Снять выбор" MinWidth="104" Padding="9,4"/>
            </StackPanel>
        </StackPanel>
        <Border x:Name="StrategyPanel" Grid.Row="1" Background="White" BorderBrush="#E1E8F3" BorderThickness="1" CornerRadius="5">
            <ScrollViewer VerticalScrollBarVisibility="Auto">
                <StackPanel x:Name="StrategyOptions" Margin="10,4"/>
            </ScrollViewer>
        </Border>
        <StackPanel Grid.Row="2" Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,14,0,0">
            <Button Content="Отмена" IsCancel="True" MinWidth="84" Padding="9,4" Margin="0,0,8,0"/>
            <Button x:Name="ConfirmSelection" Content="Начать тест" IsDefault="True" MinWidth="104" Padding="9,4"/>
        </StackPanel>
    </Grid>
</Window>
'@
    $reader = [Xml.XmlNodeReader]::new($layout)
    try { $dialog = [Windows.Markup.XamlReader]::Load($reader) }
    finally { $reader.Dispose() }
    $dialog.Owner = $script:window
    Set-ManagerDialogTheme $dialog
    $options = $dialog.FindName('StrategyOptions')
    $confirm = $dialog.FindName('ConfirmSelection')
    $selectionChanged = {
        $confirm.IsEnabled = [bool]($options.Children | Where-Object IsChecked -eq $true | Select-Object -First 1)
    }.GetNewClosure()
    foreach ($profile in $Profiles) {
        $check = [Windows.Controls.CheckBox]::new()
        $check.Tag = $profile
        $check.Content = Get-ProfileDisplayName $profile
        $check.ToolTip = $profile
        $check.Padding = [Windows.Thickness]::new(4)
        $check.IsChecked = -not $script:testExcludedProfiles.ContainsKey($profile)
        $check.Add_Checked($selectionChanged)
        $check.Add_Unchecked($selectionChanged)
        [void]$options.Children.Add($check)
    }
    & $selectionChanged
    $dialog.FindName('SelectAll').Add_Click({
        foreach ($check in $options.Children) { $check.IsChecked = $true }
    }.GetNewClosure())
    $dialog.FindName('ClearSelection').Add_Click({
        foreach ($check in $options.Children) { $check.IsChecked = $false }
    }.GetNewClosure())
    $confirm.Add_Click({ param($sender) [Windows.Window]::GetWindow($sender).DialogResult = $true })
    if ($dialog.ShowDialog() -ne $true) { return }

    $script:testExcludedProfiles = @{}
    foreach ($check in $options.Children) {
        if ($check.IsChecked -eq $true) { [string]$check.Tag }
        else { $script:testExcludedProfiles[[string]$check.Tag] = $true }
    }
}

function Test-ReleaseAvailable {
    param([string]$Product)

    $release = $script:releases[$Product]
    if (-not (Get-PropertyValue $release 'InstallSupported')) { return $false }
    $component = Get-PropertyValue (Get-PropertyValue $script:components 'Packages') $Product
    if (-not (Get-PropertyValue $component 'Installed')) { return $true }
    $installed = ([string](Get-PropertyValue $component 'Version')).TrimStart([char[]]'vV')
    $available = ([string](Get-PropertyValue $release 'Version')).TrimStart([char[]]'vV')
    $localVersion = $null
    $remoteVersion = $null
    if ([version]::TryParse($installed, [ref]$localVersion) -and [version]::TryParse($available, [ref]$remoteVersion)) {
        return $remoteVersion -gt $localVersion
    }
    $installed -ne $available -and (Get-PropertyValue $release 'UpdateAvailable') -eq $true
}

function Update-ReleasesDisplay {
    foreach ($product in @('Zapret2', 'TgWsProxy')) {
        $prefix = if ($product -eq 'Zapret2') { 'Zapret2' } else { 'Tg' }
        $component = Get-PropertyValue (Get-PropertyValue $script:components 'Packages') $product
        $version = [string](Get-PropertyValue $component 'Version')
        $isInstalled = Get-PropertyValue $component 'Installed'
        $script:controls[($prefix + 'InstalledText')].Text = if ($isInstalled -and $version) { "Установленная версия $version" }
            elseif ($isInstalled) { 'Установлен. Версия неизвестна.' } else { 'Не установлен' }
        $script:controls[('Install' + $prefix + 'Button')].Content = if ($isInstalled) { 'Обновить' } else { 'Установить' }
        $release = $script:releases[$product]
        $releaseError = [string](Get-PropertyValue $release 'Error')
        $releaseNote = [string](Get-PropertyValue $release 'Note')
        $releaseVersion = [string](Get-PropertyValue $release 'Version')
        $isBundled = Get-PropertyValue $release 'Bundled'
        $matchesInstalled = $isInstalled -and $version -and $releaseVersion -and
            $version.TrimStart([char[]]'vV') -eq $releaseVersion.TrimStart([char[]]'vV')
        $display = if ($releaseError) { "Не удалось проверить релиз. $releaseError" }
            elseif ($isBundled -and $matchesInstalled) { "Встроенная версия $releaseVersion уже установлена." }
            elseif ($isBundled) { "Версия $releaseVersion доступна во встроенном архиве." }
            elseif ($matchesInstalled) { "Версия $releaseVersion актуальна." }
            elseif ($releaseVersion -and $releaseNote) { "На GitHub доступна версия $releaseVersion. $releaseNote" }
            elseif ($releaseVersion) { "На GitHub доступна версия $releaseVersion." }
            elseif ($releaseNote) { $releaseNote }
            else { 'Релизы ещё не проверялись.' }
        if ($product -eq 'Zapret2' -and $isInstalled -and ($matchesInstalled -or $isBundled)) {
            $display = if ($matchesInstalled -and (Get-PropertyValue $release 'OnlineChecked')) { 'Установлен последний релиз Flowseal.' }
                else { 'Нажмите «Обновить», чтобы проверить релиз и файлы.' }
        }
        $script:controls[($prefix + 'LatestText')].Text = $display
        $url = Get-OfficialReleaseLink $product
        $script:controls[($prefix + 'LatestText')].ToolTip = $url
        $script:controls[($prefix + 'ReleaseButton')].Visibility = if ($url) { 'Visible' } else { 'Collapsed' }
        $script:controls[($prefix + 'ReleaseButton')].ToolTip = $url
    }
}

function Get-OfficialReleaseLink {
    param([ValidateSet('Zapret2', 'TgWsProxy')][string]$Product)

    $address = [string](Get-PropertyValue $script:releases[$Product] 'Url')
    $repository = if ($Product -eq 'Zapret2') { 'zapret-discord-youtube' } else { 'tg-ws-proxy' }
    $path = "/Flowseal/$repository/releases"
    if (-not $address) { return "https://github.com$path" }
    if (-not [Uri]::IsWellFormedUriString($address, [UriKind]::Absolute)) { return }
    $uri = [Uri]$address
    if ($uri.Scheme -eq 'https' -and
        $uri.DnsSafeHost -eq 'github.com' -and $uri.IsDefaultPort -and -not $uri.UserInfo -and
        ($uri.AbsolutePath -eq $path -or $uri.AbsolutePath.StartsWith($path + '/', [StringComparison]::OrdinalIgnoreCase))) {
        $uri.AbsoluteUri
    }
}

function Open-OfficialRelease {
    param([string]$Product)

    $address = Get-OfficialReleaseLink $Product
    if (-not $address) { return }
    try { Start-Process -FilePath $address -ErrorAction Stop } catch {
        Set-UiStatus 'Не удалось открыть страницу релиза.' -Failure
    }
}

function Open-ThirdPartyNotices {
    try {
        $path = Get-ZapretThirdPartyNotices
        if (-not $path) { throw 'Third-party notices unavailable.' }
        $notepad = Join-Path ([Environment]::SystemDirectory) 'notepad.exe'
        Start-Process -FilePath $notepad -ArgumentList ('"{0}"' -f $path) -ErrorAction Stop
    } catch {
        Set-UiStatus 'Не удалось открыть файл лицензий.' -Failure
    }
}

function Update-AppUpdateControls {
    $installing = $null -ne $script:appUpdateInstallTask
    $checking = $null -ne $script:appUpdateRun
    $canInstall = $null -ne $UpdateController -and $null -ne $script:appUpdate
    $componentAction = (Get-PropertyValue $script:run 'Action') -in @(
        'CheckUpdates', 'InstallZapret2', 'UpdateZapret2', 'InstallTgWsProxy', 'AutoUpdateZapret2', 'AutoUpdateTgWsProxy')
    $script:controls.CheckAppUpdateButton.IsEnabled = -not ($checking -or $installing -or $script:manualAppInstallPending)
    $script:controls.InstallAppUpdateButton.Visibility = if ($canInstall) { 'Visible' } else { 'Collapsed' }
    $script:controls.InstallAppUpdateButton.IsEnabled = $canInstall -and
        ($null -eq $script:run -or $componentAction) -and -not ($checking -or $installing -or $script:manualAppInstallPending)
    $script:controls.InstallAppUpdateButton.Content = if ($script:manualAppInstallPending) { 'В очереди' }
        elseif ($componentAction) { 'Обновить после компонентов' } else { 'Обновить и перезапустить' }
    foreach ($control in $script:autoUpdateControls.Values) {
        $control.IsEnabled = $null -ne $UpdateController -and -not $installing
    }
}

function Initialize-AutomaticUpdatePreferences {
    if ($null -eq $UpdateController) { return }
    foreach ($product in $script:autoUpdateControls.Keys) {
        try {
            $script:autoUpdateControls[$product].IsChecked = if ($product -eq 'Manager') {
                $UpdateController.GetAutoInstallEnabled()
            } else {
                $UpdateController.GetComponentAutoInstallEnabled($product)
            }
        } catch {
            $script:autoUpdateControls[$product].IsChecked = $false
        }
    }
}

function Set-AutomaticUpdatePreference {
    param([string]$Product)

    if ($null -eq $UpdateController) { return }
    $control = $script:autoUpdateControls[$Product]
    $enabled = $control.IsChecked -eq $true
    try {
        if ($Product -eq 'Manager') { $null = $UpdateController.SetAutoInstallEnabled($enabled) }
        else { $null = $UpdateController.SetComponentAutoInstallEnabled($Product, $enabled) }
    } catch {
        $control.IsChecked = -not $enabled
        Set-UiStatus 'Не удалось сохранить настройку автоматического обновления.' -Failure
    }
}

function Show-AppUpdate {
    param($Summary, [switch]$Startup)

    $release = Get-PropertyValue $Summary 'AppUpdate'
    $script:appUpdate = $null
    $script:controls.AppUpdateDigest.Visibility = 'Collapsed'
    $script:controls.AppUpdateDigest.Clear()
    $script:controls.AppReleaseButton.Content = 'Релизы GitHub'
    $script:controls.AppUpdateNotice.Visibility = 'Collapsed'
    $version = [string](Get-PropertyValue $release 'Version')
    $digest = [string](Get-PropertyValue $release 'Sha256')
    if ((Get-PropertyValue $Summary 'Success') -eq $true -and $version -match '^\d+\.\d+\.\d+$' -and
        $digest -match '^[a-fA-F0-9]{64}$') {
        $script:controls.AppUpdateStatus.Text = if (Get-PropertyValue $release 'Available') {
            $script:appUpdate = $release
            $script:controls.AppReleaseButton.Content = 'Открыть релиз'
            $script:controls.AppUpdateDigest.Text = "SHA-256 ZapretManager.exe $digest"
            $script:controls.AppUpdateDigest.Visibility = 'Visible'
            $script:controls.AppUpdateNotice.Content = "Доступна версия $version"
            $script:controls.AppUpdateNotice.Visibility = 'Visible'
            if ($null -ne $UpdateController) { "Доступна версия $version для Windows." }
            else { "Доступна версия $version для Windows. Откройте страницу релиза, чтобы скачать EXE." }
        } else { "Новой версии для Windows нет. Последний релиз $version." }
    } else {
        $detail = [string](Get-PropertyValue $Summary 'Error')
        $script:controls.AppUpdateStatus.Text = "Не удалось проверить обновление. $detail".Trim()
    }
    if ($Startup) {
        $script:startupAppInstallPending = $null -ne $script:appUpdate -and $null -ne $UpdateController -and
            -not $SkipAutomaticManagerUpdate -and $script:autoUpdateControls.Manager.IsChecked -eq $true
    }
    Update-AppUpdateControls
}

function Request-AppUpdateInstall {
    if (-not $script:controls.InstallAppUpdateButton.IsEnabled) { return }
    $script:manualAppInstallPending = $true
    $script:controls.AppUpdateStatus.Text = 'Менеджер обновится и перезапустится после завершения обновлений компонентов.'
    Update-AppUpdateControls
    Invoke-PendingAutomaticUpdates
}

function Start-AppUpdateInstall {
    if ($null -eq $UpdateController -or $null -eq $script:appUpdate -or $null -ne $script:run -or
        $null -ne $script:appUpdateRun -or $null -ne $script:appUpdateInstallTask) { return }

    $release = $script:appUpdate
    try {
        $script:appUpdateInstallTask = $UpdateController.Prepare(
            [string]$release.Version, [string]$release.Sha256, [long]$release.Size)
        $message = "Загружаю Zapret Manager $($release.Version). Приложение перезапустится после проверки."
        $script:controls.AppUpdateStatus.Text = $message
        Set-UiStatus $message
    } catch {
        $message = "Не удалось начать обновление. $($_.Exception.GetBaseException().Message)"
        $script:controls.AppUpdateStatus.Text = $message
        Set-UiStatus $message -Failure
    }
    Set-DashboardButtons
}

function Receive-AppUpdateInstall {
    $task = $script:appUpdateInstallTask
    if ($null -eq $task -or $null -ne $script:run) { return }
    if (-not $task.IsCompleted) {
        $downloaded = Get-PropertyValue $UpdateController 'DownloadedBytes'
        $total = [long](Get-PropertyValue $script:appUpdate 'Size')
        if ($null -ne $downloaded -and $total -gt 0) {
            $bytes = [Math]::Min($total, [Math]::Max([long]0, [long]$downloaded))
            $message = if ($bytes -eq $total) { "Проверяю загруженный файл Zapret Manager $($script:appUpdate.Version)…" }
                else { 'Скачано {0:0.#} из {1:0.#} МБ' -f ($bytes / 1MB), ($total / 1MB) }
            if ($script:controls.AppUpdateStatus.Text -cne $message) { $script:controls.AppUpdateStatus.Text = $message }
        }
        return
    }

    $prepared = $null
    $applying = $false
    try {
        $prepared = $task.GetAwaiter().GetResult()
        $null = $UpdateController.Apply($prepared)
        $applying = $true
    } catch {
        $message = "Не удалось установить обновление. $($_.Exception.GetBaseException().Message)"
        if ($null -ne $prepared) {
            try { $null = $UpdateController.Discard($prepared) } catch {}
        }
        $script:controls.AppUpdateStatus.Text = $message
        Set-UiStatus $message -Failure
    } finally {
        $script:appUpdateInstallTask = $null
    }
    if ($applying) { $script:window.Close() }
    else { Set-DashboardButtons }
}

function Test-AutomaticComponentUpdate {
    param([string]$Product)

    $null -ne $UpdateController -and ($Product -ne 'Zapret2' -or ($null -ne $AdminSession -and $AdminSession.IsConnected)) -and
        $script:autoUpdateControls[$Product].IsChecked -eq $true
}

function Get-AutomaticComponentUpdateTag {
    param([string]$Product)

    if (-not (Test-AutomaticComponentUpdate $Product) -or -not (Test-ReleaseAvailable $Product)) { return }
    $component = Get-PropertyValue (Get-PropertyValue $script:components 'Packages') $Product
    $release = $script:releases[$Product]
    $tag = [string](Get-PropertyValue $release 'Tag')
    if ((Get-PropertyValue $component 'Installed') -eq $true -and
        (Get-PropertyValue $release 'OnlineChecked') -eq $true -and
        (Get-PropertyValue $release 'AutoUpdateSupported') -eq $true -and
        $tag -cmatch '\Av?\d{1,9}\.\d{1,9}\.\d{1,9}\z') { $tag }
}

function Invoke-PendingAutomaticUpdates {
    if ($null -eq $UpdateController -or $null -ne $script:run -or
        $null -ne $script:appUpdateRun -or $null -ne $script:appUpdateInstallTask) { return }

    if ($script:startupComponentCheckPending) {
        $script:startupComponentCheckPending = $false
        if ((Test-AutomaticComponentUpdate 'Zapret2') -or (Test-AutomaticComponentUpdate 'TgWsProxy')) {
            Start-ManagerAction -Action CheckUpdates -AutomaticStartupCheck
            return
        }
    }
    foreach ($product in @('Zapret2', 'TgWsProxy')) {
        if (-not $script:pendingComponentUpdates.ContainsKey($product)) { continue }
        $tag = $script:pendingComponentUpdates[$product]
        $script:pendingComponentUpdates.Remove($product)
        if ((Get-AutomaticComponentUpdateTag $product) -ceq $tag) {
            Start-ManagerAction -Action ('AutoUpdate' + $product) -Tag $tag
            return
        }
    }
    # Applying the manager update closes this process, including its in-memory component queue.
    if ($script:manualAppInstallPending -or $script:startupAppInstallPending) {
        $install = $script:manualAppInstallPending -or $script:autoUpdateControls.Manager.IsChecked -eq $true
        $script:manualAppInstallPending = $false
        $script:startupAppInstallPending = $false
        if ($install) { Start-AppUpdateInstall }
    }
}

function Open-AppRelease {
    $address = 'https://github.com/rubotadatel/zapret-manager/releases'
    $tag = [string](Get-PropertyValue $script:appUpdate 'Tag')
    if ($tag -cmatch '^v\d+\.\d+\.\d+$') { $address += "/tag/$tag" }
    try { Start-Process -FilePath $address -ErrorAction Stop }
    catch { Set-UiStatus 'Не удалось открыть страницу релизов Zapret Manager.' -Failure }
}

function Set-ZapretLockState {
    param([bool]$Running)

    $button = $script:controls.ZapretToggleButton
    $previous = $button.Tag
    if ($previous -eq $Running) { return }
    $button.Tag = $Running
    if ($null -eq $previous) { return }

    $animation = $button.Resources['ZapretShackleBreak']
    if (-not $Running) {
        $animation.Remove($script:window)
    } elseif ($button.IsVisible -and $script:window.WindowState -ne [Windows.WindowState]::Minimized -and
        [Windows.SystemParameters]::ClientAreaAnimation) {
        $animation.Begin($script:window, $true)
    }
}

function Update-ManagerStatus {
    $script:state = Get-ZapretState
    $script:components = Get-ZapretManagerHomeState
    $zapret = $script:components.Zapret
    $tg = $script:components.TgWsProxy
    $serviceStatus = Get-PropertyValue $script:state 'ServiceStatus'
    $transition = $serviceStatus -in 'StopPending','StartPending'
    $script:controls.ServiceText.Text = if ($serviceStatus -eq 'StopPending') { 'Windows останавливает службу…' }
        elseif ($serviceStatus -eq 'StartPending') { 'Windows запускает службу…' }
        elseif ($zapret.Running -and (Get-PropertyValue $zapret 'Registered')) { 'Служба запущена' }
        elseif ($zapret.Running) { 'Работает' }
        elseif (-not $zapret.Installed) { 'Не установлен' }
        elseif ((Get-PropertyValue $script:state 'ServiceStatus') -eq 'Unknown') { 'Состояние службы недоступно' }
        else { 'Служба остановлена' }
    $script:controls.ServiceDot.Fill = if ($transition) { '#FFCD75' } elseif ($zapret.Running) { '#82F0C8' } else { '#BAC9DC' }
    Set-ZapretLockState $zapret.Running
    $script:controls.HomeEngineTitle.Text = if ((Get-PropertyValue $script:state 'Engine') -eq 'Zapret2') { 'Zapret 2' } else { 'Zapret' }
    $currentProfile = [string]$script:state.ActiveProfile
    $script:controls.CurrentProfile.Text = if ($currentProfile) { "Профиль $(Get-ProfileDisplayName $currentProfile)" }
        elseif ($zapret.Installed) { 'Профиль не определён' }
        else { 'Установите официальный релиз Flowseal из приложения.' }
    $script:controls.CurrentProfile.ToolTip = $currentProfile
    $script:controls.ZapretToggleLabel.Text = if ($serviceStatus -eq 'StopPending') { 'Остановка…' }
        elseif ($serviceStatus -eq 'StartPending') { 'Запуск…' }
        elseif ($zapret.Running) { 'Остановить' }
        elseif ($zapret.Installed) { 'Запустить' } else { 'Установить zapret' }
    $script:controls.TgStatusText.Text = if ($tg.Running) { 'Прокси запущен' }
        elseif ($tg.Installed) { 'Прокси остановлен' } else { 'Не установлен' }
    $script:controls.TgDot.Fill = if ($tg.Running) { '#118364' } else { '#8496AA' }
    if ($script:controls.TgToggleButton.Tag -ne [bool]$tg.Running) {
        $script:controls.TgToggleButton.Tag = [bool]$tg.Running
    }
    $script:controls.TgStatusText.ToolTip = [string](Get-PropertyValue $tg 'Version')
    $script:controls.TgToggleButton.Content = if ($tg.Running) { 'Остановить' }
        elseif ($tg.Installed) { 'Запустить' } else { 'К установке' }
    Update-ReleasesDisplay
    Set-DashboardButtons
}

function Show-SelectedProfile {
    $selected = $script:controls.ProfilesGrid.SelectedItem
    if ($selected -is [Data.DataRowView]) {
        $name = [string]$selected.Row['BatchName']
        $script:controls.SelectedTitle.Text = [string]$selected.Row['DisplayName']
        $detail = $script:detail[$name]
        $script:controls.SelectedDetails.Text = if ($detail) { $detail } else { 'Этот профиль ещё не проверялся.' }
    } else {
        $script:controls.SelectedTitle.Text = 'Выберите профиль'
        $script:controls.SelectedDetails.Text = 'Подробности проверки появятся здесь.'
    }
    Set-DashboardButtons
}

function Get-SelectedDnsProvider {
    foreach ($id in @('Google', 'Cloudflare', 'Yandex', 'Automatic')) {
        if ($script:controls["Dns$id"].IsChecked) { return $id }
    }
}

function Test-DnsChange {
    $adapter = $script:controls.DnsAdapterPicker.SelectedItem
    $provider = Get-SelectedDnsProvider
    $null -ne $adapter -and $provider -and $provider -ne (Get-PropertyValue $adapter 'Provider')
}

function Show-DnsAdapter {
    $adapter = $script:controls.DnsAdapterPicker.SelectedItem
    if ($null -eq $adapter) {
        $script:controls.DnsCurrentText.Text = 'Нет доступного физического адаптера.'
    } else {
        $addresses = @($adapter.Addresses | Where-Object { $_ }) -join ' · '
        $mode = switch ($adapter.Mode) {
            'Automatic' { 'Автоматически' }
            'Manual' { 'Вручную' }
            default { 'Режим не определён' }
        }
        $script:controls.DnsCurrentText.Text = if ($addresses) { "$mode · $addresses" }
            else { "$mode · DNS IPv4 не назначен" }
    }
    $provider = Get-PropertyValue $adapter 'Provider'
    foreach ($id in @('Google', 'Cloudflare', 'Yandex', 'Automatic')) {
        $script:controls["Dns$id"].IsChecked = $provider -eq $id
    }
    Set-DashboardButtons
}

function Update-DnsPage {
    $script:updatingDns = $true
    try {
        $oldIndex = $script:controls.DnsAdapterPicker.SelectedValue
        $script:dnsState = Get-ZapretDnsState
        $adapters = @($script:dnsState.Adapters | Where-Object { $_ })
        $script:controls.DnsAdapterPicker.ItemsSource = $adapters
        foreach ($provider in @($script:dnsState.Providers | Where-Object { $_ })) {
            if ($provider.Id -in @('Google', 'Cloudflare', 'Yandex')) {
                $label = 'Dns' + $provider.Id + 'Addresses'
                $script:controls[$label].Text = @($provider.Addresses) -join ' · '
            }
        }
        if ($adapters.Count -gt 0 -and $oldIndex -in $adapters.InterfaceIndex) {
            $script:controls.DnsAdapterPicker.SelectedValue = $oldIndex
        } elseif ($adapters.Count -gt 0) {
            $defaultAdapter = $adapters | Where-Object { Get-PropertyValue $_ 'IsDefault' } | Select-Object -First 1
            if ($null -eq $defaultAdapter) { $defaultAdapter = $adapters[0] }
            $script:controls.DnsAdapterPicker.SelectedValue = $defaultAdapter.InterfaceIndex
        }
        Show-DnsAdapter
    } catch {
        $script:controls.DnsAdapterPicker.ItemsSource = @()
        $script:controls.DnsCurrentText.Text = 'Не удалось прочитать адреса DNS.'
        Set-UiStatus ($_.Exception.GetBaseException().Message) -Failure
    } finally {
        $script:updatingDns = $false
        Set-DashboardButtons
    }
}

function Confirm-ComponentAction {
    param([ValidateSet('Zapret2', 'TgWsProxy')][string]$Product, [switch]$Remove)

    $name = if ($Product -eq 'Zapret2') { 'Zapret 2' } else { 'TgWs Proxy' }
    if ($Remove) {
        $message = if ($Product -eq 'Zapret2') {
            'Удалить Zapret 2? Менеджер остановит его службу и перенесёт файлы со стратегиями и списками в папку ZapretManager Backups.'
        } else { "Удалить $name с этого компьютера?" }
        $caption = 'Удаление'
        $icon = [Windows.MessageBoxImage]::Warning
    } else {
        if (-not (Test-ReleaseAvailable $Product)) { return }
        $release = $script:releases[$Product]
        $version = [string](Get-PropertyValue $release 'Version')
        $message = if (Get-PropertyValue $release 'Bundled') {
            "Установить $name $version из встроенного архива?"
        } else {
            "Установить $name $version из официального релиза Flowseal?"
        }
        $caption = 'Установка релиза'
        $icon = [Windows.MessageBoxImage]::Question
    }
    $answer = [Windows.MessageBox]::Show($script:window, $message, $caption, [Windows.MessageBoxButton]::YesNo,
        $icon, [Windows.MessageBoxResult]::No)
    if ($answer -ne [Windows.MessageBoxResult]::Yes) { return }
    if ($Remove) { Start-ManagerAction -Action ('Remove' + $Product) }
    else { Start-ManagerAction -Action ('Install' + $Product) -Tag ([string](Get-PropertyValue $script:releases[$Product] 'Tag')) }
}

function Set-ProfileColumnWidths {
    $grid = $script:controls.ProfilesGrid
    $available = $grid.ActualWidth - [Windows.SystemParameters]::VerticalScrollBarWidth - 2
    $minimum = ($grid.Columns | Measure-Object -Property MinWidth -Sum).Sum
    $extra = [Math]::Max(0, $available - $minimum)
    $weights = @(0.32, 0.12, 0.2, 0.12, 0.12, 0.12)
    for ($index = 0; $index -lt $grid.Columns.Count; $index++) {
        $column = $grid.Columns[$index]
        $column.Width = [Windows.Controls.DataGridLength]::new($column.MinWidth + $extra * $weights[$index])
    }
}

function Get-ReportStamp {
    if (-not $script:reportPath) { return '' }
    $file = [IO.FileInfo]::new($script:reportPath)
    if ($file.Exists) { return "$($file.LastWriteTimeUtc.Ticks)|$($file.Length)" }
    ''
}

function Update-Dashboard {
    $selected = $script:controls.ProfilesGrid.SelectedItem
    $selectedName = if ($selected -is [Data.DataRowView]) { [string]$selected.Row['BatchName'] }
    $script:reportStamp = Get-ReportStamp
    $history = @(Get-ZapretReport)
    $script:detail = @{}

    $currentProfile = [string]$script:state.ActiveProfile

    $table = New-Object Data.DataTable
    foreach ($column in @('BatchName', 'DisplayName', 'CurrentMark', 'CheckedLabel', 'CheckedSort', 'CheckedDetails')) {
        $null = $table.Columns.Add($column, [string])
    }
    $null = $table.Columns.Add('LatencyLabel', [string])
    $null = $table.Columns.Add('LatencyMs', [double])
    foreach ($category in @('Discord', 'Images', 'YouTube')) {
        foreach ($attribute in @('Label', 'Background', 'Color', 'Details')) {
            $null = $table.Columns.Add("$category$attribute", [string])
        }
    }

    $profiles = @($script:state.Profiles | Where-Object { $_ } | Sort-Object -Property @{
        Expression = { if ($_ -ieq $currentProfile) { 0 } else { 1 } }
    }, @{
        Expression = { [regex]::Replace($_, '\d+', { param($match) $match.Value.PadLeft(5, '0') }) }
    })

    foreach ($profile in $profiles) {
        $row = $table.NewRow()
        $row['BatchName'] = $profile
        $row['DisplayName'] = Get-ProfileDisplayName $profile
        $row['CurrentMark'] = if ($profile -ieq $currentProfile -and $script:state.Running) { 'ВКЛ.' } else { '' }
        $row['CheckedLabel'] = '—'
        $row['CheckedSort'] = ''
        $row['CheckedDetails'] = 'Нет результатов проверки.'
        $profileResults = @($history | Where-Object { $_.Profile -ieq $profile })

        $requestTimes = @($profileResults |
            Where-Object { $_.Success -eq $true -and (Get-ResultCategory $_.Probe) } |
            ForEach-Object { Get-ProbeElapsedMs $_ } | Sort-Object)
        $row['LatencyLabel'] = '—'
        if ($requestTimes.Count) {
            $middle = [int][Math]::Floor($requestTimes.Count / 2)
            $median = if ($requestTimes.Count % 2 -eq 0) { ([double]$requestTimes[$middle - 1] + $requestTimes[$middle]) / 2 }
                else { $requestTimes[$middle] }
            $row['LatencyMs'] = [double]$median
            $row['LatencyLabel'] = '{0:0.#} мс' -f $median
        }

        $times = foreach ($result in $profileResults) {
            $time = [DateTimeOffset]::MinValue
            if ([DateTimeOffset]::TryParse([string]$result.CheckedAt, [ref]$time)) { $time }
        }
        $latest = $times | Sort-Object -Descending | Select-Object -First 1
        if ($latest) {
            $localTime = $latest.ToLocalTime()
            $row['CheckedLabel'] = $localTime.ToString('dd.MM HH:mm')
            $row['CheckedSort'] = $latest.ToString('o')
            $row['CheckedDetails'] = $localTime.ToString('dd.MM.yyyy HH:mm:ss zzz')
        }

        $descriptions = @(foreach ($category in @('Discord', 'Images', 'YouTube')) {
            $categoryResults = @($profileResults | Where-Object { (Get-ResultCategory $_.Probe) -eq $category })
            $summary = Get-DashboardResult $categoryResults
            $row["$($category)Label"] = $summary.Label
            $row["$($category)Background"] = $summary.Background
            $row["$($category)Color"] = $summary.Color
            $row["$($category)Details"] = $summary.Attempts
            if ($summary.Groups) { "$($script:categories[$category]) — $($summary.Groups)" }
        })
        $controlRows = @($profileResults | Where-Object Probe -eq 'Control')
        if ($controlRows.Count -and -not ($controlRows | Where-Object Success)) {
            $descriptions += 'Контрольные сайты тоже недоступны с этим профилем.'
        }
        $script:detail[$profile] = $descriptions -join [Environment]::NewLine
        $table.Rows.Add($row)
    }

    $script:controls.ProfilesGrid.ItemsSource = $table.DefaultView
    $nextName = if ($selectedName -in $profiles) { $selectedName } else { $currentProfile }
    $next = $table.DefaultView | Where-Object { $_.Row['BatchName'] -ieq $nextName } | Select-Object -First 1
    if ($next) {
        $script:controls.ProfilesGrid.SelectedItem = $next
    } elseif ($profiles.Count -gt 0) {
        $script:controls.ProfilesGrid.SelectedIndex = 0
    }
    Show-SelectedProfile
}

function Start-ManagerAction {
    param(
        [ValidateSet('Switch', 'TestActive', 'TestAll', 'Autotune', 'RepairMedia', 'StartZapret', 'StopZapret',
            'StartTgWsProxy', 'StopTgWsProxy', 'StopBoth', 'CheckUpdates', 'CheckAppUpdate', 'InstallZapret2', 'UpdateZapret2', 'InstallTgWsProxy',
            'AutoUpdateZapret2', 'AutoUpdateTgWsProxy', 'RemoveZapret2', 'RemoveTgWsProxy', 'SetDns',
            'VpnRefresh', 'VpnPing', 'VpnConnect', 'VpnDisconnect', 'SaveZapretList', 'ImportZapretStrategy', 'SetZapretServiceSettings', 'SelectZapretEngine')]
        [string]$Action,
        [string]$Profile,
        [string]$Tag,
        [int]$InterfaceIndex,
        [string]$Provider,
        [string]$VpnProfileId,
        [string]$VpnServerId,
        [switch]$AutomaticStartupCheck,
        [string]$CandidateList,
        [ValidatePattern('\A(?:Video|Discord|Images|Voice)(?:,(?:Video|Discord|Images|Voice)){0,3}\z')]
        [string]$AutotuneTargets = 'Video,Voice',
        [string]$FileName,
        [string]$FileText,
        [string]$ExpectedHash
    )

    if ($null -ne $script:appUpdateInstallTask) { return }
    if ($Action -eq 'VpnPing' -and $script:vpnPingRun) { return }
    if ($Action -in 'VpnRefresh','VpnConnect','VpnDisconnect','TestAll','TestActive','Autotune' -and $script:vpnPingRun) {
        Request-StopVpnPing -Discard:($Action -eq 'VpnRefresh')
    }
    $isAppUpdate = $Action -eq 'CheckAppUpdate'
    if ($isAppUpdate) {
        if ($null -ne $script:appUpdateRun) { return }
    } elseif ($null -ne $script:run) { return }
    $cancelPath = $null
    try {
        $isTestAction = $Action -in $script:testActions
        $requiresAdmin = $Action -in $script:adminActions
        $runId = [Guid]::NewGuid().ToString('N')
        $resultPath = Get-ZapretWorkerResultPath -RunId $runId -Protected:$requiresAdmin
        if ($Action -in 'TestActive', 'TestAll', 'Autotune') { $cancelPath = Get-ZapretTestCancellationPath -ResultPath $resultPath }
        $useAdminSession = $requiresAdmin -and $portableExecutable
        $usesTextRequest = $Action -in 'SaveZapretList', 'ImportZapretStrategy', 'SetZapretServiceSettings'
        if ($useAdminSession -and ($null -eq $AdminSession -or -not $AdminSession.IsConnected)) {
            throw 'Для этого действия нажмите «Запросить права» и подтвердите запрос Windows.'
        }
        if ($Profile -and $Profile -match '["\r\n]') { throw 'Недопустимое имя профиля.' }
        if ($Tag -and $Tag -notmatch '^[A-Za-z0-9][A-Za-z0-9._+-]{0,79}$') { throw 'Недопустимое имя релиза.' }
        if ($Action -eq 'SelectZapretEngine' -and $Provider -cnotin 'Zapret1', 'Zapret2') { throw 'Выберите движок Zapret.' }
        if ($Action -eq 'SetDns') {
            if ($InterfaceIndex -le 0 -or $Provider -notin @('Google', 'Cloudflare', 'Yandex', 'Automatic')) {
                throw 'Выберите сетевой адаптер и DNS.'
            }
        }
        if ($Action -in @('VpnRefresh', 'VpnPing', 'VpnConnect')) {
            if ($VpnProfileId -notmatch '^[a-fA-F0-9]{32}$') { throw 'Выберите VPN-профиль.' }
            if ($VpnServerId -and $VpnServerId -notmatch '^[a-fA-F0-9]{64}$') { throw 'Выберите сервер VPN.' }
        }
        $progressMessage = if ($Action -eq 'Switch') { "Включаю профиль $(Get-ProfileDisplayName $Profile)…" }
            else { $script:operationMessages[$Action] }
        if ($isAppUpdate) {
            $script:controls.AppUpdateStatus.Text = $progressMessage
        } else {
            Set-UiStatus $progressMessage
        }
        $process = $null
        $adminTask = $null
        if ($Action -eq 'Autotune') {
            [void][IO.Directory]::CreateDirectory((Split-Path -Parent $cancelPath))
            [IO.File]::WriteAllText("$cancelPath.alive", '')
        }
        if ($useAdminSession) {
            $adminTask = if ($usesTextRequest) {
                $AdminSession.BeginTextAction($Action, $runId, $FileName, $ExpectedHash, $FileText)
            } elseif ($Action -eq 'Autotune') {
                $AdminSession.BeginTextAction($Action, $runId, '', '', $AutotuneTargets)
            } elseif ($Action -eq 'TestAll' -and $CandidateList) {
                $AdminSession.BeginTextAction($Action, $runId, '', '', $CandidateList)
            } else {
                $AdminSession.Begin($Action, $runId, $Profile, $Tag, $InterfaceIndex, $Provider, $VpnProfileId, $VpnServerId)
            }
        } else {
            if ($usesTextRequest) { throw 'Для сохранения изменений откройте ZapretManager.exe и подтвердите запрос Windows.' }
            if ($portableExecutable) {
                if (-not [IO.Path]::IsPathRooted($portableExecutable) -or -not [IO.File]::Exists($portableExecutable)) {
                    throw 'Повторно запустите приложение из текущего файла Zapret Manager.exe.'
                }
                $program = $portableExecutable
                $workerKind = if ($isTestAction) { 'action' } else { 'operations' }
                $arguments = "--worker $workerKind -Action $Action -ResultPath ""$resultPath"""
            } else {
                $program = $powershellPath
                $workerPath = if ($isTestAction) { $testWorkerPath } else { $operationsPath }
                $arguments = "-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File ""$workerPath"" -Action $Action -ResultPath ""$resultPath"""
            }
            if ($requiresAdmin) {
                $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
                try { $arguments += " -ResultReaderSid $($identity.User.Value)" }
                finally { $identity.Dispose() }
            }
            if ($Profile) { $arguments += " -Profile ""$Profile""" }
            if ($Action -eq 'Autotune') { $arguments += " -AutotuneTargets $AutotuneTargets" }
            if ($Action -eq 'TestAll' -and $CandidateList) {
                if ($CandidateList.Length -gt 16000 -or $CandidateList -match '["\r\n]') { throw 'Недопустимый список стратегий.' }
                $arguments += " -CandidateList ""$CandidateList"""
            }
            if ($Tag) { $arguments += " -Tag ""$Tag""" }
            if ($Action -eq 'SelectZapretEngine') { $arguments += " -Engine $Provider" }
            if ($isAppUpdate) { $arguments += " -AppVersion $script:currentAppVersion" }
            if ($Action -eq 'SetDns') { $arguments += " -InterfaceIndex $InterfaceIndex -Provider $Provider" }
            if ($Action -in @('VpnRefresh', 'VpnPing', 'VpnConnect')) {
                $arguments += " -VpnProfileId $VpnProfileId"
                if ($VpnServerId) { $arguments += " -VpnServerId $VpnServerId" }
            }
            if ($portableExecutable -or $requiresAdmin) {
                $startInfo = @{
                    FilePath = $program
                    ArgumentList = $arguments
                    WorkingDirectory = $appDirectory
                    WindowStyle = 'Hidden'
                    PassThru = $true
                }
                if ($requiresAdmin) { $startInfo.Verb = 'RunAs' }
                $process = Start-Process @startInfo
            } else {
                $nativeStart = [Diagnostics.ProcessStartInfo]::new($program, $arguments)
                $nativeStart.WorkingDirectory = $appDirectory
                $nativeStart.UseShellExecute = $false
                $nativeStart.CreateNoWindow = $true
                $process = [Diagnostics.Process]::Start($nativeStart)
            }
        }
        $operation = [pscustomobject]@{
            Process = $process
            AdminTask = $adminTask
            Result = $resultPath
            ProtectedResult = $requiresAdmin
            Progress = "$resultPath.progress"
            CancelPath = $cancelPath
            RunId = $runId
            CheckProcess = $null
            CheckId = ''
            NextPulse = [datetime]::MinValue
            Action = $Action
            VpnProfileId = $VpnProfileId
            AutomaticStartupCheck = [bool]$AutomaticStartupCheck
        }
        if ($Action -eq 'VpnPing') {
            # Pings have their own non-elevated worker. Do not lock the VPN controls
            # or other pages while checking a long subscription.
            $count = if ($VpnServerId) { 1 } else { [Math]::Max(1, $script:locations.Index.Count) }
            $script:vpnPingRun = [pscustomobject]@{
                Process=$process; Result=$resultPath; Progress="$resultPath.progress"; CancelPath="$resultPath.cancel"
                VpnProfileId=$VpnProfileId; VpnServerId=$VpnServerId; Stopping=$false; Discard=$false
                Total=$count; Offset=0; Results=@{}
            }
            if ($script:liveProbe -and $VpnProfileId -eq (Get-PropertyValue $script:managedVpn 'ProfileId') -and
                    (-not $VpnServerId -or $VpnServerId -eq (Get-PropertyValue $script:managedVpn 'ServerId'))) {
                $script:liveProbe.Obsolete = $true
                $script:liveProbe.Stop.Cancel()
            }
            Show-LocationProgress $script:vpnPingRun
            Set-VpnButtons
        } elseif ($isAppUpdate) {
            $script:appUpdateRun = $operation
            Update-AppUpdateControls
        } else {
            $script:run = $operation
            Set-DashboardButtons
        }
    } catch {
        $base = $_.Exception.GetBaseException()
        if ($Action -eq 'Autotune' -and $cancelPath) {
            Remove-Item -LiteralPath "$cancelPath.alive" -ErrorAction SilentlyContinue
        }
        if ($isAppUpdate) {
            Show-AppUpdate ([pscustomobject]@{ Error = $base.Message }) -Startup:$AutomaticStartupCheck
            return
        }
        if ($base -is [ComponentModel.Win32Exception] -and $base.NativeErrorCode -eq 1223) {
            Set-UiStatus 'Действие отменено в запросе Windows.'
        } else {
            $detail = if ($Action -like 'Vpn*') { Get-VpnSafeMessage $base.Message } else { $base.Message }
            Set-UiStatus "Не удалось запустить действие. $detail" -Failure
        }
        Set-DashboardButtons
    }
}

function Receive-AppUpdateCheck {
    $operation = $script:appUpdateRun
    if ($null -eq $operation -or -not $operation.Process.HasExited) { return }

    try {
        if (-not [IO.File]::Exists($operation.Result)) {
            throw "Проверка завершилась без результата (код $($operation.Process.ExitCode))."
        }
        $summary = [IO.File]::ReadAllText($operation.Result) | ConvertFrom-Json
        Show-AppUpdate $summary -Startup:$operation.AutomaticStartupCheck
    } catch {
        Show-AppUpdate ([pscustomobject]@{ Error = $_.Exception.GetBaseException().Message }) -Startup:$operation.AutomaticStartupCheck
    } finally {
        $operation.Process.Dispose()
        $script:appUpdateRun = $null
        Update-AppUpdateControls
        if (-not $operation.ProtectedResult) {
            Remove-Item -LiteralPath @($operation.Result, "$($operation.Result).tmp") -ErrorAction SilentlyContinue
        }
    }
}

function Receive-ManagerAction {
    $operation = $script:run
    if ($null -eq $operation) { return }
    $finished = if ($null -ne $operation.AdminTask) { $operation.AdminTask.IsCompleted }
        else { $operation.Process.HasExited }
    if (-not $finished) {
        if ($operation.Action -eq 'Autotune') {
            try { Update-ZmAutotunePrompt $operation $powershellPath }
            catch [IO.IOException] { }
            catch {
                $detail = $_.Exception.GetBaseException().Message
                Request-StopStrategyTest
                Set-UiStatus "Остановлен автоподбор. $detail" -Failure
            }
        }
        $stoppingTest = (Test-StrategyTestOperation $operation) -and [IO.File]::Exists([string]$operation.CancelPath)
        if (-not $stoppingTest -and (Test-Path -LiteralPath $operation.Progress)) {
            try {
                $progress = [IO.File]::ReadAllText($operation.Progress).Trim()
                if ($operation.Action -like 'Vpn*') { $progress = Get-VpnSafeMessage $progress }
                if ($progress) { Set-UiStatus $progress }
            } catch [IO.IOException] {
                # The worker may be updating the progress file.
            }
        }
        return
    }

    $script:run = $null
    try {
        $exitCode = if ($null -ne $operation.AdminTask) { $operation.AdminTask.GetAwaiter().GetResult() } else {
            try { $operation.Process.ExitCode } finally { $operation.Process.Dispose() }
        }
        if ($exitCode -eq 1460) {
            # Never read a partial result or report a completed switch after a timeout.
            try { Update-ManagerStatus } catch { $script:nextStatusRefresh = [datetime]::MinValue }
            $message = switch (Get-PropertyValue $script:state 'ServiceStatus') {
                'StopPending' { 'Windows ещё останавливает Zapret. Остальные функции доступны.' }
                'StartPending' { 'Windows ещё запускает Zapret. Остальные функции доступны.' }
                default { 'Время ожидания помощника истекло. Проверьте состояние службы перед повтором.' }
            }
            if ($AdminSession -and -not $AdminSession.IsConnected) { $message += ' Нажмите «Запросить права».' }
            Set-UiStatus $message -Failure
            return
        }
        $summary = if ([IO.File]::Exists($operation.Result)) {
            [IO.File]::ReadAllText($operation.Result) | ConvertFrom-Json
        }
        if ($operation.Action -eq 'Autotune' -and $summary) { $script:lastAutotune = $summary }
        $reportError = ''
        if ($operation.ProtectedResult -and $operation.Action -in $script:testActions) {
            $reports = @(Get-PropertyValue $summary 'Reports')
            if ($reports.Count -gt 0) {
                try { Save-ZapretReportEntries -Entries $reports }
                catch { $reportError = "Не удалось сохранить результаты. $($_.Exception.GetBaseException().Message)" }
            }
        }
        if ($operation.Action -eq 'SelectZapretEngine' -and (Get-PropertyValue $summary 'Success')) {
            $script:lastAutotune = $null
            $script:controls.ProfilesGrid.SelectedItem = $null
        }
        Update-ManagerStatus
        Update-VpnStatus
        if ($operation.Action -in $script:testActions -or $operation.Action -in @(
            'StartZapret', 'StopZapret', 'VpnConnect', 'StopBoth', 'InstallZapret2', 'UpdateZapret2', 'AutoUpdateZapret2', 'RemoveZapret2', 'SaveZapretList', 'ImportZapretStrategy', 'SelectZapretEngine')) {
            Update-Dashboard
        }
        if ($operation.Action -eq 'SetDns') { Update-DnsPage }
        if (($operation.Action -in 'SelectZapretEngine', 'SetZapretServiceSettings', 'InstallZapret2', 'UpdateZapret2', 'AutoUpdateZapret2', 'RemoveZapret2' -or
            ($operation.Action -eq 'SaveZapretList' -and -not $script:serviceSettingsDirty)) -and
            $exitCode -eq 0 -and (Get-PropertyValue $summary 'Success') -eq $true) {
            $script:serviceSettingsDirty = $false
            if ($script:page -eq 'ServiceSettings') { Read-ServiceSettingsForm }
        }
        if ($null -eq $summary) {
            Set-UiStatus "Помощник завершился без результата (код $exitCode)." -Failure
            return
        }
        if ($operation.Action -in 'CheckUpdates', 'UpdateZapret2', 'AutoUpdateZapret2') {
            foreach ($release in @(Get-PropertyValue $summary 'Releases')) {
                $product = [string](Get-PropertyValue $release 'Product')
                if ($product -notin @('Zapret2', 'TgWsProxy')) { continue }
                $script:releases[$product] = $release
                if ($operation.AutomaticStartupCheck -and $exitCode -eq 0 -and
                    (Get-PropertyValue $summary 'Success') -eq $true) {
                    $tag = Get-AutomaticComponentUpdateTag $product
                    if ($tag) { $script:pendingComponentUpdates[$product] = $tag }
                }
            }
            if ($operation.Action -eq 'CheckUpdates' -and $script:releases.Count -gt 0) {
                $script:controls.UpdatesSummary.Text = 'Последняя проверка ' + (Get-Date -Format 'dd.MM HH:mm')
            }
            Update-ReleasesDisplay
        }
        $message = [string](Get-PropertyValue $summary 'Message')
        $failure = [string](Get-PropertyValue $summary 'Error')
        if ($operation.Action -like 'Vpn*') {
            $message = Get-VpnSafeMessage $message
            $failure = Get-VpnSafeMessage $failure
        }
        if ($exitCode -eq 0 -and (Get-PropertyValue $summary 'Success') -eq $true) {
            if ($operation.Action -eq 'VpnRefresh') {
                $script:vpnLatencies.Remove($operation.VpnProfileId)
                Update-VpnServers
            }
            if (-not $message) { $message = 'Готово.' }
            $text = (@($message, $reportError) | Where-Object { $_ }) -join ' '
            Set-UiStatus $text -Failure:([bool]$reportError)
        } else {
            $text = (@($message, $failure, $reportError) | Where-Object { $_ } | Select-Object -Unique) -join ' '
            if (-not $text) { $text = "Помощник завершился с кодом $exitCode." }
            Set-UiStatus $text -Failure
        }
    } catch {
        $detail = $_.Exception.GetBaseException().Message
        if ($operation.Action -like 'Vpn*') { $detail = Get-VpnSafeMessage $detail }
        Set-UiStatus "Не удалось прочитать состояние. $detail" -Failure
    } finally {
        if (-not $operation.ProtectedResult) {
            Remove-Item -LiteralPath @($operation.Result, $operation.Progress, "$($operation.Result).tmp") -ErrorAction SilentlyContinue
        }
        if (Test-StrategyTestOperation $operation) {
            Remove-Item -LiteralPath $operation.CancelPath -ErrorAction SilentlyContinue
        }
        if ($operation.Action -eq 'Autotune') {
            if ($operation.CheckProcess) { $operation.CheckProcess.Dispose() }
            Remove-Item -LiteralPath @("$($operation.CancelPath).alive","$($operation.CancelPath).reply") -ErrorAction SilentlyContinue
        }
        Set-DashboardButtons
    }
}

try {
    Import-Module (Join-Path $appDirectory 'ZapretManager.Core.psm1') -Force
    Import-Module (Join-Path $appDirectory 'ZapretManager.Components.psm1') -Force
    Import-Module (Join-Path $appDirectory 'ZapretManager.Network.psm1') -Force
    Import-Module (Join-Path $appDirectory 'ZapretManager.Offline.psm1') -Force
    Import-Module (Join-Path $appDirectory 'ZapretManager.FileManagement.psm1') -Force
    Import-Module (Join-Path $appDirectory 'ZapretManager.ServiceSettings.psm1') -ErrorAction Stop
    Import-Module (Join-Path $appDirectory 'ZapretManager.Profiles.psm1') -ErrorAction Stop
    $script:modulesLoaded = $true
    $script:reportPath = Get-ZapretDataPath
    foreach ($release in Get-ZapretManagerReleaseOffers -BundledOnly) {
        $script:releases[$release.Product] = $release
    }
    if ($script:releases.Count -gt 0) {
        $script:controls.UpdatesSummary.Text = 'Встроенные релизы Flowseal'
    }
    if (Get-ZapretThirdPartyNotices) {
        $script:controls.ThirdPartyNoticesButton.Visibility = 'Visible'
    }
    Update-ManagerStatus
    Update-Dashboard
    Set-UiStatus ''
} catch {
    $script:state = $null
    Set-UiStatus "Не удалось прочитать состояние компонентов. $($_.Exception.GetBaseException().Message)" -Failure
    Set-DashboardButtons
}

try {
    Import-Module (Join-Path $appDirectory 'ZapretManager.VpnProfiles.psm1') -Force
    $script:vpnStorageLoaded = $true
    Read-VpnRoutingForm
} catch {
    $script:controls.VpnProfilesEmpty.Text = 'Хранилище VPN-профилей недоступно.'
}
try {
    Import-Module (Join-Path $appDirectory 'ZapretManager.VpnEngine.psm1') -Force
    $script:vpnEngineLoaded = $true
} catch {
    $script:controls.ManagedVpnStatus.Text = 'Недоступен'
}
Update-ManagedVpnStatus

$preferences = Get-ManagerSettings
$script:lastLiveSample = $script:liveProbe = $script:liveTarget = $null
$script:nextLivePing = [datetime]::MinValue
$script:pingSeconds = $preferences.Interval
$script:controls.LivePingInterval.SelectedValue = [string]$preferences.Interval
$script:controls[$preferences.Theme + 'Theme'].IsChecked = $true
Set-ManagerTheme $script:window $preferences.Theme
$script:controls.LaunchAtLogin.IsEnabled = [bool]$ManagerExecutable
$script:controls.LaunchAtLogin.IsChecked = Get-ManagerStartup $ManagerExecutable
$script:controls.LaunchAtLogin.Add_Click({
    try { Set-ManagerStartup $ManagerExecutable ([bool]$script:controls.LaunchAtLogin.IsChecked) }
    catch {
        $script:controls.LaunchAtLogin.IsChecked = Get-ManagerStartup $ManagerExecutable
        Set-UiStatus 'Не удалось сохранить автозапуск в настройках Windows.' -Failure
    }
})
$script:controls.LivePingInterval.Add_SelectionChanged({
    $item = $script:controls.LivePingInterval.SelectedItem
    if (-not $item) { return }
    try {
        Set-ManagerSettings -Interval $item.Tag
        $script:pingSeconds = [int]$item.Tag
        $script:nextLivePing = [datetime]::MinValue
        Update-LiveVpnProbe
    } catch { Set-UiStatus 'Не удалось сохранить интервал измерений.' -Failure }
})
$themeChanged = {
    param($sender)
    $theme = if ($sender.Name -eq 'DarkTheme') { 'Dark' } else { 'Light' }
    Set-ManagerTheme $script:window $theme
    try { Set-ManagerSettings -Theme $theme }
    catch { Set-UiStatus 'Не удалось сохранить выбранную тему.' -Failure }
}
$script:controls.LightTheme.Add_Checked($themeChanged)
$script:controls.DarkTheme.Add_Checked($themeChanged)

$script:controls.PreferencesNav.Add_Checked({ Show-Page Preferences })
$script:controls.HomeNav.Add_Checked({ Show-Page Home })
$script:controls.VpnNav.Add_Checked({ Show-Page Vpn })
$script:controls.TestsNav.Add_Checked({ Show-Page Tests })
$script:controls.SiteMonitorNav.Add_Checked({ Show-Page SiteMonitor })
$script:controls.ServiceSettingsNav.Add_Checked({ Show-Page ServiceSettings })
$script:controls.UpdatesNav.Add_Checked({ Show-Page Updates })
$script:controls.DnsNav.Add_Checked({ Show-Page Dns })
$script:controls.FaqNav.Add_Checked({ Show-Page Faq })
$script:controls.HomeVpnProfilesButton.Add_Click({ Show-Page Vpn })
$script:controls.HomeVpnToggleButton.Add_Click({
    if ($script:controls.VpnDisconnectButton.IsEnabled) { Start-ManagerAction -Action VpnDisconnect }
    elseif ($script:controls.VpnConnectButton.IsEnabled) { Connect-SelectedVpn }
    else { Show-Page Vpn }
})
$script:controls.HomeProfilesButton.Add_Click({ Show-Page Tests })
$script:controls.HomeOpenFolderButton.Add_Click({ Open-ZapretFolder })
$script:controls.TestsOpenFolderButton.Add_Click({ Open-ZapretFolder })
$script:controls.TestsInstallButton.Add_Click({ Show-ZapretInstallation })
$script:controls.GameModePicker.Add_SelectionChanged({ Update-ServiceSettingsControls })
$script:controls.YoutubeWsModePicker.Add_SelectionChanged({ Update-ServiceSettingsControls })
$script:controls.IpSetModePicker.Add_SelectionChanged({ Update-ServiceSettingsControls })
$script:controls.GameTcpPorts.Add_TextChanged({ Update-ServiceSettingsControls })
$script:controls.GameUdpPorts.Add_TextChanged({ Update-ServiceSettingsControls })
$script:controls.FlowsealAutoCheck.Add_Click({ Update-ServiceSettingsControls })
$script:controls.ReloadServiceSettingsButton.Add_Click({ Read-ServiceSettingsForm })
$script:controls.SaveServiceSettingsButton.Add_Click({
    if ($script:controls.SaveServiceSettingsButton.IsEnabled) {
        $request = Get-ServiceSettingsDraft
        Start-ManagerAction -Action SetZapretServiceSettings -FileText ($request | ConvertTo-Json -Compress)
    }
})
$script:controls.ZapretToggleButton.Add_Click({
    $component = Get-PropertyValue $script:components 'Zapret'
    if (Get-PropertyValue $component 'Running') { Start-ManagerAction -Action StopZapret }
    elseif (Get-PropertyValue $component 'Installed') { Start-ManagerAction -Action StartZapret }
    else { Show-ZapretInstallation }
})
$script:controls.TgToggleButton.Add_Click({
    $component = Get-PropertyValue $script:components 'TgWsProxy'
    if (Get-PropertyValue $component 'Running') { Start-ManagerAction -Action StopTgWsProxy }
    elseif (Get-PropertyValue $component 'Installed') { Start-ManagerAction -Action StartTgWsProxy }
    else {
        Show-Page Updates
        if (-not $script:releases.ContainsKey('TgWsProxy')) { Start-ManagerAction -Action CheckUpdates }
    }
})
$script:controls.TgCopyButton.Add_Click({
    $link = [string](Get-PropertyValue (Get-PropertyValue $script:components 'TgWsProxy') 'ConnectUrl')
    if ($link) {
        try {
            [Windows.Clipboard]::SetText($link)
            Set-UiStatus 'Ссылка для Telegram скопирована.'
        } catch {
            Set-UiStatus 'Не удалось скопировать ссылку.' -Failure
        }
    }
})
$script:controls.StopBothButton.Add_Click({
    $zapretRunning = Get-PropertyValue (Get-PropertyValue $script:components 'Zapret') 'Running'
    $tgRunning = Get-PropertyValue (Get-PropertyValue $script:components 'TgWsProxy') 'Running'
    if ($zapretRunning -and $tgRunning) { Start-ManagerAction -Action StopBoth }
    elseif ($zapretRunning) { Start-ManagerAction -Action StopZapret }
    elseif ($tgRunning) { Start-ManagerAction -Action StopTgWsProxy }
})
$script:controls.CheckUpdatesButton.Add_Click({ Start-ManagerAction -Action CheckUpdates })
$script:controls.CheckAppUpdateButton.Add_Click({ Start-ManagerAction -Action CheckAppUpdate })
$script:controls.InstallAppUpdateButton.Add_Click({ Request-AppUpdateInstall })
$script:controls.AutoInstallAppUpdate.Add_Click({ Set-AutomaticUpdatePreference -Product Manager })
$script:controls.AutoInstallZapret2Update.Add_Click({ Set-AutomaticUpdatePreference -Product Zapret2 })
$script:controls.AutoInstallTgUpdate.Add_Click({ Set-AutomaticUpdatePreference -Product TgWsProxy })
$script:controls.AppUpdateNotice.Add_Click({ Show-Page Updates })
$script:controls.RequestAdminAccessButton.Add_Click({ Request-AdminAccess })
$script:controls.AppReleaseButton.Add_Click({ Open-AppRelease })
$script:controls.SelectZapret1Button.Add_Click({ Start-ManagerAction -Action SelectZapretEngine -Provider Zapret1 })
$script:controls.SelectZapret2Button.Add_Click({ Start-ManagerAction -Action SelectZapretEngine -Provider Zapret2 })
$script:controls.TestsImportStrategyButton.Add_Click({
    try {
        $request = Get-ZapretStrategyImport -Owner $script:window
        if ($null -ne $request) { Start-ManagerAction -Action ImportZapretStrategy -FileName $request.Name -FileText $request.Text }
    } catch { Set-UiStatus ($_.Exception.GetBaseException().Message) -Failure }
})
$script:controls.TestsEditListsButton.Add_Click({
    try {
        $request = Show-ZapretListsEditor -Owner $script:window
        if ($null -ne $request) {
            Start-ManagerAction -Action SaveZapretList -FileName $request.Name -FileText $request.Text -ExpectedHash $request.Sha256
        }
    } catch { Set-UiStatus ($_.Exception.GetBaseException().Message) -Failure }
})
$script:controls.ThirdPartyNoticesButton.Add_Click({ Open-ThirdPartyNotices })
$script:controls.InstallZapret2Button.Add_Click({
    $offer = $script:releases['Zapret2']
    if ((Get-PropertyValue $script:state 'Zapret2Path') -or
        ((Get-PropertyValue $offer 'OnlineChecked') -and -not (Get-PropertyValue $offer 'Bundled'))) {
        Start-ManagerAction -Action UpdateZapret2
    }
    else { Start-ManagerAction -Action InstallZapret2 }
})
$script:controls.InstallTgButton.Add_Click({ Confirm-ComponentAction -Product TgWsProxy })
$script:controls.RemoveZapret2Button.Add_Click({ Confirm-ComponentAction -Product Zapret2 -Remove })
$script:controls.RemoveTgButton.Add_Click({ Confirm-ComponentAction -Product TgWsProxy -Remove })
$script:controls.Zapret2ReleaseButton.Add_Click({ Open-OfficialRelease -Product Zapret2 })
$script:controls.TgReleaseButton.Add_Click({ Open-OfficialRelease -Product TgWsProxy })
$script:controls.DnsAdapterPicker.Add_SelectionChanged({ if (-not $script:updatingDns) { Show-DnsAdapter } })
foreach ($id in @('Google', 'Cloudflare', 'Yandex', 'Automatic')) {
    $script:controls["Dns$id"].Add_Checked({ if (-not $script:updatingDns) { Set-DashboardButtons } })
}
$script:controls.RefreshDnsButton.Add_Click({ Update-DnsPage })
$script:controls.ApplyDnsButton.Add_Click({
    if (Test-DnsChange) {
        $interface = [int]$script:controls.DnsAdapterPicker.SelectedValue
        Start-ManagerAction -Action SetDns -InterfaceIndex $interface -Provider (Get-SelectedDnsProvider)
    }
})
$script:controls.VpnProfileLink.Add_PasswordChanged({ Set-VpnButtons })
$script:controls.VpnProfileLink.Add_KeyDown({
    param($sender, $eventArgs)
    if ($eventArgs.Key -eq [Windows.Input.Key]::Enter -and $script:controls.VpnAddButton.IsEnabled) {
        $eventArgs.Handled = $true
        Add-VpnProfileFromForm
    }
})
$script:controls.VpnAddButton.Add_Click({ Add-VpnProfileFromForm })
$script:controls.VpnImportYamlButton.Add_Click({ Import-VpnYamlFromFile })
$script:controls.VpnRoutingMode.Add_SelectionChanged({ Show-VpnRoutingPaths })
$script:controls.VpnRoutingAdd.Add_Click({ Add-VpnRoutingPaths })
$script:controls.VpnRoutingPaths.Add_SelectionChanged({
    $script:controls.VpnRoutingRemove.IsEnabled = $script:controls.VpnRoutingPaths.SelectedItems.Count -gt 0
})
$script:controls.VpnRoutingRemove.Add_Click({
    $mode = [string]$script:controls.VpnRoutingMode.SelectedValue
    $selected = @($script:controls.VpnRoutingPaths.SelectedItems)
    if ($script:vpnRouting -and $mode -in 'Include','Exclude') {
        $script:vpnRouting.$mode = @($script:vpnRouting.$mode | Where-Object { $_ -notin $selected })
        Show-VpnRoutingPaths
    }
})
$script:controls.VpnRoutingReload.Add_Click({ Read-VpnRoutingForm })
$script:controls.VpnRoutingSave.Add_Click({ Save-VpnRoutingForm })
$script:controls.VpnProfileList.Add_SelectionChanged({ if (-not $script:updatingVpnProfiles) { Update-VpnServers } })
$vpnProfileMenu = ($script:controls.VpnProfileList.ItemContainerStyle.Setters |
    Where-Object { $_.Property -eq [Windows.FrameworkElement]::ContextMenuProperty }).Value
$vpnProfileMenu.Add_Opened({
    param($sender)
    $item = $sender.Items[0]
    $item.Tag = Get-PropertyValue $sender.PlacementTarget 'Content'
    $item.IsEnabled = $null -ne $item.Tag -and $script:controls.VpnProfileList.IsEnabled
})
$vpnProfileMenu.Items[0].Add_Click({
    param($sender)
    Show-VpnProfileRename $sender.Tag
})
$script:controls.VpnServerPicker.Add_Click({ param($sender) Show-LocationPicker $sender })
$script:controls.HomeServerPicker.Add_Click({ param($sender) Show-LocationPicker $sender })
$script:controls.LocationClose.Add_Click({ Close-LocationPicker })
$script:controls.LocationBackdrop.Add_MouseLeftButtonDown({ Close-LocationPicker })
$script:controls.LocationClear.Add_Click({
    $script:controls.LocationSearch.Clear()
    $null = $script:controls.LocationSearch.Focus()
})
$script:controls.LocationSearch.Add_TextChanged({
    $list = $script:controls.LocationRows
    $state = $script:locations
    $pick = $list.SelectedValue
    Set-ZmLocationFilter $state $script:controls.LocationSearch.Text
    if ($pick) { $list.SelectedValue = $pick }
    if ($list.SelectedIndex -lt 0 -and $list.Items.Count) { $list.SelectedIndex = 0 }
    if ($list.SelectedItem) { $list.ScrollIntoView($list.SelectedItem) }
    Update-LocationActions
})
$script:controls.LocationRows.Add_SelectionChanged({ Update-LocationActions })
$script:controls.LocationRows.AddHandler([Windows.Controls.Primitives.ButtonBase]::ClickEvent, [Windows.RoutedEventHandler]{
    param($sender,$eventArgs)
    $source = $eventArgs.OriginalSource
    if ($source -is [Windows.Controls.Button] -and $source.Tag -eq 'PingLocation') {
        $eventArgs.Handled = $true
        Start-LocationPing $source.Content.Id
    }
})
$script:controls.LocationRows.Add_MouseDoubleClick({
    param($sender,$eventArgs)
    $row = [Windows.Controls.ItemsControl]::ContainerFromElement($sender,$eventArgs.OriginalSource)
    if ($row -and -not $eventArgs.Handled -and -not ($eventArgs.OriginalSource -is [Windows.Controls.Button])) {
        $node = $eventArgs.OriginalSource
        while ($node -and $node -ne $row) {
            if ($node -is [Windows.Controls.Button]) { return }
            $node = [Windows.Media.VisualTreeHelper]::GetParent($node)
        }
        Close-LocationPicker -Apply
    }
})
$script:controls.LocationPanel.Add_PreviewKeyDown({
    param($sender,$eventArgs)
    $ui = $script:controls
    if ($eventArgs.Key -eq 'Escape') { $eventArgs.Handled = $true; Close-LocationPicker }
    elseif ($ui.LocationSearch.IsKeyboardFocused -and $eventArgs.Key -in 'Up','Down') {
        $eventArgs.Handled = $true
        $list = $ui.LocationRows
        if (-not $list.Items.Count) { return }
        $shift = if ($eventArgs.Key -eq 'Down') { 1 } else { -1 }
        $list.SelectedIndex = [Math]::Max(0,[Math]::Min($list.Items.Count-1, $list.SelectedIndex + $shift))
        $list.ScrollIntoView($list.SelectedItem)
    } elseif ($eventArgs.Key -eq 'Return' -and ($ui.LocationSearch.IsKeyboardFocused -or
            ($ui.LocationRows.IsKeyboardFocusWithin -and $eventArgs.OriginalSource -isnot [Windows.Controls.Button]))) {
        $eventArgs.Handled = $true
        Close-LocationPicker -Apply
    }
})
$script:controls.LocationSelect.Add_Click({ Close-LocationPicker -Apply })
$script:controls.LocationConnect.Add_Click({ Close-LocationPicker -Apply -Connect })
$script:controls.LocationAuto.Add_Click({
    $best = Get-FastestVpnServer
    if (-not $best) { Start-LocationPing; return }
    $script:controls.LocationSearch.Clear()
    $list = $script:controls.LocationRows
    $list.SelectedValue = $best.Id
    if ($list.SelectedItem) { $list.ScrollIntoView($list.SelectedItem) }
    Update-LocationActions
})
$togglePing = {
    if ($script:vpnPingRun) { Request-StopVpnPing } else { Start-LocationPing }
}
$script:controls.LocationPingAll.Add_Click($togglePing)
$script:controls.VpnPingButton.Add_Click($togglePing)
$script:controls.HomeSwitchServer.Add_Click({ Connect-SelectedVpn })
$script:controls.HomeRefreshServers.Add_Click({
    if ($script:controls.VpnRefreshButton.IsEnabled) { Start-ManagerAction -Action VpnRefresh -VpnProfileId $script:controls.VpnProfileList.SelectedItem.Id }
})
$script:controls.VpnRefreshButton.Add_Click({
    $profile = $script:controls.VpnProfileList.SelectedItem
    if ($null -ne $profile) { Start-ManagerAction -Action VpnRefresh -VpnProfileId $profile.Id }
})
$script:controls.VpnConnectButton.Add_Click({ Connect-SelectedVpn })
$script:controls.VpnConnectFastestButton.Add_Click({
    if (-not $script:controls.VpnConnectFastestButton.IsEnabled) { return }
    $fastestServer = Get-FastestVpnServer
    if ($fastestServer) {
        Set-SelectedLocation $fastestServer.Id
        Connect-SelectedVpn
    }
})
$script:controls.VpnDisconnectButton.Add_Click({ Start-ManagerAction -Action VpnDisconnect })
$script:controls.VpnCopyButton.Add_Click({
    $profile = $script:controls.VpnProfileList.SelectedItem
    if ($profile -and $script:controls.VpnCopyButton.IsEnabled) {
        try {
            [Windows.Clipboard]::SetText((Get-ZapretVpnProfileLink -Id $profile.Id))
            Set-UiStatus 'Ссылка VPN скопирована.'
        } catch {
            Set-UiStatus 'Не удалось скопировать ссылку VPN.' -Failure
        }
    }
})
$script:controls.VpnRemoveButton.Add_Click({
    $profile = $script:controls.VpnProfileList.SelectedItem
    if ($null -eq $profile -or -not $script:controls.VpnRemoveButton.IsEnabled) { return }
    $answer = [Windows.MessageBox]::Show($script:window, "Удалить профиль «$($profile.Name)»?", 'Профиль VPN',
        [Windows.MessageBoxButton]::YesNo, [Windows.MessageBoxImage]::Question, [Windows.MessageBoxResult]::No)
    if ($answer -ne [Windows.MessageBoxResult]::Yes) { return }
    try {
        Remove-ZapretVpnProfile -Id $profile.Id | Out-Null
        $script:vpnLatencies.Remove($profile.Id)
        Update-VpnProfiles
        Set-UiStatus 'VPN-профиль удалён.'
    } catch {
        Set-UiStatus (Get-VpnSafeMessage ($_.Exception.GetBaseException().Message)) -Failure
    }
})
$script:controls.ProfilesGrid.Add_SelectionChanged({ Show-SelectedProfile })
$script:controls.ProfilesGrid.Add_SizeChanged({ Set-ProfileColumnWidths })
$script:controls.SwitchButton.Add_Click({
    $selected = $script:controls.ProfilesGrid.SelectedItem
    if ($selected -is [Data.DataRowView]) { Start-ManagerAction -Action Switch -Profile ([string]$selected.Row['BatchName']) }
})
$script:controls.TestActiveButton.Add_Click({
    if (Confirm-StrategyTestConnection) { Start-ManagerAction -Action TestActive }
})
$script:controls.TestAllButton.Add_Click({
    if (-not (Confirm-StrategyTestConnection)) { return }
    $profiles = @($script:controls.ProfilesGrid.ItemsSource | ForEach-Object { [string]$_['BatchName'] })
    $chosen = @(Select-StrategyTests $profiles)
    if ($chosen.Count -gt 0 -and (Confirm-StrategyTestConnection)) {
        Start-ManagerAction -Action TestAll -CandidateList ($chosen -join '|')
    }
})
$script:controls.StopStrategyTestButton.Add_Click({ Request-StopStrategyTest })
$script:controls.AutotuneButton.Add_Click({
    if (-not (Confirm-StrategyTestConnection)) { return }
    $targets = Show-ZmAutotuneTargets $script:window
    if ($targets) { Start-ManagerAction -Action Autotune -AutotuneTargets $targets }
})
$script:controls.AutotuneResultsButton.Add_Click({
    if ($script:lastAutotune) { Show-ZmAutotuneOutcome $script:window $script:lastAutotune }
})
$script:window.Add_Closing({
    param($sender, $eventArgs)
    if (Test-StrategyTestOperation $script:run) {
        $eventArgs.Cancel = $true
        $script:closeAfterStrategyTest = $true
        Request-StopStrategyTest
    }
})

$initialProfile = [string](Get-PropertyValue $script:managedVpn 'ProfileId')
if (-not $initialProfile) { $initialProfile = [string](Get-PropertyValue (Get-ManagerVpnChoice) 'ProfileId') }
Update-VpnProfiles -SelectId $initialProfile
Initialize-AutomaticUpdatePreferences
Update-AppUpdateControls

$script:window.Add_ContentRendered({
    if ($script:startupAppUpdateChecked) { return }
    $script:startupAppUpdateChecked = $true
    Request-AdminAccess
    Start-ZapretSiteMonitorUi -Window $script:window
    $script:startupComponentCheckPending = $script:autoUpdateControls.Zapret2.IsChecked -eq $true -or
        $script:autoUpdateControls.TgWsProxy.IsChecked -eq $true
    Start-ManagerAction -Action CheckAppUpdate -AutomaticStartupCheck
})

$timer = New-Object Windows.Threading.DispatcherTimer
$timer.Interval = [TimeSpan]::FromMilliseconds(400)
$timer.Add_Tick({
    Update-AdminAccess
    Receive-AppUpdateCheck
    Receive-LocationPing
    Update-LiveVpnProbe
    if ($script:modulesLoaded -and [datetime]::UtcNow -ge $script:nextStatusRefresh) {
        $script:nextStatusRefresh = [datetime]::UtcNow.AddSeconds(5)
        try {
            if ($null -eq $script:run) {
                $before = if ($null -ne $script:state) {
                    (@($script:state.Engine, $script:state.InstallPath, $script:state.ActiveProfile, $script:state.Running) + @($script:state.Profiles)) -join '|'
                }
                Update-ManagerStatus
                $after = (@($script:state.Engine, $script:state.InstallPath, $script:state.ActiveProfile, $script:state.Running) + @($script:state.Profiles)) -join '|'
                if ($before -cne $after) { Update-Dashboard }
            }
            Update-VpnStatus
            Set-DashboardButtons
        } catch {
            Set-UiStatus ($_.Exception.GetBaseException().Message) -Failure
        }
    }
    if ($null -ne $script:run) {
        Receive-ManagerAction
    } elseif ((Get-ReportStamp) -ne $script:reportStamp) {
        try { Update-Dashboard } catch { Set-UiStatus ($_.Exception.GetBaseException().Message) -Failure }
    }
    if ($script:closeAfterStrategyTest -and $null -eq $script:run) {
        $script:window.Close()
        return
    }
    Receive-AppUpdateInstall
    if ($script:window.IsVisible -and $null -eq $script:adminAccessTask) { Invoke-PendingAutomaticUpdates }
})
$timer.Start()
try {
    $null = $script:window.ShowDialog()
} finally {
    $timer.Stop()
    if ($script:vpnPingRun) {
        Request-StopVpnPing -Discard
        if ($script:vpnPingRun.Process.WaitForExit(1500)) { Receive-LocationPing }
        else { $script:vpnPingRun.Process.Dispose() }
    }
    Close-LiveVpnProbe
    Stop-ZapretSiteMonitorUi
    if ($null -ne $script:appUpdateRun) {
        $operation = $script:appUpdateRun
        try {
            if (-not $operation.Process.HasExited) { $operation.Process.Kill() }
            if ($operation.Process.WaitForExit(150) -and -not $operation.ProtectedResult) {
                Remove-Item -LiteralPath @($operation.Result, "$($operation.Result).tmp") -ErrorAction SilentlyContinue
            }
        } catch [InvalidOperationException], [ComponentModel.Win32Exception] {
            # The check may finish while the window is closing.
        } finally {
            $operation.Process.Dispose()
        }
    }
    if ($null -ne $script:run -and $null -ne $script:run.Process) { $script:run.Process.Dispose() }
    if ($null -ne $script:trayNotice) { $script:trayNotice.Dispose() }
}
