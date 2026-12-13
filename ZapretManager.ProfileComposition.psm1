Set-StrictMode -Version 2.0
Import-Module (Join-Path $PSScriptRoot 'ZapretManager.Profiles.psm1') -Scope Local -ErrorAction Stop

function Get-CompositionCommand {
    param([string]$InstallPath, [string]$Profile, [string]$Executable)

    # Use the same input restrictions, variable expansion and file validation as installation.
    try { $null = Read-ZapretProfileArguments -InstallPath $InstallPath -Profile $Profile -ErrorAction Stop }
    catch { throw "Профиль «$Profile» не прошёл проверку. $($_.Exception.Message)" }
    $file = Get-Item -LiteralPath (Join-Path $InstallPath $Profile) -Force -ErrorAction Stop
    if ($file.Length -gt 1MB -or ($file.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw 'Исходный профиль должен быть обычным файлом размером не более 1 МБ.'
    }
    try { $source = [IO.File]::ReadAllText($file.FullName, [Text.UTF8Encoding]::new($false, $true)) }
    catch [Text.DecoderFallbackException] { $source = [IO.File]::ReadAllText($file.FullName, [Text.Encoding]::GetEncoding(1251)) }
    $portable = ConvertTo-ZapretImportedProfile -InstallPath $InstallPath -Profile $Profile -Text $source -ErrorAction Stop
    $line = ($portable -split '\r?\n')[1]
    if (-not $line.StartsWith("$Executable ", [StringComparison]::Ordinal)) { throw 'Исходные профили должны относиться к выбранному движку.' }
    $line.Substring($Executable.Length + 1)
}

function Get-CompositionPortRanges {
    param([string]$Ports, [switch]$GlobalFilter)

    foreach ($port in $Ports.Split(',')) {
        # A configurable game port cannot establish guaranteed capture coverage.
        if ($GlobalFilter -and $port -match '^%GameFilter(?:UDP)?%$') { continue }
        if ($port -notmatch '^([0-9]{1,5})(?:-([0-9]{1,5}))?$') { throw 'Не удалось однозначно определить диапазоны UDP-портов.' }
        $low = [int]$Matches[1]
        $high = if ($Matches[2]) { [int]$Matches[2] } else { $low }
        if ($low -lt 1 -or $high -gt 65535 -or $high -lt $low) { throw 'В профиле указан недопустимый диапазон UDP-портов.' }
        [pscustomobject]@{ Low = $low; High = $high }
    }
}

function Get-CompositionLayout {
    param([string]$Command)

    $tokens = [regex]::Matches($Command, '(?:"[^"]*"|[^"\s])+')
    $globalFilters = [ordered]@{}
    $blocks = [Collections.Generic.List[object]]::new()
    $block = [Collections.Generic.List[string]]::new()
    foreach ($token in $tokens) {
        $value = $token.Value
        if ($value -cmatch '^--wf-(tcp|udp)=([^"\s]+)$') {
            $transport = $Matches[1]
            if ($block.Count -or $blocks.Count -or $globalFilters.Contains($transport)) {
                throw 'Общие фильтры захвата должны предшествовать правилам и задаваться по одному для каждого транспорта.'
            }
            $globalFilters[$transport] = $Matches[2]
        } elseif ($value -ceq '--new') {
            if (-not $block.Count) { throw 'В исходном файле есть пустое правило. Определить его область действия невозможно.' }
            $blocks.Add($block.ToArray())
            $block = [Collections.Generic.List[string]]::new()
        } elseif ($value -cmatch '^--(?:filter-(?:tcp|udp|l3|l7)|hostlist(?:-[a-z-]+)?|ipset(?:-[a-z-]+)?|dpi-desync(?:-[a-z0-9-]+)?|ip-id|dup(?:-[a-z0-9-]+)?|orig-[a-z0-9-]+)(?:=.+)?$') {
            $block.Add($value)
        } else {
            throw 'В правилах найден неизвестный или общий параметр. Выделить независимый голосовой блок невозможно.'
        }
    }
    if (-not $globalFilters.Contains('udp') -or -not $block.Count) { throw 'В конфигурации отсутствует общий UDP-фильтр или последнее правило.' }
    $blocks.Add($block.ToArray())
    $capture = @(Get-CompositionPortRanges $globalFilters['udp'] -GlobalFilter)
    $voiceIndex = -1
    for ($i = 0; $i -lt $blocks.Count; $i++) {
        $items = $blocks[$i]
        $l7 = @($items | Where-Object { $_ -clike '--filter-l7=*' })
        if (-not ($l7 -match '(?:=|,)(?:discord|stun)(?:,|$)')) { continue }
        $selectors = @($items | Where-Object { $_ -cnotmatch '^--dpi-desync(?:=|-)' })
        $ports = @($selectors | Where-Object { $_ -ceq '--filter-udp=19294-19344,50000-50100' })
        if ($voiceIndex -ne -1 -or $selectors.Count -ne 2 -or $ports.Count -ne 1 -or
            $l7.Count -ne 1 -or $l7[0] -cnotin '--filter-l7=discord,stun','--filter-l7=stun,discord' -or
            -not ($items -cmatch '^--dpi-desync=')) {
            throw 'Правило Discord/STUN неоднозначно или охватывает дополнительный трафик.'
        }
        $voiceIndex = $i
    }
    if ($voiceIndex -lt 0) { throw 'Отдельное UDP-правило для Discord/STUN не найдено.' }
    $voiceRanges = @(Get-CompositionPortRanges '19294-19344,50000-50100')
    foreach ($voice in $voiceRanges) {
        if (-not ($capture | Where-Object { $_.Low -le $voice.Low -and $_.High -ge $voice.High })) {
            throw 'Общий фильтр WinDivert не охватывает все порты голосового правила.'
        }
    }
    for ($i = 0; $i -lt $voiceIndex; $i++) {
        $items = $blocks[$i]
        $udp = @($items | Where-Object { $_ -clike '--filter-udp=*' })
        if (-not $udp.Count -and ($items -cmatch '^--filter-tcp=')) { continue }
        if ($udp.Count -ne 1) { throw 'Предшествующее правило может перехватывать голосовой трафик.' }
        foreach ($range in (Get-CompositionPortRanges $udp[0].Substring('--filter-udp='.Length))) {
            if ($voiceRanges | Where-Object { $_.Low -le $range.High -and $_.High -ge $range.Low }) {
                throw 'Диапазон портов предшествующего UDP-правила пересекается с голосовым правилом.'
            }
        }
    }
    [pscustomobject]@{ Globals = $globalFilters; Blocks = $blocks; VoiceIndex = $voiceIndex }
}

function Get-Zapret2CompositionLayout {
    param([string]$Command)

    $globals = [ordered]@{}
    $blocks = [Collections.Generic.List[object]]::new()
    $block = [Collections.Generic.List[string]]::new()
    foreach ($token in [regex]::Matches($Command, '(?:"[^"]*"|[^"\s])+')) {
        $arg = $token.Value
        # The importer verifies and supplies both stock libraries on every launch.
        if ($arg -clike '--lua-init=*') { continue }
        if ($arg -cmatch '^--(wf-(?:tcp|udp)-out)=([^"\s]+)$') {
            $key = $Matches[1]
            if ($blocks.Count -or $block.Count -or $globals.Contains($key)) { throw 'Неоднозначные фильтры захвата Zapret 2.' }
            $globals[$key] = $Matches[2]
        } elseif ($arg -ceq '--new') {
            if (-not $block.Count) { throw 'В профиле Zapret 2 есть пустое правило.' }
            $blocks.Add($block.ToArray())
            $block = [Collections.Generic.List[string]]::new()
        } elseif ($arg -cmatch '^--(?:filter-(?:tcp|udp|l3|l7)|hostlist(?:-exclude)?(?:-domains)?|ipset(?:-exclude)?(?:-ip)?|lua-desync|payload|in-range|out-range|name)=.+$') {
            $block.Add($arg)
        } else {
            throw "Для объединения Zapret 2 нужно независимое голосовое правило. Параметр «$arg» требует исходного профиля."
        }
    }
    if (-not $globals.Count -or -not $block.Count) { throw 'В профиле нужны фильтр исходящего трафика и хотя бы одно правило.' }
    $blocks.Add($block.ToArray())
    $voiceIndex = -1
    $voicePorts = $null
    for ($i = 0; $i -lt $blocks.Count; $i++) {
        $items = $blocks[$i]
        $voiceTags = @($items | Where-Object { $_ -cmatch '^--(?:filter-l7|payload)=.*\b(?:discord|discord_ip_discovery|stun)\b' })
        if (-not $voiceTags.Count) { continue }
        $ports = @($items | Where-Object { $_ -clike '--filter-udp=*' })
        $actions = @($items | Where-Object { $_ -clike '--lua-desync=*' })
        $selectors = @($items | Where-Object { $_ -cnotmatch '^--(?:lua-desync|name)=' })
        if ($voiceIndex -ge 0 -or $ports.Count -ne 1 -or -not $actions.Count -or
            $selectors.Count -ne ($ports.Count + $voiceTags.Count)) { throw 'Неоднозначная область действия голосового правила Zapret 2.' }
        # Payload selectors apply only to Lua functions that follow them.
        $l7 = @($voiceTags | Where-Object { $_ -clike '--filter-l7=*' })
        $payload = @($voiceTags | Where-Object { $_ -clike '--payload=*' })
        if ($l7.Count -gt 1 -or $payload.Count -gt 1 -or ($l7 -cnotmatch '^--filter-l7=(?:discord|stun)(?:,(?:discord|stun))*$') -or
            ($payload -cnotmatch '^--payload=(?:discord_ip_discovery|stun)(?:,(?:discord_ip_discovery|stun))*$') -or
            ($payload.Count -and [Array]::IndexOf($items,$payload[0]) -gt [Array]::IndexOf($items,$actions[0]))) {
            throw 'Голосовое правило также применяется к другому трафику.'
        }
        if ($actions -cmatch ':(?:blob|pattern|seqovl_pattern)=(?!0x[0-9a-fA-F]+(?:[:]|$)|fake_default_(?:tls|http|quic)(?:[:]|$))') {
            throw 'Голосовое правило ссылается на данные из исходного профиля.'
        }
        $voiceIndex = $i
        $voicePorts = $ports[0].Substring('--filter-udp='.Length)
        $ranges = @(Get-CompositionPortRanges $voicePorts)
        if (-not $globals.Contains('wf-udp-out')) { throw 'В профиле отсутствует захват исходящих UDP-пакетов.' }
        $capture = @(Get-CompositionPortRanges $globals['wf-udp-out'])
        foreach ($range in $ranges) {
            if (-not ($capture | Where-Object { $_.Low -le $range.Low -and $_.High -ge $range.High })) {
                throw 'Фильтр захвата не охватывает все порты голосового правила.'
            }
        }
    }
    [pscustomobject]@{ Globals = $globals; Blocks = $blocks; VoiceIndex = $voiceIndex; VoicePorts = $voicePorts }
}

function Assert-Zapret2VoiceRuleReachable {
    param($Layout, [string]$VoicePorts)

    $ranges = @(Get-CompositionPortRanges $VoicePorts)
    $before = if ($Layout.VoiceIndex -lt 0) { $Layout.Blocks.Count } else { $Layout.VoiceIndex }
    for ($i = 0; $i -lt $before; $i++) {
        $block = $Layout.Blocks[$i]
        $udp = @($block | Where-Object { $_ -clike '--filter-udp=*' })
        if (-not $udp.Count -and ($block -cmatch '^--filter-tcp=')) { continue }
        if ($udp.Count -ne 1) { throw 'Предшествующее правило может обрабатывать голосовой трафик.' }
        foreach ($existing in (Get-CompositionPortRanges $udp[0].Substring('--filter-udp='.Length))) {
            if ($ranges | Where-Object { $_.Low -le $existing.High -and $_.High -ge $existing.Low }) {
                throw 'Голосовое правило пересекается с предшествующим правилом UDP.'
            }
        }
    }
}

function Join-Zapret2VoiceRule {
    param([string]$VideoCommand, [string]$VoiceCommand)

    $video = Get-Zapret2CompositionLayout $VideoCommand
    $voice = Get-Zapret2CompositionLayout $VoiceCommand
    if ($voice.VoiceIndex -lt 0) { throw 'В голосовом профиле нет отдельного правила Discord/STUN.' }
    Assert-Zapret2VoiceRuleReachable $voice $voice.VoicePorts
    Assert-Zapret2VoiceRuleReachable $video $voice.VoicePorts
    $replacement = $voice.Blocks[$voice.VoiceIndex]
    if ($video.VoiceIndex -ge 0) {
        if ($video.VoicePorts -cne $voice.VoicePorts) { throw 'Диапазоны портов заменяемых голосовых правил различаются.' }
        if (($video.Blocks[$video.VoiceIndex] -join ' ') -ceq ($replacement -join ' ')) { throw 'Оба профиля уже содержат одинаковое голосовое правило.' }
        $video.Blocks[$video.VoiceIndex] = $replacement
    } else {
        # A TCP-only video profile can acquire the donor's isolated voice rule.
        # With existing UDP capture, require coverage and preserve its bounds.
        if ($video.Globals.Contains('wf-udp-out')) {
            $capture = @(Get-CompositionPortRanges $video.Globals['wf-udp-out'])
            foreach ($range in (Get-CompositionPortRanges $voice.VoicePorts)) {
                if (-not ($capture | Where-Object { $_.Low -le $range.Low -and $_.High -ge $range.High })) {
                    throw 'Фильтр UDP видеопрофиля не охватывает порты голосового правила.'
                }
            }
        } else { $video.Globals['wf-udp-out'] = $voice.VoicePorts }
        $video.Blocks.Add($replacement)
    }
    $parts = @(foreach ($key in $video.Globals.Keys) { "--$key=" + $video.Globals[$key] })
    $rules = @(foreach ($block in $video.Blocks) { $block -join ' ' })
    ($parts -join ' ') + ' ' + ($rules -join ' --new ')
}

function New-VerifiedAutotuneProfile {
    param([string]$InstallPath, [string]$Executable, [string]$Command)

    $sha = [Security.Cryptography.SHA256]::Create()
    try { $hash = [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Command))).Replace('-','') }
    finally { $sha.Dispose() }
    $prefix = if ($Executable -ceq 'winws2.exe') { 'Autotune2-' } else { 'Autotune-' }
    $name = $prefix + $hash.Substring(0,16) + '.bat'
    $text = ConvertTo-ZapretImportedProfile -InstallPath $InstallPath -Profile $name -Text "$Executable $Command" -ErrorAction Stop
    [pscustomobject]@{ Supported = $true; Reason = ''; Text = $text; ProfileName = $name }
}

function Get-Zapret2AutotuneSeeds {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$InstallPath,
        [ValidateSet('Video','Discord','Images','Voice')][string[]]$Targets = @('Video','Voice')
    )

    if ((Get-ZapretProfileEngine $InstallPath) -ne 'Zapret2') { throw 'Для этих профилей требуется установленный Zapret 2.' }
    $ports = '19294-19344,50000-50100'
    $webSelected = @($Targets | Where-Object { $_ -ne 'Voice' }).Count -gt 0
    $voiceSelected = 'Voice' -in $Targets
    $capture = @(
        if ($webSelected) { '--wf-tcp-out=443' }
        if ($voiceSelected) { "--wf-udp-out=$ports" }
    ) -join ' '
    $video = '--filter-tcp=443 --payload=tls_client_hello'
    $voice = "--filter-udp=$ports --filter-l7=discord,stun --payload=discord_ip_discovery,stun"
    # The voice payload follows the upstream 50-stun4all example.
    $fake = '--lua-desync=fake:blob=0x00000000000000000000000000000000'
    foreach ($method in 'multisplit','multidisorder') {
        $repeats = if ($method -eq 'multisplit') { 1 } else { 2 }
        $blocks = @(
            if ($webSelected) { "$video --lua-desync=${method}:pos=1,midsld" }
            if ($voiceSelected) { "$voice ${fake}:repeats=$repeats" }
        )
        $command = "$capture " + ($blocks -join ' --new ')
        New-VerifiedAutotuneProfile $InstallPath 'winws2.exe' $command
    }
}

function New-ZapretComposedProfile {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$InstallPath,
        [Parameter(Mandatory)][string]$VideoProfile,
        [Parameter(Mandatory)][string]$VoiceProfile
    )

    try {
        $engine = Get-ZapretProfileEngine $InstallPath
        $exe = if ($engine -eq 'Zapret2') { 'winws2.exe' } else { 'winws.exe' }
        $videoCommand = Get-CompositionCommand $InstallPath $VideoProfile $exe
        $voiceCommand = Get-CompositionCommand $InstallPath $VoiceProfile $exe
        if ($engine -eq 'Zapret2') {
            $command = Join-Zapret2VoiceRule $videoCommand $voiceCommand
            return New-VerifiedAutotuneProfile $InstallPath $exe $command
        }
        $video = Get-CompositionLayout $videoCommand
        $voice = Get-CompositionLayout $voiceCommand
        $original = $video.Blocks[$video.VoiceIndex] -join ' '
        $replacement = $voice.Blocks[$voice.VoiceIndex] -join ' '
        if ($original -ceq $replacement) { throw 'Оба профиля уже содержат одинаковое голосовое правило.' }
        $parts = [Collections.Generic.List[string]]::new()
        foreach ($transport in $video.Globals.Keys) { $parts.Add("--wf-${transport}=" + $video.Globals[$transport]) }
        for ($i = 0; $i -lt $video.Blocks.Count; $i++) {
            if ($i -gt 0) { $parts.Add('--new') }
            if ($i -eq $video.VoiceIndex) { $parts.Add($replacement) }
            else { $parts.Add(($video.Blocks[$i] -join ' ')) }
        }
        $command = $parts -join ' '
        New-VerifiedAutotuneProfile $InstallPath $exe $command
    } catch {
        [pscustomobject]@{ Supported = $false; Reason = $_.Exception.Message; Text = $null; ProfileName = $null }
    }
}

Export-ModuleMember -Function New-ZapretComposedProfile, Get-Zapret2AutotuneSeeds
