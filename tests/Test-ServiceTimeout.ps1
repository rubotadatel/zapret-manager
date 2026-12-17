$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0
$project = Split-Path -Parent $PSScriptRoot
$module = Import-Module (Join-Path $project 'ZapretManager.Service.psm1') -PassThru -Force
$state = @{
    Calls = [Collections.Generic.List[string]]::new()
    Status = 'Running'; Command = 'classic'; Label = 'classic.bat'
    Failure = ''; Killed = 0; Closed = 0; Released = 0; ServiceClosed = 0
}

# Use the production wait, switch and recovery paths, substituting only their
# OS boundary. No installed service, real engine process or registry is used.
& $module {
    param($test)
    $script:f = $test
    Initialize-ZapretServiceApi
    if ($script:serviceTransitionMs -ne 12000) { throw 'Unexpected production service deadline.' }
    $script:serviceTransitionMs = 100
    function script:Get-ZapretState {
        [pscustomobject]@{
            ServiceStatus = $f.Status; Running = $f.Status -eq 'Running'
            ServiceCommand = $f.Command; ActiveProfile = $f.Label
            InstallPath = 'fixture'; Profiles = @('classic.bat','second.bat')
        }
    }
    function script:Assert-ZapretNoOtherEngine { param([switch]$AllowManaged) }
    function script:Get-ZapretServiceCommandLine { param($Path,$Name) [IO.Path]::GetFileNameWithoutExtension($Name) }
    function script:Assert-ZapretTrustedServiceCommand { param($Command,$Profile) if ($Command -notin 'classic','second') { throw 'trusted service check failed' } }
    function script:Get-ZapretServiceValue { param($Name) if ($Name -ne 'ImagePath') { throw 'Unexpected registry access.' }; $f.Command }
    function script:Set-ZapretServiceCommand {
        param($Command)
        if ($f.Status -ne 'Stopped') { throw 'Command changed while service was busy.' }
        $f.Calls.Add("command-$Command")
        $f.Command = $Command
    }
    function script:Set-ZapretProfileLabel { param($Profile) $f.Label = $Profile }
    function script:Get-Service {
        param($Name, $ErrorAction)
        if ($Name -ne 'zapret') { throw 'Unexpected service' }
        $obj = [pscustomobject]@{ Status = $f.Status; State = $f }
        $obj | Add-Member ScriptMethod Refresh { $this.Status = $this.State.Status }
        $obj | Add-Member ScriptMethod Dispose { $this.State.ServiceClosed++ }
        $obj
    }
    function script:Get-ZapretManagedProcess {
        $obj = [pscustomobject]@{State=$f}
        $obj | Add-Member ScriptMethod WaitForExit {
            param([int]$Milliseconds)
            if ($Milliseconds -lt 0 -or $Milliseconds -gt 100) { throw 'Unlimited wait for old process.' }
            $this.State.Calls.Add('wait-old')
            $this.State.Failure -ne 'old-process'
        }
        $obj | Add-Member ScriptMethod Dispose { $this.State.Released++ }
        $obj
    }
    function script:Start-ZapretServiceControl {
        param([bool]$Running)
        $f.Calls.Add("request-$Running")
        $obj = [pscustomobject]@{State=$f; ExitCode=0; HasExited=$true}
        if ($f.Failure -eq 'request-stop' -and -not $Running) {
            $obj.HasExited = $false
        } elseif ($f.Failure -eq 'stop-pending' -and -not $Running) {
            $f.Status='StopPending'
        } elseif ($f.Failure -eq 'start-pending' -and $Running) {
            $f.Status='StartPending'
        } elseif ($f.Failure -eq 'denied' -and $Running -and $f.Command -eq 'second') {
            $obj.ExitCode=5
        } else {
            $f.Status = if ($Running) { 'Running' } else { 'Stopped' }
        }
        $obj | Add-Member ScriptMethod WaitForExit {
            param([int]$Milliseconds)
            if ($Milliseconds -lt 0 -or $Milliseconds -gt 100) { throw 'Unlimited control wait.' }
            $this.HasExited
        }
        $obj | Add-Member ScriptMethod Kill { $this.State.Killed++ }
        $obj | Add-Member ScriptMethod Dispose { $this.State.Closed++ }
        $obj
    }
} $state

function Check([bool]$Condition, [string]$Message) { if (-not $Condition) { throw $Message } }
function Run-Switch([string]$Failure, [string]$Expected) {
    $state.Calls.Clear()
    $state.Failure = $Failure
    $state.Command = 'classic'
    $state.Label = 'classic.bat'
    $state.Status = 'Running'
    $state.Killed = $state.Closed = $state.Released = $state.ServiceClosed = 0
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $reason = ''
    try { Switch-ZapretProfile second.bat (& $module { Get-ZapretState }) }
    catch { $reason = $_.Exception.GetBaseException().Message }
    Check ($timer.ElapsedMilliseconds -lt 3000) "$Failure exceeded the test deadline"
    Check ($reason.Contains($Expected) -and ($Expected -or -not $reason)) "$Failure expected '$Expected', got '$reason'"
    $count = @($state.Calls | Where-Object { $_ -like 'request-*' }).Count
    Check ($state.Closed -eq $count -and $state.Released -eq 1 -and $state.ServiceClosed -ge $count) "$Failure leaked handles"
}
foreach ($case in 'stop-pending','request-stop','old-process') {
    $text = switch ($case) {
        'stop-pending' { 'Windows продолжает остановку' }
        'old-process' { 'процесс прежнего движка' }
        'request-stop' { 'не подтвердила остановку' }
    }
    Run-Switch $case $text
    $expectedCalls = if ($case -eq 'old-process') { 'request-False,wait-old' } else { 'request-False' }
    Check (($state.Calls -join ',') -ceq $expectedCalls) "Unsafe switch after failed stop: $($state.Calls)"
    Check ($state.Command -eq 'classic' -and $state.Label -eq 'classic.bat') 'Failed stop replaced configuration'
    Check ($state.Killed -eq [int]($case -eq 'request-stop')) 'Only the blocked SCM client may be stopped'
}
foreach ($pending in 'StopPending','StartPending') {
    $state.Status = $pending
    $state.Calls.Clear()
    foreach ($target in $false,$true) {
        try { Set-ZapretServiceRunning $target; throw 'Pending service accepted a second request' }
        catch { if ($_.Exception.Message -notlike "*$pending*") { throw } }
    }
    Check (-not $state.Calls.Count) 'Another command was sent in a pending state'
}
Run-Switch 'start-pending' 'StartPending'
Check ($state.Command -eq 'second' -and $state.Label -eq 'second.bat') 'Pending startup left inconsistent service metadata'
Check (($state.Calls -join ',') -ceq 'request-False,wait-old,command-second,request-True') 'Rollback attempted while starting'
Run-Switch 'denied' '(5)'
Check ($state.Command -eq 'classic' -and $state.Status -eq 'Running' -and $state.Label -eq 'classic.bat') 'Safe rollback lost original configuration'
Run-Switch '' ''
Check ($state.Command -eq 'second' -and $state.Status -eq 'Running' -and $state.Label -eq 'second.bat') 'Retry after recovery failed'
'PASS: bounded SCM calls, pending transitions, old process timeout, cleanup, safe rollback and retry.'
