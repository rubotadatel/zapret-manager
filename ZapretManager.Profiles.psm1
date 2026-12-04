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
    $toolPattern = '(?:^|[%!\\/])winws(?:\.exe)?$|^(?:%WINWS(?:_EXE)?%|!WINWS(?:_EXE)?!)$'
    if ($line -notmatch '(?i)(?:\bwinws(?:\.exe)?\b|[%!]WINWS(?:_EXE)?[%!])') { return }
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
        $command = $command.Substring(0, $command.Length - 1).TrimEnd() + ' ' + $Lines[$last].Trim()
    }
    if ($command) { $command }
}

function Get-ZapretProfileFiles {
    param([Parameter(Mandatory)][string]$InstallPath)

    foreach ($file in (Get-ChildItem -LiteralPath $InstallPath -File -Filter '*.bat' -ErrorAction SilentlyContinue)) {
        if ($file.Name -in $script:utilityNames -or $file.Length -gt 1MB -or
            ($file.Attributes -band [IO.FileAttributes]::ReparsePoint)) { continue }
        try {
            $lines = @(Read-ProfileLines $file.FullName)
            for ($index = 0; $index -lt $lines.Count; $index++) {
                if (Get-ProfileInvocation $lines $index) { $file; break }
            }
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

function Get-ZapretGameFilter {
    param([string]$InstallPath)

    $scriptFile = Join-Path $InstallPath 'service.bat'
    $modern = -not [IO.File]::Exists($scriptFile) -or
        [bool](Select-String -LiteralPath $scriptFile -Pattern '^:save_game_filter_settings\s*$' -Quiet)
    $settings = [pscustomobject]@{ GameMode = 'disabled'; TcpPorts = '1024-65535'; UdpPorts = '1024-65535'; SupportsPortRanges = $modern }
    $file = Join-Path $InstallPath 'utils\game_filter.enabled'
    if ([IO.File]::Exists($file)) {
        $lines = [IO.File]::ReadAllLines($file)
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
        dp0 = "$InstallPath\"; bin = "$InstallPath\bin\"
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
    $raw = Get-SingleProfileCommand @(Read-ProfileLines $file.FullName) $Profile
    Convert-ProfileCommand $root $raw -ForProbe:$ForProbe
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
    param([string[]]$Lines, [string]$Profile)

    $commands = @(for ($index = 0; $index -lt $Lines.Count; $index++) { Get-ProfileInvocation $Lines $index })
    if ($commands.Count -ne 1) { throw "Strategy '$Profile' must contain one direct winws command." }
    $commands[0]
}

function Convert-ProfileCommand {
    param([string]$Root, [string]$Command, [switch]$ForProbe)

    $raw = $Command.Replace('^!', '!')
    if ($raw -match '[\x00-\x08\x0a-\x1f]' -or
        ([regex]::Matches($raw, '"').Count % 2) -ne 0 -or
        [regex]::Replace($raw, '"[^"]*"', '') -match '[&|<>^]') {
        throw 'Arguments must be plain winws options without batch operators.'
    }
    $variables = Get-ProfileVariables $root
    $tokens = @([regex]::Matches($raw, $script:tokenPattern) | ForEach-Object { $_.Value.Replace('"', '') })
    $safe = [Collections.Generic.List[string]]::new()
    $hasFilter = $false
    for ($index = 0; $index -lt $tokens.Count; $index++) {
        if ($tokens[$index] -notmatch '^--(?<name>[a-z][a-z0-9-]*)(?:=(?<value>.*))?$') {
            throw "Expected a winws option, found '$($tokens[$index])'."
        }
        $name = $Matches['name'].ToLowerInvariant()
        $value = $Matches['value']
        $kind = $script:profileOptions[$name]
        if (-not $kind) { throw "The strategy uses an unsupported winws option: --$name." }
        if ($kind -ne 'Switch' -and $null -eq $value -and $index + 1 -lt $tokens.Count -and
            -not $tokens[$index + 1].StartsWith('--')) { $value = $tokens[++$index] }
        if ($kind -eq 'Switch' -and $null -ne $value) { throw "--$name does not take a value." }
        if ($kind -notin 'Switch', 'Optional' -and -not $value) { throw "--$name requires a value." }
        if ($name -in 'wf-tcp', 'wf-udp', 'wf-raw', 'wf-raw-part') { $hasFilter = $true }
        if ($null -ne $value) {
            $value = [regex]::Replace($value, '(?i)%~dp0|([%!])(BIN|LISTS?|GAMEFILTER(?:TCP|UDP)?)\1', {
                param($match)
                if ($match.Value -ieq '%~dp0') { $variables.dp0 }
                else { $variables[$match.Groups[2].Value] }
            })
            if ($value -match '[%\x00-\x1f"]|![a-z][a-z0-9_]*!') { throw "Unsupported variable or argument in --$name." }
            if ($kind -eq 'ListFile' -or ($kind -eq 'Payload' -and $value -notmatch '^(?:0x(?:[a-f0-9]{2})+|!(?:\+\d+)?)$')) {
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
    $arguments = $safe -join ' '
    if ($arguments.Length -gt 24000) { throw 'The strategy is too long for a Windows service command.' }
    $arguments
}

function ConvertTo-ZapretImportedProfile {
    param(
        [Parameter(Mandatory)][string]$InstallPath,
        [Parameter(Mandatory)][string]$Profile,
        [Parameter(Mandatory)][string]$Text
    )

    Assert-ZapretProfileName $Profile
    $root = Get-ZapretProfileRoot $InstallPath
    $command = Get-SingleProfileCommand ($Text -split '\r\n|\n|\r') $Profile
    $null = Convert-ProfileCommand $root $command
    # Keep portable placeholders. The manager reads the second line as data.
    # Opening the imported batch file in cmd exits before reaching it.
    "@exit /b" + [Environment]::NewLine + "winws.exe $command" + [Environment]::NewLine
}

Export-ModuleMember -Function Get-ZapretProfileFiles, Read-ZapretProfileArguments, ConvertTo-ZapretImportedProfile, Get-ZapretGameFilter, ConvertTo-ZapretPortRanges
