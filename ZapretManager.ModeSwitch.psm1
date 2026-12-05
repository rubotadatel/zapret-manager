Set-StrictMode -Version Latest
Import-Module (Join-Path $PSScriptRoot 'ZapretManager.Core.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'ZapretManager.Service.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'ZapretManager.Network.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'ZapretManager.VpnEngine.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'ZapretManager.VpnProfiles.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'ZapretManager.VpnConfig.psm1') -ErrorAction Stop

function Get-ExternalVpnForSwitch {
    param($Managed)
    if ($Managed.Running) { Get-ZapretVpnState -ExcludeInterfaceName $Managed.InterfaceName }
    else { Get-ZapretVpnState }
}

function Assert-ExternalVpnDisconnected {
    param($Managed)
    $external = Get-ExternalVpnForSwitch $Managed
    if ($external.Connected) { throw "Отключите сторонний VPN «$($external.Name)» в его приложении, затем повторите действие." }
}

function Get-PreviousVpnServer {
    param($Managed)
    try { return Get-ZapretVpnServer -Id $Managed.ProfileId -ServerId $Managed.ServerId } catch {
        # A single share link may have been connected without a cached server list.
        $link = Get-ZapretVpnProfileLink -Id $Managed.ProfileId
        if ($link -notmatch '^(vless|vmess|trojan|ss|hysteria2|hy2|tuic)://') { throw 'Сохранённый сервер больше недоступен.' }
        $servers = @( (Resolve-ZapretVpnServers -Link $link).Servers )
        if ($servers.Count -ne 1) { throw 'Сохранённый сервер больше недоступен.' }
        return $servers[0]
    }
}

function Invoke-ZapretWithVpnStopped {
    param([Parameter(Mandatory)][scriptblock]$Start)
    $vpn = Get-ZapretManagedVpnState
    Assert-ExternalVpnDisconnected $vpn
    if (-not $vpn.Running) { & $Start | Out-Null; return $false }

    # Capture the selected endpoint in memory only, using the regular validated profile reader.
    try { $server = Get-PreviousVpnServer $vpn } catch { $server = $null }
    try {
        $afterStop = Stop-ZapretManagedVpn
        if ($afterStop.Running) { throw 'Встроенный VPN продолжает работать.' }
        Assert-ExternalVpnDisconnected $afterStop
        & $Start | Out-Null
    } catch {
        $reason = $_.Exception.Message
        if ((Get-ZapretManagedVpnState).Running) { throw $reason }
        if ((Get-ZapretState).Running) { throw "$reason Служба Zapret работает, встроенный VPN отключён." }
        if (-not $server) { throw "$reason Встроенный VPN отключён. Для повторного подключения выберите VPN-сервер." }
        try {
            Assert-ZapretNoOtherEngine
            Start-ZapretManagedVpn -ProfileId $vpn.ProfileId -ServerId $vpn.ServerId -ServerName $vpn.ServerName -Outbound $server.Outbound | Out-Null
        } catch { throw "$reason Не удалось восстановить встроенный VPN. $($_.Exception.Message)" }
        throw "$reason Встроенный VPN подключён снова."
    }
    return $true
}

function Invoke-VpnWithZapretStopped {
    param([Parameter(Mandatory)][scriptblock]$Start)
    $vpn = Get-ZapretManagedVpnState
    if ($vpn.Running) { throw 'Встроенный VPN уже подключён.' }
    Assert-ExternalVpnDisconnected $vpn
    $previous = Get-ZapretState
    if ($previous.ServiceStatus -notin 'Missing', 'Running', 'Stopped') {
        throw 'Дождитесь завершения запуска или остановки службы Zapret.'
    }
    Assert-ZapretNoOtherEngine -AllowManaged
    if (-not $previous.Running) { & $Start | Out-Null; return $false }
    # Restart only the same SCM command if the new tunnel fails.
    Assert-ZapretTrustedServiceCommand $previous.ServiceCommand $previous.ActiveProfile
    try {
        Set-ZapretServiceRunning $false
        Assert-ZapretNoOtherEngine
        & $Start | Out-Null
    } catch {
        $reason = $_.Exception.Message
        $current = Get-ZapretState
        if ($current.Running) { throw $reason }
        try {
            $vpn = Get-ZapretManagedVpnState
            if ($vpn.Running) { throw 'Встроенный VPN уже работает.' }
            Assert-ExternalVpnDisconnected $vpn
            if ($current.ServiceStatus -ne 'Stopped' -or $current.ServiceCommand -cne $previous.ServiceCommand) {
                throw 'Во время переключения состояние или профиль службы изменились.'
            }
            Set-ZapretServiceRunning $true $previous.ActiveProfile
        } catch { throw "$reason Не удалось восстановить Zapret. $($_.Exception.Message)" }
        throw "$reason Прежний профиль Zapret запущен снова."
    }
    return $true
}

function Stop-ZapretForExternalVpn {
    $external = Get-ExternalVpnForSwitch (Get-ZapretManagedVpnState)
    if (-not $external.Connected) { return $false }
    $state = Get-ZapretState
    if (-not $state.Running) { return $false }
    Assert-ZapretTrustedServiceCommand $state.ServiceCommand $state.ActiveProfile
    Set-ZapretServiceRunning $false
    return $true
}

Export-ModuleMember -Function Invoke-ZapretWithVpnStopped, Invoke-VpnWithZapretStopped, Stop-ZapretForExternalVpn
