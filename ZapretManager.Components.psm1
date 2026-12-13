Set-StrictMode -Version 2.0
Import-Module (Join-Path $PSScriptRoot 'ZapretManager.Core.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'ZapretManager.Service.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'ZapretManager.Profiles.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'ZapretManager.Offline.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'ZapretManager.Zapret2.psm1') -ErrorAction Stop

$script:runKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
$script:proxyName = 'TgWsProxy'

function Get-ProxyHome {
    Join-Path (Split-Path -Parent (Get-ZapretDataPath)) 'TgWsProxy'
}

function Get-RegistryString {
    param([string]$LiteralPath, [string]$Name)

    $key = Get-Item -LiteralPath $LiteralPath -ErrorAction SilentlyContinue
    if ($null -eq $key) { return }
    try { $key.GetValue($Name, $null) } finally { $key.Dispose() }
}

function Get-ProxyVersion {
    param([string]$Path)

    if (-not $Path -or [IO.Path]::GetFileName($Path) -notmatch '^TgWsProxy_windows(?:_arm64)?(?: \(\d+\))?\.exe$' -or
        -not [IO.File]::Exists($Path)) { return }
    try {
        $info = [Diagnostics.FileVersionInfo]::GetVersionInfo($Path)
        if ($info.FileDescription -match 'Telegram Desktop WebSocket Bridge Proxy' -and $info.FileVersion -match '^\d+\.\d+\.\d+') {
            return $Matches[0]
        }
    } catch {
        Write-Verbose "Unable to read the proxy executable version. $($_.Exception.Message)"
    }
}

function Get-ProxyProcesses {
    foreach ($process in @(Get-Process -Name 'TgWsProxy_windows*' -ErrorAction SilentlyContinue)) {
        try {
            if (Get-ProxyVersion $process.Path) { $process }
        } catch {
            Write-Verbose "Unable to read the proxy process. $($_.Exception.Message)"
        }
    }
}

function Get-ProxyAutostartPath {
    $value = Get-RegistryString $script:runKey $script:proxyName
    if ($value -match '^\s*"([^"]+)"(?:\s+--portable)?\s*$') { return $Matches[1] }
    if ($value -match '^\s*([^\s"]+\.exe)\s*$') { $Matches[1] }
}

function Get-ProxyConnectUrl {
    param([string]$Path)

    $roaming = [Environment]::GetFolderPath([Environment+SpecialFolder]::ApplicationData)
    $files = @(
        (Join-Path $roaming 'TgWsProxy\config.json')
        (Join-Path (Split-Path -Parent $Path) 'TgWsProxy_data\config.json')
    )
    foreach ($file in $files) {
        if (-not [IO.File]::Exists($file)) { continue }
        try {
            $config = [IO.File]::ReadAllText($file) | ConvertFrom-Json -ErrorAction Stop
            $port = 0
            if ($config.host -in '127.0.0.1', '0.0.0.0', 'localhost' -and $config.secret -match '^[a-f0-9]{32}$' -and
                [int]::TryParse([string]$config.port, [ref]$port) -and $port -gt 0 -and $port -le 65535) {
                return "tg://proxy?server=127.0.0.1&port=$port&secret=dd$($config.secret)"
            }
        } catch {
            Write-Verbose 'The local TgWs Proxy configuration is unavailable.'
        }
    }
}

function Get-TgWsProxyState {
    $managedPath = Join-Path (Get-ProxyHome) 'TgWsProxy_windows.exe'
    $processes = @(Get-ProxyProcesses)
    $detectedPaths = @($processes | ForEach-Object Path | Select-Object -Unique)
    $paths = @($detectedPaths) + @($managedPath, (Get-ProxyAutostartPath))
    $linked = Join-Path (Get-ProxyHome) 'linked.txt'
    if ([IO.File]::Exists($linked)) { $paths += [IO.File]::ReadAllText($linked).Trim() }
    foreach ($folder in @(
        [Environment]::GetFolderPath([Environment+SpecialFolder]::DesktopDirectory)
        (Join-Path ([Environment]::GetFolderPath([Environment+SpecialFolder]::UserProfile)) 'Downloads')
    )) {
        if ($folder -and [IO.Directory]::Exists($folder)) {
            $paths += @(Get-ChildItem -LiteralPath $folder -File -Filter 'TgWsProxy_windows*.exe' -ErrorAction SilentlyContinue |
                Sort-Object LastWriteTimeUtc -Descending | Select-Object -ExpandProperty FullName)
        }
    }
    $path = $null
    $version = $null
    foreach ($candidate in ($paths | Where-Object { $_ } | Select-Object -Unique)) {
        $version = Get-ProxyVersion $candidate
        if ($version) { $path = $candidate; break }
    }
    [pscustomobject]@{
        Installed = [bool]$path
        Running = [bool]($path -and $path -in $detectedPaths)
        Version = $version
        Path = $path
        Managed = [bool]($path -and $path -eq $managedPath)
        ConnectUrl = if ($path -and $path -in $detectedPaths) { Get-ProxyConnectUrl $path }
    }
}

function Get-ZapretStandaloneProcess {
    param([string]$InstallPath)

    if (-not $InstallPath) { return }
    $expected = Get-ZapretEngineBinaryPath $InstallPath
    $processName = [IO.Path]::GetFileNameWithoutExtension($expected)
    Get-Process -Name $processName -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $expected }
}

function Get-ZapretManagerHomeState {
    $state = Get-ZapretState
    $tg = Get-TgWsProxyState
    [pscustomobject]@{
        Packages = [pscustomobject]@{
            Zapret = [pscustomobject]@{
                Installed = [bool]$state.Zapret1Path
                Version = $state.Zapret1Version
                Path = $state.Zapret1Path
                Managed = Test-ZapretPackageLocation $state.Zapret1Path
            }
            Zapret2 = [pscustomobject]@{
                Installed = [bool]$state.Zapret2Path
                Version = $state.Zapret2Version
                Path = $state.Zapret2Path
                Managed = [bool]$state.Zapret2Path
            }
            TgWsProxy = $tg
        }
        Zapret = [pscustomobject]@{
            Engine = $state.Engine
            Installed = [bool]$state.InstallPath
            Running = $state.Running -or [bool](Get-ZapretStandaloneProcess $state.InstallPath)
            Registered = [bool]$state.ServiceCommand
            Version = $state.Version
            Path = $state.InstallPath
            ActiveProfile = $state.ActiveProfile
        }
        TgWsProxy = $tg
    }
}

function Get-DefaultZapretProfile {
    param([string]$Root, [string]$Preferred)

    $profiles = @(Get-ZapretProfileFiles -InstallPath $Root | Select-Object -ExpandProperty Name)
    foreach ($name in @($Preferred, 'general (LOCAL-ALT11-LEGACY).bat', 'general.bat', 'general (ALT11).bat')) {
        if ($name -and $name -in $profiles) { return $name }
    }
    if ($profiles.Count -gt 0) { return $profiles[0] }
    throw 'No supported zapret profile is available.'
}

function Start-ManagedZapret {
    $state = Get-ZapretState
    if (-not $state.InstallPath) { throw 'Install zapret from Updates first.' }
    if ($state.ServiceCommand) { Set-ZapretServiceRunning $true; return }
    if (Get-ZapretStandaloneProcess $state.InstallPath) { return }
    $profile = Get-DefaultZapretProfile $state.InstallPath $state.ActiveProfile
    Switch-ZapretProfile $profile $state
}

function Stop-ManagedZapret {
    $state = Get-ZapretState
    Set-ZapretServiceRunning $false
    foreach ($process in @(Get-ZapretStandaloneProcess $state.InstallPath)) {
        try {
            if (-not $process.HasExited) {
                $process.Kill()
                if (-not $process.WaitForExit(6000)) { throw 'The standalone zapret process did not stop.' }
            }
        } finally { $process.Dispose() }
    }
}

function Start-ProxyExecutable {
    param([string]$Path)

    if (-not (Get-ProxyVersion $Path)) { throw 'The TgWs Proxy executable could not be identified.' }
    if (Get-ProxyProcesses) { return }
    $launcher = Start-Process -FilePath $Path -WorkingDirectory (Split-Path -Parent $Path) -PassThru -ErrorAction Stop
    try {
        for ($attempt = 1; $attempt -le 20; $attempt++) {
            Start-Sleep -Milliseconds 350
            if (@(Get-ProxyProcesses | Where-Object Path -eq $Path).Count -ge 2) { return }
        }
        if (-not (Get-ProxyProcesses | Where-Object Path -eq $Path)) {
            throw 'TgWs Proxy closed during startup. Open its tray settings if another copy is running.'
        }
    } finally { $launcher.Dispose() }
}

function Start-ManagedTgWsProxy {
    $state = Get-TgWsProxyState
    if (-not $state.Installed) { throw 'Install TgWs Proxy from Updates first.' }
    Start-ProxyExecutable $state.Path
}

function Stop-ProxyExecutables {
    param([string]$Path)

    $processes = @(Get-ProxyProcesses | Where-Object { -not $Path -or $_.Path -eq $Path })
    foreach ($process in $processes) {
        try {
            if (-not $process.HasExited) {
                $process.Kill()
                if (-not $process.WaitForExit(6000)) { throw 'TgWs Proxy did not stop.' }
            }
        } catch [InvalidOperationException], [ComponentModel.Win32Exception] {
            if (-not $process.HasExited) { throw }
        } finally { $process.Dispose() }
    }
}

function Stop-ManagedTgWsProxy {
    param([switch]$SkipLink)

    $state = Get-TgWsProxyState
    if (-not $SkipLink -and $state.Running -and -not $state.Managed) {
        $root = Get-ProxyHome
        $null = [IO.Directory]::CreateDirectory($root)
        [IO.File]::WriteAllText((Join-Path $root 'linked.txt'), $state.Path, [Text.UTF8Encoding]::new($false))
    }
    Stop-ProxyExecutables
}

function Compare-InstalledRelease {
    param([string]$Installed, [string]$Offered)

    if (-not $Installed) { return $true }
    $installedVersion = $null
    $offeredVersion = $null
    if ([version]::TryParse(($Installed -replace '^v'), [ref]$installedVersion) -and
        [version]::TryParse(($Offered -replace '^v'), [ref]$offeredVersion)) {
        return $offeredVersion -gt $installedVersion
    }
    $Offered -ne $Installed
}

function Get-ZapretManagerReleaseOffers {
    param([switch]$BundledOnly)

    if (-not $BundledOnly) { Import-Module (Join-Path $PSScriptRoot 'ZapretManager.Releases.psm1') -ErrorAction Stop }
    $home = Get-ZapretManagerHomeState
    foreach ($product in @('Zapret2', 'TgWsProxy')) {
        $installed = $home.Packages.$product
        $bundled = Get-ZapretBundledRelease -Product $product
        if ($BundledOnly -and -not $bundled) { continue }
        try {
            $release = $bundled
            $checkedOnline = $false
            if (-not $BundledOnly) {
                try {
                    $release = Get-FlowsealRelease -Product $product
                    $checkedOnline = $true
                }
                catch { if (-not $bundled) { throw } }
            }
            $offline = $null -ne $bundled -and $release.Tag -ceq $bundled.Tag
            [pscustomobject]@{
                Product = $product; Version = $release.Version; Tag = $release.Tag; Url = $release.Url
                Installed = $installed.Installed; InstalledVersion = $installed.Version
                UpdateAvailable = $installed.Installed -and (Compare-InstalledRelease $installed.Version $release.Version)
                InstallSupported = [bool]$release.InstallSupported; Note = $release.Note; Error = $null
                Bundled = $offline; OnlineChecked = $checkedOnline
                AutoUpdateSupported = $checkedOnline -and (Test-ComponentAutoUpdate $product $installed $release)
            }
        } catch {
            [pscustomobject]@{
                Product = $product; Version = $null; Tag = $null; Url = $null
                Installed = $installed.Installed; InstalledVersion = $installed.Version
                UpdateAvailable = $false; InstallSupported = $false; Note = $null; OnlineChecked = $false
                AutoUpdateSupported = $false
                Error = $_.Exception.GetBaseException().Message
            }
        }
    }
}

function Test-ComponentAutoUpdate {
    param([string]$Product, $InstalledComponent, $Release)

    if (-not $InstalledComponent.Installed -or -not $Release.InstallSupported -or
        $Release.Digest -cnotmatch '\Asha256:[0-9a-f]{64}\z') { return $false }
    $current = ([string]$InstalledComponent.Version).TrimStart([char[]]'vV')
    $next = ([string]$Release.Version).TrimStart([char[]]'vV')
    $pattern = '\A[0-9]{1,9}\.[0-9]{1,9}\.[0-9]{1,9}\z'
    if ($current -notmatch $pattern -or $next -notmatch $pattern -or [version]$next -le [version]$current) {
        return $false
    }
    if ($Product -eq 'Zapret') { return (Test-ZapretPackageLocation $InstalledComponent.Path) }
    $InstalledComponent.Managed -eq $true
}

function Save-ZapretReleaseAsset {
    param($Release, [string]$Destination, [switch]$OnlineOnly)

    if (-not $OnlineOnly -and (Save-ZapretBundledAsset -Product $Release.Product -Tag $Release.Tag -Destination $Destination)) { return }
    Save-FlowsealArchive -Release $Release -Destination $Destination | Out-Null
}

function Install-ManagedTgWsProxy {
    param($Release, [switch]$OnlineOnly)

    $state = Get-TgWsProxyState
    if ($state.Installed -and -not (Compare-InstalledRelease $state.Version $Release.Version)) { return }
    $root = Get-ProxyHome
    $null = [IO.Directory]::CreateDirectory($root)
    $binary = Join-Path $root 'TgWsProxy_windows.exe'
    $download = Join-Path $root ('download-' + [guid]::NewGuid().ToString('N') + '.exe')
    $backup = Join-Path $root ('previous-' + [guid]::NewGuid().ToString('N') + '.exe')
    $autostart = Get-ProxyAutostartPath
    $replace = [IO.File]::Exists($binary)
    $installed = $false
    $autostartChanged = $false
    try {
        Save-ZapretReleaseAsset $Release $download -OnlineOnly:$OnlineOnly
        if ($state.Running) { Stop-ProxyExecutables $state.Path }
        if ($replace) {
            [IO.File]::Replace($download, $binary, $backup)
        } else {
            [IO.File]::Move($download, $binary)
        }
        $installed = $true
        if ((Get-ProxyVersion $binary) -ne $Release.Version) { throw 'The executable version differs from the release version.' }
        if ($state.Path -and $autostart -eq $state.Path -and $autostart -ne $binary) {
            Set-ItemProperty -LiteralPath $script:runKey -Name $script:proxyName -Value ('"' + $binary + '"') -ErrorAction Stop
            $autostartChanged = $true
        }
        if ($state.Running) { Start-ProxyExecutable $binary }
    } catch {
        if ($installed) {
            Stop-ProxyExecutables $binary
            if ($replace) { [IO.File]::Replace($backup, $binary, [NullString]::Value) }
            else { [IO.File]::Delete($binary) }
        }
        if ($autostartChanged) {
            Set-ItemProperty -LiteralPath $script:runKey -Name $script:proxyName -Value ('"' + $autostart + '"') -ErrorAction Stop
        }
        if ($state.Running -and $state.Path) { Start-ProxyExecutable $state.Path }
        throw
    } finally {
        if ([IO.File]::Exists($download)) { [IO.File]::Delete($download) }
    }
}

function Remove-ManagedTgWsProxy {
    $state = Get-TgWsProxyState
    if (-not $state.Installed) { return }
    if (-not (Get-ProxyVersion $state.Path)) { throw 'The selected TgWs Proxy executable changed.' }
    Add-Type -AssemblyName Microsoft.VisualBasic -ErrorAction Stop
    $autostart = Get-ProxyAutostartPath
    Stop-ProxyExecutables $state.Path
    try {
        [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteFile($state.Path,
            [Microsoft.VisualBasic.FileIO.UIOption]::OnlyErrorDialogs,
            [Microsoft.VisualBasic.FileIO.RecycleOption]::SendToRecycleBin)
    } catch {
        if ($state.Running -and [IO.File]::Exists($state.Path)) { Start-ProxyExecutable $state.Path }
        throw
    }
    if ([IO.File]::Exists($state.Path)) { throw 'The proxy executable is still in its original location.' }
    if ($autostart -eq $state.Path) {
        Remove-ItemProperty -LiteralPath $script:runKey -Name $script:proxyName -ErrorAction Stop
    }
}

function Get-ZapretProgramFiles {
    [Environment]::GetFolderPath([Environment+SpecialFolder]::ProgramFiles)
}

function Test-ZapretPackageLocation {
    param([string]$Path)

    if (-not $Path -or -not [IO.Directory]::Exists($Path)) { return $false }
    $item = Get-Item -LiteralPath $Path -ErrorAction Stop
    $item.Parent.FullName -eq (Get-ZapretProgramFiles) -and $item.Name -match '^zapret-discord-youtube-1\.\d+\.\d+$' -and
        -not ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)
}

function Get-SafeZapretArchive {
    $folder = Join-Path (Get-ZapretProgramFiles) 'ZapretManager Backups'
    $archive = [IO.Directory]::CreateDirectory($folder)
    if ($archive.Parent.FullName -ne (Get-ZapretProgramFiles) -or ($archive.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw 'The backup directory is not a regular Program Files directory.'
    }
    $archive.FullName
}

function Move-ZapretPackageToArchive {
    param([string]$Path)

    $flowseal2 = $Path -ieq (Get-Zapret2InstallPath)
    if (-not $flowseal2 -and -not (Test-ZapretPackageLocation $Path)) { return }
    if ($flowseal2) { Assert-Zapret2Package $Path }
    $driver = Get-RegistryString 'HKLM:\SYSTEM\CurrentControlSet\Services\WinDivert' 'ImagePath'
    $archive = Get-SafeZapretArchive
    $name = (Split-Path -Leaf $Path) + '-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + [guid]::NewGuid().ToString('N').Substring(0, 6)
    $target = Join-Path $archive $name
    if (-not $driver -or $driver.IndexOf($Path + '\', [StringComparison]::OrdinalIgnoreCase) -lt 0) {
        [IO.Directory]::Move($Path, $target)
        return
    }

    # Other applications can still hold WinDivert open. Keep its registered image at the same path.
    $driverFile = [IO.Path]::GetFileName($driver)
    if ($driverFile -notmatch '^WinDivert(?:32|64)\.sys$') { throw 'The registered WinDivert image path is not recognized.' }
    $bin = Join-Path $Path 'bin'
    $null = [IO.Directory]::CreateDirectory((Join-Path $target 'bin'))
    $moves = @(
        Get-ChildItem -LiteralPath $Path -Force -ErrorAction Stop | Where-Object Name -ne 'bin'
        Get-ChildItem -LiteralPath $bin -Force -ErrorAction Stop | Where-Object Name -ne $driverFile
    )
    if ($moves | Where-Object { $_.Attributes -band [IO.FileAttributes]::ReparsePoint }) {
        throw 'The release contains a linked file or directory.'
    }
    $completed = @()
    try {
        foreach ($item in $moves) {
            $relative = $item.FullName.Substring($Path.Length + 1)
            $newLocation = Join-Path $target $relative
            Move-Item -LiteralPath $item.FullName -Destination $newLocation -ErrorAction Stop
            $completed += [pscustomobject]@{ Original = $item.FullName; Archive = $newLocation }
        }
    } catch {
        for ($index = $completed.Count - 1; $index -ge 0; $index--) {
            Move-Item -LiteralPath $completed[$index].Archive -Destination $completed[$index].Original -ErrorAction Stop
        }
        throw
    }
}

function Test-DriverOnlyPackage {
    param([string]$Path)

    if (-not (Test-ZapretPackageLocation $Path)) { return $false }
    $children = @(Get-ChildItem -LiteralPath $Path -Force -ErrorAction Stop)
    if ($children.Count -ne 1 -or -not $children[0].PSIsContainer -or $children[0].Name -ne 'bin' -or
        ($children[0].Attributes -band [IO.FileAttributes]::ReparsePoint)) { return $false }
    $drivers = @(Get-ChildItem -LiteralPath $children[0].FullName -Force -ErrorAction Stop)
    $drivers.Count -gt 0 -and -not ($drivers | Where-Object {
        $_.PSIsContainer -or $_.Name -notmatch '^WinDivert(?:32|64)\.sys$' -or
        ($_.Attributes -band [IO.FileAttributes]::ReparsePoint)
    })
}

function Open-ZapretMigrationFile {
    param([string]$Path)

    # Older installs can be user-owned. Verify the opened file, then copy from that same handle.
    if (-not ('ZapretManager.MigrationFile' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using Microsoft.Win32.SafeHandles;
namespace ZapretManager {
    public static class MigrationFile {
        [StructLayout(LayoutKind.Sequential)] private struct FileInfo {
            public uint Attributes;
            public System.Runtime.InteropServices.ComTypes.FILETIME Created, Accessed, Modified;
            public uint Volume, SizeHigh, SizeLow, Links, IndexHigh, IndexLow;
        }
        [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
        private static extern uint GetFinalPathNameByHandle(SafeFileHandle file, StringBuilder path, uint size, uint flags);
        [DllImport("kernel32.dll", SetLastError=true)]
        private static extern bool GetFileInformationByHandle(SafeFileHandle file, out FileInfo info);
        public static FileStream Open(string path) {
            string expected = Path.GetFullPath(path);
            if (expected.Length < 3 || expected[1] != ':' || expected[2] != '\\' || expected.IndexOf(':', 2) >= 0)
                throw new IOException("Ожидается локальный файл пакета Zapret.");
            var file = File.Open(expected, FileMode.Open, FileAccess.Read, FileShare.Read);
            try {
                var name = new StringBuilder(32768);
                uint length = GetFinalPathNameByHandle(file.SafeFileHandle, name, (uint)name.Capacity, 0);
                FileInfo info;
                if (length == 0 || !GetFileInformationByHandle(file.SafeFileHandle, out info)) throw new Win32Exception();
                if (length >= name.Capacity || info.Links != 1 || !String.Equals(name.ToString(), @"\\?\" + expected, StringComparison.OrdinalIgnoreCase))
                    throw new IOException("Нельзя перенести файл Zapret через ссылку: " + expected);
                return file;
            } catch { file.Dispose(); throw; }
        }
    }
}
'@ -ErrorAction Stop
    }
    [ZapretManager.MigrationFile]::Open($Path)
}

function Copy-ZapretMigrationFile {
    param([string]$Source, [string]$Target, [switch]$Overwrite)

    $stream = Open-ZapretMigrationFile $Source
    try {
        $mode = if ($Overwrite) { [IO.FileMode]::Create } else { [IO.FileMode]::CreateNew }
        $writer = [IO.File]::Open($Target, $mode, [IO.FileAccess]::Write, [IO.FileShare]::None)
        try { $stream.CopyTo($writer) } finally { $writer.Dispose() }
    } finally { $stream.Dispose() }
}

function Initialize-ZapretUserLists {
    param([string]$Root, [string]$Previous)

    $defaults = @{
        'lists\list-general-user.txt' = "domain.example.abc"
        'lists\list-exclude-user.txt' = "domain.example.abc"
        'lists\ipset-exclude-user.txt' = "203.0.113.113/32"
    }
    foreach ($relative in @($defaults.Keys) + @('lists\ipset-all.txt', 'lists\ipset-all.txt.backup', 'utils\game_filter.enabled', 'utils\check_updates.enabled')) {
        $target = Join-Path $Root $relative
        if ($Previous -and [IO.File]::Exists((Join-Path $Previous $relative))) {
            Copy-ZapretMigrationFile (Join-Path $Previous $relative) $target -Overwrite
        } elseif ($defaults.ContainsKey($relative) -and -not [IO.File]::Exists($target)) {
            [IO.File]::WriteAllLines($target, [string[]]@($defaults[$relative]), [Text.UTF8Encoding]::new($false))
        } elseif ($Previous -and $relative -in 'utils\game_filter.enabled','utils\check_updates.enabled' -and [IO.File]::Exists($target)) {
            [IO.File]::Delete($target)
        }
    }
    # Older service.bat treated an existing empty or ENABLED marker as UDP.
    $game = Join-Path $Root 'utils\game_filter.enabled'
    if ($Previous -and [IO.File]::Exists($game) -and [IO.File]::Exists((Join-Path $Previous 'service.bat'))) {
        $stream = Open-ZapretMigrationFile (Join-Path $Previous 'service.bat')
        try {
            $reader = [IO.StreamReader]::new($stream)
            try {
                $hasRanges = $false
                while (($line = $reader.ReadLine()) -ne $null) {
                    if ($line -match '^:save_game_filter_settings\s*$') { $hasRanges = $true; break }
                }
            } finally { $reader.Dispose() }
        } finally { $stream.Dispose() }
        if (-not $hasRanges) {
            $oldMode = [IO.File]::ReadLines($game) | Where-Object { $_ -and -not $_.StartsWith(';') } | Select-Object -First 1
            $mode = if ($oldMode -in 'all','tcp') { $oldMode.ToLowerInvariant() } else { 'udp' }
            [IO.File]::WriteAllLines($game, [string[]]@($mode), [Text.Encoding]::ASCII)
        }
    }
    if ($Previous -and (Test-ZapretPackageLocation $Previous)) {
        foreach ($profile in @(Get-ZapretProfileFiles -InstallPath $Previous)) {
            $target = Join-Path $Root $profile.Name
            if (-not ($profile.Attributes -band [IO.FileAttributes]::ReparsePoint) -and -not [IO.File]::Exists($target)) {
                Copy-ZapretMigrationFile $profile.FullName $target
            }
        }
        $dataExtensions = @{ bin = '*.bin'; lists = '*.txt' }
        foreach ($folder in $dataExtensions.Keys) {
            $previousFolder = Join-Path $Previous $folder
            if (-not [IO.Directory]::Exists($previousFolder)) { continue }
            foreach ($file in (Get-ChildItem -LiteralPath $previousFolder -File -Filter $dataExtensions[$folder])) {
                $target = Join-Path (Join-Path $Root $folder) $file.Name
                if (-not ($file.Attributes -band [IO.FileAttributes]::ReparsePoint) -and -not [IO.File]::Exists($target)) {
                    Copy-ZapretMigrationFile $file.FullName $target
                }
            }
        }
    }
}

function Install-ManagedZapret {
    param($Release, [switch]$OnlineOnly, [switch]$PackageOnly)

    $state = Get-ZapretState
    if ($Release.Version -notmatch '^1\.\d+\.\d+$') { throw 'Для классического Zapret требуется пакет Flowseal 1.x с winws.exe.' }
    $inactive = $state.Engine -eq 'Zapret2'
    $previous = $state.Zapret1Path
    if ($previous -and -not (Compare-InstalledRelease $state.Zapret1Version $Release.Version)) {
        if ($PackageOnly) { return $previous }
        return
    }
    if ($inactive -and $previous -and (Get-ZapretStandaloneProcess $previous)) {
        throw 'Закройте запущенный отдельно классический Zapret перед обновлением.'
    }
    $programFiles = Get-ZapretProgramFiles
    $destination = Join-Path $programFiles ('zapret-discord-youtube-' + $Release.Version)
    $retainedDriver = [IO.Directory]::Exists($destination)
    if ($retainedDriver -and -not (Test-DriverOnlyPackage $destination)) {
        throw "An existing release directory already occupies $destination."
    }

    $stage = [IO.Directory]::CreateDirectory((Join-Path $programFiles ('.ZapretManager-' + [guid]::NewGuid().ToString('N'))))
    $newPath = $null
    $registered = $false
    $switchAttempted = $false
    try {
        $zip = Join-Path $stage.FullName 'release.zip'
        Save-ZapretReleaseAsset $Release $zip -OnlineOnly:$OnlineOnly
        Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction Stop
        [IO.Compression.ZipFile]::ExtractToDirectory($zip, $stage.FullName)
        $extracted = Get-Item -LiteralPath (Join-Path $stage.FullName (Split-Path -Leaf $destination)) -ErrorAction Stop
        if (-not $extracted.PSIsContainer -or $extracted.Parent.FullName -ne $stage.FullName -or
            ($extracted.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw 'The official ZIP does not have the expected root folder.' }
        foreach ($required in @('service.bat', 'bin\winws.exe', 'bin\WinDivert.dll', 'bin\WinDivert64.sys', 'lists\list-general.txt')) {
            if (-not [IO.File]::Exists((Join-Path $extracted.FullName $required))) {
                throw "The new release is missing $required."
            }
        }
        $preferred = if (-not $inactive) { $state.ActiveProfile }
        Initialize-ZapretUserLists $extracted.FullName $previous
        $profile = Get-DefaultZapretProfile $extracted.FullName $preferred
        $null = Read-ZapretProfileArguments $extracted.FullName $profile
        if ($retainedDriver) {
            $existingBin = Join-Path $destination 'bin'
            $releaseBin = Join-Path $extracted.FullName 'bin'
            foreach ($driver in (Get-ChildItem -LiteralPath $existingBin -File)) {
                $sameVersion = Join-Path $releaseBin $driver.Name
                if (-not [IO.File]::Exists($sameVersion) -or
                    (Get-FileHash -LiteralPath $sameVersion).Hash -cne (Get-FileHash -LiteralPath $driver.FullName).Hash) {
                    throw 'The retained WinDivert image differs from the verified release file.'
                }
                [IO.File]::Delete($sameVersion)
            }
            $newPath = $destination
            foreach ($item in (Get-ChildItem -LiteralPath $releaseBin -Force)) {
                Move-Item -LiteralPath $item.FullName -Destination (Join-Path $existingBin $item.Name) -ErrorAction Stop
            }
            foreach ($item in (Get-ChildItem -LiteralPath $extracted.FullName -Force | Where-Object Name -ne 'bin')) {
                Move-Item -LiteralPath $item.FullName -Destination (Join-Path $destination $item.Name) -ErrorAction Stop
            }
        } else {
            [IO.Directory]::Move($extracted.FullName, $destination)
            $newPath = $destination
        }
        $command = Get-ZapretServiceCommandLine $destination $profile
        if ($inactive -or $PackageOnly) {
            if ($inactive -and $state.ServiceCommand) {
                Set-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Services\zapret' -Name 'ZapretManager.Zapret1.Path' -Value $destination -ErrorAction Stop
            }
            if ($PackageOnly) { return $destination }
        } elseif ($state.ServiceCommand) {
            $switchAttempted = $true
            Set-ZapretServiceRunning $false
            Set-ZapretServiceCommand $command
            Set-ZapretProfileLabel $profile
        } else {
            Register-ZapretService $command $profile
            $registered = $true
        }
        if (-not $inactive -and $state.Running) { Set-ZapretServiceRunning $true }
    } catch {
        if ($registered) { Unregister-ZapretService }
        if ($switchAttempted) {
            Set-ZapretServiceRunning $false
            Set-ZapretServiceCommand $state.ServiceCommand
            Set-ZapretProfileLabel $state.ActiveProfile
            Set-ZapretServiceRunning $state.Running
        }
        if ($newPath) { Move-ZapretPackageToArchive $newPath }
        throw
    } finally {
        $resolvedStage = Get-Item -LiteralPath $stage.FullName -ErrorAction SilentlyContinue
        if ($null -ne $resolvedStage -and $resolvedStage.Parent.FullName -eq $programFiles -and
            $resolvedStage.Name -match '^\.ZapretManager-[a-f0-9]{32}$' -and
            -not ($resolvedStage.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            Remove-Item -LiteralPath $resolvedStage.FullName -Recurse -Force -ErrorAction Stop
        }
    }
    if ($previous -and $previous -ne $destination) {
        Move-ZapretPackageToArchive $previous
    }
}

function Install-ZapretClassicForSelection {
    $release = Get-ZapretBundledRelease -Product Zapret
    if (-not $release) { throw 'Встроенный пакет Flowseal недоступен.' }
    Install-ManagedZapret $release -PackageOnly
}

function Remove-ManagedZapret {
    $state = Get-ZapretState
    if ($state.Engine -eq 'Zapret2') {
        $classic = $state.Zapret1Path
        if (-not $classic) { return }
        if (-not (Test-ZapretPackageLocation $classic)) { throw 'Эта установка классического Zapret управляется вне менеджера.' }
        if (Get-ZapretStandaloneProcess $classic) { throw 'Закройте запущенный отдельно классический Zapret перед удалением.' }
        Move-ZapretPackageToArchive $classic
        return
    }
    if (-not $state.InstallPath) { return }
    $removedService = $false
    try {
        Stop-ManagedZapret
        if ($state.ServiceCommand) {
            Unregister-ZapretService
            $removedService = $true
        }
        Move-ZapretPackageToArchive $state.InstallPath
    } catch {
        if ($removedService) { Register-ZapretService $state.ServiceCommand $state.ActiveProfile }
        if ($state.Running) { Set-ZapretServiceRunning $true }
        throw
    }
}

function Remove-ManagedZapret2 {
    $state = Get-ZapretState
    $root = Get-Zapret2InstallPath
    if (-not [IO.Directory]::Exists($root)) { return }
    Assert-Zapret2Package $root
    $selected = $state.Engine -eq 'Zapret2' -and $state.InstallPath -ieq $root -and $state.ServiceCommand
    if ($selected) {
        if ($state.ServiceStatus -notin 'Running', 'Stopped') { throw 'Дождитесь завершения перехода службы Zapret 2.' }
        Assert-ZapretTrustedServiceCommand $state.ServiceCommand $state.ActiveProfile
    }
    $removed = $false
    try {
        if ($selected) { Unregister-ZapretService; $removed = $true }
        if (Get-ZapretStandaloneProcess $root) { throw 'Закройте запущенный отдельно Zapret 2 перед удалением.' }
        Move-ZapretPackageToArchive $root
    } catch {
        if ($removed) { Register-ZapretService $state.ServiceCommand $state.ActiveProfile }
        if ($selected -and $state.Running) { Set-ZapretServiceRunning $true $state.ActiveProfile }
        throw
    }
}

function Update-ManagedZapret2 {
    param([string]$Tag, [switch]$Automatic, [ref]$CheckedRelease)
    $state = Get-ZapretState
    $root = Get-Zapret2InstallPath
    $installed = $state.Zapret2Version
    if ($Automatic -and (-not $installed -or $Tag -cnotmatch '\Av?2\.\d{1,6}\.\d{1,6}\z')) { return }
    Import-Module (Join-Path $PSScriptRoot 'ZapretManager.Releases.psm1') -ErrorAction Stop
    $online = $true
    try {
        $offer = Get-FlowsealRelease -Product Zapret2
        if ($Automatic -and $offer.Tag -cne $Tag) { return }
    } catch {
        if ($Automatic) { throw }
        $online = $false
        $offer = Get-ZapretBundledRelease -Product Zapret2
    }
    if (-not $offer.InstallSupported) { throw $offer.Note }
    $newer = Compare-InstalledRelease $installed $offer.Version
    if ($Automatic -and -not $newer) { return }
    $bundled = Get-ZapretBundledRelease -Product Zapret2
    if ($null -ne $CheckedRelease) {
        $CheckedRelease.Value = [pscustomobject]@{
            Product='Zapret2'; Version=$offer.Version; Tag=$offer.Tag; Url=$offer.Url; InstallSupported=$offer.InstallSupported
            Bundled=($offer.Version -eq $bundled.Version); OnlineChecked=$online
        }
    }
    $download = $newer -and [version]$offer.Version -gt [version]$bundled.Version
    $selected = $state.Engine -eq 'Zapret2' -and $state.InstallPath -ieq $root -and $state.ServiceCommand
    $transition = @{ Stopped = $false; Reconfigured = $false }
    $options = @{ Repair = $true }
    if ($download) { $options.Release = $offer }
    if ($selected) {
        $options.BeforeInstall = {
            if ($state.ServiceStatus -notin 'Running', 'Stopped') { throw 'Дождитесь завершения перехода службы Zapret 2.' }
            if ($state.Running) {
                Assert-ZapretTrustedServiceCommand $state.ServiceCommand $state.ActiveProfile
                Set-ZapretServiceRunning $false
                $transition.Stopped = $true
            }
        }
        $options.OnInstalled = {
            $profile = Get-DefaultZapretProfile $root $state.ActiveProfile
            $command = Get-ZapretServiceCommandLine $root $profile
            if ($command -cne $state.ServiceCommand) {
                $transition.Reconfigured = $true
                Set-ZapretServiceCommand $command $profile
                Set-ZapretProfileLabel $profile
            }
            if ($transition.Stopped) { Set-ZapretServiceRunning $true $profile }
        }
    }
    try { Install-Zapret2Package @options | Out-Null }
    catch {
        $failure = $_
        if ($transition.Reconfigured) {
            Set-ZapretServiceCommand $state.ServiceCommand $state.ActiveProfile
            Set-ZapretProfileLabel $state.ActiveProfile
        }
        if ($transition.Stopped) { Set-ZapretServiceRunning $true $state.ActiveProfile }
        throw $failure
    }
    if (-not $online) { return 'GitHub недоступен. Файлы Zapret 2 проверены по встроенному пакету.' }
    if (-not $installed) { return "Пакет Flowseal Zapret 2 $($offer.Version) установлен." }
    if ($newer) { return "Zapret 2 обновлён до версии $($offer.Version)." }
    "Установлена актуальная версия Zapret 2 $installed. Файлы проверены."
}

function Install-ZapretManagerRelease {
    param([ValidateSet('Zapret', 'TgWsProxy')][string]$Product, [string]$Tag, [switch]$Automatic)

    if ($Automatic) {
        if ($Tag -cnotmatch '\Av?[0-9]{1,9}\.[0-9]{1,9}\.[0-9]{1,9}\z') { throw 'Не удалось определить версию обновления.' }
        Import-Module (Join-Path $PSScriptRoot 'ZapretManager.Releases.psm1') -ErrorAction Stop
        $release = Get-FlowsealRelease -Product $Product -Tag $Tag
        if (-not (Test-ComponentAutoUpdate $Product (Get-ZapretManagerHomeState).Packages.$Product $release)) { return $false }
        if ($Product -eq 'Zapret') { Install-ManagedZapret $release -OnlineOnly | Out-Null }
        else { Install-ManagedTgWsProxy $release -OnlineOnly | Out-Null }
        return $true
    }
    $release = Get-ZapretBundledRelease -Product $Product -Tag $Tag
    if (-not $release) {
        Import-Module (Join-Path $PSScriptRoot 'ZapretManager.Releases.psm1') -ErrorAction Stop
        $query = @{ Product = $Product }
        if ($Tag) { $query.Tag = $Tag }
        $release = Get-FlowsealRelease @query
    }
    if (-not $release.InstallSupported) { throw $release.Note }
    if ($Product -eq 'Zapret') { Install-ManagedZapret $release }
    else { Install-ManagedTgWsProxy $release }
}

Export-ModuleMember -Function Open-ZapretMigrationFile, Get-ZapretManagerHomeState, Get-ZapretManagerReleaseOffers,
    Start-ManagedZapret, Stop-ManagedZapret, Start-ManagedTgWsProxy, Stop-ManagedTgWsProxy,
    Install-ZapretManagerRelease, Install-ZapretClassicForSelection, Remove-ManagedZapret, Remove-ManagedTgWsProxy,
    Update-ManagedZapret2, Remove-ManagedZapret2
