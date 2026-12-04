Set-StrictMode -Version 2.0
Import-Module (Join-Path $PSScriptRoot 'ZapretManager.WorkerFiles.psm1') -ErrorAction Stop

function Assert-ZmAutotuneActive {
    param([Parameter(Mandatory)][string]$CancellationPath)

    if ([IO.File]::Exists($CancellationPath)) {
        throw [OperationCanceledException]::new('Автоподбор остановлен.')
    }
    if ([IO.File]::GetLastWriteTimeUtc("$CancellationPath.alive") -lt [datetime]::UtcNow.AddSeconds(-45)) {
        throw [OperationCanceledException]::new('Окно менеджера больше не отвечает. Автоподбор остановлен.')
    }
}

function Read-ZmCheckMessage {
    param([Parameter(Mandatory)][string]$Path)

    $stream = $null
    try {
        if (-not [IO.File]::Exists($Path) -or ([IO.File]::GetAttributes($Path) -band [IO.FileAttributes]::ReparsePoint)) { return }
        $stream = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read,
            [IO.FileShare]'Read,Delete')
        if ($stream.Length -le 0 -or $stream.Length -gt 8192) { return }
        $reader = [IO.StreamReader]::new($stream, [Text.Encoding]::UTF8)
        try {
            try { $message = $reader.ReadToEnd() | ConvertFrom-Json -ErrorAction Stop } catch { return }
            if ($message -is [pscustomobject] -and $message.PSObject.Properties['Id'] -and
                $message.Id -is [string] -and $message.Id -cmatch '\A[0-9a-f]{32}\z') { return $message }
        } finally { $reader.Dispose() }
    } catch [IO.IOException] {
        return
    } finally { if ($stream) { $stream.Dispose() } }
}

function Write-ZmCheckMessage {
    param([string]$Path, $Message)

    $temporary = "$Path.$([guid]::NewGuid().ToString('N')).tmp"
    try {
        [IO.File]::WriteAllText($temporary, ($Message | ConvertTo-Json -Depth 3 -Compress), [Text.UTF8Encoding]::new($false))
        if ([IO.File]::Exists($Path)) { [IO.File]::Replace($temporary, $Path, [NullString]::Value) }
        else { [IO.File]::Move($temporary, $Path) }
    } finally { if ([IO.File]::Exists($temporary)) { [IO.File]::Delete($temporary) } }
}

function Request-ZmAutotuneCheck {
    param(
        [Parameter(Mandatory)][ValidateSet('Video','Voice')][string]$Kind,
        [Parameter(Mandatory)][string]$Profile,
        [Parameter(Mandatory)][string]$ResultPath,
        [Parameter(Mandatory)][string]$CancellationPath
    )

    Assert-ZmAutotuneActive $CancellationPath
    $id = [guid]::NewGuid().ToString('N')
    $promptPath = "$ResultPath.prompt"
    $expires = [datetime]::UtcNow.AddMinutes($(if ($Kind -eq 'Voice') { 8 } else { 3 }))
    try {
        Write-ZmCheckMessage $promptPath @{ Id = $id; Kind = $Kind; Profile = $Profile }
        while ([datetime]::UtcNow -lt $expires) {
            Assert-ZmAutotuneActive $CancellationPath
            $reply = Read-ZmCheckMessage "$CancellationPath.reply"
            if ($reply -and $reply.Id -ceq $id -and $reply.PSObject.Properties['Status'] -and $reply.Status -is [string] -and
                $reply.Status -cin 'Pass','Fail','Unknown') {
                $detail = ''
                if ($reply.PSObject.Properties['Detail'] -and $reply.Detail -is [string]) {
                    $detail = $reply.Detail.Substring(0, [Math]::Min(500, $reply.Detail.Length))
                }
                if ($Kind -eq 'Voice') {
                    if (-not $reply.PSObject.Properties['HeardPeer'] -or -not $reply.PSObject.Properties['PeerHeard'] -or
                        $reply.HeardPeer -isnot [string] -or $reply.PeerHeard -isnot [string] -or
                        $reply.HeardPeer -cnotin 'Pass','Fail','Unknown' -or $reply.PeerHeard -cnotin 'Pass','Fail','Unknown') {
                        return [pscustomobject]@{ Status = 'Unknown'; Detail = 'Получен неполный ответ о голосе.'
                            HeardPeer = 'Unknown'; PeerHeard = 'Unknown' }
                    }
                    $status = if ($reply.HeardPeer -ceq 'Pass' -and $reply.PeerHeard -ceq 'Pass') { 'Pass' }
                        elseif ('Fail' -cin @($reply.HeardPeer, $reply.PeerHeard)) { 'Fail' } else { 'Unknown' }
                    return [pscustomobject]@{ Status = $status; HeardPeer = $reply.HeardPeer
                        PeerHeard = $reply.PeerHeard; Detail = $detail }
                }
                $video = [ordered]@{ Status = $reply.Status; Detail = $detail }
                foreach ($name in 'StartupMs','PlayedSeconds','BufferingCount','BufferingMs') {
                    $p = $reply.PSObject.Properties[$name]
                    if ($p -and ($p.Value -is [int] -or $p.Value -is [long] -or $p.Value -is [double]) -and
                        $p.Value -ge 0 -and $p.Value -le 10000000) { $video[$name] = [double]$p.Value }
                }
                return [pscustomobject]$video
            }
            Start-Sleep -Milliseconds 250
        }
        [pscustomobject]@{ Status = 'Unknown'; Detail = 'Время ожидания проверки истекло.'
            HeardPeer = 'Unknown'; PeerHeard = 'Unknown' }
    } finally {
        if ([IO.File]::Exists($promptPath)) { [IO.File]::Delete($promptPath) }
    }
}

Export-ModuleMember -Function Request-ZmAutotuneCheck, Assert-ZmAutotuneActive, Read-ZmCheckMessage, Write-ZmCheckMessage
