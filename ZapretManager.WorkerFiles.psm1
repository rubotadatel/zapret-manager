Set-StrictMode -Version Latest

function Test-ZapretWorkerElevated {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    try {
        [Security.Principal.WindowsPrincipal]::new($identity).IsInRole(
            [Security.Principal.WindowsBuiltInRole]::Administrator)
    } finally { $identity.Dispose() }
}

function Enter-ZapretMachineAction {
    # Services and TUN interfaces are machine-wide even when managers use different logon sessions.
    $mutex = [Threading.Mutex]::new($false, 'Global\ZapretManagerMachineAction')
    try {
        try { $held = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $held = $true }
        if (-not $held) { throw [TimeoutException]::new('Другое окно Zapret Manager уже выполняет системное действие.') }
        return $mutex
    } catch { $mutex.Dispose(); throw }
}

function Get-ZapretProtectedRunsDirectory {
    $programFiles = [Environment]::GetFolderPath([Environment+SpecialFolder]::ProgramFiles)
    if (-not $programFiles) { throw 'Program Files is unavailable.' }
    Join-Path $programFiles 'Zapret Manager Runs'
}

function Get-ZapretWorkerResultPath {
    param(
        [Parameter(Mandatory)][ValidatePattern('\A[0-9a-f]{32}\z')][string]$RunId,
        [switch]$Protected
    )

    if ($Protected) {
        Join-Path (Join-Path (Get-ZapretProtectedRunsDirectory) $RunId) 'result.json'
        return
    }
    $local = [Environment]::GetFolderPath([Environment+SpecialFolder]::LocalApplicationData)
    if (-not $local) { throw 'LocalApplicationData is unavailable.' }
    Join-Path (Join-Path $local 'ZapretManager\runs') "$RunId.json"
}

function Get-ZapretTestCancellationPath {
    param([Parameter(Mandatory)][string]$ResultPath)

    $result = [IO.Path]::GetFullPath($ResultPath)
    $name = [IO.Path]::GetFileNameWithoutExtension($result)
    if ($name -ieq 'result') { $name = Split-Path -Leaf (Split-Path -Parent $result) }
    $normal = Get-ZapretWorkerResultPath -RunId $name
    $protected = Get-ZapretWorkerResultPath -RunId $name -Protected
    if ($result -ine $normal -and $result -ine $protected) { throw 'Unexpected test result location.' }
    Join-Path (Split-Path -Parent $normal) "$name.cancel"
}

function Read-ZapretWorkerRequestText {
    param([Parameter(Mandatory)][string]$WorkerRoot)

    $request = $env:ZAPRET_MANAGER_REQUEST_PAYLOAD
    if (-not $request) { return }
    $root = [IO.DirectoryInfo]::new($WorkerRoot)
    $programFiles = [Environment]::GetFolderPath([Environment+SpecialFolder]::ProgramFiles)
    $path = Join-Path $root.FullName 'request.txt'
    if (-not (Test-ZapretWorkerElevated) -or $null -eq $root.Parent -or $root.Parent.FullName -ine $programFiles -or
        $root.Name -cnotmatch '\A\.ZapretManagerRun-[0-9a-f]{32}\z' -or
        ($root.Attributes -band [IO.FileAttributes]::ReparsePoint) -or $request -ine $path) {
        throw 'Unexpected text request location.'
    }
    $file = [IO.FileInfo]::new($path)
    if (-not $file.Exists -or $file.Length -gt 1MB -or ($file.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw 'Invalid text request.'
    }
    [IO.File]::ReadAllText($path, [Text.UTF8Encoding]::new($false, $true))
}

function New-ZapretProtectedWorkerDirectory {
    param([string]$Path, [Security.Principal.SecurityIdentifier]$Reader, [switch]$Root)

    $admins = [Security.Principal.SecurityIdentifier]::new([Security.Principal.WellKnownSidType]::BuiltinAdministratorsSid, $null)
    $system = [Security.Principal.SecurityIdentifier]::new([Security.Principal.WellKnownSidType]::LocalSystemSid, $null)
    if (-not [IO.Directory]::Exists($Path)) {
        $acl = [Security.AccessControl.DirectorySecurity]::new()
        $acl.SetOwner($admins)
        $acl.SetAccessRuleProtection($true, $false)
        $inherit = [Security.AccessControl.InheritanceFlags]'ContainerInherit,ObjectInherit'
        foreach ($owner in @($admins, $system)) {
            $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
                $owner, [Security.AccessControl.FileSystemRights]::FullControl, $inherit,
                [Security.AccessControl.PropagationFlags]::None, [Security.AccessControl.AccessControlType]::Allow))
        }
        $readInheritance = if ($Root) { [Security.AccessControl.InheritanceFlags]::None } else { $inherit }
        $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
            $Reader, [Security.AccessControl.FileSystemRights]::ReadAndExecute, $readInheritance,
            [Security.AccessControl.PropagationFlags]::None, [Security.AccessControl.AccessControlType]::Allow))
        if ($PSVersionTable.PSEdition -eq 'Desktop') { [void][IO.Directory]::CreateDirectory($Path, $acl) }
        else { [void][IO.FileSystemAclExtensions]::CreateDirectory([IO.DirectoryInfo]::new($Path), $acl) }
    }
    if ([IO.File]::GetAttributes($Path) -band [IO.FileAttributes]::ReparsePoint) {
        throw 'The elevated worker directory must not use a filesystem redirection.'
    }
    $actual = Get-Acl -LiteralPath $Path
    if ($actual.GetOwner([Security.Principal.SecurityIdentifier]) -notin $admins, $system -or
        -not $actual.AreAccessRulesProtected) { throw 'The elevated worker directory has an unexpected owner or ACL.' }
    $write = [Security.AccessControl.FileSystemRights]'Write,Delete,DeleteSubdirectoriesAndFiles,ChangePermissions,TakeOwnership'
    foreach ($rule in $actual.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier])) {
        if ($rule.AccessControlType -ne [Security.AccessControl.AccessControlType]::Allow -or
            $rule.IdentityReference -in $admins, $system) { continue }
        if ($rule.IdentityReference -ne $Reader -or ($rule.FileSystemRights -band $write)) {
            throw 'The elevated worker directory allows unexpected access.'
        }
    }
}

function Remove-ExpiredZapretWorkerResults {
    param([string]$Root)

    $expiry = [datetime]::UtcNow.AddDays(-7)
    foreach ($old in [IO.DirectoryInfo]::new($Root).EnumerateDirectories()) {
        if ($old.Name -cnotmatch '\A[0-9a-f]{32}\z' -or $old.LastWriteTimeUtc -ge $expiry -or
            ($old.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
            [IO.File]::Exists((Join-Path $old.FullName 'hosts-backup.txt'))) { continue }
        try {
            foreach ($name in @('result.json', 'result.json.progress', 'result.json.tmp', 'result.json.prompt')) {
                [IO.File]::Delete((Join-Path $old.FullName $name))
            }
            [IO.Directory]::Delete($old.FullName)
        } catch [IO.IOException], [UnauthorizedAccessException] {}
    }
}

function Initialize-ZapretWorkerResultPath {
    param([string]$ResultPath, [string]$ReaderSid)

    $protected = Test-ZapretWorkerElevated
    if ($ResultPath) {
        $fullPath = [IO.Path]::GetFullPath($ResultPath)
        $runId = if ($protected) { Split-Path -Leaf (Split-Path -Parent $fullPath) }
            else { [IO.Path]::GetFileNameWithoutExtension($fullPath) }
    } else {
        $runId = [guid]::NewGuid().ToString('N')
    }
    $expected = Get-ZapretWorkerResultPath -RunId $runId -Protected:$protected
    if ($ResultPath -and $fullPath -ine $expected) { throw 'The result file must use the worker directory for this request.' }
    $directory = Split-Path -Parent $expected
    if (-not $protected) {
        [void][IO.Directory]::CreateDirectory($directory)
        return $expected
    }

    $root = Get-ZapretProtectedRunsDirectory
    if ([IO.File]::GetAttributes((Split-Path -Parent $root)) -band [IO.FileAttributes]::ReparsePoint) {
        throw 'Program Files must not use a filesystem redirection.'
    }
    if ($ReaderSid) { $reader = [Security.Principal.SecurityIdentifier]::new($ReaderSid) }
    else {
        $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
        try { $reader = $identity.User } finally { $identity.Dispose() }
    }
    if (-not $reader.IsAccountSid()) { throw 'The result reader must be a Windows account.' }
    $users = [Security.Principal.SecurityIdentifier]::new([Security.Principal.WellKnownSidType]::BuiltinUsersSid, $null)
    New-ZapretProtectedWorkerDirectory -Path $root -Reader $users -Root
    if ([IO.Directory]::Exists($directory) -or [IO.File]::Exists($directory)) { throw 'This worker request already exists.' }
    New-ZapretProtectedWorkerDirectory -Path $directory -Reader $reader
    Remove-ExpiredZapretWorkerResults $root
    $expected
}

Export-ModuleMember -Function Test-ZapretWorkerElevated, Get-ZapretWorkerResultPath, Initialize-ZapretWorkerResultPath,
    Get-ZapretTestCancellationPath, Read-ZapretWorkerRequestText, Enter-ZapretMachineAction
