Set-StrictMode -Version 2.0
$script:flags = $null
$script:bitmaps = @{}
$script:countries = @{}
$script:flagPattern = '(?:\uD83C[\uDDE6-\uDDFF]){2}'

function Initialize-LocationFlags {
    if ($null -ne $script:flags) { return }
    # The catalog and the icons ship inside the app. No requests to a flag service.
    $script:flags = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'VpnFlags.json')) | ConvertFrom-Json
    foreach ($entry in $script:flags.PSObject.Properties) {
        foreach ($label in $entry.Value[0],$entry.Value[1]) { $script:countries[$label] = $entry.Name }
    }
    foreach ($pair in 'UK=GB','UAE=AE','ОАЭ=AE','USA=US','США=US','Турция=TR','Голландия=NL','Англия=GB') {
        $parts = $pair.Split('=')
        $script:countries[$parts[0]] = $parts[1]
    }
}

function Get-LocationIdentity {
    param([string]$Name)
    $code = ''
    $label = $Name
    if ($Name -match $script:flagPattern) {
        $symbol = $Matches[0]
        $code = [string][char]([int]$symbol[1]-0xDDE6+65) + [char]([int]$symbol[3]-0xDDE6+65)
        $label = ($Name.Replace($symbol,'') -replace '\s+',' ').Trim(' ','|','·','-','–','—')
    } else {
        $country = ($Name -split '\s*(?:\||·| / | - |#|\(|\d)\s*',2)[0].Trim()
        if ($script:countries.ContainsKey($country)) { $code = $script:countries[$country] }
        elseif ($country -cmatch '^[A-Z]{2}$') { $code = $country }
        elseif ($Name -cmatch '^\[([A-Z]{2})\]') { $code = $Matches[1] }
    }
    $entry = if ($code) { $script:flags.PSObject.Properties[$code] }
    $names = ''
    if ($entry) {
        $names = "$code $($entry.Value[0]) $($entry.Value[1])"
        if (-not $label) { $label = $entry.Value[1] }
        if (-not $script:bitmaps.ContainsKey($code)) {
            $stream = [IO.MemoryStream]::new([Convert]::FromBase64String($entry.Value[2]))
            try {
                $image = [Windows.Media.Imaging.BitmapImage]::new()
                $image.BeginInit()
                $image.CacheOption = 'OnLoad'
                $image.StreamSource = $stream
                $image.EndInit()
                $image.Freeze()
                $script:bitmaps[$code] = $image
            } finally { $stream.Dispose() }
        }
    }
    if (-not $label) { $label = $Name }
    [pscustomobject]@{ Label=$label; Names=$names; Flag=$script:bitmaps[$code] }
}

function Get-ZmPingText {
    param([string]$Status, [int]$Ms)
    switch ($Status) {
        'Connected' { if ($Ms -lt 1) { '<1 мс' } else { "$Ms мс" } }
        'TcpOnly' { "TCP · $Ms мс" }
        'AccessDenied' { 'Нет доступа' }
        'Timeout' { 'Нет замера' }
        'Unreachable' { 'Нет замера' }
        'ProbeError' { 'Сбой замера' }
        'Unsupported' { 'Недоступно' }
        'Pending' { 'Проверка…' }
        default { 'Проверить' }
    }
}

function Get-ZmPingHint {
    param([string]$Status)
    switch ($Status) {
        'Connected' { 'Время до первого байта ответа HTTPS через этот VPN-сервер.' }
        'TcpOnly' { 'Сайт через VPN не ответил. TCP показывает только время подключения к адресу сервера по текущему сетевому маршруту. Для автоподбора не используется.' }
        'AccessDenied' { 'Сайт не ответил. Windows отклонила TCP-подключение к VPN-серверу (10013). Проверьте другой сервер и наличие второго VPN.' }
        'Timeout' { 'Истекло время ожидания тестового сайта. Это не означает, что VPN отключён.' }
        'Unreachable' { 'Не удалось получить ответ от тестовых сайтов. Другие сайты могут работать.' }
        'ProbeError' { 'Не удалось запустить или завершить локальную проверку VPN.' }
        'Unsupported' { 'Для этого протокола проверка недоступна.' }
        'Pending' { 'Идёт измерение задержки.' }
        default { 'Нажмите, чтобы проверить этот сервер.' }
    }
}

function Set-ZmLocationResult {
    param($Location, $Result)
    if (-not $Location) { return }
    $status = if ($Result) { [string]$Result.Status } else { '' }
    $valid = $status -in 'Connected','TcpOnly' -and $null -ne $Result.Milliseconds
    $ms = if ($valid) { [int]$Result.Milliseconds } else { 0 }
    $row = $Location.Row
    $row.BeginEdit()
    try {
        $row.Status = $status
        $row.Rank = if ($valid -and $status -eq 'Connected') { 0 } elseif ($valid) { 1 } else { 2 }
        $row.LatencyMs = $ms
        $row.Latency = Get-ZmPingText $status $ms
        $row.Compact = if ($valid) { $row.Latency } elseif ($status -eq 'Pending') { '…' } else { '' }
        $row.Hint = Get-ZmPingHint $status
        $row.Signal = if (-not $valid) { 0 } elseif ($ms -lt 150) { 4 } elseif ($ms -lt 300) { 3 }
            elseif ($ms -lt 600) { 2 } else { 1 }
    } finally { $row.EndEdit() }
}

function New-ZmLocationModel {
    param([string]$ProfileId, [object[]]$Servers, $Results)
    if ($Servers.Count) { Initialize-LocationFlags }
    $table = [Data.DataTable]::new('Locations')
    foreach ($name in 'Id','Name','DisplayName','SearchKey','Protocol','Latency','Compact','Status','Hint') {
        [void]$table.Columns.Add($name, [string])
    }
    foreach ($name in 'SourceOrder','DisplayOrder','Rank','LatencyMs','Signal') { [void]$table.Columns.Add($name, [int]) }
    foreach ($name in 'Active','HasFlag') { [void]$table.Columns.Add($name, [bool]) }
    [void]$table.Columns.Add('Flag', [object])
    $index = @{}
    foreach ($item in $Servers) {
        if ($index.ContainsKey($item.Id)) { continue }
        $info = Get-LocationIdentity $item.Name
        $row = $table.NewRow()
        $row.Id = $item.Id
        $row.Name = $item.Name
        $row.Protocol = ([string]$item.Protocol).ToUpperInvariant()
        $row.DisplayName = $info.Label
        $row.SearchKey = "$($item.Name) $($info.Names) $($item.Protocol)"
        $row.Active = $false
        $row.HasFlag = $null -ne $info.Flag
        if ($info.Flag) { $row.Flag = $info.Flag }
        $row.SourceOrder = $index.Count
        $row.DisplayOrder = $index.Count
        $table.Rows.Add($row)
        $index[$item.Id] = $table.DefaultView[$index.Count]
        $result = if ($Results) { $Results[$item.Id] }
        Set-ZmLocationResult $index[$item.Id] $result
    }
    # Sorting and filtering the display view never changes the saved server.
    [pscustomobject]@{
        ProfileId=$ProfileId; Index=$index; Table=$table; View=[Data.DataView]::new($table)
        ActiveId=''; Best=$null; Origin=$null; Query=''; Checked=$false; Denied=0; TcpCount=0
    }
}

function Set-ZmLocationFilter {
    param($Model, [string]$Text)
    $Model.Query = $Text.Trim()
    $terms = @(foreach ($word in ($Model.Query -split '\s+')) {
        if (-not $word) { continue }
        # The filter language treats brackets, apostrophes and LIKE wildcards specially.
        $escaped = [regex]::Replace($word, "['*%\[\]]", { param($m)
            if ($m.Value -eq "'") { return "''" }
            '[' + $m.Value + ']'
        })
        "SearchKey LIKE '%$escaped%'"
    })
    $Model.View.RowFilter = $terms -join ' AND '
}

function Update-ZmLocationOrder {
    param($Model)
    $order = 'Rank ASC, LatencyMs ASC, SourceOrder ASC'
    $Model.View.Sort = $order
    # Keep the rows in place during the next check, even while a search is active.
    $sorted = $Model.Table.Select('', $order)
    for ($i=0; $i -lt $sorted.Count; $i++) {
        if ($sorted[$i].DisplayOrder -ne $i) { $sorted[$i].DisplayOrder = $i }
    }
    $Model.Best = $null
    $Model.Checked = $false
    $Model.Denied = $Model.TcpCount = 0
    foreach ($entry in $Model.Table.DefaultView) {
        if ($entry.Status -eq 'AccessDenied') { $Model.Denied++ }
        if ($entry.Status -eq 'TcpOnly') { $Model.TcpCount++ }
        if ($entry.Status -and $entry.Status -ne 'Pending') { $Model.Checked = $true }
        if ($entry.Status -ne 'Connected' -or $entry.Rank -ne 0) { continue }
        if (-not $Model.Best -or $entry.LatencyMs -lt $Model.Best.LatencyMs) { $Model.Best = $entry }
    }
}

Export-ModuleMember -Function New-ZmLocationModel, Set-ZmLocationResult, Update-ZmLocationOrder, Set-ZmLocationFilter, Get-ZmPingHint, Get-ZmPingText
