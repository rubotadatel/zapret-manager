[CmdletBinding(DefaultParameterSetName = 'NewPlan')]
param(
    [Parameter(ParameterSetName = 'NewPlan')]
    [ValidateRange(0, 16777215)]
    [int]$InterfaceIndex = 0,

    [Parameter(ParameterSetName = 'NewPlan')]
    [switch]$ResolveOnly,

    [Parameter(ParameterSetName = 'NewPlan')]
    [ValidateSet('Video','Discord','Images','Voice')]
    [string[]]$AutotuneTargets,

    [Parameter(Mandatory, ParameterSetName = 'SavedPlan')]
    [psobject]$Plan,

    [ValidateRange(1000, 20000)]
    [int]$TimeoutMs = 5500,

    [string]$CancellationPath
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Assert-ProbeNotCancelled {
    if ($CancellationPath -and [IO.File]::Exists($CancellationPath)) {
        throw [OperationCanceledException]::new('Zapret test cancellation requested.')
    }
}

function Get-MeasurementEndpoints {
    param([string[]]$Selected)
    $endpoints = @(
        @{ Goal = 'Control'; Probe = 'Control'; HostName = 'www.cloudflare.com'; Path = '/cdn-cgi/trace'; Status = 200; Image = $false; MaxAddresses = 1 }
        @{ Goal = 'Control'; Probe = 'Control'; HostName = 'example.com'; Path = '/'; Status = 200; Image = $false; MaxAddresses = 1 }
        @{ Goal = 'Discord'; Probe = 'DiscordApi'; HostName = 'discord.com'; Path = '/api/v10/gateway'; Status = 200; Image = $false; MaxAddresses = 1 }
        @{ Goal = 'Discord'; Probe = 'DiscordGateway'; HostName = 'gateway.discord.gg'; Path = '/?v=10&encoding=json'; Status = 101; Image = $false; MaxAddresses = 1 }
        @{ Goal = 'Images'; Probe = 'DiscordCdn'; HostName = 'cdn.discordapp.com'; Path = '/embed/avatars/0.png'; Status = 200; Image = $true; MaxAddresses = 5 }
        @{ Goal = 'Images'; Probe = 'DiscordMedia'; HostName = 'media.discordapp.net'; Path = '/stickers/1216467563744198836.gif'; Status = 200; Image = $true; MaxAddresses = 5 }
        @{ Goal = 'Images'; Probe = 'DiscordExternal'; HostName = 'images-ext-1.discordapp.net'; Path = '/external/MzsHUHk1Z6ez8iyVwfKuFufr5JsA4uoOiU6KOhtMwyc/https/placehold.co/555.jpg'; Status = 200; Image = $true; MaxAddresses = 2 }
        @{ Goal = 'Images'; Probe = 'DiscordExternal'; HostName = 'images-ext-2.discordapp.net'; Path = '/external/MzsHUHk1Z6ez8iyVwfKuFufr5JsA4uoOiU6KOhtMwyc/https/placehold.co/555.jpg'; Status = 200; Image = $true; MaxAddresses = 2 }
        @{ Goal = 'Video'; Probe = 'YouTube'; HostName = 'www.youtube.com'; Path = '/watch?v=jNQXAC9IVRw'; Status = 200; Image = $false; MaxAddresses = 1 }
        @{ Goal = 'Video'; Probe = 'YouTubeThumbnail'; HostName = 'i.ytimg.com'; Path = '/vi/jNQXAC9IVRw/hqdefault.jpg'; Status = 200; Image = $true; MaxAddresses = 1 }
    )
    if (-not $Selected) { return $endpoints }
    # Filter before DNS so unselected services never receive a probe.
    foreach ($endpoint in $endpoints) {
        if ($endpoint.Goal -eq 'Control' -or $endpoint.Goal -in $Selected) { $endpoint }
    }
}

Assert-ProbeNotCancelled
if ($null -eq $Plan) {
    $physicalIndices = @(Get-NetAdapter -Physical | Where-Object Status -eq 'Up' | ForEach-Object ifIndex)
    $interfaceMetrics = @{}
    Get-NetIPInterface -AddressFamily IPv4 | ForEach-Object {
        $interfaceMetrics[[int]$_.InterfaceIndex] = [int]$_.InterfaceMetric
    }
    $route = Get-NetRoute -AddressFamily IPv4 -DestinationPrefix '0.0.0.0/0' |
        Where-Object {
            $_.InterfaceIndex -in $physicalIndices -and $_.NextHop -ne '0.0.0.0' -and
            ($InterfaceIndex -eq 0 -or $_.InterfaceIndex -eq $InterfaceIndex)
        } | Sort-Object { [int]$_.RouteMetric + $interfaceMetrics[[int]$_.InterfaceIndex] } |
        Select-Object -First 1
    if ($null -eq $route) {
        throw 'An active physical network adapter with an IPv4 gateway is required.'
    }

    $InterfaceIndex = [int]$route.InterfaceIndex
    $assigned = @(Get-NetIPAddress -AddressFamily IPv4 -InterfaceIndex $InterfaceIndex -AddressState Preferred |
        Where-Object { -not $_.SkipAsSource -and $_.IPAddress -notlike '169.254.*' })
    if ($assigned.Count -eq 0) { throw "Physical adapter $InterfaceIndex has no preferred IPv4 address." }
    $sourceAddress = [string]$assigned[0].IPAddress
    if ($assigned.Count -gt 1) {
        $preferred = Find-NetRoute -RemoteIPAddress $route.NextHop -InterfaceIndex $InterfaceIndex |
            Where-Object { $_.PSObject.Properties['IPAddress'] } | Select-Object -First 1
        if ($null -ne $preferred -and $preferred.IPAddress -in $assigned.IPAddress) {
            $sourceAddress = [string]$preferred.IPAddress
        }
    }

    $endpoints = @(Get-MeasurementEndpoints $AutotuneTargets)
    $lookup = @{}
    foreach ($endpoint in $endpoints) {
        $lookup[$endpoint.HostName] = [Net.Dns]::GetHostAddressesAsync($endpoint.HostName)
    }
    try {
        $all = [Threading.Tasks.Task]::WhenAll([Threading.Tasks.Task[]]@($lookup.Values))
        $dnsClock = [Diagnostics.Stopwatch]::StartNew()
        while (-not $all.IsCompleted -and $dnsClock.ElapsedMilliseconds -lt $TimeoutMs) {
            Assert-ProbeNotCancelled
            $remaining = $TimeoutMs - [int]$dnsClock.ElapsedMilliseconds
            $null = $all.Wait([Math]::Max(0, [Math]::Min(100, $remaining)))
        }
    } catch [OperationCanceledException] {
        throw
    } catch {
        # Report each DNS lookup independently below.
    }

    $targets = [Collections.Generic.List[object]]::new()
    $unresolved = [Collections.Generic.List[object]]::new()
    foreach ($endpoint in $endpoints) {
        $task = $lookup[$endpoint.HostName]
        $addresses = @()
        if ($task.Status -eq 'RanToCompletion') {
            $addresses = @($task.Result | Where-Object AddressFamily -eq 'InterNetwork' |
                Select-Object -ExpandProperty IPAddressToString -Unique -First $endpoint.MaxAddresses)
        }
        if ($addresses.Count -eq 0) {
            $unresolved.Add([pscustomobject]@{
                Probe = $endpoint.Probe; HostName = $endpoint.HostName
                Address = $null; StatusCode = $null; Success = $false
                CheckedAt = [DateTimeOffset]::Now.ToString('o')
                Stage = 'DNS'; Error = 'DNS: No IPv4 addresses found.'; ElapsedMs = $null; BodyBytes = $null
            })
        }
        foreach ($address in $addresses) {
            $targets.Add([pscustomobject]@{
                Probe = $endpoint.Probe; HostName = $endpoint.HostName; Address = $address
                Path = $endpoint.Path; Status = $endpoint.Status; Image = $endpoint.Image
            })
        }
    }
    $Plan = [pscustomobject]@{
        InterfaceIndex = $InterfaceIndex; SourceAddress = $sourceAddress
        Targets = $targets.ToArray(); Unresolved = $unresolved.ToArray()
    }
}
Assert-ProbeNotCancelled
if ($ResolveOnly) {
    $Plan
    return
}

$probe = {
    param($Target, [int]$Index, [string]$LocalAddress, [int]$BudgetMs, [string]$CancellationPath)

    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $stage = 'Bind'
    $statusCode = $null
    $bodyBytes = $null
    $success = $false
    $failure = $null
    $client = $tls = $response = $null
    $newline = [string][char]13 + [char]10
    $headerEnd = $newline + $newline

    function Wait-RequestTask {
        param([Threading.Tasks.Task]$Task)
        do {
            if ($CancellationPath -and [IO.File]::Exists($CancellationPath)) {
                throw [OperationCanceledException]::new('Zapret test cancellation requested.')
            }
            $remaining = $BudgetMs - [int]$clock.ElapsedMilliseconds
            if ($remaining -le 0) { throw [TimeoutException]::new('The request timed out.') }
        } until ($Task.Wait([Math]::Min(100, $remaining)))
        $Task.GetAwaiter().GetResult()
    }

    try {
        $source = [Net.IPAddress]::Parse($LocalAddress)
        $destination = [Net.IPAddress]::Parse($Target.Address)
        if ($source.AddressFamily -ne 'InterNetwork' -or $destination.AddressFamily -ne 'InterNetwork') {
            throw 'The direct test requires IPv4.'
        }
        $client = [Net.Sockets.TcpClient]::new([Net.Sockets.AddressFamily]::InterNetwork)
        $client.NoDelay = $true
        # Winsock IP_UNICAST_IF pins this socket to the physical interface.
        $interfaceOption = [Enum]::ToObject([Net.Sockets.SocketOptionName], 31)
        $client.Client.SetSocketOption([Net.Sockets.SocketOptionLevel]::IP, $interfaceOption, [Net.IPAddress]::HostToNetworkOrder($Index))
        $client.Client.Bind([Net.IPEndPoint]::new($source, 0))
        $stage = 'TCP'
        [void](Wait-RequestTask ($client.ConnectAsync($destination, 443)))
        $stage = 'TLS'
        $tls = [Net.Security.SslStream]::new($client.GetStream(), $false)
        [void](Wait-RequestTask ($tls.AuthenticateAsClientAsync($Target.HostName)))

        $stage = 'HTTP'
        # HTTP/1.0 requests the image without chunked framing, keeping full body checks small.
        $httpVersion = if ($Target.Image) { '1.0' } else { '1.1' }
        $headers = @(
            "GET $($Target.Path) HTTP/$httpVersion"
            "Host: $($Target.HostName)"
            'User-Agent: ZapretManager/1.0'
            'Accept: */*'
            'Accept-Encoding: identity'
        )
        if ($Target.Status -eq 101) {
            $key = [Convert]::ToBase64String([Guid]::NewGuid().ToByteArray())
            $headers += 'Connection: Upgrade', 'Upgrade: websocket', 'Sec-WebSocket-Version: 13', "Sec-WebSocket-Key: $key"
        } else {
            $headers += 'Connection: close'
        }
        $request = [Text.Encoding]::ASCII.GetBytes(($headers -join $newline) + $headerEnd)
        [void](Wait-RequestTask ($tls.WriteAsync($request, 0, $request.Length)))

        $buffer = [byte[]]::new(8192)
        $response = [IO.MemoryStream]::new()
        $headerText = ''
        $bodyStart = -1
        while ($bodyStart -lt 0) {
            $read = Wait-RequestTask ($tls.ReadAsync($buffer, 0, $buffer.Length))
            if ($read -eq 0 -or $response.Length -ge 32768) { throw 'Incomplete HTTP response headers.' }
            $response.Write($buffer, 0, $read)
            $headerText = [Text.Encoding]::ASCII.GetString($response.GetBuffer(), 0, [int]$response.Length)
            $bodyStart = $headerText.IndexOf($headerEnd, [StringComparison]::Ordinal)
        }
        $headerText = $headerText.Substring(0, $bodyStart)
        $bodyStart += $headerEnd.Length
        $status = [regex]::Match($headerText, '^HTTP/1\.[01] ([0-9]{3})(?: |\r\n|$)')
        if (-not $status.Success) { throw 'Invalid HTTP status line.' }
        $statusCode = [int]$status.Groups[1].Value
        if ($statusCode -ne $Target.Status) { throw "Expected HTTP $($Target.Status), received $statusCode." }

        if ($Target.Status -eq 101) {
            $accept = [regex]::Match($headerText, '(?im)^Sec-WebSocket-Accept:[ \t]*(\S+)[ \t]*\r?$')
            $sha1 = [Security.Cryptography.SHA1]::Create()
            try {
                $acceptBytes = [Text.Encoding]::ASCII.GetBytes($key + '258EAFA5-E914-47DA-95CA-C5AB0DC85B11')
                $expected = [Convert]::ToBase64String($sha1.ComputeHash($acceptBytes))
            } finally {
                $sha1.Dispose()
            }
            if (-not $accept.Success -or $accept.Groups[1].Value -cne $expected) { throw 'Invalid WebSocket handshake.' }
        }
        if ($Target.Image) {
            $stage = 'Image'
            if ($headerText -notmatch '(?im)^Content-Type:[ \t]*image/' -or
                $headerText -match '(?im)^Transfer-Encoding:[ \t]*chunked') {
                throw 'Expected an image response with a readable body.'
            }
            $limit = 4MB
            $lengthHeader = [regex]::Match($headerText, '(?im)^Content-Length:[ \t]*([0-9]+)[ \t]*\r?$')
            $expectedLength = if ($lengthHeader.Success) { [long]$lengthHeader.Groups[1].Value } else { $null }
            if ($expectedLength -gt $limit) { throw 'The image exceeds the probe size limit.' }
            while ($null -eq $expectedLength -or $response.Length - $bodyStart -lt $expectedLength) {
                $read = Wait-RequestTask ($tls.ReadAsync($buffer, 0, $buffer.Length))
                if ($read -eq 0) { break }
                $response.Write($buffer, 0, $read)
                if ($response.Length - $bodyStart -gt $limit) { throw 'The image exceeds the probe size limit.' }
            }
            $bodyBytes = [int]($response.Length - $bodyStart)
            if ($bodyBytes -lt 12 -or ($null -ne $expectedLength -and $bodyBytes -ne $expectedLength)) {
                throw 'The image response body is incomplete.'
            }
            $signature = [BitConverter]::ToString($response.GetBuffer(), $bodyStart, 12)
            if ($signature -notmatch '^(89-50-4E-47-0D-0A-1A-0A|FF-D8-FF|47-49-46-38-(37|39)-61|52-49-46-46-(?:[0-9A-F]{2}-){4}57-45-42-50)') {
                throw 'The response body does not match a supported image format.'
            }
        }
        $success = $true
        $stage = 'Complete'
    } catch {
        if ($_.Exception -is [OperationCanceledException]) { throw }
        $failure = "$($stage): $($_.Exception.GetBaseException().Message)"
    } finally {
        if ($null -ne $response) { $response.Dispose() }
        if ($null -ne $tls) { $tls.Dispose() }
        if ($null -ne $client) { $client.Dispose() }
    }
    [pscustomobject]@{
        Probe = $Target.Probe; HostName = $Target.HostName; Address = $Target.Address
        StatusCode = $statusCode; Success = $success; CheckedAt = [DateTimeOffset]::Now.ToString('o')
        Stage = $stage; Error = $failure; ElapsedMs = $clock.ElapsedMilliseconds; BodyBytes = $bodyBytes
    }
}

$pool = [RunspaceFactory]::CreateRunspacePool(1, 16)
$runs = [Collections.Generic.List[object]]::new()
try {
    $pool.Open()
    foreach ($target in $Plan.Targets) {
        Assert-ProbeNotCancelled
        $session = [PowerShell]::Create()
        try {
            $session.RunspacePool = $pool
            $null = $session.AddScript($probe.ToString()).AddArgument($target).AddArgument($Plan.InterfaceIndex).
                AddArgument($Plan.SourceAddress).AddArgument($TimeoutMs).AddArgument($CancellationPath)
            $runs.Add([pscustomobject]@{ Session = $session; AsyncResult = $session.BeginInvoke() })
        } catch {
            $session.Dispose()
            throw
        }
    }
    foreach ($run in $runs) {
        while (-not $run.AsyncResult.IsCompleted) {
            Assert-ProbeNotCancelled
            $null = $run.AsyncResult.AsyncWaitHandle.WaitOne(100)
        }
        Assert-ProbeNotCancelled
        $run.Session.EndInvoke($run.AsyncResult)
    }
    Assert-ProbeNotCancelled
    $Plan.Unresolved
} finally {
    foreach ($run in $runs) { $run.Session.Dispose() }
    $pool.Dispose()
}
