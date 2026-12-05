[CmdletBinding(DefaultParameterSetName='Installed')]
param(
    [Parameter(Mandatory, ParameterSetName='Installed')][string]$InstallPath,
    [Parameter(Mandatory, ParameterSetName='Archive')][string]$UpstreamArchive,
    [string]$OutputPath
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
$manifest = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'offline-assets\OfflineAssets.json')) | ConvertFrom-Json
$asset = $manifest.Assets.Zapret2
if (-not $OutputPath) { $OutputPath = Join-Path $PSScriptRoot ('offline-assets\' + $asset.FileName) }
$output = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputPath)
$parent = [IO.Path]::GetDirectoryName($output)
$temp = Join-Path $parent ('.windows-payload-' + [guid]::NewGuid().ToString('N') + '.zip')
$sourceZip = $null
$sha = [Security.Cryptography.SHA256]::Create()
try {
    if ($PSCmdlet.ParameterSetName -eq 'Archive') {
        $inputPath = (Resolve-Path -LiteralPath $UpstreamArchive).ProviderPath
        if ((Get-FileHash -LiteralPath $inputPath -Algorithm SHA256).Hash -ine $asset.UpstreamSha256) { throw 'Wrong upstream zapret2 archive SHA-256.' }
        $sourceZip = [IO.Compression.ZipFile]::OpenRead($inputPath)
    } else {
        $InstallPath = (Resolve-Path -LiteralPath $InstallPath).ProviderPath
    }

    $inventory = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'FlowsealZapret2.json')) | ConvertFrom-Json
    if ($inventory.Version -cne $asset.Version) { throw 'Flowseal file inventory version mismatch.' }
    $hashes = $inventory.Files.PSObject.Properties
    $stream = [IO.File]::Open($temp, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
    try {
        $zip = [IO.Compression.ZipArchive]::new($stream, [IO.Compression.ZipArchiveMode]::Create, $true)
        try {
            # Keep the entry order, timestamp and compression level fixed for Windows PowerShell 5.1.
            foreach ($descriptor in $hashes) {
                $name = $descriptor.Name
                if ($sourceZip) {
                    $upstreamName = "zapret-discord-youtube-$($asset.Tag)/$name"
                    $entry = $sourceZip.GetEntry($upstreamName)
                    if ($null -eq $entry -or $entry.Length -gt 16MB) { throw "Unexpected upstream entry: $upstreamName" }
                    $inputStream = $entry.Open()
                } else {
                    $file = Get-Item -LiteralPath (Join-Path $InstallPath $name) -Force
                    if ($file -isnot [IO.FileInfo] -or $file.Length -gt 16MB) { throw "Unexpected installed file: $name" }
                    $inputStream = $file.OpenRead()
                }
                try {
                    $bytes = [IO.MemoryStream]::new()
                    try {
                        $inputStream.CopyTo($bytes)
                        $bytes.Position = 0
                        $digest = [BitConverter]::ToString($sha.ComputeHash($bytes)).Replace('-', '')
                        if ($digest -ine $descriptor.Value) { throw "Invalid upstream SHA-256 for $name." }
                        $entry = $zip.CreateEntry($name, [IO.Compression.CompressionLevel]::NoCompression)
                        $entry.LastWriteTime = [DateTimeOffset]::new(2000, 1, 1, 0, 0, 0, [TimeSpan]::Zero)
                        $target = $entry.Open()
                        try { $bytes.Position = 0; $bytes.CopyTo($target) } finally { $target.Dispose() }
                    } finally { $bytes.Dispose() }
                } finally { $inputStream.Dispose() }
            }
        } finally { $zip.Dispose() }
    } finally { $stream.Dispose() }

    $generated = (Get-FileHash -LiteralPath $temp -Algorithm SHA256).Hash
    if ($generated -ine $asset.Sha256 -or [IO.FileInfo]::new($temp).Length -ne [long]$asset.Size) {
        throw "Generated Windows package differs from the manifest (actual size $([IO.FileInfo]::new($temp).Length), SHA-256 $generated)."
    }
    if ([IO.File]::Exists($output)) {
        if ((Get-FileHash -LiteralPath $output -Algorithm SHA256).Hash -ine $generated) { throw "Another file already exists at $output." }
    } else {
        [IO.File]::Move($temp, $output)
    }
    Write-Verbose "Windows package: $output ($generated)"
} finally {
    if ($sourceZip) { $sourceZip.Dispose() }
    $sha.Dispose()
    if ([IO.File]::Exists($temp)) { [IO.File]::Delete($temp) }
}
