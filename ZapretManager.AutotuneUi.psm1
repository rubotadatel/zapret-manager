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

function Show-ZmAutotuneOutcome {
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
    $form.FindName('SummaryText').Text = (@($Summary.Message,$Summary.Error) | Where-Object { $_ }) -join ' '
    $labels = @{ Pass = 'Прошёл'; Fail = 'Сбой'; Unknown = 'Не проверен' }
    $items = [Collections.Generic.List[object]]::new()
    foreach ($section in 'Baseline','Candidates','Final') {
        $field = $Summary.PSObject.Properties[$section]
        if (-not $field) { continue }
        foreach ($candidate in @($field.Value)) {
            if (-not $candidate) { continue }
            $row = @{ Profile = ''; Video = 'Не проверен'; Voice = 'Не проверен'; Detail = '' }
            $name = $candidate.PSObject.Properties['Profile']
            if ($name) { $row.Profile = [string]$name.Value }
            if ($section -eq 'Baseline') { $row.Profile = 'Без профиля' }
            elseif ($section -eq 'Final') { $row.Profile = 'Итог · ' + $row.Profile }
            $details = foreach ($kind in 'Video','Voice') {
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
            $video = $voice = ''
            if ($trial -and $trial.Value) {
                $video = $labels[[string]$trial.Value.Video.Status]
                $voice = $labels[[string]$trial.Value.Voice.Status]
            }
            $items.Add([pscustomobject]@{ Profile = $label; Video = $video; Voice = $voice
                Detail = (@($pair.Profile,$pair.Detail) | Where-Object { $_ }) -join ' · ' })
        }
    }
    $form.FindName('Results').ItemsSource = $items
    [void]$form.ShowDialog()
}

Export-ModuleMember -Function Update-ZmAutotunePrompt, Show-ZmAutotuneOutcome
