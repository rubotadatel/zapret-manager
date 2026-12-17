Set-StrictMode -Version 2.0
Import-Module (Join-Path $PSScriptRoot 'ZapretManager.Core.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'ZapretManager.Service.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'ZapretManager.Profiles.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'ZapretManager.Zapret2.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'ZapretManager.FileManagement.psm1') -ErrorAction Stop

$script:paths = [ordered]@{
    Game = 'utils\game_filter.enabled'
    Youtube = 'utils\youtube_ws.enabled'
    Check = 'utils\check_updates.enabled'
    List = 'lists\ipset-all.txt'
    Backup = 'lists\ipset-all.txt.backup'
}

function Get-SettingsSnapshot {
    param([IO.DirectoryInfo]$Root)

    $engine = Get-ZapretProfileEngine $Root.FullName
    $v2 = $engine -eq 'Zapret2'
    if ($v2 -and $Root.FullName -ine (Get-Zapret2InstallPath)) {
        throw 'Для настроек Zapret 2 установите комплект Flowseal во вкладке «Обновления» и выберите его во вкладке «Тесты».'
    }
    foreach ($directory in 'utils','lists') {
        $folder = Get-Item -LiteralPath (Join-Path $Root.FullName $directory) -Force -ErrorAction Stop
        if ($folder -isnot [IO.DirectoryInfo]) { throw "Не найдена папка $directory в комплекте Zapret." }
        Assert-ProtectedZapretItem $folder
    }
    $identity = @($Root.FullName)
    if ($v2) {
        $names = 'Game','Youtube','List','Backup'
    } else {
        $names = 'Game','Check','List','Backup'
        $scriptFile = Get-Item -LiteralPath (Join-Path $Root.FullName 'service.bat') -Force -ErrorAction Stop
        if ($scriptFile -isnot [IO.FileInfo]) { throw 'Не найден service.bat в комплекте Zapret.' }
        Assert-ProtectedZapretItem $scriptFile
        $identity += $scriptFile.LastWriteTimeUtc.Ticks
    }

    $hash = [Security.Cryptography.SHA256]::Create()
    $files = @{}
    try {
        foreach ($name in $names) {
            $path = Join-Path $Root.FullName $script:paths[$name]
            $files[$name] = $null
            $item = Get-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
            if ($null -eq $item) {
                $identity += 'missing'
                continue
            }
            $limit = if ($name -in 'Game','Youtube') { 64KB } else { 32MB }
            if ($item -isnot [IO.FileInfo] -or $item.Length -gt $limit -or $item.LinkType -eq 'HardLink') { throw "Не удалось прочитать файл настроек $($item.Name)." }
            Assert-ProtectedZapretItem $item
            $files[$name] = [IO.File]::ReadAllBytes($item.FullName)
            $identity += [Convert]::ToBase64String($hash.ComputeHash($files[$name]))
        }
        $digest = $hash.ComputeHash([Text.Encoding]::UTF8.GetBytes(($identity -join '|')))
        $revision = [BitConverter]::ToString($digest).Replace('-', '')
    } finally { $hash.Dispose() }
    $game = Get-ZapretGameFilter $Root.FullName
    $ipset = Get-ZapretIpSetMode $files.List
    [pscustomobject]@{
        Files = $files
        Settings = [pscustomobject]@{
            GameMode = $game.GameMode; TcpPorts = $game.TcpPorts; UdpPorts = $game.UdpPorts
            SupportsPortRanges = $game.SupportsPortRanges; IpSetMode = $ipset
            CanLoadIpSet = $ipset -eq 'loaded' -or (Get-ZapretIpSetMode $files.Backup) -eq 'loaded'
            Engine = $engine
            YoutubeWsMode = $(if ($v2) { Get-ZapretYoutubeWsMode $Root.FullName })
            AutoUpdateCheck = -not $v2 -and $null -ne $files['Check']; Revision = $revision
        }
    }
}

function Get-ZapretServiceSettings {
    $root = Get-EditableZapretRoot
    (Get-SettingsSnapshot $root).Settings
}

function Write-SettingsFile {
    param([string]$Path, [AllowNull()][byte[]]$Bytes)

    if ($null -eq $Bytes) {
        [IO.File]::Delete($Path)
        return
    }
    $temporary = [IO.Path]::Combine([IO.Path]::GetDirectoryName($Path), ('.zm-settings-' + [guid]::NewGuid().ToString('N') + '.tmp'))
    try {
        $stream = [IO.File]::Open($temporary, 'CreateNew', 'Write', 'None')
        try {
            $stream.Write($Bytes, 0, $Bytes.Length)
            $stream.Flush($true)
        } finally { $stream.Dispose() }
        if ([IO.File]::Exists($Path)) { [IO.File]::Replace($temporary, $Path, [NullString]::Value) }
        else { [IO.File]::Move($temporary, $Path) }
    } finally { [IO.File]::Delete($temporary) }
}

function Set-ZapretServiceSettings {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateSet('disabled','all','tcp','udp')][string]$GameMode,
        [Parameter(Mandatory)][string]$TcpPorts,
        [Parameter(Mandatory)][string]$UdpPorts,
        [Parameter(Mandatory)][ValidateSet('none','any','loaded')][string]$IpSetMode,
        [Parameter(Mandatory)][bool]$AutoUpdateCheck,
        [Parameter(Mandatory)][ValidatePattern('\A[0-9a-fA-F]{64}\z')][string]$ExpectedRevision,
        [ValidateSet('disabled','ws-fake','ws-disorder','ws-disorder2')][string]$YoutubeWsMode
    )

    $TcpPorts = ConvertTo-ZapretPortRanges $TcpPorts
    $UdpPorts = ConvertTo-ZapretPortRanges $UdpPorts
    if (-not $TcpPorts -or -not $UdpPorts) { throw 'Укажите порты от 1 до 65535 и возрастающие диапазоны через запятую.' }
    $root = Get-EditableZapretRoot
    # Also serialize writes from a second Windows session. A crashed writer releases the lock on close.
    $lockName = Join-Path $root.FullName '.zapret-manager-settings.lock'
    $lock = [IO.FileStream]::new($lockName, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None, 1, [IO.FileOptions]::DeleteOnClose)
    try {
        $snapshot = Get-SettingsSnapshot $root
        $previous = $snapshot.Settings
        if ($ExpectedRevision -ine $previous.Revision) { throw 'Настройки изменились после открытия. Загрузите их заново.' }
        if ($previous.Engine -eq 'Zapret2') {
            if ($AutoUpdateCheck) { throw 'Проверка обновлений из .bat доступна в классическом пакете Flowseal.' }
        } elseif ($PSBoundParameters.ContainsKey('YoutubeWsMode')) { throw 'Настройка YouTube WS доступна только для Flowseal Zapret 2.' }
        if (-not $previous.SupportsPortRanges -and ($TcpPorts -ne '1024-65535' -or $UdpPorts -ne '1024-65535')) {
            throw 'Установленная версия Flowseal поддерживает только стандартные диапазоны портов.'
        }
        $writes = [ordered]@{}
        if ($YoutubeWsMode -and $YoutubeWsMode -ne $previous.YoutubeWsMode) {
            $writes.Youtube = [Text.Encoding]::ASCII.GetBytes("mode=$($YoutubeWsMode.ToLowerInvariant())`r`n")
        }
        if ($GameMode -ne $previous.GameMode -or $TcpPorts -ne $previous.TcpPorts -or $UdpPorts -ne $previous.UdpPorts) {
            if ($previous.SupportsPortRanges) {
                $writes.Game = [Text.Encoding]::ASCII.GetBytes(("mode={0}`r`ntcp={1}`r`nudp={2}`r`n" -f $GameMode.ToLowerInvariant(), $TcpPorts, $UdpPorts))
            } elseif ($GameMode -eq 'disabled') { $writes.Game = $null }
            else { $writes.Game = [Text.Encoding]::ASCII.GetBytes($GameMode.ToLowerInvariant() + "`r`n") }
        }
        if ($IpSetMode -ne $previous.IpSetMode) {
            if ($previous.IpSetMode -eq 'loaded') { $writes.Backup = $snapshot.Files.List }
            switch ($IpSetMode) {
                'any' { $writes.List = [byte[]]::new(0) }
                'none' { $writes.List = [Text.Encoding]::ASCII.GetBytes("203.0.113.113/32`r`n") }
                'loaded' {
                    if (-not $previous.CanLoadIpSet) { throw 'Нет сохранённого списка IP. Заполните ipset-all.txt через редактор lists и откройте настройки снова.' }
                    $writes.List = $snapshot.Files.Backup
                    $writes.Backup = $null
                }
            }
        }
        if ($AutoUpdateCheck -ne $previous.AutoUpdateCheck) {
            $writes.Check = $null
            if ($AutoUpdateCheck) { $writes.Check = [Text.Encoding]::ASCII.GetBytes("ENABLED`r`n") }
        }
        if (-not $writes.Count) { return }

        $state = Get-ZapretState
        if ($state.InstallPath -ine $root.FullName) { throw 'Установка Zapret изменилась. Откройте настройки снова.' }
        $gameChanged = $GameMode -ne $previous.GameMode -or
            ($GameMode -in 'all','tcp' -and $TcpPorts -ne $previous.TcpPorts) -or
            ($GameMode -in 'all','udp' -and $UdpPorts -ne $previous.UdpPorts)
        $rulesChanged = $gameChanged -or $writes.Contains('Youtube')
        if (($rulesChanged -or $writes.Contains('List')) -and $state.ServiceStatus -notin 'Running','Stopped','Missing') {
            throw 'Состояние службы Zapret меняется или недоступно. Повторите сохранение, когда служба запущена или остановлена.'
        }
        $updateCommand = $rulesChanged -and $state.ServiceCommand
        if ($updateCommand -and $state.ActiveProfile -notin $state.Profiles) {
            throw 'Не удалось определить стратегию зарегистрированной службы. Выберите её в менеджере перед изменением фильтров.'
        }
        $restart = $state.Running -and ($rulesChanged -or $writes.Contains('List'))
        if ($previous.Engine -eq 'Zapret2' -and $restart) {
            Assert-ZapretTrustedServiceCommand $state.ServiceCommand $state.ActiveProfile
        }
        $applied = [Collections.Generic.List[string]]::new()
        $commandAttempted = $false
        if ($restart) { Set-ZapretServiceRunning $false }
        try {
            foreach ($name in $writes.Keys) {
                Write-SettingsFile (Join-Path $root.FullName $script:paths[$name]) $writes[$name]
                $applied.Add($name)
            }
            if ($updateCommand) {
                $command = Get-ZapretServiceCommandLine $state.InstallPath $state.ActiveProfile
                if ($command -cne $state.ServiceCommand) {
                    $commandAttempted = $true
                    Set-ZapretServiceCommand $command $state.ActiveProfile
                }
            }
            if ($restart) { Set-ZapretServiceRunning $true }
        } catch {
            $problem = $_
            $errors = [Collections.Generic.List[string]]::new()
            if ($restart -and $applied.Count) {
                try { Set-ZapretServiceRunning $false }
                catch { throw "$($problem.Exception.Message) Восстановление настроек прервано. $($_.Exception.Message)" }
            }
            for ($i = $applied.Count - 1; $i -ge 0; $i--) {
                $name = $applied[$i]
                try { Write-SettingsFile (Join-Path $root.FullName $script:paths[$name]) $snapshot.Files[$name] }
                catch { $errors.Add($_.Exception.Message) }
            }
            if ($commandAttempted) {
                try { Set-ZapretServiceCommand $state.ServiceCommand } catch { $errors.Add($_.Exception.Message) }
            }
            if ($restart) {
                try { Set-ZapretServiceRunning $true } catch { $errors.Add($_.Exception.Message) }
            }
            if ($errors.Count) { throw ("{0} Ошибка при восстановлении настроек: {1}" -f $problem.Exception.Message, ($errors -join ' / ')) }
            throw $problem
        }
    } finally { $lock.Dispose() }
}

Export-ModuleMember -Function Get-ZapretServiceSettings, Set-ZapretServiceSettings
