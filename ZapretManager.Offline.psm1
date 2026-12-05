Set-StrictMode -Version 2.0

function Get-ZapretOfflineManifestPath {
    $embedded = Join-Path $PSScriptRoot 'OfflineAssets.json'
    if ([IO.File]::Exists($embedded)) { return $embedded }
    $source = Join-Path $PSScriptRoot 'offline-assets\OfflineAssets.json'
    if ([IO.File]::Exists($source)) { $source }
}

function Get-ZapretBundledRelease {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateSet('Zapret', 'Zapret2', 'TgWsProxy', 'SingBox', 'Xray')][string]$Product,
        [string]$Tag
    )

    $path = Get-ZapretOfflineManifestPath
    if (-not $path) { return }
    $manifest = [IO.File]::ReadAllText($path) | ConvertFrom-Json -ErrorAction Stop
    if ($manifest.SchemaVersion -ne 1) { throw 'Неизвестная версия списка встроенных компонентов.' }
    $property = $manifest.Assets.PSObject.Properties[$Product]
    if ($null -eq $property) { return }
    $asset = $property.Value
    if ($Tag -and $asset.Tag -cne $Tag) { return }
    if ($asset.FileName -notmatch '^[A-Za-z0-9._-]+\.(?:zip|exe)$' -or $asset.Sha256 -notmatch '^[a-fA-F0-9]{64}$' -or
        $asset.Version -notmatch '^\d+\.\d+\.\d+$' -or $asset.Size -lt 1 -or $asset.Size -gt 150MB) {
        throw 'Недопустимое описание встроенного компонента.'
    }
    $repositories = @{
        Zapret = 'Flowseal/zapret-discord-youtube'; TgWsProxy = 'Flowseal/tg-ws-proxy'
        Zapret2 = 'Flowseal/zapret-discord-youtube'
        SingBox = 'SagerNet/sing-box'; Xray = 'XTLS/Xray-core'
    }
    $prefix = 'https://github.com/' + $repositories[$Product] + '/releases'
    $upstreamName = $asset.FileName
    $upstreamUrl = $asset.AssetUrl
    if ($Product -eq 'Zapret2') {
        $upstreamName = $asset.UpstreamFileName
        $upstreamUrl = $asset.UpstreamAssetUrl
        if ($asset.AssetUrl -or $asset.FileName -cne "flowseal-zapret2-$($asset.Tag)-windows-x64.zip" -or
            $asset.Tag -cne $asset.Version -or $upstreamName -cne "zapret-discord-youtube-$($asset.Tag).zip" -or $asset.UpstreamSha256 -cnotmatch '^[0-9a-f]{64}$') {
            throw 'Некорректные сведения о происхождении Windows-пакета Zapret 2.'
        }
    }
    if ($asset.Url -cne "$prefix/tag/$($asset.Tag)" -or $upstreamUrl -cne "$prefix/download/$($asset.Tag)/$upstreamName") {
        throw 'Встроенный компонент не соответствует официальному релизу.'
    }
    [pscustomobject]@{
        Product = $Product; Version = $asset.Version; Tag = $asset.Tag; Url = $asset.Url
        AssetName = $asset.FileName; AssetUrl = $asset.AssetUrl; AssetKind = $asset.AssetKind
        Digest = 'sha256:' + $asset.Sha256.ToLowerInvariant(); AssetSize = [long]$asset.Size
        PublishedAt = $asset.PublishedAt; SourceUrl = $asset.SourceUrl
        InstallSupported = $true; Note = ''; Bundled = $true
    }
}

function Save-ZapretBundledAsset {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateSet('Zapret', 'Zapret2', 'TgWsProxy', 'SingBox', 'Xray')][string]$Product,
        [Parameter(Mandatory)][string]$Destination,
        [string]$Tag,
        [string]$ExpectedSha256
    )

    $release = Get-ZapretBundledRelease -Product $Product -Tag $Tag
    if ($null -eq $release) { return $false }
    $digest = $release.Digest.Substring(7)
    if ($ExpectedSha256 -and $digest -ine $ExpectedSha256) {
        throw 'Версия встроенного компонента не соответствует ожидаемой контрольной сумме.'
    }
    if ($env:ZAPRET_MANAGER_OFFLINE_DIR) {
        $root = [IO.Path]::GetFullPath($env:ZAPRET_MANAGER_OFFLINE_DIR)
        if ($root -ine [IO.Path]::GetFullPath($PSScriptRoot)) {
            throw 'Встроенный файл передан из другой рабочей папки.'
        }
        if ($Product -in 'Zapret', 'Zapret2', 'TgWsProxy') {
            if ($env:ZAPRET_MANAGER_OFFLINE_PRODUCT -cne $Product) {
                throw 'EXE подготовил другой компонент.'
            }
            $source = Join-Path $root 'offline-asset.bin'
        } else {
            $source = Join-Path $root "offline-$Product.bin"
        }
    } else {
        $source = Join-Path (Join-Path $PSScriptRoot 'offline-assets') $release.AssetName
    }
    if (-not [IO.File]::Exists($source)) { throw 'Встроенный файл не был извлечён из EXE.' }
    $properties = Get-Item -LiteralPath $source -ErrorAction Stop
    if (($properties.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
        $properties.Length -ne $release.AssetSize -or
        (Get-FileHash -LiteralPath $source -Algorithm SHA256 -ErrorAction Stop).Hash -ine $digest) {
        throw 'Контрольная сумма встроенного файла не совпала.'
    }
    [IO.File]::Copy($source, $Destination, $false)
    $true
}

function Get-ZapretThirdPartyNotices {
    foreach ($path in @(
        (Join-Path $PSScriptRoot 'ThirdPartyNotices.txt')
        (Join-Path $PSScriptRoot 'offline-assets\ThirdPartyNotices.txt')
    )) {
        if ([IO.File]::Exists($path)) { return $path }
    }
}

Export-ModuleMember -Function Get-ZapretBundledRelease, Save-ZapretBundledAsset, Get-ZapretThirdPartyNotices
