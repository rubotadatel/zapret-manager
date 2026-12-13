Set-StrictMode -Version 2.0
$script:settingsKey = 'Software\ZapretManager\Preferences'
$script:startupKey = 'Software\Microsoft\Windows\CurrentVersion\Run'

function Get-ManagerPreference {
    param([string]$Name)
    $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($script:settingsKey)
    if ($key) {
        try { $key.GetValue($Name, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames) }
        finally { $key.Dispose() }
    }
}

function Set-ManagerPreference {
    param([string]$Name, [string]$Value)
    if ((Get-ManagerPreference $Name) -ceq $Value) { return }
    $key = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($script:settingsKey)
    try { $key.SetValue($Name, $Value, [Microsoft.Win32.RegistryValueKind]::String) }
    finally { $key.Dispose() }
}

function Get-ManagerSettings {
    $theme = [string](Get-ManagerPreference 'Theme')
    $interval = [string](Get-ManagerPreference 'LivePingSeconds')
    [pscustomobject]@{
        Theme = if ($theme -ceq 'Dark') { 'Dark' } else { 'Light' }
        Interval = if ($interval -in '0','5','10','15','30','60','120','300') { [int]$interval } else { 15 }
    }
}

function Set-ManagerSettings {
    param([ValidateSet('Light','Dark')][string]$Theme,
        [ValidateSet('0','5','10','15','30','60','120','300')][string]$Interval)
    if ($PSBoundParameters.ContainsKey('Theme')) { Set-ManagerPreference Theme $Theme }
    if ($PSBoundParameters.ContainsKey('Interval')) { Set-ManagerPreference LivePingSeconds $Interval }
}

function Get-ManagerVpnChoice {
    param([string]$ProfileId)
    if (-not $ProfileId) { $ProfileId = [string](Get-ManagerPreference 'LastProfile') }
    if ($ProfileId -notmatch '^[a-f0-9]{32}$') { return }
    $server = [string](Get-ManagerPreference "Location.$ProfileId")
    [pscustomobject]@{
        ProfileId = $ProfileId
        ServerId = if ($server -match '^[a-f0-9]{64}$') { $server } else { '' }
    }
}

function Set-ManagerVpnChoice {
    param([ValidatePattern('^[a-f0-9]{32}$')][string]$ProfileId,
        [ValidatePattern('^([a-f0-9]{64})?$')][string]$ServerId)
    if ($ServerId) { Set-ManagerPreference "Location.$ProfileId" $ServerId }
    Set-ManagerPreference 'LastProfile' $ProfileId
}

function Get-ManagerStartup {
    param([string]$Executable)
    if (-not $Executable) { return $false }
    $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($script:startupKey)
    if (-not $key) { return $false }
    try { return $key.GetValue('ZapretManager', '') -ieq ('"' + $Executable + '"') }
    finally { $key.Dispose() }
}

function Set-ManagerStartup {
    param([string]$Executable, [bool]$Enabled)
    if (-not $Executable -or $Executable -ine [Diagnostics.Process]::GetCurrentProcess().MainModule.FileName -or
        [IO.Path]::GetExtension($Executable) -ine '.exe') { throw 'Настройка доступна при запуске через ZapretManager.exe.' }
    $key = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($script:startupKey)
    try {
        if ($Enabled) {
            $key.SetValue('ZapretManager', ('"' + $Executable + '"'), [Microsoft.Win32.RegistryValueKind]::String)
        } elseif ($key.GetValue('ZapretManager','') -ieq ('"' + $Executable + '"')) {
            $key.DeleteValue('ZapretManager', $false)
        }
    } finally { $key.Dispose() }
}

Export-ModuleMember -Function Get-ManagerSettings, Set-ManagerSettings, Get-ManagerVpnChoice, Set-ManagerVpnChoice, Get-ManagerStartup, Set-ManagerStartup
