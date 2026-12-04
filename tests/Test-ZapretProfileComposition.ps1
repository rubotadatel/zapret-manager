$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0
$project = Split-Path $PSScriptRoot -Parent
Import-Module (Join-Path $project 'ZapretManager.Profiles.psm1') -Force
Import-Module (Join-Path $project 'ZapretManager.ProfileComposition.psm1') -Force
Add-Type -AssemblyName System.IO.Compression.FileSystem
$tempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
$scratch = [IO.Path]::Combine($tempRoot, 'zapret-compose-' + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($scratch)
try {
    $archive = Join-Path $project 'offline-assets\zapret-discord-youtube-1.10.4.zip'
    [IO.Compression.ZipFile]::ExtractToDirectory($archive,$scratch)
    $install = Join-Path $scratch 'zapret-discord-youtube-1.10.4'
    foreach ($list in 'list-general-user','list-exclude-user','ipset-exclude-user') {
        [IO.File]::WriteAllText((Join-Path $install "lists\$list.txt"), '')
    }

    $base = 'general.bat'
    $donor = 'general (ALT13).bat'
    $composed = New-ZapretComposedProfile $install $base $donor
    if (-not $composed.Supported) { throw $composed.Reason }
    if (-not $composed.Text.StartsWith('@exit /b') -or -not $composed.Text.Contains('%GameFilterUDP%')) {
        throw 'Portable data-only representation was lost.'
    }
    $path = Join-Path $install $composed.ProfileName
    [IO.File]::WriteAllText($path, $composed.Text)
    $baseGroups = (Read-ZapretProfileArguments $install $base) -split ' --new '
    $donorGroups = (Read-ZapretProfileArguments $install $donor) -split ' --new '
    $groups = (Read-ZapretProfileArguments $install $composed.ProfileName) -split ' --new '
    if ($groups.Count -ne $baseGroups.Count -or $baseGroups[1] -ceq $donorGroups[1]) { throw 'Unexpected fixture.' }
    $baseGroups[1] = $donorGroups[1]
    if (($groups -join ' --new ') -cne ($baseGroups -join ' --new ')) { throw 'Unexpected profile modification.' }

    $source = [IO.File]::ReadAllText((Join-Path $install $donor))
    $negative = [ordered]@{
        'shadow.bat' = $source.Replace('--filter-udp=443 ', '--filter-udp=443,50000 ')
        'partial.bat' = $source.Replace('--wf-udp=443,19294-19344,50000-50100,', '--wf-udp=443,')
        'no-generation-mixing.bat' = $source.Replace('winws.exe','winws2.exe')
        'global.bat' = $source.Replace('--wf-tcp=', '--wf-filter-lan=1 --wf-tcp=')
    }
    foreach ($name in $negative.Keys) {
        [IO.File]::WriteAllText((Join-Path $install $name),$negative[$name])
    }
    foreach ($name in @($negative.Keys) + @('general (EXP).bat', $base)) {
        $refused = New-ZapretComposedProfile $install $base $name
        if ($refused.Supported -or -not $refused.Reason -or $refused.Text) { throw "Expected a reason for rejecting $name." }
    }
    'PASS: original capture filters and non-voice blocks, portable output, shared or shadowed rules, unsupported engine, duplicate.'
} finally {
    $target = [IO.Path]::GetFullPath($scratch)
    if ([IO.Path]::GetDirectoryName($target) -ieq $tempRoot -and
        [IO.Path]::GetFileName($target) -match '^zapret-compose-[0-9a-f]{32}$') {
        Remove-Item -LiteralPath $target -Recurse -Force
    }
}
