using System;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Net;
using System.Net.Cache;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using Microsoft.Win32.SafeHandles;

internal static class ZapretUpdateDownload
{
    private const long MaximumAssetSize = 200L * 1024 * 1024;
    private const int MaximumRedirects = 4;
    private const int StreamBufferSize = 64 * 1024;
    private const string BlockedDigest = "dc319bf42f211b1ec498b85d11d56c836fa4ae513bad31a598c505ba792da298";
    private const string ReleasePath = "https://github.com/rubotadatel/zapret-manager/releases/download/v";

    internal static void ValidateMetadata(string version, string sha256, long size)
    {
        const string part = "(?:0|[1-9][0-9]{0,8})";
        if (version == null || !Regex.IsMatch(version, @"\A" + part + @"\." + part + @"\." + part + @"\z") ||
            sha256 == null || !Regex.IsMatch(sha256, @"\A[0-9a-fA-F]{64}\z") ||
            size <= 0 || size > MaximumAssetSize)
            throw new InvalidDataException("Сведения о файле обновления неполные или повреждены.");
        if (String.Equals(sha256, BlockedDigest, StringComparison.OrdinalIgnoreCase))
            throw new InvalidDataException("Эта сборка Windows отложена из-за срабатывания Microsoft Defender.");
    }

    internal static void Download(string version, string sha256, long size, string destination,
        CancellationToken cancellation, Action<long> reportBytes)
    {
        ValidateMetadata(version, sha256, size);
        var source = new Uri(ReleasePath + version + "/ZapretManager.exe");
        bool created = false;
        using (var deadline = CancellationTokenSource.CreateLinkedTokenSource(cancellation))
        {
            deadline.CancelAfter(TimeSpan.FromMinutes(30));
            try
            {
                using (var output = new FileStream(destination, FileMode.CreateNew, FileAccess.Write, FileShare.None,
                    StreamBufferSize, FileOptions.SequentialScan))
                {
                    created = true;
                    TransferWithRetry(output, deadline.Token, () => {
                        reportBytes(0);
                        DownloadAsset(source, size, output, deadline.Token, reportBytes);
                    });
                    output.Flush(true);
                }
                deadline.Token.ThrowIfCancellationRequested();
                Validate(destination, version, sha256, size);
                MarkInternetZone(destination);
                deadline.Token.ThrowIfCancellationRequested();
            }
            catch
            {
                if (created)
                {
                    try { File.Delete(destination); }
                    catch (IOException) { }
                    catch (UnauthorizedAccessException) { }
                }
                cancellation.ThrowIfCancellationRequested();
                if (deadline.IsCancellationRequested)
                    throw new TimeoutException("Время загрузки обновления истекло.");
                throw;
            }
        }
    }

    internal sealed class NetworkFailure : IOException
    {
        internal readonly bool Transient;
        internal NetworkFailure(string message, bool transient) : base(message) { Transient = transient; }
    }

    internal static void TransferWithRetry(Stream output, CancellationToken cancellation, Action transfer)
    {
        try { transfer(); }
        catch (NetworkFailure error)
        {
            cancellation.ThrowIfCancellationRequested();
            if (!error.Transient) throw;
            if (cancellation.WaitHandle.WaitOne(1000)) cancellation.ThrowIfCancellationRequested();
            output.SetLength(0);
            output.Position = 0;
            transfer();
        }
    }

    private static NetworkFailure DescribeNetworkFailure(WebException error)
    {
        using (var response = error.Response as HttpWebResponse)
        {
            if (response != null)
            {
                int status = (int)response.StatusCode;
                bool temporary = status == 408 || status == 429 || status == 500 || status == 502 || status == 503 || status == 504;
                return new NetworkFailure("Сервер загрузки GitHub вернул HTTP " + status + ".", temporary);
            }
        }
        switch (error.Status)
        {
            case WebExceptionStatus.NameResolutionFailure:
            case WebExceptionStatus.ProxyNameResolutionFailure:
                return new NetworkFailure("Не удалось определить адрес сервера загрузки. Проверьте DNS и подключение.", true);
            case WebExceptionStatus.Timeout:
                return new NetworkFailure("Сервер загрузки GitHub не ответил вовремя.", true);
            case WebExceptionStatus.ConnectFailure:
            case WebExceptionStatus.ConnectionClosed:
            case WebExceptionStatus.ReceiveFailure:
            case WebExceptionStatus.SendFailure:
            case WebExceptionStatus.KeepAliveFailure:
                return new NetworkFailure("Не удалось завершить соединение с сервером загрузки GitHub.", true);
            default:
                return new NetworkFailure("Не удалось скачать обновление с GitHub (" + error.Status + ").", false);
        }
    }

    private static void DownloadAsset(Uri source, long size, Stream destination, CancellationToken cancellation, Action<long> reportBytes)
    {
        // Standalone builds using the framework compiler can inherit pre-4.7 TLS defaults.
        SecurityProtocolType originalProtocols = ServicePointManager.SecurityProtocol;
        if (originalProtocols != SecurityProtocolType.SystemDefault)
            ServicePointManager.SecurityProtocol = SecurityProtocolType.Tls12;
        try { FollowReleaseRedirects(source, size, destination, cancellation, reportBytes); }
        catch (WebException error) { throw DescribeNetworkFailure(error); }
        finally
        {
            if (originalProtocols != SecurityProtocolType.SystemDefault)
                ServicePointManager.SecurityProtocol = originalProtocols;
        }
    }

    private static void FollowReleaseRedirects(Uri source, long size, Stream destination, CancellationToken cancellation, Action<long> reportBytes)
    {
        Uri address = source;
        for (int redirect = 0; redirect <= MaximumRedirects; redirect++)
        {
            cancellation.ThrowIfCancellationRequested();
            var request = (HttpWebRequest)WebRequest.Create(address);
            request.AllowAutoRedirect = false;
            request.AutomaticDecompression = DecompressionMethods.None;
            request.Timeout = 20000;
            request.ReadWriteTimeout = 20000;
            request.UserAgent = "ZapretManager/Update";
            request.Accept = "application/octet-stream";
            request.CachePolicy = new RequestCachePolicy(RequestCacheLevel.NoCacheNoStore);
            using (cancellation.Register(request.Abort))
            using (var response = (HttpWebResponse)request.GetResponse())
            {
                int status = (int)response.StatusCode;
                if (status == 301 || status == 302 || status == 303 || status == 307 || status == 308)
                {
                    Uri next;
                    string location = response.Headers[HttpResponseHeader.Location];
                    if (redirect == MaximumRedirects || String.IsNullOrEmpty(location) ||
                        !Uri.TryCreate(address, location, out next) || !IsReleaseDownloadAddress(source, next))
                        throw new InvalidDataException("GitHub вернул неподдерживаемый адрес файла обновления.");
                    address = next;
                    continue;
                }

                if (status != 200)
                    throw new IOException("GitHub не предоставил файл обновления.");
                if (response.ContentLength >= 0 && response.ContentLength != size)
                    throw new InvalidDataException("Размер файла обновления отличается от данных в релизе.");
                using (Stream input = response.GetResponseStream())
                    CopyExact(input, destination, size, cancellation, reportBytes);
                return;
            }
        }
    }

    private static bool IsReleaseDownloadAddress(Uri source, Uri address)
    {
        if (address.Scheme != Uri.UriSchemeHttps || !address.IsDefaultPort ||
            address.UserInfo.Length != 0 || address.Fragment.Length != 0)
            return false;
        switch (address.IdnHost)
        {
            case "github.com":
                return String.Equals(source.AbsoluteUri, address.AbsoluteUri, StringComparison.Ordinal);
            case "release-assets.githubusercontent.com":
            case "objects.githubusercontent.com":
                return true;
            default:
                return false;
        }
    }

    private static void CopyExact(Stream input, Stream output, long size, CancellationToken cancellation, Action<long> reportBytes)
    {
        byte[] buffer = new byte[StreamBufferSize];
        long copied = 0;
        while (true)
        {
            cancellation.ThrowIfCancellationRequested();
            int count;
            try { count = input.Read(buffer, 0, (int)Math.Min(buffer.Length, size - copied + 1)); }
            catch (IOException) { throw new NetworkFailure("Соединение с GitHub прервалось при чтении файла обновления.", true); }
            if (count == 0) break;
            copied += count;
            if (copied > size)
                throw new InvalidDataException("Размер файла обновления отличается от данных в релизе.");
            output.Write(buffer, 0, count);
            reportBytes(copied);
        }
        if (copied != size)
            throw new NetworkFailure("Файл обновления загружен не полностью.", true);
    }

    internal static void Validate(string path, string version, string sha256, long size)
    {
        ValidateMetadata(version, sha256, size);
        if ((File.GetAttributes(path) & (FileAttributes.Directory | FileAttributes.ReparsePoint)) != 0)
            throw new InvalidDataException("Файл обновления должен быть обычным локальным файлом.");
        using (var input = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read))
        using (var hash = SHA256.Create())
        {
            if (input.Length != size)
                throw new InvalidDataException("Размер файла обновления отличается от данных в релизе.");
            string actual = BitConverter.ToString(hash.ComputeHash(input)).Replace("-", "");
            if (!String.Equals(actual, sha256, StringComparison.OrdinalIgnoreCase))
                throw new InvalidDataException("Контрольная сумма файла обновления не совпадает с SHA-256 релиза.");

            var expected = new Version(version + ".0");
            try
            {
                var file = FileVersionInfo.GetVersionInfo(path);
                var assembly = AssemblyName.GetAssemblyName(path);
                if (!String.Equals(file.ProductName, "Zapret Manager", StringComparison.Ordinal) ||
                    !String.Equals(file.FileVersion, expected.ToString(), StringComparison.Ordinal) ||
                    !expected.Equals(assembly.Version))
                    throw new InvalidDataException("Файл обновления не соответствует версии Zapret Manager.");
            }
            catch (BadImageFormatException)
            {
                throw new InvalidDataException("Файл обновления не является приложением Zapret Manager.");
            }
        }
    }

    private const uint FileNamedStreams = 0x00040000;
    private const uint GenericWrite = 0x40000000;
    private const uint CreateNew = 1;
    private const uint FileAttributeNormal = 0x00000080;

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetVolumePathName(string file, StringBuilder volume, int capacity);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetVolumeInformation(string volume, IntPtr name, uint nameCapacity,
        IntPtr serial, IntPtr maxComponentLength, out uint flags, IntPtr fileSystem, uint fileSystemCapacity);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern SafeFileHandle CreateFile(string path, uint access, uint share, IntPtr security,
        uint disposition, uint attributes, IntPtr template);

    private static void MarkInternetZone(string path)
    {
        var volume = new StringBuilder(1024);
        uint capabilities;
        if (!GetVolumePathName(Path.GetFullPath(path), volume, volume.Capacity) ||
            !GetVolumeInformation(volume.ToString(), IntPtr.Zero, 0, IntPtr.Zero, IntPtr.Zero,
                out capabilities, IntPtr.Zero, 0))
            throw new Win32Exception(Marshal.GetLastWin32Error(), "Не удалось проверить поддержку метки зоны Windows.");
        if ((capabilities & FileNamedStreams) == 0) return;

        using (SafeFileHandle handle = CreateFile(path + ":Zone.Identifier", GenericWrite, 0, IntPtr.Zero,
            CreateNew, FileAttributeNormal, IntPtr.Zero))
        {
            if (handle.IsInvalid)
                throw new Win32Exception(Marshal.GetLastWin32Error(), "Не удалось сохранить метку загрузки из Интернета.");
            byte[] identifier = Encoding.ASCII.GetBytes("[ZoneTransfer]\r\nZoneId=3\r\n");
            using (var stream = new FileStream(handle, FileAccess.Write))
            {
                stream.Write(identifier, 0, identifier.Length);
                stream.Flush(true);
            }
        }
    }
}
