$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0
$root = Split-Path -Parent $PSScriptRoot
$module = Import-Module (Join-Path $root 'ZapretManager.Releases.psm1') -Force -PassThru
& $module {
    $script:endpoint = 'https://api.github.com/repos/Flowseal/zapret-discord-youtube/releases'
    function New-Metadata([string]$Tag, [switch]$Draft, [switch]$Preview) {
        $base = 'https://github.com/Flowseal/zapret-discord-youtube/releases'
        $name = "zapret-discord-youtube-$Tag.zip"
        [pscustomobject]@{
            tag_name = $Tag; html_url = "$base/tag/$Tag"; draft = $Draft.IsPresent; prerelease = $Preview.IsPresent
            published_at = '2026-12-03T11:34:31Z'
            assets = @([pscustomobject]@{ name = $name; browser_download_url = "$base/download/$Tag/$name"
                state = 'uploaded'; size = 12345; digest = 'sha256:' + ('a' * 64) })
        }
    }
    $script:latest = New-Metadata '2.0.0'
    $script:classic = New-Metadata '1.10.4'
    $script:recent = @($script:latest; New-Metadata '1.11.0' -Draft; New-Metadata '1.10.5' -Preview; $script:classic)
    $script:lookups = [Collections.Generic.List[string]]::new()
    function Invoke-FlowsealRequest([string]$Uri) {
        $script:lookups.Add($Uri)
        switch ($Uri) {
            "$script:endpoint/latest" { return $script:latest }
            "${script:endpoint}?per_page=50" { return $script:recent }
            "$script:endpoint/tags/2.0.0" { return $script:recent[0] }
            default { throw "Unexpected network request: $Uri" }
        }
    }

    $release = Get-FlowsealRelease -Product Zapret
    $arch = if ($env:PROCESSOR_ARCHITEW6432) { $env:PROCESSOR_ARCHITEW6432 } else { $env:PROCESSOR_ARCHITECTURE }
    if ($release.Tag -cne '1.10.4' -or $release.AssetName -cne 'zapret-discord-youtube-1.10.4.zip' -or
        $release.InstallSupported -ne ($arch -ne 'ARM64') -or $script:lookups.Count -ne 2) {
        throw 'A classic update must select the stable 1.x ZIP when the latest release uses zapret2.'
    }

    $script:lookups.Clear()
    $release = Get-FlowsealRelease -Product Zapret -Tag '2.0.0'
    if ($release.Tag -cne '2.0.0' -or $release.InstallSupported -or $release.Note -notlike '*Zapret 2*' -or
        $script:lookups.Count -ne 1 -or $script:lookups[0] -cne "$script:endpoint/tags/2.0.0") {
        throw 'An explicit 2.x tag must direct users to Zapret 2 without offering classic installation.'
    }

    $release = Get-FlowsealRelease -Product Zapret2
    if ($release.Product -cne 'Zapret2' -or $release.Tag -cne '2.0.0' -or $release.InstallSupported -ne ($arch -ne 'ARM64')) {
        throw 'Zapret 2 must accept the modern ZIP with a verified digest.'
    }

    $script:latest = $script:classic
    $script:lookups.Clear()
    $release = Get-FlowsealRelease -Product Zapret2
    if ($release.Tag -cne '2.0.0' -or $script:lookups.Count -ne 2) { throw 'Zapret 2 must not install a newer classic release.' }

    $script:lookups.Clear()
    $release = Get-FlowsealRelease -Product Zapret
    if ($release.Tag -cne '1.10.4' -or $script:lookups.Count -ne 1 -or $script:lookups[0] -cne "$script:endpoint/latest") {
        throw 'A compatible latest release must use a single lookup.'
    }
}
'PASS: latest 2.x, classic stable selection among drafts/prereleases, explicit incompatible tag and compatible latest.'
