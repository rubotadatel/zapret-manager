[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidatePattern('^[0-9a-f]{32}$')][string]$RunId,
    [Parameter(Mandatory)][ValidatePattern('^[0-9a-f]{32}$')][string]$CheckId
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'ZapretManager.WorkerFiles.psm1')
Import-Module (Join-Path $PSScriptRoot 'ZapretManager.AutotuneBridge.psm1')
if (Test-ZapretWorkerElevated) { throw 'Проверку видео и голоса нужно запускать с обычными правами.' }
$result = Get-ZapretWorkerResultPath -RunId $RunId -Protected
$cancel = Get-ZapretTestCancellationPath $result
$prompt = Read-ZmCheckMessage "$result.prompt"
if (-not $prompt -or $prompt.Id -cne $CheckId) { return }
$isCancelled = {
    try {
        Assert-ZmAutotuneActive $cancel
        $active = Read-ZmCheckMessage "$result.prompt"
        return (-not $active -or $active.Id -cne $CheckId)
    } catch { return $true }
}

function Read-DiscordVoiceConfirmation {
    param([string]$Name)
    Add-Type -AssemblyName PresentationFramework
    $form = [Windows.Markup.XamlReader]::Parse(@'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
    xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
    Title="Автоподбор · Голос Discord" Width="470" SizeToContent="Height"
    ResizeMode="NoResize" WindowStartupLocation="CenterScreen" FontFamily="Segoe UI" FontSize="14">
  <StackPanel Margin="22">
    <TextBlock Name="ProfileLabel" FontSize="18" FontWeight="SemiBold" TextWrapping="Wrap"/>
    <TextBlock Margin="0,8,0,16" TextWrapping="Wrap"
      Text="Заново подключитесь к голосовому каналу Discord и обменяйтесь фразами с собеседником."/>
    <TextBlock Text="Вы слышали собеседника?"/>
    <StackPanel Orientation="Horizontal" Margin="0,5,0,13">
      <RadioButton Name="InYes" GroupName="Incoming" Content="Да" Margin="0,0,18,0"/>
      <RadioButton Name="InNo" GroupName="Incoming" Content="Нет"/>
    </StackPanel>
    <TextBlock Text="Собеседник подтвердил, что слышал вас?"/>
    <StackPanel Orientation="Horizontal" Margin="0,5,0,18">
      <RadioButton Name="OutYes" GroupName="Outgoing" Content="Да" Margin="0,0,18,0"/>
      <RadioButton Name="OutNo" GroupName="Outgoing" Content="Нет"/>
    </StackPanel>
    <StackPanel Orientation="Horizontal" HorizontalAlignment="Right">
      <Button Name="Skip" Content="Пропустить" Padding="12,5" Margin="0,0,8,0" IsCancel="True"/>
      <Button Name="Submit" Content="Сохранить ответ" Padding="12,5" IsDefault="True" IsEnabled="False"/>
    </StackPanel>
  </StackPanel>
</Window>
'@)
    $form.FindName('ProfileLabel').Text = $Name
    $submit = $form.FindName('Submit')
    $inYes = $form.FindName('InYes')
    $inNo = $form.FindName('InNo')
    $outYes = $form.FindName('OutYes')
    $outNo = $form.FindName('OutNo')
    foreach ($radio in $inYes,$inNo,$outYes,$outNo) {
        $radio.Add_Checked({ $submit.IsEnabled = ($inYes.IsChecked -or $inNo.IsChecked) -and ($outYes.IsChecked -or $outNo.IsChecked) })
    }
    $submit.Add_Click({ $form.DialogResult = $true })
    $timer = [Windows.Threading.DispatcherTimer]::new()
    $timer.Interval = [timespan]::FromMilliseconds(400)
    $timer.Add_Tick({ if (& $isCancelled) { $form.Close() } })
    $timer.Start()
    try { $confirmed = $form.ShowDialog() } finally { $timer.Stop() }
    if (-not $confirmed) {
        return [pscustomobject]@{ Status = 'Unknown'; Detail = 'Проверка голоса пропущена.'; HeardPeer = 'Unknown'; PeerHeard = 'Unknown' }
    }
    $incoming = if ($inYes.IsChecked) { 'Pass' } else { 'Fail' }
    $outgoing = if ($outYes.IsChecked) { 'Pass' } else { 'Fail' }
    $status = if ($incoming -eq 'Pass' -and $outgoing -eq 'Pass') { 'Pass' } else { 'Fail' }
    $detail = if ($status -eq 'Pass') { 'Звук подтверждён в обе стороны.' }
        elseif ($incoming -eq 'Fail' -and $outgoing -eq 'Fail') { 'Ни один участник не слышал другого.' }
        elseif ($incoming -eq 'Fail') { 'Вы не слышали собеседника.' } else { 'Собеседник не слышал вас.' }
    [pscustomobject]@{ Status = $status; Detail = $detail; HeardPeer = $incoming; PeerHeard = $outgoing }
}

try {
    $answer = switch ($prompt.Kind) {
        'Voice' { Read-DiscordVoiceConfirmation ([string]$prompt.Profile) }
        'Video' {
            Import-Module (Join-Path $PSScriptRoot 'ZapretManager.YouTube.psm1')
            Invoke-ZmYouTubePlaybackTest -IsCancelled $isCancelled
        }
        default { throw 'Неизвестный тип проверки.' }
    }
} catch {
    $answer = [pscustomobject]@{ Status = 'Unknown'; Detail = $_.Exception.GetBaseException().Message
        HeardPeer = 'Unknown'; PeerHeard = 'Unknown' }
}
if (-not (& $isCancelled)) {
    $answer | Add-Member -NotePropertyName Id -NotePropertyValue $CheckId
    Write-ZmCheckMessage "$cancel.reply" $answer
}
