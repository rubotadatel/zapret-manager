Set-StrictMode -Version 2.0

function Get-MonitorStorePath {
    Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'ZapretManager\monitor-sites.json'
}

function Get-DefaultMonitorSites {
    foreach ($pair in @(
        @('Google', 'https://www.google.com/generate_204'),
        @('Яндекс', 'https://ya.ru/'),
        @('AWS', 'https://checkip.amazonaws.com/'),
        @('Cloudflare', 'https://www.cloudflare.com/cdn-cgi/trace')
    )) {
        [pscustomobject]@{ Name = $pair[0]; Url = $pair[1]; IsCustom = $false }
    }
}

function ConvertTo-MonitorSite {
    param([string]$Url)

    $address = $Url.Trim()
    if (-not $address -or $address.Length -gt 4096 -or $address -match '[\s\\\p{Cc}]') {
        throw 'Введите адрес сайта, например https://example.org.'
    }
    if ($address -notmatch '^https?://') {
        if ($address -match '^[a-z][a-z0-9+.-]*:(?!\d+(?:[/?#]|$))' -or $address.StartsWith('/')) {
            throw 'Поддерживаются только адреса HTTP и HTTPS.'
        }
        $address = 'https://' + $address
    }

    [uri]$parsed = $null
    if (-not [uri]::TryCreate($address, [UriKind]::Absolute, [ref]$parsed) -or
        $parsed.Scheme -notin 'https', 'http' -or -not $parsed.Host -or $parsed.Port -lt 1) {
        throw 'Не удалось прочитать адрес сайта.'
    }
    if ($parsed.UserInfo -or $address -match '^https?://[^/?#]*@') {
        throw 'Укажите адрес сайта без логина и пароля.'
    }
    $builder = [UriBuilder]::new($parsed)
    $builder.Host = $parsed.IdnHost
    $builder.Fragment = ''
    $uri = $builder.Uri
    $label = $uri.Authority
    if ($uri.AbsolutePath -cne '/') { $label += $uri.AbsolutePath }
    [pscustomobject]@{ Name = $label; Url = $uri.AbsoluteUri; IsCustom = $true }
}

function Get-ZapretMonitorSites {
    [CmdletBinding()]
    param([string]$Path = (Get-MonitorStorePath), [switch]$DefaultsOnly)

    $defaults = @(Get-DefaultMonitorSites)
    $defaults
    if ($DefaultsOnly -or -not [IO.File]::Exists($Path)) { return }

    try {
        # Allow the settings writer to atomically replace this file while a window reads it.
        $share = [IO.FileShare]::Read -bor [IO.FileShare]::Delete
        $stream = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, $share)
        try {
            if ($stream.Length -gt 2MB) { throw 'Invalid settings size.' }
            $reader = [IO.StreamReader]::new($stream)
            try { $saved = ConvertFrom-Json -InputObject $reader.ReadToEnd() -ErrorAction Stop }
            finally { $reader.Dispose() }
        } finally { $stream.Dispose() }
        if ($saved.Version -ne 1 -or $saved.Urls -isnot [array] -or $saved.Urls.Count -gt 60) {
            throw 'Invalid settings format.'
        }
        $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        foreach ($site in $defaults) { $null = $seen.Add($site.Url) }
        foreach ($address in $saved.Urls) {
            if ($address -isnot [string]) { throw 'Invalid site address.' }
            $site = ConvertTo-MonitorSite $address
            if ($seen.Add($site.Url)) { $site }
        }
    } catch {
        throw 'Не удалось прочитать список пользовательских сайтов.'
    }
}

function Update-MonitorStore {
    param([string]$Path, $Site, [switch]$Remove)

    $mutex = [Threading.Mutex]::new($false, 'Local\ZapretManager.MonitorSites')
    $locked = $false
    $temp = $null
    try {
        try { $locked = $mutex.WaitOne(2000) } catch [Threading.AbandonedMutexException] { $locked = $true }
        if (-not $locked) { throw 'Список сайтов занят другим окном. Попробуйте ещё раз.' }
        $sites = @(Get-ZapretMonitorSites -Path $Path)
        $existing = $sites | Where-Object Url -ceq $Site.Url | Select-Object -First 1
        $urls = @($sites | Where-Object { $_.IsCustom -and $_.Url -cne $Site.Url } | ForEach-Object { $_.Url })
        if ($Remove) {
            if (-not $existing) { return }
            if (-not $existing.IsCustom) { throw 'Этот сайт входит в основной список.' }
        } else {
            if ($existing) { throw 'Такой адрес уже есть в списке.' }
            if ($urls.Count -ge 60) { throw 'Можно добавить до 60 пользовательских сайтов.' }
            $urls += $Site.Url
        }
        $full = [IO.Path]::GetFullPath($Path)
        $dir = [IO.Path]::GetDirectoryName($full)
        $null = [IO.Directory]::CreateDirectory($dir)
        $temp = Join-Path $dir ([guid]::NewGuid().ToString('N') + '.tmp')
        $json = ConvertTo-Json -InputObject ([ordered]@{Version = 1; Urls = $urls}) -Depth 3
        [IO.File]::WriteAllText($temp, $json, [Text.UTF8Encoding]::new($false))
        if ([IO.File]::Exists($full)) { [IO.File]::Replace($temp, $full, [NullString]::Value) }
        else { [IO.File]::Move($temp, $full) }
    } finally {
        if ($temp -and [IO.File]::Exists($temp)) { [IO.File]::Delete($temp) }
        if ($locked) { $mutex.ReleaseMutex() }
        $mutex.Dispose()
    }
}

function Add-ZapretMonitorSite {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Url, [string]$Path = (Get-MonitorStorePath))

    $site = ConvertTo-MonitorSite $Url
    Update-MonitorStore -Path $Path -Site $site
    $site
}

function Remove-ZapretMonitorSite {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Url, [string]$Path = (Get-MonitorStorePath))

    Update-MonitorStore -Path $Path -Site (ConvertTo-MonitorSite $Url) -Remove
}

function Initialize-MonitorProbe {
    if ('ZapretManager.SiteProbe' -as [type]) { return }
    Add-Type -AssemblyName System.Net.Http
    $source = @'
using System;
using System.Diagnostics;
using System.Linq;
using System.Net.Http;
using System.Threading;
using System.Threading.Tasks;

namespace ZapretManager {
    public sealed class SiteMeasurement {
        public string Url { get; set; }
        public DateTime TimeUtc { get; set; }
        public double? LatencyMs { get; set; }
        public int? StatusCode { get; set; }
        public string Error { get; set; }
    }

    public static class SiteProbe {
        public static async Task<SiteMeasurement[]> MeasureAsync(string[] urls, int timeoutMs, CancellationToken cancel) {
            using (var client = new HttpClient(new HttpClientHandler {
                AllowAutoRedirect = false, UseCookies = false, UseDefaultCredentials = false
            }))
            using (var slots = new SemaphoreSlim(8)) {
                client.Timeout = Timeout.InfiniteTimeSpan;
                client.DefaultRequestHeaders.UserAgent.ParseAdd("ZapretManager-SiteMonitor");
                return await Task.WhenAll(urls.Select(url => ReadHeaders(client, slots, url, timeoutMs, cancel))).ConfigureAwait(false);
            }
        }

        private static async Task<SiteMeasurement> ReadHeaders(HttpClient client, SemaphoreSlim slots, string url, int timeoutMs, CancellationToken cancel) {
            await slots.WaitAsync(cancel).ConfigureAwait(false);
            try {
                using (var deadline = CancellationTokenSource.CreateLinkedTokenSource(cancel)) {
                    var result = new SiteMeasurement { Url = url, TimeUtc = DateTime.UtcNow };
                    var clock = Stopwatch.StartNew();
                    try {
                        var timeout = Task.Delay(timeoutMs, deadline.Token);
                        var request = client.GetAsync(url, HttpCompletionOption.ResponseHeadersRead, deadline.Token);
                        // Some Windows DNS resolvers finish late even after cancellation.
                        // Stop waiting at the deadline and release any response that arrives later.
                        if (await Task.WhenAny(request, timeout).ConfigureAwait(false) != request) {
                            DisposeWhenFinished(request);
                            cancel.ThrowIfCancellationRequested();
                            result.Error = "Тайм-аут";
                            return result;
                        }
                        using (var response = await request.ConfigureAwait(false)) {
                            clock.Stop();
                            result.StatusCode = (int)response.StatusCode;
                            if (result.StatusCode >= 200 && result.StatusCode < 400)
                                result.LatencyMs = clock.Elapsed.TotalMilliseconds;
                            else
                                result.Error = "HTTP " + result.StatusCode;
                        }
                    } catch (HttpRequestException) {
                        result.Error = "Ошибка соединения";
                    } catch (OperationCanceledException) {
                        cancel.ThrowIfCancellationRequested();
                        result.Error = "Тайм-аут";
                    } finally {
                        deadline.Cancel();
                    }
                    return result;
                }
            } finally {
                slots.Release();
            }
        }

        private static void DisposeWhenFinished(Task<HttpResponseMessage> request) {
            request.ContinueWith(t => {
                if (t.Status == TaskStatus.RanToCompletion) t.Result.Dispose();
                else if (t.IsFaulted) GC.KeepAlive(t.Exception);
            }, CancellationToken.None, TaskContinuationOptions.ExecuteSynchronously, TaskScheduler.Default);
        }
    }
}
'@
    if ($PSVersionTable.PSVersion.Major -le 5) {
        Add-Type -TypeDefinition $source -ReferencedAssemblies ([Net.Http.HttpClient].Assembly.Location) -ErrorAction Stop
    } else {
        Add-Type -TypeDefinition $source -ErrorAction Stop
    }
}

function Measure-ZapretMonitorSites {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Sites,
        [ValidateRange(100, 15000)][int]$TimeoutMs = 5000,
        [Threading.CancellationToken]$CancellationToken = [Threading.CancellationToken]::None
    )

    if (-not $Sites.Count -or $CancellationToken.IsCancellationRequested) { return }
    if ($Sites.Count -gt 64) { throw 'Можно проверить до 64 адресов за один раз.' }
    $urls = [string[]]@(foreach ($site in $Sites) { (ConvertTo-MonitorSite $site.Url).Url })
    Initialize-MonitorProbe
    try {
        [ZapretManager.SiteProbe]::MeasureAsync($urls, $TimeoutMs, $CancellationToken).GetAwaiter().GetResult()
    } catch {
        if (-not $CancellationToken.IsCancellationRequested) { throw }
    }
}

Export-ModuleMember -Function Get-ZapretMonitorSites, Add-ZapretMonitorSite, Remove-ZapretMonitorSite, Measure-ZapretMonitorSites
