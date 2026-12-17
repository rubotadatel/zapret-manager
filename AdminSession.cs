using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.IO.Pipes;
using System.Linq;
using System.Runtime.InteropServices;
using System.Security;
using System.Security.AccessControl;
using System.Security.Principal;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.Win32.SafeHandles;

public sealed class ZapretAdminSession : IDisposable
{
    private readonly string executable;
    private readonly Func<ProcessStartInfo, Process> launch;
    private readonly object sync = new object();
    private readonly Func<string, int> responseTimeout;
    private bool actionPending;
    private NamedPipeClientStream connection;
    private Process helper;
    private Task<bool> request;
    private bool closed;
    private string status = "Для управления службами и сетью подтвердите запрос Windows.";

    internal ZapretAdminSession(string executable) : this(executable, Process.Start) { }

    internal ZapretAdminSession(string executable, Func<ProcessStartInfo, Process> launch)
        : this(executable, launch, ZapretAdminWire.ResponseTimeoutMs) { }

    internal ZapretAdminSession(string executable, Func<ProcessStartInfo, Process> launch, Func<string, int> responseTimeout)
    {
        this.executable = executable;
        this.launch = launch;
        this.responseTimeout = responseTimeout;
    }

    public string StatusMessage { get { lock (sync) { return status; } } }

    public bool IsConnected
    {
        get
        {
            lock (sync)
            {
                int exitCode;
                if (connection != null && TryGetExitCode(helper, out exitCode))
                    Disconnect("Административный помощник завершил работу. Запросите доступ ещё раз.");
                return connection != null;
            }
        }
    }

    public Task<bool> RequestAccessAsync()
    {
        lock (sync)
        {
            if (closed) return Task.FromResult(false);
            if (IsConnected) return Task.FromResult(true);
            if (request != null && !request.IsCompleted) return request;
            status = "Ожидаем разрешения Windows на запуск помощника…";
            request = Task.Run((Func<bool>)Connect);
            return request;
        }
    }

    private bool Connect()
    {
        string pipeId = Guid.NewGuid().ToString("N");
        NamedPipeClientStream pipe = null;
        Process process = null;
        try
        {
            lock (sync) { if (closed) return false; }
            using (Process current = Process.GetCurrentProcess())
            using (WindowsIdentity identity = WindowsIdentity.GetCurrent())
            {
                var options = new ProcessStartInfo
                {
                    FileName = executable,
                    Arguments = String.Format(CultureInfo.InvariantCulture, "--admin-session {0} {1} {2} {3}",
                        pipeId, current.Id, current.StartTime.ToUniversalTime().Ticks, identity.User.Value),
                    WorkingDirectory = Path.GetDirectoryName(executable),
                    UseShellExecute = true,
                    Verb = "runas",
                    WindowStyle = ProcessWindowStyle.Hidden
                };
                process = launch(options);
            }
            if (process == null) return Fail("Windows не запустила административный помощник. Запросите доступ ещё раз.");
            pipe = new NamedPipeClientStream(".", ZapretAdminWire.PipePrefix + pipeId,
                PipeAccessRights.ReadWrite | PipeAccessRights.Synchronize, PipeOptions.Asynchronous,
                TokenImpersonationLevel.Identification, HandleInheritability.None);
            // Watch the child as well as the pipe. A rejected identity exits before creating a pipe.
            var elapsed = Stopwatch.StartNew();
            while (!pipe.IsConnected)
            {
                lock (sync) { if (closed) return false; }
                int exitCode;
                if (TryGetExitCode(process, out exitCode)) return Fail(DescribeExit(exitCode));
                try { pipe.Connect(250); }
                catch (TimeoutException) { if (elapsed.ElapsedMilliseconds >= ZapretAdminWire.ConnectTimeoutMs) throw; }
            }
            uint serverPid;
            if (!ZapretAdminWire.GetNamedPipeServerProcessId(pipe.SafePipeHandle, out serverPid) || serverPid != (uint)process.Id)
                return Fail("Не удалось подтвердить, какой процесс запустила Windows. Запросите доступ ещё раз.");
            pipe.WriteByte(ZapretAdminWire.ProtocolVersion);
            pipe.Flush();
            byte[] answer = new byte[1];
            var handshake = pipe.ReadAsync(answer, 0, answer.Length);
            if (!handshake.Wait(5000)) throw new TimeoutException();
            if (handshake.Result != 1 || answer[0] != ZapretAdminWire.ProtocolVersion)
                return Fail("Административный помощник не подтвердил подключение. Запросите доступ ещё раз.");
            lock (sync)
            {
                if (closed) return false;
                connection = pipe;
                helper = process;
                pipe = null;
                process = null;
                status = "Windows предоставила права административному помощнику.";
                return true;
            }
        }
        catch (Win32Exception error) { return Fail(DescribeWindowsError(error)); }
        catch (UnauthorizedAccessException) { return Fail("Windows отказала в доступе к административному помощнику. Проверьте разрешения своей учётной записи."); }
        catch (SecurityException) { return Fail("Политика безопасности Windows ограничила запуск административного помощника."); }
        catch (TimeoutException) { return Fail("Windows не успела подключить административный помощник. Запросите доступ ещё раз."); }
        catch (IOException error) { return Fail("Подключение к административному помощнику прервано. " + error.Message); }
        catch (InvalidOperationException error) { return Fail("Не удалось открыть сеанс административного помощника. " + error.Message); }
        catch (AggregateException error) { return Fail("Не удалось подключиться к административному помощнику. " + error.GetBaseException().Message); }
        finally
        {
            if (pipe != null) pipe.Dispose();
            if (process != null) process.Dispose();
        }
    }

    private static string DescribeWindowsError(Win32Exception error)
    {
        switch (error.NativeErrorCode)
        {
            case 1223: return "Запрос прав администратора отменён Windows (код 1223). Его можно повторить.";
            case 1260: return "Политика Windows запрещает запуск административного помощника (код 1260). Обратитесь к администратору компьютера.";
            case 5: return "Windows отказала в доступе (код 5). Проверьте разрешения учётной записи у администратора компьютера.";
            default: return String.Format(CultureInfo.CurrentCulture, "Windows не смогла запустить или подключить помощник (код {0}). {1}", error.NativeErrorCode, error.Message);
        }
    }

    private static bool TryGetExitCode(Process process, out int exitCode)
    {
        exitCode = 0;
        try
        {
            if (!process.HasExited) return false;
            exitCode = process.ExitCode;
            return true;
        }
        catch (Win32Exception error)
        {
            // A restricted process handle can still own an authenticated, working pipe.
            if (error.NativeErrorCode != 5) throw;
            return false;
        }
    }

    private static string DescribeExit(int code)
    {
        if (code == ZapretAdminWire.OtherAccount)
            return "Для этого сеанса нужны права администратора той же учётной записи Windows. Помощник был запущен под другой учётной записью.";
        if (code == ZapretAdminWire.NotElevated)
            return "Windows запустила помощник без прав администратора. Запросите доступ из учётной записи с правами администратора.";
        return String.Format(CultureInfo.CurrentCulture, "Административный помощник завершился до подключения (код {0}). Запросите доступ ещё раз.", code);
    }

    private bool Fail(string message)
    {
        lock (sync) { if (!closed) status = message; }
        return false;
    }

    public Task<int> Begin(string action, string runId, string profile, string tag, int interfaceIndex,
        string provider, string vpnProfileId, string vpnServerId)
    {
        return Send(new[]
        {
            action, runId, profile, tag, interfaceIndex.ToString(CultureInfo.InvariantCulture),
            provider, vpnProfileId, vpnServerId, String.Empty
        });
    }

    public Task<int> BeginTextAction(string action, string runId, string name, string expectedHash, string text)
    {
        return Send(new[] { action, runId, name, expectedHash, "0", String.Empty, String.Empty, String.Empty, text });
    }

    private Task<int> Send(string[] fields)
    {
        NamedPipeClientStream pipe;
        lock (sync)
        {
            pipe = connection;
            if (pipe == null) throw new InvalidOperationException(status);
            if (actionPending) throw new InvalidOperationException("Помощник ещё выполняет предыдущее действие.");
            int timeoutMs = responseTimeout(fields[0]);
            actionPending = true;
            return SendAsync(pipe, fields, timeoutMs);
        }
    }

    private async Task<int> SendAsync(NamedPipeClientStream pipe, string[] fields, int timeoutMs)
    {
        try
        {
            var reply = Task.Run(() => Exchange(pipe, fields));
            if (timeoutMs == Timeout.Infinite) return await reply.ConfigureAwait(false);
            using (var deadline = new CancellationTokenSource())
            {
                var timer = Task.Delay(timeoutMs, deadline.Token);
                if (await Task.WhenAny(reply, timer).ConfigureAwait(false) == reply)
                {
                    deadline.Cancel();
                    return await reply.ConfigureAwait(false);
                }
            }

            // Replies carry only an exit code, not a request ID. Retire this
            // pipe before accepting another action so a late reply cannot leak
            // into a new request. The helper also limits its own child process.
            lock (sync)
            {
                if (connection == pipe) Disconnect("Помощник не ответил вовремя. Запросите доступ ещё раз.");
            }
            return ZapretAdminWire.WorkerTimeout;
        }
        finally { lock (sync) { actionPending = false; } }
    }

    private int Exchange(NamedPipeClientStream pipe, string[] fields)
    {
        try
        {
            using (var writer = new BinaryWriter(pipe, ZapretAdminWire.Encoding, true))
            using (var reader = new BinaryReader(pipe, ZapretAdminWire.Encoding, true))
            {
                ZapretAdminWire.WriteFields(writer, fields);
                return reader.ReadInt32();
            }
        }
        catch (IOException)
        {
            lock (sync)
            {
                if (connection == pipe) Disconnect("Соединение с административным помощником прервано. Запросите доступ ещё раз.");
            }
            return 1;
        }
        catch (ObjectDisposedException) { return 1; }
    }

    private void Disconnect(string message)
    {
        if (connection != null) connection.Dispose();
        if (helper != null) helper.Dispose();
        connection = null;
        helper = null;
        status = message;
    }

    public void Dispose()
    {
        lock (sync)
        {
            closed = true;
            Disconnect("Сеанс административного помощника завершён.");
        }
    }
}

internal static class ZapretAdminWire
{
    internal const string PipePrefix = "ZapretManager.Admin.";
    internal const byte ProtocolVersion = 2;
    internal const int ConnectTimeoutMs = 20000;
    internal const int OtherAccount = 20;
    internal const int NotElevated = 21;
    internal const int WorkerTimeout = 1460; // ERROR_TIMEOUT

    internal static int WorkerTimeoutMs(string action)
    {
        // Normal SCM transitions and rollback have tighter bounds in the worker.
        // On first use, selecting an engine also installs its package.
        switch (action)
        {
            case "Switch":
            case "StartZapret":
            case "StopZapret":
            case "StopBoth":
                return 70000;
            case "SelectZapretEngine":
                return 180000;
            default:
                return Timeout.Infinite;
        }
    }

    internal static int ResponseTimeoutMs(string action)
    {
        int workerMs = WorkerTimeoutMs(action);
        return workerMs == Timeout.Infinite ? Timeout.Infinite : workerMs + 10000;
    }

    internal static int WaitForWorker(Process worker, int timeoutMs, out bool exited)
    {
        exited = worker.WaitForExit(timeoutMs);
        if (exited) return worker.ExitCode;

        // Only terminate the PowerShell child launched for this operation.
        // Never target a service, a driver or another process by name/PID.
        try { worker.Kill(); }
        catch (InvalidOperationException) { } // Exited at the deadline.
        catch (Win32Exception) { } // Its machine-wide mutex still guards any remaining work.
        exited = worker.WaitForExit(2000);
        return WorkerTimeout;
    }

    internal static readonly UTF8Encoding Encoding = new UTF8Encoding(false, true);
    private const int FieldCount = 9;
    private const int MaximumFieldBytes = 1024;
    private const int MaximumTextBytes = 1024 * 1024;

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    internal static extern bool GetNamedPipeServerProcessId(SafePipeHandle pipe, out uint pid);

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    internal static extern bool GetNamedPipeClientProcessId(SafePipeHandle pipe, out uint pid);

    internal static void WriteFields(BinaryWriter writer, string[] fields)
    {
        var encoded = new byte[FieldCount][];
        for (int position = 0; position < FieldCount; position++)
        {
            byte[] bytes = Encoding.GetBytes(fields[position] ?? String.Empty);
            if (bytes.Length > GetFieldLimit(position)) throw new InvalidDataException("Worker field exceeds its limit.");
            encoded[position] = bytes;
        }
        foreach (byte[] bytes in encoded)
        {
            writer.Write(bytes.Length);
            writer.Write(bytes);
        }
        writer.Flush();
    }

    internal static string[] ReadFields(BinaryReader reader)
    {
        var fields = new string[FieldCount];
        for (int position = 0; position < fields.Length; position++)
        {
            int length = reader.ReadInt32();
            if (length < 0 || length > GetFieldLimit(position)) throw new InvalidDataException("Worker field exceeds its limit.");
            byte[] bytes = reader.ReadBytes(length);
            if (bytes.Length != length) throw new EndOfStreamException();
            fields[position] = Encoding.GetString(bytes);
        }
        return fields;
    }

    private static int GetFieldLimit(int position)
    {
        return position == FieldCount - 1 ? MaximumTextBytes : MaximumFieldBytes;
    }
}

internal static partial class Launcher
{
    private static bool IsAdministrator()
    {
        using (WindowsIdentity identity = WindowsIdentity.GetCurrent())
            return new WindowsPrincipal(identity).IsInRole(WindowsBuiltInRole.Administrator);
    }

    private static int RunAdminSession(byte[] archive, Dictionary<string, byte[]> bundle, string[] parameters)
    {
        int parentPid;
        long startTicks;
        if (!IsAdministrator()) return ZapretAdminWire.NotElevated;
        if (!Regex.IsMatch(parameters[1], @"\A[0-9a-f]{32}\z") ||
            !Int32.TryParse(parameters[2], NumberStyles.None, CultureInfo.InvariantCulture, out parentPid) ||
            !Int64.TryParse(parameters[3], NumberStyles.None, CultureInfo.InvariantCulture, out startTicks))
            return 2;

        var expectedUser = new SecurityIdentifier(parameters[4]);
        using (WindowsIdentity elevatedIdentity = WindowsIdentity.GetCurrent())
            if (!expectedUser.Equals(elevatedIdentity.User)) return ZapretAdminWire.OtherAccount;

        using (Process parent = Process.GetProcessById(parentPid))
        {
            if (parent.StartTime.ToUniversalTime().Ticks != startTicks || parent.HasExited ||
                !String.Equals(parent.MainModule.FileName, AppPath, StringComparison.OrdinalIgnoreCase))
                return 2;
            var permissions = new PipeSecurity();
            permissions.SetAccessRuleProtection(true, false);
            permissions.AddAccessRule(new PipeAccessRule(new SecurityIdentifier(WellKnownSidType.NetworkSid, null),
                PipeAccessRights.FullControl, AccessControlType.Deny));
            permissions.AddAccessRule(new PipeAccessRule(new SecurityIdentifier(WellKnownSidType.BuiltinAdministratorsSid, null),
                PipeAccessRights.FullControl, AccessControlType.Allow));
            permissions.AddAccessRule(new PipeAccessRule(expectedUser, PipeAccessRights.ReadWrite | PipeAccessRights.Synchronize,
                AccessControlType.Allow));

            using (var pipe = new NamedPipeServerStream(ZapretAdminWire.PipePrefix + parameters[1],
                PipeDirection.InOut, 1, PipeTransmissionMode.Byte, PipeOptions.Asynchronous, 4096, 4096,
                permissions, HandleInheritability.None))
            {
                IAsyncResult pending = pipe.BeginWaitForConnection(null, null);
                using (WaitHandle waiting = pending.AsyncWaitHandle)
                {
                    var elapsed = Stopwatch.StartNew();
                    while (!waiting.WaitOne(200))
                        if (parent.HasExited || elapsed.ElapsedMilliseconds >= ZapretAdminWire.ConnectTimeoutMs) return 1;
                    pipe.EndWaitForConnection(pending);
                }

                uint clientPid;
                if (!ZapretAdminWire.GetNamedPipeClientProcessId(pipe.SafePipeHandle, out clientPid) ||
                    clientPid != (uint)parentPid || parent.HasExited ||
                    pipe.ReadByte() != ZapretAdminWire.ProtocolVersion)
                    return 2;

                SecurityIdentifier clientUser = null;
                pipe.RunAsClient(() =>
                {
                    using (WindowsIdentity identity = WindowsIdentity.GetCurrent(true))
                        if (identity != null) clientUser = identity.User;
                });
                if (!expectedUser.Equals(clientUser)) return 2;
                pipe.WriteByte(ZapretAdminWire.ProtocolVersion);
                pipe.Flush();
                return ServeAdminActions(pipe, parent, expectedUser, archive, bundle);
            }
        }
    }

    private static int ServeAdminActions(NamedPipeServerStream pipe, Process parent, SecurityIdentifier readerSid,
        byte[] archive, Dictionary<string, byte[]> bundle)
    {
        using (var reader = new BinaryReader(pipe, ZapretAdminWire.Encoding, true))
        using (var writer = new BinaryWriter(pipe, ZapretAdminWire.Encoding, true))
        {
            try
            {
                while (!parent.HasExited)
                {
                    string[] request = ZapretAdminWire.ReadFields(reader);
                    if (parent.HasExited) break;
                    string script;
                    string[] arguments;
                    string payload;
                    int result = 2;
                    if (TryBuildAdminWorkerArguments(request, readerSid, out script, out arguments, out payload))
                    {
                        try { result = RunWorker(archive, bundle, script, arguments, payload); }
                        catch (Exception) { result = 1; }
                    }
                    writer.Write(result);
                    writer.Flush();
                }
            }
            catch (IOException) { }
            catch (DecoderFallbackException) { return 2; }
        }
        return 0;
    }

    private static bool TryBuildAdminWorkerArguments(string[] request, SecurityIdentifier readerSid,
        out string script, out string[] arguments, out string payload)
    {
        script = OperationsWorker;
        arguments = null;
        payload = null;
        string action = request[0];
        string runId = request[1];
        string text = request[8];
        if (!Regex.IsMatch(runId, @"\A[0-9a-f]{32}\z")) return false;
        string programFiles = Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles);
        if (String.IsNullOrEmpty(programFiles)) return false;
        var options = new List<string>
        {
            "-Action", action, "-ResultPath", Path.Combine(programFiles, "Zapret Manager Runs", runId, "result.json"),
            "-ResultReaderSid", readerSid.Value
        };
        switch (action)
        {
            case "Switch":
                script = ActionWorker;
                string profile = request[2];
                if (!IsWorkerFileName(profile, ".bat")) return false;
                options.AddRange(new[] { "-Profile", profile });
                break;
            case "TestAll":
                script = ActionWorker;
                if (text.Length != 0)
                {
                    if (text.Length > 32768 || text.Split('|').Any(name => !IsWorkerFileName(name, ".bat")))
                        return false;
                    payload = text;
                }
                break;
            case "Autotune":
                script = ActionWorker;
                if (text.Length != 0)
                {
                    if (!Regex.IsMatch(text, @"\A(?:Video|Discord|Images|Voice)(?:,(?:Video|Discord|Images|Voice)){0,3}\z"))
                        return false;
                    options.AddRange(new[] { "-AutotuneTargets", text });
                }
                break;
            case "RepairMedia":
                script = ActionWorker;
                break;
            case "SaveZapretList":
                if (!IsWorkerFileName(request[2], ".txt") ||
                    !Regex.IsMatch(request[3], @"\A[0-9a-fA-F]{64}\z")) return false;
                options.AddRange(new[] { "-FileName", request[2], "-ExpectedHash", request[3] });
                payload = text;
                break;
            case "ImportZapretStrategy":
                if (!IsWorkerFileName(request[2], ".bat") || text.Length == 0) return false;
                options.AddRange(new[] { "-FileName", request[2] });
                payload = text;
                break;
            case "SetZapretServiceSettings":
                if (text.Length == 0 || text.Length > 32768 || request[2].Length != 0 ||
                    request[3].Length != 0) return false;
                payload = text;
                break;
            case "InstallZapret":
            case "AutoUpdateZapret":
            case "AutoUpdateZapret2":
                if (!Regex.IsMatch(request[3], @"\Av?[0-9]{1,9}\.[0-9]{1,9}\.[0-9]{1,9}\z")) return false;
                options.AddRange(new[] { "-Tag", request[3] });
                break;
            case "SelectZapretEngine":
                string engine = request[5];
                if (engine != "Zapret1" && engine != "Zapret2") return false;
                options.AddRange(new[] { "-Engine", engine });
                break;
            case "SetDns":
                int interfaceIndex;
                string provider = request[5];
                if (!Int32.TryParse(request[4], NumberStyles.None, CultureInfo.InvariantCulture, out interfaceIndex) ||
                    interfaceIndex <= 0 || interfaceIndex > 16777215 ||
                    (provider != "Automatic" && provider != "Google" && provider != "Cloudflare" && provider != "Yandex"))
                    return false;
                options.AddRange(new[] { "-InterfaceIndex", interfaceIndex.ToString(CultureInfo.InvariantCulture), "-Provider", provider });
                break;
            case "VpnConnect":
                if (!Regex.IsMatch(request[6], @"\A[0-9a-fA-F]{32}\z") ||
                    (request[7].Length > 0 && !Regex.IsMatch(request[7], @"\A[0-9a-fA-F]{64}\z"))) return false;
                options.AddRange(new[] { "-VpnProfileId", request[6] });
                if (request[7].Length > 0) options.AddRange(new[] { "-VpnServerId", request[7] });
                break;
            case "StartZapret":
            case "StopZapret":
            case "StopBoth":
            case "InstallZapret2":
            case "UpdateZapret2":
            case "RemoveZapret2":
            case "RemoveZapret":
            case "VpnDisconnect":
                break;
            default:
                return false;
        }
        arguments = options.ToArray();
        return true;
    }

    private static bool IsWorkerFileName(string name, string extension)
    {
        return name.Length > extension.Length && name.Length <= 255 && name[0] != '-' &&
            name.IndexOfAny(Path.GetInvalidFileNameChars()) < 0 &&
            name.EndsWith(extension, StringComparison.OrdinalIgnoreCase);
    }
}
