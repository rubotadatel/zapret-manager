Set-StrictMode -Version 2.0
Import-Module (Join-Path $PSScriptRoot 'ZapretManager.Profiles.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'ZapretManager.Zapret2.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'ZapretManager.Core.psm1') -ErrorAction Stop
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

        [StructLayout(LayoutKind.Sequential)]
        private struct ServiceStatusProcess {
            public uint Type, CurrentState, AcceptedControls, Win32Exit, ServiceExit, CheckPoint, WaitHint, ProcessId, Flags;
        }
        [DllImport("advapi32.dll", SetLastError = true)]
        private static extern bool QueryServiceStatusEx(IntPtr service, int level, out ServiceStatusProcess status, int length, out int needed);

        public static uint GetProcessId() {
            IntPtr manager = OpenSCManager(null, null, Connect);
            if (manager == IntPtr.Zero) throw new Win32Exception();
            try {
                IntPtr service = OpenService(manager, "zapret", 4 /* SERVICE_QUERY_STATUS */);
                if (service == IntPtr.Zero) {
                    int error = Marshal.GetLastWin32Error();
                    if (error == 1060) return 0;
                    throw new Win32Exception(error);
                }
                try {
                    ServiceStatusProcess status;
                    int needed;
                    if (!QueryServiceStatusEx(service, 0, out status, Marshal.SizeOf(typeof(ServiceStatusProcess)), out needed))
                        throw new Win32Exception();
                    return status.ProcessId;
                } finally { CloseServiceHandle(service); }
            } finally { CloseServiceHandle(manager); }
        }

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
        [IO.Path]::GetFileName($Path) -notin 'winws.exe', 'winws2.exe') {
        throw 'Укажите полный локальный путь к исполняемому файлу zapret.'
    }
    $location = [IO.Path]::GetFullPath($Path)
    if (-not [IO.File]::Exists($location)) { throw "Не найден исполняемый файл zapret. $location" }
    if ([IO.Path]::GetFileName($location) -ieq 'winws2.exe') {
        $root = [IO.Path]::GetDirectoryName([IO.Path]::GetDirectoryName($location))
        if ($location -ine (Join-Path $root 'bin\winws2.exe')) { throw 'Выберите пакет Zapret 2 во вкладке «Тесты».' }
        if ($root -ieq (Get-Zapret2InstallPath)) { $null = Assert-Zapret2Package -InstallPath $root }
        elseif ($root -ieq (Get-Zapret2LegacyPath)) { $null = Assert-Zapret2LegacyPackage -InstallPath $root }
        else { throw 'Для Zapret 2 выберите пакет Flowseal, установленный менеджером.' }
    }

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
    param([string]$Command, [string]$Profile)

    if ($Command -notmatch '\A\s*(?:"(?<file>[^"\r\n]+)"|(?<file>[^\s"]+))(?=\s|\z)') {
        throw 'Не удалось определить исполняемый файл службы zapret.'
    }
    $binary = $Matches.file
    Assert-ZapretTrustedWinws -Path $binary
    if ([IO.Path]::GetFileName($binary) -ieq 'winws2.exe') {
        $root = [IO.Path]::GetDirectoryName([IO.Path]::GetDirectoryName($binary))
        if (-not $Profile) { $Profile = Get-ZapretServiceValue $script:profileValue }
        $files = Get-ZapretProfileFiles $root | Sort-Object -Property @{
            Expression = { if ($_.Name -ieq $Profile -or $_.BaseName -ieq $Profile) { 0 } else { 1 } }
        }
        foreach ($file in $files) {
            try { $arguments = Read-ZapretProfileArguments $root $file.Name } catch { continue }
            if ($Command -ceq ('"' + (Join-Path $root 'bin\winws2.exe') + '" ' + $arguments)) { return }
        }
        throw 'Команда службы zapret2 не соответствует ни одной установленной стратегии. Выберите стратегию заново.'
    }
}

function Get-ZapretEngineBinaryPath {
    param([Parameter(Mandatory)][string]$InstallPath)

    if ($InstallPath -in @((Get-Zapret2InstallPath), (Get-Zapret2LegacyPath))) { return (Join-Path $InstallPath 'bin\winws2.exe') }
    Join-Path $InstallPath 'bin\winws.exe'
}

function Get-ZapretServiceCommandLine {
    param([string]$InstallPath, [string]$Profile)

    $binary = Get-ZapretEngineBinaryPath $InstallPath
    Assert-ZapretTrustedWinws -Path $binary
    '"' + $binary + '" ' + (Read-ZapretProfileArguments $InstallPath $Profile)
}

function Set-ZapretServiceCommand {
    param([string]$Command, [string]$Profile)

    Assert-ZapretTrustedServiceCommand $Command $Profile
    Initialize-ZapretServiceApi
    [ZapretManager.ServiceConfiguration]::SetCommand($Command)
    if ((Get-ItemPropertyValue -LiteralPath $script:serviceKey -Name ImagePath -ErrorAction Stop) -cne $Command) {
        throw 'Windows did not retain the full zapret command.'
    }
}

function Assert-ZapretNoOtherEngine {
    param([switch]$AllowManaged)

    $processes = @(Get-Process -Name winws, winws2 -ErrorAction SilentlyContinue)
    if (-not $processes.Count) { return }
    try {
        $managedId = 0
        if ($AllowManaged) {
            Initialize-ZapretServiceApi
            $managedId = [ZapretManager.ServiceConfiguration]::GetProcessId()
        }
        foreach ($process in $processes) {
            if ($process.Id -ne $managedId -and -not $process.HasExited) {
                throw 'Остановите отдельно запущенный winws или winws2 и повторите действие.'
            }
        }
    } finally { foreach ($process in $processes) { $process.Dispose() } }
}

function Set-ZapretServiceRunning {
    param([bool]$Running, [string]$Profile)

    $service = Get-Service -Name zapret -ErrorAction SilentlyContinue
    if ($null -eq $service) {
        if ($Running) { throw 'The zapret service is not registered.' }
        return
    }
    try {
        if ($Running) {
            if ($service.Status -ne 'Running') {
                Assert-ZapretNoOtherEngine
                $key = Get-Item -LiteralPath $script:serviceKey -ErrorAction Stop
                try { $command = [string]$key.GetValue('ImagePath', '', [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames) }
                finally { $key.Dispose() }
                Assert-ZapretTrustedServiceCommand $command $Profile
                Start-Service -InputObject $service -ErrorAction Stop
            }
            $service.WaitForStatus('Running', [TimeSpan]::FromSeconds(12))
        } else {
            $oldProcess = $null
            if ($service.Status -ne 'Stopped') {
                Initialize-ZapretServiceApi
                $servicePid = [ZapretManager.ServiceConfiguration]::GetProcessId()
                if ($servicePid) { $oldProcess = Get-Process -Id $servicePid -ErrorAction SilentlyContinue }
            }
            try {
                if ($service.Status -ne 'Stopped') { Stop-Service -InputObject $service -ErrorAction Stop }
                $service.WaitForStatus('Stopped', [TimeSpan]::FromSeconds(12))
                if ($oldProcess -and -not $oldProcess.WaitForExit(12000)) { throw 'Процесс прежнего движка не завершился.' }
            } finally { if ($oldProcess) { $oldProcess.Dispose() } }
        }
    } finally {
        $service.Dispose()
    }
}

function Get-ZapretServiceValue {
    param([string]$Name)

    $key = Get-Item -LiteralPath $script:serviceKey -ErrorAction SilentlyContinue
    if ($null -ne $key) {
        try { $key.GetValue($Name, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames) }
        finally { $key.Dispose() }
    }
}

function Set-ZapretProfileLabel {
    param([string]$Profile)

    if ($Profile) {
        Set-ItemProperty -LiteralPath $script:serviceKey -Name $script:profileValue -Value ([IO.Path]::GetFileNameWithoutExtension($Profile)) -ErrorAction Stop
    } elseif ($null -ne (Get-ZapretServiceValue $script:profileValue)) {
        Remove-ItemProperty -LiteralPath $script:serviceKey -Name $script:profileValue -ErrorAction Stop
    }
}

function Register-ZapretService {
    param([string]$Command, [string]$Profile)

    Assert-ZapretTrustedServiceCommand $Command $Profile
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

function Assert-ZapretStableServiceState {
    param($State)
    if ($State.ServiceStatus -notin 'Missing', 'Running', 'Stopped') {
        throw "Дождитесь, пока служба zapret запустится или остановится. Текущее состояние: $($State.ServiceStatus)."
    }
}

function Restore-ZapretEngineConfiguration {
    param($State, [string]$Command, [string]$Profile, [bool]$Registered, [bool]$ChangeAttempted)

    $current = Get-ZapretState
    Assert-ZapretStableServiceState $current
    if ($current.ServiceStatus -eq 'Missing') {
        if ($State.ServiceStatus -eq 'Missing') { return }
        throw 'Во время переключения регистрация службы была удалена.'
    }
    $running = $current.Running
    if ($current.ServiceCommand -cne $State.ServiceCommand) {
        if ((-not $ChangeAttempted -and -not $Registered) -or $current.ServiceCommand -cne $Command) {
            throw 'Команду службы изменил другой процесс. Проверьте выбранный движок.'
        }
        if ($Registered) { Unregister-ZapretService; return }
        if ($running) { Set-ZapretServiceRunning $false; $running = $false }
        try { Assert-ZapretTrustedServiceCommand $State.ServiceCommand $State.ActiveProfile } catch {
            $reason = $_.Exception.Message
            try { Set-ZapretProfileLabel $Profile } catch { $reason += " Не удалось записать название профиля: $($_.Exception.Message)" }
            throw "Служба остановлена. Выбрана новая стратегия «$Profile». Вернуть прежнюю команду не удалось: $reason"
        }
        Set-ZapretServiceCommand $State.ServiceCommand $State.ActiveProfile
    }
    if ($running -ne $State.Running) { Set-ZapretServiceRunning $State.Running $State.ActiveProfile }
    if ($current.ActiveProfile -cne $State.ActiveProfile) { Set-ZapretProfileLabel $State.ActiveProfile }
}

function Set-ZapretEngineConfiguration {
    param([string]$Command, [string]$Profile, $State, [bool]$Running)

    $registered = $false
    $changeAttempted = $false
    Assert-ZapretNoOtherEngine -AllowManaged
    try {
        if ($State.ServiceStatus -eq 'Missing') {
            Register-ZapretService $command $Profile
            $registered = $true
        } elseif ($State.ServiceCommand -cne $command) {
            Set-ZapretServiceRunning $false
            $changeAttempted = $true
            Set-ZapretServiceCommand $command $Profile
        }
        Set-ZapretServiceRunning $Running $Profile
        Set-ZapretProfileLabel $Profile
    } catch {
        $failure = $_
        try { Restore-ZapretEngineConfiguration $State $Command $Profile $registered $changeAttempted } catch {
            throw "$($failure.Exception.Message) $($_.Exception.Message)"
        }
        throw $failure
    }
}

function Switch-ZapretProfile {
    param([string]$Profile, $State)

    Assert-ZapretStableServiceState $State
    if ($Profile -notin $State.Profiles) { throw "No installed profile matches $Profile." }
    $command = Get-ZapretServiceCommandLine $State.InstallPath $Profile
    Set-ZapretEngineConfiguration $command $Profile $State $true
}

function Select-ZapretEngine {
    param([Parameter(Mandatory)][ValidateSet('Zapret1', 'Zapret2')][string]$Engine)

    $state = Get-ZapretState
    Assert-ZapretStableServiceState $state
    $legacy = $state.Engine -eq 'Zapret2' -and $state.InstallPath -ieq (Get-Zapret2LegacyPath)
    if (-not $legacy -and $state.Engine -eq $Engine -and $state.InstallPath -and $state.ServiceCommand) { return }
    if ($Engine -eq 'Zapret2') {
        $root = Install-Zapret2Package
    } elseif ($state.Zapret1Path) {
        $root = $state.Zapret1Path
    } else {
        Import-Module (Join-Path $PSScriptRoot 'ZapretManager.Components.psm1') -ErrorAction Stop
        $root = Install-ZapretClassicForSelection
    }
    $profiles = @(Get-ZapretProfileFiles $root | Sort-Object Name | Select-Object -ExpandProperty Name)
    if (-not $profiles.Count) { throw "В пакете $Engine нет стратегий." }
    $profile = if ($legacy -and $Engine -eq 'Zapret2' -and $state.ActiveProfile -in $profiles) { $state.ActiveProfile }
        else { Get-ZapretServiceValue "ZapretManager.$Engine.Profile" }
    if ($profile -notin $profiles) {
        $profile = if ('general.bat' -in $profiles) { 'general.bat' } else { $profiles[0] }
    }
    $command = Get-ZapretServiceCommandLine $root $profile
    if ($state.ServiceCommand) {
        if ($state.Running) {
            try { Assert-ZapretTrustedServiceCommand $state.ServiceCommand $state.ActiveProfile }
            catch {
                if (-not $legacy) { throw }
                throw 'Старая служба Zapret 2 запущена с изменёнными файлами. Остановите её на главной странице, затем снова выберите Zapret 2 во вкладке «Тесты».'
            }
        }
        if ($state.ActiveProfile -in $state.Profiles) {
            Set-ItemProperty -LiteralPath $script:serviceKey -Name "ZapretManager.$($state.Engine).Profile" -Value $state.ActiveProfile -ErrorAction Stop
        }
        if ($state.Engine -eq 'Zapret1' -and $state.InstallPath) {
            Set-ItemProperty -LiteralPath $script:serviceKey -Name 'ZapretManager.Zapret1.Path' -Value $state.InstallPath -ErrorAction Stop
        }
    }
    Set-ZapretEngineConfiguration $command $profile $state $state.Running
}

Export-ModuleMember -Function Read-ZapretProfileArguments, Assert-ZapretTrustedWinws, Get-ZapretServiceCommandLine, Set-ZapretServiceCommand,
    Set-ZapretServiceRunning, Set-ZapretProfileLabel, Register-ZapretService, Unregister-ZapretService, Switch-ZapretProfile,
    Select-ZapretEngine, Get-ZapretEngineBinaryPath, Assert-ZapretNoOtherEngine, Assert-ZapretTrustedServiceCommand
