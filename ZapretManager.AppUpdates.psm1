Set-StrictMode -Version Latest

$script:repository = 'rubotadatel/zapret-manager'
$script:releasePageSize = 25
$script:maxReleasePages = 3
$script:windowsAsset = 'ZapretManager.exe'
$script:semVerPattern = '(0|[1-9][0-9]{0,8})\.(0|[1-9][0-9]{0,8})\.(0|[1-9][0-9]{0,8})'
$script:heldWindowsDigest = 'dc319bf42f211b1ec498b85d11d56c836fa4ae513bad31a598c505ba792da298'

function Get-ZapretAppReleasePage {
    param([int]$Page)

    $uri = "https://api.github.com/repos/$script:repository/releases?per_page=$script:releasePageSize&page=$Page"
    $headers = @{
        'User-Agent' = 'ZapretManager/1.0'
        'Accept' = 'application/vnd.github+json'
        'X-GitHub-Api-Version' = '2022-11-28'
    }
    $ProgressPreference = 'SilentlyContinue'
    $desktop = $PSVersionTable.PSEdition -eq 'Desktop'
    if ($desktop) {
        $previousProtocol = [Net.ServicePointManager]::SecurityProtocol
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    }

    try {
        $response = Invoke-RestMethod -Method Get -Uri $uri -Headers $headers -UseBasicParsing -MaximumRedirection 0 -TimeoutSec 12 -ErrorAction Stop
        if ($null -ne $response -and $response -isnot [array]) {
            throw 'GitHub вернул ответ, который не является списком релизов.'
        }
        foreach ($release in $response) { $release }
    } catch {
        $status = $null
        $responseProperty = $_.Exception.PSObject.Properties['Response']
        if ($null -ne $responseProperty -and $null -ne $responseProperty.Value) {
            $status = [int]$responseProperty.Value.StatusCode
        }
        if ($status -eq 404) {
            throw 'GitHub не нашёл публичный репозиторий rubotadatel/zapret-manager. Проверьте доступ к странице проекта.'
        }
        if ($status -in 403, 429) {
            throw 'GitHub отклонил запрос или ограничил частоту проверок. Повторите проверку позже.'
        }
        throw "Не удалось получить релизы Zapret Manager с GitHub. Проверьте соединение и повторите проверку. $($_.Exception.Message)"
    } finally {
        if ($desktop) { [Net.ServicePointManager]::SecurityProtocol = $previousProtocol }
    }
}

function Get-ZapretAppReleaseField {
    param($Item, [string]$Name)

    if ($null -eq $Item) { return }
    if ($Item -is [System.Collections.IDictionary]) { return $Item[$Name] }
    $property = $Item.PSObject.Properties[$Name]
    if ($null -ne $property) { return $property.Value }
}

function Get-ZapretAppUpdate {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$CurrentVersion
    )

    $current = $CurrentVersion.Trim()
    if ($current -cnotmatch "\Av?$($script:semVerPattern)\z") {
        throw 'Текущая версия Zapret Manager должна содержать три числа, например 1.2.3.'
    }
    $current = [version]$current.TrimStart('v')
    $best = $null
    $bestVersion = $null
    $releaseRoot = "https://github.com/$script:repository/releases"

    for ($page = 1; $page -le $script:maxReleasePages; $page++) {
        $releases = @(Get-ZapretAppReleasePage $page)
        foreach ($release in $releases) {
            $draft = Get-ZapretAppReleaseField $release 'draft'
            $prerelease = Get-ZapretAppReleaseField $release 'prerelease'
            if ($draft -isnot [bool] -or $draft -or $prerelease -isnot [bool] -or $prerelease) { continue }

            $tag = [string](Get-ZapretAppReleaseField $release 'tag_name')
            if ($tag -cnotmatch "\Av$($script:semVerPattern)\z") { continue }
            $version = [version]$tag.Substring(1)
            if ($null -ne $bestVersion -and $version -le $bestVersion) { continue }
            $releaseUrl = "$releaseRoot/tag/$tag"
            if ((Get-ZapretAppReleaseField $release 'html_url') -cne $releaseUrl) { continue }

            $expectedDownload = "$releaseRoot/download/$tag/$script:windowsAsset"
            foreach ($asset in @(Get-ZapretAppReleaseField $release 'assets')) {
                if ((Get-ZapretAppReleaseField $asset 'name') -cne $script:windowsAsset -or
                    (Get-ZapretAppReleaseField $asset 'state') -cne 'uploaded' -or
                    (Get-ZapretAppReleaseField $asset 'browser_download_url') -cne $expectedDownload) { continue }

                $sizeText = [string](Get-ZapretAppReleaseField $asset 'size')
                if ($sizeText -notmatch '\A[1-9][0-9]{0,8}\z') { continue }
                $size = [long]$sizeText
                if ($size -gt 200MB) { continue }
                $digest = [string](Get-ZapretAppReleaseField $asset 'digest')
                if ($digest -cnotmatch '\Asha256:[0-9a-fA-F]{64}\z') { continue }

                $bestVersion = $version
                $best = [pscustomobject]@{
                    CurrentVersion = $current.ToString()
                    Version = $version.ToString()
                    Tag = $tag
                    Url = $releaseUrl
                    AssetName = $script:windowsAsset
                    Size = $size
                    Sha256 = $digest.Substring(7).ToLowerInvariant()
                    Available = $version -gt $current
                }
                break
            }
        }
        if ($releases.Count -lt $script:releasePageSize) { break }
    }

    if ($null -eq $best) {
        throw 'В проверенных релизах GitHub нет стабильной сборки Windows с файлом ZapretManager.exe и контрольной суммой SHA‑256. Проверьте страницу Releases проекта.'
    }
    if ($best.Sha256 -ceq $script:heldWindowsDigest) {
        throw 'Windows-релиз v1.4.0 отложен для проверки из-за срабатывания Microsoft Defender.'
    }
    $best
}

Export-ModuleMember -Function Get-ZapretAppUpdate
