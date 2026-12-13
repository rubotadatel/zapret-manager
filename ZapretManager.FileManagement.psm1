Set-StrictMode -Version 2.0
Import-Module (Join-Path $PSScriptRoot 'ZapretManager.Core.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'ZapretManager.Service.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'ZapretManager.Profiles.psm1') -ErrorAction Stop

$script:textLimit = 1MB
$script:utf8 = [Text.UTF8Encoding]::new($false, $true)
$script:protectedOwners = @(
    'S-1-5-18',
    'S-1-5-32-544',
    'S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464'
)

function Assert-ZapretFileName {
    param([string]$Name, [string]$Extension)

    if (-not $Name -or $Name.Length -gt 240 -or $Name -ne $Name.Trim() -or $Name.StartsWith('-') -or
        $Name.IndexOfAny([IO.Path]::GetInvalidFileNameChars()) -ge 0 -or
        $Name -notmatch '[^.]' -or
        -not $Name.EndsWith($Extension, [StringComparison]::OrdinalIgnoreCase) -or
        $Name -match '\A(?:CON(?:IN\$|OUT\$)?|PRN|AUX|NUL|COM[1-9¹²³]|LPT[1-9¹²³])\s*(?:\.|\z)') {
        throw 'Недопустимое имя файла.'
    }
}

function Assert-ProtectedZapretItem {
    param([IO.FileSystemInfo]$Item)

    if ($Item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Папка или файл содержит ссылку.' }
    $acl = Get-Acl -LiteralPath $Item.FullName -ErrorAction Stop
    $owner = $acl.GetOwner([Security.Principal.SecurityIdentifier])
    if ($null -eq $owner -or $owner.Value -notin $script:protectedOwners) {
        throw 'Папка или файл Zapret должны принадлежать администраторам или системе.'
    }
    $unsafe = [Security.AccessControl.FileSystemRights]'Write,Delete,DeleteSubdirectoriesAndFiles,ChangePermissions,TakeOwnership'
    foreach ($rule in $acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier])) {
        if ($rule.AccessControlType -eq [Security.AccessControl.AccessControlType]::Allow -and
            ($rule.PropagationFlags -band [Security.AccessControl.PropagationFlags]::InheritOnly) -eq 0 -and
            $rule.IdentityReference.Value -notin $script:protectedOwners -and ($rule.FileSystemRights -band $unsafe)) {
            throw 'Папка или файл допускают запись обычными пользователями.'
        }
    }
}

function Get-EditableZapretRoot {
    $path = (Get-ZapretState).InstallPath
    if (-not $path) { throw 'Zapret ещё не установлен.' }
    $root = Get-Item -LiteralPath $path -Force -ErrorAction Stop
    if ($root -isnot [IO.DirectoryInfo]) { throw 'Папка Zapret отсутствует.' }
    $exe = if ((Get-ZapretProfileEngine $root.FullName) -eq 'Zapret2') { 'bin\winws2.exe' } else { 'bin\winws.exe' }
    Assert-ZapretTrustedWinws -Path (Join-Path $root.FullName $exe)
    Assert-ProtectedZapretItem $root
    $root
}

function Get-EditableZapretLists {
    $root = Get-EditableZapretRoot
    $folder = Get-Item -LiteralPath (Join-Path $root.FullName 'lists') -Force -ErrorAction Stop
    if ($folder -isnot [IO.DirectoryInfo]) { throw 'Папка lists отсутствует.' }
    Assert-ProtectedZapretItem $folder
    $folder
}

function Get-ZapretListedFile {
    param([IO.DirectoryInfo]$Folder, [string]$Name)

    Assert-ZapretFileName $Name '.txt'
    $item = Get-Item -LiteralPath (Join-Path $Folder.FullName $Name) -Force -ErrorAction Stop
    if ($item -isnot [IO.FileInfo]) { throw 'Выберите текстовый файл из папки lists.' }
    Assert-ProtectedZapretItem $item
    $item
}

function Read-ZapretEditableText {
    param([IO.FileInfo]$Item)

    if ($Item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Выберите обычный файл.' }
    $stream = [IO.File]::Open($Item.FullName, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
    try {
        if ($stream.Length -gt $script:textLimit) { throw 'Размер текстового файла превышает 1 МБ.' }
        $bytes = [byte[]]::new([int]$stream.Length)
        $offset = 0
        while ($offset -lt $bytes.Length) {
            $count = $stream.Read($bytes, $offset, $bytes.Length - $offset)
            if ($count -eq 0) { throw 'Не удалось прочитать весь файл.' }
            $offset += $count
        }
    } finally { $stream.Dispose() }

    $encoding = $script:utf8
    $prefix = 0
    if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) {
        $encoding = [Text.UTF8Encoding]::new($true, $true)
        $prefix = 3
    } elseif ($bytes.Length -ge 2 -and $bytes[0] -eq 0xFF -and $bytes[1] -eq 0xFE) {
        $encoding = [Text.UnicodeEncoding]::new($false, $true, $true)
        $prefix = 2
    } elseif ($bytes.Length -ge 2 -and $bytes[0] -eq 0xFE -and $bytes[1] -eq 0xFF) {
        $encoding = [Text.UnicodeEncoding]::new($true, $true, $true)
        $prefix = 2
    }
    try { $text = $encoding.GetString($bytes, $prefix, $bytes.Length - $prefix) }
    catch [Text.DecoderFallbackException] {
        if ($prefix) { throw 'Файл содержит некорректный текст.' }
        $encoding = [Text.Encoding]::GetEncoding(1251, [Text.EncoderFallback]::ExceptionFallback, [Text.DecoderFallback]::ExceptionFallback)
        $text = $encoding.GetString($bytes)
    }
    Assert-ZapretEditableText $text
    $sha = [Security.Cryptography.SHA256]::Create()
    try { $digest = [BitConverter]::ToString($sha.ComputeHash($bytes)).Replace('-', '').ToLowerInvariant() }
    finally { $sha.Dispose() }
    $endOfLine = [regex]::Match($text, '\r\n|\n|\r')
    [pscustomobject]@{
        Name = $Item.Name
        Text = $text
        Sha256 = $digest
        Encoding = $encoding
        EndOfLine = if ($endOfLine.Success) { $endOfLine.Value } else { [Environment]::NewLine }
    }
}

function Assert-ZapretEditableText {
    param([AllowEmptyString()][string]$Text)

    if ($Text -match '[\x00-\x08\x0B\x0C\x0E-\x1F]' -or $script:utf8.GetByteCount($Text) -gt $script:textLimit) {
        throw 'Ожидается текстовый файл размером до 1 МБ.'
    }
}

function Write-ZapretNewBytes {
    param([string]$Path, [byte[]]$Bytes)

    $stream = [IO.File]::Open($Path, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
    try {
        $stream.Write($Bytes, 0, $Bytes.Length)
        $stream.Flush($true)
    } finally { $stream.Dispose() }
}

function Save-ZapretListText {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Text,
        [Parameter(Mandatory)][ValidatePattern('\A[0-9a-fA-F]{64}\z')][string]$ExpectedHash
    )

    Assert-ZapretEditableText $Text
    $folder = Get-EditableZapretLists
    $file = Get-ZapretListedFile $folder $Name
    $previous = Read-ZapretEditableText $file
    if ($previous.Sha256 -ine $ExpectedHash) { throw 'Файл изменился после открытия. Откройте его снова и повторите правку.' }
    $normalized = [regex]::Replace($Text, '\r\n|\n|\r', $previous.EndOfLine)
    if ($normalized -ceq $previous.Text) { return }
    [byte[]]$bytes = $previous.Encoding.GetPreamble() + $previous.Encoding.GetBytes($normalized)
    if ($bytes.Length -gt $script:textLimit) { throw 'Размер текстового файла превышает 1 МБ.' }
    $temporary = Join-Path $folder.FullName ('.zapret-list-' + [guid]::NewGuid().ToString('N') + '.tmp')
    try {
        Write-ZapretNewBytes $temporary $bytes
        $current = Read-ZapretEditableText (Get-ZapretListedFile $folder $Name)
        if ($current.Sha256 -ine $ExpectedHash) { throw 'Файл изменился после открытия. Откройте его снова и повторите правку.' }
        [IO.File]::Replace($temporary, $file.FullName, [NullString]::Value)
    } finally {
        if ([IO.File]::Exists($temporary)) { [IO.File]::Delete($temporary) }
    }
}

function Import-ZapretStrategyText {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$Text
    )

    Assert-ZapretFileName $Name '.bat'
    Assert-ZapretEditableText $Text
    $root = Get-EditableZapretRoot
    $data = ConvertTo-ZapretImportedProfile -InstallPath $root.FullName -Profile $Name -Text $Text
    $target = Join-Path $root.FullName $Name
    if (Test-Path -LiteralPath $target) { throw 'Стратегия с таким именем уже есть. Переименуйте файл перед импортом.' }
    $temporary = Join-Path $root.FullName ('.zapret-strategy-' + [guid]::NewGuid().ToString('N') + '.tmp')
    try {
        Write-ZapretNewBytes $temporary ($script:utf8.GetBytes($data))
        [IO.File]::Move($temporary, $target)
    } finally {
        if ([IO.File]::Exists($temporary)) { [IO.File]::Delete($temporary) }
    }
}

function Get-ZapretStrategyImport {
    [CmdletBinding()]
    param([Parameter(Mandatory)][object]$Owner)

    $root = Get-EditableZapretRoot
    $dialog = [Microsoft.Win32.OpenFileDialog]::new()
    $engine = Get-ZapretProfileEngine $root.FullName
    $extensions = if ($engine -eq 'Zapret2') { @('.bat', '.cmd', '.txt', '.conf') } else { @('.bat', '.cmd') }
    $pattern = ($extensions | ForEach-Object { "*$_" }) -join ';'
    $dialog.Title = if ($engine -eq 'Zapret2') { 'Загрузить стратегию zapret2' } else { 'Загрузить стратегию zapret' }
    $dialog.Filter = "Стратегии ($pattern)|$pattern"
    $dialog.CheckFileExists = $true
    if ($dialog.ShowDialog($Owner) -ne $true) { return }
    $file = Get-Item -LiteralPath $dialog.FileName -Force -ErrorAction Stop
    if ($file -isnot [IO.FileInfo]) { throw 'Выберите файл стратегии Zapret.' }
    if ($file.Extension -notin $extensions) { throw 'Формат файла не подходит для выбранного движка.' }
    Assert-ZapretFileName $file.Name $file.Extension
    $name = [IO.Path]::ChangeExtension($file.Name, '.bat')
    Assert-ZapretFileName $name '.bat'
    if (Test-Path -LiteralPath (Join-Path $root.FullName $name)) {
        throw 'Стратегия с таким именем уже есть. Переименуйте файл перед импортом.'
    }
    $snapshot = Read-ZapretEditableText $file
    $data = ConvertTo-ZapretImportedProfile -InstallPath $root.FullName -Profile $name -Text $snapshot.Text -OptionFile:($file.Extension -in '.txt', '.conf')
    [pscustomobject]@{ Name = $name; Text = $data }
}

function Show-ZapretListsEditor {
    [CmdletBinding()]
    param([Parameter(Mandatory)][object]$Owner)

    $folder = Get-EditableZapretLists
    $names = @(Get-ChildItem -LiteralPath $folder.FullName -File -Filter '*.txt' |
        Where-Object { $_.Length -le $script:textLimit -and -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) } |
        Sort-Object Name | Select-Object -ExpandProperty Name)
    if ($names.Count -eq 0) { throw 'В папке lists нет подходящих файлов .txt.' }
    $dialog = [Windows.Markup.XamlReader]::Parse(@'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
    xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
    Title="Редактор lists" Width="760" Height="560" MinWidth="490" MinHeight="360"
    WindowStartupLocation="CenterOwner" ShowInTaskbar="False" FontFamily="Segoe UI" FontSize="13"
    Background="#F4F7FC">
    <Grid Margin="18">
        <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="*"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
        </Grid.RowDefinitions>
        <ComboBox x:Name="ListPicker" Padding="8,5" Margin="0,0,0,12" AutomationProperties.Name="Файл из папки lists"/>
        <TextBox x:Name="ListText" Grid.Row="1" Padding="10" FontFamily="Consolas" AcceptsReturn="True" AcceptsTab="True"
                 VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Auto" SpellCheck.IsEnabled="False"
                 AutomationProperties.Name="Содержимое файла"/>
        <TextBlock x:Name="ListStatus" Grid.Row="2" Margin="0,8,0,0" Foreground="#A32626" TextWrapping="Wrap" Visibility="Collapsed"/>
        <StackPanel Grid.Row="3" Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,14,0,0">
            <Button Content="Отмена" Width="94" Height="34" Margin="0,0,8,0" IsCancel="True"/>
            <Button x:Name="ListSave" Content="Сохранить" Width="112" Height="34" Background="#1958BE" Foreground="White"/>
        </StackPanel>
    </Grid>
</Window>
'@)
    $dialog.Owner = $Owner
    if (Get-Command Set-ManagerDialogTheme -ErrorAction SilentlyContinue) { Set-ManagerDialogTheme $dialog }
    $picker = $dialog.FindName('ListPicker')
    $editor = $dialog.FindName('ListText')
    $status = $dialog.FindName('ListStatus')
    $save = $dialog.FindName('ListSave')
    $state = @{ Snapshot = $null; InitialText = ''; Result = $null; RestoringSelection = $false }
    $save.IsEnabled = $false

    $picker.Add_SelectionChanged({
        if ($state.RestoringSelection -or $null -eq $picker.SelectedItem) { return }
        if ($null -ne $state.Snapshot -and $editor.Text -cne $state.InitialText) {
            $choice = [Windows.MessageBox]::Show($dialog, 'Отбросить несохранённые изменения и открыть другой файл?',
                'Редактор lists', [Windows.MessageBoxButton]::YesNo, [Windows.MessageBoxImage]::Question, [Windows.MessageBoxResult]::No)
            if ($choice -ne [Windows.MessageBoxResult]::Yes) {
                $state.RestoringSelection = $true
                try { $picker.SelectedItem = $state.Snapshot.Name } finally { $state.RestoringSelection = $false }
                return
            }
        }
        try {
            $state.Snapshot = Read-ZapretEditableText (Get-ZapretListedFile $folder ([string]$picker.SelectedItem))
            $editor.Text = $state.Snapshot.Text
            $state.InitialText = $editor.Text
            $editor.IsEnabled = $true
            $status.Visibility = 'Collapsed'
        } catch {
            $state.Snapshot = $null
            $editor.Text = ''
            $editor.IsEnabled = $false
            $status.Text = $_.Exception.GetBaseException().Message
            $status.Visibility = 'Visible'
        }
        $save.IsEnabled = $false
    })
    $editor.Add_TextChanged({
        $save.IsEnabled = $null -ne $state.Snapshot -and $editor.Text -cne $state.InitialText
    })
    $save.Add_Click({
        if ($null -eq $state.Snapshot) { return }
        try { Assert-ZapretEditableText $editor.Text } catch {
            $status.Text = $_.Exception.GetBaseException().Message
            $status.Visibility = 'Visible'
            return
        }
        $state.Result = [pscustomobject]@{
            Name = $state.Snapshot.Name
            Text = $editor.Text
            Sha256 = $state.Snapshot.Sha256
        }
        $dialog.DialogResult = $true
    })
    $picker.ItemsSource = $names
    $picker.SelectedIndex = 0
    if ($dialog.ShowDialog() -eq $true) { $state.Result }
}

Export-ModuleMember -Function Show-ZapretListsEditor, Get-ZapretStrategyImport, Save-ZapretListText, Import-ZapretStrategyText,
    Get-EditableZapretRoot, Assert-ProtectedZapretItem
