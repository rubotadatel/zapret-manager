# Run with Windows PowerShell 5.1. The fixture contacts only its own loopback listener.
# Node.js executes the inline player logic with a simulated clock and player.
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
$modulePath = Join-Path (Split-Path -Parent $PSScriptRoot) 'ZapretManager.YouTube.psm1'
Import-Module -Name $modulePath -Force

@'
const fs = require('fs'), vm = require('vm'), assert = require('assert').strict;
const page = fs.readFileSync(process.argv[2], 'utf8').match(/<script>([\s\S]*?)<\/script>/)[1];
function fixture() {
  let state = 1, position = 0, clock = 0, sample, view, notifyVisibility, events, report;
  const elements = {}, document = {hidden:false, head:{appendChild(){}}, createElement(){return {}},
    getElementById(id){return elements[id] || (elements[id] = {})}, addEventListener(name,fn){notifyVisibility=fn}};
  const player = {getCurrentTime:()=>position, getPlayerState:()=>state, mute(){}, playVideo(){}};
  const env = {window:{}, document, location:{origin:'http://127.0.0.1:1234'}, performance:{now:()=>clock},
    setInterval(fn){sample=fn}, fetch:async path=>{report=path.split('/')},
    IntersectionObserver:class {constructor(fn){view=fn} observe(){}},
    YT:{Player:function(id, opts){events=opts.events; return player}}};
  vm.runInNewContext(page, env); env.window.onYouTubeIframeAPIReady();
  events.onReady(); view([{intersectionRatio:1}]);
  return {events, elements, hide(){document.hidden=true;notifyVisibility()}, state(n){state=n; events.onStateChange({data:n})},
    async tick(progress=0.5){clock+=500; position+=progress; await sample(); return report}};
}
(async () => {
  let f=fixture(), report;
  for(let i=0;i<45;i++) report=await f.tick();
  assert.equal(report[1],'media'); assert.equal(+report[3],20000); assert.equal(+report[7],20000);
  assert.equal((await f.tick(90))[1],'seek');
  f=fixture(); for(let i=0;i<8;i++) await f.tick();
  f.state(3); for(let i=0;i<7;i++) report=await f.tick(0);
  assert.equal(+report[4],1); assert.equal(+report[5],3500);
  f.state(1); f.state(2); assert.equal((await f.tick(0))[1],'paused');
  f=fixture(); await f.tick(); f.hide(); assert.equal((await f.tick(0))[1],'hidden');
  f=fixture(); f.events.onAutoplayBlocked();
  for(let i=0;i<25;i++) report=await f.tick(0);
  assert.equal(report[1],'gesture'); assert.equal(+report[2],-1); assert.equal(+report[8],0);
  f.elements.manual.onclick(); await f.tick(); report=await f.tick();
  assert(+report[2]>=0 && +report[2]<=1000,'manual gesture must restart the startup clock');
  console.log('Player clock, buffering, seek, pause and manual start passed.');
})().catch(err=>{console.error(err); process.exitCode=1});
'@ | & node - $modulePath
if ($LASTEXITCODE -ne 0) { throw 'Player simulation failed.' }

$temp = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
$name = 'ZmVideoFixture-' + [Guid]::NewGuid().ToString('N')
$folder = Join-Path $temp $name
$null = New-Item -ItemType Directory -Path $folder
try {
    $exe = Join-Path $folder 'fixture.exe'
    Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Net;
using System.Threading;
class Fixture {
    static int Main(string[] args) {
        string address = null, profile = null;
        foreach (var arg in args) {
            if (arg.StartsWith("--app=")) address = arg.Substring(6);
            if (arg.StartsWith("--user-data-dir=")) profile = arg.Substring(16);
        }
        var uri = new Uri(address);
        if (!IPAddress.IsLoopback(IPAddress.Parse(uri.Host)) || Directory.GetFileSystemEntries(profile).Length != 0) return 1;
        using (var web = new WebClient()) {
            web.Proxy = null;
            string page = web.DownloadString(uri);
            if (!page.Contains("https://www.youtube.com/iframe_api")) return 2;
            try { web.DownloadData(new Uri(uri, "/wrong/report/media/500/18000/0/0/0/20000/20500")); return 3; }
            catch(WebException e) { if (((HttpWebResponse)e.Response).StatusCode != HttpStatusCode.NotFound) return 4; }
            File.AppendAllText(Path.Combine(AppDomain.CurrentDomain.BaseDirectory, "profiles"), profile + Environment.NewLine);
            string report = Environment.GetEnvironmentVariable("ZM_PLAYBACK_TEST_REPORT");
            if (report == "fallback") report = page.Contains("videoId:'M7lc1UVf-VE'")
                ? "error/-1/0/0/0/101/0/0" : "media/850/16500/1/180/0/20000/20850";
            while (true) { web.DownloadData(new Uri(uri, "report/" + report)); Thread.Sleep(150); }
        }
    }
}
'@ -OutputType ConsoleApplication -OutputAssembly $exe
    & (Get-Module ZapretManager.YouTube) {
        param($exe)
        function Get-ZmPlayerBrowser { return $exe }
        $cases = @{
            'media/10000/15000/1/3000/0/20000/30000' = 'Pass'
            'media/10001/19000/0/0/0/20000/30001' = 'Fail'
            'media/-1/0/0/0/0/0/10001' = 'Fail'
            'media/850/14999/0/0/0/20000/20850' = 'Fail'
            'media/850/16000/1/3001/0/20000/20850' = 'Fail'
            'hidden/850/10000/0/0/0/15000/15850' = 'Unknown'
            'paused/850/10000/0/0/0/15000/15850' = 'Unknown'
            'seek/850/10000/0/0/0/15000/15850' = 'Unknown'
            'error/-1/0/0/0/153/0/0' = 'Unknown'
            'fallback' = 'Pass'
        }
        foreach ($report in $cases.Keys) {
            $env:ZM_PLAYBACK_TEST_REPORT = $report
            $out = Invoke-ZmYouTubePlaybackTest
            if ($out.Status -ne $cases[$report]) { throw "Unexpected outcome for $report : $($out.Status) $($out.Detail)" }
            if ($report -eq 'fallback' -and ($out.VideoId -ne 'aqz-KE-bpKQ' -or $out.BufferingMs -ne 180 -or $out.StartupMs -ne 850)) {
                throw 'Fallback or returned metrics incorrect.'
            }
        }
        $env:ZM_PLAYBACK_TEST_REPORT = 'media/850/15000/0/0/0/19999/20849'
        $clock = [Diagnostics.Stopwatch]::StartNew()
        try {
            $null = Invoke-ZmYouTubePlaybackTest -IsCancelled { $clock.ElapsedMilliseconds -gt 2200 }
            throw 'Premature pass before the 20-second observation window, or cancellation ignored.'
        } catch [OperationCanceledException] { }
    } $exe
    $profiles = @(Get-Content -LiteralPath (Join-Path $folder 'profiles'))
    if ($profiles.Count -ne 12 -or @($profiles | Select-Object -Unique).Count -ne 12) { throw 'Probe sessions were not isolated.' }
    foreach ($profile in $profiles) {
        if ([IO.Directory]::Exists($profile)) { throw "Probe left its temporary profile: $profile" }
    }
    $cleanupProfile = [IO.Directory]::CreateDirectory((Join-Path $folder 'cleanup-profile'))
    $outsideProfile = [IO.Directory]::CreateDirectory((Join-Path $folder 'outside-profile'))
    $sentinel = Join-Path $outsideProfile.FullName 'untouched.txt'
    [IO.File]::WriteAllText($sentinel, 'preserve')
    $readOnly = Join-Path $cleanupProfile.FullName 'cache.dat'
    [IO.File]::WriteAllText($readOnly, 'cache')
    [IO.File]::SetAttributes($readOnly, [IO.FileAttributes]::ReadOnly)
    $junction = Join-Path $cleanupProfile.FullName 'redirected-cache'
    [void](New-Item -ItemType Junction -Path $junction -Target $outsideProfile.FullName)
    & (Get-Module ZapretManager.YouTube) { param($profileDir) Remove-ZmPlayerProfile $profileDir } $cleanupProfile
    if ([IO.Directory]::Exists($cleanupProfile.FullName)) { throw 'Profile cleanup incomplete.' }
    if ([IO.File]::ReadAllText($sentinel) -cne 'preserve') { throw 'Profile cleanup followed a directory junction.' }
    'Thresholds, classifications, fallback, cancellation and profile isolation passed.'
} finally {
    [Environment]::SetEnvironmentVariable('ZM_PLAYBACK_TEST_REPORT', $null, 'Process')
    if ([IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($folder)) -eq $temp.TrimEnd('\') -and
        [IO.Path]::GetFileName($folder) -ceq $name) {
        Remove-Item -LiteralPath $folder -Recurse -Force
    }
}
