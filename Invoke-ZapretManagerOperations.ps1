[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateSet('StartZapret', 'StopZapret', 'StopZapretForExternalVpn', 'StartTgWsProxy', 'StopTgWsProxy', 'StopBoth',
        'CheckUpdates', 'CheckAppUpdate', 'InstallZapret', 'InstallZapret2', 'InstallTgWsProxy', 'AutoUpdateZapret', 'AutoUpdateTgWsProxy',
        'RemoveZapret', 'RemoveTgWsProxy', 'SetDns', 'SaveZapretList', 'ImportZapretStrategy', 'SetZapretServiceSettings', 'SelectZapretEngine',
        'VpnRefresh', 'VpnConnect', 'VpnDisconnect', 'VpnPing')]
    [string]$Action,

    [string]$ResultPath,
    [string]$ResultReaderSid,
    [string]$Tag,
    [string]$FileName,
    [string]$ExpectedHash,
    [ValidatePattern('^\d{1,9}\.\d{1,9}\.\d{1,9}$')]
    [string]$AppVersion = '0.0.0',
    [ValidateRange(0, 16777215)]
    [int]$InterfaceIndex,
    [ValidateSet('Automatic', 'Google', 'Cloudflare', 'Yandex')]
    [string]$Provider,
    [ValidateSet('Zapret1', 'Zapret2')]
    [string]$Engine,
    [ValidatePattern('^[a-fA-F0-9]{32}$')]
    [string]$VpnProfileId,
    [ValidatePattern('^[a-fA-F0-9]{64}$')]
    [string]$VpnServerId
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'ZapretManager.Core.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'ZapretManager.Components.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'ZapretManager.Offline.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'ZapretManager.WorkerFiles.psm1') -ErrorAction Stop

$ResultPath = Initialize-ZapretWorkerResultPath -ResultPath $ResultPath -ReaderSid $ResultReaderSid

$lock = $null
$machineLock = $null
$locked = $false
$outcome = @{ Success = $true; Error = $null; Message = $null }
try {
    $elevated = Test-ZapretWorkerElevated
    if ($elevated -and $Action -in 'StartTgWsProxy', 'StopTgWsProxy', 'InstallTgWsProxy', 'AutoUpdateTgWsProxy', 'RemoveTgWsProxy',
        'VpnRefresh', 'VpnPing') {
        throw 'Это действие выполняется из обычного запуска Zapret Manager.'
    }
    if ($Action -in 'StartZapret', 'StopZapret', 'StopZapretForExternalVpn', 'StopBoth', 'InstallZapret', 'InstallZapret2', 'AutoUpdateZapret',
        'RemoveZapret', 'SetDns', 'VpnConnect', 'VpnDisconnect', 'SaveZapretList', 'ImportZapretStrategy', 'SetZapretServiceSettings', 'SelectZapretEngine') {
        if (-not $elevated) {
            throw 'Для этого действия нужны права администратора Windows.'
        }
    }
    if ($Action -notin 'CheckUpdates', 'CheckAppUpdate', 'VpnPing') {
        $lock = [Threading.Mutex]::new($false, 'Local\ZapretManagerAction')
        try { $locked = $lock.WaitOne(0) } catch [Threading.AbandonedMutexException] { $locked = $true }
        if (-not $locked) { throw [TimeoutException]::new('Zapret Manager уже выполняет другое действие.') }
        if ($elevated) { $machineLock = Enter-ZapretMachineAction }
    }
    if ($Action -in 'StartZapret', 'SelectZapretEngine', 'VpnConnect', 'StopZapretForExternalVpn') {
        Import-Module (Join-Path $PSScriptRoot 'ZapretManager.ModeSwitch.psm1') -ErrorAction Stop
    }
    switch ($Action) {
        'InstallZapret2' {
            Import-Module (Join-Path $PSScriptRoot 'ZapretManager.Zapret2.psm1') -ErrorAction Stop
            Install-Zapret2Package -Repair | Out-Null
            $outcome.Message = 'Пакет Flowseal Zapret 2 готов. Выберите движок во вкладке «Тесты».'
        }
        'SelectZapretEngine' {
            if (-not $Engine) { throw 'Выберите движок Zapret.' }
            Import-Module (Join-Path $PSScriptRoot 'ZapretManager.Service.psm1') -ErrorAction Stop
            $state = Get-ZapretState
            $changing = $state.Engine -ne $Engine -or ($Engine -eq 'Zapret2' -and $state.LegacyZapret2Selected)
            $switched = $false
            if ($state.Running -and $changing) {
                $switched = Invoke-ZapretWithVpnStopped { Select-ZapretEngine -Engine $Engine }
            } else { Select-ZapretEngine -Engine $Engine | Out-Null }
            $outcome.Message = if ($Engine -eq 'Zapret2') { 'Выбран Zapret 2.' } else { 'Выбран классический Zapret.' }
            if ($switched) { $outcome.Message += ' Встроенный VPN отключён.' }
        }
        'StartZapret' {
            $switched = Invoke-ZapretWithVpnStopped { Start-ManagedZapret }
            $outcome.Message = if ($switched) { 'Встроенный VPN отключён. Zapret включён.' } else { 'Zapret включён.' }
        }
        'StopZapretForExternalVpn' {
            $stopped = Stop-ZapretForExternalVpn
            $outcome.Message = if ($stopped) { 'Подключён внешний VPN. Служба Zapret остановлена.' } else { 'Состояние VPN и Zapret обновлено.' }
        }
        'StopZapret' {
            Stop-ManagedZapret
            $outcome.Message = 'Zapret выключен.'
        }
        'StartTgWsProxy' {
            Start-ManagedTgWsProxy
            $outcome.Message = 'TgWs Proxy запущен.'
        }
        'StopTgWsProxy' {
            Stop-ManagedTgWsProxy
            $outcome.Message = 'TgWs Proxy выключен.'
        }
        'StopBoth' {
            $errors = @()
            try { Stop-ManagedZapret } catch { $errors += 'Zapret — ' + $_.Exception.GetBaseException().Message }
            try { Stop-ManagedTgWsProxy -SkipLink } catch { $errors += 'TgWs Proxy — ' + $_.Exception.GetBaseException().Message }
            if ($errors.Count) { throw ($errors -join [Environment]::NewLine) }
            $outcome.Message = 'Zapret и TgWs Proxy выключены.'
        }
        'CheckUpdates' {
            Set-Content -LiteralPath "$ResultPath.progress" -Encoding UTF8 -Value 'Проверяю стабильные релизы Flowseal на GitHub…'
            $outcome.Releases = @(Get-ZapretManagerReleaseOffers)
            $failedChecks = @($outcome.Releases | Where-Object { -not $_.OnlineChecked }).Count
            $outcome.Message = if ($failedChecks -eq 0) { 'Проверка обновлений завершена.' }
                else { 'Часть релизов не удалось сверить с GitHub. Встроенные версии по-прежнему доступны.' }
        }
        'CheckAppUpdate' {
            Import-Module (Join-Path $PSScriptRoot 'ZapretManager.AppUpdates.psm1') -ErrorAction Stop
            $outcome.AppUpdate = Get-ZapretAppUpdate -CurrentVersion $AppVersion
            $outcome.Message = if ($outcome.AppUpdate.Available) {
                "Доступна версия Zapret Manager $($outcome.AppUpdate.Version)."
            } else { 'Новой версии Zapret Manager для Windows нет.' }
        }
        'SetZapretServiceSettings' {
            Import-Module (Join-Path $PSScriptRoot 'ZapretManager.ServiceSettings.psm1') -ErrorAction Stop
            $text = Read-ZapretWorkerRequestText -WorkerRoot $PSScriptRoot
            if ([string]::IsNullOrWhiteSpace($text) -or $text.Length -gt 32768 -or -not $text.TrimStart().StartsWith('{')) {
                throw 'Помощник не получил настройки Zapret.'
            }
            $settings = ConvertFrom-Json -InputObject $text -ErrorAction Stop
            $values = @{}
            $fields = @('GameMode', 'TcpPorts', 'UdpPorts', 'IpSetMode', 'ExpectedRevision', 'AutoUpdateCheck')
            if ($settings.PSObject.Properties['YoutubeWsMode']) { $fields += 'YoutubeWsMode' }
            if (@($settings.PSObject.Properties).Count -ne $fields.Count) { throw 'Неполный или неизвестный набор настроек Zapret.' }
            foreach ($field in $fields) {
                $item = $settings.PSObject.Properties[$field]
                if ($null -eq $item -or ($field -eq 'AutoUpdateCheck' -and $item.Value -isnot [bool]) -or
                    ($field -ne 'AutoUpdateCheck' -and $item.Value -isnot [string])) {
                    throw "Неверное значение настройки Zapret ($field)."
                }
                $values[$field] = $item.Value
            }
            Set-ZapretServiceSettings @values | Out-Null
            $outcome.Message = 'Настройки Zapret сохранены.'
        }
        { $_ -in 'SaveZapretList', 'ImportZapretStrategy' } {
            Import-Module (Join-Path $PSScriptRoot 'ZapretManager.FileManagement.psm1') -ErrorAction Stop
            $text = Read-ZapretWorkerRequestText -WorkerRoot $PSScriptRoot
            if ($null -eq $text) { throw 'Помощник не получил содержимое файла.' }
            if ($Action -eq 'SaveZapretList') {
                Save-ZapretListText -Name $FileName -Text $text -ExpectedHash $ExpectedHash | Out-Null
                $outcome.Message = "Список $FileName сохранён."
            } else {
                Import-ZapretStrategyText -Name $FileName -Text $text | Out-Null
                $outcome.Message = "Стратегия $FileName добавлена."
            }
        }
        { $_ -in 'InstallZapret', 'InstallTgWsProxy' } {
            $product = if ($Action -eq 'InstallZapret') { 'Zapret' } else { 'TgWsProxy' }
            $message = if (Get-ZapretBundledRelease -Product $product -Tag $Tag) { 'Проверяю и устанавливаю встроенный релиз…' }
                else { 'Скачиваю официальный релиз и сверяю SHA-256…' }
            Set-Content -LiteralPath "$ResultPath.progress" -Encoding UTF8 -Value $message
            Install-ZapretManagerRelease -Product $product -Tag $Tag
            $installed = (Get-ZapretManagerHomeState).Packages.$product
            $outcome.Message = "$product $($installed.Version) установлен."
        }
        { $_ -in 'AutoUpdateZapret', 'AutoUpdateTgWsProxy' } {
            $product = if ($Action -eq 'AutoUpdateZapret') { 'Zapret' } else { 'TgWsProxy' }
            Set-Content -LiteralPath "$ResultPath.progress" -Encoding UTF8 -Value "Обновляю $product. Проверяю SHA-256 файла…"
            if (Install-ZapretManagerRelease -Product $product -Tag $Tag -Automatic) {
                $installed = (Get-ZapretManagerHomeState).Packages.$product
                $outcome.Message = "$product обновлён до версии $($installed.Version)."
            } else {
                $outcome.Message = "Для $product нет подходящего автоматического обновления."
            }
        }
        'RemoveZapret' {
            Remove-ManagedZapret
            $outcome.Message = 'Zapret удалён. Резервная копия настроек сохранена.'
        }
        'RemoveTgWsProxy' {
            Remove-ManagedTgWsProxy
            $outcome.Message = 'TgWs Proxy удалён. Настройки Telegram сохранены.'
        }
        'SetDns' {
            if (-not $InterfaceIndex -or -not $Provider) { throw 'Сначала выберите сетевой адаптер и DNS.' }
            Import-Module (Join-Path $PSScriptRoot 'ZapretManager.Network.psm1') -ErrorAction Stop
            Set-ZapretDnsProvider -InterfaceIndex $InterfaceIndex -Provider $Provider | Out-Null
            $outcome.Message = 'Настройки DNS IPv4 применены.'
        }
        'VpnRefresh' {
            if (-not $VpnProfileId) { throw 'Выбери VPN-профиль.' }
            Import-Module (Join-Path $PSScriptRoot 'ZapretManager.VpnProfiles.psm1') -ErrorAction Stop
            Import-Module (Join-Path $PSScriptRoot 'ZapretManager.VpnConfig.psm1') -ErrorAction Stop
            Set-Content -LiteralPath "$ResultPath.progress" -Encoding UTF8 -Value 'Загружаю список VPN-серверов…'
            $resolved = Resolve-ZapretVpnServers -Link (Get-ZapretVpnProfileLink -Id $VpnProfileId)
            Save-ZapretVpnServers -Id $VpnProfileId -Servers $resolved.Servers
            $outcome.Servers = @(Get-ZapretVpnServers -Id $VpnProfileId)
            $outcome.Message = "Сохранено серверов: $($outcome.Servers.Count)."
            if ($resolved.Skipped -gt 0) {
                $outcome.Message += " Пропущено неподдерживаемых или лишних записей: $($resolved.Skipped)."
            }
        }
        'VpnPing' {
            if (-not $VpnProfileId) { throw 'Выбери VPN-профиль.' }
            Import-Module (Join-Path $PSScriptRoot 'ZapretManager.VpnProfiles.psm1') -ErrorAction Stop
            Import-Module (Join-Path $PSScriptRoot 'ZapretManager.VpnEngine.psm1') -ErrorAction Stop
            Import-Module (Join-Path $PSScriptRoot 'ZapretManager.VpnUrlLatency.psm1') -ErrorAction Stop
            Set-Content -LiteralPath "$ResultPath.progress" -Encoding UTF8 -Value 'Подготавливаю VPN-движки для проверки…'
            if ($VpnServerId) {
                $servers = @(Get-ZapretVpnServer -Id $VpnProfileId -ServerId $VpnServerId)
            } else {
                $servers = @(Get-ZapretVpnServers -Id $VpnProfileId -IncludeOutbound)
                if (-not $servers.Count) {
                    $link = Get-ZapretVpnProfileLink -Id $VpnProfileId
                    if ($link -match '^(?:https|yaml):') { throw 'Сначала загрузи список VPN-серверов.' }
                    Import-Module (Join-Path $PSScriptRoot 'ZapretManager.VpnConfig.psm1') -ErrorAction Stop
                    $servers = @((Resolve-ZapretVpnServers -Link $link).Servers)
                }
            }
            $outcome.Latencies = @(Invoke-ZapretVpnProbeEngines -Operation {
                param($Binaries)
                Measure-ZapretVpnUrlLatency -Servers $servers -Binaries $Binaries -OnProgress {
                    param($Completed, $Total)
                    Set-Content -LiteralPath "$ResultPath.progress" -Encoding UTF8 -Value "Проверяю HTTPS через VPN. Готово $Completed из $Total."
                }
            })
            $responsive = @($outcome.Latencies | Where-Object Status -eq 'Connected').Count
            $outcome.Message = "Сайт ответил через $responsive из $($outcome.Latencies.Count) VPN-серверов."
        }
        'VpnConnect' {
            if (-not $VpnProfileId) { throw 'Выбери VPN-профиль.' }
            Import-Module (Join-Path $PSScriptRoot 'ZapretManager.VpnProfiles.psm1') -ErrorAction Stop
            Import-Module (Join-Path $PSScriptRoot 'ZapretManager.VpnEngine.psm1') -ErrorAction Stop
            Set-Content -LiteralPath "$ResultPath.progress" -Encoding UTF8 -Value 'Подготавливаю VPN-движок и туннель…'
            if ($VpnServerId) {
                $server = Get-ZapretVpnServer -Id $VpnProfileId -ServerId $VpnServerId
            } else {
                $link = Get-ZapretVpnProfileLink -Id $VpnProfileId
                if ($link.StartsWith('https://', [StringComparison]::OrdinalIgnoreCase)) {
                    throw 'Сначала загрузи список серверов подписки и выбери сервер.'
                }
                Import-Module (Join-Path $PSScriptRoot 'ZapretManager.VpnConfig.psm1') -ErrorAction Stop
                $resolved = Resolve-ZapretVpnServers -Link $link
                $server = $resolved.Servers[0]
            }
            if ($null -eq $server) { throw 'Выбранный VPN-сервер не найден.' }
            $switched = Invoke-VpnWithZapretStopped {
                Start-ZapretManagedVpn -ProfileId $VpnProfileId -ServerId $server.Id -ServerName $server.Name -Outbound $server.Outbound
            }
            $outcome.Message = if ($switched) { 'Zapret остановлен. VPN-туннель запущен.' } else { 'VPN-туннель запущен.' }
        }
        'VpnDisconnect' {
            Import-Module (Join-Path $PSScriptRoot 'ZapretManager.VpnEngine.psm1') -ErrorAction Stop
            Stop-ZapretManagedVpn | Out-Null
            $outcome.Message = 'VPN-туннель отключён.'
        }
    }
} catch {
    $problem = $_.Exception.GetBaseException()
    $outcome = @{ Success = $false; Message = $null; Error = $problem.Message }
    if ($Action -eq 'StopZapretForExternalVpn' -and -not $machineLock -and $problem -is [TimeoutException]) {
        $outcome.RetryExternalVpnStop = $true
    }
} finally {
    if ($machineLock) { $machineLock.ReleaseMutex(); $machineLock.Dispose() }
    if ($locked) { $lock.ReleaseMutex() }
    if ($null -ne $lock) { $lock.Dispose() }
    $json = $outcome | ConvertTo-Json -Depth 5 -Compress
    $temporary = "$ResultPath.tmp"
    [IO.File]::WriteAllText($temporary, $json, [Text.UTF8Encoding]::new($false))
    [IO.File]::Move($temporary, $ResultPath)
}
if (-not $outcome.Success) { exit 1 }
