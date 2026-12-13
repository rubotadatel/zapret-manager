Set-StrictMode -Version 2.0
Import-Module (Join-Path $PSScriptRoot 'ZapretManager.AutotuneBridge.psm1')

function Update-ZmAutotunePrompt {
    param($Operation, [string]$PowerShellPath)

    $cancel = $Operation.CancelPath
    if ([datetime]::UtcNow -ge $Operation.NextPulse) {
        [IO.File]::SetLastWriteTimeUtc("$cancel.alive", [datetime]::UtcNow)
        $Operation.NextPulse = [datetime]::UtcNow.AddSeconds(3)
    }
    if ([IO.File]::Exists($cancel)) { return }
    $message = Read-ZmCheckMessage "$($Operation.Result).prompt"
    if ($Operation.CheckProcess) {
        if (-not $Operation.CheckProcess.HasExited) { return }
        $Operation.CheckProcess.Dispose()
        $Operation.CheckProcess = $null
        if ($message -and $message.Id -ceq $Operation.CheckId) {
            $reply = Read-ZmCheckMessage "$cancel.reply"
            if (-not $reply -or $reply.Id -cne $Operation.CheckId) {
                Write-ZmCheckMessage "$cancel.reply" @{ Id = $Operation.CheckId; Status = 'Unknown'
                    Detail = 'Окно проверки закрылось без результата.'; HeardPeer = 'Unknown'; PeerHeard = 'Unknown' }
            }
        }
    }
    if (-not $message -or $message.Id -ceq $Operation.CheckId) { return }
    if ($message.Id -cnotmatch '\A[0-9a-f]{32}\z' -or $message.Kind -cnotin 'Voice','Video') { throw 'Некорректный запрос проверки.' }
    $Operation.CheckId = $message.Id
    $scriptFile = Join-Path $PSScriptRoot 'Invoke-ZapretAutotuneCheck.ps1'
    $argsText = "-NoLogo -NoProfile -NonInteractive -STA -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$scriptFile`" -RunId $($Operation.RunId) -CheckId $($message.Id)"
    $options = [Diagnostics.ProcessStartInfo]::new($PowerShellPath, $argsText)
    $options.UseShellExecute = $false
    $options.CreateNoWindow = $true
    $Operation.CheckProcess = [Diagnostics.Process]::Start($options)
}

$script:selectedAutotuneTargets = @('Video','Voice')

function New-ZmAutotuneTargetDialog {
    param($Owner)
    $form = [Windows.Markup.XamlReader]::Parse(@'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
    Title="Автоподбор и генерация" Width="480" SizeToContent="Height" ResizeMode="NoResize"
    FontFamily="Segoe UI" FontSize="13" WindowStartupLocation="CenterOwner">
  <StackPanel Margin="22,20">
    <TextBlock Text="Что должно работать?" FontSize="19" FontWeight="SemiBold" Margin="0,0,0,14"/>
    <StackPanel Name="Targets">
      <CheckBox Tag="Video" Content="Видео YouTube" Margin="0,0,0,4"/>
      <TextBlock Text="Откроется ролик в Edge или Chrome. Оставьте его видимым." TextWrapping="Wrap" Margin="19,0,0,12"/>
      <CheckBox Tag="Discord" Content="Discord · чат и подключение" Margin="0,0,0,12"/>
      <CheckBox Tag="Images" Content="Изображения Discord" Margin="0,0,0,12"/>
      <CheckBox Tag="Voice" Content="Голос Discord" Margin="0,0,0,4"/>
      <TextBlock Text="Понадобится собеседник. Подтвердите в окне проверки, слышите ли вы друг друга." TextWrapping="Wrap" Margin="19,0,0,16"/>
    </StackPanel>
    <TextBlock Text="Менеджер сравнит подключение со стратегиями и без них. Он включит профиль, который пройдёт все выбранные проверки дважды. При отмене вернётся прежнее состояние." TextWrapping="Wrap"/>
    <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,20,0,0">
      <Button Name="Cancel" Content="Отмена" IsCancel="True" Padding="14,7" Margin="0,0,8,0"/>
      <Button Name="Start" Content="Начать подбор" IsDefault="True" Padding="14,7"/>
    </StackPanel>
  </StackPanel>
</Window>
'@)
    $form.Owner = $Owner
    foreach ($name in 'Start','Cancel') {
        $key = if ($name -eq 'Start') { 'PrimaryButton' } else { 'ActionButton' }
        $form.FindName($name).Style = $Owner.TryFindResource($key)
    }
    if (Get-Command Set-ManagerDialogTheme -ErrorAction SilentlyContinue) { Set-ManagerDialogTheme $form }
    $boxes = @($form.FindName('Targets').Children | Where-Object { $_ -is [Windows.Controls.CheckBox] })
    $button = $form.FindName('Start')
    $changed = { $button.IsEnabled = $true -in $boxes.IsChecked }.GetNewClosure()
    foreach ($box in $boxes) {
        $box.IsChecked = $box.Tag -in $script:selectedAutotuneTargets
        $box.Add_Checked($changed)
        $box.Add_Unchecked($changed)
    }
    & $changed
    $button.Add_Click({ param($sender) [Windows.Window]::GetWindow($sender).DialogResult = $true })
    $form
}

function Show-ZmAutotuneTargets {
    param($Owner)
    $form = New-ZmAutotuneTargetDialog $Owner
    if ($form.ShowDialog() -ne $true) { return }
    $script:selectedAutotuneTargets = @($form.FindName('Targets').Children |
        Where-Object { $_ -is [Windows.Controls.CheckBox] -and $_.IsChecked } | ForEach-Object Tag)
    $script:selectedAutotuneTargets -join ','
}

function New-ZmAutotuneOutcomeDialog {
    param($Owner, $Summary)

    $form = [Windows.Markup.XamlReader]::Parse(@'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
    Title="Итоги автоподбора" Width="740" Height="465" MinWidth="510" MinHeight="280"
    FontFamily="Segoe UI" FontSize="13" WindowStartupLocation="CenterOwner">
  <DockPanel Margin="16">
    <TextBlock Name="SummaryText" DockPanel.Dock="Top" Margin="0,0,0,12" TextWrapping="Wrap" FontWeight="SemiBold"/>
    <Button Name="CloseButton" DockPanel.Dock="Bottom" Margin="0,10,0,0" Padding="12,4" HorizontalAlignment="Right" Content="Закрыть" IsCancel="True"/>
    <DataGrid Name="Results" IsReadOnly="True" CanUserAddRows="False" AutoGenerateColumns="False" HeadersVisibility="Column">
      <DataGrid.Columns>
        <DataGridTextColumn Header="Профиль" Binding="{Binding Profile}" Width="2*"/>
        <DataGridTextColumn Header="Видео YouTube" Binding="{Binding Video}" Width="*"/>
        <DataGridTextColumn Header="Discord" Binding="{Binding Discord}" Width="*"/>
        <DataGridTextColumn Header="Изображения" Binding="{Binding Images}" Width="*"/>
        <DataGridTextColumn Header="Голос Discord" Binding="{Binding Voice}" Width="*"/>
      </DataGrid.Columns>
      <DataGrid.RowDetailsTemplate>
        <DataTemplate><TextBlock Margin="7" Text="{Binding Detail}" TextWrapping="Wrap"/></DataTemplate>
      </DataGrid.RowDetailsTemplate>
    </DataGrid>
  </DockPanel>
</Window>
'@)
    $form.Owner = $Owner
    if (Get-Command Set-ManagerDialogTheme -ErrorAction SilentlyContinue) { Set-ManagerDialogTheme $form }
    $goals = @('Video','Voice')
    if ($Summary.PSObject.Properties['Targets']) { $goals = @($Summary.Targets) }
    foreach ($column in $form.FindName('Results').Columns) {
        $property = $column.Binding.Path.Path
        if ($property -ne 'Profile' -and $property -notin $goals) { $column.Visibility = 'Collapsed' }
    }
    $form.FindName('SummaryText').Text = (@($Summary.Message,$Summary.Error) | Where-Object { $_ }) -join ' '
    $labels = @{ Pass = 'Прошёл'; Fail = 'Сбой'; Unknown = 'Не проверен' }
    $items = [Collections.Generic.List[object]]::new()
    foreach ($section in 'Baseline','Candidates','Final') {
        $field = $Summary.PSObject.Properties[$section]
        if (-not $field) { continue }
        foreach ($candidate in @($field.Value)) {
            if (-not $candidate) { continue }
            $row = @{ Profile = ''; Detail = '' }
            $name = $candidate.PSObject.Properties['Profile']
            if ($name) { $row.Profile = [string]$name.Value }
            if ($section -eq 'Baseline') { $row.Profile = 'Без профиля' }
            elseif ($section -eq 'Final') { $row.Profile = 'Итог · ' + $row.Profile }
            $details = foreach ($kind in $goals) {
                $row[$kind] = 'Не проверен'
                $probe = $candidate.PSObject.Properties[$kind]
                if (-not $probe -or -not $probe.Value) { continue }
                $detail = $probe.Value.PSObject.Properties['Detail']
                $status = $probe.Value.PSObject.Properties['Status']
                if ($status -and $labels.ContainsKey([string]$status.Value)) { $row[$kind] = $labels[[string]$status.Value] }
                if ($detail -and $detail.Value) { $detail.Value }
                if ($kind -eq 'Video') {
                    $startup = $probe.Value.PSObject.Properties['StartupMs']
                    $buffering = $probe.Value.PSObject.Properties['BufferingMs']
                    if ($startup -and $null -ne $startup.Value -and $buffering -and $null -ne $buffering.Value) {
                        'Старт за {0:N1} с, буферизация {1:N1} с.' -f ($startup.Value / 1000), ($buffering.Value / 1000)
                    }
                }
            }
            $candidateDetail = $candidate.PSObject.Properties['Detail']
            $row.Detail = (@($details) + @(if ($candidateDetail) { $candidateDetail.Value }) | Where-Object { $_ } | Select-Object -Unique) -join ' '
            $items.Add([pscustomobject]$row)
        }
    }
    $compositions = $Summary.PSObject.Properties['Compositions']
    if ($compositions) {
        foreach ($pair in @($compositions.Value)) {
            if (-not $pair) { continue }
            $label = 'Сборка · ' + $pair.VideoProfile + ' + ' + $pair.VoiceProfile
            $trial = $pair.PSObject.Properties['Trial']
            $row = @{ Profile = $label; Detail = (@($pair.Profile,$pair.Detail) | Where-Object { $_ }) -join ' · ' }
            foreach ($kind in $goals) {
                $row[$kind] = if ($trial -and $trial.Value) { $labels[[string]$trial.Value.$kind.Status] } else { '' }
            }
            $items.Add([pscustomobject]$row)
        }
    }
    $form.FindName('Results').ItemsSource = $items
    $form
}

function Show-ZmAutotuneOutcome {
    param($Owner, $Summary)
    $form = New-ZmAutotuneOutcomeDialog $Owner $Summary
    [void]$form.ShowDialog()
}

Export-ModuleMember -Function Update-ZmAutotunePrompt, Show-ZmAutotuneOutcome, Show-ZmAutotuneTargets
