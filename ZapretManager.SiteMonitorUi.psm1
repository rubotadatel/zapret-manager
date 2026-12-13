Set-StrictMode -Version 2.0
Import-Module (Join-Path $PSScriptRoot 'ZapretManager.SiteMonitor.psm1') -ErrorAction Stop

$script:monitor = $null
$script:probeModule = Join-Path $PSScriptRoot 'ZapretManager.SiteMonitor.psm1'

function Set-SiteMonitorMessage {
    param([string]$Message)
    $script:monitor.Message.Text = $Message
    $script:monitor.Message.Visibility = if ($Message) { 'Visible' } else { 'Collapsed' }
}

function Update-SiteMonitorChart {
    param($Card, $Sample)

    $cutoff = $Sample.TimeUtc.AddMinutes(-30)
    while ($Card.History.Count -and $Card.History[0].TimeUtc -lt $cutoff) { $Card.History.RemoveAt(0) }
    $Card.History.Add($Sample)
    $max = 1.0
    foreach ($entry in $Card.History) {
        if ($null -ne $entry.LatencyMs) { $max = [Math]::Max($max, [double]$entry.LatencyMs) }
    }
    $unit = [Math]::Pow(10, [Math]::Floor([Math]::Log10($max)))
    $scale = $unit
    foreach ($step in 1, 2, 5, 10) {
        $scale = $step * $unit
        if ($scale -ge $max) { break }
    }

    $lines = [Windows.Media.GeometryGroup]::new()
    $points = [Windows.Media.GeometryGroup]::new()
    $misses = [Windows.Media.GeometryGroup]::new()
    $previous = $null
    $previousTime = $null
    foreach ($entry in $Card.History) {
        $x = 2.0 + 296.0 * ($entry.TimeUtc - $cutoff).TotalMinutes / 30.0
        if ($null -eq $entry.LatencyMs) {
            $misses.Children.Add([Windows.Media.LineGeometry]::new([Windows.Point]::new($x-2,51), [Windows.Point]::new($x+2,55)))
            $misses.Children.Add([Windows.Media.LineGeometry]::new([Windows.Point]::new($x-2,55), [Windows.Point]::new($x+2,51)))
            $previous = $null
            continue
        }
        $point = [Windows.Point]::new($x, 57.0 - 52.0 * $entry.LatencyMs / $scale)
        if ($null -ne $previous -and ($entry.TimeUtc - $previousTime).TotalSeconds -lt 100) {
            $lines.Children.Add([Windows.Media.LineGeometry]::new($previous, $point))
        }
        $points.Children.Add([Windows.Media.EllipseGeometry]::new($point, 1.9, 1.9))
        $previous = $point
        $previousTime = $entry.TimeUtc
    }
    $lines.Freeze()
    $points.Freeze()
    $misses.Freeze()
    $Card.Panel.FindName('ResponseLine').Data = $lines
    $Card.Panel.FindName('ResponsePoints').Data = $points
    $Card.Panel.FindName('ErrorMarks').Data = $misses
    $Card.Panel.FindName('ScaleTop').Text = '{0:0} мс' -f $scale
    $Card.Panel.FindName('SiteChecked').Text = $Sample.TimeUtc.ToLocalTime().ToString('HH:mm:ss')
    $reading = $Card.Panel.FindName('SiteReading')
    if ($null -ne $Sample.LatencyMs) {
        $reading.Text = if ($Sample.LatencyMs -lt 1) { '< 1 мс' } else { '{0:N0} мс' -f $Sample.LatencyMs }
        $reading.SetResourceReference([Windows.Controls.TextBlock]::ForegroundProperty, 'ManagerLink')
        $reading.ToolTip = 'HTTP {0}' -f $Sample.StatusCode
    } else {
        $reading.Text = if ($Sample.StatusCode) { 'HTTP {0}' -f $Sample.StatusCode } else { 'Нет ответа' }
        $reading.SetResourceReference([Windows.Controls.TextBlock]::ForegroundProperty, 'ManagerDanger')
        $reading.ToolTip = $Sample.Error
    }
}

function Add-SiteMonitorCard {
    param($Site)
    $state = $script:monitor
    $panel = $state.Template.LoadContent()
    $panel.FindName('SiteName').Text = $Site.Name
    $address = $panel.FindName('SiteAddress')
    $address.Text = $Site.Url
    $address.ToolTip = $Site.Url
    $card = [pscustomobject]@{
        Site = $Site; Panel = $panel; NextDue = [DateTime]::MinValue
        History = [Collections.Generic.List[object]]::new()
    }
    if ($Site.IsCustom) {
        $remove = $panel.FindName('RemoveSite')
        $remove.Visibility = 'Visible'
        $remove.Tag = $Site.Url
        [Windows.Automation.AutomationProperties]::SetName($remove, ('Удалить сайт ' + $Site.Name))
        $remove.Add_Click({
            param($sender,$eventArgs)
            $state = $script:monitor
            try {
                $url = [string]$sender.Tag
                Remove-ZapretMonitorSite -Url $url @script:settingsPath
                $state.CardsPanel.Children.Remove($state.Cards[$url].Panel)
                [void]$state.Cards.Remove($url)
                Set-SiteMonitorMessage ''
            } catch { Set-SiteMonitorMessage $_.Exception.GetBaseException().Message }
        })
    }
    $state.Cards.Add($Site.Url, $card)
    [void]$state.CardsPanel.Children.Add($panel)
}

function Invoke-SiteMonitorAdd {
    try {
        $site = Add-ZapretMonitorSite -Url $script:monitor.Address.Text @script:settingsPath
        Add-SiteMonitorCard $site
        $script:monitor.Address.Clear()
        Set-SiteMonitorMessage ''
        Invoke-SiteMonitorTick
    } catch { Set-SiteMonitorMessage $_.Exception.GetBaseException().Message }
}

function Receive-SiteMonitorBatch {
    param($Job)
    $samples = @()
    try {
        $samples = @($Job.Shell.EndInvoke($Job.Handle))
    } catch {
        Set-SiteMonitorMessage $_.Exception.GetBaseException().Message
    } finally {
        $Job.Shell.Dispose()
        $script:monitor.Job = $null
    }
    $measured = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($sample in $samples) {
        $url = [string]$sample.Url
        if ($Job.Cards.ContainsKey($url) -and $script:monitor.Cards.ContainsKey($url) -and
            [object]::ReferenceEquals($script:monitor.Cards[$url], $Job.Cards[$url])) {
            Update-SiteMonitorChart $Job.Cards[$url] $sample
            [void]$measured.Add($url)
        }
    }
    foreach ($item in $Job.Cards.Values) {
        $url = $item.Site.Url
        if (-not $measured.Contains($url) -and $script:monitor.Cards.ContainsKey($url) -and
            [object]::ReferenceEquals($script:monitor.Cards[$url], $item)) {
            Update-SiteMonitorChart $item ([pscustomobject]@{
                TimeUtc = [DateTime]::UtcNow; LatencyMs = $null; StatusCode = $null; Error = 'Измерение не завершено.'
            })
        }
    }
}

function Invoke-SiteMonitorTick {
    $state = $script:monitor
    if (-not $state) { return }
    try {
        if ($state.Job) {
            if (-not $state.Job.Handle.IsCompleted) { return }
            Receive-SiteMonitorBatch $state.Job
        }
        $now = [DateTime]::UtcNow
        $due = @($state.Cards.Values | Where-Object NextDue -le $now)
        if ($due.Count -eq 0) { return }
        $batch = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
        $sites = foreach ($card in $due) {
            $batch.Add($card.Site.Url, $card)
            $card.NextDue = $now.AddMinutes(1)
            $card.Site
        }
        $shell = [Management.Automation.PowerShell]::Create()
        try {
            [void]$shell.AddScript({
                param($modulePath,$sites,$token)
                $ErrorActionPreference = 'Stop'
                Import-Module $modulePath -ErrorAction Stop
                Measure-ZapretMonitorSites -Sites $sites -CancellationToken $token
            }.ToString()).AddArgument($script:probeModule).AddArgument(@($sites)).AddArgument($state.Cancel.Token)
            $handle = $shell.BeginInvoke()
            $state.Job = [pscustomobject]@{ Shell = $shell; Handle = $handle; Cards = $batch }
        } catch {
            $shell.Dispose()
            throw
        }
    } catch { Set-SiteMonitorMessage $_.Exception.GetBaseException().Message }
}

function Start-ZapretSiteMonitorUi {
    param([Parameter(Mandatory)]$Window, [string]$Path)
    if ($script:monitor) { return }
    $script:settingsPath = @{}
    if ($Path) { $script:settingsPath.Path = $Path }
    $state = [pscustomobject]@{
        Template = $Window.FindResource('SiteMonitorCard')
        CardsPanel = $Window.FindName('SiteMonitorCards'); Address = $Window.FindName('SiteMonitorAddress')
        AddButton = $Window.FindName('SiteMonitorAdd'); Message = $Window.FindName('SiteMonitorMessage')
        Cards = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
        Cancel = [Threading.CancellationTokenSource]::new(); Timer = [Windows.Threading.DispatcherTimer]::new()
        Job = $null
    }
    $script:monitor = $state
    $state.AddButton.Add_Click({ Invoke-SiteMonitorAdd })
    $state.Address.Add_KeyDown({
        param($sender,$eventArgs)
        if ($eventArgs.Key -eq 'Return') {
            $eventArgs.Handled = $true
            Invoke-SiteMonitorAdd
        }
    })
    try {
        $sites = @(Get-ZapretMonitorSites @script:settingsPath)
    } catch {
        Set-SiteMonitorMessage $_.Exception.GetBaseException().Message
        $sites = @(Get-ZapretMonitorSites -DefaultsOnly)
    }
    foreach ($site in $sites) { Add-SiteMonitorCard $site }
    $state.Timer.Interval = [TimeSpan]::FromSeconds(1)
    $state.Timer.Add_Tick({ Invoke-SiteMonitorTick })
    $state.Timer.Start()
    Invoke-SiteMonitorTick
}

function Stop-ZapretSiteMonitorUi {
    $state = $script:monitor
    if (-not $state) { return }
    $state.Timer.Stop()
    $state.Cancel.Cancel()
    try {
        if ($state.Job) { $state.Job.Shell.Dispose() }
    } finally {
        $state.Cancel.Dispose()
        $script:monitor = $null
    }
}

Export-ModuleMember -Function Start-ZapretSiteMonitorUi, Stop-ZapretSiteMonitorUi

