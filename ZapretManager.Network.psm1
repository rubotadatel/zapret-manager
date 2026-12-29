Set-StrictMode -Version 2.0

function Get-BestRoutesByPrefix {
    param([object[]]$Routes)

    $Routes | Where-Object { $_.State -notin 'Dead', 'Invalid' } |
        Group-Object DestinationPrefix | ForEach-Object {
            $_.Group | Sort-Object {
                [int]$_.RouteMetric + [int]$_.InterfaceMetric
            } | Select-Object -First 1
        }
}

function Get-ZapretVpnState {
    [CmdletBinding()]
    param([string]$ExcludeInterfaceName)

    $adapters = @{}
    $excludedIndexes = [Collections.Generic.HashSet[int]]::new()
    $routes = @()
    $inspectionFailed = $false
    try {
        foreach ($adapter in (Get-NetAdapter -IncludeHidden -ErrorAction Stop)) {
            if ($ExcludeInterfaceName -and [string]::Equals(
                    $adapter.Name, $ExcludeInterfaceName, [StringComparison]::OrdinalIgnoreCase)) {
                [void]$excludedIndexes.Add([int]$adapter.ifIndex)
                continue
            }
            if ($adapter.Status -eq 'Up' -and -not $adapter.HardwareInterface) {
                $adapters[[int]$adapter.ifIndex] = $adapter
            }
        }
        if ($adapters.Count) {
            $prefixes = @('0.0.0.0/0', '0.0.0.0/1', '128.0.0.0/1', '::/0', '::/1', '8000::/1')
            $routeErrors = @()
            $routes = @(Get-NetRoute -DestinationPrefix $prefixes -ErrorAction SilentlyContinue -ErrorVariable +routeErrors |
                Where-Object { -not $excludedIndexes.Contains([int]$_.InterfaceIndex) })
            if ($routeErrors | Where-Object { $_.CategoryInfo.Category -ne 'ObjectNotFound' }) { $inspectionFailed = $true }
        }
    } catch {
        $inspectionFailed = $true
        Write-Verbose "Could not inspect tunnel routes. $($_.Exception.Message)"
    }

    $vpnPattern = '(?i)vpn|wireguard|wintun|sing[- ]?tun|tun2socks|tap[- ]windows|tunnel|anyconnect|globalprotect|fortinet|nordlynx|tailscale|warp'
    $excludedPattern = '(?i)virtualbox|hyper[- ]?v|vmware|docker|teredo|isatap|6to4|wan miniport'
    foreach ($route in (Get-BestRoutesByPrefix $routes)) {
        $index = [int]$route.InterfaceIndex
        if (-not $adapters.ContainsKey($index)) { continue }
        $adapter = $adapters[$index]
        $signature = "$($adapter.Name) $($adapter.InterfaceDescription)"
        if ($signature -match $vpnPattern -and $signature -notmatch $excludedPattern) {
            return [pscustomobject]@{ Connected = $true; Name = $adapter.Name; InterfaceIndex = $index }
        }
    }

    # A split tunnel may use /2 or more specific routes, leaving /0 and /1
    # to Ethernet. Ask Windows about the numeric HTTPS fallback destination.
    # This is a local route lookup only, with no DNS or outgoing connection.
    $tunnels = @{}
    foreach ($index in $adapters.Keys) {
        $adapter = $adapters[$index]
        $signature = "$($adapter.Name) $($adapter.InterfaceDescription)"
        if ($signature -match $vpnPattern -and $signature -notmatch $excludedPattern) { $tunnels[$index] = $adapter }
    }
    if ($tunnels.Count) {
        try {
            $routed = Find-NetRoute -RemoteIPAddress '1.1.1.1' -ErrorAction Stop |
                Where-Object { $_.PSObject.Properties['DestinationPrefix'] } | Select-Object -First 1
            if ($routed -and $tunnels.ContainsKey([int]$routed.InterfaceIndex)) {
                $adapter = $tunnels[[int]$routed.InterfaceIndex]
                return [pscustomobject]@{ Connected=$true; Name=$adapter.Name; InterfaceIndex=[int]$adapter.ifIndex }
            }
        } catch { Write-Verbose 'The optional VPN route lookup is unavailable.' }
    }

    # Windows native VPN connections can intentionally leave the default route on Ethernet or Wi-Fi.
    if (Get-Command Get-VpnConnection -ErrorAction SilentlyContinue) {
        try {
            $connection = @(Get-VpnConnection -ErrorAction Stop) +
                @(Get-VpnConnection -AllUserConnection -ErrorAction Stop) |
                Where-Object {
                    $_.ConnectionStatus -eq 'Connected' -and (-not $ExcludeInterfaceName -or -not [string]::Equals(
                        $_.Name, $ExcludeInterfaceName, [StringComparison]::OrdinalIgnoreCase))
                } | Select-Object -First 1
            if ($null -ne $connection) {
                return [pscustomobject]@{ Connected = $true; Name = $connection.Name; InterfaceIndex = $null }
            }
        } catch {
            $inspectionFailed = $true
            Write-Verbose "Could not inspect Windows VPN connections. $($_.Exception.Message)"
        }
    }

    if ($inspectionFailed) { throw 'Windows не смогла проверить VPN-подключения. Повторите попытку после восстановления сетевых служб.' }
    [pscustomobject]@{ Connected = $false; Name = ''; InterfaceIndex = $null }
}

function Get-DnsProviders {
    [pscustomobject]@{ Id = 'Automatic'; Name = 'Автоматически (DHCP)'; Addresses = [string[]]@() }
    [pscustomobject]@{ Id = 'Google'; Name = 'Google Public DNS'; Addresses = [string[]]@('8.8.8.8', '8.8.4.4') }
    [pscustomobject]@{ Id = 'Cloudflare'; Name = 'Cloudflare'; Addresses = [string[]]@('1.1.1.1', '1.0.0.1') }
    [pscustomobject]@{ Id = 'Yandex'; Name = 'Яндекс DNS (базовый)'; Addresses = [string[]]@('77.88.8.8', '77.88.8.1') }
}

function Get-Ipv4DnsSettings {
    param($Adapter)

    $index = [int]$Adapter.ifIndex
    $entry = Get-DnsClientServerAddress -InterfaceIndex $index -AddressFamily IPv4 -ErrorAction Stop
    $registryPath = 'HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters\Interfaces'
    $guid = ([guid]$Adapter.InterfaceGuid).ToString('B')
    $adapterKey = Get-Item -LiteralPath (Join-Path $registryPath $guid) -ErrorAction Stop
    try {
        $raw = [string]$adapterKey.GetValue('NameServer', '')
    } finally {
        $adapterKey.Dispose()
    }

    $manualServers = @(($raw -split '[\s,;]+') | Where-Object { $_ })
    $mode = if ($manualServers.Count) { 'Manual' } else { 'Automatic' }
    $provider = if ($manualServers.Count) { 'Custom' } else { 'Automatic' }
    if ($mode -eq 'Manual') {
        foreach ($server in $manualServers) {
            [Net.IPAddress]$ip = $null
            if (-not [Net.IPAddress]::TryParse($server, [ref]$ip) -or $ip.AddressFamily -ne 'InterNetwork') {
                $mode = 'Unknown'
                break
            }
        }
        $known = Get-DnsProviders | Where-Object { ($_.Addresses -join ',') -eq ($manualServers -join ',') } |
            Select-Object -First 1
        if ($known) { $provider = $known.Id }
    }
    [pscustomobject]@{
        InterfaceIndex = $index
        Name = $Adapter.Name
        Addresses = [string[]]@($entry.ServerAddresses | Where-Object { $_ })
        Mode = $mode
        Provider = $provider
        ManualServers = [string[]]$manualServers
    }
}

function Get-ZapretDnsState {
    [CmdletBinding()]
    param()

    $physical = @(Get-NetAdapter -Physical -ErrorAction Stop | Where-Object Status -eq 'Up')
    $physicalIndexes = @($physical | ForEach-Object ifIndex)
    $physicalRoutes = @(Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue |
        Where-Object { $_.InterfaceIndex -in $physicalIndexes })
    $defaultRoute = Get-BestRoutesByPrefix $physicalRoutes
    $adapters = @(foreach ($adapter in $physical) {
        try {
            $ipv4 = Get-Ipv4DnsSettings $adapter
            [pscustomobject]@{
                InterfaceIndex = $ipv4.InterfaceIndex
                Name = $ipv4.Name
                Addresses = $ipv4.Addresses
                Mode = $ipv4.Mode
                Provider = $ipv4.Provider
                IsDefault = $null -ne $defaultRoute -and $defaultRoute.InterfaceIndex -eq $ipv4.InterfaceIndex
            }
        } catch {
            Write-Verbose "Could not read DNS for $($adapter.Name). $($_.Exception.Message)"
        }
    })

    [pscustomobject]@{
        Adapters = @($adapters | Sort-Object @{ Expression = 'IsDefault'; Descending = $true }, Name)
        Providers = @(Get-DnsProviders)
    }
}

function Invoke-Ipv4DnsCommand {
    param([string[]]$Arguments)

    $netsh = Join-Path $env:SystemRoot 'System32\netsh.exe'
    $output = & $netsh interface ipv4 @Arguments
    if ($LASTEXITCODE -ne 0) {
        throw "netsh could not change IPv4 DNS. $($output -join ' ')"
    }
}

function Set-Ipv4DnsSettings {
    param([int]$Index, [string]$Mode, [string[]]$Servers, [string]$Register)

    if ($Mode -eq 'Automatic') {
        Invoke-Ipv4DnsCommand @('set', 'dnsservers', "name=$Index", 'source=dhcp', "register=$Register")
        return
    }

    $first = if ($Servers.Count) { $Servers[0] } else { 'none' }
    Invoke-Ipv4DnsCommand @('set', 'dnsservers', "name=$Index", 'source=static', "address=$first", "register=$Register", 'validate=no')
    for ($position = 1; $position -lt $Servers.Count; $position++) {
        Invoke-Ipv4DnsCommand @('add', 'dnsservers', "name=$Index", "address=$($Servers[$position])", "index=$($position + 1)", 'validate=no')
    }
}

function Set-ZapretDnsProvider {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][ValidateRange(1, 2147483647)][int]$InterfaceIndex,
        [Parameter(Mandatory)][ValidateSet('Automatic', 'Google', 'Cloudflare', 'Yandex')][string]$Provider
    )

    $adapter = Get-NetAdapter -Physical -ErrorAction Stop |
        Where-Object { $_.ifIndex -eq $InterfaceIndex -and $_.Status -eq 'Up' } | Select-Object -First 1
    if (-not $adapter) { throw 'Выбранный физический адаптер больше не подключён.' }
    $original = Get-Ipv4DnsSettings $adapter
    if ($original.Mode -eq 'Unknown') { throw 'Не удалось определить исходный режим IPv4 DNS.' }

    $preset = Get-DnsProviders | Where-Object Id -eq $Provider
    if (-not $PSCmdlet.ShouldProcess($adapter.Name, "IPv4 DNS: $($preset.Name)")) { return }
    $principal = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw 'Для изменения IPv4 DNS нужны права администратора.'
    }

    $client = Get-DnsClient -InterfaceIndex $InterfaceIndex -ErrorAction Stop
    $register = if (-not $client.RegisterThisConnectionsAddress) { 'none' } elseif ($client.UseSuffixWhenRegistering) { 'both' } else { 'primary' }
    $mode = if ($Provider -eq 'Automatic') { 'Automatic' } else { 'Manual' }
    try {
        Set-Ipv4DnsSettings $InterfaceIndex $mode $preset.Addresses $register
        $actual = Get-Ipv4DnsSettings $adapter
        if ($actual.Mode -ne $mode -or ($mode -eq 'Manual' -and
                ($actual.Addresses -join ',') -ne ($preset.Addresses -join ','))) {
            throw 'Windows не применила выбранный список IPv4 DNS.'
        }
    } catch {
        $errorMessage = $_.Exception.Message
        try {
            Set-Ipv4DnsSettings $InterfaceIndex $original.Mode $original.ManualServers $register
        } catch {
            throw "$errorMessage Не удалось восстановить прежние IPv4 DNS. $($_.Exception.Message)"
        }
        throw $errorMessage
    }

    try {
        Clear-DnsClientCache -ErrorAction Stop
    } catch {
        Write-Verbose "Could not flush the DNS cache. $($_.Exception.Message)"
    }
    $actual
}

Export-ModuleMember -Function Get-ZapretVpnState, Get-ZapretDnsState, Set-ZapretDnsProvider
