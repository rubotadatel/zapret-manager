Set-StrictMode -Version 2.0
Import-Module (Join-Path $PSScriptRoot 'ZapretManager.Offline.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'ZapretManager.Profiles.psm1') -ErrorAction Stop

$script:version = '2.0.0'
$script:archiveHash = 'ad02953143b6ac5cafff38062370626992e277b64f562d6c6e913e60496a9d80'
$script:legacyFiles = [ordered]@{
    'bin\winws2.exe'       = '9118b6b67c9f666f22c86f79323937b8f0d79f4358f1eec96f6c00cbdd61bed6'
    'bin\cygwin1.dll'      = '103104a52e5293ce418944725df19e2bf81ad9269b9a120d71d39028e821499b'
    'bin\WinDivert.dll'    = '16abd6a029e65557c6a309bea7b13bf81fff4e193567582e1cddbf6719f323e0'
    'bin\WinDivert64.sys'  = '8da085332782708d8767bcace5327a6ec7283c17cfb85e40b03cd2323a90ddc2'
    'lua\zapret-lib.lua'   = '79046853613128d8fcba19921a90ec91187f877ead6b893b155c1d7f7804e74e'
    'lua\zapret-antidpi.lua' = 'ff6165a12d37915a98caef6462fe5bdd0138e567e447d1f65e33b5bb4e398424'
    'docs\LICENSE.txt'     = 'd089978dd77d53cb6aa5dff51cfdbff617e52dd44af1ac44a6df02c6644f17d5'
}

$manifest = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'FlowsealZapret2.json')) | ConvertFrom-Json -ErrorAction Stop
if ($manifest.Version -cne $script:version) { throw 'Не совпадает версия манифеста Flowseal Zapret 2.' }
$script:files = [ordered]@{}
foreach ($entry in $manifest.Files.PSObject.Properties) {
    if ($entry.Name -cnotmatch '\A(?:(?:bin|lua|lists)/[a-zA-Z0-9._-]+|general(?: \([A-Z0-9 -]+\))?\.bat)\z' -or
        $entry.Name -match '(?:^|/)\.{1,2}$' -or $entry.Value -cnotmatch '\A[0-9a-f]{64}\z') { throw 'Некорректный файл в манифесте Flowseal Zapret 2.' }
    $script:files.Add($entry.Name.Replace('/', '\'), $entry.Value)
}
$script:userLists = [ordered]@{
    'lists\ipset-exclude-user.txt' = @('203.0.113.113/32')
    'lists\list-exclude-user.txt' = @('domain.example.abc')
    'lists\list-general-user.txt' = @('# Never leave this file empty', 'domain.example.abc')
}

function Get-Zapret2WindowsFileHashes {
    $hashes = [ordered]@{}
    foreach ($file in $script:files.Keys) { $hashes[$file] = $script:files[$file] }
    $hashes
}

function Get-Zapret2InstallPath {
    $programFiles = [Environment]::GetFolderPath([Environment+SpecialFolder]::ProgramFiles)
    Join-Path $programFiles "Zapret Manager\zapret2-flowseal-$script:version"
}

function Get-Zapret2ReleaseRecord {
    param([string]$Directory)
    $marker = Join-Path $Directory '.flowseal-release.json'
    if (-not [IO.File]::Exists($marker)) { return }
    Assert-Zapret2ProtectedItem $marker
    if ([IO.FileInfo]::new($marker).Length -gt 128KB) { throw 'Слишком большой файл версии Zapret 2.' }
    $record = [IO.File]::ReadAllText($marker) | ConvertFrom-Json -ErrorAction Stop
    if ($record.Version -cnotmatch '\A2\.\d{1,6}\.\d{1,6}\z' -or $record.Digest -cnotmatch '\Asha256:[a-f0-9]{64}\z' -or
        -not $record.Files) { throw 'Некорректное описание установленной версии Flowseal Zapret 2.' }
    $record
}

function Get-Zapret2InstalledVersion {
    $directory = Get-Zapret2InstallPath
    if (-not [IO.File]::Exists((Join-Path $directory 'bin\winws2.exe'))) { return }
    try {
        Assert-Zapret2Location $directory (Get-Zapret2InstallPath)
        $record = Get-Zapret2ReleaseRecord $directory
    } catch {
        # Keep unrelated pages usable. The installer still rejects invalid metadata.
        return 'Не определена'
    }
    if ($record) { return $record.Version }
    $script:version
}

function Get-Zapret2LegacyPath {
    $programFiles = [Environment]::GetFolderPath([Environment+SpecialFolder]::ProgramFiles)
    Join-Path $programFiles 'Zapret Manager\zapret2-1.0.8'
}

function Assert-Zapret2ProtectedItem {
    param([string]$Path)
    $trusted = @('S-1-5-18', 'S-1-5-32-544', 'S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464')
    $unsafe = [Security.AccessControl.FileSystemRights]'Write,Delete,DeleteSubdirectoriesAndFiles,ChangePermissions,TakeOwnership'
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
        ($item -is [IO.FileInfo] -and $item.LinkType -eq 'HardLink')) { throw "Обнаружена ссылка в пути zapret2. $Path" }
    $acl = Get-Acl -LiteralPath $Path -ErrorAction Stop
    if ($acl.GetOwner([Security.Principal.SecurityIdentifier]).Value -notin $trusted) {
        throw "Файлы установки zapret2 должны принадлежать администраторам или системе. $Path"
    }
    foreach ($rule in $acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier])) {
        if ($rule.AccessControlType -eq 'Allow' -and $rule.IdentityReference.Value -notin $trusted -and
            ($rule.PropagationFlags -band [Security.AccessControl.PropagationFlags]::InheritOnly) -eq 0 -and
            ($rule.FileSystemRights -band $unsafe)) {
            throw "В папке установки zapret2 обычным пользователям разрешена запись. $Path"
        }
    }
}

function Get-Zapret2RepairItems {
    param([string]$Directory, [switch]$CheckProtection, [switch]$IncludeDefaults,
        [switch]$VerifyArchive, [switch]$AllowReplacement, [switch]$Legacy)

    $files = if ($Legacy) { $script:legacyFiles } else { $script:files }
    $folders = if ($Legacy) { 'bin', 'lua', 'docs', 'lists' } else { 'bin', 'lua', 'lists', 'utils' }
    $immutable = @($files.Keys | Where-Object { $Legacy -or $_ -match '^(bin|lua)\\' })
    $items = if ($IncludeDefaults -or $VerifyArchive) { $folders + @($files.Keys) + @($script:userLists.Keys) }
        else { $folders + $immutable }
    foreach ($relative in $items) {
        $path = Join-Path $Directory $relative
        try { $item = Get-Item -LiteralPath $path -Force -ErrorAction Stop }
        catch [Management.Automation.ItemNotFoundException] {
            # Flowseal moves the saved IP set into the active list in "loaded" mode.
            if ($IncludeDefaults -and -not $VerifyArchive -and $relative -eq 'lists\ipset-all.txt.backup') {
                $active = Get-Item -LiteralPath (Join-Path $Directory 'lists\ipset-all.txt') -Force -ErrorAction SilentlyContinue
                if ($active -is [IO.FileInfo] -and $active.Length -le 32MB) {
                    if ($CheckProtection) { Assert-Zapret2ProtectedItem $active.FullName }
                    if ((Get-ZapretIpSetMode ([IO.File]::ReadAllBytes($active.FullName))) -eq 'loaded') { continue }
                }
            }
            $relative
            continue
        }
        if ($item.PSIsContainer -ne ($relative -in $folders)) { throw "Некорректный тип файла или папки Zapret 2. $relative" }
        if ($CheckProtection) { Assert-Zapret2ProtectedItem $path }
        if (($VerifyArchive -and $files.Contains($relative)) -or $relative -in $immutable) {
            $digest = (Get-FileHash -LiteralPath $path -Algorithm SHA256 -ErrorAction Stop).Hash
            if ($digest -ine $files[$relative]) {
                if ($AllowReplacement) { $relative; continue }
                if ($Legacy) { throw "В прежней установке Zapret 2 изменён $relative. Остановите прежний движок и выберите Flowseal Zapret 2 во вкладке «Тесты»." }
                if ($CheckProtection) { throw "Файл Flowseal Zapret 2 не прошёл проверку SHA-256: $relative. Остановите Zapret 2 и нажмите «Обновить» во вкладке «Обновления»." }
                throw "Файл из встроенного архива Flowseal Zapret 2 не прошёл проверку SHA-256: $relative"
            }
        }
    }
    if ($CheckProtection -and -not $Legacy) {
        $inputs = @('utils\game_filter.enabled', 'utils\youtube_ws.enabled')
        if (-not $IncludeDefaults) {
            $inputs += @($files.Keys | Where-Object { $_ -like 'lists\*' }) + @($script:userLists.Keys)
        }
        foreach ($relative in $inputs) {
            $path = Join-Path $Directory $relative
            if ([IO.File]::Exists($path)) { Assert-Zapret2ProtectedItem $path }
        }
    }
    foreach ($name in 'bin', 'lua') {
        $folder = Join-Path $Directory $name
        if (-not [IO.Directory]::Exists($folder)) { continue }
        foreach ($child in [IO.Directory]::EnumerateFileSystemEntries($folder)) {
            $key = Join-Path $name ([IO.Path]::GetFileName($child))
            if (-not $files.Contains($key)) { throw "Посторонний файл в рабочей папке Zapret 2. $key" }
        }
    }
}

function Assert-Zapret2Files {
    param([string]$Directory, [switch]$CheckProtection, [switch]$VerifyArchive, [switch]$Legacy)
    $missing = @(Get-Zapret2RepairItems $Directory -CheckProtection:$CheckProtection -VerifyArchive:$VerifyArchive -Legacy:$Legacy)
    if ($missing.Count) { throw ('В пакете Zapret 2 отсутствует ' + ($missing -join ', ') + '.') }
}

function Assert-Zapret2Location {
    param([string]$InstallPath, [string]$Canonical)
    if ([IO.Path]::GetFullPath($InstallPath) -ine $Canonical) { throw 'Выберите пакет Zapret 2, установленный менеджером.' }
    $parent = [IO.Path]::GetDirectoryName($Canonical)
    foreach ($directory in ([IO.Path]::GetDirectoryName($parent)), $parent, $Canonical) {
        Assert-Zapret2ProtectedItem $directory
    }
}

function Assert-Zapret2Package {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$InstallPath)
    Assert-Zapret2Location $InstallPath (Get-Zapret2InstallPath)
    Assert-Zapret2Files $InstallPath -CheckProtection
}

function Assert-Zapret2LegacyPackage {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$InstallPath)
    Assert-Zapret2Location $InstallPath (Get-Zapret2LegacyPath)
    Assert-Zapret2Files $InstallPath -CheckProtection -Legacy
}

function Expand-Zapret2Package {
    param([string]$Archive, [string]$Destination)
    Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction Stop
    $zip = [IO.Compression.ZipFile]::OpenRead($Archive)
    try {
        foreach ($directory in 'bin', 'lua', 'lists', 'utils') {
            [void][IO.Directory]::CreateDirectory((Join-Path $Destination $directory))
        }
        if ($zip.Entries.Count -ne $script:files.Count) { throw 'В архиве Flowseal Zapret 2 неверный состав файлов.' }
        foreach ($relative in $script:files.Keys) {
            $source = $relative.Replace('\', '/')
            $entry = $zip.GetEntry($source)
            if ($null -eq $entry -or $entry.Length -gt 16MB) { throw "В Windows-пакете некорректный файл $source." }
            [IO.Compression.ZipFileExtensions]::ExtractToFile($entry, (Join-Path $Destination $relative))
        }
    } finally { $zip.Dispose() }
    foreach ($relative in $script:userLists.Keys) {
        [IO.File]::WriteAllLines((Join-Path $Destination $relative), [string[]]$script:userLists[$relative], [Text.Encoding]::ASCII)
    }
    Assert-Zapret2Files $Destination -VerifyArchive
}

function Expand-FlowsealZapret2Release {
    param([string]$Archive, [string]$Destination, $Release)

    # Only import regular files at explicitly supported locations. Runtime hashes
    # and the parser's command allowlist always come from the manager itself.
    Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction Stop
    $zip = [IO.Compression.ZipFile]::OpenRead($Archive)
    $prefix = "zapret-discord-youtube-$($Release.Version)/"
    $content = [ordered]@{}
    try {
        foreach ($directory in 'bin', 'lua', 'lists', 'utils') {
            [void][IO.Directory]::CreateDirectory((Join-Path $Destination $directory))
        }
        $total = 0L
        foreach ($entry in $zip.Entries) {
            $entryName = $entry.FullName.Replace('\', '/')
            if (-not $entryName.StartsWith($prefix, [StringComparison]::Ordinal)) { continue }
            $name = $entryName.Substring($prefix.Length)
            if ($name -notmatch '\A(?:(bin|lua|lists)/[A-Za-z0-9._-]+|general(?: \([A-Z0-9 -]+\))?\.bat)\z') { continue }
            $relative = $name.Replace('/', '\')
            if (-not $script:files.Contains($relative) -and $relative -notlike '*.bat') {
                if ($name -match '^(bin|lua)/') { throw 'В новом выпуске изменён состав движка. Обновите Zapret Manager.' }
                continue
            }
            $total += $entry.Length
            if ($entry.Length -gt 16MB -or $total -gt 64MB -or $content.Count -ge 256 -or $content.Contains($relative) -or
                ($relative -like '*.bat' -and $entry.Length -gt 1MB)) { throw 'Недопустимый состав архива Flowseal.' }
            $target = Join-Path $Destination $relative
            [IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $target)
            $content[$relative] = (Get-FileHash -LiteralPath $target -Algorithm SHA256 -ErrorAction Stop).Hash.ToLowerInvariant()
        }
    } finally { $zip.Dispose() }
    foreach ($name in $script:files.Keys) {
        if (-not $content.Contains($name)) { throw "Новый пакет не содержит $name. Обновите Zapret Manager." }
        if ($name -match '^(bin|lua)\\' -and $content[$name] -ine $script:files[$name]) {
            throw "В новом пакете изменён $name. Для проверки этой версии требуется обновление Zapret Manager."
        }
    }
    foreach ($name in $script:userLists.Keys) {
        [IO.File]::WriteAllLines((Join-Path $Destination $name), [string[]]$script:userLists[$name], [Text.Encoding]::ASCII)
    }
    Assert-Zapret2Files $Destination
    foreach ($name in @($content.Keys | Where-Object { $_ -like '*.bat' -and $content[$_] -ine $script:files[$_] })) {
        $path = Join-Path $Destination $name
        try {
            $text = ConvertTo-ZapretImportedProfile $Destination $name ([IO.File]::ReadAllText($path))
            [IO.File]::WriteAllText($path, $text, [Text.UTF8Encoding]::new($false))
            $content[$name] = (Get-FileHash -LiteralPath $path -Algorithm SHA256 -ErrorAction Stop).Hash.ToLowerInvariant()
        } catch { throw "Стратегия $name требует более новой версии Zapret Manager." }
    }
    $record = @{ Version=$Release.Version; Digest=$Release.Digest; Files=$content }
    [IO.File]::WriteAllText((Join-Path $Destination '.flowseal-release.json'), ($record | ConvertTo-Json -Depth 4), [Text.UTF8Encoding]::new($false))
    $content
}

function Get-FlowsealZapret2Changes {
    param([string]$Directory, $Content, $Previous)
    foreach ($name in $Content.Keys) {
        if ($name -match '^(bin|lua)\\') { continue }
        $path = Join-Path $Directory $name
        if (-not [IO.File]::Exists($path)) {
            # Loading a custom IPSet consumes the backup; keep that state across updates.
            if ($name -ne 'lists\ipset-all.txt.backup') { $name }
            continue
        }
        Assert-Zapret2ProtectedItem $path
        $expected = $script:files[$name]
        if ($Previous) {
            $property = $Previous.Files.PSObject.Properties[$name]
            $expected = if ($property) { $property.Value }
        }
        # User-edited lists and profiles survive updates, even under stock names.
        if ($expected -and $Content[$name] -ine $expected -and
            (Get-FileHash -LiteralPath $path -Algorithm SHA256 -ErrorAction Stop).Hash -ieq $expected) { $name }
    }
    '.flowseal-release.json'
}

function Copy-Zapret2LegacyUserLists {
    param([string]$Destination)
    $legacy = Get-Zapret2LegacyPath
    if (-not [IO.Directory]::Exists($legacy)) { return }
    try {
        Assert-Zapret2Location $legacy $legacy
        Assert-Zapret2ProtectedItem (Join-Path $legacy 'lists')
    } catch { return }
    foreach ($relative in $script:userLists.Keys) {
        $path = Join-Path $legacy $relative
        try {
            Assert-Zapret2ProtectedItem $path
            $item = Get-Item -LiteralPath $path -Force -ErrorAction Stop
            if ($item -isnot [IO.FileInfo] -or $item.Length -le 0 -or $item.Length -gt 1MB) { continue }
            $data = [IO.File]::ReadAllBytes($path)
        } catch { continue }
        if ([Array]::IndexOf($data, [byte]0) -lt 0) { [IO.File]::WriteAllBytes((Join-Path $Destination $relative), $data) }
    }
}

function Assert-Zapret2StoppedForRepair {
    param([string]$Destination)
    $expected = Join-Path $Destination 'bin\winws2.exe'
    $processes = [Diagnostics.Process]::GetProcessesByName('winws2')
    try {
        foreach ($process in $processes) {
            if ($process.HasExited) { continue }
            try { $exe = $process.MainModule.FileName } catch { if ($process.HasExited) { continue }; $exe = $null }
            if (-not $exe -or $exe -ieq $expected) {
                throw 'Сначала остановите работающий Zapret 2 и повторите восстановление файлов.'
            }
        }
    } finally { foreach ($process in $processes) { $process.Dispose() } }
}

function Repair-Zapret2Files {
    param([string]$Destination, [string]$Package, [string[]]$Items, [string]$BackupDirectory, [switch]$AllowReplacement,
        [switch]$ReleaseUpdate, [scriptblock]$OnInstalled)

    Assert-Zapret2StoppedForRepair $Destination
    [void][IO.Directory]::CreateDirectory($BackupDirectory)
    $applied = [Collections.Generic.List[object]]::new()
    try {
        foreach ($relative in $Items) {
            $source = Join-Path $Package $relative
            $target = Join-Path $Destination $relative
            $directory = [IO.Directory]::Exists($source)
            $backup = $null
            if ($directory) {
                if ([IO.Directory]::Exists($target)) { Assert-Zapret2ProtectedItem $target; continue }
                [void][IO.Directory]::CreateDirectory($target)
            } elseif ([IO.File]::Exists($target)) {
                # A release update may also replace unmodified stock files selected above.
                if (-not $ReleaseUpdate -and ($relative -notmatch '^(bin|lua)\\' -or -not $script:files.Contains($relative))) { continue }
                Assert-Zapret2ProtectedItem $target
                if (-not $AllowReplacement) {
                    if ((Get-FileHash -LiteralPath $target -Algorithm SHA256 -ErrorAction Stop).Hash -ine $script:files[$relative]) {
                        throw "При установке изменился файл $relative. Повторите проверку во вкладке «Обновления»."
                    }
                    continue
                }
                $backup = Join-Path $BackupDirectory ($applied.Count.ToString() + '.bak')
                [IO.File]::Replace($source, $target, $backup)
            } else {
                [IO.File]::Move($source, $target)
            }
            $applied.Add([pscustomobject]@{ Target = $target; Backup = $backup; Directory = $directory })
        }
        Assert-Zapret2Package $Destination
        $stillMissing = @(Get-Zapret2RepairItems $Destination -CheckProtection -IncludeDefaults)
        if ($stillMissing.Count) { throw 'Не все комплектные файлы оказались на месте после восстановления.' }
        if ($OnInstalled) { & $OnInstalled }
    } catch {
        $problem = $_
        $rollbackErrors = @()
        for ($i = $applied.Count - 1; $i -ge 0; $i--) {
            $change = $applied[$i]
            try {
                if ($change.Backup) { [IO.File]::Replace($change.Backup, $change.Target, [NullString]::Value) }
                elseif ($change.Directory) { [IO.Directory]::Delete($change.Target) }
                else { [IO.File]::Delete($change.Target) }
            } catch { $rollbackErrors += $change.Target }
        }
        if ($rollbackErrors.Count) {
            [IO.File]::WriteAllLines((Join-Path $BackupDirectory 'restore-pending.txt'), [string[]]$rollbackErrors)
            throw "Восстановление прервано. Резервные копии сохранены в $BackupDirectory. $($problem.Exception.Message)"
        }
        throw $problem
    }
}

function Install-Zapret2Package {
    [CmdletBinding()]
    param([switch]$Repair, $Release, [scriptblock]$BeforeInstall, [scriptblock]$OnInstalled)
    if (-not [Environment]::Is64BitOperatingSystem) { throw 'Встроенной версии Zapret 2 требуется 64-разрядная Windows.' }
    $destination = Get-Zapret2InstallPath
    $parent = [IO.Path]::GetDirectoryName($destination)
    Assert-Zapret2ProtectedItem ([IO.Path]::GetDirectoryName($parent))
    [void][IO.Directory]::CreateDirectory($parent)
    Assert-Zapret2ProtectedItem $parent

    # The operation mutex is session-local. Serialize writers across Windows logon sessions.
    $lockPath = Join-Path $parent '.flowseal-zapret2-install.lock'
    if (Get-Item -LiteralPath $lockPath -Force -ErrorAction SilentlyContinue) { Assert-Zapret2ProtectedItem $lockPath }
    try { $lock = [IO.File]::Open($lockPath, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::Write, [IO.FileShare]::None) }
    catch [IO.IOException] { throw 'Другой процесс выполняет установку Flowseal Zapret 2. Повторите попытку.' }
    $stage = $null
    try {
        $existing = [IO.Directory]::Exists($destination)
        $previous = if ($existing) {
            Assert-Zapret2Location $destination (Get-Zapret2InstallPath)
            Get-Zapret2ReleaseRecord $destination
        }
        if ($Release -and ($Release.Product -cne 'Zapret2' -or $Release.Version -cnotmatch '\A2\.\d{1,6}\.\d{1,6}\z' -or
            $Release.Tag.TrimStart('v') -cne $Release.Version -or -not $Release.InstallSupported -or
            [version]$Release.Version -le [version]$script:version -or
            ($previous -and [version]$Release.Version -lt [version]$previous.Version))) { throw 'Недопустимый выпуск Flowseal Zapret 2.' }
        if ($existing) {
            $items = @(Get-Zapret2RepairItems $destination -CheckProtection -IncludeDefaults -AllowReplacement:$Repair)
            if (-not $items.Count -and -not $Release) { return $destination }
        }
        $stage = Join-Path $parent ('.install-' + [guid]::NewGuid().ToString('N'))
        [void][IO.Directory]::CreateDirectory($stage)
        Assert-Zapret2ProtectedItem $stage
        $archive = Join-Path $stage 'windows.zip'
        $package = Join-Path $stage 'package'
        if ($Release) {
            Import-Module (Join-Path $PSScriptRoot 'ZapretManager.Releases.psm1') -ErrorAction Stop
            Save-FlowsealArchive -Release $Release -Destination $archive | Out-Null
            $content = Expand-FlowsealZapret2Release $archive $package $Release
            if ($existing) {
                $changes = @(Get-FlowsealZapret2Changes $destination $content $previous | Where-Object { $_ -notin $items })
                $items += $changes
            }
        } else {
            if (-not (Save-ZapretBundledAsset -Product Zapret2 -Tag $script:version -ExpectedSha256 $script:archiveHash -Destination $archive)) {
                throw 'Встроенный архив Flowseal Zapret 2 не найден.'
            }
            Expand-Zapret2Package -Archive $archive -Destination $package
        }
        if ($existing) {
            if ($BeforeInstall) { & $BeforeInstall }
            Repair-Zapret2Files $destination $package $items (Join-Path $stage 'backups') -AllowReplacement:$Repair -ReleaseUpdate:([bool]$Release) -OnInstalled $OnInstalled
        } else {
            Copy-Zapret2LegacyUserLists $package
            Assert-Zapret2Files $package -CheckProtection
            [IO.Directory]::Move($package, $destination)
        }
        $destination
    } finally {
        if ($stage -and -not [IO.File]::Exists((Join-Path $stage 'backups\restore-pending.txt'))) {
            $item = Get-Item -Force -LiteralPath $stage -ErrorAction SilentlyContinue
            if ($item -is [IO.DirectoryInfo] -and $item.Parent.FullName -ieq $parent -and
                $item.Name -match '\A\.install-[0-9a-f]{32}\z' -and -not ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                Remove-Item -LiteralPath $item.FullName -Force -Recurse -ErrorAction SilentlyContinue
            }
        }
        $lock.Dispose()
    }
}

Export-ModuleMember -Function Get-Zapret2InstalledVersion, Get-Zapret2WindowsFileHashes, Get-Zapret2InstallPath, Get-Zapret2LegacyPath,
    Assert-Zapret2Package, Assert-Zapret2LegacyPackage, Install-Zapret2Package
