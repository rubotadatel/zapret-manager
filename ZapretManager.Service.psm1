Set-StrictMode -Version 2.0
Import-Module (Join-Path $PSScriptRoot 'ZapretManager.Profiles.psm1') -ErrorAction Stop
$script:serviceKey = 'HKLM:\SYSTEM\CurrentControlSet\Services\zapret'
$script:profileValue = 'zapret-discord-youtube'

function Read-ZapretProfileArguments {
    param([string]$InstallPath, [string]$Profile, [switch]$ForProbe)

    ZapretManager.Profiles\Read-ZapretProfileArguments $InstallPath $Profile -ForProbe:$ForProbe
}

function Initialize-ZapretServiceApi {
    if ('ZapretManager.ServiceConfiguration' -as [type]) { return }
    Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;

namespace ZapretManager {
    public static class ServiceConfiguration {
        private const uint Connect = 1, Create = 2, Change = 2, Delete = 0x00010000;
        private const uint NoChange = 0xffffffff;
        [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern IntPtr OpenSCManager(string machine, string database, uint access);
        [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern IntPtr OpenService(IntPtr manager, string name, uint access);
        [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern IntPtr CreateService(IntPtr manager, string name, string displayName, uint access,
            uint serviceType, uint startType, uint errorControl, string binaryPath, string group,
            IntPtr tag, string dependencies, string user, string password);
        [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern bool ChangeServiceConfig(IntPtr service, uint type, uint start, uint error,
            string binaryPath, string group, IntPtr tag, string dependencies, string user, string password, string displayName);
        [DllImport("advapi32.dll", SetLastError = true)] private static extern bool DeleteService(IntPtr service);
        [DllImport("advapi32.dll", SetLastError = true)] private static extern bool CloseServiceHandle(IntPtr handle);

        public static void SetCommand(string command) {
            IntPtr manager = OpenSCManager(null, null, Connect);
            if (manager == IntPtr.Zero) throw new Win32Exception();
            try {
                IntPtr service = OpenService(manager, "zapret", Change);
                if (service == IntPtr.Zero) throw new Win32Exception();
                try {
                    if (!ChangeServiceConfig(service, NoChange, NoChange, NoChange, command,
                        null, IntPtr.Zero, null, null, null, null)) throw new Win32Exception();
                } finally { CloseServiceHandle(service); }
            } finally { CloseServiceHandle(manager); }
        }

        public static void Register(string command) {
            const uint QueryStatus = 4, OwnProcess = 16, AutoStart = 2, NormalError = 1;
            IntPtr manager = OpenSCManager(null, null, Create);
            if (manager == IntPtr.Zero) throw new Win32Exception();
            try {
                IntPtr service = CreateService(manager, "zapret", "zapret", QueryStatus, OwnProcess,
                    AutoStart, NormalError, command, null, IntPtr.Zero, null, null, null);
                if (service == IntPtr.Zero) throw new Win32Exception();
                CloseServiceHandle(service);
            } finally { CloseServiceHandle(manager); }
        }

        public static void Unregister() {
            IntPtr manager = OpenSCManager(null, null, Connect);
            if (manager == IntPtr.Zero) throw new Win32Exception();
            try {
                IntPtr service = OpenService(manager, "zapret", Delete);
                if (service == IntPtr.Zero) {
                    int error = Marshal.GetLastWin32Error();
                    if (error == 1060) return;
                    throw new Win32Exception(error);
                }
                try {
                    if (!DeleteService(service)) throw new Win32Exception();
                } finally { CloseServiceHandle(service); }
            } finally { CloseServiceHandle(manager); }
        }
    }
}
'@ -ErrorAction Stop
}

function Assert-ZapretTrustedWinws {
    param([Parameter(Mandatory)][string]$Path)

    if ($Path.StartsWith('\??\', [StringComparison]::Ordinal)) { $Path = $Path.Substring(4) }
    if ($Path -notmatch '\A[A-Za-z]:\\' -or $Path -match '[%\x00-\x1f]' -or
        [IO.Path]::GetFileName($Path) -ine 'winws.exe') {
        throw 'Укажите полный локальный путь к winws.exe.'
    }
    $location = [IO.Path]::GetFullPath($Path)
    if (-not [IO.File]::Exists($location)) { throw "Не найден файл winws.exe. $location" }

    $trustedOwners = @(
        'S-1-5-18'
        'S-1-5-32-544'
        'S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464'
    )
    $replace = [Security.AccessControl.FileSystemRights]'Delete,DeleteSubdirectoriesAndFiles,ChangePermissions,TakeOwnership'
    $write = [Security.AccessControl.FileSystemRights]::Write
    $volume = [IO.Path]::GetPathRoot($location)
    $depth = 0
    while ($location) {
        if ([IO.File]::GetAttributes($location) -band [IO.FileAttributes]::ReparsePoint) {
            throw "Путь к winws.exe содержит ссылку. $location"
        }
        $acl = Get-Acl -LiteralPath $location -ErrorAction Stop
        if ($acl.GetOwner([Security.Principal.SecurityIdentifier]).Value -notin $trustedOwners) {
            throw "Владельцем файла или папки winws.exe должен быть администратор или система. $location"
        }
        # Creating siblings in a drive root does not grant replacement of existing path components.
        $unsafe = if ($depth -le 2 -and ($location -ine $volume -or $depth -le 1)) { $replace -bor $write } else { $replace }
        foreach ($rule in $acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier])) {
            if ($rule.AccessControlType -eq [Security.AccessControl.AccessControlType]::Allow -and
                ($rule.PropagationFlags -band [Security.AccessControl.PropagationFlags]::InheritOnly) -eq 0 -and
                $rule.IdentityReference.Value -notin $trustedOwners -and ($rule.FileSystemRights -band $unsafe)) {
                throw "Путь к winws.exe должен быть защищён от изменений обычными пользователями. $location"
            }
        }
        $location = [IO.Path]::GetDirectoryName($location)
        $depth++
    }
}

function Assert-ZapretTrustedServiceCommand {
    param([string]$Command)

    if ($Command -notmatch '\A\s*(?:"(?<file>[^"\r\n]+)"|(?<file>[^\s"]+))(?=\s|\z)') {
        throw 'Не удалось определить исполняемый файл службы zapret.'
    }
    Assert-ZapretTrustedWinws -Path $Matches.file
}

function Get-ZapretServiceCommandLine {
    param([string]$InstallPath, [string]$Profile)

    $binary = Join-Path $InstallPath 'bin\winws.exe'
    Assert-ZapretTrustedWinws -Path $binary
    '"' + $binary + '" ' + (Read-ZapretProfileArguments $InstallPath $Profile)
}

function Set-ZapretServiceCommand {
    param([string]$Command)

    Assert-ZapretTrustedServiceCommand $Command
    Initialize-ZapretServiceApi
    [ZapretManager.ServiceConfiguration]::SetCommand($Command)
    if ((Get-ItemPropertyValue -LiteralPath $script:serviceKey -Name ImagePath -ErrorAction Stop) -cne $Command) {
        throw 'Windows did not retain the full zapret command.'
    }
}

function Set-ZapretServiceRunning {
    param([bool]$Running)

    $service = Get-Service -Name zapret -ErrorAction SilentlyContinue
    if ($null -eq $service) {
        if ($Running) { throw 'The zapret service is not registered.' }
        return
    }
    try {
        if ($Running) {
            if ($service.Status -ne 'Running') {
                $key = Get-Item -LiteralPath $script:serviceKey -ErrorAction Stop
                try { $command = [string]$key.GetValue('ImagePath', '', [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames) }
                finally { $key.Dispose() }
                Assert-ZapretTrustedServiceCommand $command
                Start-Service -InputObject $service -ErrorAction Stop
            }
            $service.WaitForStatus('Running', [TimeSpan]::FromSeconds(12))
        } else {
            if ($service.Status -ne 'Stopped') { Stop-Service -InputObject $service -ErrorAction Stop }
            $service.WaitForStatus('Stopped', [TimeSpan]::FromSeconds(12))
        }
    } finally {
        $service.Dispose()
    }
}

function Set-ZapretProfileLabel {
    param([string]$Profile)

    if ($Profile) {
        Set-ItemProperty -LiteralPath $script:serviceKey -Name $script:profileValue -Value ([IO.Path]::GetFileNameWithoutExtension($Profile)) -ErrorAction Stop
    }
}

function Register-ZapretService {
    param([string]$Command, [string]$Profile)

    Assert-ZapretTrustedServiceCommand $Command
    Initialize-ZapretServiceApi
    [ZapretManager.ServiceConfiguration]::Register($Command)
    try { Set-ZapretProfileLabel $Profile } catch {
        [ZapretManager.ServiceConfiguration]::Unregister()
        throw
    }
}

function Unregister-ZapretService {
    Set-ZapretServiceRunning $false
    Initialize-ZapretServiceApi
    [ZapretManager.ServiceConfiguration]::Unregister()
}

function Switch-ZapretProfile {
    param([string]$Profile, $State)

    if ($Profile -notin $State.Profiles) { throw "No installed profile matches $Profile." }
    $command = Get-ZapretServiceCommandLine $State.InstallPath $Profile
    $registered = $false
    $changed = $false
    try {
        if ($State.ServiceStatus -eq 'Missing') {
            Register-ZapretService $command $Profile
            $registered = $true
        } elseif ($State.ServiceCommand -cne $command) {
            Set-ZapretServiceRunning $false
            Set-ZapretServiceCommand $command
            $changed = $true
        }
        Set-ZapretServiceRunning $true
        Set-ZapretProfileLabel $Profile
    } catch {
        if ($registered) {
            Unregister-ZapretService
        } elseif ($State.ServiceCommand) {
            if ($changed -or (Get-ItemPropertyValue -LiteralPath $script:serviceKey -Name ImagePath) -cne $State.ServiceCommand) {
                Set-ZapretServiceRunning $false
                Set-ZapretServiceCommand $State.ServiceCommand
            }
            Set-ZapretServiceRunning $State.Running
            Set-ZapretProfileLabel $State.ActiveProfile
        }
        throw
    }
}

Export-ModuleMember -Function Read-ZapretProfileArguments, Assert-ZapretTrustedWinws, Get-ZapretServiceCommandLine, Set-ZapretServiceCommand,
    Set-ZapretServiceRunning, Set-ZapretProfileLabel, Register-ZapretService, Unregister-ZapretService, Switch-ZapretProfile
