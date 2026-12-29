Set-StrictMode -Version 2.0

$script:interfaceName = 'ZapretManagerVPN'
$script:engineTag = 'v1.14.7'
$script:engineVersion = '1.14.7'
$script:archiveDigest = '61b1041bf371c8c275fca15987419110a1a4f4fae3221d89b40c6b4b84cb9924'
$script:engineFiles = @('sing-box.exe', 'libcronet.dll', 'LICENSE')

function Get-VpnEngineSpec {
    param([ValidateSet('SingBox', 'Xray')][string]$Core)

    if ($Core -eq 'Xray') {
        return @{
            Version = '26.11.9'; Tag = 'v26.11.9'; Repository = 'XTLS/Xray-core'; ArchiveName = 'Xray-windows-64.zip'
            Digest = '1262522266337b824f07beb8e1375786b437683b3890105469088f8e17e0a69d'
            Files = @('xray.exe', 'wintun.dll', 'geoip.dat', 'geosite.dat', 'LICENSE', 'LICENSE-Wintun')
            Folder = 'xray-26.11.9'; Prefix = ''; Binary = 'xray.exe'
        }
    }
    @{
        Version = $script:engineVersion; Tag = $script:engineTag; Repository = 'SagerNet/sing-box'
        ArchiveName = "sing-box-$($script:engineVersion)-windows-amd64.zip"
        Digest = $script:archiveDigest; Files = $script:engineFiles
        Folder = 'engine-' + $script:engineVersion; Prefix = "sing-box-$($script:engineVersion)-windows-amd64/"
        Binary = 'sing-box.exe'
    }
}
$script:tunnelRoutes = @('0.0.0.0/1', '128.0.0.0/1', '::/1', '8000::/1')

function Get-VpnEngineRoot {
    $programs = [Environment]::GetFolderPath([Environment+SpecialFolder]::ProgramFiles)
    if (-not $programs) { throw 'Не удалось определить папку Program Files.' }
    Join-Path $programs 'ZapretManager VPN'
}

function Assert-VpnAdministrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    try {
        if (-not ([Security.Principal.WindowsPrincipal]::new($identity)).IsInRole(
            [Security.Principal.WindowsBuiltInRole]::Administrator)) {
            throw 'Для управления VPN подтвердите запрос прав администратора Windows.'
        }
    } finally { $identity.Dispose() }
}

function Initialize-VpnEngineRoot {
    $root = Get-VpnEngineRoot
    $admins = [Security.Principal.SecurityIdentifier]::new([Security.Principal.WellKnownSidType]::BuiltinAdministratorsSid, $null)
    $system = [Security.Principal.SecurityIdentifier]::new([Security.Principal.WellKnownSidType]::LocalSystemSid, $null)
    $users = [Security.Principal.SecurityIdentifier]::new([Security.Principal.WellKnownSidType]::BuiltinUsersSid, $null)
    if (-not [IO.Directory]::Exists($root)) {
        $acl = [Security.AccessControl.DirectorySecurity]::new()
        $acl.SetOwner($admins)
        $acl.SetAccessRuleProtection($true, $false)
        $inherit = [Security.AccessControl.InheritanceFlags]'ContainerInherit,ObjectInherit'
        foreach ($sid in @($admins, $system, $users)) {
            $rights = if ($sid -eq $users) { 'ReadAndExecute' } else { 'FullControl' }
            $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
                $sid, [Security.AccessControl.FileSystemRights]$rights, $inherit,
                [Security.AccessControl.PropagationFlags]::None, [Security.AccessControl.AccessControlType]::Allow))
        }
        if ($PSVersionTable.PSEdition -eq 'Desktop') {
            [void][IO.Directory]::CreateDirectory($root, $acl)
        } else {
            [void][IO.FileSystemAclExtensions]::CreateDirectory([IO.DirectoryInfo]::new($root), $acl)
        }
    }
    if ([IO.File]::GetAttributes($root) -band [IO.FileAttributes]::ReparsePoint) {
        throw 'Папка VPN ссылается на другое расположение.'
    }
    $actual = Get-Acl -LiteralPath $root -ErrorAction Stop
    if ($actual.GetOwner([Security.Principal.SecurityIdentifier]) -notin $admins, $system -or -not $actual.AreAccessRulesProtected) {
        throw 'Папка VPN имеет неожиданные права доступа.'
    }
    $write = [Security.AccessControl.FileSystemRights]'Write,Delete,DeleteSubdirectoriesAndFiles,ChangePermissions,TakeOwnership'
    foreach ($rule in $actual.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier])) {
        if ($rule.AccessControlType -eq 'Allow' -and ($rule.FileSystemRights -band $write) -and
            $rule.IdentityReference -notin $admins, $system) { throw 'Права на запись в папку VPN слишком широкие.' }
    }
    $root
}

function Get-VpnEngineJson {
    param([string]$Path)
    try {
        if ([IO.File]::Exists($Path) -and
            -not ([IO.File]::GetAttributes($Path) -band [IO.FileAttributes]::ReparsePoint) -and
            ([IO.FileInfo]::new($Path)).Length -le 16KB) {
            [IO.File]::ReadAllText($Path) | ConvertFrom-Json -ErrorAction Stop
        }
    } catch {}
}

function Set-VpnEngineJson {
    param([string]$Path, [object]$Value)
    $temp = Join-Path (Split-Path -Parent $Path) ('.state-' + [guid]::NewGuid().ToString('N'))
    try {
        $json = $Value | ConvertTo-Json -Depth 6 -Compress
        [IO.File]::WriteAllText($temp, $json, [Text.UTF8Encoding]::new($false))
        if ([IO.File]::Exists($Path)) { [IO.File]::Replace($temp, $Path, [NullString]::Value) }
        else { [IO.File]::Move($temp, $Path) }
    } finally { if ([IO.File]::Exists($temp)) { [IO.File]::Delete($temp) } }
}

function Get-VerifiedVpnEngine {
    param([string]$Root, $Spec)
    $engine = Join-Path $Root $Spec.Folder
    if (-not [IO.Directory]::Exists($engine) -or
        ([IO.File]::GetAttributes($engine) -band [IO.FileAttributes]::ReparsePoint)) { return }
    $metadata = Get-VpnEngineJson (Join-Path $engine 'integrity.json')
    if ($null -eq $metadata -or $metadata.Version -ne $Spec.Version -or $metadata.ArchiveSha256 -ne $Spec.Digest) { return }
    foreach ($file in $Spec.Files) {
        $path = Join-Path $engine $file
        $hash = $metadata.Files.PSObject.Properties[$file]
        if ($null -eq $hash -or -not [IO.File]::Exists($path) -or
            ([IO.File]::GetAttributes($path) -band [IO.FileAttributes]::ReparsePoint) -or
            (Get-FileHash -LiteralPath $path -Algorithm SHA256 -ErrorAction Stop).Hash -ine [string]$hash.Value) { return }
    }
    Join-Path $engine $Spec.Binary
}

function Install-VpnEngine {
    param([string]$Root, [ValidateSet('SingBox', 'Xray')][string]$Core = 'SingBox', [switch]$BundledOnly)
    $architecture = $env:PROCESSOR_ARCHITECTURE
    if ($env:PROCESSOR_ARCHITEW6432) { $architecture = $env:PROCESSOR_ARCHITEW6432 }
    if ($architecture -ne 'AMD64') { throw 'VPN-движок этой сборки рассчитан на Windows x64.' }
    $spec = Get-VpnEngineSpec $Core
    $verified = Get-VerifiedVpnEngine $Root $spec
    if ($verified) { return $verified }

    $destination = Join-Path $Root $spec.Folder
    if ([IO.Directory]::Exists($destination)) {
        throw "Файлы движка повреждены. Удалите папку $($spec.Folder) через администратора и попробуйте снова."
    }
    $stage = Join-Path $Root ('.download-' + [guid]::NewGuid().ToString('N'))
    [void][IO.Directory]::CreateDirectory($stage)
    $zipPath = Join-Path $stage 'download.zip'
    $downloadProgress = $ProgressPreference
    $ProgressPreference = 'SilentlyContinue'
    $originalTls = [Net.ServicePointManager]::SecurityProtocol
    if ($PSVersionTable.PSEdition -eq 'Desktop') { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 }
    try {
        Import-Module (Join-Path $PSScriptRoot 'ZapretManager.Offline.psm1') -ErrorAction Stop
        $bundled = Save-ZapretBundledAsset -Product $Core -Tag $spec.Tag -ExpectedSha256 $spec.Digest -Destination $zipPath
        if (-not $bundled) {
        if ($BundledOnly) { throw 'Встроенный архив VPN-движка недоступен.' }
        $headers = @{ 'User-Agent' = 'ZapretManager/1.0'; 'Accept' = 'application/vnd.github+json' }
        $api = "https://api.github.com/repos/$($spec.Repository)/releases/tags/$($spec.Tag)"
        $assetName = $spec.ArchiveName
        $url = "https://github.com/$($spec.Repository)/releases/download/$($spec.Tag)/$assetName"
        try {
            $release = Invoke-RestMethod -Uri $api -Headers $headers -UseBasicParsing -MaximumRedirection 0 -TimeoutSec 20 -ErrorAction Stop
            $assets = @($release.assets | Where-Object name -ceq $assetName)
        } catch { throw 'Не удалось получить официальный релиз VPN-движка с GitHub.' }
        if ($release.tag_name -cne $spec.Tag -or $release.prerelease -or $release.draft -or $assets.Count -ne 1 -or
            $assets[0].browser_download_url -cne $url -or $assets[0].state -cne 'uploaded' -or
            $assets[0].digest -ine ('sha256:' + $spec.Digest) -or $assets[0].size -le 0 -or $assets[0].size -gt 70MB) {
            throw 'Контрольные данные официального архива VPN-движка не совпадают.'
        }

        try {
            $request = [Net.HttpWebRequest]::Create($url)
            $request.UserAgent = 'ZapretManager/1.0'
            $request.Timeout = 30000
            $request.ReadWriteTimeout = 20000
            $request.MaximumAutomaticRedirections = 4
            $response = $request.GetResponse()
            try {
                if ($response.ResponseUri.Scheme -ne 'https' -or
                    $response.ResponseUri.Host -notin 'github.com', 'release-assets.githubusercontent.com', 'objects.githubusercontent.com' -or
                    ($response.ContentLength -ge 0 -and $response.ContentLength -ne [long]$assets[0].size)) {
                    throw 'Invalid response from GitHub.'
                }
                $inputStream = $response.GetResponseStream()
                $outputStream = [IO.File]::Open($zipPath, [IO.FileMode]::CreateNew)
                try {
                    $buffer = [byte[]]::new(65536)
                    $total = 0L
                    $clock = [Diagnostics.Stopwatch]::StartNew()
                    while (($read = $inputStream.Read($buffer, 0, $buffer.Length)) -gt 0) {
                        $total += $read
                        if ($total -gt [long]$assets[0].size -or $clock.Elapsed.TotalSeconds -gt 100) {
                            throw 'Invalid download length or time.'
                        }
                        $outputStream.Write($buffer, 0, $read)
                    }
                    if ($total -ne [long]$assets[0].size) { throw 'Incomplete download.' }
                } finally { $outputStream.Dispose(); $inputStream.Dispose() }
            } finally { $response.Dispose() }
        } catch { throw 'Не удалось скачать официальный архив VPN-движка.' }
        }
        if ((Get-FileHash -LiteralPath $zipPath -Algorithm SHA256 -ErrorAction Stop).Hash -ine $spec.Digest) {
            throw 'SHA-256 архива VPN-движка не совпадает.'
        }

        Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction Stop
        $archive = [IO.Compression.ZipFile]::OpenRead($zipPath)
        $hashes = @{}
        try {
            foreach ($file in $spec.Files) {
                $entry = $archive.GetEntry($spec.Prefix + $file)
                if ($null -eq $entry -or $entry.Length -lt 1 -or $entry.Length -gt 150MB) {
                    throw 'Неизвестный формат официального архива VPN-движка.'
                }
                $target = Join-Path $stage $file
                [IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $target, $false)
                $hashes[$file] = (Get-FileHash -LiteralPath $target -Algorithm SHA256 -ErrorAction Stop).Hash
            }
        } finally { $archive.Dispose() }
        [IO.File]::Delete($zipPath)
        Set-VpnEngineJson (Join-Path $stage 'integrity.json') @{
            Version = $spec.Version; ArchiveSha256 = $spec.Digest; Files = $hashes
        }
        [IO.Directory]::Move($stage, $destination)
        Join-Path $destination $spec.Binary
    } finally {
        $ProgressPreference = $downloadProgress
        if ($PSVersionTable.PSEdition -eq 'Desktop') { [Net.ServicePointManager]::SecurityProtocol = $originalTls }
        if ([IO.Directory]::Exists($stage) -and -not ([IO.File]::GetAttributes($stage) -band [IO.FileAttributes]::ReparsePoint)) {
            foreach ($file in @($spec.Files) + @('download.zip', 'integrity.json')) {
                [IO.File]::Delete((Join-Path $stage $file))
            }
            [IO.Directory]::Delete($stage, $false)
        }
    }
}

function Invoke-ZapretVpnProbeEngines {
    [CmdletBinding()]
    param([Parameter(Mandatory)][scriptblock]$Operation)

    $parent = if ($env:ZAPRET_MANAGER_OFFLINE_DIR) { $PSScriptRoot } else { [IO.Path]::GetTempPath() }
    $root = [IO.Path]::GetFullPath((Join-Path $parent ('zvp-' + [guid]::NewGuid().ToString('N'))))
    $cores = @('SingBox', 'Xray')
    [void][IO.Directory]::CreateDirectory($root)
    try {
        $binaries = @{}
        $running = Get-ManagedVpnRecord
        foreach ($core in $cores) {
            $bundled = Install-VpnEngine -Root $root -Core $core -BundledOnly
            $binaries[$core] = $bundled
            if ($running -and $running.Record.PSObject.Properties['Uplink']) {
                # The TUN routes only these precise installed paths directly.
                # A temporary copy would test a second VPN on top of the first.
                $spec = Get-VpnEngineSpec $core
                try {
                    $installed = Get-VerifiedVpnEngine (Get-VpnEngineRoot) $spec
                    if ($installed) {
                        $trusted = Get-VpnEngineJson (Join-Path (Split-Path -Parent $bundled) 'integrity.json')
                        foreach ($file in $spec.Files) {
                            $path = Join-Path (Split-Path -Parent $installed) $file
                            if ((Get-FileHash -LiteralPath $path -Algorithm SHA256 -ErrorAction Stop).Hash -ine
                                    $trusted.Files.PSObject.Properties[$file].Value) { throw 'VPN binary does not match bundle.' }
                        }
                        $binaries[$core] = $installed
                    }
                } catch { $binaries[$core] = $bundled }
            }
        }
        & $Operation $binaries
    } finally {
        if ([IO.Directory]::Exists($root) -and -not ([IO.File]::GetAttributes($root) -band [IO.FileAttributes]::ReparsePoint)) {
            foreach ($core in $cores) {
                $spec = Get-VpnEngineSpec $core
                $folder = Join-Path $root $spec.Folder
                if ([IO.Directory]::Exists($folder) -and -not ([IO.File]::GetAttributes($folder) -band [IO.FileAttributes]::ReparsePoint)) {
                    foreach ($file in @($spec.Files) + @('integrity.json')) {
                        [IO.File]::Delete((Join-Path $folder $file))
                    }
                    [IO.Directory]::Delete($folder)
                }
            }
            [IO.Directory]::Delete($root)
        }
    }
}

function Initialize-VpnProcessApi {
    if ('ZapretManager.VpnProcess' -as [type]) { return }
    Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Text;

namespace ZapretManager {
    public static class VpnProcess {
        [DllImport("kernel32.dll", SetLastError=true)] static extern IntPtr OpenProcess(uint flags, bool inherit, int id);
        [DllImport("kernel32.dll", SetLastError=true)] static extern bool CloseHandle(IntPtr handle);
        [DllImport("kernel32.dll", SetLastError=true)] static extern bool GetProcessTimes(IntPtr handle, out long create, out long exit, out long kernel, out long user);
        [DllImport("kernel32.dll", SetLastError=true)] static extern bool GetExitCodeProcess(IntPtr handle, out uint exitCode);
        [DllImport("kernel32.dll", SetLastError=true, CharSet=CharSet.Unicode)] static extern bool QueryFullProcessImageName(IntPtr handle, int flags, StringBuilder image, ref int length);
        [DllImport("kernel32.dll", SetLastError=true)] static extern bool TerminateProcess(IntPtr handle, uint code);
        [DllImport("kernel32.dll", SetLastError=true)] static extern uint WaitForSingleObject(IntPtr handle, uint timeout);
        public sealed class Identity {
            public readonly string Path;
            public readonly long Creation;
            public Identity(string path, long creation) { Path = path; Creation = creation; }
        }
        private static Identity Read(IntPtr handle) {
            long created, exited, kernel, user;
            uint status;
            if (!GetExitCodeProcess(handle, out status) || status != 259 ||
                !GetProcessTimes(handle, out created, out exited, out kernel, out user)) return null;
            int length = 32768;
            var path = new StringBuilder(length);
            return QueryFullProcessImageName(handle, 0, path, ref length) ? new Identity(path.ToString(), created) : null;
        }
        public static Identity Get(int id) {
            IntPtr handle = OpenProcess(0x1000, false, id);
            if (handle == IntPtr.Zero) return null;
            try { return Read(handle); } finally { CloseHandle(handle); }
        }
        public static bool Stop(int id, string path, long created) {
            IntPtr handle = OpenProcess(0x101001, false, id);
            if (handle == IntPtr.Zero) return false;
            try {
                var found = Read(handle);
                if (found == null || found.Creation != created ||
                    !String.Equals(found.Path, path, StringComparison.OrdinalIgnoreCase)) return false;
                if (!TerminateProcess(handle, 0)) throw new Win32Exception();
                if (WaitForSingleObject(handle, 5000) != 0) throw new InvalidOperationException("VPN process did not stop.");
                return true;
            } finally { CloseHandle(handle); }
        }
    }
}
'@ -ErrorAction Stop
}

function Get-ManagedVpnRecord {
    $root = Get-VpnEngineRoot
    if (-not [IO.Directory]::Exists($root) -or
        ([IO.File]::GetAttributes($root) -band [IO.FileAttributes]::ReparsePoint)) { return }
    $record = Get-VpnEngineJson (Join-Path $root 'connection.json')
    if ($null -eq $record) { return }
    try {
        if ($record.EngineVersion -notmatch '^\d+\.\d+\.\d+$' -or
            $record.ProcessId -lt 1 -or $record.Creation -notmatch '^\d{12,20}$') { return }
        $core = if ($record.PSObject.Properties['Core'] -and $record.Core -eq 'Xray') { 'Xray' } else { 'SingBox' }
        $directory = if ($core -eq 'Xray') { 'xray-' + $record.EngineVersion } else { 'engine-' + $record.EngineVersion }
        $binaryName = if ($core -eq 'Xray') { 'xray.exe' } else { 'sing-box.exe' }
        $path = Join-Path (Join-Path $root $directory) $binaryName
        Initialize-VpnProcessApi
        $identity = [ZapretManager.VpnProcess]::Get([int]$record.ProcessId)
        if ($identity -and $identity.Path -ieq $path -and $identity.Creation -eq [long]$record.Creation) {
            return [pscustomobject]@{ Record = $record; Path = $path; Core = $core }
        }
    } catch {}
}

function Get-ZapretManagedVpnState {
    [CmdletBinding()]
    param()
    $running = Get-ManagedVpnRecord
    $state = [pscustomobject]@{
        Running = $null -ne $running
        NeedsReconnect = $false
        ProbeSession = ''
        ProfileId = $null
        ServerId = $null
        ServerName = $null
        EngineName = $null
        EngineVersion = $null
        InterfaceName = $script:interfaceName
    }
    if ($running) {
        $state.ProfileId = [string]$running.Record.ProfileId
        $state.ServerId = [string]$running.Record.ServerId
        $state.ServerName = [string]$running.Record.ServerName
        $state.EngineName = if ($running.Core -eq 'Xray') { 'Xray' } else { 'sing-box' }
        $state.EngineVersion = [string]$running.Record.EngineVersion
        $state.NeedsReconnect = -not $running.Record.PSObject.Properties['Uplink']
        if (-not $state.NeedsReconnect) {
            $state.ProbeSession = [string]$running.Record.Uplink.Creation
            $state.EngineName = if ($running.Record.Uplink.Core -ceq 'Xray') { 'Xray' } else { 'sing-box' }
            $state.EngineVersion = [string]$running.Record.Uplink.Version
        }
    }
    $state
}

function ConvertTo-VpnOptionMap {
    param([object]$Value)
    if ($Value -is [Collections.IDictionary]) { return $Value }
    if ($Value -isnot [pscustomobject]) { throw 'Неверная структура настроек VPN.' }
    $map = @{}
    foreach ($property in $Value.PSObject.Properties) {
        if ($property.MemberType -ne 'NoteProperty') { throw 'Неверная структура настроек VPN.' }
        $map[$property.Name] = $property.Value
    }
    $map
}

function Copy-VpnOptions {
    param([object]$Value, [hashtable]$Schema)
    $map = ConvertTo-VpnOptionMap $Value
    if ($map.Count -gt 32) { throw 'Слишком много параметров VPN.' }
    $safe = @{}
    foreach ($key in $map.Keys) {
        if ($key -isnot [string] -or -not $Schema.ContainsKey($key.ToLowerInvariant())) {
            throw 'Профиль содержит неизвестные настройки VPN.'
        }
        $item = $map[$key]
        $kind = $Schema[$key.ToLowerInvariant()]
        if ($kind -is [hashtable]) { $copy = Copy-VpnOptions $item $kind }
        elseif ($kind -eq 'headers') {
            $headers = ConvertTo-VpnOptionMap $item
            if ($headers.Count -gt 16) { throw 'Слишком много заголовков VPN.' }
            $copy = @{}
            foreach ($header in $headers.Keys) {
                if ($header -notmatch '^[a-zA-Z0-9-]{1,64}$') { throw 'Неверное имя заголовка VPN.' }
                $copy[$header] = Copy-VpnTextList $headers[$header]
            }
        } elseif ($kind -in 'list', 'textOrList') {
            if ($kind -eq 'textOrList' -and $item -is [string]) { $copy = Copy-VpnText $item }
            else { $copy = Copy-VpnTextList $item }
        } elseif ($kind -eq 'text') { $copy = Copy-VpnText $item }
        elseif ($kind -eq 'bool' -and $item -is [bool]) { $copy = $item }
        elseif ($kind -eq 'int' -and ($item -is [int] -or $item -is [long]) -and $item -ge 0 -and $item -le [int]::MaxValue) {
            $copy = [int]$item
        } else { throw 'Неверный тип одного из параметров VPN.' }
        $safe[$key.ToLowerInvariant()] = $copy
    }
    $safe
}

function Copy-VpnText {
    param([object]$Value)
    if ($Value -isnot [string] -or $Value.Length -gt 4096 -or $Value -match '[\x00-\x1f\x7f]') {
        throw 'Неверное текстовое значение в настройках VPN.'
    }
    $Value
}

function Copy-VpnTextList {
    param([object]$Value)
    if ($Value -isnot [string] -and $Value -isnot [Collections.IList]) {
        throw 'Неверный список в настройках VPN.'
    }
    if (@($Value).Count -gt 16) { throw 'Слишком длинный список в настройках VPN.' }
    $items = @(foreach ($item in @($Value)) { Copy-VpnText $item })
    return ,([string[]]$items)
}

function New-SingBoxVpnOutbound {
    param([Parameter(Mandatory)][object]$Outbound)
    $schema = @{
        type = 'text'; server = 'text'; server_port = 'int'; uuid = 'text'; password = 'text'
        security = 'text'; alter_id = 'int'; flow = 'text'; packet_encoding = 'text'
        method = 'text'; plugin = 'text'; plugin_opts = 'text'; congestion_control = 'text'
        udp_relay_mode = 'text'; username = 'text'; network = 'text'; up_mbps = 'int'; down_mbps = 'int'
        global_padding = 'bool'; authenticated_length = 'bool'; auth = 'text'
        obfs = @{ type = 'text'; password = 'text' }
        transport = @{
            type = 'text'; path = 'text'; headers = 'headers'; host = 'textOrList'; service_name = 'text'
            max_early_data = 'int'; early_data_header_name = 'text'
        }
        tls = @{
            enabled = 'bool'; server_name = 'text'; insecure = 'bool'; alpn = 'list'
            utls = @{ enabled = 'bool'; fingerprint = 'text' }
            reality = @{ enabled = 'bool'; public_key = 'text'; short_id = 'text' }
        }
    }
    $outboundCopy = Copy-VpnOptions $Outbound $schema
    if ($outboundCopy['type'] -notin 'vless', 'vmess', 'trojan', 'shadowsocks', 'hysteria2', 'hysteria', 'tuic', 'socks', 'http', 'anytls') {
        throw 'Этот протокол ещё не поддерживается VPN-движком приложения.'
    }
    if (-not $outboundCopy['server'] -or $outboundCopy['server_port'] -lt 1 -or $outboundCopy['server_port'] -gt 65535) {
        throw 'У профиля VPN нет корректного адреса сервера или порта.'
    }
    if ($outboundCopy.ContainsKey('plugin') -and $outboundCopy['plugin'] -notin 'obfs-local', 'v2ray-plugin') {
        throw 'Плагин Shadowsocks этого профиля не поддерживается.'
    }
    if ($outboundCopy['plugin_opts']) {
        foreach ($option in ($outboundCopy['plugin_opts'] -split ';')) {
            if ($option -and $option -notmatch '^(?:obfs|obfs-host|mode|tls|host|path|mux|loglevel)(?:=.*)?$') {
                throw 'Профиль содержит неизвестные настройки плагина Shadowsocks.'
            }
        }
    }
    $outboundCopy.tag = 'vpn'
    $outboundCopy.domain_resolver = 'bootstrap'
    $outboundCopy
}

function New-SingBoxBootstrapDns {
    @{ type = 'https'; tag = 'bootstrap'; server = '1.1.1.1'; tls = @{ enabled = $true; server_name = 'cloudflare-dns.com' } }
}

function New-ZapretVpnEngineConfiguration {
    param([Parameter(Mandatory,ParameterSetName="Server")][object]$Outbound, [Parameter(Mandatory,ParameterSetName="Router")][switch]$Router)

    @{
        log = @{ disabled = $true }
        dns = @{
            servers = @(
                New-SingBoxBootstrapDns
                @{ type = 'https'; tag = 'tunneled-dns'; server = '1.1.1.1'; detour = 'vpn'; tls = @{ enabled = $true; server_name = 'cloudflare-dns.com' } }
            )
            final = 'tunneled-dns'
        }
        inbounds = @(@{
            type = 'tun'; tag = 'win-tun'; interface_name = $script:interfaceName
            address = @('172.31.255.1/30', 'fd54:5a50:4d00::1/126'); mtu = 1500
            auto_route = $true; strict_route = $true; stack = 'system'; dns_mode = 'hijack'
            route_address = $script:tunnelRoutes
        })
        outbounds = @(if (-not $Router) { New-SingBoxVpnOutbound $Outbound })
        route = @{
            auto_detect_interface = $true; default_domain_resolver = 'bootstrap'; final = 'vpn'
            rules = @(@{ port = 53; action = 'hijack-dns' })
        }
    }
}

function Get-VpnCoreForOutbound {
    param([object]$Outbound)

    $options = ConvertTo-VpnOptionMap $Outbound
    if ($options['type'] -eq 'vless') {
        $transport = if ($options['transport']) { ConvertTo-VpnOptionMap $options['transport'] }
        if (($transport -and $transport['type'] -eq 'xhttp') -or
            ($options['encryption'] -and $options['encryption'] -ne 'none')) { return 'Xray' }
    }
    'SingBox'
}

function New-VpnCoreConfiguration {
    param([string]$Core, [object]$Outbound, $Routing)

    if ($Core -eq 'Xray') {
        Import-Module (Join-Path $PSScriptRoot 'ZapretManager.VpnXray.psm1') -ErrorAction Stop
        $config = New-ZapretXrayVpnConfiguration -Outbound $Outbound
    } elseif ($Core -eq 'Router') { $config = New-ZapretVpnEngineConfiguration -Router } else { $config = New-ZapretVpnEngineConfiguration -Outbound $Outbound }
    if (-not $Routing -or $Routing.Mode -ceq 'All') { return $config }
    if ($Routing.Mode -cnotin 'Include', 'Exclude') { throw 'Неизвестный режим маршрутизации VPN.' }

    $selected = [string[]]$Routing.($Routing.Mode)
    if (-not $selected.Count) { throw 'В выбранном списке маршрутизации VPN нет приложений.' }
    $target = if ($Routing.Mode -ceq 'Include') { 'vpn' } else { 'direct' }
    # Preserving the VPN default also protects traffic whose process Windows could not identify.
    if ($Core -eq 'Xray') {
        $config.outbounds[0].tag = 'vpn'
        $config.outbounds += @{ tag = 'direct'; protocol = 'freedom'; settings = @{} }
        $rules = @(
            @{ type = 'field'; port = '53'; outboundTag = 'vpn' }
            @{ type = 'field'; process = @($selected | ForEach-Object { $_.Replace('\','/') }); outboundTag = $target }
        )
        if ($Routing.Mode -ceq 'Include') {
            # Xray can match a Windows drive root or a UNC prefix as a process folder.
            $roots = @([char[]](65..90) | ForEach-Object { [string]$_ + ':/' })
            $rules += @{ type = 'field'; process = @($roots + '//'); outboundTag = 'direct' }
        }
        $config.routing = @{ domainStrategy = 'AsIs'; rules = $rules }
    } else {
        $config.outbounds += @{ type = 'direct'; tag = 'direct' }
        $config.route.rules += @{ process_path = $selected; action = 'route'; outbound = $target }
        if ($Routing.Mode -ceq 'Include') {
            $config.route.rules += @{ process_path_regex = @('.+'); action = 'route'; outbound = 'direct' }
        }
    }
    $config
}

function New-ZapretVpnProbeConfiguration {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object]$Outbound,
        [Parameter(Mandatory)][ValidateRange(1024, 65535)][int]$Port,
        [Parameter(Mandatory)][ValidatePattern('^[A-Za-z0-9._-]{1,128}$')][string]$Username,
        [Parameter(Mandatory)][ValidatePattern('^[A-Za-z0-9._-]{1,128}$')][string]$Password
    )

    $core = Get-VpnCoreForOutbound $Outbound
    if ($core -eq 'Xray') {
        Import-Module (Join-Path $PSScriptRoot 'ZapretManager.VpnXray.psm1') -ErrorAction Stop
        $configuration = New-ZapretXrayVpnConfiguration -Outbound $Outbound -LoopbackPort $Port -Username $Username -Password $Password
    } else {
        $configuration = @{
            log = @{ disabled = $true }
            dns = @{ servers = @(New-SingBoxBootstrapDns); final = 'bootstrap' }
            inbounds = @(@{
                type = 'socks'; tag = 'probe'; listen = '127.0.0.1'; listen_port = $Port
                users = @(@{ username = $Username; password = $Password })
            })
            outbounds = @(New-SingBoxVpnOutbound $Outbound)
            route = @{ final = 'vpn' }
        }
    }
    [pscustomobject]@{ Core = $core; Configuration = $configuration }
}

function Invoke-VpnCoreInput {
    param([string]$Binary, [ValidateSet('run', 'check')][string]$Command, [object]$Configuration, [string]$Core = 'SingBox')
    $json = $Configuration | ConvertTo-Json -Depth 20 -Compress
    $bytes = [Text.UTF8Encoding]::new($false).GetBytes($json)
    $start = [Diagnostics.ProcessStartInfo]::new()
    $start.FileName = $Binary
    $start.Arguments = if ($Core -eq 'Xray' -and $Command -eq 'check') { 'run -test -c stdin: -format json' }
        elseif ($Core -eq 'Xray') { 'run -c stdin: -format json' }
        else { "$Command -c stdin" }
    $start.WorkingDirectory = Split-Path -Parent $Binary
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardInput = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $process = [Diagnostics.Process]::Start($start)
    try {
        $null = $process.StandardOutput.BaseStream.CopyToAsync([IO.Stream]::Null)
        $null = $process.StandardError.BaseStream.CopyToAsync([IO.Stream]::Null)
        $write = $process.StandardInput.BaseStream.WriteAsync($bytes, 0, $bytes.Length)
        if (-not $write.Wait(10000)) { throw 'Не удалось передать настройки VPN-движку.' }
        $process.StandardInput.BaseStream.Close()
        $process
    } catch {
        if (-not $process.HasExited) { $process.Kill() }
        $process.Dispose()
        throw 'VPN-движок не принял настройки профиля.'
    } finally { [Array]::Clear($bytes, 0, $bytes.Length) }
}

function Test-ZapretVpnEngineConfiguration {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Binary,
        [Parameter(Mandatory)][object]$Outbound,
        [ValidateSet('SingBox', 'Xray')][string]$Core = (Get-VpnCoreForOutbound $Outbound),
        $Routing
    )
    $process = Invoke-VpnCoreInput $Binary 'check' (New-VpnCoreConfiguration $Core $Outbound $Routing) $Core
    try {
        if (-not $process.WaitForExit(10000)) {
            $process.Kill()
            throw 'VPN-движок не завершил проверку профиля вовремя.'
        }
        if ($process.ExitCode -ne 0) { throw 'VPN-движок отклонил параметры этого профиля.' }
        $true
    } finally { $process.Dispose() }
}

function Invoke-VpnEngineLock {
    param([scriptblock]$Action)
    $mutex = [Threading.Mutex]::new($false, 'Global\ZapretManagerVpnEngine')
    $held = $false
    try {
        try { $held = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $held = $true }
        if (-not $held) { throw 'Другая операция VPN уже выполняется.' }
        & $Action
    } finally {
        if ($held) { $mutex.ReleaseMutex() }
        $mutex.Dispose()
    }
}

function Clear-ManagedTunnelRoutes {
    param([string]$InterfaceGuid)
    $expected = [guid]::Empty
    if (-not [guid]::TryParse($InterfaceGuid, [ref]$expected) -or $expected -eq [guid]::Empty) { return }
    for ($attempt = 0; $attempt -lt 6; $attempt++) {
        $adapter = Get-NetAdapter -Name $script:interfaceName -IncludeHidden -ErrorAction SilentlyContinue |
            Where-Object { [guid]$_.InterfaceGuid -eq $expected -and -not $_.HardwareInterface } | Select-Object -First 1
        if (-not $adapter -or $adapter.Status -ne 'Up') { return }
        Start-Sleep -Milliseconds 250
    }
    $ownAddress = Get-NetIPAddress -InterfaceIndex $adapter.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue |
        Where-Object IPAddress -eq '172.31.255.1' | Select-Object -First 1
    if (-not $ownAddress) { return }
    $routes = @(Get-NetRoute -InterfaceIndex $adapter.ifIndex -DestinationPrefix $script:tunnelRoutes -PolicyStore ActiveStore -ErrorAction SilentlyContinue)
    foreach ($route in $routes) {
        $route | Remove-NetRoute -Confirm:$false -ErrorAction Stop
    }
}

function Get-XrayWeakHostSnapshot {
    foreach ($adapter in (Get-NetAdapter -Physical -ErrorAction Stop | Where-Object Status -eq 'Up')) {
        foreach ($interface in (Get-NetIPInterface -InterfaceIndex $adapter.ifIndex -ErrorAction Stop |
            Where-Object WeakHostSend -eq 'Enabled')) {
            [pscustomobject]@{ InterfaceGuid = [string]$adapter.InterfaceGuid; AddressFamily = [string]$interface.AddressFamily }
        }
    }
}

function Restore-XrayWeakHostSnapshot {
    param([object[]]$Snapshot)

    if (-not $Snapshot) { return }
    $adapters = @(Get-NetAdapter -Physical -ErrorAction Stop)
    foreach ($entry in $Snapshot) {
        $id = [guid]::Empty
        if (-not [guid]::TryParse($entry.InterfaceGuid, [ref]$id) -or $entry.AddressFamily -notin 'IPv4', 'IPv6') { continue }
        $adapter = $adapters | Where-Object { [guid]$_.InterfaceGuid -eq $id } | Select-Object -First 1
        if (-not $adapter) { continue }
        $interface = Get-NetIPInterface -InterfaceIndex $adapter.ifIndex -AddressFamily $entry.AddressFamily -ErrorAction SilentlyContinue
        if ($interface -and $interface.WeakHostSend -eq 'Disabled') {
            Set-NetIPInterface -InputObject $interface -WeakHostSend Enabled -ErrorAction Stop
        }
    }
}

function New-VpnSlotControl {
    $reservations = @()
    try {
        $ports = foreach ($index in 1..3) {
            $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
            $listener.ExclusiveAddressUse = $true
            $listener.Start()
            $reservations += $listener
            $listener.LocalEndpoint.Port
        }
        [pscustomobject]@{
            Port = $ports[0]; Secret = [guid]::NewGuid().ToString('N') + [guid]::NewGuid().ToString('N')
            left = [pscustomobject]@{ Port=$ports[1]; Key=[guid]::NewGuid().ToString('N') }
            right = [pscustomobject]@{ Port=$ports[2]; Key=[guid]::NewGuid().ToString('N') }
        }
    } finally { foreach ($listener in $reservations) { $listener.Stop() } }
}

function Save-VpnSlotControl {
    param([string]$Path, $Control)
    # The public connection record is readable by the desktop UI. Only the
    # administrator worker can read the selector token and local transport keys.
    $acl = [Security.AccessControl.FileSecurity]::new()
    $acl.SetAccessRuleProtection($true, $false)
    foreach ($sid in 'S-1-5-32-544','S-1-5-18') {
        $identity = [Security.Principal.SecurityIdentifier]::new($sid)
        $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($identity, 'FullControl', 'Allow'))
    }
    $stream = if ($PSVersionTable.PSEdition -eq 'Desktop') {
        [IO.FileStream]::new($Path, [IO.FileMode]::CreateNew, [Security.AccessControl.FileSystemRights]::Write,
            [IO.FileShare]::None, 4096, [IO.FileOptions]::None, $acl)
    } else {
        [IO.FileSystemAclExtensions]::Create([IO.FileInfo]::new($Path), [IO.FileMode]::CreateNew,
            [Security.AccessControl.FileSystemRights]::Write, [IO.FileShare]::None, 4096, [IO.FileOptions]::None, $acl)
    }
    try {
        $bytes = [Text.Encoding]::UTF8.GetBytes(($Control | ConvertTo-Json -Depth 4 -Compress))
        $stream.Write($bytes,0,$bytes.Length)
    } finally { $stream.Dispose() }
}

function New-VpnRouterConfiguration {
    param([string]$Root, $Control, $Routing)
    # Keep one TUN, DNS and application policy for the lifetime of this connection.
    $config = New-VpnCoreConfiguration Router $null $Routing
    $config.outbounds = @(
        @{ type='selector'; tag='vpn'; outbounds=@('left','right'); default='left'; interrupt_exist_connections=$true }
        @{ type='direct'; tag='direct' }
        foreach ($name in 'left','right') {
            $slot = $Control.$name
            @{ type='shadowsocks'; tag=$name; server='127.0.0.1'; server_port=$slot.Port; method='aes-128-gcm'; password=$slot.Key }
        }
    )
    # TUN catches the uplink's own connections. Send only those two verified
    # engine paths out via the physical interface so they never loop into TUN.
    $paths = foreach ($core in 'SingBox','Xray') {
        $spec = Get-VpnEngineSpec $core
        Join-Path (Join-Path $Root $spec.Folder) $spec.Binary
    }
    $config.route.rules = @(@{process_path=$paths; action='route'; outbound='direct'}) + $config.route.rules
    $config.experimental = @{clash_api=@{ external_controller="127.0.0.1:$($Control.Port)"; secret=$Control.Secret }}
    $config
}

function New-VpnUplinkConfiguration {
    param($Outbound, $Slot, [int]$ProbePort, [string]$Password)
    $uplink = New-ZapretVpnProbeConfiguration -Outbound $Outbound -Port $ProbePort -Username 'probe' -Password $Password
    $config = $uplink.Configuration
    # Encrypt local TCP and UDP. A third-party process reusing a vacated port
    # cannot read traffic or authenticate as a valid gateway.
    if ($uplink.Core -ceq 'Xray') {
        $config.inbounds += @{
            protocol='shadowsocks'; tag='tunnel'; listen='127.0.0.1'; port=$Slot.Port
            settings=@{ network='tcp,udp'; method='aes-128-gcm'; password=$Slot.Key }
        }
        $config.routing.rules[0].inboundTag = @('probe','tunnel')
    } else {
        $config.inbounds += @{
            type='shadowsocks'; tag='tunnel'; listen='127.0.0.1'; listen_port=$Slot.Port
            method='aes-128-gcm'; password=$Slot.Key
        }
    }
    $uplink
}

function Initialize-VpnSwitchTransport {
    Import-Module (Join-Path $PSScriptRoot 'ZapretManager.VpnUrlLatency.psm1') -ErrorAction Stop
    Initialize-VpnUrlTransport
    if (-not ('System.Security.Cryptography.ProtectedData' -as [type])) { Add-Type -AssemblyName System.Security }
    Initialize-VpnProcessApi
}

function Get-VpnUplinkPath {
    param([string]$Root, $Uplink)
    if ($Uplink.Version -notmatch '^\d+\.\d+\.\d+$' -or $Uplink.Core -notin 'SingBox','Xray') { throw 'Некорректная версия VPN-движка.' }
    $directory = if ($Uplink.Core -eq 'Xray') { 'xray-' + $Uplink.Version } else { 'engine-' + $Uplink.Version }
    Join-Path (Join-Path $Root $directory) (Get-VpnEngineSpec $Uplink.Core).Binary
}

function Stop-VpnUplink {
    param([string]$Root, $Uplink)
    if (-not $Uplink) { return }
    $path = Get-VpnUplinkPath $Root $Uplink
    $id = [int]$Uplink.ProcessId
    $creation = [long]$Uplink.Creation
    if (-not [ZapretManager.VpnProcess]::Stop($id,$path,$creation)) {
        $live = [ZapretManager.VpnProcess]::Get($id)
        if ($live -and $live.Path -ieq $path -and $live.Creation -eq $creation) { throw 'Не удалось остановить транспорт VPN.' }
    }
}

function Get-VpnSelectedSlot {
    param($Process, $Control)
    $result = [ZapretManager.VpnUrlTransport]::Selector($Process,$Control.Port,$Control.Secret,'') | ConvertFrom-Json -ErrorAction Stop
    if ($result.now -cnotin 'left','right') { throw 'Не удалось проверить выбранный VPN-сервер.' }
    $result.now
}

function Set-VpnSelectedSlot {
    param($Process, $Control, [ValidateSet('left','right')][string]$Slot)
    $null = [ZapretManager.VpnUrlTransport]::Selector($Process,$Control.Port,$Control.Secret,$Slot)
    if ((Get-VpnSelectedSlot $Process $Control) -cne $Slot) { throw 'Движок VPN не подтвердил смену сервера.' }
}

function Measure-VpnUplink {
    param([string]$Root, $Uplink, [string]$Url = 'https://cp.cloudflare.com/generate_204',
        [Threading.CancellationToken]$Stop = [Threading.CancellationToken]::None)
    $identity = [ZapretManager.VpnProcess]::Get([int]$Uplink.ProcessId)
    if (-not $identity -or $identity.Creation -ne [long]$Uplink.Creation -or
        $identity.Path -ine (Get-VpnUplinkPath $Root $Uplink)) { throw 'Выбранный VPN-сервер отключён.' }
    $bytes = [Security.Cryptography.ProtectedData]::Unprotect([Convert]::FromBase64String($Uplink.ProbeSecret), $null, 'CurrentUser')
    $process = [Diagnostics.Process]::GetProcessById([int]$Uplink.ProcessId)
    try {
        $password = [Text.Encoding]::ASCII.GetString($bytes)
        $elapsed = [ZapretManager.VpnUrlTransport]::MeasureCancelable($process, $Uplink.ProbePort, 'probe', $password, [uri]$Url, 1500, 6500, $Stop)
        [Math]::Max(1, [int][Math]::Round($elapsed))
    } finally { $process.Dispose(); [Array]::Clear($bytes,0,$bytes.Length) }
}

function Get-ActiveVpnTcpReading {
    param($Record, [Threading.CancellationToken]$Stop)
    # Resolve only the saved identity of this connection, never the first
    # profile in the list. Do not fetch a subscription during a live probe.
    Import-Module (Join-Path $PSScriptRoot 'ZapretManager.VpnProfiles.psm1') -ErrorAction Stop
    $profile = Get-ZapretVpnProfiles | Where-Object Id -eq $Record.ProfileId | Select-Object -First 1
    if (-not $profile) { return }
    if ($profile.Scheme -in 'https','yaml') {
        $server = Get-ZapretVpnServer -Id $profile.Id -ServerId $Record.ServerId
    } else {
        $link = Get-ZapretVpnProfileLink -Id $profile.Id
        if ($link -match '^(?i:https?|yaml):') { return }
        Import-Module (Join-Path $PSScriptRoot 'ZapretManager.VpnConfig.psm1') -ErrorAction Stop
        $server = (Resolve-ZapretVpnServers -Link $link).Servers[0]
    }
    if ($server -and $server.Id -eq $Record.ServerId) { Measure-ZapretVpnTcpFallback $server.Outbound $Stop }
}

function Measure-ZapretActiveVpnLatency {
    [CmdletBinding()]
    param([switch]$Detailed, [Threading.CancellationToken]$Stop = [Threading.CancellationToken]::None, [string]$ExpectedSession)
    $running = Get-ManagedVpnRecord
    if (-not $running -or -not $running.Record.PSObject.Properties['Uplink']) { throw 'Переподключите VPN для измерения задержки.' }
    if ($ExpectedSession -and $running.Record.Uplink.Creation -cne $ExpectedSession) { throw 'Сервер VPN изменился.' }
    Initialize-VpnSwitchTransport
    try {
        $elapsed = Measure-VpnUplink (Get-VpnEngineRoot) $running.Record.Uplink -Stop $Stop
        $reading = if ($Detailed) { [pscustomobject]@{Status='Connected'; Milliseconds=$elapsed} } else { $elapsed }
    } catch {
        $reason = $_.Exception.GetBaseException()
        if (-not $Detailed -or $reason -isnot [ZapretManager.VpnEndpointException]) { throw }
        $Stop.ThrowIfCancellationRequested()
        try { $reading = Get-ActiveVpnTcpReading $running.Record $Stop } catch { $reading = $null }
        if (-not $reading) { throw $reason }
    }
    $Stop.ThrowIfCancellationRequested()
    $again = Get-ManagedVpnRecord
    if (-not $again -or $again.Record.Uplink.Creation -cne $running.Record.Uplink.Creation -or
        $again.Record.ProfileId -ne $running.Record.ProfileId -or $again.Record.ServerId -ne $running.Record.ServerId) {
        throw 'Сервер VPN изменился.'
    }
    $reading
}

function Start-VpnUplink {
    param([string]$Root, $Control, [string]$Slot, $Outbound)
    $core = Get-VpnCoreForOutbound $Outbound
    $binary = Install-VpnEngine $Root $core
    $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $listener.ExclusiveAddressUse = $true
    $listener.Start()
    $password = [guid]::NewGuid().ToString('N')
    try {
        $port = $listener.LocalEndpoint.Port
        $uplink = New-VpnUplinkConfiguration $Outbound $Control.$Slot $port $password
    } finally { $listener.Stop() }
    $process = Invoke-VpnCoreInput $binary 'run' $uplink.Configuration $core
    try {
        [ZapretManager.VpnUrlTransport]::VerifyListener($process,$Control.$Slot.Port,6000)
        [ZapretManager.VpnUrlTransport]::VerifyListener($process,$port,2500)
        $identity = [ZapretManager.VpnProcess]::Get($process.Id)
        if (-not $identity -or $identity.Path -ine $binary) { throw 'Не удалось проверить транспорт VPN.' }
        $secret = [Security.Cryptography.ProtectedData]::Protect([Text.Encoding]::ASCII.GetBytes($password),$null,'CurrentUser')
        [pscustomobject]@{
            Core=$core; Version=(Get-VpnEngineSpec $core).Version; Slot=$Slot
            ProcessId=$process.Id; Creation=[string]$identity.Creation
            ProbePort=$port; ProbeSecret=[Convert]::ToBase64String($secret)
        }
    } catch {
        if (-not $process.HasExited) { $process.Kill(); $null = $process.WaitForExit(5000) }
        throw 'Не удалось запустить транспорт выбранного VPN-сервера.'
    } finally { $process.Dispose() }
}


function Stop-SavedVpnUplinks {
    param([string]$Root, $Record)
    if (-not $Record) { return }
    if ($Record.PSObject.Properties['Uplink']) { Stop-VpnUplink $Root $Record.Uplink }
    if ($Record.PSObject.Properties['Pending']) { Stop-VpnUplink $Root $Record.Pending.Uplink }
}

function Complete-VpnHandover {
    param([string]$Root, $Record, [string]$SelectedSlot)
    if (-not $Record.PSObject.Properties['Pending']) { return }
    if ($Record.Pending.Uplink.Slot -ceq $SelectedSlot) {
        $retired = $Record.Uplink
        foreach ($name in 'Uplink','ProfileId','ServerId','ServerName') { $Record.$name = $Record.Pending.$name }
    } elseif ($Record.Uplink.Slot -ceq $SelectedSlot) { $retired = $Record.Pending.Uplink }
    else { throw 'Текущее подключение VPN изменилось. Повторите попытку.' }
    # The journal remains on disk until the inactive process has been stopped.
    # On retry, read the controller's actual selection before retiring either side.
    Stop-VpnUplink $Root $retired
    $Record.PSObject.Properties.Remove('Pending')
    Set-VpnEngineJson (Join-Path $Root 'connection.json') $Record
}

function Switch-ManagedVpnUplink {
    param([string]$Root, $Running, [guid]$ProfileId, [string]$ServerId, [string]$Label, $Outbound)
    $record = $Running.Record
    if (-not $record.PSObject.Properties['Uplink']) {
        throw 'Этот туннель запущен прежней версией менеджера. Один раз отключите и подключите VPN для смены серверов на ходу.'
    }
    $control = Get-VpnEngineJson (Join-Path $Root 'selector.json')
    if (-not $control) { throw 'Не удалось прочитать настройки переключения. Переподключите VPN.' }
    $process = [Diagnostics.Process]::GetProcessById([int]$record.ProcessId)
    try {
        $selected = Get-VpnSelectedSlot $process $control
        Complete-VpnHandover $Root $record $selected
        if ($selected -cne $record.Uplink.Slot) { throw 'Не удалось подтвердить активный сервер VPN. Переподключите VPN.' }
        $slot = if ($selected -ceq 'left') { 'right' } else { 'left' }
        $candidate = Start-VpnUplink $Root $control $slot $Outbound
        $journaled = $false
        try {
            $next = [pscustomobject]@{
                ProfileId=$ProfileId.ToString('N'); ServerId=$ServerId; ServerName=$Label; Uplink=$candidate
            }
            $record | Add-Member -NotePropertyName Pending -NotePropertyValue $next
            Set-VpnEngineJson (Join-Path $Root 'connection.json') $record
            $journaled = $true
            # The core and listeners are verified locally before selection.
            # A public website is not a prerequisite for changing the route.
            $identity = [ZapretManager.VpnProcess]::Get([int]$candidate.ProcessId)
            if (-not $identity -or $identity.Creation -ne [long]$candidate.Creation -or
                $identity.Path -ine (Get-VpnUplinkPath $Root $candidate)) { throw 'Новый VPN-движок завершил работу.' }
            $nextProcess = [Diagnostics.Process]::GetProcessById([int]$candidate.ProcessId)
            try { [ZapretManager.VpnUrlTransport]::VerifyListener($nextProcess, $control.$slot.Port, 1500) }
            finally { $nextProcess.Dispose() }
            Set-VpnSelectedSlot $process $control $slot
        } catch {
            $reason = $_.Exception.Message
            if (-not $journaled) { Stop-VpnUplink $Root $candidate; throw $reason }
            # A PUT can succeed even if its reply times out. Query the live
            # router before deciding which process can safely be stopped.
            try { $active = Get-VpnSelectedSlot $process $control }
            catch { throw 'Не удалось подтвердить смену сервера. Повторите подключение или отключите VPN.' }
            Complete-VpnHandover $Root $record $active
            if ($active -cne $slot) { throw "$reason Выбор сервера сохранён." }
            return
        }
        Complete-VpnHandover $Root $record $slot
    } finally { $process.Dispose() }
}

function Start-ZapretManagedVpn {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][guid]$ProfileId,
        [Parameter(Mandatory)][string]$ServerId,
        [Parameter(Mandatory)][AllowEmptyString()][string]$ServerName,
        [Parameter(Mandatory)][object]$Outbound
    )
    Assert-VpnAdministrator
    if ($ServerId -notmatch '^[a-z0-9._:-]{1,128}$') { throw 'Неизвестный идентификатор сервера VPN.' }
    $label = if ($ServerName.Length -le 96 -and $ServerName -notmatch '://|[\x00-\x1f]') { $ServerName } else { 'VPN' }
    Invoke-VpnEngineLock {
        $root = Initialize-VpnEngineRoot
        Initialize-VpnSwitchTransport
        $running = Get-ManagedVpnRecord
        if ($running) {
            Switch-ManagedVpnUplink $root $running $ProfileId $ServerId $label $Outbound
            Get-ZapretManagedVpnState
            return
        }
        Import-Module (Join-Path $PSScriptRoot 'ZapretManager.VpnProfiles.psm1') -ErrorAction Stop
        $routing = Get-ZapretVpnRouting
        $binary = Install-VpnEngine $root SingBox
        $statePath = Join-Path $root 'connection.json'
        $controlPath = Join-Path $root 'selector.json'
        $lastRecord = Get-VpnEngineJson $statePath
        if ($lastRecord) {
            Stop-SavedVpnUplinks $root $lastRecord
            if ($lastRecord.PSObject.Properties['InterfaceGuid']) { Clear-ManagedTunnelRoutes ([string]$lastRecord.InterfaceGuid) }
            if ($lastRecord.PSObject.Properties['WeakHostSnapshot']) { Restore-XrayWeakHostSnapshot @($lastRecord.WeakHostSnapshot) }
            [IO.File]::Delete($statePath)
        }
        [IO.File]::Delete($controlPath)
        Import-Module (Join-Path $PSScriptRoot 'ZapretManager.Network.psm1') -ErrorAction Stop
        if ((Get-ZapretVpnState).Connected) { throw 'Отключите другой активный VPN перед запуском нового туннеля.' }
        $control = New-VpnSlotControl
        $configuration = New-VpnRouterConfiguration $root $control $routing
        $process = $adapter = $uplink = $null
        $started = $false
        try {
            Save-VpnSlotControl $controlPath $control
            $uplink = Start-VpnUplink $root $control left $Outbound
            Set-VpnEngineJson $statePath @{Uplink=$uplink}
            $process = Invoke-VpnCoreInput $binary 'run' $configuration SingBox
            $identity = [ZapretManager.VpnProcess]::Get($process.Id)
            if (-not $identity -or $identity.Path -ine $binary) { throw 'Не удалось подтвердить запуск VPN-движка.' }
            $session = @{
                Core='SingBox'; EngineVersion=$script:engineVersion; ProcessId=$process.Id; Creation=[string]$identity.Creation
                ProfileId=$ProfileId.ToString('N'); ServerId=$ServerId; ServerName=$label; Uplink=$uplink
            }
            Set-VpnEngineJson $statePath $session
            if ((Get-VpnSelectedSlot $process $control) -cne 'left') { throw 'Не удалось подтвердить сервер VPN.' }
            for ($attempt = 0; $attempt -lt 45; $attempt++) {
                if ($process.HasExited) { break }
                $adapter = Get-NetAdapter -Name $script:interfaceName -IncludeHidden -ErrorAction SilentlyContinue |
                    Where-Object { $_.Status -eq 'Up' -and -not $_.HardwareInterface } | Select-Object -First 1
                if ($adapter) {
                    $address = Get-NetIPAddress -InterfaceIndex $adapter.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue |
                        Where-Object IPAddress -eq '172.31.255.1' | Select-Object -First 1
                    if ($address) { $started = $true; break }
                }
                Start-Sleep -Milliseconds 300
            }
            if (-not $started) { throw 'VPN-движок не смог поднять сетевой туннель Windows.' }
            $session.InterfaceGuid = [string]$adapter.InterfaceGuid
            Set-VpnEngineJson $statePath $session
        } catch {
            if ($null -ne $process -and -not $process.HasExited) { $process.Kill(); $null=$process.WaitForExit(5000) }
            if ($null -eq $process -or $process.HasExited) {
                Stop-VpnUplink $root $uplink
                if ($adapter) { Clear-ManagedTunnelRoutes ([string]$adapter.InterfaceGuid) }
                [IO.File]::Delete($statePath)
                [IO.File]::Delete($controlPath)
            }
            throw
        } finally { if ($null -ne $process) { $process.Dispose() } }
        Get-ZapretManagedVpnState
    }
}


function Stop-ZapretManagedVpn {
    [CmdletBinding()]
    param()
    Assert-VpnAdministrator
    Invoke-VpnEngineLock {
        $root = Get-VpnEngineRoot
        if (-not [IO.Directory]::Exists($root)) { Get-ZapretManagedVpnState; return }
        $root = Initialize-VpnEngineRoot
        $statePath = Join-Path $root 'connection.json'
        $saved = Get-VpnEngineJson $statePath
        Initialize-VpnProcessApi
        $current = Get-ManagedVpnRecord
        if ($current) {
            $record = $current.Record
            if (-not [ZapretManager.VpnProcess]::Stop([int]$record.ProcessId, $current.Path, [long]$record.Creation) -and
                (Get-ManagedVpnRecord)) { throw 'Windows не удалось остановить VPN-движок.' }
        }
        Stop-SavedVpnUplinks $root $saved
        [IO.File]::Delete((Join-Path $root 'selector.json'))
        if ($saved -and $saved.PSObject.Properties['InterfaceGuid']) {
            Clear-ManagedTunnelRoutes ([string]$saved.InterfaceGuid)
            Clear-DnsClientCache -ErrorAction SilentlyContinue
        }
        if ($saved -and $saved.PSObject.Properties['WeakHostSnapshot']) {
            Restore-XrayWeakHostSnapshot @($saved.WeakHostSnapshot)
        }
        [IO.File]::Delete($statePath)
        Get-ZapretManagedVpnState
    }
}

Export-ModuleMember -Function Get-ZapretManagedVpnState, Start-ZapretManagedVpn, Measure-ZapretActiveVpnLatency,
    Stop-ZapretManagedVpn, Test-ZapretVpnEngineConfiguration, New-ZapretVpnEngineConfiguration,
    New-ZapretVpnProbeConfiguration, Invoke-ZapretVpnProbeEngines
