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
                if ($CheckProtection) { throw "Файл Flowseal Zapret 2 не прошёл проверку SHA-256: $relative. Остановите Zapret 2 и нажмите «Проверить установку» во вкладке «Обновления»." }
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
    param([string]$Destination, [string]$Package, [string[]]$Items, [string]$BackupDirectory, [switch]$AllowReplacement)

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
                # Only immutable, manifest-pinned runtime files can be overwritten.
                if ($relative -notmatch '^(bin|lua)\\' -or -not $script:files.Contains($relative)) { continue }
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
    param([switch]$Repair)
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
        if ($existing) {
            Assert-Zapret2Location $destination (Get-Zapret2InstallPath)
            $items = @(Get-Zapret2RepairItems $destination -CheckProtection -IncludeDefaults -AllowReplacement:$Repair)
            if (-not $items.Count) { return $destination }
        }
        $stage = Join-Path $parent ('.install-' + [guid]::NewGuid().ToString('N'))
        [void][IO.Directory]::CreateDirectory($stage)
        Assert-Zapret2ProtectedItem $stage
        $archive = Join-Path $stage 'windows.zip'
        if (-not (Save-ZapretBundledAsset -Product Zapret2 -Tag $script:version -ExpectedSha256 $script:archiveHash -Destination $archive)) {
            throw 'Встроенный архив Flowseal Zapret 2 не найден.'
        }
        $package = Join-Path $stage 'package'
        Expand-Zapret2Package -Archive $archive -Destination $package
        if ($existing) {
            Repair-Zapret2Files $destination $package $items (Join-Path $stage 'backups') -AllowReplacement:$Repair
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

Export-ModuleMember -Function Get-Zapret2WindowsFileHashes, Get-Zapret2InstallPath, Get-Zapret2LegacyPath,
    Assert-Zapret2Package, Assert-Zapret2LegacyPackage, Install-Zapret2Package
