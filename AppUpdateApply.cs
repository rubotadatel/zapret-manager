using System;
using System.ComponentModel;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Reflection;
using System.Security.Cryptography;
using System.Security.Principal;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;

internal static class ZapretUpdateApply
{
    private const string StagePrefix = ".ZapretManager.Update.";
    internal const string HelperName = "helper.exe";
    internal const string CandidateName = "candidate.exe";
    internal const string BackupName = "backup.exe";
    private static readonly Regex StageId = new Regex(@"\A[0-9a-f]{32}\z", RegexOptions.CultureInvariant);

    internal static string StagePath(string targetPath, string id)
    {
        if (id == null || !StageId.IsMatch(id))
            throw new InvalidDataException("Папка обновления имеет недопустимое имя.");
        string fullPath = NormalizeLocalPath(targetPath);
        VerifyPlainFile(fullPath);
        return Path.Combine(Path.GetDirectoryName(fullPath), StagePrefix + id);
    }

    internal static int Run(string helperPath, string[] arguments)
    {
        using (WindowsIdentity identity = WindowsIdentity.GetCurrent())
            if (new WindowsPrincipal(identity).IsInRole(WindowsBuiltInRole.Administrator))
                throw new InvalidOperationException("Для обновления запустите Zapret Manager обычным способом.");

        int parentPid;
        long parentStart;
        long size;
        if (arguments.Length != 7 || arguments[0] != "--apply-update" ||
            !Int32.TryParse(arguments[2], NumberStyles.None, CultureInfo.InvariantCulture, out parentPid) || parentPid <= 0 ||
            !Int64.TryParse(arguments[3], NumberStyles.None, CultureInfo.InvariantCulture, out parentStart) || parentStart <= 0 ||
            !Int64.TryParse(arguments[6], NumberStyles.None, CultureInfo.InvariantCulture, out size))
            throw new InvalidDataException("Недопустимый запрос на установку обновления.");

        string version = arguments[4];
        string digest = arguments[5];
        ZapretUpdateDownload.ValidateMetadata(version, digest, size);
        string helper = NormalizeLocalPath(helperPath);
        string stage = Path.GetDirectoryName(helper);
        string directoryName = Path.GetFileName(stage);
        if (!String.Equals(Path.GetFileName(helper), HelperName, StringComparison.OrdinalIgnoreCase) ||
            !directoryName.StartsWith(StagePrefix, StringComparison.Ordinal) ||
            !StageId.IsMatch(directoryName.Substring(StagePrefix.Length)))
            throw new InvalidDataException("Помощник обновления запущен из неизвестной папки.");

        string targetName = arguments[1];
        if (String.IsNullOrEmpty(targetName) || targetName.IndexOfAny(Path.GetInvalidFileNameChars()) >= 0 ||
            !targetName.EndsWith(".exe", StringComparison.OrdinalIgnoreCase))
            throw new InvalidDataException("Недопустимое имя установленного EXE.");
        string target = Path.Combine(Path.GetDirectoryName(stage), targetName);
        string id = directoryName.Substring(StagePrefix.Length);
        if (!String.Equals(stage, StagePath(target, id), StringComparison.OrdinalIgnoreCase))
            throw new InvalidDataException("Папка обновления должна находиться рядом с приложением.");

        string candidate = Path.Combine(stage, CandidateName);
        string backup = Path.Combine(stage, BackupName);
        string mutexName = "Local\\ZapretManager.Update." + HashText(target.ToUpperInvariant());
        using (var mutex = new Mutex(false, mutexName))
        {
            bool ownsMutex = false;
            try
            {
                try { ownsMutex = mutex.WaitOne(TimeSpan.FromSeconds(2)); }
                catch (AbandonedMutexException) { ownsMutex = true; }
                if (!ownsMutex) throw new InvalidOperationException("Для этого EXE уже выполняется обновление.");

                WaitForParent(parentPid, parentStart, target);
                VerifyPlainFile(helper);
                VerifyPlainFile(target);
                string originalHash = HashFile(helper);
                if (!String.Equals(HashFile(target), originalHash, StringComparison.Ordinal))
                    throw new InvalidOperationException("Установленный EXE изменился со времени подготовки обновления.");
                VerifyUpgrade(helper, version);
                InstallAndRestart(target, candidate, backup, id, version, digest, size, originalHash);
                return 0;
            }
            finally
            {
                if (ownsMutex) mutex.ReleaseMutex();
            }
        }
    }

    private static void InstallAndRestart(string target, string candidate, string backup, string id,
        string version, string digest, long size, string originalHash)
    {
        if (PathEntryExists(backup))
            throw new IOException("Резервная копия уже существует. Обновление прервано.");

        try
        {
            VerifyPlainFile(candidate);
            ZapretUpdateDownload.Validate(candidate, version, digest, size);
            ReplaceWhenAvailable(candidate, target, backup);
            VerifyPlainFile(backup);
            if (!String.Equals(HashFile(backup), originalHash, StringComparison.Ordinal))
                throw new IOException("Содержимое резервной копии не совпало с прежним EXE.");
            VerifyPlainFile(target);
            ZapretUpdateDownload.Validate(target, version, digest, size);
            ValidateLaunch(target);
        }
        catch (Exception installError)
        {
            try { RestoreOriginal(target, backup, originalHash, version, digest, size); }
            catch (Exception recoveryError)
            {
                throw new IOException("Не удалось восстановить прежнюю версию. Файлы восстановления сохранены рядом с приложением. " +
                    recoveryError.Message, new AggregateException(installError, recoveryError));
            }

            try { Restart(target, id); }
            catch (Exception restartError)
            {
                throw new IOException("Обновление не установлено. Прежняя версия сохранена. Откройте её вручную. " +
                    installError.Message, new AggregateException(installError, restartError));
            }
            throw new IOException("Обновление не установлено. Запущена прежняя версия. " + installError.Message, installError);
        }

        try { Restart(target, id); }
        catch (Exception restartError)
        {
            throw new IOException("Обновление установлено. Не удалось снова открыть приложение. Запустите EXE вручную.", restartError);
        }
    }

    private static void ReplaceWhenAvailable(string candidate, string target, string backup)
    {
        var clock = Stopwatch.StartNew();
        while (true)
        {
            try
            {
                File.Replace(candidate, target, backup, false);
                return;
            }
            catch (IOException error)
            {
                int code = error.HResult & 0xffff;
                if ((code != 32 && code != 33) || PathEntryExists(backup)) throw;
                if (clock.Elapsed.TotalSeconds >= 5)
                    throw new IOException("Windows удерживает файл обновления. Закройте другие экземпляры Zapret Manager и повторите попытку.", error);
                Thread.Sleep(200);
            }
        }
    }

    private static void RestoreOriginal(string target, string backup, string originalHash, string version, string digest, long size)
    {
        bool targetExists = PathEntryExists(target);
        if (targetExists)
        {
            VerifyPlainFile(target);
            if (String.Equals(HashFile(target), originalHash, StringComparison.Ordinal)) return;
        }

        VerifyPlainFile(backup);
        if (!String.Equals(HashFile(backup), originalHash, StringComparison.Ordinal))
            throw new IOException("Контрольная сумма резервной копии не совпала.");

        if (targetExists)
        {
            ZapretUpdateDownload.Validate(target, version, digest, size);
            File.Replace(backup, target, null, false);
        }
        else
            File.Move(backup, target);

        VerifyPlainFile(target);
        if (!String.Equals(HashFile(target), originalHash, StringComparison.Ordinal))
            throw new IOException("Контрольная сумма восстановленного EXE не совпала.");
    }

    private static void VerifyUpgrade(string helper, string version)
    {
        var product = FileVersionInfo.GetVersionInfo(helper);
        var current = AssemblyName.GetAssemblyName(helper).Version;
        if (!String.Equals(product.ProductName, "Zapret Manager", StringComparison.Ordinal) || current.Build < 0 ||
            new Version(version) <= new Version(current.Major, current.Minor, current.Build))
            throw new InvalidDataException("Скачанный выпуск должен быть новее установленного Zapret Manager.");
    }

    private static void WaitForParent(int pid, long start, string application)
    {
        Process parent;
        try { parent = Process.GetProcessById(pid); }
        catch (ArgumentException) { return; }
        using (parent)
        {
            try
            {
                if (parent.HasExited) return;
                if (parent.StartTime.ToUniversalTime().Ticks != start ||
                    !String.Equals(NormalizeLocalPath(parent.MainModule.FileName), application, StringComparison.OrdinalIgnoreCase))
                    throw new InvalidDataException("Запрос на обновление относится к другому процессу.");
            }
            catch (Win32Exception)
            {
                if (!parent.HasExited) throw;
                return;
            }
            catch (InvalidOperationException)
            {
                if (!parent.HasExited) throw;
                return;
            }
            if (!parent.WaitForExit(20000))
                throw new TimeoutException("Приложение не успело закрыться. Закройте его и повторите обновление.");
        }
    }

    private static void ValidateLaunch(string target)
    {
        using (Process validation = StartApplication(target, "--validate"))
        {
            if (!validation.WaitForExit(25000))
            {
                try { validation.Kill(); }
                catch (InvalidOperationException) { }
                if (!validation.WaitForExit(3000))
                    throw new TimeoutException("Проверку нового EXE не удалось завершить.");
                throw new TimeoutException("Новый EXE не успел завершить проверку запуска.");
            }
            if (validation.ExitCode != 0)
                throw new InvalidOperationException("Новый EXE не прошёл проверку запуска.");
        }
    }

    private static void Restart(string target, string id)
    {
        using (Process started = StartApplication(target, "--after-update " + id)) { }
    }

    private static Process StartApplication(string target, string arguments)
    {
        var start = new ProcessStartInfo
        {
            FileName = target,
            Arguments = arguments,
            WorkingDirectory = Path.GetDirectoryName(target),
            UseShellExecute = true
        };
        var process = Process.Start(start);
        if (process == null) throw new InvalidOperationException("Windows не запустила приложение.");
        return process;
    }

    private static string NormalizeLocalPath(string path)
    {
        if (String.IsNullOrEmpty(path) || path.Length < 4 || path[1] != ':' || path[2] != '\\')
            throw new InvalidDataException("Для обновления нужен EXE на локальном диске.");
        string fullPath = Path.GetFullPath(path);
        if (new DriveInfo(Path.GetPathRoot(fullPath)).DriveType == DriveType.Network)
            throw new InvalidDataException("Для обновления нужен EXE на локальном диске.");
        return fullPath;
    }

    private static void VerifyPlainFile(string path)
    {
        for (string entry = path; entry != null; entry = Path.GetDirectoryName(entry))
        {
            FileAttributes attributes = File.GetAttributes(entry);
            if ((attributes & FileAttributes.ReparsePoint) != 0 ||
                ((attributes & FileAttributes.Directory) != 0) != (entry != path))
                throw new IOException("Обновление поддерживает только файлы и папки без перенаправления.");
        }
    }

    private static bool PathEntryExists(string path)
    {
        try { File.GetAttributes(path); return true; }
        catch (FileNotFoundException) { return false; }
    }

    private static string HashFile(string path)
    {
        using (var sha = SHA256.Create())
        using (var stream = File.Open(path, FileMode.Open, FileAccess.Read, FileShare.Read))
            return BitConverter.ToString(sha.ComputeHash(stream)).Replace("-", "");
    }

    private static string HashText(string text)
    {
        using (var sha = SHA256.Create())
            return BitConverter.ToString(sha.ComputeHash(Encoding.UTF8.GetBytes(text))).Replace("-", "");
    }
}
