Set-StrictMode -Version 2.0

$script:protocolNames = @{
    vless = 'VLESS'; vmess = 'VMess'; trojan = 'Trojan'; ss = 'Shadowsocks'
    hysteria2 = 'Hysteria2'; tuic = 'TUIC'
}
$script:shareLinkPattern = '(?i)^(vless|vmess|trojan|ss|hysteria2|hy2|tuic)://'
$script:utf8 = [Text.UTF8Encoding]::new($false, $true)

function ConvertFrom-ShareBase64 {
    param([string]$Text)

    $value = ($Text -replace '\s', '').Replace('-', '+').Replace('_', '/').TrimEnd('=')
    if (-not $value -or $value -notmatch '^[a-zA-Z0-9+/]+$' -or ($value.Length % 4) -eq 1) {
        throw 'Некорректное поле Base64.'
    }
    $value += '=' * ((4 - $value.Length % 4) % 4)
    try { $script:utf8.GetString([Convert]::FromBase64String($value)) }
    catch { throw 'Некорректное поле Base64.' }
}

function ConvertFrom-ShareText {
    param([string]$Text)

    try { $value = [Uri]::UnescapeDataString($Text) }
    catch { throw 'Некорректная кодировка параметров ссылки.' }
    if ($value -match '[\x00-\x1f\x7f]') { throw 'Ссылка содержит управляющие символы.' }
    $value
}

function Read-ShareQuery {
    param([string]$Text)

    $result = @{}
    foreach ($part in ($Text -split '&')) {
        if (-not $part) { continue }
        $pair = $part -split '=', 2
        $name = ConvertFrom-ShareText $pair[0]
        if ($name -notmatch '^[a-zA-Z0-9_-]+$') { continue }
        $value = if ($pair.Count -gt 1) { ConvertFrom-ShareText $pair[1] } else { '' }
        if ($result.ContainsKey($name) -and $result[$name] -cne $value) {
            throw 'В ссылке есть противоречащие друг другу параметры.'
        }
        $result[$name] = $value
    }
    $result
}

function Get-VpnHostName {
    param([string]$Value)

    $hostName = $Value.Trim('[', ']')
    if ($hostName -notmatch '^[^\x00-\x20\x7f/\\@?#%]+$') { throw 'Адрес сервера некорректен.' }
    $ip = $null
    if ([Net.IPAddress]::TryParse($hostName, [ref]$ip)) { return $ip.ToString() }
    try { $ascii = [Globalization.IdnMapping]::new().GetAscii($hostName) }
    catch { throw 'Адрес сервера некорректен.' }
    if ([Uri]::CheckHostName($ascii) -ne [UriHostNameType]::Dns) { throw 'Адрес сервера некорректен.' }
    $ascii
}

function Get-VpnPort {
    param([string]$Value)

    $number = 0
    if (-not [int]::TryParse($Value, [ref]$number) -or $number -lt 1 -or $number -gt 65535) {
        throw 'Порт VPN-сервера должен быть от 1 до 65535.'
    }
    $number
}

function Get-VpnUuid {
    param([string]$Value)

    $identifier = [guid]::Empty
    if (-not [guid]::TryParseExact($Value, 'D', [ref]$identifier)) { throw 'В ссылке должен быть корректный UUID.' }
    $identifier.ToString('D')
}

function Get-VpnPassword {
    param([string]$Value)

    if (-not $Value -or $Value.Length -gt 1024 -or $Value -match '[\x00-\x1f\x7f]') {
        throw 'В профиле отсутствует корректный пароль.'
    }
    $Value
}

function Read-ShareAuthority {
    param([string]$Authority)

    if ($Authority -notmatch '^(?<server>\[[^\]]+\]|[^:/@\s]+)(?::(?<port>[0-9]+))?/?$') {
        throw 'В ссылке должен быть адрес сервера с портом.'
    }
    $server = Get-VpnHostName $Matches['server']
    $port = if ($Matches.ContainsKey('port')) { Get-VpnPort $Matches['port'] } else { 443 }
    @{ server = $server; server_port = $port }
}

function New-ShareTls {
    param([hashtable]$Query, [string]$Security, [bool]$Required, [switch]$UseXray)

    if (-not $Security -and -not $Required) { return }
    if ($Security -notin '', 'none', 'tls', 'reality') { throw 'Этот режим шифрования транспорта пока не поддерживается.' }
    if ($Security -eq 'none' -and -not $Required) { return }
    if ($Query['pinSHA256']) { throw 'Эта ссылка использует специальную привязку сертификата.' }
    $tls = @{ enabled = $true }
    $sni = @($Query['sni'], $Query['servername'], $Query['peer']) | Where-Object { $_ } | Select-Object -First 1
    if ($sni) { $tls.server_name = Get-VpnHostName $sni }
    if ($Query['allowInsecure'] -in '1', 'true' -or $Query['insecure'] -in '1', 'true') { $tls.insecure = $true }
    if ($Query['alpn']) {
        $alpn = @($Query['alpn'] -split ',' | ForEach-Object { $_.Trim() })
        if ($alpn | Where-Object { $_ -notmatch '^[a-zA-Z0-9/._-]{1,32}$' }) {
            throw 'Некорректное значение TLS ALPN.'
        }
        $tls.alpn = $alpn
    }
    $fingerprint = $Query['fp']
    if ($Security -eq 'reality') {
        $shortId = [string]$Query['sid']
        if ($Query['pbk'] -notmatch '^[a-zA-Z0-9_-]{43}=?$' -or $shortId -notmatch '^(?:[a-fA-F0-9]{2}){0,8}$') {
            throw 'Проверь публичный ключ и короткий идентификатор REALITY.'
        }
        $tls.reality = @{
            enabled = $true; public_key = $Query['pbk'].TrimEnd('=')
            short_id = $shortId.ToLowerInvariant()
        }
        if ($UseXray -and $Query['spx']) {
            if (-not $Query['spx'].StartsWith('/') -or $Query['spx'].Length -gt 2048) {
                throw 'Некорректный путь REALITY.'
            }
            $tls.reality.spider_x = $Query['spx']
        }
        if (-not $fingerprint) { $fingerprint = 'chrome' }
    }
    if ($fingerprint -and $fingerprint -notin 'none', 'disabled') {
        if ($fingerprint -notmatch '^[a-z0-9_-]{1,24}$') { throw 'Некорректный отпечаток TLS.' }
        $tls.utls = @{ enabled = $true; fingerprint = $fingerprint.ToLowerInvariant() }
    }
    $tls
}

function New-ShareTransport {
    param([hashtable]$Query, [switch]$UseXray)

    $network = ([string]$Query['type']).ToLowerInvariant()
    if ($network -eq 'splithttp') { $network = 'xhttp' }
    if ($UseXray -and $network -notin 'xhttp', 'ws') {
        throw 'Сборка Xray принимает VLESS с транспортом XHTTP или WebSocket.'
    }
    if ($network -in '', 'none', 'tcp', 'raw') {
        if ($Query['headerType'] -and $Query['headerType'] -ne 'none') {
            throw 'Профиль использует нестандартный TCP-заголовок.'
        }
        return
    }
    if ($network -eq 'h2') { $network = 'http' }
    if (($network -notin 'ws', 'grpc', 'http', 'httpupgrade', 'quic', 'xhttp') -or
        ($network -eq 'xhttp' -and -not $UseXray)) {
        throw 'Этот транспорт VPN-сервера не поддерживается.'
    }
    $transport = @{ type = $network }
    if ($network -eq 'grpc') {
        if ($Query['mode'] -and $Query['mode'] -notin 'gun', 'none') { throw 'Этот вариант gRPC не поддерживается.' }
        $transport.service_name = [string]$Query['serviceName']
        return $transport
    }
    if ($network -eq 'quic') {
        if (($Query['quicSecurity'] -and $Query['quicSecurity'] -ne 'none') -or $Query['key']) {
            throw 'Этот вариант QUIC не поддерживается.'
        }
        return $transport
    }
    $path = [string]$Query['path']
    if (-not $path) { $path = '/' }
    if (-not $path.StartsWith('/')) { $path = '/' + $path }
    if ($network -eq 'ws' -and -not $UseXray -and $path -match '^(?<path>[^?]+)\?ed=(?<length>[0-9]{1,5})$') {
        $path = $Matches['path']
        $transport.max_early_data = [int]$Matches['length']
        $transport.early_data_header_name = 'Sec-WebSocket-Protocol'
    }
    $transport.path = $path
    if ($Query['host']) {
        if ($Query['host'] -match '[\x00-\x20\x7f]') { throw 'Некорректный заголовок Host.' }
        switch ($network) {
            'ws' { $transport.headers = @{ Host = $Query['host'] } }
            'http' { $transport.host = @($Query['host'] -split ',') }
            'httpupgrade' { $transport.host = $Query['host'] }
            'xhttp' { $transport.host = $Query['host'] }
        }
    }
    if ($network -eq 'xhttp') {
        if ($Query['mode']) {
            if ($Query['mode'] -cnotin 'auto', 'packet-up', 'stream-up', 'stream-one') {
                throw 'Неизвестный режим XHTTP.'
            }
            $transport.mode = $Query['mode']
        }
        if ($Query['extra']) {
            if ($Query['extra'].Length -gt 4096) { throw 'Слишком большой набор настроек XHTTP.' }
            try { $extra = ConvertFrom-Json -InputObject $Query['extra'] -ErrorAction Stop }
            catch { throw 'Не удалось прочитать дополнительные настройки XHTTP.' }
            if ($extra -isnot [pscustomobject]) { throw 'Дополнительные настройки XHTTP должны быть объектом.' }
            $transport.extra = $extra
        }
    }
    $transport
}

function Get-ShareField {
    param($Object, [string]$Key)
    $property = $Object.PSObject.Properties[$Key]
    if ($null -ne $property) { [string]$property.Value }
}

function New-VmessShare {
    param([string]$Payload, [string]$Name)

    try { $settings = ConvertFrom-ShareBase64 $Payload | ConvertFrom-Json -ErrorAction Stop }
    catch { throw 'Не удалось разобрать ссылку VMess.' }
    if ($null -eq $settings -or $settings -is [array] -or $settings -is [string]) {
        throw 'Не удалось разобрать ссылку VMess.'
    }
    $configuration = @{
        type = 'vmess'
        server = Get-VpnHostName (Get-ShareField $settings 'add')
        server_port = Get-VpnPort (Get-ShareField $settings 'port')
        uuid = Get-VpnUuid (Get-ShareField $settings 'id')
        security = Get-ShareField $settings 'scy'
    }
    $configuration.security = if ($configuration.security) { $configuration.security.ToLowerInvariant() } else { 'auto' }
    if ($configuration.security -notin 'auto', 'none', 'zero', 'aes-128-gcm', 'aes-128-ctr', 'chacha20-poly1305') {
        throw 'Этот режим шифрования VMess не поддерживается.'
    }
    $alterId = Get-ShareField $settings 'aid'
    if ($alterId) {
        $number = 0
        if (-not [int]::TryParse($alterId, [ref]$number) -or $number -lt 0 -or $number -gt 65535) {
            throw 'Некорректный идентификатор VMess.'
        }
        $configuration.alter_id = $number
    }
    $query = @{
        type = Get-ShareField $settings 'net'; headerType = Get-ShareField $settings 'type'
        host = Get-ShareField $settings 'host'; path = Get-ShareField $settings 'path'
        sni = Get-ShareField $settings 'sni'; alpn = Get-ShareField $settings 'alpn'; fp = Get-ShareField $settings 'fp'
        allowInsecure = Get-ShareField $settings 'allowInsecure'
    }
    if ($query.type -eq 'grpc') { $query.serviceName = $query.path }
    $transport = New-ShareTransport $query
    if ($transport) { $configuration.transport = $transport }
    $tls = New-ShareTls $query (Get-ShareField $settings 'tls') $false
    if ($tls) { $configuration.tls = $tls }
    if (-not $Name) { $Name = Get-ShareField $settings 'ps' }
    @{ Name = $Name; Protocol = $script:protocolNames.vmess; Outbound = $configuration }
}

function ConvertTo-ZapretVpnServer {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Link)

    $fragment = $Link -split '#', 2
    $address = $fragment[0]
    if ($Link.Length -gt 8192 -or $address -notmatch $script:shareLinkPattern -or $address -match '[\x00-\x20\x7f]') {
        throw 'Ссылка VPN-сервера не распознана.'
    }
    $separator = $address.IndexOf('://')
    $scheme = $address.Substring(0, $separator).ToLowerInvariant()
    if ($scheme -eq 'hy2') { $scheme = 'hysteria2' }
    $name = if ($fragment.Count -gt 1) {
        [Uri]::UnescapeDataString($fragment[1]) -replace '[\p{Cc}\p{Cf}]', ''
    } else { '' }
    $parts = $address.Substring($separator + 3) -split '\?', 2
    $authority = $parts[0]
    if ($scheme -eq 'vmess') { return (New-VmessShare ($authority.TrimEnd('/')) $name) }
    $query = if ($parts.Count -gt 1) { Read-ShareQuery $parts[1] } else { @{} }
    if ($scheme -eq 'ss' -and $authority.IndexOf('@') -lt 0) {
        $authority = ConvertFrom-ShareBase64 $authority.TrimEnd('/')
    }
    $at = $authority.LastIndexOf('@')
    if ($at -lt 1 -or $at -eq $authority.Length - 1) { throw 'В ссылке отсутствуют данные подключения.' }
    $credential = ConvertFrom-ShareText ($authority.Substring(0, $at))
    $configuration = Read-ShareAuthority ($authority.Substring($at + 1))
    $configuration.type = $scheme
    switch ($scheme) {
        'vless' {
            $configuration.uuid = Get-VpnUuid $credential
            $encryption = $query['encryption']
            $useXray = $query['type'] -in 'xhttp', 'splithttp'
            if ($encryption -and $encryption -cne 'none') {
                if ($encryption -cnotmatch '^mlkem768x25519plus\.(?:native|xorpub|random)\.(?:0rtt|1rtt)\.[A-Za-z0-9_-]+(?:\.[A-Za-z0-9_-]+)*$') {
                    throw 'Этот режим шифрования VLESS не поддерживается.'
                }
                $configuration.encryption = $encryption
                $useXray = $true
            }
            if ($query['flow']) {
                if ($query['flow'] -cne 'xtls-rprx-vision' -and
                    (-not $useXray -or $query['flow'] -cne 'xtls-rprx-vision-udp443')) {
                    throw 'Этот режим потока VLESS не поддерживается.'
                }
                $configuration.flow = $query['flow']
            }
            if (-not $useXray -and $query['packetEncoding'] -in 'xudp', 'packetaddr') {
                $configuration.packet_encoding = $query['packetEncoding'].ToLowerInvariant()
            }
            $transport = New-ShareTransport $query -UseXray:$useXray
            if ($transport) { $configuration.transport = $transport }
            $tls = New-ShareTls $query $query['security'] $false -UseXray:$useXray
            if ($useXray -and -not $tls) { throw 'Для этого профиля Xray требуется TLS или REALITY.' }
            if ($tls) { $configuration.tls = $tls }
        }
        'trojan' {
            $configuration.password = Get-VpnPassword $credential
            $configuration.tls = New-ShareTls $query $query['security'] $true
            $transport = New-ShareTransport $query
            if ($transport) { $configuration.transport = $transport }
        }
        'ss' {
            if ($credential -notmatch ':') { $credential = ConvertFrom-ShareBase64 $credential }
            $credentials = $credential -split ':', 2
            if ($credentials.Count -ne 2 -or $credentials[0] -notmatch '^[a-zA-Z0-9-]{1,64}$') {
                throw 'Ссылка Shadowsocks не содержит шифр и пароль.'
            }
            $configuration.type = 'shadowsocks'
            $configuration.method = $credentials[0].ToLowerInvariant()
            $configuration.password = Get-VpnPassword $credentials[1]
            if ($query['plugin']) {
                $plugin = $query['plugin'] -split ';', 2
                if ($plugin[0] -notin 'obfs-local', 'v2ray-plugin') { throw 'Этот плагин Shadowsocks не поддерживается.' }
                $configuration.plugin = $plugin[0].ToLowerInvariant()
                if ($plugin.Count -gt 1) { $configuration.plugin_opts = $plugin[1] }
            }
        }
        'hysteria2' {
            $configuration.password = Get-VpnPassword $credential
            $configuration.tls = New-ShareTls $query 'tls' $true
            if ($query['obfs']) {
                if ($query['obfs'] -notin 'salamander', 'gecko') { throw 'Этот транспорт Hysteria2 не поддерживается.' }
                $configuration.obfs = @{ type = $query['obfs'].ToLowerInvariant(); password = Get-VpnPassword $query['obfs-password'] }
            }
        }
        'tuic' {
            $credentials = $credential -split ':', 2
            if ($credentials.Count -ne 2) { throw 'Ссылка TUIC требует UUID и пароль.' }
            $configuration.uuid = Get-VpnUuid $credentials[0]
            $configuration.password = Get-VpnPassword $credentials[1]
            $configuration.tls = New-ShareTls $query 'tls' $true
            if ($query['congestion_control'] -in 'cubic', 'new_reno', 'bbr') {
                $configuration.congestion_control = $query['congestion_control'].ToLowerInvariant()
            }
            if ($query['udp_relay_mode'] -in 'native', 'quic') { $configuration.udp_relay_mode = $query['udp_relay_mode'].ToLowerInvariant() }
        }
    }
    @{ Name = $name; Protocol = $script:protocolNames[$scheme]; Outbound = $configuration }
}

function Read-ZapretVpnSubscription {
    param([string]$Url)

    Add-Type -AssemblyName System.Net.Http -ErrorAction Stop
    $uri = [Uri]::new($Url, [UriKind]::Absolute)
    $handler = [Net.Http.HttpClientHandler]::new()
    $handler.AllowAutoRedirect = $false
    $handler.UseCookies = $false
    $handler.AutomaticDecompression = [Net.DecompressionMethods]::GZip -bor [Net.DecompressionMethods]::Deflate
    $client = [Net.Http.HttpClient]::new($handler)
    $client.DefaultRequestHeaders.UserAgent.ParseAdd('ZapretManager/1.0 (sing-box)')
    $deadline = [Threading.CancellationTokenSource]::new([TimeSpan]::FromSeconds(20))
    try {
        for ($round = 0; $round -le 4; $round++) {
            if ($uri.Scheme -ne 'https' -or $uri.UserInfo) { throw 'Для подписки требуется HTTPS.' }
            try {
                $reply = $client.GetAsync($uri, [Net.Http.HttpCompletionOption]::ResponseHeadersRead, $deadline.Token).GetAwaiter().GetResult()
            } catch { throw 'Не удалось загрузить HTTPS-подписку.' }
            try {
                $status = [int]$reply.StatusCode
                if ($status -in 301, 302, 303, 307, 308 -and $null -ne $reply.Headers.Location -and $round -lt 4) {
                    $uri = [Uri]::new($uri, $reply.Headers.Location)
                    continue
                }
                if (-not $reply.IsSuccessStatusCode) { throw "Сервер подписки ответил HTTP $status." }
                if ($reply.Content.Headers.ContentLength -gt 1MB) { throw 'Файл подписки превышает 1 МБ.' }
                $stream = $reply.Content.ReadAsStreamAsync().GetAwaiter().GetResult()
                $body = [IO.MemoryStream]::new()
                try {
                    $buffer = [byte[]]::new(8192)
                    do {
                        try { $count = $stream.ReadAsync($buffer, 0, $buffer.Length, $deadline.Token).GetAwaiter().GetResult() }
                        catch { throw 'Не удалось дочитать HTTPS-подписку.' }
                        if ($count -gt 0) { $body.Write($buffer, 0, $count) }
                        if ($body.Length -gt 1MB) { throw 'Файл подписки превышает 1 МБ.' }
                    } while ($count -gt 0)
                    try { return $script:utf8.GetString($body.ToArray()) }
                    catch { throw 'Подписка должна быть в UTF-8 или Base64.' }
                } finally { $body.Dispose(); $stream.Dispose() }
            } finally { $reply.Dispose() }
        }
    } finally { $deadline.Dispose(); $client.Dispose() }
    throw 'Слишком много перенаправлений HTTPS-подписки.'
}

function Resolve-ZapretVpnServers {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Link)

    $subscription = $Link.StartsWith('https://', [StringComparison]::OrdinalIgnoreCase)
    $lines = @($Link)
    if ($subscription) {
        $text = (Read-ZapretVpnSubscription $Link).TrimStart([char]0xfeff).Trim()
        if ($text -notmatch '://') {
            try { $text = (ConvertFrom-ShareBase64 $text).TrimStart([char]0xfeff) }
            catch { throw 'Подписка должна содержать список ссылок UTF-8 или Base64.' }
        }
        $lines = @($text -split '\r?\n' | ForEach-Object { $_.Trim() } | Where-Object { $_ -and -not $_.StartsWith('#') })
    }
    $servers = [Collections.Generic.List[object]]::new()
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $skipped = 0
    $limit = 300
    foreach ($line in $lines) {
        if ($servers.Count -ge $limit) { $skipped++; continue }
        try { $server = ConvertTo-ZapretVpnServer $line }
        catch {
            if (-not $subscription) { throw }
            $skipped++
            continue
        }
        $fingerprint = $server.Outbound | ConvertTo-Json -Depth 10 -Compress
        if (-not $seen.Add($fingerprint)) { continue }
        $name = ([string]$server.Name -replace '[\p{Cc}\p{Cf}]', '').Trim()
        if ($name.Length -gt 100) { $name = $name.Substring(0, 100) }
        if (-not $name) { $name = "$($server.Protocol) · $($server.Outbound.server)" }
        $servers.Add([pscustomobject]@{
            Id = [guid]::NewGuid().ToString('N') + [guid]::NewGuid().ToString('N')
            Name = $name; Protocol = $server.Protocol; Outbound = $server.Outbound
        })
    }
    if ($servers.Count -eq 0) {
        throw 'В подписке нет поддерживаемых серверов. Проверь формат ссылки и транспорт.'
    }
    [pscustomobject]@{ Servers = $servers.ToArray(); Skipped = $skipped }
}

Export-ModuleMember -Function ConvertTo-ZapretVpnServer, Resolve-ZapretVpnServers
