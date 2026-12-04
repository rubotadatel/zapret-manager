using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.IO.Pipes;
using System.Linq;
using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Security.Principal;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.Win32.SafeHandles;

public sealed class ZapretAdminSession : IDisposable
{
    private NamedPipeClientStream connection;

    private ZapretAdminSession(NamedPipeClientStream connection)
    {
        this.connection = connection;
    }

    internal static ZapretAdminSession TryStart(string executable)
    {
        string pipeId = Guid.NewGuid().ToString("N");
        NamedPipeClientStream pipe = null;
        try
        {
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
                using (Process helper = Process.Start(options))
                {
                    if (helper == null) return null;
                    pipe = new NamedPipeClientStream(".", ZapretAdminWire.PipePrefix + pipeId,
                        PipeAccessRights.ReadWrite | PipeAccessRights.Synchronize, PipeOptions.None,
                        TokenImpersonationLevel.Identification, HandleInheritability.None);
                    pipe.Connect(9000);
                    uint serverPid;
                    if (!ZapretAdminWire.GetNamedPipeServerProcessId(pipe.SafePipeHandle, out serverPid) ||
                        serverPid != (uint)helper.Id)
                        return null;
                    pipe.WriteByte(ZapretAdminWire.ProtocolVersion);
                    pipe.Flush();
                    var handshake = Task.Run(() => pipe.ReadByte());
                    if (!handshake.Wait(2000) || handshake.Result != ZapretAdminWire.ProtocolVersion) return null;
                    var session = new ZapretAdminSession(pipe);
                    pipe = null;
                    return session;
                }
            }
        }
        catch (Win32Exception) { return null; }
        catch (IOException) { return null; }
        catch (UnauthorizedAccessException) { return null; }
        catch (TimeoutException) { return null; }
        catch (InvalidOperationException) { return null; }
        catch (AggregateException) { return null; }
        finally { if (pipe != null) pipe.Dispose(); }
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
        var pipe = connection;
        if (pipe == null) throw new InvalidOperationException("Administrative session has ended.");
        // The dashboard sends only one administrative action at a time.
        return Task.Run(() =>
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
            catch (IOException) { Dispose(); return 1; }
            catch (ObjectDisposedException) { return 1; }
        });
    }

    public void Dispose()
    {
        var pipe = Interlocked.Exchange(ref connection, null);
        if (pipe != null) pipe.Dispose();
    }
}

internal static class ZapretAdminWire
{
    internal const string PipePrefix = "ZapretManager.Admin.";
    internal const byte ProtocolVersion = 2;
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
        if (!IsAdministrator() || !Regex.IsMatch(parameters[1], @"\A[0-9a-f]{32}\z") ||
            !Int32.TryParse(parameters[2], NumberStyles.None, CultureInfo.InvariantCulture, out parentPid) ||
            !Int64.TryParse(parameters[3], NumberStyles.None, CultureInfo.InvariantCulture, out startTicks))
            return 2;

        var expectedUser = new SecurityIdentifier(parameters[4]);
        using (WindowsIdentity elevatedIdentity = WindowsIdentity.GetCurrent())
            if (!expectedUser.Equals(elevatedIdentity.User)) return 2;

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
                        if (parent.HasExited || elapsed.ElapsedMilliseconds >= 9000) return 1;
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
                if (!Regex.IsMatch(request[3], @"\Av?[0-9]{1,9}\.[0-9]{1,9}\.[0-9]{1,9}\z")) return false;
                options.AddRange(new[] { "-Tag", request[3] });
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
