<#
.SYNOPSIS
    Intune Packager - a lightweight GUI for turning .exe / .msi installers into .intunewin
    packages and showing the exact Intune Win32 app settings to use.

.DESCRIPTION
    Drag and drop an .exe or .msi. The tool works out the installer type, silent install and
    uninstall commands (including from the winget repository), detection rules, requirements and
    the app icon, then wraps Microsoft's IntuneWinAppUtil.exe to build the .intunewin. Your edits
    are kept per app as profiles so the next version is quicker to package.

    All logic lives in src\Core.ps1; this file is the window.

    Run with: powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -File .\IntunePackager.ps1
#>

#region Bootstrap ----------------------------------------------------------------------------
if ([Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA' -and $PSCommandPath) {
    Start-Process powershell.exe -ArgumentList "-NoProfile -ExecutionPolicy Bypass -STA -File `"$PSCommandPath`""
    return
}

Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Windows.Forms

$ErrorActionPreference = 'Stop'
# Script: folder of the .ps1. Compiled .exe (ps2exe): folder of the .exe.
$script:AppRoot = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent ([Diagnostics.Process]::GetCurrentProcess().MainModule.FileName) }

#region CORE-INCLUDE (replaced by an embedded copy in the .exe build)
$script:CoreCode = [IO.File]::ReadAllText((Join-Path $AppRoot 'src\Core.ps1'))
#endregion CORE-INCLUDE
. ([scriptblock]::Create($script:CoreCode))

# App icon (window title bar, taskbar, Alt+Tab)
#region ICON-INCLUDE (replaced by an embedded copy in the .exe build)
$script:IconBytes = $null
$p = Join-Path $AppRoot 'assets\goose.ico'
if (Test-Path -LiteralPath $p) { $script:IconBytes = [IO.File]::ReadAllBytes($p) }
#endregion ICON-INCLUDE
$script:AppIcon = $null
if ($script:IconBytes) {
    try { $script:AppIcon = [Windows.Media.Imaging.BitmapFrame]::Create((New-Object IO.MemoryStream (, $script:IconBytes))) } catch { }
}
# Own taskbar group and icon, instead of being grouped under PowerShell
try {
    Add-Type -Namespace IntuneGoose -Name Shell -MemberDefinition '[DllImport("shell32.dll")] public static extern int SetCurrentProcessExplicitAppUserModelID([MarshalAs(UnmanagedType.LPWStr)] string id);'
    [void][IntuneGoose.Shell]::SetCurrentProcessExplicitAppUserModelID('IntuneGoose.App')
} catch { }

$script:SettingsPath = Join-Path $AppRoot 'settings.json'
$script:BundledTool  = Join-Path $AppRoot 'bin\IntuneWinAppUtil.exe'
$script:ToolUrl      = 'https://raw.githubusercontent.com/microsoft/Microsoft-Win32-Content-Prep-Tool/master/IntuneWinAppUtil.exe'
$script:Info         = $null      # analysis result of the current installer
$script:Registry     = $null      # matching entry in this PC's Uninstall registry
$script:Winget       = $null      # matching winget manifest data
$script:WingetKey    = $null      # Uninstall key predicted from the winget manifest
$script:IconPath     = $null      # PNG extracted from the installer
$script:Proc         = $null      # running IntuneWinAppUtil process
$script:Jobs         = New-Object Collections.ArrayList   # running background jobs (analysis, extraction)
$script:Busy         = $false
$script:LastOutput   = $null
#endregion

#region Settings -----------------------------------------------------------------------------
# The user's Downloads folder, following it if it has been moved (Known Folder ID FOLDERID_Downloads)
function Get-DownloadsFolder {
    try {
        $p = (Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\User Shell Folders' -ErrorAction Stop).'{374DE290-123F-4565-9164-39C4925E467B}'
        if ($p) { $p = [Environment]::ExpandEnvironmentVariables($p); if (Test-Path -LiteralPath $p) { return $p } }
    } catch { }
    Join-Path $env:USERPROFILE 'Downloads'
}

function Get-Settings {
    # Default output: Downloads\<App>_<Version>
    $s = [ordered]@{ ToolPath = ''; OutputRoot = (Get-DownloadsFolder); UseWinget = $true }
    if (Test-Path $SettingsPath) {
        try {
            $j = Get-Content $SettingsPath -Raw | ConvertFrom-Json
            foreach ($k in @($s.Keys)) { if ($null -ne $j.$k -and "$($j.$k)" -ne '') { $s[$k] = $j.$k } }
        } catch { }
    }
    $s
}
function Save-Settings { $script:Settings | ConvertTo-Json | Set-Content -Path $SettingsPath -Encoding UTF8 }
$script:Settings = Get-Settings
#endregion

#region Dialogs and prep tool ----------------------------------------------------------------
function Show-InstalledPicker([string]$Query) {
    [xml]$px = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Find installed app" Width="900" Height="480" WindowStartupLocation="CenterOwner" FontFamily="Segoe UI" FontSize="12">
  <DockPanel Margin="10">
    <DockPanel DockPanel.Dock="Top" Margin="0,0,0,8">
      <Button x:Name="BtnSearch" DockPanel.Dock="Right" Content="Search" Width="80" Margin="6,0,0,0" IsDefault="True"/>
      <TextBox x:Name="TxtQuery" Padding="4"/>
    </DockPanel>
    <StackPanel DockPanel.Dock="Bottom" Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,8,0,0">
      <Button x:Name="BtnUse" Content="Use selected" Width="110" Margin="0,0,6,0"/>
      <Button x:Name="BtnCancel" Content="Cancel" Width="80" IsCancel="True"/>
    </StackPanel>
    <ListView x:Name="LstApps">
      <ListView.View>
        <GridView>
          <GridViewColumn Header="Name" Width="260" DisplayMemberBinding="{Binding DisplayName}"/>
          <GridViewColumn Header="Version" Width="100" DisplayMemberBinding="{Binding DisplayVersion}"/>
          <GridViewColumn Header="Publisher" Width="150" DisplayMemberBinding="{Binding Publisher}"/>
          <GridViewColumn Header="Scope" Width="110" DisplayMemberBinding="{Binding Scope}"/>
          <GridViewColumn Header="Uninstall string" Width="400" DisplayMemberBinding="{Binding UninstallString}"/>
        </GridView>
      </ListView.View>
    </ListView>
  </DockPanel>
</Window>
"@
    # Handlers use $script: variables so they resolve no matter which scope runs them
    $script:PickWin   = [Windows.Markup.XamlReader]::Load((New-Object Xml.XmlNodeReader $px))
    $script:PickWin.Owner = $Window
    $script:PickQuery = $script:PickWin.FindName('TxtQuery')
    $script:PickList  = $script:PickWin.FindName('LstApps')
    $script:PickQuery.Text = $Query
    $doSearch = { $script:PickList.ItemsSource = @(Find-InstalledApps $script:PickQuery.Text | Sort-Object DisplayName) }
    $accept   = { if ($script:PickList.SelectedItem) { $script:PickWin.Tag = $script:PickList.SelectedItem; $script:PickWin.DialogResult = $true } }
    $script:PickWin.FindName('BtnSearch').Add_Click($doSearch)
    $script:PickWin.FindName('BtnUse').Add_Click($accept)
    $script:PickList.Add_MouseDoubleClick($accept)
    $script:PickWin.Add_ContentRendered($doSearch)
    if ($script:PickWin.ShowDialog()) { return $script:PickWin.Tag }
}

function Get-PrepTool {
    if ($Settings.ToolPath -and (Test-Path $Settings.ToolPath)) { return $Settings.ToolPath }
    if (Test-Path $BundledTool) { return $BundledTool }

    $r = [Windows.MessageBox]::Show($Window,
        "IntuneWinAppUtil.exe (Microsoft Win32 Content Prep Tool) was not found.`n`nDownload it now from Microsoft's official GitHub repo?`n$ToolUrl`n`nClick No to browse to a copy you already have.",
        'Prep tool needed', 'YesNoCancel', 'Question')
    if ($r -eq 'Yes') {
        try {
            Write-Log 'Downloading IntuneWinAppUtil.exe from Microsoft GitHub...'
            [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
            New-Item -ItemType Directory -Force (Split-Path $BundledTool) | Out-Null
            $tmp = "$BundledTool.download"
            Invoke-WebRequest -Uri $ToolUrl -OutFile $tmp -UseBasicParsing
            if (-not (Test-MicrosoftSigned $tmp)) { Remove-Item $tmp -Force; throw 'The downloaded file is not validly signed by Microsoft. It was deleted.' }
            Move-Item $tmp $BundledTool -Force
            Write-Log "Downloaded and verified (Microsoft signature): $BundledTool"
            return $BundledTool
        } catch { Write-Log "Download failed: $($_.Exception.Message)" 'ERROR'; return $null }
    }
    if ($r -eq 'No') { return (Select-PrepTool) }
    $null
}

function Select-PrepTool {
    $dlg = New-Object Microsoft.Win32.OpenFileDialog
    $dlg.Filter = 'IntuneWinAppUtil.exe|IntuneWinAppUtil.exe|Executables (*.exe)|*.exe'
    if ($dlg.ShowDialog($Window)) {
        $Settings.ToolPath = $dlg.FileName; Save-Settings; Update-ToolStatus
        return $dlg.FileName
    }
    $null
}
#endregion

#region UI -----------------------------------------------------------------------------------
[xml]$xaml = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Intune Goose" Width="1180" Height="880" MinWidth="900" MinHeight="640"
        WindowStartupLocation="CenterScreen" AllowDrop="True" FontFamily="Segoe UI" FontSize="12" Background="#F4F5F7">
  <Window.Resources>
    <Style TargetType="Button">
      <Setter Property="Padding" Value="10,4"/>
      <Setter Property="Margin" Value="0,0,6,0"/>
    </Style>
    <Style TargetType="GroupBox">
      <Setter Property="Padding" Value="8"/>
      <Setter Property="Margin" Value="0,0,0,8"/>
      <Setter Property="Background" Value="White"/>
      <Setter Property="BorderBrush" Value="#D6D9DE"/>
    </Style>
  </Window.Resources>
  <Grid Margin="12">
    <Grid.RowDefinitions>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="*"/>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="110"/>
      <RowDefinition Height="Auto"/>
    </Grid.RowDefinitions>

    <Border x:Name="DropZone" Grid.Row="0" Height="78" CornerRadius="6" BorderThickness="2" BorderBrush="#8AA4C8"
            Background="#EAF0F8" Margin="0,0,0,10" Cursor="Hand">
      <Grid>
        <StackPanel VerticalAlignment="Center" HorizontalAlignment="Center">
          <TextBlock x:Name="DropTitle" Text="Drop an .exe or .msi here" FontSize="17" FontWeight="SemiBold" Foreground="#2B4A73" HorizontalAlignment="Center"/>
          <TextBlock x:Name="DropSub" Text="or click to browse" Foreground="#5B6B80" HorizontalAlignment="Center" Margin="0,2,0,0"/>
        </StackPanel>
        <Border x:Name="ScoreBadge" HorizontalAlignment="Right" VerticalAlignment="Center" Margin="0,0,14,0"
                CornerRadius="6" BorderThickness="1" Padding="12,4" MinWidth="120" Visibility="Collapsed" Cursor="Help"
                ToolTipService.ShowDuration="60000">
          <StackPanel HorizontalAlignment="Center">
            <TextBlock x:Name="ScoreValue" FontSize="20" FontWeight="Bold" HorizontalAlignment="Center"/>
            <TextBlock x:Name="ScoreLabel" FontSize="11" HorizontalAlignment="Center"/>
          </StackPanel>
        </Border>
      </Grid>
    </Border>

    <Grid Grid.Row="1">
      <Grid.ColumnDefinitions>
        <ColumnDefinition Width="390"/>
        <ColumnDefinition Width="10"/>
        <ColumnDefinition Width="*"/>
      </Grid.ColumnDefinitions>

      <DockPanel Grid.Column="0">
        <GroupBox Header="Installer details" DockPanel.Dock="Top">
          <DockPanel>
            <Border DockPanel.Dock="Right" Width="64" Height="64" Margin="8,0,0,0" VerticalAlignment="Top"
                    BorderBrush="#E1E4E8" BorderThickness="1" CornerRadius="4" ToolTip="App icon (saved as icon.png when you package)">
              <Image x:Name="ImgIcon" Stretch="Uniform" Margin="4"/>
            </Border>
            <TextBox x:Name="TxtDetails" IsReadOnly="True" BorderThickness="0" FontFamily="Consolas" FontSize="11.5"
                     TextWrapping="Wrap" MinHeight="230" VerticalScrollBarVisibility="Auto" Text="No installer loaded."/>
          </DockPanel>
        </GroupBox>
        <GroupBox Header="Notes and warnings">
          <TextBox x:Name="TxtNotes" IsReadOnly="True" BorderThickness="0" TextWrapping="Wrap" VerticalScrollBarVisibility="Auto"/>
        </GroupBox>
      </DockPanel>

      <GroupBox Grid.Column="2" Header="Intune Win32 app settings (editable, click Copy to copy a field)">
        <ScrollViewer VerticalScrollBarVisibility="Auto">
          <StackPanel x:Name="PnlSettings"/>
        </ScrollViewer>
      </GroupBox>
    </Grid>

    <GroupBox Grid.Row="2" Header="Package">
      <StackPanel>
        <DockPanel Margin="0,0,0,6">
          <TextBlock Text="Output folder:" VerticalAlignment="Center" Width="90"/>
          <Button x:Name="BtnOutBrowse" DockPanel.Dock="Right" Content="Browse..." Margin="6,0,0,0"/>
          <TextBox x:Name="TxtOutput" Padding="3"/>
        </DockPanel>
        <WrapPanel>
          <CheckBox x:Name="ChkWholeFolder" Content="Package whole source folder (side files, .cab, .mst, configs)" Margin="0,0,16,6" VerticalAlignment="Center"/>
          <CheckBox x:Name="ChkLog" Content="Add install logging to commands" Margin="0,0,16,6" VerticalAlignment="Center"/>
          <CheckBox x:Name="ChkWinget" Content="Look up silent switches on winget" Margin="0,0,16,6" VerticalAlignment="Center"
                    ToolTip="Searches the winget community repository for this app and uses its curated silent switches."/>
        </WrapPanel>
        <WrapPanel>
          <Button x:Name="BtnFind" Content="Find installed app"/>
          <Button x:Name="BtnExtract" Content="Extract" IsEnabled="False"/>
          <Button x:Name="BtnDetect" Content="Detection script"/>
          <Button x:Name="BtnUpload" Content="Upload script" ToolTip="Writes Upload-App.ps1 for the IntuneWin32App PowerShell module"/>
          <Button x:Name="BtnProfile" Content="Save profile" ToolTip="Remember these settings for the next version of this app"/>
          <Button x:Name="BtnCopyAll" Content="Copy all settings"/>
          <Button x:Name="BtnPackage" Content="Create .intunewin" FontWeight="SemiBold" Background="#2B5797" Foreground="White" BorderBrush="#1E3F6E"/>
          <Button x:Name="BtnOpenOut" Content="Open output folder" IsEnabled="False"/>
        </WrapPanel>
      </StackPanel>
    </GroupBox>

    <TextBox x:Name="TxtLog" Grid.Row="3" IsReadOnly="True" FontFamily="Consolas" FontSize="11" VerticalScrollBarVisibility="Auto"
             TextWrapping="Wrap" Background="#1E1E1E" Foreground="#D4D4D4" BorderThickness="0" Padding="6"/>

    <DockPanel Grid.Row="4" Margin="0,6,0,0">
      <Button x:Name="BtnTool" DockPanel.Dock="Right" Content="Change prep tool..." Margin="6,0,0,0" Padding="8,2"/>
      <TextBlock x:Name="TxtToolStatus" VerticalAlignment="Center" Foreground="#5B6B80"/>
    </DockPanel>
  </Grid>
</Window>
"@

$script:Window = [Windows.Markup.XamlReader]::Load((New-Object Xml.XmlNodeReader $xaml))
if ($script:AppIcon) { $Window.Icon = $script:AppIcon }
$script:Ui = @{}
$xaml.SelectNodes('//*[@*[local-name()="Name"]]') | ForEach-Object {
    $n = $_.GetAttribute('Name', 'http://schemas.microsoft.com/winfx/2006/xaml')
    if ($n) { $Ui[$n] = $Window.FindName($n) }
}

function Write-Log([string]$Message, [string]$Level = 'INFO') {
    $Ui.TxtLog.AppendText("[$(Get-Date -Format 'HH:mm:ss')] $Level  $Message`r`n")
    $Ui.TxtLog.ScrollToEnd()
    # Repaint now so the message shows during blocking work
    $Window.Dispatcher.Invoke([Action]{}, [Windows.Threading.DispatcherPriority]::Background)
}

function Update-ToolStatus {
    $t = if ($Settings.ToolPath -and (Test-Path $Settings.ToolPath)) { $Settings.ToolPath } elseif (Test-Path $BundledTool) { $BundledTool } else { $null }
    $Ui.TxtToolStatus.Text = if ($t) { "Prep tool: $t" } else { 'Prep tool: not found yet. It will be downloaded from Microsoft GitHub when you first package.' }
}

# --- Settings rows (label + editable box + copy button) ---
$script:Fields = @{}
function Add-SettingRow([string]$Key, [string]$Label, [int]$Lines = 1, [switch]$Combo, [string[]]$Items) {
    $row = New-Object Windows.Controls.Grid
    $row.Margin = '0,0,0,6'
    foreach ($w in 150, '*', 60) {
        $cd = New-Object Windows.Controls.ColumnDefinition
        $cd.Width = if ($w -eq '*') { New-Object Windows.GridLength(1, 'Star') } else { New-Object Windows.GridLength($w) }
        $row.ColumnDefinitions.Add($cd)
    }
    $lbl = New-Object Windows.Controls.TextBlock
    $lbl.Text = $Label; $lbl.FontWeight = 'SemiBold'; $lbl.VerticalAlignment = 'Top'; $lbl.Margin = '0,4,8,0'; $lbl.TextWrapping = 'Wrap'
    [Windows.Controls.Grid]::SetColumn($lbl, 0); [void]$row.Children.Add($lbl)

    if ($Combo) {
        $box = New-Object Windows.Controls.ComboBox
        foreach ($i in $Items) { [void]$box.Items.Add($i) }
        $box.SelectedIndex = 0; $box.Padding = '4,3'
    } else {
        $box = New-Object Windows.Controls.TextBox
        $box.Padding = '4,3'; $box.FontFamily = 'Consolas'; $box.FontSize = 12
        if ($Lines -gt 1) {
            $box.AcceptsReturn = $true; $box.TextWrapping = 'Wrap'; $box.VerticalScrollBarVisibility = 'Auto'
            $box.Height = 18 * $Lines + 8
        }
    }
    [Windows.Controls.Grid]::SetColumn($box, 1); [void]$row.Children.Add($box)

    $btn = New-Object Windows.Controls.Button
    $btn.Content = 'Copy'; $btn.Margin = '6,0,0,0'; $btn.VerticalAlignment = 'Top'; $btn.Padding = '6,3'
    $btn.Tag = $Key
    $btn.Add_Click({
        param($s)
        $val = Get-FieldValue $s.Tag
        if ($val) { [Windows.Clipboard]::SetText($val); Write-Log "Copied: $($s.Tag)" }
    })
    [Windows.Controls.Grid]::SetColumn($btn, 2); [void]$row.Children.Add($btn)

    [void]$Ui.PnlSettings.Children.Add($row)
    $Fields[$Key] = $box
}

function Add-SectionHeader([string]$Text) {
    $t = New-Object Windows.Controls.TextBlock
    $t.Text = $Text; $t.FontSize = 13; $t.FontWeight = 'Bold'; $t.Foreground = '#2B4A73'; $t.Margin = '0,8,0,6'
    [void]$Ui.PnlSettings.Children.Add($t)
}

function Get-FieldValue([string]$Key) {
    $f = $Fields[$Key]
    if ($f -is [Windows.Controls.ComboBox]) { [string]$f.SelectedItem } else { $f.Text }
}

function Get-FieldValues {
    $h = @{}
    foreach ($k in $Fields.Keys) { $h[$k] = Get-FieldValue $k }
    $h
}

Add-SectionHeader 'App information'
Add-SettingRow Name        'Name'
Add-SettingRow Publisher   'Publisher'
Add-SettingRow Version     'App version'
Add-SettingRow Description 'Description' 2
Add-SectionHeader 'Program'
Add-SettingRow InstallCmd   'Install command' 2
Add-SettingRow UninstallCmd 'Uninstall command' 2
Add-SettingRow Behavior     'Install behavior' -Combo -Items 'System', 'User'
Add-SettingRow Restart      'Device restart behavior'
Add-SettingRow ReturnCodes  'Return codes' 5
Add-SectionHeader 'Requirements'
Add-SettingRow Requirements 'Requirements' 2
Add-SectionHeader 'Detection rules'
Add-SettingRow Detection    'Detection rule' 10

$Fields.Restart.Text     = 'Determine behavior based on return codes'
$Fields.ReturnCodes.Text = $ReturnCodesText
$Ui.ChkWinget.IsChecked  = [bool]$Settings.UseWinget
#endregion

#region Analysis -----------------------------------------------------------------------------
# Registry key used for detection: this PC's real entry first, else the one winget predicts
function Get-DetectKey { if ($script:Registry) { $script:Registry } else { $script:WingetKey } }

function Set-Commands {
    if (-not $script:Info) { return }
    $c = Get-Commands $script:Info ([bool]$Ui.ChkLog.IsChecked) $script:Winget
    $script:Commands = $c
    $Fields.InstallCmd.Text   = $c.Install
    $Fields.UninstallCmd.Text = $c.Uninstall
    $notes = @($c.Notes)
    if ($script:Registry -and $script:Info.Type -ne 'MSI') {
        $r = Convert-UninstallString $script:Registry $script:Info
        $Fields.UninstallCmd.Text = $r.Command
        $notes += @($r.Notes)
    }
    $script:CommandNotes = $notes
    Update-Notes
}

function Update-Score([switch]$Log) {
    if (-not $script:Info) { $Ui.ScoreBadge.Visibility = 'Collapsed'; return }
    $s = Get-ConfidenceScore @{
        Info = $script:Info; Commands = $script:Commands; Registry = $script:Registry; WingetKey = $script:WingetKey
        InstallCmd = $Fields.InstallCmd.Text; UninstallCmd = $Fields.UninstallCmd.Text; Profile = [bool]$script:ProfileNotes
    }
    $colors = @{ High = '#1E7B34', '#E6F4EA', '#8CC79A'; Medium = '#8A5A00', '#FFF4DC', '#E8C26A'; Low = '#A1262B', '#FBE7E8', '#E3A0A3' }[$s.Level]
    $Ui.ScoreValue.Text = "$($s.Score)%"
    $Ui.ScoreLabel.Text = "$($s.Level) confidence"
    $Ui.ScoreValue.Foreground = $colors[0]; $Ui.ScoreLabel.Foreground = $colors[0]
    $Ui.ScoreBadge.Background = $colors[1]; $Ui.ScoreBadge.BorderBrush = $colors[2]
    $Ui.ScoreBadge.ToolTip = (@(
        "How likely this package is to work first time in Intune: $($s.Score)% ($($s.Level))",
        '',
        "Install     $($s.Install) / 40",
        "Uninstall   $($s.Uninstall) / 30",
        "Detection   $($s.Detection) / 30",
        "Other       $(if ($s.Adjust -ge 0) { '+' })$($s.Adjust)",
        ''
    ) + @($s.Reasons) + @('', 'Always test on a clean VM before assigning to users.')) -join "`n"
    $Ui.ScoreBadge.Visibility = 'Visible'
    if ($Log) {
        Write-Log "Confidence: $($s.Score)% ($($s.Level)) - install $($s.Install)/40, uninstall $($s.Uninstall)/30, detection $($s.Detection)/30$(if ($s.Adjust) { ", other $($s.Adjust)" })"
        foreach ($r in $s.Reasons) { if ($r.StartsWith('-')) { Write-Log "  $r" } }
    }
}

function Update-Notes {
    $all = @($script:ProfileNotes) + @($script:CommandNotes) + @($script:BaseNotes) | Where-Object { $_ }
    $Ui.TxtNotes.Text = ($all | ForEach-Object { "- $_" }) -join "`r`n`r`n"
}

function Set-Busy([bool]$Busy) {
    $script:Busy = $Busy
    foreach ($b in 'BtnPackage', 'BtnFind', 'BtnDetect', 'BtnUpload', 'BtnProfile', 'BtnCopyAll') { $Ui[$b].IsEnabled = -not $Busy }
    $Ui.BtnExtract.IsEnabled = (-not $Busy) -and [bool]$script:Info
    $Window.Cursor = if ($Busy) { [Windows.Input.Cursors]::AppStarting } else { $null }
}

# Runs "$Call" (a Core.ps1 command line) in its own runspace so the window stays responsive.
# OnDone gets (result, first error) on the UI thread.
function Start-CoreJob([string]$Call, [hashtable]$Vars, [scriptblock]$OnDone) {
    $rs = [runspacefactory]::CreateRunspace()
    $rs.Open()
    foreach ($k in $Vars.Keys) { $rs.SessionStateProxy.SetVariable($k, $Vars[$k]) }
    $ps = [powershell]::Create()
    $ps.Runspace = $rs
    [void]$ps.AddScript($script:CoreCode + "`r`n" + $Call)
    [void]$script:Jobs.Add(@{ PS = $ps; RS = $rs; Handle = $ps.BeginInvoke(); OnDone = $OnDone })
    $script:JobTimer.Start()
}

$script:JobTimer = New-Object Windows.Threading.DispatcherTimer
$JobTimer.Interval = [TimeSpan]::FromMilliseconds(200)
$JobTimer.Add_Tick({
    foreach ($job in @($script:Jobs | Where-Object { $_.Handle.IsCompleted })) {
        $script:Jobs.Remove($job)
        $res = $null; $err = $null
        try {
            $out = $job.PS.EndInvoke($job.Handle)
            # PowerShell unwraps the PSObject, so this is already the result hashtable
            if ($out.Count) { $res = $out[$out.Count - 1] }
        } catch { $err = $_.Exception.Message }
        if (-not $err) { $err = $job.PS.Streams.Error | Select-Object -First 1 }
        $job.PS.Dispose(); $job.RS.Dispose()
        try { & $job.OnDone $res $err } catch { Write-Log "$($_.Exception.Message) (line $($_.InvocationInfo.ScriptLineNumber): $($_.InvocationInfo.Line.Trim()))" 'ERROR' }
    }
    if (-not $script:Jobs.Count) { $script:JobTimer.Stop() }
})

function Import-Installer([string]$Path) {
    $ext = [IO.Path]::GetExtension($Path)
    if ($ext -notin '.exe', '.msi') { Write-Log "Not an .exe or .msi: $Path" 'WARN'; return }
    if ($script:Busy) { Write-Log 'Still working on the previous file, so please wait.' 'WARN'; return }

    $useWinget = [bool]$Ui.ChkWinget.IsChecked
    Write-Log "Analysing $Path $(if ($useWinget) { '(including winget lookup)' })..."
    $Ui.DropTitle.Text = [IO.Path]::GetFileName($Path)
    $Ui.DropSub.Text   = 'Analysing...'
    Set-Busy $true

    # File scan, signature, registry, icon and winget run off the UI thread
    Start-CoreJob 'Invoke-InstallerAnalysis $JobPath $JobRoot $JobWinget' @{ JobPath = $Path; JobRoot = $AppRoot; JobWinget = $useWinget } {
        param($res, $err)
        Set-Busy $false
        try {
            if (-not $res -or -not $res.Info) { throw "Analysis failed: $err" }
            Apply-Analysis $res
        } catch {
            $Ui.DropSub.Text = 'Could not analyse this file - drop another one'
            Write-Log $_.Exception.Message 'ERROR'
        }
    }
}

function Set-IconPreview([string]$Png) {
    $Ui.ImgIcon.Source = $null
    if (-not $Png -or -not (Test-Path -LiteralPath $Png)) { return }
    $bmp = New-Object Windows.Media.Imaging.BitmapImage
    $bmp.BeginInit()
    $bmp.CacheOption = [Windows.Media.Imaging.BitmapCacheOption]::OnLoad   # don't lock the file
    $bmp.UriSource = New-Object Uri($Png)
    $bmp.EndInit()
    $Ui.ImgIcon.Source = $bmp
}

function Apply-Analysis($r) {
    $script:Info      = $r.Info
    $script:Registry  = $r.Registry
    $script:Winget    = $r.Winget
    $script:WingetKey = $r.WingetKey
    $script:IconPath  = $r.IconPath
    $script:ProfileNotes = @()
    $i = $script:Info
    foreach ($l in $r.Log) { Write-Log $l }

    $Fields.Name.Text        = $i.Name
    $Fields.Publisher.Text   = $i.Publisher
    $ver = if ($i.Version) { $i.Version } elseif ($r.Registry) { $r.Registry.DisplayVersion } elseif ($r.Winget) { $r.Winget.Version }
    $Fields.Version.Text     = $ver
    $Fields.Description.Text = "$($i.Name) $ver".Trim()
    $Fields.Behavior.SelectedItem = if ($i.PerUser) { 'User' } else { 'System' }
    $Fields.Restart.Text     = 'Determine behavior based on return codes'
    $Fields.ReturnCodes.Text = $ReturnCodesText
    $Ui.ChkWholeFolder.IsChecked = ($i.Type -eq 'MSI' -and $i.ExternalCabs.Count -gt 0)

    $base = New-Object Collections.Generic.List[string]
    if ($i.PerUser) { $base.Add('This looks like a per-user installer, so Install behavior is set to User.') }
    if ($i.Signature -notmatch '^Valid') { $base.Add("Signature: $($i.Signature). Make sure the installer came from the vendor.") }
    $siblings = @(Get-ChildItem -LiteralPath $i.Folder -File | Where-Object { $_.FullName -ne $i.Path })
    if ($siblings.Count -gt 0 -and $siblings.Count -le 25) {
        $base.Add("The source folder has $($siblings.Count) other file(s). If the installer needs them, tick 'Package whole source folder'.")
    } elseif ($siblings.Count -gt 25) {
        $base.Add("The source folder has $($siblings.Count) other files. Only tick 'Package whole source folder' if they belong to this installer.")
    }
    $base.Add('Test the commands on a clean VM as SYSTEM, for example with psexec -s -i cmd.')
    $script:BaseNotes = $base

    if ($script:Registry) {
        if ($script:Registry.IsUser) { $Fields.Behavior.SelectedItem = 'User' }
        Write-Log "Matched installed app: $($script:Registry.DisplayName) $($script:Registry.DisplayVersion). Its uninstall string and registry key are used."
    }

    Set-Commands
    $Fields.Requirements.Text = Get-RequirementsText $i

    # A saved profile for this app wins over the generated values
    if ($r.Profile) {
        $p = $r.Profile
        $vals = Expand-AppProfile $p $i
        foreach ($k in $vals.Keys) {
            if (-not $vals[$k]) { continue }
            if ($k -eq 'Behavior') { $Fields.Behavior.SelectedItem = $vals[$k] } else { $Fields[$k].Text = $vals[$k] }
        }
        $Ui.ChkWholeFolder.IsChecked = [bool]$p.WholeFolder
        $Ui.ChkLog.IsChecked = [bool]$p.Logging
        $script:ProfileNotes = @("Loaded your saved profile for '$($p.Name)' (last packaged: version $($p.LastVersion), $($p.LastFile)). Its file name, version and product code were updated to this installer. Check the commands, then package.")
        Update-Notes
        Write-Log "Profile loaded: $($p.Path)"
    }
    $Fields.Detection.Text = Get-DetectionText $i (Get-DetectKey) $Fields.Version.Text

    $details = [ordered]@{
        'File'          = $i.FileName
        'Folder'        = $i.Folder
        'Size'          = "$($i.SizeMB) MB"
        'Type'          = $i.Type
        'Framework'     = $i.Framework
        'Name'          = $i.Name
        'Publisher'     = $i.Publisher
        'Version'       = if ($i.StubVersion) { "(downloaded at install; stub $($i.StubVersion))" } else { $i.Version }
        'Architecture'  = $i.Arch
        'Signature'     = $i.Signature
    }
    if ($i.Type -eq 'MSI') {
        $details['ProductCode'] = $i.ProductCode
        $details['UpgradeCode'] = $i.UpgradeCode
        $details['ALLUSERS']    = $i.AllUsers
    }
    if ($i.SfxRun) { $details['SFX runs'] = $i.SfxRun }
    if ($script:Winget) { $details['winget'] = "$($script:Winget.Id) $($script:Winget.Version)$(if ($script:Winget.ExactMatch) { ' (exact file)' })" }
    if ($script:Registry) {
        $details['Installed'] = "$($script:Registry.DisplayName) ($($script:Registry.Scope))"
        $details['Reg uninst.'] = $script:Registry.UninstallString
    }
    $Ui.TxtDetails.Text = ($details.GetEnumerator() | ForEach-Object { '{0,-12}: {1}' -f $_.Key, $_.Value }) -join "`r`n"
    Set-IconPreview $script:IconPath

    $Ui.TxtOutput.Text = Join-Path $Settings.OutputRoot ("{0}_{1}" -f (Get-SafeName $Fields.Name.Text), (Get-SafeName $Fields.Version.Text))
    if ($i.Type -eq 'MSI') {
        $Ui.BtnExtract.Content = 'Extract files'
        $Ui.BtnExtract.ToolTip = "Unpacks the files this MSI would install into a folder, without installing it or running anything from it."
    } else {
        $Ui.BtnExtract.Content = 'Extract MSI'
        $Ui.BtnExtract.ToolTip = "Pulls the MSI (and any .mst/.msp) out of this EXE so you can package the MSI directly."
    }
    $Ui.BtnExtract.IsEnabled = $true

    $Ui.DropTitle.Text = $i.FileName
    $Ui.DropSub.Text   = "$($i.Framework)  -  drop another file to replace it"
    Write-Log "Loaded: $($i.Name) $($i.Version) [$($i.Framework)]"
    Update-Score -Log
}
#endregion

#region Output files -------------------------------------------------------------------------
function Get-OutputFolder {
    $o = $Ui.TxtOutput.Text.Trim().TrimEnd('\')
    if (-not $o) { throw 'Set an output folder first.' }
    New-Item -ItemType Directory -Force $o | Out-Null
    $o
}

function Get-DetectScriptName { "Detect_{0}.ps1" -f (Get-SafeName $Fields.Name.Text) }

function Save-DetectionScript([switch]$Quiet) {
    if (-not $script:Info) { Write-Log 'Drop an installer first.' 'WARN'; return }
    try {
        $out  = Get-OutputFolder
        $file = Join-Path $out (Get-DetectScriptName)
        $text = New-DetectionScript $Fields.Name.Text $Fields.Version.Text (Get-DetectKey) $script:Info
        [IO.File]::WriteAllText($file, $text, (New-Object Text.UTF8Encoding($false)))
        Write-Log "Detection script saved: $file"
        $script:LastOutput = $out; $Ui.BtnOpenOut.IsEnabled = $true
        if (-not $Quiet) { Write-Log 'Upload it under Detection rules > Use a custom detection script.' }
    } catch { Write-Log $_.Exception.Message 'ERROR' }
}

function Save-UploadScript([switch]$Quiet) {
    if (-not $script:Info) { Write-Log 'Drop an installer first.' 'WARN'; return }
    try {
        $out = Get-OutputFolder
        $i = $script:Info
        $key = Get-DetectKey
        $kind = if ($i.Type -eq 'MSI') { 'MSI' } elseif ($key) { 'Registry' } else { 'Script' }
        if ($kind -eq 'Script') { Save-DetectionScript -Quiet }
        $iconFile = if ($script:IconPath -and (Test-Path -LiteralPath $script:IconPath)) {
            Copy-Item -LiteralPath $script:IconPath -Destination (Join-Path $out 'icon.png') -Force; 'icon.png'
        }
        $v = Get-FieldValues
        $s = @{
            Name = $v.Name; Publisher = $v.Publisher; Version = $v.Version; Description = $v.Description
            InstallCmd = $v.InstallCmd; UninstallCmd = $v.UninstallCmd; Behavior = $v.Behavior; Arch = $i.Arch
            IntuneWinFile = [IO.Path]::GetFileNameWithoutExtension($i.FileName) + '.intunewin'
            IconFile = $iconFile; DetectKind = $kind; ProductCode = $i.ProductCode
            RegKeyPath = $key.KeyPath; RegIs32 = $key.Is32; DetectScriptFile = (Get-DetectScriptName)
        }
        $file = Join-Path $out ("Upload-{0}.ps1" -f (Get-SafeName $v.Name))
        # UTF-8 with BOM so Windows PowerShell 5.1 reads non-ASCII app names correctly
        [IO.File]::WriteAllText($file, (New-UploadScript $s), (New-Object Text.UTF8Encoding($true)))
        Write-Log "Upload script saved: $file  ($kind detection$(if ($iconFile) { ', with icon.png' }))"
        $script:LastOutput = $out; $Ui.BtnOpenOut.IsEnabled = $true
        if (-not $Quiet) { Write-Log 'Run it after packaging. It needs: Install-Module IntuneWin32App -Scope CurrentUser' }
    } catch { Write-Log $_.Exception.Message 'ERROR' }
}

function Save-Profile([switch]$Quiet) {
    if (-not $script:Info) { Write-Log 'Drop an installer first.' 'WARN'; return }
    try {
        $path = Save-AppProfile $AppRoot $script:Info (Get-FieldValues) ([bool]$Ui.ChkWholeFolder.IsChecked) ([bool]$Ui.ChkLog.IsChecked)
        Write-Log "Profile saved: $path$(if (-not $Quiet) { ' (it loads automatically for the next version of this app)' })"
    } catch { Write-Log "Could not save profile: $($_.Exception.Message)" 'ERROR' }
}

function Copy-AllSettings {
    if (-not $script:Info) { return }
    $t = @"
=== $($Fields.Name.Text) $($Fields.Version.Text) ===
Package file: $([IO.Path]::GetFileNameWithoutExtension($script:Info.FileName)).intunewin

[App information]
Name:        $($Fields.Name.Text)
Publisher:   $($Fields.Publisher.Text)
Version:     $($Fields.Version.Text)
Description: $($Fields.Description.Text)

[Program]
Install command:   $($Fields.InstallCmd.Text)
Uninstall command: $($Fields.UninstallCmd.Text)
Install behavior:  $($Fields.Behavior.SelectedItem)
Device restart behavior: $($Fields.Restart.Text)
Return codes:
$($Fields.ReturnCodes.Text)

[Requirements]
$($Fields.Requirements.Text)

[Detection]
$($Fields.Detection.Text)
"@
    [Windows.Clipboard]::SetText($t)
    Write-Log 'All settings copied to the clipboard.'
}
#endregion

#region Extraction ---------------------------------------------------------------------------
# <output folder>\<Leaf>, or "<Leaf> (2)"... if that already has files in it
function Get-ExtractFolder([string]$Leaf) {
    $base = Join-Path (Get-OutputFolder) $Leaf
    $p = $base
    for ($n = 2; (Test-Path -LiteralPath $p) -and (Get-ChildItem -LiteralPath $p -Force | Select-Object -First 1); $n++) { $p = "$base ($n)" }
    $p
}

function Start-Extract {
    $i = $script:Info
    if (-not $i) { Write-Log 'Drop an installer first.' 'WARN'; return }
    if ($script:Busy) { Write-Log 'Still working on the previous task, so please wait.' 'WARN'; return }
    try {
        if ($i.Type -eq 'MSI') {
            $dest = Get-ExtractFolder 'Extracted files'
            Write-Log "Extracting the files of $($i.FileName) to $dest (nothing is installed or run)..."
            Set-Busy $true
            Start-CoreJob 'Expand-MsiFiles $JobPath $JobDest' @{ JobPath = $i.Path; JobDest = $dest } {
                param($r, $err)
                Set-Busy $false
                if (-not $r) { Write-Log "Extraction failed: $err" 'ERROR'; return }
                Write-Log "Extracted $($r.Extracted) file(s) from $($r.Cabinets) cabinet(s) to $($r.Dest)"
                if ($r.Missing) { Write-Log "$($r.Missing) file(s) were not found, for example: $($r.MissingNames -join ', ')" 'WARN' }
                foreach ($n in $r.Notes) { Write-Log $n 'WARN' }
                $script:LastOutput = $r.Dest; $Ui.BtnOpenOut.IsEnabled = $true
            }
        } else {
            $dest = Get-ExtractFolder 'Extracted MSI'
            Write-Log "Looking for an MSI inside $($i.FileName) (the EXE is read, not run)..."
            Set-Busy $true
            Start-CoreJob 'Expand-EmbeddedMsi $JobPath $JobDest' @{ JobPath = $i.Path; JobDest = $dest } {
                param($r, $err)
                Complete-MsiExtract $r $err $true
            }
        }
    } catch { Set-Busy $false; Write-Log $_.Exception.Message 'ERROR' }
}

function Complete-MsiExtract($r, $err, [bool]$CanRunVendor) {
    Set-Busy $false
    if (-not $r) { Write-Log "Extraction failed: $err" 'ERROR'; return }
    foreach ($n in $r.Notes) { Write-Log $n }
    $pk = @($r.Packages)
    if ($pk.Count) {
        Write-Log "$($r.Method): found $($pk.Count) file(s) in $($r.Dest)"
        foreach ($p in $pk) { Write-Log ('  {0}  {1}{2}' -f $p.Kind, (Split-Path $p.Path -Leaf), $(if ($p.Name) { "  ($($p.Name) $($p.Version))" })) }
        $script:LastOutput = $r.Dest; $Ui.BtnOpenOut.IsEnabled = $true
        $msis = @($pk | Where-Object { $_.Kind -eq 'MSI' })
        if ($msis.Count) {
            $leaf = Split-Path $msis[0].Path -Leaf
            $q = if ($msis.Count -eq 1) { "Found $leaf.`n`nLoad it now, so you package the MSI instead of the EXE?" }
                 else { "Found $($msis.Count) MSIs.`n`nLoad $leaf now? To use another one, drop it onto the window." }
            if ([Windows.MessageBox]::Show($Window, $q, 'MSI extracted', 'YesNo', 'Question') -eq 'Yes') { Import-Installer $msis[0].Path }
        }
        return
    }

    $vendorArgs = if ($CanRunVendor) { Get-VendorExtractArgs $script:Info $r.Dest }
    if ($vendorArgs) {
        $cmd = "`"$($script:Info.FileName)`" $vendorArgs"
        $burn = if ($script:Info.FrameworkId -eq 'Burn') { "`n`nA Burn bundle may download parts of itself from the vendor's servers." } else { '' }
        $ans = [Windows.MessageBox]::Show($Window,
            "No MSI could be read straight from the EXE, so its payload is probably compressed.`n`nRun the installer in extract-only mode instead?`n`n$cmd`n`nThis starts the vendor's EXE on this PC. It should not install anything, but only do this with installers you trust.$burn",
            'Extract MSI', 'YesNo', 'Warning')
        if ($ans -eq 'Yes') {
            Write-Log "Running: $cmd"
            Set-Busy $true
            Start-CoreJob 'Invoke-VendorExtract $JobPath $JobArgs $JobDest' @{ JobPath = $script:Info.Path; JobArgs = $vendorArgs; JobDest = $r.Dest } {
                param($r2, $err2)
                Complete-MsiExtract $r2 $err2 $false
            }
            return
        }
    }
    if ($r.Method) { Write-Log "$($r.Method): no MSI found." 'WARN' }
    if ($script:Info.FrameworkId -eq 'Omaha') {
        Write-Log "$($script:Info.FileName) is an online installer: it downloads the app while installing, so there is no MSI inside it."
    }
    if ($script:Info.FrameworkId -eq 'Omaha' -or $script:Info.MsiSource) {
        if ($script:Info.MsiSource) { Write-Log "Download the MSI from $($script:Info.MsiSource) instead and drop it here." }
        if ((Test-Path -LiteralPath $r.Dest) -and -not (Get-ChildItem -LiteralPath $r.Dest -Force | Select-Object -First 1)) { Remove-Item -LiteralPath $r.Dest -Force }
        return
    }
    if (-not (Get-7Zip)) { Write-Log 'Installing 7-Zip lets this tool unpack more installer types (NSIS, 7-Zip SFX and others).' }
    Write-Log 'Otherwise, run the installer on a test VM and copy the MSI out of %TEMP% while its first screen is open.'
    if ((Test-Path -LiteralPath $r.Dest) -and -not (Get-ChildItem -LiteralPath $r.Dest -Force | Select-Object -First 1)) { Remove-Item -LiteralPath $r.Dest -Force }
}
#endregion

#region Packaging ----------------------------------------------------------------------------
function Start-Packaging {
    if (-not $script:Info) { Write-Log 'Drop an installer first.' 'WARN'; return }
    if ($script:Proc -and -not $script:Proc.HasExited) { Write-Log 'Packaging already running.' 'WARN'; return }
    $tool = Get-PrepTool; Update-ToolStatus
    if (-not $tool) { Write-Log 'No prep tool available, so nothing was packaged.' 'WARN'; return }

    try {
        $out = Get-OutputFolder
        $i = $script:Info
        if ($Ui.ChkWholeFolder.IsChecked) {
            $src = $i.Folder.TrimEnd('\')
            if ($out.StartsWith($src, [StringComparison]::OrdinalIgnoreCase)) { throw 'The output folder is inside the source folder. Choose a different output folder.' }
            $size = (Get-ChildItem -LiteralPath $src -Recurse -File | Measure-Object Length -Sum).Sum / 1MB
            Write-Log ("Source: whole folder {0} ({1:N0} MB)" -f $src, $size)
        } else {
            $src = Join-Path $env:TEMP ("IntunePackager\" + (Get-SafeName $i.Name) + '_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
            New-Item -ItemType Directory -Force $src | Out-Null
            Copy-Item -LiteralPath $i.Path -Destination $src
            Write-Log "Source: clean staging folder with only $($i.FileName)"
        }

        $script:StdOut  = Join-Path $env:TEMP 'IntunePackager_stdout.txt'
        $script:StdErr  = Join-Path $env:TEMP 'IntunePackager_stderr.txt'
        $script:Staging = if ($Ui.ChkWholeFolder.IsChecked) { $null } else { $src }
        $script:OutDir  = $out
        $script:Expected = Join-Path $out ([IO.Path]::GetFileNameWithoutExtension($i.FileName) + '.intunewin')

        $argLine = "-c `"$src`" -s `"$($i.FileName)`" -o `"$out`" -q"
        Write-Log "Running: IntuneWinAppUtil.exe $argLine"
        $script:Proc = Start-Process -FilePath $tool -ArgumentList $argLine -NoNewWindow -PassThru `
            -RedirectStandardOutput $StdOut -RedirectStandardError $StdErr -WorkingDirectory $out
        $null = $script:Proc.Handle   # cache the handle, otherwise ExitCode stays empty
        $Ui.BtnPackage.IsEnabled = $false
        $Ui.BtnPackage.Content = 'Packaging...'
        $script:Timer.Start()
    } catch {
        Write-Log $_.Exception.Message 'ERROR'
    }
}

$script:Timer = New-Object Windows.Threading.DispatcherTimer
$Timer.Interval = [TimeSpan]::FromMilliseconds(500)
$Timer.Add_Tick({
    if (-not $script:Proc.HasExited) { return }
    $script:Timer.Stop()
    $Ui.BtnPackage.IsEnabled = $true
    $Ui.BtnPackage.Content = 'Create .intunewin'
    $o = (Get-Content $script:StdOut -Raw -ErrorAction SilentlyContinue)
    $e = (Get-Content $script:StdErr -Raw -ErrorAction SilentlyContinue)
    $lines = @(($o -split "`r?`n") | Where-Object { $_.Trim() } | Select-Object -Last 4)
    foreach ($l in $lines) { Write-Log "  $($l.Trim())" }
    if ($e) { Write-Log $e.Trim() 'ERROR' }
    if ($script:Staging) { Remove-Item -LiteralPath $script:Staging -Recurse -Force -ErrorAction SilentlyContinue }

    if ((Test-Path $script:Expected) -and $script:Proc.ExitCode -eq 0) {
        $script:LastOutput = $script:OutDir
        $Ui.BtnOpenOut.IsEnabled = $true
        Write-Log "Done: $($script:Expected)  ($([Math]::Round((Get-Item $script:Expected).Length / 1MB, 1)) MB)"
        Save-DetectionScript -Quiet
        Save-UploadScript -Quiet
        Save-Profile -Quiet
    } else {
        Write-Log "Packaging failed (exit code $($script:Proc.ExitCode)). See the output above." 'ERROR'
    }
})
#endregion

#region Wire events --------------------------------------------------------------------------
$Window.Add_PreviewDragOver({
    param($s, $e)
    $e.Effects = if ($e.Data.GetDataPresent([Windows.DataFormats]::FileDrop)) { 'Copy' } else { 'None' }
    $e.Handled = $true
})
$Window.Add_PreviewDrop({
    param($s, $e)
    $files = $e.Data.GetData([Windows.DataFormats]::FileDrop)
    if ($files) { $e.Handled = $true; Import-Installer $files[0] }
})
$Ui.DropZone.Add_MouseLeftButtonUp({
    $dlg = New-Object Microsoft.Win32.OpenFileDialog
    $dlg.Filter = 'Installers (*.exe;*.msi)|*.exe;*.msi'
    if ($dlg.ShowDialog($Window)) { Import-Installer $dlg.FileName }
})
$Ui.BtnOutBrowse.Add_Click({
    $d = New-Object System.Windows.Forms.FolderBrowserDialog
    $d.SelectedPath = $Ui.TxtOutput.Text
    if ($d.ShowDialog() -eq 'OK') {
        $Ui.TxtOutput.Text = $d.SelectedPath
        $Settings.OutputRoot = Split-Path $d.SelectedPath -Parent; if (-not $Settings.OutputRoot) { $Settings.OutputRoot = $d.SelectedPath }
        Save-Settings
    }
})
$Ui.ChkLog.Add_Click({ Set-Commands; Write-Log 'Commands regenerated.' })
$Ui.ChkWinget.Add_Click({ $Settings.UseWinget = [bool]$Ui.ChkWinget.IsChecked; Save-Settings })
$Ui.BtnFind.Add_Click({
    $q = if ($Fields.Name.Text) { ($Fields.Name.Text -split '\s+')[0] } else { '' }
    $sel = Show-InstalledPicker $q
    if ($sel) {
        $script:Registry = $sel
        if ($sel.DisplayVersion -and -not $Fields.Version.Text) { $Fields.Version.Text = $sel.DisplayVersion }
        if ($sel.IsUser) { $Fields.Behavior.SelectedItem = 'User' }
        if ($script:Info) {
            Set-Commands
            $Fields.Detection.Text = Get-DetectionText $script:Info (Get-DetectKey) $Fields.Version.Text
        } else {
            $Fields.UninstallCmd.Text = (Convert-UninstallString $sel $null).Command
        }
        Write-Log "Using installed entry: $($sel.DisplayName) $($sel.DisplayVersion) [$($sel.KeyPath)]"
        Update-Score -Log
    }
})
# Editing a command (e.g. filling in a placeholder) updates the score; clicks on the badge don't browse
$Fields.InstallCmd.Add_TextChanged({ if (-not $script:Busy) { Update-Score } })
$Fields.UninstallCmd.Add_TextChanged({ if (-not $script:Busy) { Update-Score } })
$Ui.ScoreBadge.Add_MouseLeftButtonUp({ param($s, $e) $e.Handled = $true })
$Ui.BtnExtract.Add_Click({ Start-Extract })
$Ui.BtnDetect.Add_Click({ Save-DetectionScript })
$Ui.BtnUpload.Add_Click({ Save-UploadScript })
$Ui.BtnProfile.Add_Click({ Save-Profile })
$Ui.BtnCopyAll.Add_Click({ Copy-AllSettings })
$Ui.BtnPackage.Add_Click({ Start-Packaging })
# Open what the Output folder box says now; fall back to the last folder written if that doesn't exist yet
$Ui.BtnOpenOut.Add_Click({
    $o = $Ui.TxtOutput.Text.Trim().TrimEnd('\')
    if ($o -and (Test-Path -LiteralPath $o -PathType Container)) { Start-Process explorer.exe $o }
    elseif ($script:LastOutput) { Start-Process explorer.exe $script:LastOutput }
})
$Ui.TxtOutput.Add_TextChanged({
    $o = $Ui.TxtOutput.Text.Trim().TrimEnd('\')
    $Ui.BtnOpenOut.IsEnabled = [bool]$script:LastOutput -or ($o -and (Test-Path -LiteralPath $o -PathType Container))
})
$Ui.BtnTool.Add_Click({ [void](Select-PrepTool) })
#endregion

Update-ToolStatus
Write-Log 'Ready. Drop an .exe or .msi onto the window.'
$script:StartFile = if ($args.Count -gt 0) { $args[0] } else { $null }
if ($StartFile -and (Test-Path -LiteralPath $StartFile)) { $Window.Add_ContentRendered({ Import-Installer $script:StartFile }) }
[void]$Window.ShowDialog()
