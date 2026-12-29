using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.IO.Compression;
using System.Linq;
using System.Management.Automation;
using System.Management.Automation.Runspaces;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Security.Cryptography;
using System.Security.Principal;
using System.Text;
using System.Threading;

[assembly: AssemblyTitle("Zapret Manager")]
[assembly: AssemblyProduct("Zapret Manager")]
[assembly: AssemblyDescription("Диспетчер VPN, Zapret и TgWs Proxy")]
[assembly: AssemblyVersion("3.1.0.0")]
[assembly: AssemblyFileVersion("3.1.0.0")]

internal static partial class Launcher
{
    private const string BundleResource = "ZapretManager.Bundle.zip";
    private const string OfflineResourcePrefix = "ZapretManager.Offline.";
    private const string OfflinePayloadFile = "offline-asset.bin";
    private const string OfflineSingBoxFile = "offline-SingBox.bin";
    private const string OfflineXrayFile = "offline-Xray.bin";
    private const string WorkerRequestFile = "request.txt";
    private const string EntryScript = "Start-ZapretManager.ps1";
    private const string ActionWorker = "Invoke-ZapretManagerAction.ps1";
    private const string OperationsWorker = "Invoke-ZapretManagerOperations.ps1";
    private static readonly Assembly AppAssembly = Assembly.GetExecutingAssembly();
    private static readonly string AppPath = AppAssembly.Location;
    private static readonly string[] RequiredFiles = {
        EntryScript, ActionWorker, OperationsWorker, "MainWindow.xaml", "ZapretManager.ico", "Measure-ZapretProfiles.ps1",
        "Invoke-ZapretAutotune.ps1", "Invoke-ZapretAutotuneCheck.ps1", "ZapretManager.ProfileComposition.psm1",
        "ZapretManager.AutotuneBridge.psm1", "ZapretManager.AutotuneUi.psm1", "ZapretManager.YouTube.psm1",
        "ZapretManager.Components.psm1", "ZapretManager.Core.psm1", "ZapretManager.Network.psm1",
        "ZapretManager.Profiles.psm1", "ZapretManager.Releases.psm1", "ZapretManager.AppUpdates.psm1",
        "ZapretManager.WorkerFiles.psm1", "ZapretManager.Preferences.psm1", "ZapretManager.Theme.psm1", "ZapretManager.Service.psm1", "ZapretManager.FileManagement.psm1",
        "ZapretManager.ServiceSettings.psm1", "ZapretManager.SiteMonitor.psm1", "ZapretManager.SiteMonitorUi.psm1",
        "ZapretManager.VpnConfig.psm1", "ZapretManager.VpnEngine.psm1", "ZapretManager.VpnUrlLatency.psm1", "ZapretManager.VpnProfiles.psm1",
        "ZapretManager.VpnLocations.psm1", "VpnFlags.json", "ZapretManager.VpnXray.psm1", "ZapretManager.VpnYaml.psm1", "YamlDotNet.dll",
        "ZapretManager.Offline.psm1", "ZapretManager.Zapret2.psm1", "FlowsealZapret2.json", "OfflineAssets.json", "ThirdPartyNotices.txt"
    };

    private sealed class OfflineAsset
    {
        internal readonly long Size;
        internal readonly string Sha256;
        internal readonly string Tag;

        internal OfflineAsset(long size, string sha256, string tag)
        {
            Size = size;
            Sha256 = sha256;
            Tag = tag;
        }
    }

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern int MessageBox(IntPtr window, string text, string caption, uint flags);

    [STAThread]
    private static int Main(string[] arguments)
    {
        bool fromDesktop = arguments.Length != 0 && arguments[0] == ZapretDesktopLaunch.Marker;
        if (fromDesktop) arguments = arguments.Skip(1).ToArray();
        bool restarted = arguments.Length == 2 && arguments[0] == "--after-update" &&
            System.Text.RegularExpressions.Regex.IsMatch(arguments[1], @"\A[0-9a-f]{32}\z");
        bool applyUpdate = arguments.Length == 7 && arguments[0] == "--apply-update";
        bool interactive = arguments.Length == 0 || restarted;
        try
        {
            bool worker = arguments.Length >= 2 && arguments[0] == "--worker";
            bool adminSession = arguments.Length == 5 && arguments[0] == "--admin-session";
            bool validate = arguments.Length == 1 && arguments[0] == "--validate";
            if ((fromDesktop && !interactive) || (!interactive && !worker && !adminSession && !validate && !applyUpdate))
                return 2;
            if ((interactive || validate || applyUpdate) && IsAdministrator())
            {
                if (!interactive) throw new InvalidOperationException("Для проверки и обновления нужен обычный запуск Zapret Manager.");
                ZapretDesktopLaunch.OpenFromElevatedStart(fromDesktop, restarted ? arguments[1] : null);
                return 0;
            }
            if (applyUpdate)
                return ZapretUpdateApply.Run(AppPath, arguments);
            if (restarted)
                ZapretUpdateController.CleanupAfterRestart(AppPath, arguments[1]);

            byte[] archive;
            using (Stream resource = AppAssembly.GetManifestResourceStream(BundleResource))
            {
                if (resource == null)
                    throw new InvalidDataException("В EXE отсутствуют файлы Zapret Manager.");
                using (var buffer = new MemoryStream())
                {
                    resource.CopyTo(buffer);
                    archive = buffer.ToArray();
                }
            }

            var bundle = ReadBundle(archive);
            if (adminSession)
                return RunAdminSession(archive, bundle, arguments);
            if (worker)
            {
                string script;
                switch (arguments[1])
                {
                    case "action":
                        script = ActionWorker;
                        break;
                    case "operations":
                        script = OperationsWorker;
                        break;
                    default:
                        return 2;
                }

                return RunWorker(archive, bundle, script, arguments.Skip(2).ToArray());
            }

            string root = GetAppCache(archive, bundle);
            Environment.SetEnvironmentVariable("ZAPRET_MANAGER_EXE", AppPath);
            using (var updates = interactive ? new ZapretUpdateController(AppPath, AppAssembly.GetName().Version) : null)
            using (var session = interactive ? new ZapretAdminSession(AppPath) : null)
                RunWindow(root, validate, session, updates, restarted);
            return 0;
        }
        catch (Exception exception)
        {
            if (interactive || applyUpdate)
                MessageBox(IntPtr.Zero, (applyUpdate ? "Не удалось обновить Zapret Manager." : "Не удалось запустить Zapret Manager.") +
                    "\n\n" + (applyUpdate ? exception.Message : exception.GetBaseException().Message),
                    "Zapret Manager", 0x0010);
            return 1;
        }
    }

    private static Dictionary<string, byte[]> ReadBundle(byte[] archive)
    {
        var result = new Dictionary<string, byte[]>(StringComparer.OrdinalIgnoreCase);
        using (var zip = new ZipArchive(new MemoryStream(archive, false), ZipArchiveMode.Read))
        {
            foreach (ZipArchiveEntry entry in zip.Entries)
            {
                if (!RequiredFiles.Contains(entry.FullName, StringComparer.Ordinal) || result.ContainsKey(entry.FullName))
                    throw new InvalidDataException("В EXE указан недопустимый файл приложения.");
                using (var source = entry.Open())
                using (var target = new MemoryStream())
                {
                    source.CopyTo(target);
                    result.Add(entry.FullName, target.ToArray());
                }
            }
        }
        if (result.Count != RequiredFiles.Length)
            throw new InvalidDataException("В EXE отсутствует часть файлов приложения.");
        return result;
    }

    private static string GetAppCache(byte[] archive, Dictionary<string, byte[]> bundle)
    {
        string local = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
        if (String.IsNullOrEmpty(local))
            throw new DirectoryNotFoundException("Не удалось открыть папку LocalAppData.");
        string data = CreatePlainDirectory(Path.Combine(local, "ZapretManager"));
        string cache = CreatePlainDirectory(Path.Combine(data, "App"));
        string identity;
        using (var sha = SHA256.Create())
            identity = BitConverter.ToString(sha.ComputeHash(archive)).Replace("-", "").ToLowerInvariant();

        string canonical = Path.Combine(cache, identity);
        bool locked = false;
        using (var guard = new Mutex(false, @"Local\ZapretManagerBundle." + identity))
        {
            try
            {
                try { locked = guard.WaitOne(TimeSpan.FromSeconds(15)); }
                catch (AbandonedMutexException) { locked = true; }
                if (!locked)
                    throw new IOException("Подготовка файлов Zapret Manager занята другим запуском.");
                if (IsValidCache(canonical, bundle))
                    return canonical;

                string staging = Path.Combine(cache, ".stage-" + Guid.NewGuid().ToString("N"));
                string destination = Directory.Exists(canonical) || File.Exists(canonical)
                    ? canonical + "-" + Guid.NewGuid().ToString("N")
                    : canonical;
                try
                {
                    CreatePlainDirectory(staging);
                    WriteFiles(staging, bundle);
                    Directory.Move(staging, destination);
                    return destination;
                }
                finally
                {
                    DeleteKnownFiles(staging, bundle.Keys);
                }
            }
            finally
            {
                if (locked)
                    guard.ReleaseMutex();
            }
        }
    }

    private static string CreatePlainDirectory(string directory)
    {
        Directory.CreateDirectory(directory);
        if (!IsPlainDirectory(directory))
            throw new IOException("Папка приложения ссылается на другое расположение.");
        return directory;
    }

    private static bool IsPlainDirectory(string directory)
    {
        return Directory.Exists(directory) &&
            (File.GetAttributes(directory) & FileAttributes.ReparsePoint) == 0;
    }

    private static bool IsValidCache(string directory, Dictionary<string, byte[]> bundle)
    {
        try
        {
            if (!IsPlainDirectory(directory) || Directory.GetFileSystemEntries(directory).Length != bundle.Count)
                return false;
            foreach (var file in bundle)
            {
                string path = Path.Combine(directory, file.Key);
                if (!File.Exists(path) || (File.GetAttributes(path) & FileAttributes.ReparsePoint) != 0 ||
                    new FileInfo(path).Length != file.Value.Length || !File.ReadAllBytes(path).SequenceEqual(file.Value))
                    return false;
            }
            return true;
        }
        catch (IOException) { return false; }
        catch (UnauthorizedAccessException) { return false; }
    }

    private static void WriteFiles(string directory, Dictionary<string, byte[]> bundle)
    {
        foreach (var file in bundle)
        {
            using (var output = new FileStream(Path.Combine(directory, file.Key), FileMode.CreateNew, FileAccess.Write))
                output.Write(file.Value, 0, file.Value.Length);
        }
    }

    private static void DeleteKnownFiles(string directory, IEnumerable<string> names)
    {
        try
        {
            if (!IsPlainDirectory(directory))
                return;
            foreach (string name in names)
            {
                string path = Path.Combine(directory, name);
                if (File.Exists(path))
                    File.Delete(path);
            }
            Directory.Delete(directory, false);
        }
        catch (IOException) { }
        catch (UnauthorizedAccessException) { }
    }

    private static string GetWindowsPowerShellDirectory()
    {
        return Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System), "WindowsPowerShell", "v1.0");
    }

    private static void RunWindow(string root, bool validate, ZapretAdminSession session, ZapretUpdateController updates, bool restarted)
    {
        string modules = Path.Combine(GetWindowsPowerShellDirectory(), "Modules");
        Environment.SetEnvironmentVariable("PSModulePath", modules);
        var settings = InitialSessionState.CreateDefault2();
        settings.ExecutionPolicy = Microsoft.PowerShell.ExecutionPolicy.Bypass;
        settings.ImportPSModule(new[] { Path.Combine(modules, "Microsoft.PowerShell.Utility", "Microsoft.PowerShell.Utility.psd1") });
        using (Runspace runspace = RunspaceFactory.CreateRunspace(settings))
        {
            runspace.ApartmentState = ApartmentState.STA;
            runspace.ThreadOptions = PSThreadOptions.UseCurrentThread;
            runspace.Open();

            using (var shell = PowerShell.Create())
            {
                shell.Runspace = runspace;
                shell.AddCommand(Path.Combine(root, EntryScript));
                shell.AddParameter("ManagerExecutable", AppPath);
                shell.AddParameter("AppVersion", AppAssembly.GetName().Version.ToString(3));
                if (session != null)
                    shell.AddParameter("AdminSession", session);
                if (updates != null)
                    shell.AddParameter("UpdateController", updates);
                if (restarted)
                    shell.AddParameter("SkipAutomaticManagerUpdate");
                if (validate)
                    shell.AddParameter("ValidateOnly");
                shell.Invoke();
                var state = shell.InvocationStateInfo;
                if (state.State == PSInvocationState.Failed)
                    throw state.Reason ?? new InvalidOperationException("Не удалось загрузить интерфейс Zapret Manager.");
                if (validate && shell.Streams.Error.Count > 0)
                    throw new InvalidOperationException(shell.Streams.Error[0].ToString());
            }
        }
    }

    private static int RunWorker(byte[] archive, Dictionary<string, byte[]> bundle, string script, string[] arguments, string payload = null)
    {
        bool isAdministrator;
        using (WindowsIdentity identity = WindowsIdentity.GetCurrent())
            isAdministrator = new WindowsPrincipal(identity).IsInRole(WindowsBuiltInRole.Administrator);
        if (payload != null && !isAdministrator) return 2;

        string workerDirectory = null;
        try
        {
            string product = GetOfflineProduct(script, arguments, isAdministrator);
            string directory;
            if (isAdministrator)
            {
                string programFiles = Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles);
                if (String.IsNullOrEmpty(programFiles) || !IsPlainDirectory(programFiles))
                    throw new DirectoryNotFoundException("Не удалось открыть защищённую папку Program Files.");
                workerDirectory = Path.Combine(programFiles, ".ZapretManagerRun-" + Guid.NewGuid().ToString("N"));
                var acl = new DirectorySecurity();
                var administrators = new SecurityIdentifier(WellKnownSidType.BuiltinAdministratorsSid, null);
                var system = new SecurityIdentifier(WellKnownSidType.LocalSystemSid, null);
                var inheritance = InheritanceFlags.ContainerInherit | InheritanceFlags.ObjectInherit;
                acl.SetAccessRuleProtection(true, false);
                acl.SetOwner(administrators);
                acl.AddAccessRule(new FileSystemAccessRule(administrators, FileSystemRights.FullControl,
                    inheritance, PropagationFlags.None, AccessControlType.Allow));
                acl.AddAccessRule(new FileSystemAccessRule(system, FileSystemRights.FullControl,
                    inheritance, PropagationFlags.None, AccessControlType.Allow));
                Directory.CreateDirectory(workerDirectory, acl);
                if (!IsPlainDirectory(workerDirectory))
                    throw new IOException("Не удалось создать защищённую папку для операции.");
                WriteFiles(workerDirectory, bundle);
                directory = workerDirectory;
            }
            else
            {
                directory = GetAppCache(archive, bundle);
                if (product != null)
                {
                    workerDirectory = CreatePlainDirectory(Path.Combine(Path.GetDirectoryName(directory),
                        ".worker-" + Guid.NewGuid().ToString("N")));
                    WriteFiles(workerDirectory, bundle);
                    directory = workerDirectory;
                }
            }

            string offlinePath = null;
            if (product == "SingBox")
            {
                offlinePath = MaterializeOfflineAsset(directory, product, OfflineSingBoxFile);
                MaterializeOfflineAsset(directory, "Xray", OfflineXrayFile);
            }
            else if (product != null)
            {
                offlinePath = MaterializeOfflineAsset(directory, product, OfflinePayloadFile);
            }
            string systemPath = Environment.GetFolderPath(Environment.SpecialFolder.System);
            string windowsPowerShell = GetWindowsPowerShellDirectory();
            var command = new List<string> {
                "-NoLogo", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File", Path.Combine(directory, script)
            };
            command.AddRange(arguments);
            var start = new ProcessStartInfo
            {
                FileName = Path.Combine(windowsPowerShell, "powershell.exe"),
                Arguments = String.Join(" ", command.Select(QuoteArgument)),
                WorkingDirectory = directory,
                UseShellExecute = false,
                CreateNoWindow = true,
                WindowStyle = ProcessWindowStyle.Hidden
            };
            // This child is always Windows PowerShell, even when the EXE was launched from pwsh.
            start.EnvironmentVariables["PSModulePath"] = Path.Combine(windowsPowerShell, "Modules");
            start.EnvironmentVariables.Remove("ZAPRET_MANAGER_OFFLINE_ASSET");
            start.EnvironmentVariables.Remove("ZAPRET_MANAGER_OFFLINE_PRODUCT");
            start.EnvironmentVariables.Remove("ZAPRET_MANAGER_OFFLINE_DIR");
            start.EnvironmentVariables.Remove("ZAPRET_MANAGER_REQUEST_PAYLOAD");
            if (payload != null)
            {
                string path = Path.Combine(directory, WorkerRequestFile);
                using (var stream = new FileStream(path, FileMode.CreateNew, FileAccess.Write, FileShare.None))
                using (var writer = new StreamWriter(stream, new UTF8Encoding(false, true)))
                    writer.Write(payload);
                start.EnvironmentVariables["ZAPRET_MANAGER_REQUEST_PAYLOAD"] = path;
            }
            if (offlinePath != null)
            {
                start.EnvironmentVariables["ZAPRET_MANAGER_OFFLINE_ASSET"] = offlinePath;
                start.EnvironmentVariables["ZAPRET_MANAGER_OFFLINE_PRODUCT"] = product;
                start.EnvironmentVariables["ZAPRET_MANAGER_OFFLINE_DIR"] = directory;
            }
            if (isAdministrator)
            {
                start.EnvironmentVariables["PATH"] = String.Join(";", systemPath,
                    Environment.GetFolderPath(Environment.SpecialFolder.Windows), Path.Combine(systemPath, "wbem"), windowsPowerShell);
                start.EnvironmentVariables["COMSPEC"] = Path.Combine(systemPath, "cmd.exe");
                start.EnvironmentVariables["TEMP"] = directory;
                start.EnvironmentVariables["TMP"] = directory;
            }
            string action;
            int timeoutMs = TryGetWorkerOption(arguments, "-Action", out action)
                ? ZapretAdminWire.WorkerTimeoutMs(action) : Timeout.Infinite;
            using (Process process = Process.Start(start))
            {
                bool exited;
                int result = ZapretAdminWire.WaitForWorker(process, timeoutMs, out exited);
                // Never remove scripts while a child may still be reading them.
                if (!exited) workerDirectory = null;
                return result;
            }
        }
        finally
        {
            if (workerDirectory != null)
                DeleteKnownFiles(workerDirectory, bundle.Keys.Concat(new[] {
                    OfflinePayloadFile, OfflineSingBoxFile, OfflineXrayFile, WorkerRequestFile
                }));
        }
    }

    private static string GetOfflineProduct(string script, string[] arguments, bool isAdministrator)
    {
        string action;
        string tag;
        if (script != OperationsWorker || !TryGetWorkerOption(arguments, "-Action", out action) ||
            !TryGetWorkerOption(arguments, "-Tag", out tag))
            return null;

        string product;
        if (String.Equals(action, "InstallZapret", StringComparison.OrdinalIgnoreCase) && isAdministrator)
            product = "Zapret";
        else if (isAdministrator && (String.Equals(action, "InstallZapret2", StringComparison.OrdinalIgnoreCase) ||
                                     String.Equals(action, "UpdateZapret2", StringComparison.OrdinalIgnoreCase) ||
                                     String.Equals(action, "AutoUpdateZapret2", StringComparison.OrdinalIgnoreCase)))
            product = "Zapret2";
        else if (String.Equals(action, "SelectZapretEngine", StringComparison.OrdinalIgnoreCase) && isAdministrator)
        {
            string engine;
            if (!TryGetWorkerOption(arguments, "-Engine", out engine))
                return null;
            if (String.Equals(engine, "Zapret2", StringComparison.OrdinalIgnoreCase))
                product = "Zapret2";
            else if (String.Equals(engine, "Zapret1", StringComparison.OrdinalIgnoreCase))
                product = "Zapret";
            else
                return null;
        }
        else if (String.Equals(action, "InstallTgWsProxy", StringComparison.OrdinalIgnoreCase))
            product = "TgWsProxy";
        else if (String.Equals(action, "VpnConnect", StringComparison.OrdinalIgnoreCase) && isAdministrator)
            product = "SingBox";
        else if (String.Equals(action, "VpnPing", StringComparison.OrdinalIgnoreCase))
            product = "SingBox";
        else
            return null;

        return String.IsNullOrEmpty(tag) || String.Equals(tag, EmbeddedAssets[product].Tag, StringComparison.Ordinal)
            ? product : null;
    }

    private static bool TryGetWorkerOption(string[] arguments, string name, out string value)
    {
        value = null;
        string prefix = name + ":";
        for (int index = 0; index < arguments.Length; index++)
        {
            string argument = arguments[index];
            if (String.Equals(argument, name, StringComparison.OrdinalIgnoreCase))
            {
                if (value != null || index + 1 >= arguments.Length || arguments[index + 1].StartsWith("-", StringComparison.Ordinal))
                    return false;
                value = arguments[++index];
            }
            else if (argument.StartsWith(prefix, StringComparison.OrdinalIgnoreCase))
            {
                if (value != null)
                    return false;
                value = argument.Substring(prefix.Length);
            }
        }
        return true;
    }

    private static string MaterializeOfflineAsset(string directory, string product, string fileName)
    {
        OfflineAsset asset = EmbeddedAssets[product];
        string target = Path.Combine(directory, fileName);
        using (Stream source = AppAssembly.GetManifestResourceStream(OfflineResourcePrefix + product))
        {
            if (source == null || source.Length != asset.Size)
                throw new InvalidDataException("В EXE отсутствует полная копия компонента " + product + ".");
            using (var hash = SHA256.Create())
            using (var output = new FileStream(target, FileMode.CreateNew, FileAccess.Write, FileShare.None))
            {
                byte[] buffer = new byte[128 * 1024];
                int read;
                long size = 0;
                while ((read = source.Read(buffer, 0, buffer.Length)) != 0)
                {
                    size += read;
                    if (size > asset.Size)
                        throw new InvalidDataException("Размер компонента " + product + " не совпадает с контрольным.");
                    hash.TransformBlock(buffer, 0, read, null, 0);
                    output.Write(buffer, 0, read);
                }
                hash.TransformFinalBlock(new byte[0], 0, 0);
                string actual = BitConverter.ToString(hash.Hash).Replace("-", "");
                if (size != asset.Size || !String.Equals(actual, asset.Sha256, StringComparison.OrdinalIgnoreCase))
                    throw new InvalidDataException("Контрольная сумма компонента " + product + " не совпадает.");
            }
        }
        return target;
    }

    private static string QuoteArgument(string argument)
    {
        var quoted = new StringBuilder("\"");
        int backslashes = 0;
        foreach (char character in argument)
        {
            if (character == '\\')
            {
                backslashes++;
                continue;
            }
            quoted.Append('\\', character == '"' ? 2 * backslashes + 1 : backslashes);
            quoted.Append(character);
            backslashes = 0;
        }
        quoted.Append('\\', 2 * backslashes);
        return quoted.Append('"').ToString();
    }
}
