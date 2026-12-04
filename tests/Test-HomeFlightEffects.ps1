$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0
Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase
$root = Split-Path -Parent $PSScriptRoot
$layout = [IO.File]::ReadAllText((Join-Path $root 'MainWindow.xaml'))
$window = [Windows.Markup.XamlReader]::Parse($layout)
$script:controls = @{}
$xml = [xml]$layout
$namespaces = [Xml.XmlNamespaceManager]::new($xml.NameTable)
$namespaces.AddNamespace('x','http://schemas.microsoft.com/winfx/2006/xaml')
foreach ($attribute in $xml.SelectNodes('//@x:Name', $namespaces)) {
    $control = $window.FindName($attribute.Value)
    if ($control) { $controls[$attribute.Value] = $control }
}

# Exercise the real status refresh without opening network connections or changing services.
$errors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $root 'Start-ZapretManager.ps1'), [ref]$null, [ref]$errors)
if ($errors) { throw $errors[0] }
foreach ($node in $ast.EndBlock.Statements) {
    if ($node -is [Management.Automation.Language.FunctionDefinitionAst] -and
        $node.Name -in 'Update-ManagerStatus','Set-DashboardButtons','Get-PropertyValue','Set-ZapretLockState') {
        . ([scriptblock]::Create($node.Extent.Text))
    }
}
$fixture = [pscustomobject]@{
    Zapret = [pscustomobject]@{ Running = $false; Installed = $true; Registered = $true }
    TgWsProxy = [pscustomobject]@{ Running = $false; Installed = $true; Version = 'test'; ConnectUrl = 'fixture' }
}
$script:run = $script:appUpdateInstallTask = $script:lastAutotune = $null
$script:page = 'Home'
$script:vpnConnected = $false
function Get-ZapretState { [pscustomobject]@{ ActiveProfile = ''; Profiles = @(); Running = $fixture.Zapret.Running; ServiceStatus = 'Stopped' } }
function Get-ZapretManagerHomeState { $fixture }
function Update-ReleasesDisplay {}
function Get-ZapretFolder {}
function Test-StrategyTestOperation { $false }
function Test-ReleaseAvailable { $false }
function Test-DnsChange { $false }
function Update-AppUpdateControls {}
function Set-VpnButtons {}

function Wait-Frame([int]$Milliseconds) {
    $frame = [Windows.Threading.DispatcherFrame]::new()
    $timer = [Windows.Threading.DispatcherTimer]::new()
    $timer.Interval = [TimeSpan]::FromMilliseconds($Milliseconds)
    $timer.Add_Tick({ $frame.Continue = $false; $timer.Stop() }.GetNewClosure())
    $timer.Start()
    [Windows.Threading.Dispatcher]::PushFrame($frame)
}
function Assert-Resting {
    if ($orbit.Opacity -ne 0 -or $upperOrbit.Opacity -ne 0 -or $wind.Opacity -ne 0 -or $wind.StrokeDashOffset -ne 0 -or
        $flight.RenderTransform.X -ne 0 -or $flight.RenderTransform.Y -ne 0) {
        throw 'A resting card still shows flying shards, wind or a displaced plane.'
    }
    if ($orbit.RenderTransform.Children[0].HasAnimatedProperties -or $upperOrbit.RenderTransform.HasAnimatedProperties -or
        $flight.RenderTransform.HasAnimatedProperties -or
        [Windows.DependencyPropertyHelper]::GetValueSource($wind, [Windows.Shapes.Shape]::StrokeDashOffsetProperty).IsAnimated) {
        throw 'An animation clock is still attached to a resting card.'
    }
}
function Assert-Moving {
    $point = [Windows.Point]::new(4,2)
    $before = $controls.LockShardLeading.TranslatePoint($point, $controls.ZapretLockBackdrop)
    $upperBefore = $controls.LockUpperShardLeading.TranslatePoint($point, $controls.ZapretLockBackdrop)
    $initialPlane = $flight.RenderTransform.Value
    $initialWind = $wind.StrokeDashOffset
    Wait-Frame 185
    $after = $controls.LockShardLeading.TranslatePoint($point, $controls.ZapretLockBackdrop)
    $upperAfter = $controls.LockUpperShardLeading.TranslatePoint($point, $controls.ZapretLockBackdrop)
    if ($orbit.Opacity -le 0 -or ($after - $before).Length -lt 1) { throw 'The shackle fragment is stationary.' }
    if ($upperOrbit.Opacity -le 0 -or ($upperAfter - $upperBefore).Length -lt 1) { throw 'The upper fragment is stationary.' }
    if ($wind.Opacity -le 0 -or $wind.StrokeDashOffset -eq $initialWind -or $initialPlane -eq $flight.RenderTransform.Value) {
        throw 'The plane or wind streams are stationary.'
    }
}

function Get-FigureEnd($Figure) {
    $last = $Figure.Segments[$Figure.Segments.Count-1]
    if ($last -is [Windows.Media.LineSegment]) { return $last.Point }
    $last.Points[$last.Points.Count-1]
}

function Assert-WakeSpacing {
    $base = $controls.TgTrailRoots
    $lines = $base.RenderedGeometry.GetFlattenedPathGeometry().Figures
    $streams = $wind.RenderedGeometry.GetFlattenedPathGeometry().Figures
    if ($lines.Count -lt 3 -or $lines.Count -ne $streams.Count -or $base.Opacity -le 0 -or $wind.Opacity -le 0) {
        throw 'Expected at least three visible wind streams.'
    }
    $pen = [Windows.Media.Pen]::new([Windows.Media.Brushes]::Black, 1)
    $pen.LineJoin = 'Round'
    $screenGap = @()
    $previous = $null
    $scale = ($plane.TranslatePoint([Windows.Point]::new(1,0), $window) -
              $plane.TranslatePoint([Windows.Point]::new(0,0), $window)).Length
    for ($i = 0; $i -lt $lines.Count; $i++) {
        $origin = $base.TranslatePoint($lines[$i].StartPoint, $plane)
        # Expand a probe around the actual plane outline to measure the shortest distance.
        for ($radius = 0.5; $radius -le 16; $radius += 0.5) {
            $pen.Thickness = 2 * $radius
            if ($plane.RenderedGeometry.StrokeContains($pen, $origin)) { break }
        }
        $gap = ($radius - ($plane.StrokeThickness + $base.StrokeThickness) / 2) * $scale
        $screenGap += [Math]::Round($gap,1)
        if ($radius -lt 6 -or $radius -gt 16 -or $gap -lt 3) { throw "Unexpected plane-to-wake gap at $origin (radius $radius DIPs)." }
        $start = $base.TranslatePoint($lines[$i].StartPoint, $wind)
        $end = $base.TranslatePoint((Get-FigureEnd $lines[$i]), $wind)
        if (($start - $streams[$i].StartPoint).Length -gt 1 -or ($end - (Get-FigureEnd $streams[$i])).Length -gt 1 -or
            $end.X -ge $start.X -or $start.X -ge 207) { throw 'Wind highlights must follow their own backward trails.' }
        $screenStart = $base.TranslatePoint($lines[$i].StartPoint, $window)
        if ($null -ne $previous -and [Math]::Abs($screenStart.Y - $previous.Y) -lt 3) { throw 'Neighboring streams overlap at the head of the wake.' }
        $previous = $screenStart
    }
    $screenGap -join ', '
}

function Assert-PlaneTransitions([int]$Width) {
    $window.Width = $Width
    $window.UpdateLayout()
    $nose = [Windows.Point]::new(207,10)
    foreach ($enabled in $true,$false) {
        $before = $plane.TranslatePoint($nose, $window)
        $fixture.TgWsProxy.Running = $enabled
        Update-ManagerStatus
        $window.UpdateLayout()
        Wait-Frame 40
        $after = $plane.TranslatePoint($nose, $window)
        if ($controls.TgCopyButton.IsVisible -ne $enabled) { throw 'Copy button layout did not change with proxy state.' }
        if ([math]::Abs($after.X - $before.X) -gt 1 -or ($after - $before).Length -gt 3) {
            throw "Plane jumped on transition at width $Width ($before -> $after)."
        }
        if ($enabled) {
            $gaps = Assert-WakeSpacing
            Wait-Frame 270
            if ((Assert-WakeSpacing) -ne $gaps) { throw "Wake spacing changed as the plane moved at width $Width." }
            "Wake clearance at width $Width (DIPs, approximate): $gaps"
        }
        Wait-Frame 200
    }
}

# Isolate one shard on its depth layer and count actual ink with the production clip in place.
function Test-FragmentInk {
    $layer = $controls.LockShardDepth
    $bounds = [Windows.Rect]::new(0,0,190,178)
    $brush = [Windows.Media.VisualBrush]::new($layer)
    $brush.ViewboxUnits = 'Absolute'
    $brush.Viewbox = $bounds
    $drawing = [Windows.Media.DrawingVisual]::new()
    $dc = $drawing.RenderOpen()
    try { $dc.DrawRectangle($brush, $null, $bounds) } finally { $dc.Close() }
    $bitmap = [Windows.Media.Imaging.RenderTargetBitmap]::new(190,178,96,96,[Windows.Media.PixelFormats]::Pbgra32)
    $bitmap.Render($drawing)
    $pixels = [byte[]]::new(190*178*4)
    $bitmap.CopyPixels($pixels, 190*4, 0)
    # A completely transparent Pbgra32 bitmap contains only zero bytes.
    [BitConverter]::ToString($pixels) -match '[1-9A-F]'
}

function Assert-ShardOcclusion {
    $others = @($orbit.Children | Where-Object { $_ -ne $controls.LockShardLeading })
    foreach ($other in $others) { $other.Visibility = 'Hidden' }
    try {
        $hiddenAtRear = $visibleAtFront = $emerged = $false
        $upperBehindMetal = $upperInFront = $false
        $upperMinY = [double]::PositiveInfinity
        $upperMaxY = [double]::NegativeInfinity
        $clock = [Diagnostics.Stopwatch]::StartNew()
        do {
            Wait-Frame 70
            $upper = $controls.LockUpperShardLeading.TranslatePoint([Windows.Point]::new(4,2), $controls.LockUpperShardDepth)
            $upperMinY = [Math]::Min($upperMinY, $upper.Y)
            $upperMaxY = [Math]::Max($upperMaxY, $upper.Y)
            if ($upper.Y -lt 5 -or $upper.Y -gt 85) { throw "Upper orbit left the shackle area at $upper." }
            if ($controls.LockUpperShardDepth.Clip.FillContains($upper)) {
                if ($upper.Y -gt 54) { $upperInFront = $true }
            } elseif ($upper.Y -lt 47) {
                $upperBehindMetal = $true
            }
            $p = $controls.LockShardLeading.TranslatePoint([Windows.Point]::new(4,2), $controls.LockShardDepth)
            # Stay clear of the outline and the horizon, where a sliver of a shard can legitimately show.
            if ($p.X -lt 56 -or $p.X -gt 134) {
                if ($hiddenAtRear -and ($p.X -lt 18 -or $p.X -gt 174) -and (Test-FragmentInk)) { $emerged = $true }
            } elseif ($p.Y -gt 84 -and $p.Y -lt 107) {
                if (Test-FragmentInk) { throw "Rear shard showed through the lock body at $p." }
                $hiddenAtRear = $true
            } elseif ($p.Y -gt 132 -and $p.Y -lt 155) {
                if (-not (Test-FragmentInk)) { throw "Front shard disappeared into the lock body at $p." }
                $visibleAtFront = $true
            }
        } until (($hiddenAtRear -and $visibleAtFront -and $emerged -and $upperBehindMetal -and $upperInFront) -or $clock.Elapsed.TotalSeconds -gt 8)
        if (-not ($hiddenAtRear -and $visibleAtFront -and $emerged)) { throw "Incomplete depth pass (rear=$hiddenAtRear, front=$visibleAtFront, exit=$emerged)." }
        if (-not ($upperBehindMetal -and $upperInFront)) { throw 'Upper fragment did not pass behind the shackle and back into view.' }
        'Sampled upper orbit Y range (DIPs): {0:F1} to {1:F1}' -f $upperMinY,$upperMaxY
    } finally { foreach ($other in $others) { $other.ClearValue([Windows.UIElement]::VisibilityProperty) } }
}

$orbit = $controls.LockShardOrbit
$upperOrbit = $controls.LockUpperShardOrbit
$plane = $controls.TgPaperPlane
$flight = $controls.TgFlightArtwork
$wind = $controls.TgWindStreams
$motionKey = [Windows.SystemParameters]::ClientAreaAnimationKey
$window.Resources[$motionKey] = $true
$window.ShowInTaskbar = $false
$window.ShowActivated = $false
$window.Opacity = 0
$window.WindowStartupLocation = 'Manual'
$window.Left = $window.Top = -28000
try {
    $window.Show()
    Update-ManagerStatus
    Wait-Frame 100
    Assert-Resting
    if ($controls.ZapretLockBackdrop.IsHitTestVisible -or $controls.TgFlightArtwork.IsHitTestVisible) {
        throw 'Decorative layers can intercept clicks.'
    }
    Assert-PlaneTransitions 930
    Assert-PlaneTransitions 1140
    $fixture.Zapret.Running = $true
    Update-ManagerStatus
    $origin = $controls.LockShardLeading.TranslatePoint([Windows.Point]::new(4,2), $controls.ZapretLockBackdrop)
    Wait-Frame 720
    if ($orbit.Opacity -le 0 -or $wind.Opacity -ne 0) { throw 'The shard and plane states are not independent.' }
    $travelled = $controls.LockShardLeading.TranslatePoint([Windows.Point]::new(4,2), $controls.ZapretLockBackdrop)
    if (($travelled - $origin).Length -lt 25) { throw 'The fragments did not fly out from the broken shackle.' }
    $fixture.TgWsProxy.Running = $true
    Update-ManagerStatus
    Wait-Frame 350
    Assert-Moving
    Assert-ShardOcclusion
    $orbitBeforeRefresh = $controls.LockShardLeading.TranslatePoint([Windows.Point]::new(4,2), $controls.ZapretLockBackdrop)
    $windBeforeRefresh = $wind.StrokeDashOffset
    Update-ManagerStatus
    $orbitAfterRefresh = $controls.LockShardLeading.TranslatePoint([Windows.Point]::new(4,2), $controls.ZapretLockBackdrop)
    if (($orbitAfterRefresh - $orbitBeforeRefresh).Length -gt 1 -or $wind.StrokeDashOffset -ne $windBeforeRefresh) {
        throw 'The status refresh reset an animation.'
    }
    Assert-Moving

    $controls.HomePage.Visibility = 'Collapsed'
    Wait-Frame 110
    Assert-Resting
    $controls.HomePage.Visibility = 'Visible'
    Wait-Frame 700
    Assert-Moving
    $window.WindowState = 'Minimized'
    Wait-Frame 150
    Assert-Resting
    $window.WindowState = 'Normal'
    Wait-Frame 700
    Assert-Moving

    $window.Resources[$motionKey] = $false
    Wait-Frame 120
    Assert-Resting
    $window.Resources[$motionKey] = $true
    Wait-Frame 700
    Assert-Moving
    $fixture.Zapret.Running = $false
    Update-ManagerStatus
    Wait-Frame 150
    if ($orbit.Opacity -ne 0 -or $wind.Opacity -le 0) { throw 'Stopping Zapret disturbed the proxy flight.' }
    $fixture.TgWsProxy.Running = $false
    Update-ManagerStatus
    Wait-Frame 120
    Assert-Resting
    'PASS: stable plane and separated wake at both widths, shard flight and depth, independent states and motion preferences.'
} finally { $window.Close() }
