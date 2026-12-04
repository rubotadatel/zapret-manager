$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$module = Join-Path (Split-Path -Parent $PSScriptRoot) 'ZapretManager.AutotuneBridge.psm1'
Import-Module $module -Force
$folder = Join-Path ([IO.Path]::GetTempPath()) ('zm-check-' + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($folder)
$result = Join-Path $folder 'result.json'
$cancel = Join-Path $folder 'stop'
$shell = [PowerShell]::Create()
try {
    [IO.File]::WriteAllText("$cancel.alive", '')
    [IO.File]::WriteAllText("$cancel.reply", '{')
    if (Read-ZmCheckMessage "$cancel.reply") { throw 'Malformed JSON was accepted.' }
    Write-ZmCheckMessage "$cancel.reply" @{ Status = 'Pass' }
    if (Read-ZmCheckMessage "$cancel.reply") { throw 'The check ID is required.' }
    Write-ZmCheckMessage "$cancel.reply" @{ Id = [guid]::NewGuid().ToString('N'); Status = 'Pass'; Detail = 'old' }
    [void]$shell.AddScript({
        param($module,$result,$cancel)
        Import-Module $module
        Request-ZmAutotuneCheck -Kind Voice -Profile 'Тест' -ResultPath $result -CancellationPath $cancel
    }).AddArgument($module).AddArgument($result).AddArgument($cancel)
    $job = $shell.BeginInvoke()
    $clock = [Diagnostics.Stopwatch]::StartNew()
    do {
        Start-Sleep -Milliseconds 50
        $prompt = Read-ZmCheckMessage "$result.prompt"
    } until ($prompt -or $clock.Elapsed.TotalSeconds -gt 8)
    if (-not $prompt -or $prompt.Kind -ne 'Voice' -or $job.IsCompleted) { throw 'Incorrect prompt or stale answer accepted.' }
    Write-ZmCheckMessage "$cancel.reply" @{ Id = $prompt.Id; Status = 'Pass'; Detail = 'Test'; HeardPeer = 'Pass'; PeerHeard = 'Fail' }
    if (-not $job.AsyncWaitHandle.WaitOne(4000)) { throw 'Bridge timed out.' }
    $answer = @($shell.EndInvoke($job))
    if ($shell.HadErrors -or $answer.Count -ne 1 -or $answer[0].Status -ne 'Fail' -or $answer[0].PeerHeard -ne 'Fail') {
        throw 'The combined voice result must fail if either direction fails.'
    }
    if ([IO.File]::Exists("$result.prompt")) { throw 'The completed prompt was left active.' }
    [IO.File]::SetLastWriteTimeUtc("$cancel.alive", [datetime]::UtcNow.AddMinutes(-2))
    $stopped = $false
    try { Assert-ZmAutotuneActive $cancel } catch [OperationCanceledException] { $stopped = $true }
    if (-not $stopped) { throw 'Missing owner heartbeat was ignored.' }
    'PASS: request/response, stale answer isolation, one-way Discord audio and lost UI.'
} finally {
    [IO.File]::WriteAllText($cancel, '')
    $shell.Dispose()
    foreach ($path in @($cancel, "$cancel.alive", "$cancel.reply", "$result.prompt")) { [IO.File]::Delete($path) }
    [IO.Directory]::Delete($folder)
}
