[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$ResultPath,
    [Parameter(Mandatory)][string]$CancellationPath,
    [ValidateSet('Video','Discord','Images','Voice')]
    [ValidateCount(1,4)][string[]]$Targets = @('Video','Voice')
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function New-AutotuneCheck {
    param([string]$Detail = 'Ещё не проверено.')
    [pscustomobject]@{ Status = 'Unknown'; Detail = $Detail; HeardPeer = 'Unknown'; PeerHeard = 'Unknown' }
}

function New-AutotuneCandidate {
    param([string]$Name)
    [pscustomobject]@{
        Profile = $Name; Control = 'Unknown'; Https = @(); Video = New-AutotuneCheck
        Voice = New-AutotuneCheck; VideoAttempted = $false; VoiceAttempted = $false
        Discord = New-AutotuneCheck; Images = New-AutotuneCheck
        Detail = ''; VideoScore = 0; DiscordScore = 0
    }
}

function Write-AutotuneProgress {
    param([string]$Text)
    Set-Content -LiteralPath "$ResultPath.progress" -Encoding UTF8 -Value $Text
}

function Get-AutotunePlan {
    & (Join-Path $PSScriptRoot 'Measure-ZapretProfiles.ps1') -ResolveOnly -AutotuneTargets $Targets -CancellationPath $CancellationPath
}

function Assert-AutotuneNetwork {
    $managed = Get-ZapretManagedVpnState
    $other = Get-ZapretVpnState -ExcludeInterfaceName $managed.InterfaceName
    if ($managed.Running -or $other.Connected) { throw 'Отключите VPN для проверки прямого подключения.' }
}

function Get-AutotuneVerificationPlan {
    Assert-AutotuneNetwork
    $fresh = Get-AutotunePlan
    if ($fresh.InterfaceIndex -ne $plan.InterfaceIndex -or $fresh.SourceAddress -ne $plan.SourceAddress) {
        throw 'Во время автоподбора изменилось подключение. Запустите проверку на выбранной сети заново.'
    }
    $fresh
}

function Get-AutotuneMeasurements {
    param($Plan)
    Assert-ZmAutotuneActive -CancellationPath $CancellationPath
    & (Join-Path $PSScriptRoot 'Measure-ZapretProfiles.ps1') -Plan $Plan -CancellationPath $CancellationPath
    Assert-ZmAutotuneActive -CancellationPath $CancellationPath
}

function Set-AutotuneMeasurements {
    param($Candidate, [object[]]$Rows, [string[]]$RequiredControls)
    $passed = @($Rows | Where-Object Success)
    $controls = @($passed | Where-Object Probe -eq 'Control' | ForEach-Object HostName)
    $lost = @($RequiredControls | Where-Object { $_ -notin $controls })
    $Candidate.Control = if ($controls.Count -gt 0 -and $lost.Count -eq 0) { 'Pass' } else { 'Fail' }
    $Candidate.Https = @($passed | ForEach-Object Probe | Sort-Object -Unique)
    $Candidate.VideoScore = @($Candidate.Https | Where-Object { $_ -in 'YouTube','YouTubeThumbnail' }).Count
    $Candidate.DiscordScore = @($Candidate.Https | Where-Object { $_ -like 'Discord*' }).Count
    foreach ($goal in $webGoals) {
        $probes = $webProbes[$goal]
        $results = @($Rows | Where-Object { $_.Probe -in $probes })
        $missing = @($probes | Where-Object { $_ -notin $Candidate.Https })
        $failed = @($results | Where-Object { -not $_.Success })
        $Candidate.$goal.Status = if ($missing.Count -or $failed.Count) { 'Fail' } else { 'Pass' }
        $Candidate.$goal.Detail = "$($labels[$goal]) — успешно $($results.Count - $failed.Count) из $($results.Count)."
    }
}

function Test-AutotuneWebGoals {
    param($Candidate)
    foreach ($goal in $webGoals) {
        if ($Candidate.$goal.Status -ne 'Pass') { return $false }
    }
    $true
}

function Get-AutotuneFinalists {
    param([object[]]$Candidates)
    $eligible = @($Candidates | Where-Object Control -eq 'Pass')
    $voiceOrder = @(@{Expression = 'DiscordScore'; Descending = $true}, @{Expression = 'VideoScore'; Descending = $true}, 'Profile')
    $videoOrder = @(
        @{Expression = { Get-AutotuneVideoMetric $_ 'BufferingMs' }}
        @{Expression = { Get-AutotuneVideoMetric $_ 'StartupMs' }}
        @{Expression = 'DiscordScore'; Descending = $true}
        'Profile'
    )
    $ranked = @($eligible | Where-Object { $_.Video.Status -eq 'Pass' -and (Test-AutotuneWebGoals $_) } | Sort-Object -Property $videoOrder)
    if ('Voice' -notin $Targets) { return $ranked }
    $video = @($ranked | Select-Object -First 3)
    $names = @($video | ForEach-Object Profile)
    $video
    $others = @($eligible | Where-Object { $_.Profile -notin $names } | Sort-Object -Property $voiceOrder)
    $donors = [Collections.Generic.List[string]]::new()
    if ($video.Count) {
        # A late profile can contain the only distinct, composable voice rule.
        $seen = [Collections.Generic.HashSet[string]]::new()
        foreach ($candidate in @($video | Select-Object -Skip 1) + $others) {
            Assert-ZmAutotuneActive -CancellationPath $CancellationPath
            $combo = New-ZapretComposedProfile -InstallPath $snapshot.InstallPath -VideoProfile $video[0].Profile -VoiceProfile $candidate.Profile
            if ($combo.Supported -and $seen.Add($combo.ProfileName) -and $candidate.Profile -notin $names) {
                $donors.Add($candidate.Profile)
                $candidate
                if ($donors.Count -ge 2) { break }
            }
        }
    }
    if ($donors.Count -lt 2) {
        $others | Where-Object { $_.Profile -notin $donors } | Select-Object -First (2 - $donors.Count)
    }
}

function Get-AutotuneVideoMetric {
    param($Candidate, [string]$Name)
    $metric = $Candidate.Video.PSObject.Properties[$Name]
    if ($metric -and $null -ne $metric.Value) { return [double]$metric.Value }
    [double]::MaxValue
}

function Invoke-AutotuneApplicationChecks {
    param($Candidate, [string]$Label, [ValidateSet('Both','Video','Voice')][string]$Kind = 'Both', [switch]$Direct)
    if ('Video' -in $Targets -and $Kind -ne 'Voice') {
        Write-AutotuneProgress "Проверяю воспроизведение YouTube · $Label"
        $Candidate.VideoAttempted = $true
        $Candidate.Video = Request-ZmAutotuneCheck -Kind Video -Profile $Label -ResultPath $ResultPath -CancellationPath $CancellationPath
        Assert-ZmAutotuneActive -CancellationPath $CancellationPath
        if ($Kind -eq 'Video' -or ($Direct -and $Candidate.Video.Status -ne 'Pass')) { return }
    }
    if ('Voice' -notin $Targets -or $Kind -eq 'Video') { return }
    if (($Direct -or 'Video' -notin $Targets) -and -not (Test-AutotuneWebGoals $Candidate)) { return }
    Write-AutotuneProgress "Проверяю голос Discord в обе стороны · $Label"
    $Candidate.VoiceAttempted = $true
    $Candidate.Voice = Request-ZmAutotuneCheck -Kind Voice -Profile $Label -ResultPath $ResultPath -CancellationPath $CancellationPath
    Assert-ZmAutotuneActive -CancellationPath $CancellationPath
}

function Test-AutotuneVoice {
    param($Candidate)
    $Candidate.Voice.Status -eq 'Pass' -and $Candidate.Voice.HeardPeer -eq 'Pass' -and $Candidate.Voice.PeerHeard -eq 'Pass'
}

function Test-AutotuneGoal {
    param($Candidate, [string]$Goal)
    if ($Goal -eq 'Voice') { return (Test-AutotuneVoice $Candidate) }
    $Candidate.$Goal.Status -eq 'Pass'
}

function Test-AutotuneComplete {
    param($Candidate)
    if ($Candidate.Control -ne 'Pass') { return $false }
    foreach ($goal in $Targets) {
        if (-not (Test-AutotuneGoal $Candidate $goal)) { return $false }
    }
    $true
}

function Invoke-AutotuneTrial {
    param($Candidate, [ValidateSet('Both','Video','Voice')][string]$Kind)
    Assert-ZmAutotuneActive -CancellationPath $CancellationPath
    Assert-AutotuneNetwork
    Assert-ZapretNoOtherEngine
    $process = $null
    try {
        $arguments = Read-ZapretProfileArguments $snapshot.InstallPath $Candidate.Profile
        # Use the installed profile's complete capture filters, including its UDP filters.
        $process = Start-Process -FilePath $binary -ArgumentList $arguments -WorkingDirectory (Split-Path -Parent $binary) -PassThru -WindowStyle Hidden
        if ($process.WaitForExit(650)) { throw "$([IO.Path]::GetFileName($binary)) завершился с кодом $($process.ExitCode)." }
        Set-AutotuneMeasurements $Candidate @(Get-AutotuneMeasurements $plan) $requiredControls
        if ($Candidate.Control -eq 'Pass') {
            Invoke-AutotuneApplicationChecks $Candidate $Candidate.Profile -Kind $Kind
        }
        if ($process.HasExited) { throw "$([IO.Path]::GetFileName($binary)) завершился с кодом $($process.ExitCode)." }
    } catch [OperationCanceledException] { throw }
    catch {
        Assert-ZmAutotuneActive -CancellationPath $CancellationPath
        $Candidate.Detail = $_.Exception.GetBaseException().Message
        $Candidate.Control = 'Unknown'
        foreach ($goal in $Targets) { $Candidate.$goal = New-AutotuneCheck $Candidate.Detail }
    } finally {
        if ($null -ne $process) {
            try {
                if (-not $process.HasExited) {
                    $process.Kill()
                    if (-not $process.WaitForExit(6000)) { throw 'Проверочный процесс Zapret не завершился за 6 с. Подбор прерван.' }
                }
            } finally { $process.Dispose() }
        }
    }
}

function Get-AutotuneLabel {
    if ($snapshot.ServiceStatus -eq 'Missing') { return }
    $key = Get-Item -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Services\zapret'
    try { $key.GetValue('zapret-discord-youtube', $null) } finally { $key.Dispose() }
}

function Restore-AutotuneService {
    param([bool]$Running)
    $state = Get-ZapretState
    if ($snapshot.ServiceStatus -eq 'Missing') {
        if ($state.ServiceStatus -ne 'Missing') { Unregister-ZapretService }
        return
    }
    if ($state.ServiceCommand -cne $snapshot.ServiceCommand) {
        Set-ZapretServiceRunning $false
        Set-ZapretServiceCommand $snapshot.ServiceCommand
    }
    $registryPath = 'HKLM:\SYSTEM\CurrentControlSet\Services\zapret'
    if ((Get-AutotuneLabel) -cne $originalLabel) {
        if ($null -eq $originalLabel) { Remove-ItemProperty -LiteralPath $registryPath -Name 'zapret-discord-youtube' }
        else { Set-ItemProperty -LiteralPath $registryPath -Name 'zapret-discord-youtube' -Value $originalLabel }
    }
    Set-ZapretServiceRunning $Running
}

function Confirm-AutotuneProfile {
    param([string]$Name)
    Assert-ZmAutotuneActive -CancellationPath $CancellationPath
    $verification = New-AutotuneCandidate $Name
    $result.Final = $verification
    $expectedCommand = Get-ZapretServiceCommandLine $snapshot.InstallPath $Name
    Switch-ZapretProfile $Name (Get-ZapretState)
    Write-AutotuneProgress "Перепроверяю включённую службу · $Name"
    $freshPlan = Get-AutotuneVerificationPlan
    Set-AutotuneMeasurements $verification @(Get-AutotuneMeasurements $freshPlan) $requiredControls
    if ($verification.Control -eq 'Pass') {
        Invoke-AutotuneApplicationChecks $verification "Повторная проверка · $Name"
    }
    Assert-ZmAutotuneActive -CancellationPath $CancellationPath
    Assert-AutotuneNetwork
    $active = Get-ZapretState
    if (-not $active.Running -or $active.ServiceCommand -cne $expectedCommand -or $active.ActiveProfile -ine $Name) {
        throw 'Во время итоговой проверки состояние службы изменилось.'
    }
    Assert-ZmAutotuneActive -CancellationPath $CancellationPath
    if (Test-AutotuneComplete $verification) {
        $result.Status = 'Applied'
        $result.Profile = $Name
        $result.Message = "Включён $Name. Повторная проверка пройдена ($selection)."
        return $true
    }
    Restore-AutotuneService $false
    return $false
}

function Get-AutotuneGeneratedFile {
    param($Composition)
    $name = $Composition.ProfileName
    $path = Join-Path $snapshot.InstallPath $name
    if (Test-Path -LiteralPath $path) {
        $file = Get-Item -LiteralPath $path -Force
        if ($file -is [IO.FileInfo] -and $file.Length -le 1MB -and -not ($file.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            # Only reuse a file containing the exact previously generated configuration.
            if ([IO.File]::ReadAllText($file.FullName) -ceq $Composition.Text) { return $name }
        }
        $name = [IO.Path]::GetFileNameWithoutExtension($name) + '-' + [guid]::NewGuid().ToString('N').Substring(0,8) + '.bat'
    }
    Import-ZapretStrategyText -Name $name -Text $Composition.Text
    $created.Add((Join-Path $snapshot.InstallPath $name))
    $name
}

function Invoke-ZmAutotune {
    $labels = @{ Video = 'видео YouTube'; Discord = 'подключение к Discord'; Images = 'изображения Discord'; Voice = 'двусторонний голос Discord' }
    $selection = ($Targets | ForEach-Object { $labels[$_] }) -join ', '
    $webProbes = @{ Discord = @('DiscordApi','DiscordGateway'); Images = @('DiscordCdn','DiscordMedia','DiscordExternal') }
    $webGoals = @($Targets | Where-Object { $webProbes.ContainsKey($_) })
    $result = @{
        Targets = $Targets
        Success = $true; Cancelled = $false; Error = $null; Status = 'Inconclusive'
        Message = ''; Profile = $null; Baseline = New-AutotuneCandidate 'Без zapret'
        Candidates = @(); Final = $null; Compositions = @()
    }
    $snapshot = Get-ZapretState
    $restore = $false
    $created = [Collections.Generic.List[string]]::new()
    try {
        $zapret2 = $snapshot.Engine -eq 'Zapret2'
        if (-not $snapshot.InstallPath -or (-not $zapret2 -and -not $snapshot.Profiles.Count)) { throw 'Не найдены установленные профили zapret.' }
        if ($snapshot.ServiceStatus -notin 'Missing','Running','Stopped') { throw 'Дождитесь устойчивого состояния службы zapret.' }
        $binary = Get-ZapretEngineBinaryPath $snapshot.InstallPath
        Assert-ZapretTrustedWinws -Path $binary
        if ($snapshot.ServiceStatus -ne 'Missing') {
            # Refuse to interrupt a service whose exact previous command cannot be restored.
            Assert-ZapretTrustedServiceCommand $snapshot.ServiceCommand
        }
        $originalLabel = Get-AutotuneLabel
        Assert-ZmAutotuneActive -CancellationPath $CancellationPath
        Assert-AutotuneNetwork
        Assert-ZapretNoOtherEngine -AllowManaged
        Set-ZapretServiceRunning $false
        $restore = $true
        Assert-ZapretNoOtherEngine

        Write-AutotuneProgress 'Проверяю исходное соединение без zapret'
        $plan = Get-AutotunePlan
        $direct = @(Get-AutotuneMeasurements $plan)
        $requiredControls = @($direct | Where-Object { $_.Success -and $_.Probe -eq 'Control' } | ForEach-Object HostName | Select-Object -Unique)
        Set-AutotuneMeasurements $result.Baseline $direct $requiredControls
        if ($result.Baseline.Control -ne 'Pass') {
            $result.Message = 'Контрольные HTTPS-сайты недоступны на исходном подключении. Автоподбор не смог оценить профили.'
            return $result
        }
        Invoke-AutotuneApplicationChecks $result.Baseline 'Без zapret' -Direct
        if (Test-AutotuneComplete $result.Baseline) {
            $second = New-AutotuneCandidate 'Без zapret'
            $result.Final = $second
            Set-AutotuneMeasurements $second @(Get-AutotuneMeasurements (Get-AutotuneVerificationPlan)) $requiredControls
            if ($second.Control -eq 'Pass') { Invoke-AutotuneApplicationChecks $second 'Без zapret · повторная проверка' -Direct }
            Assert-AutotuneNetwork
            Assert-ZmAutotuneActive -CancellationPath $CancellationPath
            if (Test-AutotuneComplete $second) {
                $result.Status = 'Direct'
                $result.Message = "Выбранные проверки прошли дважды без Zapret ($selection). Исходное состояние службы восстановлено."
                return $result
            }
        }

        $names = @($snapshot.Profiles)
        if ($zapret2) {
            Write-AutotuneProgress 'Готовлю варианты стратегий Zapret 2'
            foreach ($seed in (Get-Zapret2AutotuneSeeds -InstallPath $snapshot.InstallPath -Targets $Targets)) {
                Assert-ZmAutotuneActive -CancellationPath $CancellationPath
                if ($seed.Supported) {
                    $name = Get-AutotuneGeneratedFile $seed
                    if ($name -notin $names) { $names += $name }
                }
            }
            if (-not $names.Count) { throw 'Не удалось подготовить ни одной совместимой стратегии Zapret 2.' }
        }
        $result.Candidates = @(foreach ($name in $names) { New-AutotuneCandidate $name })
        $index = 0
        foreach ($candidate in $result.Candidates) {
            Assert-ZmAutotuneActive -CancellationPath $CancellationPath
            $index++
            Write-AutotuneProgress "Проверяю HTTPS, $index из $($result.Candidates.Count) · $($candidate.Profile)"
            if ('Video' -in $Targets) {
                Invoke-AutotuneTrial $candidate -Kind Video
            } else {
                Invoke-AutotuneTrial $candidate -Kind Both
                if ((Test-AutotuneComplete $candidate) -and (Confirm-AutotuneProfile $candidate.Profile)) { return $result }
            }
        }
        $finalists = @(if ('Video' -in $Targets) { Get-AutotuneFinalists $result.Candidates })
        foreach ($candidate in $finalists) {
            if ('Voice' -in $Targets) { Invoke-AutotuneTrial $candidate -Kind Voice }
            if ((Test-AutotuneComplete $candidate) -and (Confirm-AutotuneProfile $candidate.Profile)) { return $result }
        }
        $video = @($result.Candidates | Where-Object { $_.Video.Status -eq 'Pass' -and $_.Control -eq 'Pass' -and (Test-AutotuneWebGoals $_) } |
            Sort-Object @{Expression = { Get-AutotuneVideoMetric $_ 'BufferingMs' }}, @{Expression = { Get-AutotuneVideoMetric $_ 'StartupMs' }}, Profile)
        $voice = @($finalists | Where-Object { (Test-AutotuneVoice $_) -and $_.Control -eq 'Pass' })
        $testedCombinations = 0
        $seenCombinations = [Collections.Generic.HashSet[string]]::new()
        foreach ($source in $video) {
            foreach ($donor in $voice) {
                if ($source.Profile -eq $donor.Profile -or $testedCombinations -ge 2) { continue }
                Assert-ZmAutotuneActive -CancellationPath $CancellationPath
                $combo = New-ZapretComposedProfile -InstallPath $snapshot.InstallPath -VideoProfile $source.Profile -VoiceProfile $donor.Profile
                $pair = [pscustomobject]@{ VideoProfile = $source.Profile; VoiceProfile = $donor.Profile; Supported = $combo.Supported; Detail = $combo.Reason; Profile = $null; Trial = $null }
                $result.Compositions += $pair
                if (-not $combo.Supported) { continue }
                if (-not $seenCombinations.Add($combo.ProfileName)) { $pair.Detail = 'Такая комбинация уже проверена.'; continue }
                $name = Get-AutotuneGeneratedFile $combo
                $pair.Profile = $name
                $alreadyTested = $result.Candidates | Where-Object Profile -eq $name | Select-Object -First 1
                if ($alreadyTested) {
                    $pair.Trial = $alreadyTested
                    if ($alreadyTested.Control -ne 'Pass' -or $alreadyTested.Video.Status -ne 'Pass' -or $alreadyTested.VoiceAttempted) {
                        $pair.Detail = 'Та же конфигурация уже проверена среди установленных профилей.'
                        continue
                    }
                    $testedCombinations++
                    Invoke-AutotuneTrial $pair.Trial -Kind Voice
                } else {
                    $testedCombinations++
                    $pair.Trial = New-AutotuneCandidate $name
                    Invoke-AutotuneTrial $pair.Trial -Kind Both
                }
                if ((Test-AutotuneComplete $pair.Trial) -and (Confirm-AutotuneProfile $name)) { return $result }
                $pair.Detail = 'Комбинация не прошла итоговую проверку.'
            }
        }
        $checked = @($result.Baseline) + $result.Candidates
        $partial = $false
        $details = foreach ($goal in $Targets) {
            $passed = $checked | Where-Object {
                $_.Control -eq 'Pass' -and (Test-AutotuneGoal $_ $goal)
            } | Select-Object -First 1
            if ($passed) { $partial = $true; "$($labels[$goal]) — $($passed.Profile)" }
            else { "$($labels[$goal]) — не подтверждено" }
        }
        $result.Status = if ($partial) { 'Partial' } else { 'Inconclusive' }
        $result.Message = "Ни один профиль не прошёл все проверки дважды ($($details -join ', ')). Исходное состояние службы восстановлено."
    } catch [OperationCanceledException] {
        $result.Status = 'Cancelled'; $result.Cancelled = $true; $result.Message = 'Автоподбор остановлен.'
    } catch {
        $result.Status = 'Failed'; $result.Success = $false; $result.Error = $_.Exception.GetBaseException().Message
    } finally {
        try {
            if ($restore -and $result.Status -ne 'Applied') { Restore-AutotuneService $snapshot.Running }
            foreach ($path in $created) {
                if ($result.Status -ne 'Applied' -or [IO.Path]::GetFileName($path) -ine $result.Profile) { [IO.File]::Delete($path) }
            }
        } catch {
            $result.Success = $false; $result.Cancelled = $false; $result.Status = 'Failed'
            $result.Message = ''; $result.Error = "Не удалось завершить восстановление: $($_.Exception.GetBaseException().Message)"
        }
    }
    $result
}

if ($MyInvocation.InvocationName -ne '.') {
    foreach ($module in 'Core','Service','FileManagement','Network','VpnEngine','ProfileComposition','AutotuneBridge') {
        Import-Module (Join-Path $PSScriptRoot "ZapretManager.$module.psm1") -ErrorAction Stop
    }
    Invoke-ZmAutotune
}
