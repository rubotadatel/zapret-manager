Set-StrictMode -Version 2.0

function Get-ZmPlayerBrowser {
    foreach ($root in @(${env:ProgramFiles(x86)}, $env:ProgramW6432, $env:ProgramFiles) | Select-Object -Unique) {
        if (-not $root) { continue }
        foreach ($relative in 'Microsoft\Edge\Application\msedge.exe', 'Google\Chrome\Application\chrome.exe') {
            $path = Join-Path $root $relative
            if ([IO.File]::Exists($path)) { return $path }
        }
    }
}

function Initialize-ZmPlayerSession {
    if ('ZapretManager.PlayerSession' -as [type]) { return }
    # A kill-on-close Windows job owns only the browser created with our fresh profile
    # and its descendants. Assign before the first thread runs, including on cancellation.
    Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Text;
namespace ZapretManager {
    public sealed class PlayerSession : IDisposable {
        [StructLayout(LayoutKind.Sequential)] struct Startup {
            public int size; public IntPtr reserved, desktop, title;
            public int x, y, width, height, xChars, yChars, fill, flags;
            public short show, reservedBytes; public IntPtr extra, input, output, error;
        }
        [StructLayout(LayoutKind.Sequential)] struct ProcessInfo {
            public IntPtr process, thread; public int pid, tid;
        }
        [StructLayout(LayoutKind.Sequential)] struct Limits {
            public long processTime, jobTime; public uint flags;
            public UIntPtr workingSetMin, workingSetMax; public uint active;
            public UIntPtr affinity; public uint priority, scheduling;
        }
        [StructLayout(LayoutKind.Sequential)] struct JobLimits {
            public Limits basic;
            public ulong ioRead, ioWrite, ioOther, bytesRead, bytesWritten, bytesOther;
            public UIntPtr processMemory, jobMemory, peakProcess, peakJob;
        }
        [DllImport("kernel32", SetLastError=true)] static extern IntPtr CreateJobObject(IntPtr attr, string name);
        [DllImport("kernel32", SetLastError=true)] static extern bool SetInformationJobObject(IntPtr job, int type, ref JobLimits limits, int len);
        [DllImport("kernel32", SetLastError=true, CharSet=CharSet.Unicode)] static extern bool CreateProcess(
            string app, StringBuilder cmd, IntPtr pa, IntPtr ta, bool inherit, uint flags, IntPtr env,
            string cwd, ref Startup startup, out ProcessInfo pi);
        [DllImport("kernel32", SetLastError=true)] static extern bool AssignProcessToJobObject(IntPtr job, IntPtr process);
        [DllImport("kernel32", SetLastError=true)] static extern uint ResumeThread(IntPtr thread);
        [DllImport("kernel32")] static extern bool TerminateProcess(IntPtr process, uint code);
        [DllImport("kernel32")] static extern uint WaitForSingleObject(IntPtr handle, uint timeout);
        [DllImport("kernel32")] static extern bool CloseHandle(IntPtr handle);
        IntPtr job, process;
        public PlayerSession(string exe, string arguments) {
            job = CreateJobObject(IntPtr.Zero, null);
            if (job == IntPtr.Zero) throw new Win32Exception();
            ProcessInfo pi = new ProcessInfo();
            try {
                var limits = new JobLimits(); limits.basic.flags = 0x2000; // KILL_ON_JOB_CLOSE
                if (!SetInformationJobObject(job, 9, ref limits, Marshal.SizeOf(limits))) throw new Win32Exception();
                var startup = new Startup(); startup.size = Marshal.SizeOf(startup);
                var command = new StringBuilder("\"" + exe + "\" " + arguments);
                if (!CreateProcess(exe, command, IntPtr.Zero, IntPtr.Zero, false, 4, IntPtr.Zero,
                        System.IO.Path.GetDirectoryName(exe), ref startup, out pi)) throw new Win32Exception();
                process = pi.process;
                if (!AssignProcessToJobObject(job, process) || ResumeThread(pi.thread) == 0xffffffff)
                    throw new Win32Exception();
            } catch {
                if (process != IntPtr.Zero) TerminateProcess(process, 1);
                Dispose(); throw;
            } finally { if (pi.thread != IntPtr.Zero) CloseHandle(pi.thread); }
        }
        public bool Exited { get { return WaitForSingleObject(process, 0) == 0; } }
        public void Dispose() {
            if (job != IntPtr.Zero) { CloseHandle(job); job = IntPtr.Zero; }
            if (process != IntPtr.Zero) { WaitForSingleObject(process, 2000); CloseHandle(process); process = IntPtr.Zero; }
        }
    }
}
'@ -ErrorAction Stop
}

function Get-ZmPlayerPage {
    param([string]$VideoId)
    $html = @'
<!doctype html><html lang="ru"><meta charset="utf-8">
<meta name="referrer" content="strict-origin-when-cross-origin">
<title>Zapret Manager · Проверка YouTube</title>
<style>body{background:#17191d;color:#f6f7fa;font:16px/1.5 system-ui;margin:16px auto;width:min(92vw,840px)}h1{font-size:20px}#frame{aspect-ratio:16/9}iframe{width:100%;height:100%;border:0}</style>
<h1>Проверка воспроизведения YouTube</h1>
<div id="frame"><div id="player"></div></div>
<p id="message">Оставьте видео на экране до завершения проверки.</p>
<button id="manual" hidden>Запустить проверку воспроизведения</button>
<script>
const label = document.getElementById('message');
const manual = document.getElementById('manual');
let player, visible = false, ready = false, blocked = false, errorCode = 0;
let requestAt = null, startedAt = null, startup = -1, played = 0;
let buffers = 0, bufferMs = 0, bufferingAt = null, interruption = '';
let lastPosition = null, lastTick = null, previousState = -1, sending = false;
function onScreen() { return !document.hidden && visible; }
function begin() {
  requestAt = performance.now();
  blocked = false;
  manual.hidden = true;
  player.mute();
  player.playVideo();
}
function checkVisibility() {
  if (!onScreen() && requestAt !== null) interruption = 'hidden';
  if (ready && onScreen() && !blocked && requestAt === null) begin();
}
manual.onclick = () => { if (ready && onScreen() && blocked) begin(); };
new IntersectionObserver(entries => {
  visible = entries[0].intersectionRatio > 0.5;
  checkVisibility();
}, {threshold:[0, 0.5, 0.51, 1]}).observe(document.getElementById('frame'));
document.addEventListener('visibilitychange', checkVisibility);
window.onYouTubeIframeAPIReady = function () {
  player = new YT.Player('player', {
    videoId:'__VIDEO_ID__', width:'100%', height:'100%',
    playerVars:{origin:location.origin, playsinline:1, controls:1},
    events:{
      onReady() { ready = true; checkVisibility(); },
      onAutoplayBlocked() {
        blocked = true;
        requestAt = null;
        interruption = '';
        manual.hidden = false;
        label.textContent = 'Браузер ждёт вашего разрешения. Нажмите кнопку под плеером.';
      },
      onStateChange(e) {
        const now = performance.now();
        if (e.data === 2 && requestAt !== null) interruption = 'paused';
        if (startedAt === null) return;
        const edge = Math.min(now, startedAt + 20000);
        if (bufferingAt !== null) { bufferMs += edge - bufferingAt; bufferingAt = null; }
        if (e.data === 3 && now < startedAt + 20000) { buffers++; bufferingAt = edge; }
      },
      onError(e) { errorCode = Number(e.data) || 1; }
    }
  });
};
const script = document.createElement('script');
script.src = 'https://www.youtube.com/iframe_api';
document.head.appendChild(script);
async function sample() {
  const now = performance.now(), active = onScreen();
  const state = ready ? player.getPlayerState() : -1;
  const position = ready ? player.getCurrentTime() : 0;
  const interval = lastTick === null ? 0 : now - lastTick;
  const delta = lastPosition === null ? 0 : (position - lastPosition) * 1000;
  if (startedAt !== null && lastPosition !== null && interval > 0 &&
      (delta < -500 || delta > interval * 1.65 + 150)) interruption = 'seek';
  if (active && !interruption && requestAt !== null && state === 1 && previousState === 1 &&
      interval > 0 && interval < 2500 && delta > 0 && delta <= interval * 1.65 + 150) {
    if (startedAt === null) { startedAt = now; startup = Math.round(now - requestAt); }
    else {
      const observed = Math.max(0, Math.min(now, startedAt + 20000) - lastTick);
      played += Math.min(delta, interval) * observed / interval;
    }
  }
  previousState = active && !blocked ? state : -1;
  lastTick = now;
  lastPosition = active ? position : null;
  let phase = 'waiting';
  if (errorCode) phase = 'error';
  else if (interruption) phase = interruption;
  else if (!active || blocked) phase = 'gesture';
  else if (state === 0) phase = 'ended';
  else if (requestAt !== null && (state === 1 || state === 3)) phase = 'media';
  else if (!ready) phase = 'loading';
  if (sending) return;
  sending = true;
  try {
    const windowMs = startedAt === null ? 0 : Math.min(now - startedAt, 20000);
    const ongoing = bufferingAt === null ? 0 : Math.min(now, startedAt + 20000) - bufferingAt;
    const elapsed = requestAt === null ? 0 : now - requestAt;
    const path = [phase, startup, Math.round(played), buffers, Math.round(bufferMs + ongoing),
                  errorCode, Math.floor(windowMs), Math.floor(elapsed)].join('/');
    await fetch('report/' + path, {cache:'no-store', credentials:'omit', referrerPolicy:'same-origin'});
  } catch (_) {} finally { sending = false; }
}
setInterval(sample, 500);
</script></html>
'@
    return $html.Replace('__VIDEO_ID__', $VideoId)
}

function Read-ZmPlayerRequest {
    param([Net.Sockets.NetworkStream]$Stream)
    # Browsers can open speculative idle connections. Bound each read and the whole header.
    $Stream.ReadTimeout = 400
    $bytes = [byte[]]::new(8192)
    $length = 0
    $clock = [Diagnostics.Stopwatch]::StartNew()
    while ($length -lt $bytes.Length -and $clock.ElapsedMilliseconds -lt 800) {
        $count = $Stream.Read($bytes, $length, $bytes.Length - $length)
        if ($count -eq 0) { return }
        $length += $count
        $request = [Text.Encoding]::ASCII.GetString($bytes, 0, $length)
        if ($request.Contains("`r`n`r`n")) { return $request }
    }
}

function Write-ZmPlayerResponse {
    param([Net.Sockets.NetworkStream]$Stream, [string]$Status, [string]$Body = '')
    $bytes = [Text.Encoding]::UTF8.GetBytes($Body)
    $headers = "HTTP/1.1 $Status`r`nContent-Type: text/html; charset=utf-8`r`nContent-Length: $($bytes.Length)`r`nCache-Control: no-store`r`nX-Frame-Options: DENY`r`nReferrer-Policy: strict-origin-when-cross-origin`r`nConnection: close`r`n`r`n"
    $headerBytes = [Text.Encoding]::ASCII.GetBytes($headers)
    $Stream.WriteTimeout = 700
    $Stream.Write($headerBytes, 0, $headerBytes.Length)
    if ($bytes.Length) { $Stream.Write($bytes, 0, $bytes.Length) }
}

function Remove-ZmPlayerProfile {
    param([IO.DirectoryInfo]$Directory)

    # Windows PowerShell 5.1 can descend into directory junctions with Remove-Item -Recurse.
    # A browser profile owns the link itself, never the directory that it points to.
    if (-not ($Directory.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        foreach ($entry in $Directory.EnumerateFileSystemInfos()) {
            if ($entry -is [IO.DirectoryInfo]) {
                Remove-ZmPlayerProfile $entry
            } else {
                if (-not ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint) -and $entry.IsReadOnly) {
                    $entry.IsReadOnly = $false
                }
                $entry.Delete()
            }
        }
    }
    $Directory.Delete()
}

function Invoke-ZmPlayerAttempt {
    [CmdletBinding()]
    param(
        [scriptblock]$IsCancelled,
        [ValidatePattern('^[a-zA-Z0-9_-]{11}$')][string]$VideoId = 'M7lc1UVf-VE',
        [ValidateRange(30, 120)][int]$TimeoutSeconds = 45
    )
    $result = [pscustomobject]@{
        Status = 'Unknown'; Detail = 'Проверка видео не завершена.'; VideoId = $VideoId
        StartupMs = $null; PlayedSeconds = 0.0; BufferingCount = 0; BufferingMs = 0; WindowMs = 0; ErrorCode = $null
    }
    $listener = $null
    $session = $null
    $profile = $null
    try {
        if ($IsCancelled -and (& $IsCancelled)) { throw [OperationCanceledException]::new() }
        $browser = Get-ZmPlayerBrowser
        if (-not $browser) {
            $result.Detail = 'Не найден установленный для системы Microsoft Edge или Google Chrome.'
            return $result
        }
        Initialize-ZmPlayerSession
        $nonce = [Guid]::NewGuid().ToString('N')
        $base = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
        $candidate = [IO.Path]::GetFullPath((Join-Path $base "ZapretPlayer-$nonce"))
        if (-not [string]::Equals([IO.Path]::GetDirectoryName($candidate), $base.TrimEnd('\'), [StringComparison]::OrdinalIgnoreCase)) {
            throw 'Unexpected temporary profile path.'
        }
        $null = New-Item -ItemType Directory -Path $candidate -ErrorAction Stop
        $profile = $candidate
        $page = Get-ZmPlayerPage $VideoId
        $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
        $listener.Start()
        $authority = "127.0.0.1:$($listener.LocalEndpoint.Port)"
        $prefix = "/$nonce/"
        $address = "http://$authority$prefix"
        $arguments = '--user-data-dir="{0}" --no-first-run --no-default-browser-check --disable-background-mode --disable-sync --no-proxy-server --app="{1}"' -f $profile, $address
        $session = [ZapretManager.PlayerSession]::new($browser, $arguments)
        $clock = [Diagnostics.Stopwatch]::StartNew()
        $phase = ''
        $lastReport = -10000
        $reportPattern = '^' + $prefix + 'report/(waiting|loading|gesture|hidden|paused|seek|ended|media|error)/(-1|\d{1,7})/(\d{1,7})/(\d{1,5})/(\d{1,7})/(\d{1,3})/(\d{1,7})/(\d{1,7})$'
        while ($clock.Elapsed.TotalSeconds -lt $TimeoutSeconds) {
            if ($IsCancelled -and (& $IsCancelled)) { throw [OperationCanceledException]::new() }
            if ($session.Exited) { $result.Detail = 'Окно проверки закрыто.'; return $result }
            if (-not $listener.Pending()) { Start-Sleep -Milliseconds 80; continue }
            $client = $listener.AcceptTcpClient()
            try {
                $stream = $client.GetStream()
                $request = Read-ZmPlayerRequest $stream
                if (-not $request) { continue }
                if ($request -notmatch ('(?im)^Host: ' + [regex]::Escape($authority) + '\r?$') -or
                    $request -notmatch '^GET ([^ ]+) HTTP/1\.[01]\r\n') {
                    Write-ZmPlayerResponse $stream '400 Bad Request'; continue
                }
                $path = $Matches[1]
                if ($path -ceq $prefix) { Write-ZmPlayerResponse $stream '200 OK' $page; continue }
                if ($path -cnotmatch $reportPattern) { Write-ZmPlayerResponse $stream '404 Not Found'; continue }
                $phase = $Matches[1]
                $startup = [int]$Matches[2]
                $played = [int]$Matches[3]
                $result.PlayedSeconds = [Math]::Round($played / 1000.0, 3)
                $result.BufferingCount = [int]$Matches[4]
                $result.BufferingMs = [int]$Matches[5]
                $playerError = [int]$Matches[6]
                $result.WindowMs = [int]$Matches[7]
                $elapsed = [int]$Matches[8]
                if ($startup -ge 0) { $result.StartupMs = $startup }
                $lastReport = $clock.ElapsedMilliseconds
                Write-ZmPlayerResponse $stream '204 No Content'
                if ($phase -eq 'error') {
                    $result.ErrorCode = $playerError
                    $result.Detail = switch ($playerError) {
                        100 { 'Тестовый ролик удалён или закрыт.' }
                        { $_ -in 101, 150 } { 'Владелец ролика запретил встраивание.' }
                        153 { 'YouTube не принял идентификацию встроенного плеера.' }
                        default { "Плеер YouTube сообщил об ошибке $playerError." }
                    }
                    return $result
                }
                if ($phase -in 'hidden', 'paused', 'seek', 'ended') {
                    $result.Detail = 'Измерение прервано: окно скрыто, видео остановлено, перемотано или завершилось.'
                    return $result
                }
                if ($phase -ne 'media') { continue }
                if ($startup -gt 10000 -or ($startup -lt 0 -and $elapsed -gt 10000)) {
                    $result.Status = 'Fail'
                    $result.Detail = 'Видео не начало воспроизводиться за 10 секунд.'
                    return $result
                }
                if ($result.BufferingMs -gt 3000) {
                    $result.Status = 'Fail'
                    $result.Detail = 'Суммарная буферизация после старта превысила 3 секунды.'
                    return $result
                }
                if ($startup -ge 0 -and $result.WindowMs -ge 20000) {
                    if ($played -ge 15000) {
                        $result.Status = 'Pass'
                        $result.Detail = 'За 20 секунд наблюдения воспроизведено не менее 15 секунд видео.'
                    } else {
                        $result.Status = 'Fail'
                        $result.Detail = 'За 20 секунд наблюдения воспроизведено менее 15 секунд видео.'
                    }
                    return $result
                }
            } catch [IO.IOException] {
                # Ignore abandoned or speculative browser sockets.
            } finally { $client.Close() }
        }
        if ($clock.ElapsedMilliseconds - $lastReport -gt 3000) {
            $result.Detail = 'Не получен актуальный ответ страницы проверки.'
        } elseif ($phase -eq 'media') {
            $result.Detail = 'Истекло время проверки до завершения 20-секундного окна наблюдения.'
        } elseif ($phase -eq 'gesture') {
            $result.Detail = 'Проверке требуется видимый плеер с разрешённым воспроизведением.'
        } else {
            $result.Detail = 'Плеер YouTube не начал проверяемое воспроизведение.'
        }
    } catch [OperationCanceledException] {
        throw
    } catch {
        $result.Detail = 'Не удалось провести проверку видео: ' + $_.Exception.GetBaseException().Message
    } finally {
        if ($listener) { $listener.Stop() }
        if ($session) { $session.Dispose() }
        if ($profile -and [string]::Equals($profile, (Join-Path $base "ZapretPlayer-$nonce"), [StringComparison]::OrdinalIgnoreCase)) {
            for ($attempt = 0; $attempt -lt 5 -and [IO.Directory]::Exists($profile); $attempt++) {
                try { Remove-ZmPlayerProfile ([IO.DirectoryInfo]::new($profile)) }
                catch { Start-Sleep -Milliseconds 100 }
            }
        }
    }
    return $result
}

function Invoke-ZmYouTubePlaybackTest {
    [CmdletBinding()]
    param(
        [scriptblock]$IsCancelled,
        [ValidatePattern('^[a-zA-Z0-9_-]{11}$')][string]$VideoId = 'M7lc1UVf-VE',
        [ValidatePattern('^[a-zA-Z0-9_-]{11}$')][string]$FallbackVideoId = 'aqz-KE-bpKQ',
        [ValidateRange(30, 120)][int]$TimeoutSeconds = 45
    )
    $result = Invoke-ZmPlayerAttempt -VideoId $VideoId -TimeoutSeconds $TimeoutSeconds -IsCancelled $IsCancelled
    if ($result.ErrorCode -in 100, 101, 150 -and $VideoId -cne $FallbackVideoId) {
        $result = Invoke-ZmPlayerAttempt -VideoId $FallbackVideoId -TimeoutSeconds $TimeoutSeconds -IsCancelled $IsCancelled
    }
    return $result
}

Export-ModuleMember -Function Invoke-ZmYouTubePlaybackTest
