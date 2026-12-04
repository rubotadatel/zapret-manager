# Offline worker scenarios. All service, process, application and network calls use in-memory doubles.
$ErrorActionPreference = 'Stop'
$directory = Join-Path ([IO.Path]::GetTempPath()) ('zm-autotune-tests-' + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($directory)
. (Join-Path (Split-Path -Parent $PSScriptRoot) 'Invoke-ZapretAutotune.ps1') -ResultPath (Join-Path $directory result.json) -CancellationPath (Join-Path $directory cancel)

function Assert-Equal($Actual, $Expected, [string]$Label) {
    if ($Actual -cne $Expected) { throw "$Label expected [$Expected], got [$Actual]" }
}
function Reset-Fixture([string[]]$Names, [string]$Status = 'Running') {
    $script:fixture = @{
        Names = $Names; Installed = $Status -ne 'Missing'; Running = $Status -eq 'Running'
        Label = if ($Status -eq 'Missing') { $null } else { 'old' }
        Command = if ($Status -eq 'Missing') { $null } else { '"C:\fixture\bin\winws.exe" old' }
        Responses = @{}; Checks = [Collections.Generic.List[string]]::new()
        Process = $null; Composition = @{}; Control = $true; CancelOn = ''; ChangeRoute = $false; Plans = 0
    }
}
function Get-ZapretState {
    [pscustomobject]@{
        InstallPath = $directory; Profiles = $fixture.Names; Running = $fixture.Running
        ActiveProfile = if ($fixture.Label) { $fixture.Label + '.bat' } else { $null }
        ServiceCommand = $fixture.Command
        ServiceStatus = if (-not $fixture.Installed) { 'Missing' } elseif ($fixture.Running) { 'Running' } else { 'Stopped' }
    }
}
function Get-AutotuneLabel { $fixture.Label }
function Assert-ZapretTrustedWinws {}
function Assert-AutotuneNetwork {}
function Assert-ZmAutotuneActive {}
function Get-Process {}
function Write-AutotuneProgress {}
function Set-ZapretServiceRunning([bool]$Running) { $fixture.Running = $Running }
function Set-ZapretServiceCommand([string]$Command) { $fixture.Command = $Command }
function Set-ItemProperty { param($LiteralPath,$Name,$Value) $fixture.Label = $Value }
function Remove-ItemProperty { param($LiteralPath,$Name) $fixture.Label = $null }
function Get-ZapretServiceCommandLine([string]$InstallPath,[string]$Profile) { '"C:\fixture\bin\winws.exe" ' + $Profile }
function Switch-ZapretProfile([string]$Name,$State) {
    if ($fixture.Process) { throw 'Concurrent trial and service.' }
    $fixture.Installed = $true
    $fixture.Running = $true
    $fixture.Command = Get-ZapretServiceCommandLine $directory $Name
    $fixture.Label = [IO.Path]::GetFileNameWithoutExtension($Name)
}
function Unregister-ZapretService { $fixture.Installed = $false; $fixture.Command = $null; $fixture.Label = $null; $fixture.Running = $false }
function Get-AutotunePlan {
    $fixture.Plans++
    [pscustomobject]@{ InterfaceIndex = if ($fixture.ChangeRoute -and $fixture.Plans -gt 1) { 2 } else { 1 }; SourceAddress = '192.0.2.1' }
}
function Get-AutotuneMeasurements {
    foreach ($probe in 'Control','YouTube','YouTubeThumbnail','DiscordGateway') {
        [pscustomobject]@{ Probe = $probe; HostName = 'example.test'; Success = $fixture.Control }
    }
}
function Read-ZapretProfileArguments([string]$InstallPath,[string]$Name) { $Name }
function Start-Process {
    param($FilePath,$ArgumentList,$WorkingDirectory,[switch]$PassThru,$WindowStyle)
    if ($fixture.Process -or $fixture.Running) { throw 'Concurrent trials.' }
    $fixture.Process = $ArgumentList
    $process = [pscustomobject]@{ HasExited = $false }
    $process | Add-Member ScriptMethod WaitForExit { if ($args.Count) { $false } }
    $process | Add-Member ScriptMethod Kill { $this.HasExited = $true }
    $process | Add-Member ScriptMethod Dispose { $fixture.Process = $null }
    $process
}
function Request-ZmAutotuneCheck {
    param($Kind,$Profile,$ResultPath,$CancellationPath)
    $key = "$Profile/$Kind"
    $fixture.Checks.Add($key)
    if ($key -eq $fixture.CancelOn) { throw [OperationCanceledException]::new('fixture cancellation') }
    $expected = $fixture.Responses[$key]
    if (-not $expected) { $expected = 'Fail' }
    $peer = if ($expected -eq 'OneWay') { 'Fail' } else { $expected }
    $status = if ($expected -eq 'OneWay') { 'Pass' } else { $expected }
    [pscustomobject]@{ Status = $status; HeardPeer = $status; PeerHeard = $peer; Detail = 'fixture' }
}
function New-ZapretComposedProfile {
    param($InstallPath,$VideoProfile,$VoiceProfile)
    $name = $fixture.Composition["$VideoProfile/$VoiceProfile"]
    [pscustomobject]@{ Supported = [bool]$name; Reason = ''; ProfileName = $name; Text = 'test data' }
}
function Import-ZapretStrategyText {
    param($Name,$Text)
    $path = Join-Path $directory $Name
    if ([IO.File]::Exists($path)) { throw 'Overwriting a fixture file.' }
    [IO.File]::WriteAllText($path,$Text)
    $fixture.Names += $Name
}
function Set-Pass([string]$Name) {
    foreach ($kind in 'Video','Voice') { $fixture.Responses["$Name/$kind"] = 'Pass' }
}

try {
    $all = @(1..22 | ForEach-Object { ('Profile{0:D2}.bat' -f $_) })
    Reset-Fixture $all
    Set-Pass $all[-1]
    Set-Pass ("Повторная проверка · " + $all[-1])
    $outcome = Invoke-ZmAutotune
    Assert-Equal $outcome.Status Applied 'late playable profile'
    Assert-Equal $outcome.Profile $all[-1] 'selected late profile'
    Assert-Equal $fixture.Running $true 'selected profile running'
    Assert-Equal @($fixture.Checks | Where-Object { $_ -like 'Profile*.bat/Video' }).Count 22 'all eligible videos played'
    Assert-Equal @($fixture.Checks | Where-Object { $_ -like '*/Voice' }).Count 2 'two independent finalist calls'

    Reset-Fixture $all 'Missing'
    $fixture.Responses["$($all[0])/Video"] = 'Pass'
    $fixture.Responses["$($all[-1])/Voice"] = 'Pass'
    $fixture.Composition["$($all[0])/$($all[-1])"] = 'Autotune-123.bat'
    Set-Pass 'Autotune-123.bat'
    Set-Pass 'Повторная проверка · Autotune-123.bat'
    $outcome = Invoke-ZmAutotune
    Assert-Equal $outcome.Status Applied 'composition applied'
    Assert-Equal $outcome.Profile 'Autotune-123.bat' 'late voice donor selected'
    Assert-Equal $fixture.Checks.Contains("$($all[-1])/Voice") $true 'donor checked despite unplayable video'
    Assert-Equal $fixture.Checks.Contains('Autotune-123.bat/Voice') $true 'combination voice first run'
    Assert-Equal $fixture.Checks.Contains('Повторная проверка · Autotune-123.bat/Voice') $true 'combination voice second run'
    Assert-Equal ([IO.File]::Exists((Join-Path $directory 'Autotune-123.bat'))) $true 'winner saved'

    # The previously generated file is now an ordinary installed candidate.
    # Its first video failed on this network. Composing the same bytes must not
    # create a copy, repeat a finished check, or remove the user's existing file.
    Reset-Fixture @('first.bat','second.bat','Autotune-123.bat') 'Stopped'
    $fixture.Responses['first.bat/Video'] = 'Pass'
    $fixture.Responses['second.bat/Voice'] = 'Pass'
    $fixture.Composition['first.bat/second.bat'] = 'Autotune-123.bat'
    $outcome = Invoke-ZmAutotune
    Assert-Equal $outcome.Status Partial 're-used existing composition'
    Assert-Equal @($fixture.Checks | Where-Object { $_ -eq 'Autotune-123.bat/Video' }).Count 1 'no duplicate video test'
    Assert-Equal $fixture.Names.Count 3 'no generated copy'
    Assert-Equal ([IO.File]::Exists((Join-Path $directory 'Autotune-123.bat'))) $true 'existing profile retained'

    Reset-Fixture @('only.bat') 'Stopped'
    $fixture.Responses['only.bat/Video'] = 'Pass'
    $fixture.Responses['only.bat/Voice'] = 'OneWay'
    $outcome = Invoke-ZmAutotune
    Assert-Equal $outcome.Status Partial 'one-way voice'
    Assert-Equal $fixture.Running $false 'previous stopped state'
    Assert-Equal $fixture.Label old 'previous label'

    Reset-Fixture @('only.bat')
    Set-Pass 'only.bat'
    $fixture.CancelOn = 'Повторная проверка · only.bat/Video'
    $outcome = Invoke-ZmAutotune
    Assert-Equal $outcome.Status Cancelled 'cancellation during installed verification'
    Assert-Equal $fixture.Command '"C:\fixture\bin\winws.exe" old' 'restored running command'
    Assert-Equal $fixture.Running $true 'restored running state'
    Assert-Equal $fixture.Label old 'restored running label'

    Reset-Fixture @('only.bat')
    Set-Pass 'only.bat'
    $fixture.Responses['Повторная проверка · only.bat/Video'] = 'Unknown'
    $fixture.Responses['Повторная проверка · only.bat/Voice'] = 'Pass'
    $outcome = Invoke-ZmAutotune
    Assert-Equal $outcome.Status Partial 'unverified final player'
    Assert-Equal $outcome.Final.Video.Status Unknown 'final uncertainty retained'
    Assert-Equal $fixture.Command '"C:\fixture\bin\winws.exe" old' 'restored active command on player failure'
    Assert-Equal $fixture.Running $true 'restored active state on player failure'
    Assert-Equal $fixture.Label old 'restored active label on player failure'

    Reset-Fixture @('first.bat','second.bat') 'Missing'
    $fixture.Responses['first.bat/Video'] = 'Pass'
    $fixture.Responses['second.bat/Voice'] = 'Pass'
    $fixture.Composition['first.bat/second.bat'] = 'Autotune-failed.bat'
    Set-Pass 'Autotune-failed.bat'
    $fixture.Responses['Повторная проверка · Autotune-failed.bat/Video'] = 'Pass'
    $outcome = Invoke-ZmAutotune
    Assert-Equal $outcome.Status Partial 'unconfirmed composed service'
    Assert-Equal $fixture.Installed $false 'removed newly registered service'
    Assert-Equal ([IO.File]::Exists((Join-Path $directory 'Autotune-failed.bat'))) $false 'removed failed generated profile'

    Reset-Fixture @('only.bat')
    Set-Pass 'only.bat'
    $fixture.ChangeRoute = $true
    $outcome = Invoke-ZmAutotune
    Assert-Equal $outcome.Status Failed 'route changed'
    Assert-Equal $fixture.Command '"C:\fixture\bin\winws.exe" old' 'rollback on network change'

    Reset-Fixture @('only.bat')
    $fixture.Control = $false
    $outcome = Invoke-ZmAutotune
    Assert-Equal $outcome.Status Inconclusive 'failed control'
    Assert-Equal $fixture.Checks.Count 0 'no manual checks for offline network'

    Reset-Fixture @('only.bat')
    Set-Pass 'Без zapret'
    Set-Pass 'Без zapret · повторная проверка'
    $outcome = Invoke-ZmAutotune
    Assert-Equal $outcome.Status Direct 'direct repeated'
    Assert-Equal $fixture.Running $true 'direct comparison restores previous service'
    'Passed 10 offline autotune worker scenarios.'
} finally {
    foreach ($file in [IO.Directory]::EnumerateFiles($directory)) { [IO.File]::Delete($file) }
    [IO.Directory]::Delete($directory)
}
