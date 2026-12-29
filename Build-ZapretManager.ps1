[CmdletBinding()]
param(
    [string]$OutputPath,
    [switch]$Force
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
if (-not $PSBoundParameters.ContainsKey('OutputPath')) {
    $OutputPath = Join-Path $PSScriptRoot 'dist\ZapretManager.exe'
}

$sources = @(
    'MainWindow.xaml'
    'ZapretManager.ico'
    'Start-ZapretManager.ps1'
    'Invoke-ZapretManagerAction.ps1'
    'Invoke-ZapretManagerOperations.ps1'
    'Measure-ZapretProfiles.ps1'
    'Invoke-ZapretAutotune.ps1'
    'Invoke-ZapretAutotuneCheck.ps1'
    'ZapretManager.AutotuneBridge.psm1'
    'ZapretManager.AutotuneUi.psm1'
    'ZapretManager.ProfileComposition.psm1'
    'ZapretManager.YouTube.psm1'
    'ZapretManager.Components.psm1'
    'ZapretManager.Core.psm1'
    'ZapretManager.Network.psm1'
    'ZapretManager.Profiles.psm1'
    'ZapretManager.Releases.psm1'
    'ZapretManager.AppUpdates.psm1'
    'ZapretManager.WorkerFiles.psm1'
    'ZapretManager.Preferences.psm1'
    'ZapretManager.Theme.psm1'
    'ZapretManager.FileManagement.psm1'
    'ZapretManager.Service.psm1'
    'ZapretManager.ServiceSettings.psm1'
    'ZapretManager.SiteMonitor.psm1'
    'ZapretManager.SiteMonitorUi.psm1'
    'ZapretManager.VpnConfig.psm1'
    'ZapretManager.VpnEngine.psm1'
    'ZapretManager.VpnUrlLatency.psm1'
    'ZapretManager.VpnLocations.psm1'
    'VpnFlags.json'
    'ZapretManager.VpnProfiles.psm1'
    'ZapretManager.VpnXray.psm1'
    'ZapretManager.VpnYaml.psm1'
    'YamlDotNet.dll'
    'ZapretManager.Offline.psm1'
    'ZapretManager.Zapret2.psm1'
    'FlowsealZapret2.json'
)

$offlineDirectory = Join-Path $PSScriptRoot 'offline-assets'
$manifestPath = Join-Path $offlineDirectory 'OfflineAssets.json'
$noticesPath = Join-Path $offlineDirectory 'ThirdPartyNotices.txt'
$yamlNoticesPath = Join-Path $PSScriptRoot 'YamlDotNet.NOTICE.txt'
$manifest = Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
$products = @('Zapret', 'Zapret2', 'TgWsProxy', 'SingBox', 'Xray')
if ($manifest.SchemaVersion -ne 1 -or $null -eq $manifest.Assets -or
    @($manifest.Assets.PSObject.Properties).Count -ne $products.Count) {
    throw 'The offline asset manifest has an unexpected format.'
}

$assets = @(
    foreach ($product in $products) {
        $property = $manifest.Assets.PSObject.Properties[$product]
        if ($null -eq $property) { throw "Missing manifest entry for $product." }
        $asset = $property.Value
        if ($asset.FileName -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,127}\.(zip|exe)$' -or
            $asset.Sha256 -notmatch '^[0-9A-Fa-f]{64}$' -or
            $asset.Tag -notmatch '^[A-Za-z0-9][A-Za-z0-9._+-]{0,79}$') {
            throw "Invalid filename, digest or tag in the offline manifest for $product."
        }
        $payloadPath = Join-Path $offlineDirectory $asset.FileName
        if ($product -eq 'Zapret2' -and -not [IO.File]::Exists($payloadPath)) {
            $upstream = Join-Path $offlineDirectory $asset.UpstreamFileName
            if (-not [IO.File]::Exists($upstream)) {
                throw 'Prepare offline-assets with New-Zapret2WindowsPackage.ps1 using a verified Windows installation or the official source archive.'
            }
            & (Join-Path $PSScriptRoot 'New-Zapret2WindowsPackage.ps1') -UpstreamArchive $upstream
        }
        $payload = Get-Item -LiteralPath $payloadPath -Force
        $size = [long]$asset.Size
        if ($payload -isnot [IO.FileInfo] -or ($payload.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
            $size -le 0 -or $payload.Length -ne $size -or
            (Get-FileHash -LiteralPath $payload.FullName -Algorithm SHA256).Hash -ine $asset.Sha256) {
            throw "The offline asset for $product does not match the expected size or SHA-256."
        }
        [pscustomobject]@{ Product = $product; Path = $payload.FullName; Size = $size; Sha256 = $asset.Sha256; Tag = $asset.Tag }
    }
)

$compilerRoot = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319'
if (-not [IO.File]::Exists((Join-Path $compilerRoot 'csc.exe'))) {
    $compilerRoot = Join-Path $env:WINDIR 'Microsoft.NET\Framework\v4.0.30319'
}
$compiler = Join-Path $compilerRoot 'csc.exe'
if (-not [IO.File]::Exists($compiler)) {
    throw 'The Windows .NET Framework C# compiler was not found.'
}

$automationRoot = Join-Path $env:WINDIR 'Microsoft.NET\assembly\GAC_MSIL\System.Management.Automation'
$automation = Join-Path $automationRoot 'v4.0_3.0.0.0__31bf3856ad364e35\System.Management.Automation.dll'
if (-not [IO.File]::Exists($automation)) {
    throw 'The Windows PowerShell automation assembly was not found.'
}

$output = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputPath)
if ([IO.Path]::GetExtension($output) -ine '.exe') {
    throw 'The output filename must have the .exe extension.'
}
if ([IO.File]::Exists($output) -and -not $Force) {
    throw "Output exists. Use -Force to replace it. $output"
}
$outputDirectory = Split-Path -Parent $output
$null = [IO.Directory]::CreateDirectory($outputDirectory)

Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
$buildId = [guid]::NewGuid().ToString('N')
$archivePath = Join-Path $outputDirectory ('.ZapretManager-' + $buildId + '.zip')
$temporaryExe = Join-Path $outputDirectory ('.ZapretManager-' + $buildId + '.exe')
$response = Join-Path $outputDirectory ('.ZapretManager-' + $buildId + '.rsp')
$assetTable = Join-Path $outputDirectory ('.ZapretManager-' + $buildId + '.cs')
try {
    $stream = [IO.File]::Open($archivePath, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write)
    try {
        $archive = [IO.Compression.ZipArchive]::new($stream, [IO.Compression.ZipArchiveMode]::Create, $true)
        try {
            $entries = @(
                foreach ($file in $sources) {
                    [pscustomobject]@{ Name = $file; Path = Join-Path $PSScriptRoot $file }
                }
                [pscustomobject]@{ Name = 'OfflineAssets.json'; Path = $manifestPath }
                [pscustomobject]@{ Name = 'ThirdPartyNotices.txt'; Path = $noticesPath }
            )
            foreach ($file in $entries) {
                $entry = $archive.CreateEntry($file.Name, [IO.Compression.CompressionLevel]::Optimal)
                $entry.LastWriteTime = [DateTimeOffset]::new(2000, 1, 1, 0, 0, 0, [TimeSpan]::Zero)
                $input = [IO.File]::OpenRead($file.Path)
                try {
                    $target = $entry.Open()
                    try {
                        $input.CopyTo($target)
                        if ($file.Name -eq 'ThirdPartyNotices.txt') {
                            $yamlNotices = [Text.Encoding]::UTF8.GetBytes("`r`n`r`n" + [IO.File]::ReadAllText($yamlNoticesPath))
                            $target.Write($yamlNotices, 0, $yamlNotices.Length)
                            $flagLicense = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'FlagIcons.NOTICE.txt'))
                            $flagNotices = [Text.Encoding]::UTF8.GetBytes([Environment]::NewLine * 2 + $flagLicense)
                            $target.Write($flagNotices, 0, $flagNotices.Length)
                        }
                    } finally { $target.Dispose() }
                } finally {
                    $input.Dispose()
                }
            }
        } finally {
            $archive.Dispose()
        }
    } finally {
        $stream.Dispose()
    }

    $generated = @(
        'using System;'
        'using System.Collections.Generic;'
        'internal static partial class Launcher'
        '{'
        '    private static readonly Dictionary<string, OfflineAsset> EmbeddedAssets ='
        '        new Dictionary<string, OfflineAsset>(StringComparer.Ordinal)'
        '        {'
        foreach ($asset in $assets) {
            '            {{ "{0}", new OfflineAsset({1}L, "{2}", "{3}") }},' -f $asset.Product,
                $asset.Size.ToString([Globalization.CultureInfo]::InvariantCulture), $asset.Sha256, $asset.Tag
        }
        '        };'
        '}'
    )
    [IO.File]::WriteAllLines($assetTable, $generated, [Text.UTF8Encoding]::new($true))

    $options = @(
        '/nologo'
        '/target:winexe'
        '/platform:anycpu'
        '/optimize+'
        '/codepage:65001'
        ('/out:"{0}"' -f $temporaryExe)
        ('/win32icon:"{0}"' -f (Join-Path $PSScriptRoot 'ZapretManager.ico'))
        ('/reference:"{0}"' -f $automation)
        ('/reference:"{0}"' -f (Join-Path $compilerRoot 'System.IO.Compression.dll'))
        ('/resource:"{0}",ZapretManager.Bundle.zip' -f $archivePath)
        foreach ($asset in $assets) {
            '/resource:"{0}",ZapretManager.Offline.{1}' -f $asset.Path, $asset.Product
        }
        ('"{0}"' -f (Join-Path $PSScriptRoot 'Launcher.cs'))
        ('"{0}"' -f (Join-Path $PSScriptRoot 'DesktopLaunch.cs'))
        ('"{0}"' -f (Join-Path $PSScriptRoot 'AdminSession.cs'))
        ('"{0}"' -f (Join-Path $PSScriptRoot 'AppUpdateController.cs'))
        ('"{0}"' -f (Join-Path $PSScriptRoot 'AppUpdateDownload.cs'))
        ('"{0}"' -f (Join-Path $PSScriptRoot 'AppUpdateApply.cs'))
        ('"{0}"' -f $assetTable)
    )
    [IO.File]::WriteAllLines($response, $options, [Text.UTF8Encoding]::new($true))
    & $compiler "@$response"
    if ($LASTEXITCODE -ne 0 -or -not [IO.File]::Exists($temporaryExe)) {
        throw "Failed to compile Zapret Manager. Compiler exit code: $LASTEXITCODE"
    }

    if ([IO.File]::Exists($output)) {
        if (-not $Force) { throw "Output appeared during the build. $output" }
        [IO.File]::Replace($temporaryExe, $output, [NullString]::Value)
    } else {
        [IO.File]::Move($temporaryExe, $output)
    }

    $hash = Get-FileHash -LiteralPath $output -Algorithm SHA256
    [pscustomobject]@{ Path = $output; Size = (Get-Item -LiteralPath $output).Length; SHA256 = $hash.Hash }
} finally {
    foreach ($file in @($archivePath, $temporaryExe, $response, $assetTable)) {
        if ([IO.File]::Exists($file)) { [IO.File]::Delete($file) }
    }
}
