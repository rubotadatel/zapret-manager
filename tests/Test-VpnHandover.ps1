$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0
$project = Split-Path $PSScriptRoot -Parent
$engine = Import-Module (Join-Path $project 'ZapretManager.VpnEngine.psm1') -PassThru -Force
. (Join-Path $PSScriptRoot 'VpnRoutingFixture.ps1')
Add-Type -AssemblyName System.IO.Compression.FileSystem
$base = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
$folder = [IO.Directory]::CreateDirectory((Join-Path $base ('vpn-switch-' + [guid]::NewGuid().ToString('N'))))
try {
    $assets = [IO.File]::ReadAllText((Join-Path $project 'offline-assets/OfflineAssets.json')) | ConvertFrom-Json
    $binaries = @{}
    foreach ($core in 'SingBox','Xray') {
        $spec = & $engine { param($name) Get-VpnEngineSpec $name } $core
        $zip = Join-Path (Join-Path $project 'offline-assets') $assets.Assets.$core.FileName
        if ((Get-FileHash $zip).Hash -ine $spec.Digest) { throw "Unexpected $core archive." }
        $target = Join-Path $folder.FullName $spec.Folder
        [void][IO.Directory]::CreateDirectory($target)
        $binaries[$core] = Join-Path $target $spec.Binary
        $archive = [IO.Compression.ZipFile]::OpenRead($zip)
        try {
            foreach ($name in $spec.Files) {
                [IO.Compression.ZipFileExtensions]::ExtractToFile($archive.GetEntry($spec.Prefix + $name), (Join-Path $target $name))
            }
        } finally { $archive.Dispose() }
    }

    & $engine {
        param($root,$bins)
        Initialize-VpnSwitchTransport
        function Install-VpnEngine { param($Root,$Core) $bins[$Core] }
        function Get-VpnEngineRoot { $root }
        $control = New-VpnSlotControl
        $routerConfig = New-VpnRouterConfiguration $root $control $null
        $validator = Invoke-VpnCoreInput $bins.SingBox check $routerConfig SingBox
        try {
            if (-not $validator.WaitForExit(8000) -or $validator.ExitCode -ne 0) { throw 'Invalid system TUN configuration.' }
        } finally { if (-not $validator.HasExited) { $validator.Kill() }; $validator.Dispose() }
        if ($routerConfig.route.rules[0].process_path.Count -ne 2) { throw 'Missing control-plane route.' }
        # Replace only TUN ingress and actual remote endpoints. Both native
        # daemons, authenticated switching and encrypted local hops stay real.
        $port = [VpnRoutingFixture]::FreePort()
        $routerConfig.inbounds = @(@{type='socks';tag='test';listen='127.0.0.1';listen_port=$port;users=@(@{username='local';password='test'})})
        $left = [VpnRoutingFixture]::new('first')
        $right = [VpnRoutingFixture]::new('second')
        $profile = [guid]::NewGuid()
        $sing = @{ type='http'; server='127.0.0.1'; server_port=$left.Port }
        $xray = @{type='vless';server='192.0.2.10';server_port=443;uuid=[guid]::NewGuid().ToString('D');tls=@{enabled=$true;server_name='example.org'};transport=@{type='xhttp'}}
        $original = (Get-Command New-VpnUplinkConfiguration).ScriptBlock
        function New-VpnUplinkConfiguration {
            param($Outbound,$Slot,$ProbePort,$Password)
            $candidate = & $original $Outbound $Slot $ProbePort $Password
            if ($candidate.Core -ceq 'Xray') {
                $candidate.Configuration.outbounds = @(@{tag='vpn';protocol='http';settings=@{servers=@(@{address='127.0.0.1';port=$right.Port})}})
            }
            $candidate
        }
        function Measure-VpnUplink {
            param($Root,$Uplink,$Url)
            if ($reject) { throw 'Candidate offline.' }
            12
        }
        function Assert-LocalTraffic {
            param([string]$Expected)
            $curl = [Diagnostics.ProcessStartInfo]::new('curl.exe')
            $curl.Arguments = "--silent --show-error --max-time 4 --noproxy """" --socks5 127.0.0.1:$port --proxy-user local:test http://127.0.0.1:$($left.Port)/"
            $curl.UseShellExecute = $false
            $curl.CreateNoWindow = $true
            $curl.RedirectStandardOutput = $true
            $curl.RedirectStandardError = $true
            $process = [Diagnostics.Process]::Start($curl)
            try {
                if (-not $process.WaitForExit(7000)) { $process.Kill(); throw 'Loopback client timed out.' }
                $text = $process.StandardOutput.ReadToEnd()
                if ($text -cne $Expected) { throw "Expected $Expected, got $text. $($process.StandardError.ReadToEnd())" }
            } finally { $process.Dispose() }
        }
        $router = $uplink = $null
        $state = Join-Path $root 'connection.json'
        try {
            Set-VpnEngineJson (Join-Path $root 'selector.json') $control
            $uplink = Start-VpnUplink $root $control left $sing
            $router = Invoke-VpnCoreInput $bins.SingBox run $routerConfig SingBox
            if ((Get-VpnSelectedSlot $router $control) -cne 'left') { throw 'Expected first slot.' }
            $instance = [ZapretManager.VpnProcess]::Get($router.Id)
            Set-VpnEngineJson $state @{
                ProcessId=$router.Id; Creation=[string]$instance.Creation; Core='SingBox'; EngineVersion=$script:engineVersion
                Uplink=$uplink; ProfileId=$profile.ToString('N'); ServerName='one'; ServerId='one'
            }
            Assert-LocalTraffic first
            $reject = $true
            $refused = $false
            try { Switch-ManagedVpnUplink $root (Get-ManagedVpnRecord) $profile two two $xray }
            catch { if ($_.Exception.Message -notlike '*HTTPS*') { throw }; $refused=$true }
            if (-not $refused -or (Get-ZapretManagedVpnState).ServerId -cne 'one') { throw 'Failed candidate displaced current connection.' }
            Assert-LocalTraffic first
            $reject = $false
            Switch-ManagedVpnUplink $root (Get-ManagedVpnRecord) $profile two two $xray
            Assert-LocalTraffic second
            if ((Get-ZapretManagedVpnState).EngineName -cne 'Xray') { throw 'Wrong active transport.' }
            Switch-ManagedVpnUplink $root (Get-ManagedVpnRecord) $profile three three $sing
            Assert-LocalTraffic first
            $active = Get-ManagedVpnRecord
            if ($active.Record.ProcessId -ne $router.Id -or $active.Record.ServerId -cne 'three' -or $router.HasExited) { throw 'Router restarted or metadata stale.' }
            $legacy = [pscustomobject]@{Record=[pscustomobject]@{ProcessId=$router.Id}}
            try { Switch-ManagedVpnUplink $root $legacy $profile legacy legacy $sing; throw 'Legacy TUN should require a one-time reconnect.' }
            catch { if ($_.Exception.Message -notlike '*прежней версией*') { throw } }
            'PASS: live sing-box selector, encrypted sing-box and Xray loopback routing, failed candidate, A/B/A switch, stable router PID and legacy tunnel.'
        } finally {
            if ($router) { if (-not $router.HasExited) { $router.Kill(); $null=$router.WaitForExit(5000) }; $router.Dispose() }
            Stop-SavedVpnUplinks $root (Get-VpnEngineJson $state)
            Stop-VpnUplink $root $uplink
            $left.Dispose()
            $right.Dispose()
        }
    } $folder.FullName $binaries
} finally {
    if ($folder.Parent.FullName -ieq $base -and $folder.Name -match '^vpn-switch-[0-9a-f]{32}$' -and
        -not ($folder.Attributes -band [IO.FileAttributes]::ReparsePoint)) { Remove-Item -LiteralPath $folder.FullName -Recurse -Force }
}
