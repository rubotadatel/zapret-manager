$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0
$project = Split-Path $PSScriptRoot -Parent
Import-Module (Join-Path $project 'ZapretManager.ServiceSettings.psm1') -Force
Import-Module (Join-Path $project 'ZapretManager.Profiles.psm1')
Import-Module (Join-Path $project 'ZapretManager.Components.psm1')
Add-Type -AssemblyName System.IO.Compression.FileSystem
$tempRoot = [IO.Path]::GetTempPath().TrimEnd('\')
$scratch = [IO.Directory]::CreateDirectory((Join-Path $tempRoot ('zapret-settings-' + [guid]::NewGuid().ToString('N'))))
function Assert($Condition, [string]$Message) { if (-not $Condition) { throw $Message } }
function Assert-Refused([scriptblock]$Action, [string]$ErrorPattern) {
    try { & $Action } catch { if ($_.Exception.Message -like $ErrorPattern) { return }; throw }
    throw "Expected error matching $ErrorPattern"
}
function Save($Mode, $Tcp, $Udp, $Ip, $Check, $Revision = (Get-ZapretServiceSettings).Revision) {
    Set-ZapretServiceSettings $Mode $Tcp $Udp $Ip $Check $Revision
}
try {
    [IO.Compression.ZipFile]::ExtractToDirectory((Join-Path $project 'offline-assets\zapret-discord-youtube-1.10.4.zip'),$scratch.FullName)
    $root = Join-Path $scratch.FullName 'zapret-discord-youtube-1.10.4'
    $state = [pscustomobject]@{ InstallPath=$root; Running=$true; ServiceCommand='initial'; ServiceStatus='Running'; ActiveProfile='general.bat'; Profiles=@('general.bat') }
    $events = [Collections.Generic.List[string]]::new()
    $module = Get-Module ZapretManager.ServiceSettings
    & $module {
        param($item,$fake,$log)
        $script:testRoot = $item
        $script:testState = $fake
        $script:events = $log
        function script:Get-EditableZapretRoot { $script:testRoot }
        function script:Assert-ProtectedZapretItem { param($Item) }
        function script:Get-ZapretState { $script:testState.PSObject.Copy() }
        function script:Get-ZapretServiceCommandLine { param($InstallPath,$Profile) Read-ZapretProfileArguments $InstallPath $Profile }
        function script:Set-ZapretServiceCommand { param($Command) $script:events.Add('command'); $script:testState.ServiceCommand = $Command }
        function script:Set-ZapretServiceRunning {
            param($Running)
            $script:events.Add([string]$Running)
            if ($Running -and $script:failNextStart) { $script:failNextStart=$false; throw 'Fixture could not start service' }
            $script:testState.Running = $Running
        }
        $script:failNextStart=$false
    } (Get-Item $root) $state $events
    & (Get-Module ZapretManager.Components) { param($path) Initialize-ZapretUserLists $path '' } $root

    $initial = Get-ZapretServiceSettings
    Assert ($initial.SupportsPortRanges -and $initial.GameMode -eq 'disabled' -and $initial.AutoUpdateCheck) 'Default Game Filter or auto check'
    Assert ($initial.IpSetMode -eq 'none' -and $initial.CanLoadIpSet) 'Bundled backup not available'
    $backup = Join-Path $root 'lists\ipset-all.txt.backup'
    $list = Join-Path $root 'lists\ipset-all.txt'
    $game = Join-Path $root 'utils\game_filter.enabled'
    $backupHash = (Get-FileHash $backup).Hash
    Save tcp '1024-2000, 3005' 50000 loaded $false
    Assert ((Get-FileHash $list).Hash -eq $backupHash -and -not [IO.File]::Exists($backup)) 'IPSet backup was not restored'
    Assert ($state.ServiceCommand -match '--wf-tcp=[^ ]*1024-2000,3005' -and $state.ServiceCommand -match '--wf-udp=[^ ]*,12 ') 'Service did not receive the new port filters'
    Assert (($events -join ',') -ceq 'False,command,True') 'Running service was not restarted correctly'
    Assert-Refused { Save tcp 1000 50000 loaded $false $initial.Revision } '*изменились*'
    foreach ($bad in '0','01','65536','90-80','23,,40','443&cmd','443,') {
        Assert (-not (ConvertTo-ZapretPortRanges $bad)) "Invalid port $bad accepted"
    }

    $events.Clear()
    $state.Running=$false
    $state.ServiceStatus='Stopped'
    Save udp 3000 4000 any $true
    Assert (($events -join ',') -eq 'command' -and -not $state.Running) 'Stopped service was started'
    Assert ((Get-FileHash $backup).Hash -eq $backupHash -and (Get-Item $list).Length -eq 0) 'Switch to any lost the list'
    Assert ((Get-ZapretServiceSettings).IpSetMode -eq 'any') 'Empty file misclassified'
    Save udp 3000 4000 none $true
    Assert ((Get-ZapretServiceSettings).IpSetMode -eq 'none' -and (Get-FileHash $backup).Hash -eq $backupHash) 'Switch to none lost the list'
    $new = [IO.Directory]::CreateDirectory((Join-Path $scratch.FullName 'upgrade'))
    foreach ($folder in 'utils','lists') { $null=[IO.Directory]::CreateDirectory((Join-Path $new.FullName $folder)) }
    & (Get-Module ZapretManager.Components) { param($new,$old) Initialize-ZapretUserLists $new $old } $new.FullName $root
    Assert ((Get-FileHash (Join-Path $new.FullName 'lists\ipset-all.txt.backup')).Hash -eq $backupHash) 'Upgrade lost IPSet backup'
    $migration = Get-Module ZapretManager.Components
    $link = Join-Path $scratch.FullName 'linked-list.txt'
    $null = New-Item -ItemType HardLink -Path $link -Target $backup
    Assert-Refused { & $migration { param($p) (Open-ZapretMigrationFile $p).Dispose() } $link } '*через ссылку*'
    [IO.File]::Delete($link)
    $junction = Join-Path $scratch.FullName 'linked-lists'
    try { $null = New-Item -ItemType Junction -Path $junction -Target (Join-Path $root 'lists') }
    catch [ComponentModel.Win32Exception] { if ($_.Exception.NativeErrorCode -ne 5) { throw }; Write-Verbose 'Junction creation was denied by Windows.' }
    if ([IO.Directory]::Exists($junction) -and ((Get-Item $junction -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        try {
            Assert-Refused { & $migration { param($p) (Open-ZapretMigrationFile $p).Dispose() } (Join-Path $junction 'ipset-all.txt') } '*через ссылку*'
        } finally { [IO.Directory]::Delete($junction) }
    }

    $before = Get-ZapretServiceSettings
    $oldCommand = $state.ServiceCommand
    $state.Running=$true; $state.ServiceStatus='Running'
    & $module { $script:failNextStart=$true }
    Assert-Refused { Save all 3524 4001 loaded $false } '*Fixture could not start*'
    $restored = Get-ZapretServiceSettings
    Assert ($before.Revision -eq $restored.Revision) ("Rollback did not restore files: " + ($restored | ConvertTo-Json -Compress))
    Assert ($state.ServiceCommand -ceq $oldCommand) 'Rollback did not restore service command'
    Assert $state.Running 'Rollback did not restore running service'
    $state.ServiceStatus='StartPending'
    Assert-Refused { Save all 3524 4001 loaded $false } '*Состояние службы*'
    Assert ($before.Revision -eq (Get-ZapretServiceSettings).Revision) 'Modified files with pending service state'
    $events.Clear()
    Save udp 3000 4000 none $false
    Assert ($events.Count -eq 0 -and -not (Get-ZapretServiceSettings).AutoUpdateCheck) 'Auto check disturbed the service'
    [IO.File]::Delete($backup)
    Assert (-not (Get-ZapretServiceSettings).CanLoadIpSet) 'Missing backup still offered'
    Assert-Refused { Save udp 3000 4000 loaded $false } '*Нет сохранённого списка*'

    [IO.File]::WriteAllText((Join-Path $root 'service.bat'), ':game_switch_status')
    [IO.File]::WriteAllText($game,"all`r`n")
    $state.ServiceStatus='Missing'; $state.Running=$false; $state.ServiceCommand=$null
    Assert (-not (Get-ZapretServiceSettings).SupportsPortRanges) 'Legacy package advertised port ranges'
    Save tcp '1024-65535' '1024-65535' none $false
    Assert ([IO.File]::ReadAllText($game) -ceq "tcp`r`n") 'Incorrect legacy TCP representation'
    Save disabled '1024-65535' '1024-65535' none $false
    Assert (-not [IO.File]::Exists($game)) 'Legacy disable retained the flag'
    Assert-Refused { Save all 134 '1024-65535' none $false } '*стандартные диапазоны*'
    [IO.File]::WriteAllText($game,'')
    & $migration { param($new,$old) Initialize-ZapretUserLists $new $old } $new.FullName $root
    Assert ([IO.File]::ReadAllText((Join-Path $new.FullName 'utils\game_filter.enabled')).Trim() -ceq 'udp') 'Legacy empty marker lost its meaning'
    Assert ((Get-FileHash (Join-Path $new.FullName 'lists\ipset-all.txt.backup')).Hash -eq $backupHash) 'Old install without backup displaced the new default list'
    'PASS: Flowseal settings, ports, IPSet transitions, release migration, stale changes, service rollback and legacy markers.'
} finally {
    if ($scratch.Parent.FullName -ieq $tempRoot -and $scratch.Name -match '^zapret-settings-[0-9a-f]{32}$') {
        Remove-Item -LiteralPath $scratch.FullName -Recurse -Force
    }
}
