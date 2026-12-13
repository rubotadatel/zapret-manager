Set-StrictMode -Version 2.0

$script:vpnEncoding = New-Object Text.UTF8Encoding($false, $true)
$script:vpnKinds = @{
    https = 'HTTPS-подписка'
    yaml = 'YAML'
    vless = 'VLESS'
    vmess = 'VMess'
    trojan = 'Trojan'
    ss = 'Shadowsocks'
    hysteria2 = 'Hysteria 2'
    hy2 = 'Hysteria 2'
    tuic = 'TUIC'
}
$script:vpnMaxStoreBytes = 24MB
$script:vpnMaxServerBytes = 2MB

function Get-VpnStorePath {
    $root = [Environment]::GetFolderPath([Environment+SpecialFolder]::LocalApplicationData)
    if (-not $root) { throw 'Не удалось найти папку профиля Windows.' }
    Join-Path (Join-Path $root 'ZapretManager') 'vpn-profiles.json'
}

function Assert-VpnStoreItem {
    param([string]$Path, [bool]$Directory)

    if (-not [IO.Directory]::Exists($Path) -and -not [IO.File]::Exists($Path)) { return }
    $attributes = [IO.File]::GetAttributes($Path)
    if (($attributes -band [IO.FileAttributes]::ReparsePoint) -or
        [bool]($attributes -band [IO.FileAttributes]::Directory) -ne $Directory) {
        throw 'Хранилище VPN находится по недопустимому пути.'
    }
}

function Invoke-VpnStore {
    param([string]$Path, [scriptblock]$Action)

    $directory = Split-Path -Parent $Path
    $null = [IO.Directory]::CreateDirectory($directory)
    Assert-VpnStoreItem $directory $true
    $lockPath = "$Path.lock"
    Assert-VpnStoreItem $lockPath $false

    $timer = [Diagnostics.Stopwatch]::StartNew()
    $lock = $null
    while ($null -eq $lock -and $timer.ElapsedMilliseconds -lt 5000) {
        try {
            $lock = [IO.File]::Open($lockPath, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
        } catch [IO.IOException] {
            Start-Sleep -Milliseconds 60
        } catch [UnauthorizedAccessException] {
            throw 'Нет доступа к хранилищу VPN.'
        }
    }
    if ($null -eq $lock) { throw 'Хранилище VPN занято. Повторите попытку.' }
    try {
        Assert-VpnStoreItem $Path $false
        & $Action
    } finally {
        $lock.Dispose()
    }
}

function Read-VpnStore {
    param([string]$Path)

    if (-not [IO.File]::Exists($Path)) { return }
    try {
        if ([IO.FileInfo]::new($Path).Length -gt $script:vpnMaxStoreBytes) {
            throw 'Store size limit exceeded.'
        }
        $document = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($Path, $script:vpnEncoding)) -ErrorAction Stop
        if ($document.Schema -ne 1 -or $document.Profiles -isnot [array] -or $document.Profiles.Count -gt 64) {
            throw 'Invalid profile store format.'
        }
        $ids = @{}
        foreach ($profile in $document.Profiles) {
            if ($profile.Id -cnotmatch '^[0-9a-f]{32}$' -or $ids.ContainsKey($profile.Id) -or
                -not $script:vpnKinds.ContainsKey($profile.Scheme) -or $profile.Name -isnot [string] -or
                $profile.Name.Length -lt 1 -or $profile.Name.Length -gt 120 -or $profile.Name -match '[\p{Cc}\p{Cf}]' -or
                $profile.Secret -isnot [string] -or $profile.Secret.Length -gt 12000 -or
                ($null -ne $profile.ServerCache -and ($profile.ServerCache -isnot [string] -or $profile.ServerCache.Length -gt 2800000))) {
                throw 'Invalid profile record.'
            }
            $ids[$profile.Id] = $true
        }
        $document.Profiles
    } catch {
        throw 'Не удалось прочитать хранилище VPN. Сохранённые данные оставлены без изменений.'
    }
}

function Write-VpnStore {
    param([string]$Path, [AllowEmptyCollection()][object[]]$Profiles)

    $temporary = Join-Path (Split-Path -Parent $Path) ('vpn-profiles.' + [Guid]::NewGuid().ToString('N') + '.tmp')
    try {
        $text = ConvertTo-Json -InputObject @{ Schema = 1; Profiles = $Profiles } -Depth 4 -Compress
        if ($script:vpnEncoding.GetByteCount($text) -gt $script:vpnMaxStoreBytes) {
            throw 'Превышен размер хранилища VPN. Удалите неиспользуемые профили.'
        }
        [IO.File]::WriteAllText($temporary, $text, $script:vpnEncoding)
        if ([IO.File]::Exists($Path)) {
            [IO.File]::Replace($temporary, $Path, [NullString]::Value)
        } else {
            [IO.File]::Move($temporary, $Path)
        }
    } finally {
        if ([IO.File]::Exists($temporary)) { [IO.File]::Delete($temporary) }
    }
}

function Get-VpnRoutingFile {
    Join-Path (Split-Path -Parent (Get-VpnStorePath)) 'vpn-routing.json'
}

function ConvertTo-VpnApplicationPaths {
    param([AllowEmptyCollection()][object[]]$Paths)
    if ($Paths.Count -gt 128) { throw 'В каждом списке VPN можно указать до 128 приложений.' }
    $unique = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($path in $Paths) {
        # These paths are match strings. Neither the manager nor the elevated worker opens an application.
        if ($path -isnot [string] -or $path.Length -gt 1024 -or $path -notmatch '\A[A-Za-z]:\\[^:*?"<>|/\x00-\x1f]+\.exe\z' -or
            $path -match '\\(?:\.{1,2}|[^\\]*[. ])(?:\\|$)' -or [IO.Path]::GetFullPath($path) -cne $path) {
            throw 'Выберите файл .exe на локальном диске Windows.'
        }
        $path = $path.Substring(0,1).ToUpperInvariant() + $path.Substring(1)
        if ($unique.Add($path)) { $path }
    }
}

function Get-ZapretVpnApplicationPath {
    # Xray compares names case-sensitively; the picker can accept a manually typed spelling.
    # Resolve directory entry names here in the UI, never from an untrusted file in the elevated worker.
    param([Parameter(Mandatory)][string]$FilePath)
    $path = ConvertTo-VpnApplicationPaths @($FilePath)
    $actual = [IO.Path]::GetPathRoot($path)
    foreach ($part in $path.Substring($actual.Length).Split('\')) {
        $entry = [IO.DirectoryInfo]::new($actual).GetFileSystemInfos($part)
        if ($entry.Count -ne 1) { throw "Не удалось определить путь к приложению $FilePath." }
        $actual = Join-Path $actual $entry[0].Name
    }
    $actual
}

function Read-VpnRouting {
    $path = Get-VpnRoutingFile
    Assert-VpnStoreItem (Split-Path -Parent $path) $true
    try { $item = Get-Item -LiteralPath $path -Force -ErrorAction Stop }
    catch [Management.Automation.ItemNotFoundException] {
        return [pscustomobject]@{ Mode = 'All'; Include = @(); Exclude = @(); Revision = '' }
    }
    if ($item -isnot [IO.FileInfo] -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw 'Недопустимый тип файла настроек.'
    }
    Import-Module (Join-Path $PSScriptRoot 'ZapretManager.Components.psm1') -Function Open-ZapretMigrationFile -ErrorAction Stop
    $stream = Open-ZapretMigrationFile $path
    try {
        if ($stream.Length -gt 1MB) { throw 'Список приложений VPN слишком большой.' }
        $reader = [IO.BinaryReader]::new($stream)
        try { $bytes = $reader.ReadBytes([int]$stream.Length) } finally { $reader.Dispose() }
    } finally { $stream.Dispose() }
    $document = ConvertFrom-Json -InputObject $script:vpnEncoding.GetString($bytes) -ErrorAction Stop
    if ($document.Schema -ne 1 -or $document.Mode -cnotin 'All', 'Include', 'Exclude' -or
        $document.Include -isnot [array] -or $document.Exclude -isnot [array]) {
        throw 'Проверьте настройки маршрутизации приложений VPN.'
    }
    $sha = [Security.Cryptography.SHA256]::Create()
    try { $revision = [BitConverter]::ToString($sha.ComputeHash($bytes)).Replace('-', '') } finally { $sha.Dispose() }
    [pscustomobject]@{ Mode = $document.Mode; Include = @(ConvertTo-VpnApplicationPaths $document.Include)
        Exclude = @(ConvertTo-VpnApplicationPaths $document.Exclude); Revision = $revision }
}

function Get-ZapretVpnRouting {
    try { Read-VpnRouting } catch {
        # JSON, decoder and filesystem errors may quote arbitrary bytes from the input.
        throw 'Не удалось прочитать настройки маршрутизации VPN. Проверьте файл vpn-routing.json в папке ZapretManager профиля Windows.'
    }
}

function Set-ZapretVpnRouting {
    param([Parameter(Mandatory)][ValidateSet('All', 'Include', 'Exclude')][string]$Mode,
        [AllowEmptyCollection()][string[]]$Include = @(), [AllowEmptyCollection()][string[]]$Exclude = @(),
        [Parameter(Mandatory)][AllowEmptyString()][string]$Revision)
    $settings = @{ Schema = 1; Mode = $Mode; Include = @(ConvertTo-VpnApplicationPaths $Include); Exclude = @(ConvertTo-VpnApplicationPaths $Exclude) }
    if ($Mode -ne 'All' -and $settings[$Mode].Count -eq 0) { throw 'Добавьте хотя бы одно приложение в выбранный список.' }
    $path = Get-VpnRoutingFile
    Invoke-VpnStore $path {
        if ((Get-ZapretVpnRouting).Revision -cne $Revision) { throw 'Настройки VPN изменились в другом окне. Загрузите сохранённые настройки.' }
        $temporary = Join-Path (Split-Path -Parent $path) ('vpn-routing.' + [guid]::NewGuid().ToString('N') + '.tmp')
        try {
            [IO.File]::WriteAllText($temporary, ($settings | ConvertTo-Json -Depth 3), $script:vpnEncoding)
            if ([IO.File]::Exists($path)) { [IO.File]::Replace($temporary, $path, [NullString]::Value) }
            else { [IO.File]::Move($temporary, $path) }
        } finally { [IO.File]::Delete($temporary) }
        Get-ZapretVpnRouting
    }
}

function Convert-VpnSecret {
    param([string]$Value, [string]$Id, [ValidateSet('Link', 'Servers')][string]$Kind, [switch]$Decrypt)

    $bytes = $null
    $plain = $null
    try {
        if (-not ('System.Security.Cryptography.ProtectedData' -as [type])) {
            $assembly = if ($PSVersionTable.PSEdition -eq 'Desktop') { 'System.Security' }
                else { 'System.Security.Cryptography.ProtectedData' }
            Add-Type -AssemblyName $assembly -ErrorAction Stop
        }
        $entropy = [Text.Encoding]::ASCII.GetBytes("ZapretManager.VpnProfiles.1/$Id/$Kind")
        $scope = [Security.Cryptography.DataProtectionScope]::CurrentUser
        if ($Decrypt) {
            $bytes = [Convert]::FromBase64String($Value)
            $plain = [Security.Cryptography.ProtectedData]::Unprotect($bytes, $entropy, $scope)
            return $script:vpnEncoding.GetString($plain)
        }
        $plain = $script:vpnEncoding.GetBytes($Value)
        [Convert]::ToBase64String([Security.Cryptography.ProtectedData]::Protect($plain, $entropy, $scope))
    } catch {
        if ($Decrypt) { throw 'Не удалось расшифровать данные VPN для этой учётной записи Windows.' }
        throw 'Не удалось защитить данные VPN средствами Windows.'
    } finally {
        if ($null -ne $plain) { [Array]::Clear($plain, 0, $plain.Length) }
        if ($null -ne $bytes) { [Array]::Clear($bytes, 0, $bytes.Length) }
    }
}

function Read-VpnLink {
    param([string]$Link)

    $value = $Link.Trim(' ')
    $address = ($value -split '#', 2)[0]
    if ($value.Length -gt 8192 -or $value -match '[\p{Cc}]' -or
        $address -match '[\s\p{Cf}\\]' -or $address -match '%(?![0-9a-f]{2})' -or
        $address -notmatch '^(?<scheme>[a-z][a-z0-9+.-]*)://(?<body>.+)$') {
        throw 'Вставьте одну корректную ссылку VPN без переносов строк.'
    }
    $scheme = $Matches.scheme.ToLowerInvariant()
    $body = $Matches.body
    if ($scheme -eq 'yaml' -or -not $script:vpnKinds.ContainsKey($scheme)) {
        throw 'Этот формат VPN-ссылки не поддерживается.'
    }
    if ($script:vpnEncoding.GetByteCount($value) -gt 8192) {
        throw 'Ссылка VPN слишком длинная.'
    }

    $section = $body
    $opaque = $scheme -eq 'vmess' -or ($scheme -eq 'ss' -and $section -notmatch '@')
    if ($opaque) {
        if ($section -notmatch '^[A-Za-z0-9+/_-]+={0,2}$' -or ($section.TrimEnd('=')).Length % 4 -eq 1) {
            throw 'VPN-ссылка содержит неверный код профиля.'
        }
    } else {
        $uri = $null
        if (-not [Uri]::TryCreate($address, [UriKind]::Absolute, [ref]$uri) -or -not $uri.Host -or
            $uri.HostNameType -eq [UriHostNameType]::Unknown) {
            throw 'VPN-ссылка содержит неверный адрес.'
        }
        if ($scheme -eq 'https' -and $uri.UserInfo) {
            throw 'HTTPS-подписка должна быть без логина или пароля перед адресом.'
        }
        if ($scheme -notin @('https', 'hysteria2', 'hy2') -and (-not $uri.UserInfo -or $uri.Port -le 0)) {
            throw 'В VPN-ссылке отсутствуют данные подключения или порт.'
        }
    }
    [pscustomobject]@{ Scheme = $scheme; Value = $value }
}

function New-VpnProfileRow {
    param($Profile)

    [pscustomobject]@{
        Id = $Profile.Id
        Name = $Profile.Name
        Scheme = $Profile.Scheme
        Kind = $script:vpnKinds[$Profile.Scheme]
        AddedAt = ([datetimeoffset]$Profile.AddedAt).ToString('o')
    }
}

function Find-VpnProfile {
    param([object[]]$Profiles, [string]$Id)

    if ($Id -notmatch '^[0-9a-f]{32}$') { throw 'Профиль VPN не найден.' }
    foreach ($profile in $Profiles) {
        if ($profile.Id -ieq $Id) { return $profile }
    }
    throw 'Профиль VPN не найден.'
}

function Assert-VpnProfileName {
    param([string]$Name)

    if (-not $Name -or $Name.Length -gt 120 -or $Name -match '[\p{Cc}\p{Cf}]') {
        throw 'Введите название профиля длиной от 1 до 120 символов без переносов строк.'
    }
}

function Get-ZapretVpnProfiles {
    [CmdletBinding()]
    param()

    $path = Get-VpnStorePath
    if (-not [IO.File]::Exists($path)) { return }
    Invoke-VpnStore $path {
        foreach ($profile in @(Read-VpnStore $path)) { New-VpnProfileRow $profile }
    }
}

function Add-ZapretVpnProfile {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Link, [string]$Name = '')

    $validated = Read-VpnLink $Link
    $nameValue = $Name.Trim()
    if (-not $nameValue) { $nameValue = $script:vpnKinds[$validated.Scheme] }
    Assert-VpnProfileName $nameValue
    $path = Get-VpnStorePath
    Invoke-VpnStore $path {
        $profiles = @(Read-VpnStore $path)
        if ($profiles.Count -ge 64) { throw 'Можно сохранить до 64 профилей VPN.' }
        foreach ($saved in $profiles) {
            if ($saved.Scheme -eq $validated.Scheme -and
                (Convert-VpnSecret $saved.Secret $saved.Id Link -Decrypt) -ceq $validated.Value) {
                throw 'Эта ссылка VPN уже добавлена.'
            }
        }
        $id = [Guid]::NewGuid().ToString('N')
        $profile = [pscustomobject]@{
            Id = $id; Name = $nameValue; Scheme = $validated.Scheme
            AddedAt = [DateTimeOffset]::UtcNow.ToString('o')
            Secret = Convert-VpnSecret $validated.Value $id Link
            ServerCache = $null
        }
        Write-VpnStore $path ($profiles + @($profile))
        New-VpnProfileRow $profile
    }
}

function Rename-ZapretVpnProfile {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Name
    )

    $nameValue = $Name.Trim()
    Assert-VpnProfileName $nameValue
    $path = Get-VpnStorePath
    Invoke-VpnStore $path {
        $profiles = @(Read-VpnStore $path)
        $profile = Find-VpnProfile $profiles $Id
        if ($profile.Name -cne $nameValue) {
            $profile.Name = $nameValue
            Write-VpnStore $path $profiles
        }
        New-VpnProfileRow $profile
    }
}

function Get-ZapretVpnProfileLink {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Id)

    $path = Get-VpnStorePath
    $profile = Invoke-VpnStore $path { Find-VpnProfile @(Read-VpnStore $path) $Id }
    if ($profile.Scheme -eq 'yaml') { throw 'Локальный профиль YAML не содержит ссылки на подписку.' }
    Convert-VpnSecret $profile.Secret $profile.Id Link -Decrypt
}

function Remove-ZapretVpnProfile {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Id)

    $path = Get-VpnStorePath
    Invoke-VpnStore $path {
        $profiles = @(Read-VpnStore $path)
        $profile = Find-VpnProfile $profiles $Id
        Write-VpnStore $path @($profiles | Where-Object { $_.Id -cne $profile.Id })
    }
}

function Convert-VpnServer {
    param($Server)

    try {
        if ($Server.Id -notmatch '^[0-9a-f]{64}$' -or
            $Server.Name -isnot [string] -or $Server.Name.Length -gt 256 -or $Server.Name -match '[\p{Cc}\p{Cf}]' -or
            $Server.Protocol -notmatch '^[a-z][a-z0-9._-]{0,31}$' -or
            ($Server.Outbound -isnot [System.Collections.IDictionary] -and $Server.Outbound -isnot [pscustomobject])) {
            throw 'Invalid VPN server record.'
        }
        [pscustomobject]@{
            Id = $Server.Id.ToLowerInvariant(); Name = $Server.Name; Protocol = $Server.Protocol
            Outbound = $Server.Outbound
        }
    } catch {
        throw 'Некорректные данные VPN-сервера.'
    }
}

function ConvertTo-VpnServerCacheText {
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Servers)

    if ($Servers.Count -gt 500) { throw 'В подписке больше 500 VPN-серверов.' }
    $ids = @{}
    $normalized = @(foreach ($inputServer in $Servers) {
        $server = Convert-VpnServer $inputServer
        if ($ids.ContainsKey($server.Id)) { throw 'В подписке повторяется идентификатор VPN-сервера.' }
        $ids[$server.Id] = $true
        $server
    })
    try {
        $text = ConvertTo-Json -InputObject $normalized -Depth 24 -Compress -WarningAction Stop -ErrorAction Stop
    } catch {
        throw 'Не удалось подготовить данные VPN-серверов к сохранению.'
    }
    if ($script:vpnEncoding.GetByteCount($text) -gt $script:vpnMaxServerBytes) {
        throw 'Данные VPN-серверов превышают 2 МБ.'
    }
    $text
}

function Protect-VpnServerCache {
    param([string]$Text, [string]$Id)

    $encrypted = Convert-VpnSecret $Text $Id Servers
    $padding = $encrypted.Length - $encrypted.TrimEnd('=').Length
    if (($encrypted.Length / 4 * 3 - $padding) -gt $script:vpnMaxServerBytes) {
        throw 'Защищённые данные VPN-серверов превышают 2 МБ.'
    }
    $encrypted
}

function ConvertTo-VpnIdentityValue {
    param([object]$Value, [int]$Depth = 0)
    if ($Depth -gt 24) { throw 'Слишком много вложенных настроек VPN.' }
    if ($Value -is [array]) {
        $items = [object[]]::new($Value.Length)
        for ($i=0; $i -lt $items.Length; $i++) { $items[$i] = ConvertTo-VpnIdentityValue $Value[$i] ($Depth + 1) }
        return ,$items
    }
    if ($Value -is [Collections.IDictionary]) { $map = $Value }
    elseif ($Value -is [System.Management.Automation.PSCustomObject]) {
        $map = @{}
        foreach ($property in $Value.PSObject.Properties) { $map[$property.Name] = $property.Value }
    } else { return $Value }
    $keys = [string[]]@($map.psbase.Keys)
    [Array]::Sort($keys, [StringComparer]::Ordinal)
    $ordered = [ordered]@{}
    foreach ($key in $keys) { $ordered[$key] = ConvertTo-VpnIdentityValue $map[$key] ($Depth + 1) }
    $ordered
}

function Get-VpnServerIdentity {
    param($Server)
    # Include the complete outbound, including credentials and ordered arrays.
    # Only mapping key order can change across JSON and PowerShell representations.
    $value = ConvertTo-VpnIdentityValue $Server.Outbound
    ConvertTo-Json -InputObject $value -Compress -Depth 24 -ErrorAction Stop -WarningAction Stop
}

function Sync-VpnServerIds {
    param([object[]]$Previous, [object[]]$Servers)
    $known = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
    $reserved = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($entry in $Previous) {
        $key = Get-VpnServerIdentity $entry
        if (-not $known.ContainsKey($key)) { $known[$key] = [Collections.Generic.List[object]]::new() }
        $known[$key].Add($entry)
        [void]$reserved.Add($entry.Id)
    }
    $pending = [Collections.Generic.List[object]]::new()
    $updated = foreach ($entry in $Servers) {
        $copy = Convert-VpnServer $entry
        $key = Get-VpnServerIdentity $copy
        $candidates = if ($known.ContainsKey($key)) { ,$known[$key] }
        $match = $null
        if ($null -ne $candidates -and $candidates.Count) {
            foreach ($prior in $candidates) {
                if ($prior.Name -ceq $copy.Name) { $match = $prior; break }
            }
        }
        if ($match) {
            $copy.Id = $match.Id
            [void]$candidates.Remove($match)
        } else {
            $pending.Add([pscustomobject]@{Server=$copy; Candidates=$candidates})
        }
        $copy
    }
    # Reserve exact-name matches before assigning renamed duplicates. Each
    # previous ID can be consumed once, even when aliases share the same exit.
    foreach ($item in $pending) {
        if ($null -ne $item.Candidates -and $item.Candidates.Count) {
            $item.Server.Id = $item.Candidates[0].Id
            $item.Candidates.RemoveAt(0)
        } elseif ($reserved.Contains($item.Server.Id)) {
            $item.Server.Id = [guid]::NewGuid().ToString('N') + [guid]::NewGuid().ToString('N')
        }
    }
    $updated
}

function Save-ZapretVpnServers {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Id, [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Servers)

    if ($Servers.Count -gt 500) { throw 'В подписке больше 500 VPN-серверов.' }
    if ($Servers.Count -eq 0) { throw 'Подписка не вернула доступных серверов. Сохранённый список оставлен без изменений.' }
    $path = Get-VpnStorePath
    Invoke-VpnStore $path {
        $profiles = @(Read-VpnStore $path)
        $profile = Find-VpnProfile $profiles $Id
        $previous = @()
        if ($profile.ServerCache) {
            try {
                $cached = Convert-VpnSecret $profile.ServerCache $profile.Id Servers -Decrypt
                $previous = ConvertFrom-Json -InputObject $cached -ErrorAction Stop
            } catch { $previous = @() }
        }
        $updated = Sync-VpnServerIds $previous $Servers
        $text = ConvertTo-VpnServerCacheText @($updated)
        $profile.ServerCache = Protect-VpnServerCache $text $profile.Id
        Write-VpnStore $path $profiles
    }
}

function Import-ZapretVpnYamlProfile {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$LiteralPath, [string]$Name = '')

    Import-Module (Join-Path $PSScriptRoot 'ZapretManager.VpnYaml.psm1') -Scope Local -ErrorAction Stop
    $parsed = Read-ZapretVpnYamlServers -LiteralPath $LiteralPath
    $label = $Name.Trim()
    if (-not $label) {
        $label = ([IO.Path]::GetFileNameWithoutExtension($LiteralPath) -replace '[\p{Cc}\p{Cf}]', '').Trim()
        if ($label.Length -gt 120) { $label = $label.Substring(0, 120) }
        if (-not $label) { $label = 'YAML-профиль' }
    }
    Assert-VpnProfileName $label
    $id = [Guid]::NewGuid().ToString('N')
    $text = ConvertTo-VpnServerCacheText $parsed.Servers
    $profile = [pscustomobject]@{
        Id = $id; Name = $label; Scheme = 'yaml'; AddedAt = [DateTimeOffset]::UtcNow.ToString('o')
        Secret = Convert-VpnSecret 'yaml' $id Link
        ServerCache = Protect-VpnServerCache $text $id
    }
    $path = Get-VpnStorePath
    Invoke-VpnStore $path {
        $profiles = @(Read-VpnStore $path)
        if ($profiles.Count -ge 64) { throw 'Можно сохранить до 64 профилей VPN.' }
        Write-VpnStore $path ($profiles + @($profile))
        $row = New-VpnProfileRow $profile
        $row | Add-Member -NotePropertyName ServerCount -NotePropertyValue $parsed.Servers.Count
        $row | Add-Member -NotePropertyName Skipped -NotePropertyValue $parsed.Skipped
        $row
    }
}

function Read-VpnServers {
    param([string]$Id)

    $path = Get-VpnStorePath
    $profile = Invoke-VpnStore $path { Find-VpnProfile @(Read-VpnStore $path) $Id }
    if (-not $profile.ServerCache) { return }
    $text = Convert-VpnSecret $profile.ServerCache $profile.Id Servers -Decrypt
    try {
        $servers = ConvertFrom-Json -InputObject $text -ErrorAction Stop
        foreach ($server in $servers) { $server }
    } catch {
        throw 'Не удалось прочитать список VPN-серверов.'
    }
}

function Get-ZapretVpnServers {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Id, [switch]$IncludeOutbound)

    foreach ($server in @(Read-VpnServers $Id)) {
        if ($null -ne $server) {
            if ($IncludeOutbound) { $server }
            else { [pscustomobject]@{ Id = $server.Id; Name = $server.Name; Protocol = $server.Protocol } }
        }
    }
}

function Get-ZapretVpnServer {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Id, [Parameter(Mandatory)][string]$ServerId)

    if ($ServerId -notmatch '^[0-9a-f]{64}$') { throw 'VPN-сервер не найден.' }
    foreach ($server in @(Read-VpnServers $Id)) {
        if ($null -ne $server -and $server.Id -ieq $ServerId) { return $server }
    }
    throw 'VPN-сервер не найден.'
}

Export-ModuleMember -Function Get-ZapretVpnProfiles, Add-ZapretVpnProfile, Rename-ZapretVpnProfile, Get-ZapretVpnProfileLink, Remove-ZapretVpnProfile,
    Save-ZapretVpnServers, Get-ZapretVpnServers, Get-ZapretVpnServer, Import-ZapretVpnYamlProfile, Get-ZapretVpnRouting, Set-ZapretVpnRouting, Get-ZapretVpnApplicationPath
