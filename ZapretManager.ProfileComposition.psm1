Set-StrictMode -Version 2.0
Import-Module (Join-Path $PSScriptRoot 'ZapretManager.Profiles.psm1') -Scope Local -ErrorAction Stop

function Get-CompositionCommand {
    param([string]$InstallPath, [string]$Profile)

    # Use the same input restrictions, variable expansion and file validation as installation.
    try { $null = Read-ZapretProfileArguments -InstallPath $InstallPath -Profile $Profile -ErrorAction Stop }
    catch { throw "Профиль «$Profile» не прошёл проверку менеджера. Требуются одна команда winws.exe для Zapret 1, поддерживаемые параметры и доступные локальные файлы." }
    $file = Get-Item -LiteralPath (Join-Path $InstallPath $Profile) -Force -ErrorAction Stop
    if ($file.Length -gt 1MB -or ($file.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw 'Исходный профиль должен быть обычным файлом размером не более 1 МБ.'
    }
    try { $source = [IO.File]::ReadAllText($file.FullName, [Text.UTF8Encoding]::new($false, $true)) }
    catch [Text.DecoderFallbackException] { $source = [IO.File]::ReadAllText($file.FullName, [Text.Encoding]::GetEncoding(1251)) }
    if ($source -match '(?i)\bwinws2(?:\.exe)?\b') { throw 'Объединение поддерживает только профили winws.exe для Zapret 1.' }
    $portable = ConvertTo-ZapretImportedProfile -InstallPath $InstallPath -Profile $Profile -Text $source -ErrorAction Stop
    ($portable -split '\r?\n')[1].Substring('winws.exe '.Length)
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

function New-ZapretComposedProfile {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$InstallPath,
        [Parameter(Mandatory)][string]$VideoProfile,
        [Parameter(Mandatory)][string]$VoiceProfile
    )

    $result = [ordered]@{ Supported = $false; Reason = ''; Text = $null; ProfileName = $null }
    try {
        $video = Get-CompositionLayout (Get-CompositionCommand $InstallPath $VideoProfile)
        $voice = Get-CompositionLayout (Get-CompositionCommand $InstallPath $VoiceProfile)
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
        $sha = [Security.Cryptography.SHA256]::Create()
        try { $hash = [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($command))).Replace('-','') }
        finally { $sha.Dispose() }
        $name = 'Autotune-' + $hash.Substring(0,16) + '.bat'
        $result.Text = ConvertTo-ZapretImportedProfile -InstallPath $InstallPath -Profile $name -Text "winws.exe $command" -ErrorAction Stop
        $result.ProfileName = $name
        $result.Supported = $true
    } catch { $result.Reason = $_.Exception.Message }
    [pscustomobject]$result
}

Export-ModuleMember -Function New-ZapretComposedProfile
