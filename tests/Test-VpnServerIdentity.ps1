$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0
$project = Split-Path $PSScriptRoot -Parent
$profiles = Import-Module (Join-Path $project 'ZapretManager.VpnProfiles.psm1') -PassThru -Force
$base = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
$dir = [IO.Directory]::CreateDirectory((Join-Path $base ('vpn-identity-' + [guid]::NewGuid().ToString('N'))))
function New-TestServer($Id, $Name, $Outbound) {
    [pscustomobject]@{ Id=($Id * 64); Name=$Name; Protocol='trojan'; Outbound=$Outbound }
}
try {
    & $profiles {
        param($store)
        $script:identityTestPath = $store
        function script:Get-VpnStorePath { $script:identityTestPath }
        function script:Convert-VpnSecret { param($Value,$Id,$Kind,[switch]$Decrypt) $Value }
    } (Join-Path $dir.FullName 'test.json')
    $profile = Add-ZapretVpnProfile -Name 'Fixture' -Link 'https://example.org/subscription'
    $a = [ordered]@{type='trojan';server='example.org';server_port=443;password='Alpha';tls=@{enabled=$true;alpn=@('h2','http/1.1')}}
    $b = [ordered]@{tls=[ordered]@{alpn=@('h2','http/1.1');enabled=$true};password='Alpha';server_port=443;server='example.org';type='trojan'}
    $old = @((New-TestServer b 'Keep' $a), (New-TestServer a 'Alias' $a))
    Save-ZapretVpnServers $profile.Id $old
    $changed = @{} + $b
    $changed.password = 'alpha'
    $new = @((New-TestServer c 'Renamed' $b), (New-TestServer d 'Keep' $b),
        (New-TestServer e 'Keep' $b), (New-TestServer a 'Different login' $changed))
    Save-ZapretVpnServers $profile.Id $new
    $stored = @(Get-ZapretVpnServers $profile.Id)
    if ($stored.Count -ne 4 -or $stored[0].Id -cne $old[1].Id -or $stored[1].Id -cne $old[0].Id -or
        $stored[2].Id -cne $new[2].Id -or $stored[3].Id -in $old.Id -or @($stored.Id | Sort-Object -Unique).Count -ne 4) {
        throw 'Reordered keys, aliases or changed credentials caused an identity collision.'
    }
    $reversed = @{} + $b
    $reversed.tls = @{enabled=$true;alpn=@('http/1.1','h2')}
    Save-ZapretVpnServers $profile.Id @((New-TestServer f 'Keep' $reversed))
    if ((Get-ZapretVpnServers $profile.Id).Id -cne ('f' * 64)) { throw 'Array order was ignored.' }
    'PASS: reordered nested JSON, renamed aliases, extra duplicates, changed secrets, wrong incoming ID and ordered arrays.'
} finally {
    if ($dir.Parent.FullName -ieq $base -and $dir.Name -match '^vpn-identity-[0-9a-f]{32}$' -and
        -not ($dir.Attributes -band [IO.FileAttributes]::ReparsePoint)) { Remove-Item -LiteralPath $dir.FullName -Recurse -Force }
}
