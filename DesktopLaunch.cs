using System;
using System.IO;
using System.Reflection;
using System.Runtime.InteropServices;
using Microsoft.CSharp.RuntimeBinder;

internal static class ZapretDesktopLaunch
{
    internal const string Marker = "--desktop-ui";
    private const string ElevatedDesktopMessage =
        "Windows повторно открыла интерфейс с правами администратора. В свойствах EXE на вкладке «Совместимость» " +
        "снимите флажок «Запускать эту программу от имени администратора» и запустите EXE двойным щелчком. " +
        "Если весь рабочий стол работает с повышенными правами, войдите в обычную учётную запись Windows.";

    [DllImport("ole32.dll", PreserveSig = false)]
    private static extern void CoCreateInstance(ref Guid classId, IntPtr outer, uint context,
        ref Guid interfaceId, [MarshalAs(UnmanagedType.IDispatch)] out object instance);

    internal static void OpenFromElevatedStart(bool fromDesktop, string restartId)
    {
        if (fromDesktop) throw new InvalidOperationException(ElevatedDesktopMessage);
        string path = Assembly.GetExecutingAssembly().Location;
        string arguments = Marker + (restartId == null ? "" : " --after-update " + restartId);
        try
        {
            // Ask the desktop's own automation object to open this EXE in the signed-in user's session.
            var shellWindowsClass = new Guid("9BA05972-F6A8-11CF-A442-00A0C90A8F39");
            var dispatchId = new Guid("00020400-0000-0000-C000-000000000046");
            object windowsObject;
            const uint localServer = 4;
            CoCreateInstance(ref shellWindowsClass, IntPtr.Zero, localServer, ref dispatchId, out windowsObject);
            dynamic windows = windowsObject;
            object location = 0, root = null;
            int handle = 0;
            const int desktopWindow = 8, needDispatch = 1;
            dynamic desktop = windows.FindWindowSW(ref location, ref root, desktopWindow, out handle, needDispatch);
            if (desktop == null) throw new COMException("Desktop view unavailable.");
            desktop.Document.Application.ShellExecute(path, arguments, Path.GetDirectoryName(path), "open", 1);
        }
        catch (COMException error) { throw DesktopUnavailable(error); }
        catch (UnauthorizedAccessException error) { throw DesktopUnavailable(error); }
        catch (RuntimeBinderException error) { throw DesktopUnavailable(error); }
    }

    private static Exception DesktopUnavailable(Exception error)
    {
        return new InvalidOperationException("Не удалось открыть интерфейс через Проводник Windows (0x" +
            error.HResult.ToString("X8") + "). Откройте папку с EXE в Проводнике и запустите его двойным щелчком " +
            "из обычной учётной записи Windows.");
    }
}
