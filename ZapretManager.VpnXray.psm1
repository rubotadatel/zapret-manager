Set-StrictMode -Version 2.0

function Get-XrayOption {
    param($Data, [string]$Name)

    if ($Data -is [Collections.IDictionary]) { return $Data[$Name] }
    if ($Data -is [pscustomobject]) {
        $property = $Data.PSObject.Properties[$Name]
        if ($null -ne $property) { $property.Value }
    }
}

function Get-XrayText {
    param($Value, [int]$Maximum = 2048)

    if ($null -eq $Value) { return '' }
    if ($Value -isnot [string] -or $Value.Length -gt $Maximum -or $Value -match '[\x00-\x1f\x7f]') {
        throw 'Некорректный текстовый параметр Xray.'
    }
    $Value
}

function Get-XrayHost {
    param($Value)

    $text = Get-XrayText $Value 253
    if (-not $text -or $text -match '[\x00-\x20/\\@?#%]') {
        throw 'Некорректный адрес сервера Xray.'
    }
    $address = $null
    if ([Net.IPAddress]::TryParse($text.Trim('[', ']'), [ref]$address)) {
        return $address.ToString()
    }
    try { $text = [Globalization.IdnMapping]::new().GetAscii($text) }
    catch { throw 'Некорректное доменное имя сервера Xray.' }
    if ([Uri]::CheckHostName($text) -ne [UriHostNameType]::Dns) {
        throw 'Некорректное доменное имя сервера Xray.'
    }
    $text
}

function Get-XrayFingerprint {
    param($Value)

    $name = (Get-XrayText $Value 32).ToLowerInvariant()
    if (-not $name) { return 'chrome' }
    if ($name -notin 'chrome', 'firefox', 'safari', 'edge', 'ios', 'android', '360', 'qq', 'random', 'randomized') {
        throw 'Отпечаток TLS не поддерживается сборкой Xray.'
    }
    $name
}

function New-XrayTransportSecurity {
    param($Tls, [string]$Transport)

    if ((Get-XrayOption $Tls 'enabled') -ne $true) {
        throw 'Для этого профиля Xray требуется TLS или REALITY.'
    }
    $reality = Get-XrayOption $Tls 'reality'
    $utls = Get-XrayOption $Tls 'utls'
    $fingerprint = Get-XrayFingerprint (Get-XrayOption $utls 'fingerprint')
    $serverName = Get-XrayText (Get-XrayOption $Tls 'server_name') 253
    if ($serverName) { $serverName = Get-XrayHost $serverName }
    if ((Get-XrayOption $reality 'enabled') -eq $true) {
        if ($Transport -ne 'xhttp') { throw 'REALITY требует транспорт XHTTP в этой сборке.' }
        $key = Get-XrayText (Get-XrayOption $reality 'public_key') 44
        $shortId = Get-XrayText (Get-XrayOption $reality 'short_id') 16
        if ($key -cnotmatch '^[a-zA-Z0-9_-]{43}=?$' -or $shortId -notmatch '^(?:[a-fA-F0-9]{2}){0,8}$') {
            throw 'Проверь публичный ключ и короткий идентификатор REALITY.'
        }
        $settings = @{
            serverName = $serverName
            fingerprint = $fingerprint
            password = $key.TrimEnd('=')
            shortId = $shortId.ToLowerInvariant()
        }
        $spiderPath = Get-XrayText (Get-XrayOption $reality 'spider_x')
        if ($spiderPath) {
            if (-not $spiderPath.StartsWith('/')) { throw 'Путь REALITY должен начинаться с /.' }
            $settings.spiderX = $spiderPath
        }
        return @{ security = 'reality'; realitySettings = $settings }
    }

    if ((Get-XrayOption $Tls 'insecure') -eq $true) {
        throw 'Профиль Xray должен проверять сертификат TLS.'
    }
    $settings = @{ fingerprint = $fingerprint }
    if ($serverName) { $settings.serverName = $serverName }
    $alpn = @(Get-XrayOption $Tls 'alpn' | Where-Object { $null -ne $_ })
    if ($alpn.Count -gt 0) {
        if ($alpn.Count -gt 10 -or ($alpn | Where-Object { $_ -isnot [string] -or $_ -notmatch '^[A-Za-z0-9./_-]{1,32}$' })) {
            throw 'Некорректный список TLS ALPN.'
        }
        $settings.alpn = $alpn
    }
    @{ security = 'tls'; tlsSettings = $settings }
}

function Get-XrayExtraSettings {
    param($Data)

    if ($null -eq $Data) { return }
    if ($Data -is [Collections.IDictionary]) { $fields = @($Data.Keys) }
    elseif ($Data -is [pscustomobject]) { $fields = @($Data.PSObject.Properties.Name) }
    else { throw 'Дополнительные настройки XHTTP должны быть объектом.' }
    $result = @{}
    foreach ($name in $fields) {
        $value = Get-XrayOption $Data $name
        switch -CaseSensitive ($name) {
            { $_ -in 'noGRPCHeader', 'noSSEHeader' } {
                if ($value -isnot [bool]) { throw 'Некорректный переключатель XHTTP.' }
            }
            { $_ -in 'xPaddingBytes', 'scMaxEachPostBytes', 'scMinPostsIntervalMs', 'scStreamUpServerSecs' } {
                if ($value -isnot [int] -and $value -isnot [long] -and $value -isnot [string]) {
                    throw 'Некорректное числовое значение XHTTP.'
                }
                if ([string]$value -notmatch '^[0-9]{1,8}(?:-[0-9]{1,8})?$') { throw 'Некорректный диапазон XHTTP.' }
                if ($value -is [long] -and $value -le [int]::MaxValue) { $value = [int]$value }
            }
            'scMaxBufferedPosts' {
                if (($value -isnot [int] -and $value -isnot [long]) -or $value -lt 1 -or $value -gt 1024) {
                    throw 'Некорректный лимит очереди XHTTP.'
                }
                $value = [int]$value
            }
            default { throw 'Профиль XHTTP содержит неподдерживаемые дополнительные настройки.' }
        }
        $result[$name] = $value
    }
    if ($result.Count -gt 0) { $result }
}

function New-ZapretXrayVpnConfiguration {
    [CmdletBinding(DefaultParameterSetName = 'Tunnel')]
    param(
        [Parameter(Mandatory)][object]$Outbound,
        [Parameter(Mandatory, ParameterSetName = 'Probe')][ValidateRange(1024, 65535)][int]$LoopbackPort,
        [Parameter(Mandatory, ParameterSetName = 'Probe')][ValidatePattern('^[A-Za-z0-9._-]{1,128}$')][string]$Username,
        [Parameter(Mandatory, ParameterSetName = 'Probe')][ValidatePattern('^[A-Za-z0-9._-]{1,128}$')][string]$Password
    )

    if ((Get-XrayOption $Outbound 'type') -cne 'vless') { throw 'Этот режим Xray принимает профили VLESS.' }
    $server = Get-XrayHost (Get-XrayOption $Outbound 'server')
    $port = 0
    if (-not [int]::TryParse([string](Get-XrayOption $Outbound 'server_port'), [ref]$port) -or $port -lt 1 -or $port -gt 65535) {
        throw 'Порт сервера Xray должен быть от 1 до 65535.'
    }
    $id = [guid]::Empty
    if (-not [guid]::TryParseExact((Get-XrayText (Get-XrayOption $Outbound 'uuid') 36), 'D', [ref]$id)) {
        throw 'В профиле Xray отсутствует корректный UUID.'
    }
    $encryption = Get-XrayText (Get-XrayOption $Outbound 'encryption') 8000
    if (-not $encryption) { $encryption = 'none' }
    if ($encryption -cne 'none' -and $encryption -cnotmatch '^mlkem768x25519plus\.(?:native|xorpub|random)\.(?:0rtt|1rtt)\.[A-Za-z0-9_-]+(?:\.[A-Za-z0-9_-]+)*$') {
        throw 'Этот режим шифрования VLESS не поддерживается Xray.'
    }
    $flow = Get-XrayText (Get-XrayOption $Outbound 'flow') 32
    if ($flow -cnotin '', 'xtls-rprx-vision', 'xtls-rprx-vision-udp443') {
        throw 'Некорректный режим потока VLESS.'
    }

    $transport = Get-XrayOption $Outbound 'transport'
    $type = Get-XrayOption $transport 'type'
    if ($type -cnotin 'xhttp', 'ws') { throw 'Этот режим Xray принимает XHTTP и WebSocket.' }
    $path = Get-XrayText (Get-XrayOption $transport 'path')
    if (-not $path) { $path = '/' }
    if (-not $path.StartsWith('/')) { throw 'Путь транспорта Xray должен начинаться с /.' }
    $hostValue = Get-XrayOption $transport 'host'
    if (-not $hostValue -and $type -eq 'ws') {
        $hostValue = Get-XrayOption (Get-XrayOption $transport 'headers') 'Host'
    }
    $hostHeader = Get-XrayText $hostValue 260
    if ($hostHeader -and $hostHeader -notmatch '^(?:[a-zA-Z0-9.-]+|\[[a-fA-F0-9:]+\])(?::[0-9]{1,5})?$') {
        throw 'Некорректный HTTP Host транспорта Xray.'
    }
    $transportSettings = @{ path = $path }
    if ($hostHeader) { $transportSettings.host = $hostHeader }
    $streamSettings = New-XrayTransportSecurity (Get-XrayOption $Outbound 'tls') $type
    $streamSettings.network = $type
    if ($type -eq 'xhttp') {
        $mode = Get-XrayText (Get-XrayOption $transport 'mode') 16
        if (-not $mode) { $mode = 'auto' }
        if ($mode -cnotin 'auto', 'packet-up', 'stream-up', 'stream-one') { throw 'Неизвестный режим XHTTP.' }
        $transportSettings.mode = $mode
        $extra = Get-XrayExtraSettings (Get-XrayOption $transport 'extra')
        if ($extra) { $transportSettings.extra = $extra }
        $streamSettings.xhttpSettings = $transportSettings
    } else {
        $streamSettings.wsSettings = $transportSettings
    }

    $configuration = @{
        log = @{ loglevel = 'none' }
        outbounds = @(@{
            protocol = 'vless'
            settings = @{ address = $server; port = $port; id = $id.ToString('D'); encryption = $encryption; flow = $flow }
            streamSettings = $streamSettings
        })
    }
    if ($PSCmdlet.ParameterSetName -eq 'Probe') {
        $inbound = @{
            protocol = 'socks'; tag = 'probe'
            listen = '127.0.0.1'
            port = $LoopbackPort
            settings = @{ auth = 'password'; accounts = @(@{ user = $Username; pass = $Password }); udp = $false }
        }
        $configuration.outbounds[0].tag = 'vpn'
        $configuration.routing = @{
            domainStrategy = 'AsIs'
            rules = @(@{ type = 'field'; inboundTag = @('probe'); outboundTag = 'vpn' })
        }
    } else {
        $inbound = @{
            protocol = 'tun'
            settings = @{
                name = 'ZapretManagerVPN'
                desc = 'Zapret Manager'
                mtu = 1500
                gateway = @('172.31.255.1/30', 'fd54:5a50:4d00::1/126')
                dns = @('1.1.1.1', '2606:4700:4700::1111')
                autoSystemRoutingTable = @('0.0.0.0/1', '128.0.0.0/1', '::/1', '8000::/1')
                autoOutboundsInterface = 'auto'
                autoSystemWfpBlockLeak = @('dns', 'misconfigtun')
            }
        }
    }
    $configuration.inbounds = @($inbound)
    $configuration
}

Export-ModuleMember -Function New-ZapretXrayVpnConfiguration
