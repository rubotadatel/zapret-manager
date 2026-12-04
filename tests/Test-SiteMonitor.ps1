# Uses an isolated settings file and a loopback-only HTTP server.
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path (Split-Path -Parent $PSScriptRoot) 'ZapretManager.SiteMonitor.psm1') -Force

function Assert-True([bool]$Condition, [string]$Message) {
    if (-not $Condition) { throw $Message }
}
function Assert-Throws([scriptblock]$Action, [string]$Message) {
    try { $null = & $Action } catch { return }
    throw $Message
}

$path = Join-Path ([IO.Path]::GetTempPath()) ('zm-monitor-' + [guid]::NewGuid().ToString('N') + '.json')
try {
    $defaults = @(Get-ZapretMonitorSites -Path $path)
    Assert-True ($defaults.Count -eq 4 -and ($defaults.Name -join ',') -ceq 'Google,Яндекс,AWS,Cloudflare') 'Defaults missing.'
    $site = Add-ZapretMonitorSite 'EXAMPLE.ORG:443/test#part' -Path $path
    Assert-True ($site.IsCustom -and $site.Url -ceq 'https://example.org/test') 'Normalization failed.'
    Assert-Throws { Add-ZapretMonitorSite 'https://example.org/test#other' -Path $path } 'Duplicate allowed.'
    Assert-Throws { Add-ZapretMonitorSite $defaults[0].Url -Path $path } 'Duplicate of default allowed.'
    Assert-Throws { Remove-ZapretMonitorSite $defaults[0].Url -Path $path } 'Built-in deleted.'
    foreach ($bad in 'ftp://example.org', 'http:example.org', 'http://name:pwd@example.org', 'https://@example.org', 'https://', 'file:///x', '://bad') {
        Assert-Throws { Add-ZapretMonitorSite $bad -Path $path } "Invalid URL accepted: $bad"
    }
    $case = Add-ZapretMonitorSite 'https://example.org/Test?region=z' -Path $path
    $idn = Add-ZapretMonitorSite 'https://пример.рф/' -Path $path
    Assert-True ($idn.Url -ceq 'https://xn--e1afmkfd.xn--p1ai/') 'IDN not canonicalized.'
    $v6 = Add-ZapretMonitorSite 'http://[::1]:8080/' -Path $path
    Assert-True ($v6.Url -ceq ([uri]'http://[::1]:8080/').AbsoluteUri) 'IPv6 normalization failed.'
    Assert-True (@(Get-ZapretMonitorSites -Path $path).Count -eq 8) 'Persistent settings did not round trip.'
    foreach ($entry in @($case, $site, $idn, $v6)) { Remove-ZapretMonitorSite $entry.Url -Path $path }
    Assert-True (@(Get-ZapretMonitorSites -Path $path).Count -eq 4) 'Removed sites persisted.'
    [IO.File]::WriteAllText($path, '{')
    Assert-Throws { Add-ZapretMonitorSite 'example.org' -Path $path } 'Corrupt store was overwritten.'
    Assert-True ([IO.File]::ReadAllText($path) -ceq '{') 'Damaged store changed.'
    Assert-True (@(Get-ZapretMonitorSites -DefaultsOnly -Path $path).Count -eq 4) 'Default-only fallback failed.'
} finally {
    if ([IO.File]::Exists($path)) { [IO.File]::Delete($path) }
}

# The first response has a large, absent body. Success must only wait for headers.
# Both header requests must reach the listener before it sends either response.
$listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
$listener.Start()
$origin = 'http://127.0.0.1:' + $listener.LocalEndpoint.Port
$worker = [powershell]::Create()
$release = [Threading.ManualResetEvent]::new($false)
$serve = {
    param($Listener, $Release)
    $ErrorActionPreference = 'Stop'
    function Receive-FixtureClient {
        $clock = [Diagnostics.Stopwatch]::StartNew()
        while (-not $Listener.Pending()) {
            if ($Release.WaitOne(10) -or $clock.ElapsedMilliseconds -gt 6000) {
                throw 'Loopback fixture did not receive a request in time.'
            }
        }
        $Listener.AcceptTcpClient()
    }
    $connections = @()
    try {
        $responses = @{}
        for ($i=0; $i -lt 2; $i++) {
            $socket = Receive-FixtureClient
            $connections += $socket
            $socket.ReceiveTimeout = 5000
            $stream = $socket.GetStream()
            $reader = [IO.StreamReader]::new($stream)
            $request = $reader.ReadLine()
            while ($reader.ReadLine()) {}
            $target = $request.Split(' ')[1]
            if ($target -eq '/headers') {
                $responses[$target] = @($stream, '200 OK', 'Content-Length: 2000000')
            } elseif ($target -eq '/error') {
                $responses[$target] = @($stream, '503 Service Unavailable', 'Content-Length: 0')
            } else { throw "Unexpected request $request" }
        }
        foreach ($r in $responses.Values) {
            $data = [Text.Encoding]::ASCII.GetBytes(("HTTP/1.1 {0}{2}{1}{2}Connection: close{2}{2}" -f $r[1],$r[2],"`r`n"))
            $r[0].Write($data, 0, $data.Length)
        }
        $socket = Receive-FixtureClient
        $connections += $socket
        $stream = $socket.GetStream()
        $socket.ReceiveTimeout = 5000
        $reader = [IO.StreamReader]::new($stream)
        if ($reader.ReadLine() -notlike 'GET /redirect *') { throw 'Unexpected redirect fixture request.' }
        while ($reader.ReadLine()) {}
        $data = [Text.Encoding]::ASCII.GetBytes("HTTP/1.1 302 Found`r`nLocation: /other`r`nContent-Length: 0`r`nConnection: close`r`n`r`n")
        $stream.Write($data, 0, $data.Length)
        $null = $Release.WaitOne(10000)
    } finally {
        foreach ($item in $connections) { $item.Dispose() }
    }
}
$webProxy = [Net.WebRequest]::DefaultWebProxy
$emptyProxy = [Net.WebProxy]::new()
$netCore = $PSVersionTable.PSVersion.Major -gt 5
try {
    [Net.WebRequest]::DefaultWebProxy = $emptyProxy
    if ($netCore) {
        $coreProxy = [Net.Http.HttpClient]::DefaultProxy
        [Net.Http.HttpClient]::DefaultProxy = $emptyProxy
    }
    $null = $worker.AddScript($serve.ToString()).AddArgument($listener).AddArgument($release)
    $handle = $worker.BeginInvoke()
    $inputs = @([pscustomobject]@{Url = "$origin/headers"}, [pscustomobject]@{Url = "$origin/error"})
    $first = @(Measure-ZapretMonitorSites -Sites $inputs -TimeoutMs 3500)
    Assert-True ($first.Count -eq 2) 'Incomplete result set.'
    Assert-True ($first[0].StatusCode -eq 200 -and $first[0].LatencyMs -gt 0 -and -not $first[0].Error) ("Did not measure response headers: {0} {1}" -f $first[0].StatusCode,$first[0].Error)
    Assert-True ($first[0].TimeUtc.Kind -eq 'Utc') 'Sample missing timestamp.'
    Assert-True ($first[1].StatusCode -eq 503 -and $null -eq $first[1].LatencyMs -and $first[1].Error) 'HTTP failure plotted as successful.'
    $redirect = Measure-ZapretMonitorSites -Sites @([pscustomobject]@{Url = "$origin/redirect"}) -TimeoutMs 2500
    Assert-True ($redirect.StatusCode -eq 302 -and $redirect.LatencyMs -gt 0) 'Redirect handling failed.'
    $stall = @([pscustomobject]@{Url = "$origin/stall"})
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $timeout = Measure-ZapretMonitorSites -Sites $stall -TimeoutMs 180
    Assert-True ($clock.ElapsedMilliseconds -lt 2000 -and $timeout.Error -ceq 'Тайм-аут' -and $null -eq $timeout.LatencyMs) 'Deadline handling failed.'
    $cancel = [Threading.CancellationTokenSource]::new()
    try {
        $cancel.CancelAfter(150)
        $clock.Restart()
        $cancelled = @(Measure-ZapretMonitorSites -Sites $stall -TimeoutMs 5000 -CancellationToken $cancel.Token)
        Assert-True ($clock.ElapsedMilliseconds -lt 2000 -and $cancelled.Count -eq 0) 'Cancellation failed.'
    } finally { $cancel.Dispose() }
    $null = $release.Set()
    $null = $worker.EndInvoke($handle)
    if ($worker.HadErrors) { throw ($worker.Streams.Error | Out-String) }
} finally {
    $null = $release.Set()
    $listener.Stop()
    $worker.Dispose()
    $release.Dispose()
    [Net.WebRequest]::DefaultWebProxy = $webProxy
    if ($netCore -and $null -ne $coreProxy) { [Net.Http.HttpClient]::DefaultProxy = $coreProxy }
}
'Site settings, parallel headers-only GET, status codes, redirects, deadline and cancellation passed.'
