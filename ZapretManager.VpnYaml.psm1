Set-StrictMode -Version 2.0
Import-Module (Join-Path $PSScriptRoot 'ZapretManager.VpnConfig.psm1') -Scope Local -ErrorAction Stop

function Initialize-YamlReader {
    if ('YamlDotNet.Core.Parser' -as [type]) { return }
    $library = Join-Path $PSScriptRoot 'YamlDotNet.dll'
    $expected = '9C0EE9EC903A44F94E84369C1A961D8B16612A53837843559160A299AA58FD57'
    try {
        $bytes = [IO.File]::ReadAllBytes($library)
        $hash = [Security.Cryptography.SHA256]::Create()
        try { $digest = [BitConverter]::ToString($hash.ComputeHash($bytes)).Replace('-', '') }
        finally { $hash.Dispose() }
        if ($digest -cne $expected) { throw 'Invalid YAML library digest.' }
        [void][Reflection.Assembly]::Load($bytes)
    } catch { throw 'Не удалось загрузить библиотеку чтения YAML.' }
}

function Get-YamlMember {
    param($Node, [string]$Name)

    if ($Node -is [YamlDotNet.RepresentationModel.YamlMappingNode]) {
        $key = [YamlDotNet.RepresentationModel.YamlScalarNode]::new($Name)
        $value = $null
        if ($Node.Children.TryGetValue($key, [ref]$value)) { return ,$value }
    }
}

function Get-YamlText {
    param($Node, [string]$Name)

    $value = Get-YamlMember $Node $Name
    if ($null -eq $value) { return '' }
    if ($value -isnot [YamlDotNet.RepresentationModel.YamlScalarNode]) {
        throw 'Параметр YAML должен быть текстовым значением.'
    }
    $text = [string]$value.Value
    if ($text.Length -gt 8192) { throw 'Параметр YAML слишком длинный.' }
    $text
}

function Get-YamlTexts {
    param($Node, [string]$Name)

    $value = Get-YamlMember $Node $Name
    if ($null -eq $value) { return }
    if ($value -is [YamlDotNet.RepresentationModel.YamlScalarNode]) {
        [string]$value.Value
        return
    }
    if ($value -isnot [YamlDotNet.RepresentationModel.YamlSequenceNode] -or $value.Children.Count -gt 16) {
        throw 'Некорректный список в YAML.'
    }
    foreach ($item in $value.Children) {
        if ($item -isnot [YamlDotNet.RepresentationModel.YamlScalarNode]) { throw 'Некорректный список в YAML.' }
        [string]$item.Value
    }
}

function Test-YamlTrue {
    param([string]$Value)
    $Value -in 'true', 'yes', 'on', '1'
}

function Read-YamlDocument {
    param([string]$LiteralPath)

    try {
        $path = [IO.Path]::GetFullPath($LiteralPath)
        if ([IO.Path]::GetExtension($path) -notin '.yaml', '.yml' -or
            $path -notmatch '^[A-Za-z]:\\[^:]+$') { throw 'Invalid YAML file path.' }
        $item = Get-Item -LiteralPath $path -ErrorAction Stop
        if ($item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw 'Invalid YAML file.' }
        $stream = [IO.File]::Open($path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
        try {
            if ($stream.Length -lt 1 -or $stream.Length -gt 1MB) { throw 'Invalid YAML file size.' }
            $encoding = [Text.UTF8Encoding]::new($false, $true)
            $reader = [IO.StreamReader]::new($stream, $encoding, $true)
            try { $yaml = $reader.ReadToEnd() }
            finally { $reader.Dispose() }
        } finally { $stream.Dispose() }
    } catch { throw 'Выберите обычный локальный файл .yaml или .yml размером до 1 МБ.' }

    $source = [IO.StringReader]::new($yaml)
    try {
        $parser = [YamlDotNet.Core.Parser]::new($source)
        $depth = 0
        $count = 0
        $documents = 0
        while ($parser.MoveNext()) {
            $count++
            $event = $parser.Current
            if ($event -is [YamlDotNet.Core.Events.DocumentStart]) { $documents++ }
            if ($event -is [YamlDotNet.Core.Events.MappingStart] -or
                $event -is [YamlDotNet.Core.Events.SequenceStart]) { $depth++ }
            if ($event -is [YamlDotNet.Core.Events.MappingEnd] -or
                $event -is [YamlDotNet.Core.Events.SequenceEnd]) { $depth-- }
            if ($depth -gt 32 -or $count -gt 45000 -or $documents -gt 1 -or
                $event -is [YamlDotNet.Core.Events.AnchorAlias] -or
                ($event -is [YamlDotNet.Core.Events.NodeEvent] -and
                    (-not $event.Tag.IsEmpty -or -not $event.Anchor.IsEmpty))) { throw 'Invalid YAML structure.' }
        }
    } catch { throw 'Проверь синтаксис YAML. Импорт принимает один документ без тегов, якорей и ссылок между узлами.' }
    finally { $source.Dispose() }

    $source = [IO.StringReader]::new($yaml)
    try {
        $document = [YamlDotNet.RepresentationModel.YamlStream]::new()
        $document.Load($source)
        if ($document.Documents.Count -ne 1) { throw 'Invalid YAML document count.' }
        return ,$document.Documents[0].RootNode
    } catch { throw 'Не удалось прочитать YAML. Проверь синтаксис и повторяющиеся ключи.' }
    finally { $source.Dispose() }
}

function Get-YamlHostHeader {
    param($Settings)

    $headers = Get-YamlMember $Settings 'headers'
    if ($null -eq $headers) { return '' }
    if ($headers -isnot [YamlDotNet.RepresentationModel.YamlMappingNode] -or $headers.Children.Count -gt 1) {
        throw 'Этот профиль использует дополнительные HTTP-заголовки.'
    }
    foreach ($key in $headers.Children.Keys) {
        if ($key -isnot [YamlDotNet.RepresentationModel.YamlScalarNode] -or $key.Value -ne 'Host') {
            throw 'Этот профиль использует дополнительные HTTP-заголовки.'
        }
        return (Get-YamlText $headers $key.Value)
    }
    ''
}

function Read-YamlTransport {
    param($Node, [hashtable]$Query)

    $kind = (Get-YamlText $Node 'network').ToLowerInvariant()
    if (-not $kind) { $kind = 'tcp' }
    $result = @{ kind = $kind; early = ''; earlyHeader = '' }
    $Query.type = $kind
    switch ($kind) {
        { $_ -in 'tcp', 'raw' } { }
        'ws' {
            $settings = Get-YamlMember $Node 'ws-opts'
            $Query.path = Get-YamlText $settings 'path'
            $Query.host = Get-YamlHostHeader $settings
            $result.early = Get-YamlText $settings 'max-early-data'
            $result.earlyHeader = Get-YamlText $settings 'early-data-header-name'
            if (Test-YamlTrue (Get-YamlText $settings 'v2ray-http-upgrade')) {
                $Query.type = 'httpupgrade'
                $result.kind = 'httpupgrade'
            }
        }
        'grpc' {
            $settings = Get-YamlMember $Node 'grpc-opts'
            $Query.serviceName = Get-YamlText $settings 'grpc-service-name'
        }
        { $_ -in 'http', 'h2' } {
            $settings = Get-YamlMember $Node "$kind-opts"
            $Query.path = @(Get-YamlTexts $settings 'path' | Select-Object -First 1) -join ''
            $hosts = @(Get-YamlTexts $settings 'host')
            if (-not $hosts.Count) { $hosts = @(Get-YamlHostHeader $settings) }
            $Query.host = $hosts -join ','
        }
        'xhttp' {
            $settings = Get-YamlMember $Node 'xhttp-opts'
            $Query.path = Get-YamlText $settings 'path'
            $Query.host = Get-YamlText $settings 'host'
            if (-not $Query.host) { $Query.host = Get-YamlHostHeader $settings }
            $Query.mode = Get-YamlText $settings 'mode'
            if (Get-YamlMember $settings 'download-settings') { throw 'Раздельный адрес загрузки XHTTP не поддерживается.' }
            $names = @{
                'no-grpc-header' = 'noGRPCHeader'; 'no-sse-header' = 'noSSEHeader'
                'x-padding-bytes' = 'xPaddingBytes'; 'sc-max-each-post-bytes' = 'scMaxEachPostBytes'
                'sc-min-posts-interval-ms' = 'scMinPostsIntervalMs'; 'sc-max-buffered-posts' = 'scMaxBufferedPosts'
                'sc-stream-up-server-secs' = 'scStreamUpServerSecs'
            }
            $extra = @{}
            foreach ($key in $names.Keys) {
                $value = Get-YamlText $settings $key
                if ($value -eq '') { continue }
                if ($key -in 'no-grpc-header', 'no-sse-header') {
                    $extra[$names[$key]] = Test-YamlTrue $value
                } elseif ($key -eq 'sc-max-buffered-posts') {
                    $limit = 0
                    if (-not [int]::TryParse($value, [ref]$limit) -or $limit -lt 1 -or $limit -gt 1024) {
                        throw 'Некорректный лимит очереди XHTTP.'
                    }
                    $extra[$names[$key]] = $limit
                } elseif ($value -match '^[0-9]{1,8}(?:-[0-9]{1,8})?$') {
                    $extra[$names[$key]] = $value
                } else { throw 'Некорректный диапазон XHTTP.' }
            }
            if ($extra.Count) { $Query.extra = ConvertTo-Json -InputObject $extra -Compress }
        }
        default { throw 'Этот транспорт не поддерживается при импорте YAML.' }
    }
    $result
}

function Read-YamlTls {
    param($Node, [string]$Kind, [hashtable]$Query)

    $Query.sni = Get-YamlText $Node 'servername'
    if (-not $Query.sni) { $Query.sni = Get-YamlText $Node 'sni' }
    $Query.fp = Get-YamlText $Node 'client-fingerprint'
    $Query.alpn = @(Get-YamlTexts $Node 'alpn') -join ','
    if (Test-YamlTrue (Get-YamlText $Node 'skip-cert-verify')) { $Query.allowInsecure = 'true' }
    $reality = Get-YamlMember $Node 'reality-opts'
    if ($null -ne $reality) {
        if ($Kind -ne 'vless') { throw 'В этом формате REALITY используется только с VLESS.' }
        $Query.security = 'reality'
        $Query.pbk = Get-YamlText $reality 'public-key'
        $Query.sid = Get-YamlText $reality 'short-id'
        $Query.spx = Get-YamlText $reality 'spider-x'
    } elseif ($Kind -in 'trojan', 'hysteria2', 'tuic' -or (Test-YamlTrue (Get-YamlText $Node 'tls'))) {
        $Query.security = 'tls'
    }
}

function Get-YamlShadowsocksPlugin {
    param($Node)

    $plugin = Get-YamlText $Node 'plugin'
    if (-not $plugin) { return '' }
    $settings = Get-YamlMember $Node 'plugin-opts'
    if ($plugin -eq 'obfs') { $plugin = 'obfs-local' }
    $values = switch ($plugin) {
        'obfs-local' {
            $mode = Get-YamlText $settings 'mode'
            $server = Get-YamlText $settings 'host'
            if ($mode -notin 'http', 'tls') { throw 'Некорректный режим Shadowsocks obfs.' }
            "obfs=$mode"
            if ($server) { "obfs-host=$server" }
        }
        'v2ray-plugin' {
            foreach ($option in @('mode', 'host', 'path', 'mux')) {
                $value = Get-YamlText $settings $option
                if ($value -ne '') { "$option=$value" }
            }
            if (Test-YamlTrue (Get-YamlText $settings 'tls')) { 'tls' }
        }
        default { throw 'Этот плагин Shadowsocks не поддерживается.' }
    }
    if ($values | Where-Object { $_ -match '[;\x00-\x1f\x7f]' }) { throw 'Некорректная настройка Shadowsocks.' }
    (@($plugin) + @($values)) -join ';'
}

function ConvertFrom-YamlProxy {
    param($Node)

    if ($Node -isnot [YamlDotNet.RepresentationModel.YamlMappingNode]) { throw 'Ожидается объект VPN-сервера.' }
    if ((Get-YamlText $Node 'dialer-proxy') -or (Get-YamlMember $Node 'shadow-tls-opts') -or
        (Get-YamlMember $Node 'restls-opts') -or (Get-YamlMember $Node 'ech-opts')) {
        throw 'Этот профиль использует дополнительные сетевые параметры.'
    }
    $name = Get-YamlText $Node 'name'
    $kind = (Get-YamlText $Node 'type').ToLowerInvariant()
    if ($kind -notin 'vless', 'vmess', 'trojan', 'ss', 'hysteria2', 'tuic') { throw 'Этот тип сервера не поддерживается.' }
    $server = Get-YamlText $Node 'server'
    $port = Get-YamlText $Node 'port'
    if ($server -notmatch '^[^\s/@?#\\]+$' -or $port -notmatch '^[0-9]{1,5}$') {
        throw 'У сервера YAML отсутствует корректный адрес или порт.'
    }
    $query = @{}
    Read-YamlTls $Node $kind $query
    $transport = $null
    if ($kind -in 'vless', 'vmess', 'trojan') { $transport = Read-YamlTransport $Node $query }
    $label = [Uri]::EscapeDataString($name)
    $encode = { param([string]$value) [Uri]::EscapeDataString($value) }
    $credential = switch ($kind) {
        'vless' {
            $query.flow = Get-YamlText $Node 'flow'
            $query.encryption = Get-YamlText $Node 'encryption'
            $query.packetEncoding = Get-YamlText $Node 'packet-encoding'
            & $encode (Get-YamlText $Node 'uuid')
        }
        'vmess' {
            $networkPath = if ($query['type'] -eq 'grpc') { $query['serviceName'] } else { $query['path'] }
            $config = @{
                ps = $name; add = $server; port = $port; id = Get-YamlText $Node 'uuid'
                aid = Get-YamlText $Node 'alterId'; scy = Get-YamlText $Node 'cipher'
                net = $query['type']; host = $query['host']; path = $networkPath
                tls = $query['security']; sni = $query['sni']; fp = $query['fp']; alpn = $query['alpn']
                allowInsecure = $query['allowInsecure']
            }
            $json = ConvertTo-Json -InputObject $config -Compress
            [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($json))
        }
        'ss' {
            $query.plugin = Get-YamlShadowsocksPlugin $Node
            & $encode ((Get-YamlText $Node 'cipher') + ':' + (Get-YamlText $Node 'password'))
        }
        'hysteria2' {
            $query.obfs = Get-YamlText $Node 'obfs'
            $query['obfs-password'] = Get-YamlText $Node 'obfs-password'
            & $encode (Get-YamlText $Node 'password')
        }
        'tuic' {
            $query.congestion_control = Get-YamlText $Node 'congestion-controller'
            $query.udp_relay_mode = Get-YamlText $Node 'udp-relay-mode'
            & $encode ((Get-YamlText $Node 'uuid') + ':' + (Get-YamlText $Node 'password'))
        }
        'trojan' { & $encode (Get-YamlText $Node 'password') }
    }
    if ($kind -eq 'vmess') {
        $link = "vmess://$credential#$label"
    } else {
        if ($server.Contains(':') -and -not $server.StartsWith('[')) { $server = "[$server]" }
        $encodedOptions = @(foreach ($key in $query.Keys) {
            if ($query[$key]) { "$key=$(& $encode $query[$key])" }
        }) -join '&'
        $link = '{0}://{1}@{2}:{3}?{4}#{5}' -f $kind, $credential, $server, $port, $encodedOptions, $label
    }
    $converted = ConvertTo-ZapretVpnServer -Link $link
    if ($transport -and $transport.kind -eq 'ws' -and $transport.early) {
        $count = 0
        if (-not [int]::TryParse($transport.early, [ref]$count) -or $count -lt 0 -or $count -gt 65535) {
            throw 'Некорректный размер ранних данных WebSocket.'
        }
        if ($count -gt 0) {
            $header = $transport.earlyHeader
            if ($header -and $header -notmatch '^[A-Za-z0-9-]{1,40}$') { throw 'Некорректный заголовок WebSocket.' }
            if ($converted.Outbound.ContainsKey('encryption')) {
                if ($header -and $header -ne 'Sec-WebSocket-Protocol') { throw 'Этот режим ранних данных не поддерживается Xray.' }
                $separator = if ($converted.Outbound.transport.path.Contains('?')) { '&' } else { '?' }
                $converted.Outbound.transport.path += ('{0}ed={1}' -f $separator, $count)
            } else {
                $converted.Outbound.transport.max_early_data = $count
                if ($header) { $converted.Outbound.transport.early_data_header_name = $header }
            }
        }
    }
    $displayName = ([string]$converted.Name -replace '[\p{Cc}\p{Cf}]', '').Trim()
    if ($displayName.Length -gt 100) { $displayName = $displayName.Substring(0, 100) }
    if (-not $displayName) { $displayName = $converted.Protocol }
    [pscustomobject]@{
        Id = [guid]::NewGuid().ToString('N') + [guid]::NewGuid().ToString('N')
        Name = $displayName
        Protocol = $converted.Protocol
        Outbound = $converted.Outbound
    }
}

function Read-ZapretVpnYamlServers {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$LiteralPath)

    Initialize-YamlReader
    $root = Read-YamlDocument $LiteralPath
    $entries = $root
    if ($root -isnot [YamlDotNet.RepresentationModel.YamlSequenceNode]) {
        $entries = Get-YamlMember $root 'proxies'
    }
    if ($entries -isnot [YamlDotNet.RepresentationModel.YamlSequenceNode] -or $entries.Children.Count -eq 0) {
        throw 'В YAML нет списка proxies. Импорт принимает локальный список серверов Clash/Mihomo.'
    }
    if ($entries.Children.Count -gt 500) { throw 'В одном YAML должно быть не более 500 серверов.' }
    $skipped = 0
    $servers = @(foreach ($node in $entries.Children) {
        try { ConvertFrom-YamlProxy $node }
        catch { $skipped++ }
    })
    if (-not $servers.Count) { throw 'В YAML нет серверов с поддерживаемым протоколом и настройками.' }
    [pscustomobject]@{ Servers = $servers; Skipped = $skipped }
}

Export-ModuleMember -Function Read-ZapretVpnYamlServers
