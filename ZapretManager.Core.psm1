Set-StrictMode -Version 2.0
Import-Module (Join-Path $PSScriptRoot 'ZapretManager.Profiles.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'ZapretManager.Zapret2.psm1') -ErrorAction Stop

function Get-ZapretState {
    [CmdletBinding()]
    param()

    $registryPath = 'HKLM:\SYSTEM\CurrentControlSet\Services\zapret'
    $registry = Get-Item -LiteralPath $registryPath -ErrorAction SilentlyContinue
    $service = Get-Service -Name zapret -ErrorAction SilentlyContinue
    $status = if ($null -ne $service) { [string]$service.Status } elseif ($null -ne $registry) { 'Unknown' } else { 'Missing' }
    if ($null -ne $service) { $service.Dispose() }
    $command = $null
    $installPath = $null
    $version = $null
    $activeProfile = $null
    $profiles = @()
    $engine = 'Zapret1'
    $classic = $null
    $v2 = Get-Zapret2InstallPath
    $legacy = Get-Zapret2LegacyPath

    if ($null -ne $registry) {
        try {
            $command = [string]$registry.GetValue('ImagePath', '', [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
            $activeProfile = [string]$registry.GetValue('zapret-discord-youtube', '')
            $classic = [string]$registry.GetValue('ZapretManager.Zapret1.Path', '')
        } finally {
            $registry.Dispose()
        }
    }

    if ($command -match '^\s*(?:"(?<exe>[^"]+)"|(?<exe>.+?\.exe)(?=\s|$))') {
        $executable = [Environment]::ExpandEnvironmentVariables($Matches['exe'])
        if ($executable.StartsWith('\??\')) { $executable = $executable.Substring(4) }
        if ([IO.Path]::IsPathRooted($executable) -and [IO.Path]::GetFileName($executable) -in 'winws.exe', 'winws2.exe') {
            if ([IO.Path]::GetFileName($executable) -ieq 'winws2.exe') { $engine = 'Zapret2' }
            $directory = [IO.Path]::GetDirectoryName($executable)
            $candidate = if ([IO.Path]::GetFileName($directory) -ieq 'bin') { [IO.Path]::GetDirectoryName($directory) } else { $directory }
            if (($engine -eq 'Zapret1' -or $candidate -in @($v2, $legacy)) -and (Test-Path -LiteralPath $candidate -PathType Container)) {
                $installPath = $candidate
            }
        }
    }

    if ($engine -eq 'Zapret1' -and $installPath) { $classic = $installPath }
    if ($classic -and -not [IO.File]::Exists((Join-Path $classic 'bin\winws.exe'))) { $classic = $null }
    if (-not $classic) {
        $programFiles = [Environment]::GetFolderPath([Environment+SpecialFolder]::ProgramFiles)
        if ($programFiles) {
            $packages = @(Get-ChildItem -LiteralPath $programFiles -Directory -Filter 'zapret-discord-youtube-*' -ErrorAction SilentlyContinue |
                Where-Object {
                    $_.Name -match '^zapret-discord-youtube-1\.\d+\.\d+$' -and
                    -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) -and
                    (Test-Path -LiteralPath (Join-Path $_.FullName 'service.bat') -PathType Leaf) -and
                    (Test-Path -LiteralPath (Join-Path $_.FullName 'bin\winws.exe') -PathType Leaf)
                } | Sort-Object { [version]($_.Name -replace '^zapret-discord-youtube-', '') } -Descending)
            if ($packages.Count -gt 0) { $classic = $packages[0].FullName }
        }
    }

    $flowsealVersion = Get-Zapret2InstalledVersion
    if (-not $installPath -and $status -eq 'Missing') {
        if ($classic) { $installPath = $classic }
        elseif ($flowsealVersion) { $installPath = $v2; $engine = 'Zapret2' }
    }
    $classicVersion = $null
    if ($classic) {
        $versionLine = Get-Content -LiteralPath (Join-Path $classic 'service.bat') -TotalCount 40 -ErrorAction SilentlyContinue |
            Where-Object { $_ -match '(?i)^\s*@?set\s+"?LOCAL_VERSION\s*=' } | Select-Object -First 1
        if ($versionLine -match '(?i)LOCAL_VERSION\s*=\s*(1\.\d+\.\d+(?:\.\d+)?)(?=["\s]|$)') { $classicVersion = $Matches[1] }
    }
    if ($installPath -and $engine -eq 'Zapret2') {
        $version = if ($installPath -ieq $legacy) { '1.0.8' } else { $flowsealVersion }
    } elseif ($installPath) { $version = $classicVersion }
    if ($installPath) {
        $profiles = @(Get-ZapretProfileFiles $installPath |
            Sort-Object { [regex]::Replace($_.Name, '\d+', { $args[0].Value.PadLeft(8, '0') }) } |
            Select-Object -ExpandProperty Name)
    }

    if ($activeProfile) {
        if (-not $activeProfile.EndsWith('.bat', [StringComparison]::OrdinalIgnoreCase)) { $activeProfile += '.bat' }
        $matchingProfile = $profiles | Where-Object { $_ -ieq $activeProfile } | Select-Object -First 1
        if ($matchingProfile) { $activeProfile = $matchingProfile }
    }

    [pscustomobject]@{
        Engine = $engine
        LegacyZapret2Selected = $engine -eq 'Zapret2' -and $installPath -ieq $legacy
        Zapret1Version = $classicVersion
        Zapret1Path = $classic
        Zapret2Path = $(if ($flowsealVersion) { $v2 })
        Zapret2Version = $flowsealVersion
        InstallPath = $installPath
        Running = $status -eq 'Running'
        ActiveProfile = $activeProfile
        Version = $version
        Profiles = $profiles
        ServiceCommand = $command
        ServiceStatus = $status
    }
}

function Get-ZapretDataPath {
    [CmdletBinding()]
    param()

    $directory = [Environment]::GetFolderPath([Environment+SpecialFolder]::LocalApplicationData)
    if (-not $directory) { $directory = $env:LOCALAPPDATA }
    if (-not $directory) { throw 'LocalApplicationData is unavailable.' }
    Join-Path (Join-Path $directory 'ZapretManager') 'results.json'
}

function Get-Field {
    param($Value, [string]$Name)

    if ($Value -is [System.Collections.IDictionary]) { return $Value[$Name] }
    if ($null -eq $Value) { return }
    $property = $Value.PSObject.Properties[$Name]
    if ($null -ne $property) { $property.Value }
}

function Get-FileStamp {
    param([string]$Path)

    if (-not $Path) { return }
    $item = Get-Item -LiteralPath $Path -ErrorAction SilentlyContinue
    if ($null -ne $item -and -not $item.PSIsContainer) {
        '{0}|{1}|{2}' -f $item.Name, $item.Length, $item.LastWriteTimeUtc.Ticks
    }
}

function Get-ZapretReportEngine {
    param($Entry)

    $engine = Get-Field $Entry 'Engine'
    if (-not $engine) { return 'Zapret1' }
    if ($engine -notin 'Zapret1', 'Zapret2') { throw 'Некорректная версия движка в результатах.' }
    $engine
}

function Get-TestContext {
    param($State)

    if (-not $State.InstallPath) { return }
    $root = $State.InstallPath
    $paths = @(
        Join-Path ([Environment]::GetFolderPath([Environment+SpecialFolder]::System)) 'drivers\etc\hosts'
        Join-Path $root 'utils\game_filter.enabled'
    )
    $paths += @(Get-ChildItem -LiteralPath (Join-Path $root 'lists') -File -Filter '*.txt' -ErrorAction SilentlyContinue |
        Sort-Object BaseName, Name | Select-Object -ExpandProperty FullName)
    $paths += @(Get-ChildItem -LiteralPath (Join-Path $root 'bin') -File -Filter 'ACTIVE_*.bin' -ErrorAction SilentlyContinue |
        Sort-Object BaseName, Name | Select-Object -ExpandProperty FullName)
    $stamps = foreach ($path in $paths) { Get-FileStamp $path }
    (@($root, $State.Version) + @($stamps)) -join [Environment]::NewLine
}

function Get-ProfileIdentity {
    param($State, [string]$Profile, [string]$Context)

    if ($Profile -notin $State.Profiles) { return }
    $path = Join-Path $State.InstallPath $Profile
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $stream = [IO.File]::OpenRead($path)
        try {
            $hash = [BitConverter]::ToString($sha.ComputeHash($stream)).Replace('-', '')
        } finally {
            $stream.Dispose()
        }
        $bytes = [Text.Encoding]::UTF8.GetBytes($Context + [Environment]::NewLine + $hash)
        [BitConverter]::ToString($sha.ComputeHash($bytes)).Replace('-', '')
    } catch [IO.IOException], [UnauthorizedAccessException] {
        # A profile may be removed or moved while a stored report is being read.
        return
    } finally {
        $sha.Dispose()
    }
}

function Read-ReportEntries {
    param([string]$Path)

    if (-not [IO.File]::Exists($Path)) { return }
    try {
        $share = [IO.FileShare]::Read -bor [IO.FileShare]::Delete
        $stream = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, $share)
        $reader = [IO.StreamReader]::new($stream)
        try {
            $saved = ConvertFrom-Json -InputObject ($reader.ReadToEnd()) -ErrorAction Stop
        } finally {
            $reader.Dispose()
        }
    } catch {
        Write-Verbose "Could not read the stored Zapret report: $($_.Exception.Message)"
        return
    }
    if ((Get-Field $saved 'SchemaVersion') -eq 1) {
        Get-Field $saved 'Profiles'
    }
}

function Convert-ProbeRow {
    param($Row, [string]$Profile, [datetimeoffset]$Fallback)

    $probe = [string](Get-Field $Row 'Probe')
    $passed = $false
    if (-not $probe -or -not [bool]::TryParse([string](Get-Field $Row 'Success'), [ref]$passed)) { return }
    $code = 0
    $statusCode = if ([int]::TryParse([string](Get-Field $Row 'StatusCode'), [ref]$code)) { $code } else { $null }
    $checkedAt = $Fallback
    $value = Get-Field $Row 'CheckedAt'
    if ($value -is [datetimeoffset]) {
        $checkedAt = $value
    } elseif ($value -is [datetime]) {
        $checkedAt = [datetimeoffset]$value
    } else {
        $parsed = [datetimeoffset]::MinValue
        if ([datetimeoffset]::TryParse([string]$value, [Globalization.CultureInfo]::InvariantCulture,
                [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$parsed)) {
            $checkedAt = $parsed
        }
    }

    [pscustomobject]@{
        Profile = $Profile
        Probe = $probe
        Success = $passed
        StatusCode = $statusCode
        CheckedAt = $checkedAt.ToString('o')
        Error = Get-Field $Row 'Error'
        HostName = Get-Field $Row 'HostName'
        Address = Get-Field $Row 'Address'
        Port = Get-Field $Row 'Port'
        Stage = Get-Field $Row 'Stage'
        InterfaceIndex = Get-Field $Row 'InterfaceIndex'
        SourceAddress = Get-Field $Row 'SourceAddress'
        ElapsedMs = Get-Field $Row 'ElapsedMs'
        BodyBytes = Get-Field $Row 'BodyBytes'
    }
}

function Get-ZapretReport {
    [CmdletBinding()]
    param()

    $entries = @(Read-ReportEntries (Get-ZapretDataPath))
    if ($entries.Count -eq 0) { return }
    $state = Get-ZapretState
    if (-not $state.InstallPath) { return }
    $context = Get-TestContext $state
    foreach ($entry in $entries) {
        if ((Get-ZapretReportEngine $entry) -ne $state.Engine) { continue }
        $profile = [string](Get-Field $entry 'Name')
        $identity = Get-ProfileIdentity $state $profile $context
        if ($identity -and $identity -ceq (Get-Field $entry 'Identity')) {
            foreach ($row in @(Get-Field $entry 'Rows')) {
                Convert-ProbeRow $row $profile ([datetimeoffset]::MinValue)
            }
        }
    }
}

function New-ZapretReportEntry {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Profile,
        [Parameter(Mandatory)][object[]]$Rows
    )

    $state = Get-ZapretState
    $identity = Get-ProfileIdentity $state $Profile (Get-TestContext $state)
    if (-not $identity) { throw "No installed profile matches '$Profile'." }
    $checkedAt = [datetimeoffset]::UtcNow
    $normalized = @(foreach ($row in $Rows) { Convert-ProbeRow $row $Profile $checkedAt })
    if ($normalized.Count -ne $Rows.Count -or $normalized.Count -eq 0) { throw 'The Zapret report includes missing or invalid probe results.' }

    [pscustomobject]@{ Engine = $state.Engine; Name = $Profile; Identity = $identity; Rows = $normalized }
}

function Save-ZapretReportEntries {
    [CmdletBinding()]
    param([Parameter(Mandatory)][object[]]$Entries)

    $updates = @{}
    foreach ($entry in $Entries) {
        $name = [string](Get-Field $entry 'Name')
        $identity = [string](Get-Field $entry 'Identity')
        if (-not $name.EndsWith('.bat', [StringComparison]::OrdinalIgnoreCase) -or $name -cne [IO.Path]::GetFileName($name) -or
            $identity -cnotmatch '\A[A-F0-9]{64}\z') {
            throw 'The Zapret report includes an invalid profile identity.'
        }
        $rows = @(Get-Field $entry 'Rows')
        $normalized = @(foreach ($row in $rows) { Convert-ProbeRow $row $name ([datetimeoffset]::MinValue) })
        if ($normalized.Count -ne $rows.Count -or $normalized.Count -eq 0) {
            throw 'The Zapret report includes missing or invalid probe results.'
        }
        $engine = Get-ZapretReportEngine $entry
        $updates["$engine/$name"] = [pscustomobject]@{ Engine = $engine; Name = $name; Identity = $identity; Rows = $normalized }
    }

    $path = Get-ZapretDataPath
    $directory = Split-Path -Parent $path
    $null = [IO.Directory]::CreateDirectory($directory)
    $temp = Join-Path $directory ('results.' + [Guid]::NewGuid().ToString('N') + '.tmp')
    $mutex = [Threading.Mutex]::new($false, 'Local\ZapretManager.Results')
    $locked = $false
    try {
        try {
            $locked = $mutex.WaitOne([TimeSpan]::FromSeconds(10))
        } catch [Threading.AbandonedMutexException] {
            $locked = $true
        }
        if (-not $locked) { throw 'Another Zapret test is saving results. Try again shortly.' }

        $saved = @(Read-ReportEntries $path | Where-Object {
            -not $updates.ContainsKey(('{0}/{1}' -f (Get-ZapretReportEngine $_), (Get-Field $_ 'Name')))
        })
        $saved += @($updates.Values)
        $json = ConvertTo-Json -InputObject @{ SchemaVersion = 1; Profiles = $saved } -Depth 6
        [IO.File]::WriteAllText($temp, $json, [Text.UTF8Encoding]::new($false))
        if ([IO.File]::Exists($path)) {
            [IO.File]::Replace($temp, $path, [NullString]::Value)
        } else {
            [IO.File]::Move($temp, $path)
        }
    } finally {
        if ($locked) { $mutex.ReleaseMutex() }
        $mutex.Dispose()
        if ([IO.File]::Exists($temp)) { [IO.File]::Delete($temp) }
    }
}

function Save-ZapretReport {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Profile,
        [Parameter(Mandatory)][object[]]$Rows
    )

    Save-ZapretReportEntries -Entries @(New-ZapretReportEntry -Profile $Profile -Rows $Rows)
}

Export-ModuleMember -Function Get-ZapretState, Get-ZapretReport, Get-ZapretDataPath, New-ZapretReportEntry,
    Save-ZapretReport, Save-ZapretReportEntries
