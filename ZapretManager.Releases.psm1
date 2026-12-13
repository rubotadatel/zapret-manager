Set-StrictMode -Version Latest

function Get-FlowsealRepository {
    param([string]$Product)

    if ($Product -in 'Zapret', 'Zapret2') { return 'zapret-discord-youtube' }
    if ($Product -eq 'TgWsProxy') { return 'tg-ws-proxy' }
    throw 'Неизвестный проект Flowseal.'
}

function Invoke-FlowsealRequest {
    param(
        [string]$Uri,
        [string]$OutFile
    )

    $ProgressPreference = 'SilentlyContinue'
    $headers = @{ 'User-Agent' = 'ZapretManager/1.0' }
    $restoreProtocol = $PSVersionTable.PSEdition -eq 'Desktop'
    if ($restoreProtocol) {
        $protocol = [Net.ServicePointManager]::SecurityProtocol
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    }
    try {
        if ($OutFile) {
            Invoke-WebRequest -Uri $Uri -Headers $headers -UseBasicParsing -MaximumRedirection 4 -OutFile $OutFile -TimeoutSec 60 -ErrorAction Stop
        } else {
            $headers['Accept'] = 'application/vnd.github+json'
            $headers['X-GitHub-Api-Version'] = '2022-11-28'
            Invoke-RestMethod -Uri $Uri -Headers $headers -UseBasicParsing -MaximumRedirection 0 -TimeoutSec 20 -ErrorAction Stop
        }
    } finally {
        if ($restoreProtocol) { [Net.ServicePointManager]::SecurityProtocol = $protocol }
    }
}

function Get-FlowsealRelease {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateSet('Zapret', 'Zapret2', 'TgWsProxy')]
        [string]$Product,

        [ValidatePattern('^v?[0-9]{1,6}(?:\.[0-9]{1,6}){2,3}$')]
        [string]$Tag
    )

    $repo = Get-FlowsealRepository $Product
    $endpoint = "https://api.github.com/repos/Flowseal/$repo/releases"
    $route = if ($Tag) { "tags/$Tag" } else { 'latest' }
    try {
        $metadata = Invoke-FlowsealRequest "$endpoint/$route"
        $major = if ($Product -eq 'Zapret2') { 2 } else { 1 }
        $family = "^v?$major\.\d{1,6}\.\d{1,6}$"
        if ($Product -ne 'TgWsProxy' -and -not $Tag -and $metadata.tag_name -notmatch $family) {
            $recent = Invoke-FlowsealRequest "$($endpoint)?per_page=50"
            $metadata = $recent | Where-Object {
                -not $_.draft -and -not $_.prerelease -and $_.tag_name -match $family
            } | Select-Object -First 1
            if (-not $metadata) { throw "Не удалось найти стабильный выпуск Flowseal $major.x." }
        }
    } catch {
        throw "Не удалось получить релиз Flowseal/$repo. $($_.Exception.Message)"
    }
    if ($metadata.draft -or $metadata.prerelease) {
        throw 'GitHub вернул предварительный или неопубликованный релиз.'
    }
    $releaseTag = [string]$metadata.tag_name
    if ($releaseTag -notmatch '^v?([0-9]{1,6}(?:\.[0-9]{1,6}){2,3})$' -or
        ($Tag -and $Tag -cne $releaseTag)) {
        throw 'Не удалось проверить номер релиза GitHub.'
    }
    $version = $Matches[1]
    $releaseUrl = "https://github.com/Flowseal/$repo/releases/tag/$releaseTag"
    if ([string]$metadata.html_url -cne $releaseUrl) {
        throw 'Не удалось подтвердить страницу релиза Flowseal.'
    }

    $architecture = $env:PROCESSOR_ARCHITECTURE
    if ($env:PROCESSOR_ARCHITEW6432) { $architecture = $env:PROCESSOR_ARCHITEW6432 }
    $assetKind = if ($Product -ne 'TgWsProxy') { 'Zip' } else { 'PortableExe' }
    $assetName = if ($Product -ne 'TgWsProxy') {
        "zapret-discord-youtube-$version.zip"
    } elseif ($architecture -eq 'ARM64') {
        'TgWsProxy_windows_arm64.exe'
    } elseif ($architecture -eq 'x86') {
        'TgWsProxy_windows_7_32bit.exe'
    } elseif ([Environment]::OSVersion.Version.Major -lt 10) {
        'TgWsProxy_windows_7_64bit.exe'
    } else {
        'TgWsProxy_windows.exe'
    }
    $asset = $metadata.assets | Where-Object name -CEQ $assetName | Select-Object -First 1
    $assetUrl = $null
    $assetSize = 0L
    $digest = $null
    if ($null -ne $asset) {
        $expectedUrl = "https://github.com/Flowseal/$repo/releases/download/$releaseTag/$assetName"
        if ([string]$asset.browser_download_url -ceq $expectedUrl -and $asset.state -ceq 'uploaded') {
            $assetUrl = $expectedUrl
            $assetSize = [long]$asset.size
            $digestProperty = $asset.PSObject.Properties['digest']
            if ($digestProperty -and [string]$digestProperty.Value -match '^sha256:[0-9a-f]{64}$') {
                $digest = ([string]$digestProperty.Value).ToLowerInvariant()
            }
        }
    }
    $note = if ($Product -eq 'Zapret' -and [version]$version -ge [version]'2.0') {
        'Для этой версии используйте карточку «Zapret 2» во вкладке «Обновления».'
    } elseif ($Product -eq 'Zapret2' -and $releaseTag -notmatch $family) {
        'Для Zapret 2 требуется пакет Flowseal 2.x.'
    } elseif ($Product -ne 'TgWsProxy' -and $architecture -eq 'ARM64') {
        'Совместимость пакета zapret с Windows ARM64 не подтверждена.'
    } elseif (-not $assetUrl) {
        'Для этой версии нет файла установки Windows.'
    } elseif (-not $digest -or $assetSize -lt 1 -or $assetSize -gt 200MB) {
        'GitHub не предоставил проверяемый размер и контрольную сумму файла.'
    } else {
        ''
    }

    [pscustomobject]@{
        Product = $Product
        Version = $version
        Tag = $releaseTag
        Url = $releaseUrl
        AssetName = $assetName
        AssetKind = $assetKind
        AssetUrl = $assetUrl
        AssetSize = $assetSize
        Digest = $digest
        PublishedAt = $metadata.published_at
        InstallSupported = -not $note
        Note = $note
    }
}

function Save-FlowsealArchive {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [psobject]$Release,

        [Parameter(Mandatory)]
        [string]$Destination
    )

    $verified = Get-FlowsealRelease -Product $Release.Product -Tag $Release.Tag
    if (-not $verified.InstallSupported) { throw $verified.Note }
    if ($verified.AssetUrl -cne [string]$Release.AssetUrl -or
        $verified.AssetName -cne [string]$Release.AssetName -or
        $verified.Digest -cne [string]$Release.Digest) {
        throw 'Файл релиза изменился после проверки. Обновите список релизов.'
    }
    $destinationPath = [IO.Path]::GetFullPath($Destination)
    $directory = [IO.Path]::GetDirectoryName($destinationPath)
    if (-not [IO.Directory]::Exists($directory)) { throw "Папка загрузки отсутствует. $directory" }
    if (Test-Path -LiteralPath $destinationPath) { throw 'Файл загрузки уже существует.' }
    $temporary = Join-Path $directory ('.flowseal-download-' + [Guid]::NewGuid().ToString('N'))
    try {
        $null = Invoke-FlowsealRequest $verified.AssetUrl -OutFile $temporary
        if ((Get-Item -LiteralPath $temporary -ErrorAction Stop).Length -ne $verified.AssetSize) {
            throw 'Размер скачанного файла не совпадает с размером релиза GitHub.'
        }
        $hash = (Get-FileHash -LiteralPath $temporary -Algorithm SHA256 -ErrorAction Stop).Hash
        if ($hash -ine $verified.Digest.Substring(7)) {
            throw 'Контрольная сумма SHA-256 скачанного файла не совпадает с релизом GitHub.'
        }
        [IO.File]::Move($temporary, $destinationPath)
        Get-Item -LiteralPath $destinationPath -ErrorAction Stop
    } finally {
        if ([IO.File]::Exists($temporary)) { [IO.File]::Delete($temporary) }
    }
}

Export-ModuleMember -Function Get-FlowsealRelease, Save-FlowsealArchive
