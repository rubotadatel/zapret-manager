using System;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.Win32;

public sealed class ZapretUpdateController : IDisposable
{
    private const string SettingsPath = @"Software\Zapret Manager\Updates";
    private readonly string targetPath;
    private readonly Version currentVersion;
    private readonly object sync = new object();
    private readonly CancellationTokenSource cancellation = new CancellationTokenSource();
    private Task<object> preparation;
    private PreparedUpdate ready;
    private bool closed;
    private long downloadedBytes;

    public long DownloadedBytes { get { return Interlocked.Read(ref downloadedBytes); } }

    private sealed class PreparedUpdate
    {
        internal readonly string Stage;
        internal readonly string Version;
        internal readonly string Hash;
        internal readonly long Size;

        internal PreparedUpdate(string stage, string version, string hash, long size)
        {
            Stage = stage;
            Version = version;
            Hash = hash;
            Size = size;
        }
    }

    internal ZapretUpdateController(string targetPath, Version version)
    {
        this.targetPath = targetPath;
        currentVersion = new Version(version.ToString(3));
    }

    public bool GetAutoInstallEnabled() { return ReadPreference("ZapretManager"); }
    public void SetAutoInstallEnabled(bool value) { WritePreference("ZapretManager", value); }
    public bool GetComponentAutoInstallEnabled(string product) { return ReadPreference(ComponentPreference(product)); }
    public void SetComponentAutoInstallEnabled(string product, bool value) { WritePreference(ComponentPreference(product), value); }

    private static string ComponentPreference(string product)
    {
        if (product != "Zapret2" && product != "TgWsProxy") throw new ArgumentOutOfRangeException("product");
        return product;
    }

    private static bool ReadPreference(string name)
    {
        using (RegistryKey key = Registry.CurrentUser.OpenSubKey(SettingsPath))
        {
            if (key == null) return false;
            object value = key.GetValue(name);
            return value is int && (int)value == 1;
        }
    }

    private static void WritePreference(string name, bool value)
    {
        using (RegistryKey key = Registry.CurrentUser.CreateSubKey(SettingsPath))
        {
            if (key == null) throw new IOException("Не удалось сохранить настройки обновления.");
            key.SetValue(name, value ? 1 : 0, RegistryValueKind.DWord);
        }
    }

    public Task<object> Prepare(string version, string hash, long size)
    {
        ZapretUpdateDownload.ValidateMetadata(version, hash, size);
        if (new Version(version) <= currentVersion) throw new InvalidOperationException("Выбранная версия уже установлена или устарела.");
        lock (sync)
        {
            if (closed) throw new ObjectDisposedException("ZapretUpdateController");
            if (ready != null || (preparation != null && !preparation.IsCompleted))
                throw new InvalidOperationException("Обновление уже готовится.");
            CancellationToken token = cancellation.Token;
            Interlocked.Exchange(ref downloadedBytes, 0);
            preparation = Task.Run(() => PrepareFiles(version, hash, size, token));
            return preparation;
        }
    }

    private object PrepareFiles(string version, string hash, long size, CancellationToken token)
    {
        string stage = ZapretUpdateApply.StagePath(targetPath, Guid.NewGuid().ToString("N"));
        if (Directory.Exists(stage) || File.Exists(stage)) throw new IOException("Папка обновления уже существует.");
        Directory.CreateDirectory(stage);
        try
        {
            token.ThrowIfCancellationRequested();
            var drive = new DriveInfo(Path.GetPathRoot(stage));
            EnsureSpace(drive.Name, drive.AvailableFreeSpace, size + new FileInfo(targetPath).Length);
            ZapretUpdateDownload.Download(version, hash, size, Path.Combine(stage, ZapretUpdateApply.CandidateName), token,
                count => Interlocked.Exchange(ref downloadedBytes, count));
            token.ThrowIfCancellationRequested();
            File.Copy(targetPath, Path.Combine(stage, ZapretUpdateApply.HelperName));
            lock (sync)
            {
                token.ThrowIfCancellationRequested();
                if (closed) throw new OperationCanceledException();
                ready = new PreparedUpdate(stage, version, hash, size);
                return ready;
            }
        }
        catch
        {
            CleanupFiles(stage);
            throw;
        }
    }

    internal static void EnsureSpace(string drive, long available, long required)
    {
        if (available < required)
            throw new IOException(String.Format(CultureInfo.CurrentCulture,
                "На диске {0} недостаточно места для обновления. Требуется {1} МиБ, свободно {2} МиБ.",
                drive, (required + 1048575L) / 1048576L, available / 1048576L));
    }

    public void Apply(object prepared)
    {
        lock (sync)
        {
            if (closed || ready == null || !Object.ReferenceEquals(ready, prepared))
                throw new InvalidOperationException("Файл обновления не подготовлен.");
            using (Process current = Process.GetCurrentProcess())
            {
                var options = new ProcessStartInfo
                {
                    FileName = Path.Combine(ready.Stage, ZapretUpdateApply.HelperName),
                    Arguments = String.Format(CultureInfo.InvariantCulture, "--apply-update \"{0}\" {1} {2} {3} {4} {5}",
                        Path.GetFileName(targetPath), current.Id, current.StartTime.ToUniversalTime().Ticks,
                        ready.Version, ready.Hash, ready.Size),
                    WorkingDirectory = ready.Stage,
                    UseShellExecute = true,
                    WindowStyle = ProcessWindowStyle.Hidden
                };
                using (Process helper = Process.Start(options))
                    if (helper == null) throw new IOException("Не удалось запустить помощник обновления.");
            }
            ready = null;
        }
    }

    public void Discard(object prepared)
    {
        string stage;
        lock (sync)
        {
            if (ready == null || !Object.ReferenceEquals(ready, prepared)) return;
            stage = ready.Stage;
            ready = null;
        }
        CleanupFiles(stage);
    }

    public void Dispose()
    {
        string stage = null;
        Task<object> task;
        lock (sync)
        {
            if (closed) return;
            closed = true;
            task = preparation;
            if (ready != null)
            {
                stage = ready.Stage;
                ready = null;
            }
        }
        cancellation.Cancel();
        if (stage != null) CleanupFiles(stage);
        if (task != null && !task.IsCompleted)
        {
            try { task.Wait(1500); }
            catch (AggregateException) { }
        }
        if (task == null || task.IsCompleted) cancellation.Dispose();
        else task.ContinueWith(completed => cancellation.Dispose(), TaskScheduler.Default);
    }

    internal static void CleanupAfterRestart(string targetPath, string stageId)
    {
        Task.Run(() =>
        {
            try
            {
                string stage = ZapretUpdateApply.StagePath(targetPath, stageId);
                for (int attempt = 0; attempt < 120 && Directory.Exists(stage); attempt++)
                {
                    if (CleanupFiles(stage, true)) break;
                    Thread.Sleep(250);
                }
            }
            catch (IOException) { }
            catch (ArgumentException) { }
            catch (UnauthorizedAccessException) { }
        });
    }

    private static bool CleanupFiles(string stage, bool removeBackup = false)
    {
        try
        {
            if (!Directory.Exists(stage) || (File.GetAttributes(stage) & FileAttributes.ReparsePoint) != 0) return true;
            File.Delete(Path.Combine(stage, ZapretUpdateApply.CandidateName));
            File.Delete(Path.Combine(stage, ZapretUpdateApply.HelperName));
            if (removeBackup) File.Delete(Path.Combine(stage, ZapretUpdateApply.BackupName));
            Directory.Delete(stage, false);
            return true;
        }
        catch (IOException) { return false; }
        catch (UnauthorizedAccessException) { return false; }
    }
}
