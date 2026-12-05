Set-StrictMode -Version 2.0
Import-Module (Join-Path $PSScriptRoot 'ZapretManager.Offline.psm1') -ErrorAction Stop

$script:version = '1.0.8'
$script:archiveHash = 'a56c545617a100edb79a2f871d7e2f680c6f794d2902fe99235cf08ed47a4aea'
$script:files = [ordered]@{
    'bin\winws2.exe'       = '9118b6b67c9f666f22c86f79323937b8f0d79f4358f1eec96f6c00cbdd61bed6'
    'bin\cygwin1.dll'      = '103104a52e5293ce418944725df19e2bf81ad9269b9a120d71d39028e821499b'
    'bin\WinDivert.dll'    = '16abd6a029e65557c6a309bea7b13bf81fff4e193567582e1cddbf6719f323e0'
    'bin\WinDivert64.sys'  = '8da085332782708d8767bcace5327a6ec7283c17cfb85e40b03cd2323a90ddc2'
    'lua\zapret-lib.lua'   = '79046853613128d8fcba19921a90ec91187f877ead6b893b155c1d7f7804e74e'
    'lua\zapret-antidpi.lua' = 'ff6165a12d37915a98caef6462fe5bdd0138e567e447d1f65e33b5bb4e398424'
    'docs\LICENSE.txt'     = 'd089978dd77d53cb6aa5dff51cfdbff617e52dd44af1ac44a6df02c6644f17d5'
}

function Get-Zapret2WindowsFileHashes {
    $hashes = [ordered]@{}
    foreach ($file in $script:files.Keys) { $hashes[$file] = $script:files[$file] }
    $hashes
}

function Get-Zapret2InstallPath {
    $programFiles = [Environment]::GetFolderPath([Environment+SpecialFolder]::ProgramFiles)
    Join-Path $programFiles "Zapret Manager\zapret2-$script:version"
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

function Get-Zapret2MissingItems {
    param([string]$Directory, [switch]$CheckProtection, [switch]$IncludeDefaults)

    $folders = @('bin', 'lua', 'docs', 'lists')
    $items = $folders + @($script:files.Keys)
    if ($IncludeDefaults) { $items += 'general.bat', 'lists\list-general-user.txt' }
    foreach ($file in $items) {
        $path = Join-Path $Directory $file
        try { $item = Get-Item -LiteralPath $path -Force -ErrorAction Stop }
        catch [Management.Automation.ItemNotFoundException] { $file; continue }
        if ($item.PSIsContainer -ne ($file -in $folders)) { throw "Некорректный тип файла или папки Zapret 2. $file" }
        if ($CheckProtection) { Assert-Zapret2ProtectedItem $path }
        if ($script:files.Contains($file)) {
            $digest = (Get-FileHash -LiteralPath $path -Algorithm SHA256 -ErrorAction Stop).Hash
            if ($digest -ine $script:files[$file]) { throw "Файл zapret2 отличается от официальной версии. $file" }
        }
    }
    foreach ($directoryName in 'bin', 'lua') {
        $folder = Join-Path $Directory $directoryName
        if (-not [IO.Directory]::Exists($folder)) { continue }
        foreach ($file in [IO.Directory]::EnumerateFileSystemEntries($folder)) {
            $key = Join-Path $directoryName ([IO.Path]::GetFileName($file))
            if (-not $script:files.Contains($key)) { throw "Посторонний файл в рабочей папке zapret2. $key" }
        }
    }
}

function Assert-Zapret2Files {
    param([string]$Directory, [switch]$CheckProtection)
    $missing = @(Get-Zapret2MissingItems $Directory -CheckProtection:$CheckProtection)
    if ($missing.Count) { throw ('В пакете Zapret 2 отсутствует ' + ($missing -join ', ') + '.') }
}

function Assert-Zapret2Location {
    param([string]$InstallPath)
    $canonical = Get-Zapret2InstallPath
    if ([IO.Path]::GetFullPath($InstallPath) -ine $canonical) { throw 'Выберите пакет zapret2, установленный менеджером.' }
    $parent = [IO.Path]::GetDirectoryName($canonical)
    foreach ($directory in ([IO.Path]::GetDirectoryName($parent)), $parent, $canonical) {
        Assert-Zapret2ProtectedItem $directory
    }
}

function Assert-Zapret2Package {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$InstallPath)
    Assert-Zapret2Location $InstallPath
    Assert-Zapret2Files $InstallPath -CheckProtection
}

function Expand-Zapret2Package {
    param([string]$Archive, [string]$Destination)
    Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction Stop
    $zip = [IO.Compression.ZipFile]::OpenRead($Archive)
    try {
        foreach ($directory in 'bin', 'lua', 'docs', 'lists') {
            [void][IO.Directory]::CreateDirectory((Join-Path $Destination $directory))
        }
        if ($zip.Entries.Count -ne $script:files.Count) { throw 'В архиве Zapret 2 неверный состав файлов.' }
        foreach ($file in $script:files.Keys) {
            $source = $file.Replace('\', '/')
            $entry = $zip.GetEntry($source)
            if ($null -eq $entry) { throw "В Windows-пакете отсутствует файл $source." }
            [IO.Compression.ZipFileExtensions]::ExtractToFile($entry, (Join-Path $Destination $file))
        }
    } finally { $zip.Dispose() }

    Assert-Zapret2Files $Destination
    $command = '"%~dp0bin\winws2.exe" --wf-tcp-out=443 --lua-init=@"%~dp0lua\zapret-lib.lua" --lua-init=@"%~dp0lua\zapret-antidpi.lua" --filter-tcp=443 --payload=tls_client_hello --lua-desync=multisplit:pos=1,midsld'
    [IO.File]::WriteAllLines((Join-Path $Destination 'general.bat'), [string[]]@('@echo off', $command), [Text.Encoding]::ASCII)
    [IO.File]::WriteAllText((Join-Path $Destination 'lists\list-general-user.txt'), '', [Text.Encoding]::ASCII)
}

function Install-Zapret2Package {
    [CmdletBinding()]
    param()
    if (-not [Environment]::Is64BitOperatingSystem) { throw 'Встроенной версии zapret2 требуется 64-разрядная Windows.' }
    $destination = Get-Zapret2InstallPath
    $existing = [IO.Directory]::Exists($destination)
    if ($existing) {
        Assert-Zapret2Location $destination
        $missing = @(Get-Zapret2MissingItems $destination -CheckProtection -IncludeDefaults)
        if (-not $missing.Count) { return $destination }
    }
    $parent = [IO.Path]::GetDirectoryName($destination)
    Assert-Zapret2ProtectedItem ([IO.Path]::GetDirectoryName($parent))
    [void][IO.Directory]::CreateDirectory($parent)
    Assert-Zapret2ProtectedItem $parent

    $stage = Join-Path $parent ('.install-' + [guid]::NewGuid().ToString('N'))
    [void][IO.Directory]::CreateDirectory($stage)
    try {
        Assert-Zapret2ProtectedItem $stage
        $archive = Join-Path $stage 'windows.zip'
        if (-not (Save-ZapretBundledAsset -Product Zapret2 -Tag "v$script:version" -ExpectedSha256 $script:archiveHash -Destination $archive)) {
            throw 'Встроенный архив zapret2 не найден.'
        }
        $package = Join-Path $stage 'package'
        Expand-Zapret2Package -Archive $archive -Destination $package
        if ($existing) {
            # Reuse verified stock bytes and preserve user profiles and lists. Each file
            # moves into place atomically so an interrupted repair can be retried.
            foreach ($relative in $missing) {
                $source = Join-Path $package $relative
                $target = Join-Path $destination $relative
                if ([IO.Directory]::Exists($source)) {
                    [void][IO.Directory]::CreateDirectory($target)
                    Assert-Zapret2ProtectedItem $target
                } else {
                    try { [IO.File]::Move($source, $target) }
                    catch [IO.IOException] { if (-not [IO.File]::Exists($target)) { throw } }
                }
            }
        } else {
            try { [IO.Directory]::Move($package, $destination) }
            catch [IO.IOException] {
                if (-not [IO.Directory]::Exists($destination)) { throw }
            }
        }
        Assert-Zapret2Package $destination
        $destination
    } finally {
        $item = Get-Item -Force -LiteralPath $stage -ErrorAction SilentlyContinue
        if ($item -is [IO.DirectoryInfo] -and $item.Parent.FullName -ieq $parent -and
            $item.Name -match '\A\.install-[0-9a-f]{32}\z' -and -not ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            Remove-Item -LiteralPath $item.FullName -Force -Recurse -ErrorAction SilentlyContinue
        }
    }
}

Export-ModuleMember -Function Get-Zapret2WindowsFileHashes, Get-Zapret2InstallPath, Assert-Zapret2Package, Install-Zapret2Package
