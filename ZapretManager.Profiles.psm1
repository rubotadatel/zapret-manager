Set-StrictMode -Version 2.0

# Only packet and filter options are accepted from third-party scripts. Config
# indirection, logging and file-writing options never reach elevated winws.
$script:profileOptions = @{}
foreach ($name in @(
    'wsize', 'wssize', 'wssize-cutoff', 'wssize-forced-cutoff', 'ctrack-timeouts', 'ipcache-lifetime',
    'hostspell', 'ip-id', 'dpi-desync', 'dup', 'dup-ttl', 'dup-ttl6', 'dup-fooling',
    'dup-ts-increment', 'dup-badseq-increment', 'dup-badack-increment', 'dup-ip-id', 'dup-start', 'dup-cutoff',
    'orig-ttl', 'orig-ttl6', 'orig-mod-start', 'orig-mod-cutoff', 'dpi-desync-ttl', 'dpi-desync-ttl6',
    'dpi-desync-fooling', 'dpi-desync-repeats', 'dpi-desync-split-pos', 'dpi-desync-split-http-req',
    'dpi-desync-split-tls', 'dpi-desync-split-seqovl', 'dpi-desync-fakedsplit-mod',
    'dpi-desync-hostfakesplit-midhost', 'dpi-desync-hostfakesplit-mod', 'dpi-desync-ipfrag-pos-tcp',
    'dpi-desync-ipfrag-pos-udp', 'dpi-desync-ts-increment', 'dpi-desync-badseq-increment',
    'dpi-desync-badack-increment', 'dpi-desync-fake-tcp-mod', 'dpi-desync-fake-tls-mod',
    'dpi-desync-udplen-increment', 'dpi-desync-cutoff', 'dpi-desync-start',
    'hostlist-domains', 'hostlist-exclude-domains', 'filter-l3', 'filter-tcp', 'filter-udp', 'filter-l7', 'filter-ssid',
    'ipset-ip', 'ipset-exclude-ip', 'wf-iface', 'wf-l3', 'wf-tcp', 'wf-udp', 'wf-filter-lan', 'ssid-filter', 'nlm-filter'
)) { $script:profileOptions[$name] = 'Value' }
foreach ($name in @(
    'comment', 'synack-split', 'ctrack-disable', 'ipcache-hostname', 'dup-autottl', 'dup-autottl6',
    'dup-tcp-flags-set', 'dup-tcp-flags-unset', 'dup-replace', 'orig-autottl', 'orig-autottl6',
    'orig-tcp-flags-set', 'orig-tcp-flags-unset', 'dpi-desync-autottl', 'dpi-desync-autottl6',
    'dpi-desync-tcp-flags-set', 'dpi-desync-tcp-flags-unset', 'dpi-desync-skip-nosni', 'dpi-desync-any-protocol'
)) { $script:profileOptions[$name] = 'Optional' }
foreach ($name in @('hostcase', 'hostnospace', 'domcase', 'methodeol', 'new', 'skip')) {
    $script:profileOptions[$name] = 'Switch'
}
foreach ($name in @('hostlist', 'hostlist-exclude', 'ipset', 'ipset-exclude')) {
    $script:profileOptions[$name] = 'ListFile'
}
foreach ($name in @(
    'dpi-desync-split-seqovl-pattern', 'dpi-desync-fakedsplit-pattern', 'dpi-desync-udplen-pattern',
    'dpi-desync-fake-http', 'dpi-desync-fake-tls', 'dpi-desync-fake-unknown', 'dpi-desync-fake-syndata',
    'dpi-desync-fake-quic', 'dpi-desync-fake-wireguard', 'dpi-desync-fake-dht', 'dpi-desync-fake-discord',
    'dpi-desync-fake-stun', 'dpi-desync-fake-unknown-udp'
)) { $script:profileOptions[$name] = 'Payload' }
foreach ($name in @('wf-raw', 'wf-raw-part')) { $script:profileOptions[$name] = 'RawFilter' }

$script:profileOptions2 = @{
    'lua-init' = 'LuaLibrary'; 'lua-desync' = 'LuaFunction'; 'blob' = 'Blob'; 'new' = 'Optional'; 'skip' = 'Switch'
}
$script:zapret2LibraryHashes = [ordered]@{
    'zapret-lib.lua' = '79046853613128d8fcba19921a90ec91187f877ead6b893b155c1d7f7804e74e'
    'zapret-antidpi.lua' = 'ff6165a12d37915a98caef6462fe5bdd0138e567e447d1f65e33b5bb4e398424'
}
$script:flowsealManifest = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'FlowsealZapret2.json')) | ConvertFrom-Json
$script:flowsealCommands = @{}
foreach ($property in $script:flowsealManifest.CommandHashes.PSObject.Properties) {
    $script:flowsealCommands[$property.Value] = $property.Name
}
foreach ($name in @('wf-tcp-in', 'wf-tcp-out', 'wf-udp-in', 'wf-udp-out', 'wf-iface', 'wf-l3',
    'wf-filter-lan', 'wf-filter-loopback', 'filter-l3', 'filter-tcp', 'filter-udp', 'filter-l7',
    'filter-ssid', 'out-range', 'in-range', 'payload', 'name', 'hostlist-domains', 'hostlist-exclude-domains',
    'ipset-ip', 'ipset-exclude-ip')) { $script:profileOptions2[$name] = 'Value' }
foreach ($name in @('hostlist', 'hostlist-exclude', 'ipset', 'ipset-exclude')) { $script:profileOptions2[$name] = 'ListFile' }
foreach ($name in @('wf-raw', 'wf-raw-part', 'wf-raw-filter')) { $script:profileOptions2[$name] = 'RawFilter' }

$script:utilityNames = @('service.bat', 'blockcheck.bat', 'install.bat', 'uninstall.bat', 'update.bat')
$script:tokenPattern = '(?:"[^"]*"|[^"\s])+'

function Read-ProfileLines {
    param([string]$Path)

    try { [IO.File]::ReadAllLines($Path, [Text.UTF8Encoding]::new($false, $true)) }
    catch [Text.DecoderFallbackException] { [IO.File]::ReadAllLines($Path, [Text.Encoding]::GetEncoding(1251)) }
}

function Get-ProfileInvocation {
    param([string[]]$Lines, [int]$LineIndex)

    $line = $Lines[$LineIndex].TrimStart().TrimStart('@').TrimStart()
    $toolPattern = '(?:^|[%!\\/])winws2?(?:\.exe)?$|^(?:%WINWS2?(?:_EXE)?%|!WINWS2?(?:_EXE)?!)$'
    if ($line -notmatch '(?i)(?:\bwinws2?(?:\.exe)?\b|[%!]WINWS2?(?:_EXE)?[%!])') { return }
    $tokens = [regex]::Matches($line, $script:tokenPattern)
    $isStart = $tokens.Count -gt 0 -and $tokens[0].Value -ieq 'start'
    $index = 0
    if ($isStart) {
        $index++
        $hasTitle = $false
        while ($index -lt $tokens.Count) {
            $prefix = $tokens[$index].Value
            if ($prefix -ieq '/d' -and $index + 1 -lt $tokens.Count) { $index += 2; continue }
            if ($prefix -match '^/(?:b|min|max|low|normal|abovenormal|belownormal|high|realtime|wait|i)$') { $index++; continue }
            if ($prefix.Trim('"') -match $toolPattern) { break }
            if (-not $hasTitle -and $prefix.StartsWith('"') -and $prefix.EndsWith('"')) {
                $hasTitle = $true
                $index++
                continue
            }
            return
        }
    } elseif ($tokens.Count -gt 0 -and $tokens[0].Value -ieq 'call') {
        $index++
    }
    if ($index -ge $tokens.Count) { return }
    $tool = $tokens[$index]
    if ($tool.Value.Trim('"') -notmatch $toolPattern) { return }

    $command = $line.Substring($tool.Index + $tool.Length).Trim()
    $last = $LineIndex
    while ($command.EndsWith('^') -and ++$last -lt $Lines.Count) {
        # Official Flowseal launchers leave empty lines between continued rules.
        if ([string]::IsNullOrWhiteSpace($Lines[$last])) { continue }
        $command = $command.Substring(0, $command.Length - 1).TrimEnd() + ' ' + $Lines[$last].Trim()
    }
    if ($command) {
        [pscustomobject]@{
            Engine = if ($tool.Value -match '(?:^|[%"!\\/])winws2(?:[._"!=%]|$)') { 'Zapret2' } else { 'Zapret1' }
            Command = $command
        }
    }
}

function Get-ZapretProfileEngine {
    param([string]$InstallPath)
    if ([IO.File]::Exists((Join-Path $InstallPath 'bin\winws2.exe'))) {
        if ([IO.File]::Exists((Join-Path $InstallPath 'bin\winws.exe'))) { throw 'Use a separate installation folder for each zapret engine.' }
        return 'Zapret2'
    }
    'Zapret1'
}

function Get-ZapretProfileFiles {
    param([Parameter(Mandatory)][string]$InstallPath)

    $engine = Get-ZapretProfileEngine $InstallPath
    foreach ($file in (Get-ChildItem -LiteralPath $InstallPath -File -Filter '*.bat' -ErrorAction SilentlyContinue)) {
        if ($file.Name -in $script:utilityNames -or $file.Length -gt 1MB -or
            ($file.Attributes -band [IO.FileAttributes]::ReparsePoint)) { continue }
        try {
            $lines = @(Read-ProfileLines $file.FullName)
            $null = Get-SingleProfileCommand $lines $file.Name $engine
            $file
        } catch {
            Write-Verbose "Unable to read strategy '$($file.Name)'."
        }
    }
}

function ConvertTo-ZapretPortRanges {
    param([string]$Value)

    if (-not $Value -or $Value.Length -gt 1024) { return }
    $ports = $Value.Replace(' ', '')
    foreach ($item in $ports.Split(',')) {
        if ($item -notmatch '\A([1-9][0-9]{0,4})(?:-([1-9][0-9]{0,4}))?\z') { return }
        $start = [int]$Matches[1]
        $end = if ($Matches[2]) { [int]$Matches[2] } else { $start }
        if ($end -gt 65535 -or $start -gt $end) { return }
    }
    $ports
}

function Get-ZapretIpSetMode {
    param([byte[]]$Bytes)

    if (-not $Bytes -or $Bytes.Length -eq 0) { return 'any' }
    if ([Text.Encoding]::ASCII.GetString($Bytes).Contains('203.0.113.113/32')) { return 'none' }
    'loaded'
}

function Get-ZapretGameFilter {
    param([string]$InstallPath)

    $scriptFile = Join-Path $InstallPath 'service.bat'
    $zapret2 = [IO.File]::Exists((Join-Path $InstallPath 'bin\winws2.exe'))
    $modern = $zapret2 -or -not [IO.File]::Exists($scriptFile) -or
        [bool](Select-String -LiteralPath $scriptFile -Pattern '^:save_game_filter_settings\s*$' -Quiet)
    $settings = [pscustomobject]@{ GameMode = 'disabled'; TcpPorts = '1024-65535'; UdpPorts = '1024-65535'; SupportsPortRanges = $modern }
    $file = Join-Path $InstallPath 'utils\game_filter.enabled'
    if ([IO.File]::Exists($file)) {
        $safe = if ($zapret2) { Resolve-ProfileInputFile (Get-ZapretProfileRoot $InstallPath) $file 'ListFile' } else { $file }
        if ($zapret2 -and [IO.FileInfo]::new($safe).Length -gt 64KB) { throw 'Слишком большой файл настроек игрового фильтра Zapret 2.' }
        $lines = [IO.File]::ReadAllLines($safe)
        if ($modern) {
            foreach ($line in $lines) {
                if ($line -match '^(?:mode=)?(disabled|all|tcp|udp)$') { $settings.GameMode = $Matches[1].ToLowerInvariant() }
                elseif ($line -match '^(tcp|udp)=(.+)$') {
                    $field = if ($Matches[1] -eq 'tcp') { 'TcpPorts' } else { 'UdpPorts' }
                    $ports = ConvertTo-ZapretPortRanges $Matches[2]
                    $settings.$field = if ($ports) { $ports } else { '1024-65535' }
                }
            }
        } else {
            $first = $lines | Where-Object { $_ -and -not $_.StartsWith(';') } | Select-Object -First 1
            $settings.GameMode = if ($first -in 'tcp','all') { $first.ToLowerInvariant() } else { 'udp' }
        }
    }
    $settings
}

function Get-ProfileVariables {
    param([string]$InstallPath)

    $settings = Get-ZapretGameFilter $InstallPath
    $tcp = if ($settings.GameMode -in 'all', 'tcp') { $settings.TcpPorts } else { '12' }
    $udp = if ($settings.GameMode -in 'all', 'udp') { $settings.UdpPorts } else { '12' }
    $both = if ($settings.GameMode -eq 'udp') { $udp } else { $tcp }
    @{
        dp0 = "$InstallPath\"; bin = "$InstallPath\bin\"; lua = "$InstallPath\lua\"
        list = "$InstallPath\lists\"; lists = "$InstallPath\lists\"
        gamefiltertcp = $tcp; gamefilterudp = $udp; gamefilter = $both
    }
}

function Resolve-ProfileInputFile {
    param([string]$Root, [string]$Value, [string]$Kind)

    if ($Value.StartsWith('\') -or $Value.StartsWith('/') -or $Value -match '[*?"<>|]' -or $Value -match '^[a-zA-Z]:[^\\/]') {
        throw "Invalid local input file '$Value'."
    }
    $search = if ($Kind -eq 'ListFile') { @($Root, (Join-Path $Root 'lists'), (Join-Path $Root 'bin')) }
        else { @($Root, (Join-Path $Root 'bin'), (Join-Path $Root 'lists')) }
    if ([IO.Path]::IsPathRooted($Value)) { $search = @($Root) }
    foreach ($directory in $search) {
        $candidate = if ([IO.Path]::IsPathRooted($Value)) { $Value } else { [IO.Path]::Combine($directory, $Value) }
        $path = [IO.Path]::GetFullPath($candidate)
        if (-not $path.StartsWith("$Root\", [StringComparison]::OrdinalIgnoreCase) -or $path.Substring(2).Contains(':')) {
            throw "Input files must be inside the installed zapret folder. File: $Value"
        }
        if (-not [IO.File]::Exists($path)) { continue }
        $item = Get-Item -LiteralPath $path -Force -ErrorAction Stop
        if ($item.LinkType -eq 'HardLink') { throw "Linked input files are not supported. File: $Value" }
        while ($null -ne $item) {
            if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
                throw "Linked input files are not supported. File: $Value"
            }
            if ($item.FullName -ieq $Root) { break }
            $item = if ($item -is [IO.FileInfo]) { $item.Directory } else { $item.Parent }
        }
        return $path
    }
    throw "Input file '$Value' is missing from the installed zapret folder."
}

function Read-ZapretProfileArguments {
    param(
        [Parameter(Mandatory)][string]$InstallPath,
        [Parameter(Mandatory)][string]$Profile,
        [switch]$ForProbe
    )

    Assert-ZapretProfileName $Profile
    $root = Get-ZapretProfileRoot $InstallPath
    $file = Get-Item -LiteralPath (Join-Path $root $Profile) -Force -ErrorAction Stop
    if ($file -isnot [IO.FileInfo] -or $file.Length -gt 1MB -or ($file.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw 'A strategy must be a regular batch file no larger than 1 MB.'
    }
    $engine = Get-ZapretProfileEngine $root
    $raw = Get-SingleProfileCommand @(Read-ProfileLines $file.FullName) $Profile $engine
    Convert-ProfileCommand $root $raw -Engine $engine -ForProbe:$ForProbe
}

function Assert-ZapretProfileName {
    param([string]$Profile)

    if ($Profile -ne [IO.Path]::GetFileName($Profile) -or -not $Profile.EndsWith('.bat', [StringComparison]::OrdinalIgnoreCase) -or
        $Profile -in $script:utilityNames) { throw "Invalid zapret strategy filename '$Profile'." }
}

function Get-ZapretProfileRoot {
    param([string]$InstallPath)

    $root = [IO.Path]::GetFullPath($InstallPath).TrimEnd([char[]]'\/')
    if ($root -notmatch '^[a-zA-Z]:\\') { throw 'The installed zapret folder must be on a local drive.' }
    $root
}

function Get-SingleProfileCommand {
    param([string[]]$Lines, [string]$Profile, [string]$Engine)

    $commands = @(for ($index = 0; $index -lt $Lines.Count; $index++) { Get-ProfileInvocation $Lines $index })
    if ($commands.Count -ne 1 -or $commands[0].Engine -ne $Engine) {
        $exe = if ($Engine -eq 'Zapret2') { 'winws2.exe' } else { 'winws.exe' }
        throw "Strategy '$Profile' must contain one direct $exe command."
    }
    $commands[0].Command
}

function Get-ProfileFileSHA256 {
    param([string]$Path)

    $stream = [IO.File]::OpenRead($Path)
    $sha = [Security.Cryptography.SHA256]::Create()
    try { [BitConverter]::ToString($sha.ComputeHash($stream)).Replace('-', '') }
    finally { $sha.Dispose(); $stream.Dispose() }
}

function Get-Zapret2LibraryArguments {
    param([string]$Root)

    $generation = $null
    foreach ($name in $script:zapret2LibraryHashes.Keys) {
        $path = Resolve-ProfileInputFile $Root (Join-Path $Root "lua\$name") 'LuaLibrary'
        $hash = Get-ProfileFileSHA256 $path
        $family = if ($hash -ieq $script:zapret2LibraryHashes[$name]) { 'upstream' }
            elseif ($hash -ieq $script:flowsealManifest.Files."lua/$name") { 'Flowseal' }
        if (-not $family -or ($generation -and $generation -ne $family)) { throw "The bundled zapret2 library '$name' failed verification. Reinstall zapret2." }
        $generation = $family
        if ($path -match '\s') { $path = '"' + $path + '"' }
        "--lua-init=@$path"
    }
}

function Assert-Zapret2LibraryReference {
    param([string]$Root, [string]$Value)

    if (-not $Value.StartsWith('@')) { throw 'Only the two bundled zapret2 Lua libraries can be loaded.' }
    $file = $Value.Substring(1)
    $name = [IO.Path]::GetFileName($file)
    if (-not $script:zapret2LibraryHashes.Contains($name)) { throw "Unsupported zapret2 library '$name'." }
    $expected = Join-Path (Join-Path $Root 'lua') $name
    if ($file -ine $name -and (Resolve-ProfileInputFile $Root $file 'LuaLibrary') -ine $expected) {
        throw "Use the bundled library 'lua\$name'."
    }
}

function Convert-Zapret2Blob {
    param([string]$Root, [string]$Value)

    # These namespaces are exclusively data. Native --blob otherwise writes
    # to arbitrary globals, including functions called by the bundled Lua code.
    if ($Value -cnotmatch '\A((?:tls|quic|http|stun|discord|wireguard|fake|blob)[0-9]{1,3}|zm_blob_[a-z0-9_]{1,40}):(.+)\z') {
        throw 'Use a data name such as tls1, quic1 or zm_blob_custom for --blob.'
    }
    $name = $Matches[1]
    $data = $Matches[2]
    if ($data -cmatch '\A0x(?:[a-fA-F0-9]{2}){1,4096}\z') { return $Value }
    if (-not $data.StartsWith('@') -or [IO.Path]::GetExtension($data) -ine '.bin') {
        throw 'A zapret2 blob must be hex data or a .bin file inside the installed folder.'
    }
    $file = Resolve-ProfileInputFile $Root $data.Substring(1) 'Payload'
    "$($name):@$file"
}

function Assert-Zapret2LuaFunction {
    param([string]$Value)

    $parts = $Value.Split(':')
    $functionName = $parts[0]
    if ($functionName -cnotin 'multisplit', 'multidisorder', 'multidisorder_legacy', 'fakedsplit', 'fakeddisorder',
        'hostfakesplit', 'fake', 'syndata', 'http_domcase', 'http_hostcase', 'http_methodeol', 'http_unixeol') {
        throw "Unsupported zapret2 function '$functionName'."
    }
    $marker = '(?:-?[0-9]{1,4}|(?:host|endhost|sld|midsld|endsld|method|sniext)(?:[+-][0-9]{1,4})?)'
    $blob = '(?:fake_default_(?:tls|http|quic)|(?:tls|quic|http|stun|discord|wireguard|fake|blob)[0-9]{1,3}|zm_blob_[a-z0-9_]{1,40}|0x(?:[a-fA-F0-9]{2}){1,4096})'
    $seen = @{}
    foreach ($part in ($parts | Select-Object -Skip 1)) {
        $pair = $part -split '=', 2
        $key = $pair[0]
        if ($seen.ContainsKey($key)) { throw "Duplicate zapret2 argument '$key'." }
        $seen[$key] = $true
        $valid = if ($pair.Count -eq 1) { $key -cin 'tcp_md5', 'tcp_ts_up', 'optional' } else {
            $arg = $pair[1]
            switch -CaseSensitive ($key) {
                'pos' { $arg -cmatch "\A$marker(?:,$marker){0,31}\z" }
                'seqovl' { $arg -cmatch '\A[0-9]{1,4}\z' }
                'blob' { $arg -cmatch "\A$blob\z" }
                'seqovl_pattern' { $arg -cmatch "\A$blob\z" }
                'pattern' { $arg -cmatch "\A$blob\z" }
                'repeats' { $arg -cmatch '\A(?:[1-9]|[12][0-9]|3[0-2])\z' }
                { $_ -cin 'ip_ttl', 'ip6_ttl' } { $arg -cmatch '\A[0-9]{1,3}\z' -and [int]$arg -le 255 }
                { $_ -cin 'tcp_seq', 'tcp_ack', 'tcp_ts' } { $arg -cmatch '\A-?[0-9]{1,9}\z' }
                'tcp_md5' { $arg -cmatch '\A(?:0x)?[a-fA-F0-9]{32}\z' }
                default { $false }
            }
        }
        if (-not $valid) { throw "Unsupported argument '$part' for zapret2 function '$functionName'." }
    }
    if ($functionName -ceq 'fake' -and -not $seen.ContainsKey('blob')) { throw 'The zapret2 fake function requires a blob.' }
}

function Get-FlowsealVerifiedFile {
    param([string]$Root, [string]$Relative)

    $item = $script:flowsealManifest.Files.PSObject.Properties[$Relative]
    if (-not $item) { throw "Неизвестный файл пакета Flowseal: $Relative." }
    $path = Resolve-ProfileInputFile $Root (Join-Path $Root $Relative) 'Payload'
    if ((Get-ProfileFileSHA256 $path) -ine $item.Value) {
        throw "Файл $Relative отличается от пакета Flowseal $($script:flowsealManifest.Version). Проверьте установку Zapret 2."
    }
    $path
}

function Get-FlowsealBlobArguments {
    param([string]$Root, [string]$Library)

    # blobs.lua registers data globals and searches the current directory first.
    # Register exactly the same bytes with native --blob, independent of the
    # working directory of the SCM, test worker or interactive desktop process.
    $source = [IO.File]::ReadAllText($Library)
    foreach ($match in [regex]::Matches($source, '(?m)^\s*(\w+)\s*=\s*"([a-zA-Z0-9_]+\.bin)"\s*,\s*$')) {
        $relative = 'bin/' + $match.Groups[2].Value
        $path = Get-FlowsealVerifiedFile $Root $relative
        '--blob=' + $match.Groups[1].Value + ':@"' + $path + '"'
    }
}

function Get-ZapretYoutubeWsMode {
    param([string]$Root)

    $file = Join-Path $Root 'utils\youtube_ws.enabled'
    $mode = 'ws-disorder'
    if ([IO.File]::Exists($file)) {
        $mode = 'disabled'
        $safe = Resolve-ProfileInputFile $Root $file 'ListFile'
        if ([IO.FileInfo]::new($safe).Length -gt 64KB) { throw 'Слишком большой файл настроек YouTube WS.' }
        foreach ($line in [IO.File]::ReadAllLines($safe)) {
            if ($line -match '^mode=([a-z][a-z0-9-]*)$') { $mode = $Matches[1] }
        }
    }
    if ($mode -in 'ws-fake','ws-disorder','ws-disorder2') { return $mode.ToLowerInvariant() }
    'disabled'
}

function Get-FlowsealYoutubeWs {
    param([string]$Root)

    $mode = Get-ZapretYoutubeWsMode $Root
    $rules = @{
        'ws-fake' = '--lua-desync=fake:blob=gz:tcp_seq=-10000:tcp_ack=-66000:ip_id=zero:repeats=5 --lua-desync=multidisorder:pos=1,midsld:ip_id=zero'
        'ws-disorder' = '--lua-desync=multidisorder:pos=1,midsld-1:ip_id=zero'
        'ws-disorder2' = '--lua-desync=multidisorder:pos=1,sld+2,midsld+2,endhost-3:ip_id=zero'
    }
    $actions = $rules[$mode]
    if (-not $actions) { return @{Options = ''; Profile = ''} }
    $options = '--wf-tcp-empty=1 --ipcache-hostname=1 --lua-init=@"%LUA%wssize-compensate.lua" --lua-init=@"%LUA%wssize-retry.lua"'
    if ($mode -eq 'ws-fake') { $options += ' --blob=gz:0x00000000' }
    @{
        Options = $options
        Profile = "--name=GooglevideoWS --filter-tcp=443 --hostlist-domains=googlevideo.com --payload=all --in-range=-s1 --lua-desync=wssize_first_retry --lua-desync=wssize_compensate --in-range=x --lua-desync=wssize:wsize=1:scale=1 --payload=tls_client_hello $actions --new"
    }
}

function Convert-FlowsealCommand {
    param([string]$Root, [string]$Command, [switch]$ForProbe)

    # Reached only for the exact command embedded in an authenticated Flowseal
    # profile. Never evaluate an enclosing BAT or text from a settings file.
    $null = Get-FlowsealVerifiedFile $Root 'bin/winws2.exe'
    $ws = Get-FlowsealYoutubeWs $Root
    $vars = Get-ProfileVariables $Root
    $expanded = $Command.Replace('%YoutubeWSOptions%', $ws.Options).Replace('%YoutubeWSProfile%', $ws.Profile).
        Replace('%GameFilterTCP%', $vars.gamefiltertcp).Replace('%GameFilterUDP%', $vars.gamefilterudp)
    $arguments = foreach ($match in [regex]::Matches($expanded, $script:tokenPattern)) {
        $arg = $match.Value
        if ($ForProbe -and $arg.StartsWith('--wf-')) { continue }
        if ($arg -cmatch '^--lua-init=@"%LUA%([a-z0-9-]+\.lua)"$') {
            $name = $Matches[1]
            $lua = Get-FlowsealVerifiedFile $Root "lua/$name"
            if ($name -eq 'blobs.lua') { Get-FlowsealBlobArguments $Root $lua }
            else { '--lua-init=@"' + $lua + '"' }
        } elseif ($arg -cmatch '^(--(?:ipset|hostlist)(?:-exclude)?=)"%LISTS%([a-z0-9-]+\.txt)"$') {
            $option = $Matches[1]
            $path = Resolve-ProfileInputFile $Root (Join-Path $Root ('lists\' + $Matches[2])) 'ListFile'
            $option + '"' + $path + '"'
        } elseif ($arg.Contains('%')) {
            throw 'В профиле Flowseal осталась неподдерживаемая переменная.'
        } else { $arg }
    }
    $line = $arguments -join ' '
    if ($line.Length -gt 24000) { throw 'Путь установки слишком длинный для командной строки службы.' }
    $line
}

function Convert-ProfileCommand {
    param([string]$Root, [string]$Command, [string]$Engine = 'Zapret1', [switch]$ForProbe)

    if ($Engine -eq 'Zapret2') {
        $sha = [Security.Cryptography.SHA256]::Create()
        try { $key = [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Command))).Replace('-', '') }
        finally { $sha.Dispose() }
        if ($script:flowsealCommands.ContainsKey($key)) { return Convert-FlowsealCommand $Root $Command -ForProbe:$ForProbe }
    }
    $raw = $Command.Replace('^!', '!')
    if ($raw -match '[\x00-\x08\x0a-\x1f]' -or
        ([regex]::Matches($raw, '"').Count % 2) -ne 0 -or
        [regex]::Replace($raw, '"[^"]*"', '') -match '[&|<>^]') {
        throw 'Arguments must be plain winws options without batch operators.'
    }
    $variables = Get-ProfileVariables $root
    $tokens = @([regex]::Matches($raw, $script:tokenPattern) | ForEach-Object { $_.Value.Replace('"', '') })
    $safe = [Collections.Generic.List[string]]::new()
    $options = if ($Engine -eq 'Zapret2') { $script:profileOptions2 } else { $script:profileOptions }
    $hasFilter = $false
    for ($index = 0; $index -lt $tokens.Count; $index++) {
        if ($tokens[$index] -notmatch '^--(?<name>[a-z][a-z0-9-]*)(?:=(?<value>.*))?$') {
            throw "Expected a winws option, found '$($tokens[$index])'."
        }
        $name = $Matches['name'].ToLowerInvariant()
        $value = $Matches['value']
        $kind = $options[$name]
        if (-not $kind) { throw "The strategy uses an unsupported winws option: --$name." }
        if ($kind -ne 'Switch' -and $null -eq $value -and $index + 1 -lt $tokens.Count -and
            -not $tokens[$index + 1].StartsWith('--')) { $value = $tokens[++$index] }
        if ($kind -eq 'Switch' -and $null -ne $value) { throw "--$name does not take a value." }
        if ($kind -notin 'Switch', 'Optional' -and -not $value) { throw "--$name requires a value." }
        if ($name -in 'wf-tcp', 'wf-udp', 'wf-raw', 'wf-raw-part', 'wf-tcp-in', 'wf-tcp-out', 'wf-udp-in', 'wf-udp-out') { $hasFilter = $true }
        if ($null -ne $value) {
            $value = [regex]::Replace($value, '(?i)%~dp0|([%!])(BIN|LUA|LISTS?|GAMEFILTER(?:TCP|UDP)?)\1', {
                param($match)
                if ($match.Value -ieq '%~dp0') { $variables.dp0 }
                else { $variables[$match.Groups[2].Value] }
            })
            if ($value -match '[%\x00-\x1f"]|![a-z][a-z0-9_]*!') { throw "Unsupported variable or argument in --$name." }
            if ($kind -eq 'LuaLibrary') {
                Assert-Zapret2LibraryReference $root $value
                continue
            } elseif ($kind -eq 'LuaFunction') {
                Assert-Zapret2LuaFunction $value
            } elseif ($kind -eq 'Blob') {
                $value = Convert-Zapret2Blob $root $value
            } elseif ($kind -eq 'ListFile' -or ($kind -eq 'Payload' -and $value -notmatch '^(?:0x(?:[a-f0-9]{2})+|!(?:\+\d+)?)$')) {
                $value = Resolve-ProfileInputFile $root $value $kind
            } elseif ($kind -eq 'RawFilter' -and $value.StartsWith('@')) {
                $value = '@' + (Resolve-ProfileInputFile $root $value.Substring(1) $kind)
            }
        }
        if ($ForProbe -and $name.StartsWith('wf-', [StringComparison]::Ordinal)) { continue }
        if ($null -eq $value) { $safe.Add("--$name"); continue }
        if ($value -match '\s') {
            $value = '"' + [regex]::Replace($value, '\\+$', '$0$0') + '"'
        }
        $safe.Add("--$name=$value")
    }
    if (-not $hasFilter) { throw 'The strategy must set a WinDivert traffic filter.' }
    if ($Engine -eq 'Zapret2') { $safe.InsertRange(0, [string[]]@(Get-Zapret2LibraryArguments $Root)) }
    $arguments = $safe -join ' '
    if ($arguments.Length -gt 24000) { throw 'The strategy is too long for a Windows service command.' }
    $arguments
}

function ConvertTo-ZapretImportedProfile {
    param(
        [Parameter(Mandatory)][string]$InstallPath,
        [Parameter(Mandatory)][string]$Profile,
        [Parameter(Mandatory)][string]$Text,
        [switch]$OptionFile
    )

    Assert-ZapretProfileName $Profile
    $root = Get-ZapretProfileRoot $InstallPath
    $engine = Get-ZapretProfileEngine $root
    $lines = $Text -split '\r\n|\n|\r'
    if ($OptionFile) {
        if ($engine -ne 'Zapret2') { throw 'The options-file format is supported by zapret2.' }
        $command = ($lines | ForEach-Object { $_.Trim() } | Where-Object { $_ -and -not $_.StartsWith('#') }) -join ' '
    } else {
        $command = Get-SingleProfileCommand $lines $Profile $engine
    }
    $null = Convert-ProfileCommand $root $command -Engine $engine
    $exe = if ($engine -eq 'Zapret2') { 'winws2.exe' } else { 'winws.exe' }
    # Keep portable placeholders. The manager reads the second line as data.
    # Opening the imported batch file in cmd exits before reaching it.
    "@exit /b" + [Environment]::NewLine + "$exe $command" + [Environment]::NewLine
}

Export-ModuleMember -Function Get-ZapretProfileFiles, Get-ZapretProfileEngine, Read-ZapretProfileArguments, ConvertTo-ZapretImportedProfile, Get-ZapretGameFilter, Get-ZapretIpSetMode, Get-ZapretYoutubeWsMode, ConvertTo-ZapretPortRanges
