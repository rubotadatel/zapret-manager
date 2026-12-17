[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateSet('Switch', 'TestActive', 'TestAll', 'Autotune', 'RepairMedia', 'Validate')]
    [string]$Action,

    [string]$Profile,
    [string]$ResultPath,
    [string]$ResultReaderSid,
    [string]$CandidateList,
    [ValidatePattern('\A(?:Video|Discord|Images|Voice)(?:,(?:Video|Discord|Images|Voice)){0,3}\z')]
    [string]$AutotuneTargets = 'Video,Voice',
    [switch]$BenchmarkAfterRepair
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'ZapretManager.Core.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'ZapretManager.Service.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'ZapretManager.WorkerFiles.psm1') -ErrorAction Stop
$probe = Join-Path $PSScriptRoot 'Measure-ZapretProfiles.ps1'
$current = Get-ZapretState

if ($Action -eq 'Validate') {
    foreach ($name in $current.Profiles) {
        $arguments = Read-ZapretProfileArguments $current.InstallPath $name
        [pscustomobject]@{ Profile = $name; ArgumentsLength = $arguments.Length }
    }
    return
}

$ResultPath = Initialize-ZapretWorkerResultPath -ResultPath $ResultPath -ReaderSid $ResultReaderSid
$isElevated = Test-ZapretWorkerElevated
$cancelPath = if ($Action -in 'TestActive', 'TestAll', 'Autotune') {
    Get-ZapretTestCancellationPath -ResultPath $ResultPath
}
$capturedReports = @{}

function Assert-TestNotCancelled {
    if ($cancelPath -and [IO.File]::Exists($cancelPath)) {
        throw [OperationCanceledException]::new('Тестирование остановлено.')
    }
}

function Write-ActionProgress {
    param([string]$Message)

    Set-Content -LiteralPath "$ResultPath.progress" -Encoding UTF8 -Value $Message
}

function Save-ActionReport {
    param([string]$Profile, [object[]]$Rows)

    if ($isElevated) {
        $capturedReports[$Profile] = New-ZapretReportEntry -Profile $Profile -Rows $Rows
    } else {
        Save-ZapretReport -Profile $Profile -Rows $Rows
    }
}

function Measure-OneProfile {
    param([string]$Name, $Plan)

    $result = @(& $probe -Plan $Plan)
    if (-not ($result | Where-Object { $_.Probe -eq 'Control' -and $_.Success })) {
        throw 'The direct HTTPS control failed. Check the physical network connection.'
    }
    Save-ActionReport -Profile $Name -Rows $result
    $result
}

function Measure-ProfileSet {
    param([string[]]$Names, $Plan)

    Assert-TestNotCancelled
    $controlPlan = [pscustomobject]@{
        InterfaceIndex = $Plan.InterfaceIndex; SourceAddress = $Plan.SourceAddress
        Targets = @($Plan.Targets | Where-Object Probe -eq 'Control')
        Unresolved = @($Plan.Unresolved | Where-Object Probe -eq 'Control')
    }
    $binary = Get-ZapretEngineBinaryPath $current.InstallPath
    Assert-ZapretTrustedWinws -Path $binary
    $addresses = @($Plan.Targets | ForEach-Object Address | Where-Object { $_ } | Sort-Object -Unique)
    if ($addresses.Count -eq 0) { throw 'No IPv4 addresses for the direct test.' }
    $condition = ($addresses | ForEach-Object { "remoteAddr == $_" }) -join ' or '
    $scope = "--wf-raw=""ip and tcp and !impostor and !loopback and ifIdx == $($Plan.InterfaceIndex) and remotePort == 443 and ($condition)"""
    $results = @{}
    $attempt = 0
    Assert-ZapretNoOtherEngine -AllowManaged
    Set-ZapretServiceRunning $false
    try {
        Assert-TestNotCancelled
        Assert-ZapretNoOtherEngine
        if (-not ((& $probe -Plan $controlPlan -CancellationPath $cancelPath) | Where-Object Success)) {
            throw 'The direct HTTPS control failed before the comparison.'
        }
        foreach ($name in $Names) {
            Assert-TestNotCancelled
            $attempt++
            Write-ActionProgress "Проверяю $attempt из $($Names.Count) · $name"
            $process = $null
            try {
                $arguments = Read-ZapretProfileArguments $current.InstallPath $name -ForProbe
                Assert-ZapretNoOtherEngine
                $process = Start-Process -FilePath $binary -ArgumentList "$scope $arguments" -PassThru -WindowStyle Hidden -WorkingDirectory (Split-Path -Parent $binary)
                if ($process.WaitForExit(650)) { throw "winws exit code $($process.ExitCode)." }
                $measurement = @(& $probe -Plan $Plan -CancellationPath $cancelPath)
                Assert-TestNotCancelled
                if ($process.HasExited) { throw "winws exit code $($process.ExitCode)." }
                Save-ActionReport -Profile $name -Rows $measurement
                $results[$name] = $measurement
            } catch {
                if ($_.Exception -is [OperationCanceledException] -and $cancelPath -and [IO.File]::Exists($cancelPath)) {
                    throw
                }
                Write-Warning "$name — $($_.Exception.Message)"
            } finally {
                if ($null -ne $process) {
                    try {
                        if (-not $process.HasExited) {
                            $process.Kill()
                            if (-not $process.WaitForExit(6000)) { throw 'Проверочный процесс Zapret не завершился за 6 с.' }
                        }
                    } finally { $process.Dispose() }
                }
            }
        }
    } finally {
        Set-ZapretServiceRunning $current.Running
    }
    $results
}

function Set-HostsFileBytes {
    param([string]$Path, [byte[]]$Bytes)

    $temporary = Join-Path (Split-Path -Parent $Path) ('.zapret-hosts-' + [guid]::NewGuid().ToString('N'))
    try {
        [IO.File]::WriteAllBytes($temporary, $Bytes)
        [IO.File]::Replace($temporary, $Path, [NullString]::Value)
    } finally {
        if ([IO.File]::Exists($temporary)) { [IO.File]::Delete($temporary) }
    }
}

function Repair-MediaAddresses {
    param($Plan, [string[]]$RequiredServices)

    $hosts = @('cdn.discordapp.com', 'media.discordapp.net', 'images-ext-1.discordapp.net', 'images-ext-2.discordapp.net')
    $verifiedCandidates = @('162.159.129.233', '162.159.133.233', '162.159.134.233', '162.159.135.233')
    $targets = @(
        foreach ($hostName in $hosts) {
            $endpoint = $Plan.Targets | Where-Object HostName -eq $hostName | Select-Object -First 1
            if ($null -eq $endpoint) { throw "No test endpoint for $hostName." }
            foreach ($address in $verifiedCandidates) {
                [pscustomobject]@{
                    Probe = $endpoint.Probe; HostName = $hostName; Address = $address
                    Path = $endpoint.Path; Status = $endpoint.Status; Image = $true
                }
            }
        }
    )
    $pinned = [pscustomobject]@{
        InterfaceIndex = $Plan.InterfaceIndex; SourceAddress = $Plan.SourceAddress
        Targets = $targets; Unresolved = @()
    }
    Write-ActionProgress 'Проверяю альтернативные адреса для картинок Discord'
    $trial = @(& $probe -Plan $pinned)
    $selected = @($verifiedCandidates | Where-Object {
        $address = $_
        @($trial | Where-Object { $_.Address -eq $address -and $_.Success }).Count -eq $hosts.Count
    } | Select-Object -First 2)
    if ($selected.Count -lt 2) {
        throw 'Fewer than two alternative addresses downloaded the test images on all four Discord hostnames.'
    }

    $system = [Environment]::GetFolderPath([Environment+SpecialFolder]::System)
    $path = Join-Path $system 'drivers\etc\hosts'
    if ([IO.File]::GetAttributes($path) -band [IO.FileAttributes]::ReparsePoint) {
        throw 'The hosts file must be a regular file in the Windows system folder.'
    }
    $original = [IO.File]::ReadAllBytes($path)
    $text = [Text.Encoding]::UTF8.GetString($original)
    if ($text.IndexOf([char]0) -ge 0) { throw 'The hosts file uses an unsupported encoding.' }
    foreach ($line in ($text -split '\r?\n')) {
        $entry = ($line -split '#', 2)[0].Trim()
        if ($entry -and @(($entry -split '\s+') | Where-Object { $_ -in $hosts }).Count -gt 0) {
            throw 'The hosts file already contains a mapping for Discord images.'
        }
    }

    $newLine = [string][char]13 + [char]10
    $block = @(
        '# BEGIN Zapret Manager Discord media'
        foreach ($hostName in $hosts) {
            foreach ($address in $selected) { "$address $hostName" }
        }
        '# END Zapret Manager Discord media'
        ''
    )
    [byte[]]$updated = $original + [Text.Encoding]::ASCII.GetBytes($newLine + ($block -join $newLine))
    $backup = Join-Path (Split-Path -Parent $ResultPath) 'hosts-backup.txt'
    $backupStream = [IO.File]::Open($backup, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
    try { $backupStream.Write($original, 0, $original.Length) } finally { $backupStream.Dispose() }
    $changed = $false
    try {
        Set-HostsFileBytes $path $updated
        $changed = $true
        Clear-DnsClientCache
        $newPlan = & $probe -ResolveOnly
        foreach ($hostName in $hosts) {
            $actual = @($newPlan.Targets | Where-Object HostName -eq $hostName | ForEach-Object Address)
            if ($actual.Count -ne $selected.Count -or @($actual | Where-Object { $_ -notin $selected }).Count -gt 0) {
                throw "Windows did not resolve $hostName to both verified addresses."
            }
        }
        $result = @(& $probe -Plan $newPlan)
        $images = @($result | Where-Object { $_.HostName -in $hosts })
        $success = @($result | Where-Object Success)
        if ($images.Count -ne $hosts.Count * $selected.Count -or @($images | Where-Object { -not $_.Success }).Count -gt 0 -or
            @($RequiredServices | Where-Object { $_ -notin @($success.Probe) }).Count -gt 0) {
            throw 'The applied address change did not reproduce all image downloads.'
        }
        Save-ActionReport -Profile $current.ActiveProfile -Rows $result
        [pscustomobject]@{ Plan = $newPlan; ImageCount = $images.Count; Backup = $backup }
    } catch {
        if ($changed) {
            Set-HostsFileBytes $path $original
            Clear-DnsClientCache
        }
        throw
    }
}

$mutex = [Threading.Mutex]::new($false, 'Local\ZapretManagerAction')
$locked = $false
$machineLock = $null
$outcome = $null
try {
    try { $locked = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $locked = $true }
    if (-not $locked) { throw 'Another zapret action is currently running.' }
    if ($isElevated) { $machineLock = Enter-ZapretMachineAction }
    $current = Get-ZapretState
    if (-not $current.InstallPath) {
        throw 'The zapret package was not found.'
    }
    if ($current.Engine -eq 'Zapret2' -and $Action -eq 'RepairMedia') {
        throw 'Эта операция доступна только для классического zapret.'
    }
    if ($Action -ne 'TestActive' -and -not $isElevated) {
        throw 'Administrator rights are required for this action.'
    }
    Assert-TestNotCancelled

    switch ($Action) {
        'Autotune' {
            $outcome = & (Join-Path $PSScriptRoot 'Invoke-ZapretAutotune.ps1') -ResultPath $ResultPath -CancellationPath $cancelPath -Targets ($AutotuneTargets.Split(','))
        }
        'Switch' {
            Write-ActionProgress 'Перезапускаю службу zapret'
            Switch-ZapretProfile $Profile $current
            $message = "Включён $Profile"
            $outcome = @{ Success = $true; Message = $message; Error = $null }
        }
        'TestActive' {
            if (-not $current.Running -or $current.ActiveProfile -notin $current.Profiles) {
                throw 'Start a known zapret profile to run this check.'
            }
            Write-ActionProgress 'Проверяю активный профиль через физический интерфейс'
            $plan = & $probe -ResolveOnly -CancellationPath $cancelPath
            $result = @(& $probe -Plan $plan -CancellationPath $cancelPath)
            Assert-TestNotCancelled
            $after = Get-ZapretState
            if ($after.ServiceCommand -cne $current.ServiceCommand -or -not $after.Running) {
                throw 'The active profile changed during the check.'
            }
            if (-not ($result | Where-Object { $_.Probe -eq 'Control' -and $_.Success })) {
                throw 'The direct HTTPS control failed. Check the physical network connection.'
            }
            Save-ActionReport -Profile $current.ActiveProfile -Rows $result
            $outcome = @{ Success = $true; Message = 'Результаты активного профиля обновлены'; Error = $null }
        }
        default {
            $names = @($current.Profiles)
            if ($Action -eq 'TestAll') {
                $selection = Read-ZapretWorkerRequestText -WorkerRoot $PSScriptRoot
                if ($null -ne $selection) {
                    if ($CandidateList -or [string]::IsNullOrWhiteSpace($selection)) {
                        throw 'Выберите хотя бы одну стратегию для проверки.'
                    }
                    $CandidateList = $selection
                }
            }
            if ($Action -eq 'RepairMedia' -and -not $CandidateList) {
                $CandidateList = @(
                    'general (LOCAL-ALT11-DISCORD-CDN).bat', 'general (ALT13).bat',
                    'general (ALT11).bat', $current.ActiveProfile,
                    'general (ALT12).bat', 'general (FAKE TLS AUTO ALT2).bat'
                ) -join '|'
            }
            if ($CandidateList) {
                $requested = @($CandidateList -split '\|' | Select-Object -Unique)
                if ($Action -eq 'TestAll' -and ($requested | Where-Object { $_ -notin $current.Profiles })) {
                    throw 'Список стратегий изменился. Обновите результаты и выберите стратегии заново.'
                }
                $names = @($requested | Where-Object { $_ -in $current.Profiles })
                if ($names.Count -eq 0) { throw 'No requested strategy is installed.' }
            }
            Write-ActionProgress 'Фиксирую адреса для прямой проверки'
            $plan = & $probe -ResolveOnly -CancellationPath $cancelPath
            $baseline = @()
            if ($Action -eq 'RepairMedia') {
                if (-not $current.Running) { throw 'The current profile is stopped.' }
                $baseline = @(Measure-OneProfile $current.ActiveProfile $plan)
            }
            $results = Measure-ProfileSet $names $plan
            if ($results.Count -eq 0) { throw 'No profile completed the direct comparison.' }
            $outcome = @{
                Success = $true; Error = $null
                Message = "Проверено профилей: $($results.Count) из $($names.Count)"
            }
            if ($Action -eq 'RepairMedia') {
                $essential = @('DiscordApi', 'DiscordGateway', 'YouTube', 'YouTubeThumbnail')
                $media = @('DiscordCdn', 'DiscordMedia', 'DiscordExternal')
                $mustKeep = @($baseline | Where-Object { $_.Success -and $_.Probe -in $essential } | ForEach-Object Probe | Sort-Object -Unique)
                $before = @($baseline | Where-Object { $_.Success -and $_.Probe -in $media }).Count
                $best = $null
                $score = $before
                foreach ($name in $names) {
                    if (-not $results.ContainsKey($name)) { continue }
                    $success = @($results[$name] | Where-Object Success)
                    if (-not ($success | Where-Object Probe -eq 'Control')) { continue }
                    if (@($mustKeep | Where-Object { $_ -notin $success.Probe }).Count -gt 0) { continue }
                    $candidateScore = @($success | Where-Object { $_.Probe -in $media }).Count
                    if ($candidateScore -gt $score) { $score = $candidateScore; $best = $name }
                }
                $mediaCount = @($baseline | Where-Object { $_.Probe -in $media }).Count
                if ($best -and $score -eq $mediaCount) {
                    Switch-ZapretProfile $best $current
                    try {
                        $verified = @(Measure-OneProfile $best $plan)
                        $verifiedSuccess = @($verified | Where-Object Success)
                        if (@($verifiedSuccess | Where-Object { $_.Probe -in $media }).Count -le $before -or
                            @($mustKeep | Where-Object { $_ -notin $verifiedSuccess.Probe }).Count -gt 0) {
                            throw 'The installed profile did not reproduce the improvement.'
                        }
                    } catch {
                        Set-ZapretServiceRunning $false
                        Set-ZapretServiceCommand $current.ServiceCommand
                        Set-ZapretServiceRunning $current.Running
                        Set-ZapretProfileLabel $current.ActiveProfile
                        throw
                    }
                    $outcome.Message = "Включён $best. Изображения Discord: $before → $score"
                    $outcome.Profile = $best
                    $outcome.ImageCount = $score
                } elseif ($before -lt $mediaCount) {
                    $repair = Repair-MediaAddresses $plan (@('Control') + $mustKeep)
                    $outcome.Message = "Discord: подтверждены все $($repair.ImageCount) загрузок изображений"
                    $outcome.Profile = $current.ActiveProfile
                    $outcome.ImageCount = $repair.ImageCount
                    $outcome.HostsBackup = $repair.Backup
                    $plan = $repair.Plan
                } else {
                    $outcome.Message = 'Проверка изображений Discord уже проходит на активном профиле'
                }
                if ($BenchmarkAfterRepair) {
                    $retest = Measure-ProfileSet @($current.Profiles) $plan
                    $outcome.TestedProfiles = $retest.Count
                    $active = Get-ZapretState
                    Write-ActionProgress 'Перепроверяю активный профиль после сравнения'
                    $freshPlan = & $probe -ResolveOnly
                    $null = Measure-OneProfile $active.ActiveProfile $freshPlan
                }
            }
        }
    }
} catch {
    if ($_.Exception -is [OperationCanceledException] -and $cancelPath -and [IO.File]::Exists($cancelPath)) {
        $outcome = @{ Success = $true; Cancelled = $true; Message = 'Тестирование остановлено.'; Error = $null }
    } else {
        $outcome = @{ Success = $false; Message = $null; Error = $_.Exception.GetBaseException().Message }
    }
} finally {
    if ($machineLock) { $machineLock.ReleaseMutex(); $machineLock.Dispose() }
    if ($locked) { $mutex.ReleaseMutex() }
    $mutex.Dispose()
    if ($capturedReports.Count -gt 0) { $outcome.Reports = @($capturedReports.Values) }
    $outcome | ConvertTo-Json -Depth 7 -Compress | Set-Content -LiteralPath $ResultPath -Encoding UTF8
}
if (-not $outcome.Success) { exit 1 }
