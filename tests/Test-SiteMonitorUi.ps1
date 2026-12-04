$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0
Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase
$root = Split-Path -Parent $PSScriptRoot
$ui = Import-Module (Join-Path $root 'ZapretManager.SiteMonitorUi.psm1') -Force -PassThru
$fixture = Join-Path ([IO.Path]::GetTempPath()) ('ZapretSiteUi-' + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($fixture)
$store = Join-Path $fixture 'sites.json'
$probe = Join-Path $fixture 'SimulatedResponses.psm1'
# Use the actual settings API with an isolated path. Replace only the network worker.
[IO.File]::WriteAllText($probe, @'
function Measure-ZapretMonitorSites {
    param($Sites, $CancellationToken)
    foreach ($site in $Sites) {
        $wait = if ($site.Url -match 'cancel\.example') { 3000 } else { 15 }
        if ($CancellationToken.WaitHandle.WaitOne($wait)) { return }
        [pscustomobject]@{
            Url = $site.Url; TimeUtc = [DateTime]::UtcNow; LatencyMs = 41.0; StatusCode = 200; Error = $null
        }
    }
}
'@)
& $ui { param($path) $script:probeModule = $path } $probe

function Wait-ForSamples {
    $until = [DateTime]::UtcNow.AddSeconds(10)
    do {
        if (& $ui { Invoke-SiteMonitorTick; $null -eq $script:monitor.Job }) { return }
        Start-Sleep -Milliseconds 15
    } until ([DateTime]::UtcNow -gt $until)
    throw 'The simulated worker did not finish.'
}
function Click($button) {
    $button.RaiseEvent([Windows.RoutedEventArgs]::new([Windows.Controls.Primitives.ButtonBase]::ClickEvent))
}
function New-WindowFixture {
    [Windows.Markup.XamlReader]::Parse([IO.File]::ReadAllText((Join-Path $root 'MainWindow.xaml')))
}
try {
    $window = New-WindowFixture
    Start-ZapretSiteMonitorUi -Window $window -Path $store
    $cards = $window.FindName('SiteMonitorCards')
    $address = $window.FindName('SiteMonitorAddress')
    $add = $window.FindName('SiteMonitorAdd')
    $msg = $window.FindName('SiteMonitorMessage')
    if ($cards.Children.Count -ne 4 -or $window.FindName('SiteMonitorPage').Visibility -ne 'Collapsed') {
        throw 'Four default cards were expected before opening the tab.'
    }
    Wait-ForSamples
    $first = $cards.Children[0]
    if ($first.FindName('SiteReading').Text -ne '41 мс' -or $first.FindName('RemoveSite').IsVisible -or
        $first.FindName('ResponsePoints').Data.Children.Count -ne 1) {
        throw ('Initial sample failed: ' + $msg.Text)
    }
    # The polling timer remains active while the page is hidden. A normal tick must not duplicate data.
    & $ui {
        $card = @($script:monitor.Cards.Values)[0]
        $seconds = ($card.NextDue - [DateTime]::UtcNow).TotalSeconds
        if ($seconds -lt 48 -or $seconds -gt 60 -or -not $script:monitor.Timer.IsEnabled) {
            throw 'Unexpected sampling interval.'
        }
        Invoke-SiteMonitorTick
        if ($script:monitor.Job) { throw 'Started a second request in the same minute.' }
    }
    $window.FindName('HomePage').Visibility = 'Collapsed'
    $window.FindName('SiteMonitorPage').Visibility = 'Visible'
    foreach ($width in 930, 1140) {
        $window.Width = $width
        $window.Content.Measure([Windows.Size]::new($width, 650))
        $window.Content.Arrange([Windows.Rect]::new(0, 0, $width, 650))
        $window.Content.UpdateLayout()
        if ($first.ActualWidth -lt 290 -or $first.ActualHeight -lt 110) {
            throw ('Chart does not fit the window: {0} x {1}' -f $first.ActualWidth,$first.ActualHeight)
        }
    }
    $address.Text = 'https://added.example/path'
    Click $add
    if ($cards.Children.Count -ne 5 -or $address.Text.Length -ne 0) { throw ('Add button failed: ' + $msg.Text) }
    Wait-ForSamples
    $address.Text = 'https://added.example/path'
    Click $add
    if ($msg.Visibility -ne 'Visible' -or $cards.Children.Count -ne 5) { throw 'Duplicate URL did not show inline validation.' }
    $custom = $cards.Children[4]
    Click ($custom.FindName('RemoveSite'))
    if ($cards.Children.Count -ne 4) { throw 'Remove button failed.' }
    & $ui {
        $card = @($script:monitor.Cards.Values)[0]
        $card.History.Clear()
        $start = [datetime]::UtcNow.AddMinutes(-4)
        foreach ($i in 0,1,2,3,4) {
            $value = if ($i -ne 2) { 19 + $i }
            Update-SiteMonitorChart $card ([pscustomobject]@{
                TimeUtc = $start.AddMinutes($i); LatencyMs = $value; StatusCode = $null; Error = 'Timeout'
            })
            if ($i -eq 2 -and $card.Panel.FindName('SiteReading').Text -ne 'Нет ответа') { throw 'Timeout label failed.' }
        }
        if ($card.Panel.FindName('ResponseLine').Data.Children.Count -ne 2 -or
            $card.Panel.FindName('ErrorMarks').Data.Children.Count -ne 2 -or
            $card.Panel.FindName('ResponsePoints').Data.Children.Count -ne 4) { throw 'A line was drawn through a failed probe.' }
        Update-SiteMonitorChart $card ([pscustomobject]@{
            TimeUtc = $start.AddMinutes(40); LatencyMs = 80; StatusCode = 200; Error = $null
        })
        if ($card.History.Count -ne 1 -or $card.Panel.FindName('ResponseLine').Data.Children.Count -ne 0) {
            throw 'Old samples were kept after sleep.'
        }
    }
    $address.Text = 'https://cancel.example'
    Click $add
    Start-Sleep -Milliseconds 100
    $watch = [Diagnostics.Stopwatch]::StartNew()
    Stop-ZapretSiteMonitorUi
    if ($watch.Elapsed.TotalSeconds -ge 2) { throw 'Closing blocked on an in-flight HTTP check.' }

    [IO.File]::WriteAllText($store, '{')
    $newWindow = New-WindowFixture
    Start-ZapretSiteMonitorUi -Window $newWindow -Path $store
    if ($newWindow.FindName('SiteMonitorCards').Children.Count -ne 4 -or $newWindow.FindName('SiteMonitorMessage').Visibility -ne 'Visible') {
        throw 'A malformed custom list hid all default cards.'
    }
    'Site monitor UI: both window sizes, minute scheduling, background samples, add/remove, scale, failure gaps, history expiry and cancellation passed.'
} finally {
    Stop-ZapretSiteMonitorUi
    # The unique fixture directory only contains the files created above.
    foreach ($file in [IO.Directory]::EnumerateFiles($fixture)) { [IO.File]::Delete($file) }
    [IO.Directory]::Delete($fixture)
}

