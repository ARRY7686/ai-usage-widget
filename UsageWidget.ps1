#requires -Version 5.1
# AI Usage desktop widget: Claude (plan limits via the OAuth usage endpoint Claude Code uses)
# and Codex (rate limits Codex writes into its local session logs). No installs needed.
#   -Snapshot <png> : render the widget to a PNG after data loads, then exit (debugging / screenshots)
#   -Compact        : with -Snapshot, render the compact layout
#   -TestAlert      : show a sample alert notification, then exit
param([string]$Snapshot, [switch]$Compact, [switch]$TestAlert)
$Version = '1.0.0'
Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Net.Http, System.Drawing, System.Windows.Forms
Add-Type -Namespace AIUsage -Name Native -MemberDefinition '[System.Runtime.InteropServices.DllImport("user32.dll")] public static extern bool DestroyIcon(System.IntPtr h);'

$Dir           = Split-Path -Parent $MyInvocation.MyCommand.Path
$SettingsPath  = Join-Path $Dir 'settings.json'
$AlertPath     = Join-Path $Dir 'alerts.json'
$HistoryPath   = Join-Path $Dir 'history.csv'
$IconPath      = Join-Path $Dir 'icon.png'
$LogPath       = Join-Path $Dir 'widget.log'
$ClaudeCred    = Join-Path $env:USERPROFILE '.claude\.credentials.json'
$CodexSessions = Join-Path $env:USERPROFILE '.codex\sessions'
$StartupLnk    = Join-Path ([Environment]::GetFolderPath('Startup')) 'AI Usage Widget.lnk'
$AppId         = 'AIUsageWidget'
$ClaudePollSec = 120   # Claude API poll interval
$CodexPollSec  = 20    # Codex log re-read interval
$HistoryDays   = 8     # history kept on disk
$BarWidth      = 236
$MiniWidth     = 46
$ClaudeAccent  = '#FFD97757'
$CodexAccent   = '#FF4FB8A0'
$Amber         = '#FFFFB74D'
$Red           = '#FFEF5350'
$Dim           = '#80FFFFFF'
$Inv           = [Globalization.CultureInfo]::InvariantCulture

function Write-Log($msg) { try { Add-Content -Path $LogPath -Value ("{0:u} {1}" -f (Get-Date), $msg) } catch {} }
function New-Brush([string]$hex) { (New-Object System.Windows.Media.BrushConverter).ConvertFromString($hex) }
function New-Th($l, $t, $r, $b) { New-Object System.Windows.Thickness($l, $t, $r, $b) }

function Format-Span([TimeSpan]$ts) {
  if ($ts.TotalMinutes -lt 1) { return '<1m' }
  if ($ts.TotalHours -lt 1)   { return ('{0}m' -f $ts.Minutes) }
  if ($ts.TotalDays -lt 1)    { return ('{0}h {1}m' -f [int][Math]::Floor($ts.TotalHours), $ts.Minutes) }
  return ('{0}d {1}h' -f $ts.Days, $ts.Hours)
}
function Format-When([DateTimeOffset]$t) {
  $l = $t.LocalDateTime
  if ($l.Date -eq (Get-Date).Date) { return $l.ToString('HH:mm') }
  return $l.ToString('ddd HH:mm')
}
function Format-Pct($v) { if ($null -eq $v) { return '-' } ; return ('{0:0}%' -f $v) }

# ---- settings ----
$settings = @{ Left = $null; Top = $null; Topmost = $false; Alerts = $true; AlertThresholds = @(80, 95)
               Compact = $false; ShowHistory = $true; Hidden = $false }
if (Test-Path $SettingsPath) {
  try {
    $s = Get-Content $SettingsPath -Raw | ConvertFrom-Json
    foreach ($k in @($settings.Keys)) { if ($null -ne $s.$k) { $settings[$k] = $s.$k } }
  } catch {}
}
if ($Compact) { $settings.Compact = $true }
$Thresholds = @($settings.AlertThresholds | ForEach-Object { [double]$_ } | Sort-Object)

# ---- notifications (Windows toasts under our own app id) ----
function Initialize-Toasts {
  try {
    if (-not (Test-Path $IconPath)) {
      $bmp = New-Object System.Drawing.Bitmap 64, 64
      $g = [System.Drawing.Graphics]::FromImage($bmp)
      $g.SmoothingMode = 'AntiAlias'
      $g.Clear([System.Drawing.Color]::FromArgb(255, 27, 28, 34))
      $g.FillRectangle((New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(255, 217, 119, 87))), 10, 18, 44, 10)
      $g.FillRectangle((New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(255, 79, 184, 160))), 10, 36, 26, 10)
      $g.Dispose(); $bmp.Save($IconPath, [System.Drawing.Imaging.ImageFormat]::Png); $bmp.Dispose()
    }
    $k = "HKCU:\Software\Classes\AppUserModelId\$AppId"
    if (-not (Test-Path $k)) { New-Item $k -Force | Out-Null }
    Set-ItemProperty $k -Name DisplayName -Value 'AI Usage'
    Set-ItemProperty $k -Name IconUri -Value $IconPath
    [void][Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime]
    [void][Windows.Data.Xml.Dom.XmlDocument, Windows.Data.Xml.Dom.XmlDocument, ContentType = WindowsRuntime]
    $script:toastsReady = $true
  } catch { Write-Log "toast init: $($_.Exception.Message)" }
}

function Show-Toast([string]$title, [string]$body, [string]$tag) {
  if (-not $script:toastsReady) { return }
  try {
    $e = { param($t) [System.Security.SecurityElement]::Escape($t) }
    $xml = "<toast><visual><binding template='ToastGeneric'><text>$(& $e $title)</text><text>$(& $e $body)</text></binding></visual></toast>"
    $doc = New-Object Windows.Data.Xml.Dom.XmlDocument
    $doc.LoadXml($xml)
    $toast = New-Object Windows.UI.Notifications.ToastNotification $doc
    if ($tag) { $toast.Tag = $tag; $toast.Group = 'usage' }   # a newer alert for the same limit replaces the older one
    [Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier($AppId).Show($toast)
    Write-Log "toast: $title | $body"
  } catch { Write-Log "toast: $($_.Exception.Message)" }
}

Initialize-Toasts
if ($TestAlert) {
  Show-Toast 'Claude weekly at 82%' 'Resets in 2d 3h (Sat 05:30). On pace to run out ~Fri 14:00.' 'test'
  exit
}

# ---- single instance ----
$created = $false
$mutexName = 'Local\AIUsageWidget_v1'
if ($Snapshot) { $mutexName += '_snap' }
$mutex = New-Object System.Threading.Mutex($true, $mutexName, [ref]$created)
if (-not $created) { exit }

# ---- window ----
$compactRows = ''
foreach ($spec in @(@(1, 'Claude', $ClaudeAccent, 'c'), @(2, 'Codex', $CodexAccent, 'x'))) {
  $r = $spec[0]; $n = $spec[1]; $a = $spec[2]; $p = $spec[3]
  $compactRows += @"
        <StackPanel Grid.Row="$r" Grid.Column="0" Orientation="Horizontal" Margin="0,3,10,3">
          <Ellipse Width="8" Height="8" Fill="$a" Margin="0,0,7,0" VerticalAlignment="Center"/>
          <TextBlock Text="$n" FontSize="12.5" FontWeight="SemiBold" Foreground="#F2FFFFFF"/>
        </StackPanel>
"@
  $col = 1
  foreach ($w in 'Five', 'Week') {
    $right = 10; if ($col -eq 2) { $right = 0 }
    $compactRows += @"
        <StackPanel x:Name="$p${w}Host" Grid.Row="$r" Grid.Column="$col" Orientation="Horizontal" Margin="0,3,$right,3" Background="Transparent">
          <Grid Width="$MiniWidth" Height="6" VerticalAlignment="Center">
            <Border CornerRadius="3" Background="#24FFFFFF"/>
            <Border x:Name="$p${w}Fill" CornerRadius="3" HorizontalAlignment="Left" Width="0" Background="$a"/>
          </Grid>
          <TextBlock x:Name="$p${w}Pct" Width="36" TextAlignment="Right" FontSize="12" FontWeight="SemiBold" Foreground="#F2FFFFFF" Text="-"/>
        </StackPanel>
"@
    $col++
  }
}

[xml]$xaml = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="AI Usage" WindowStyle="None" AllowsTransparency="True" Background="Transparent"
        ResizeMode="NoResize" ShowInTaskbar="False" SizeToContent="WidthAndHeight"
        FontFamily="Segoe UI Variable Text, Segoe UI" UseLayoutRounding="True">
  <Border x:Name="Card" Margin="10" CornerRadius="16" Background="#EB1B1C22" BorderBrush="#2EFFFFFF"
          BorderThickness="1" Padding="16,13,16,10" Width="270">
    <Border.Effect><DropShadowEffect BlurRadius="16" ShadowDepth="2" Opacity="0.4"/></Border.Effect>
    <Grid>
      <StackPanel x:Name="FullPanel">
        <DockPanel Margin="0,0,0,10">
          <TextBlock x:Name="Updated" DockPanel.Dock="Right" Foreground="#73FFFFFF" FontSize="10.5" VerticalAlignment="Center"/>
          <TextBlock Text="AI Usage" Foreground="#F2FFFFFF" FontSize="14" FontWeight="SemiBold"/>
        </DockPanel>
        <StackPanel x:Name="ClaudePanel"/>
        <Border Height="1" Background="#1AFFFFFF" Margin="0,6,0,10"/>
        <StackPanel x:Name="CodexPanel"/>
      </StackPanel>
      <Grid x:Name="CompactPanel" Visibility="Collapsed">
        <Grid.ColumnDefinitions>
          <ColumnDefinition Width="Auto"/><ColumnDefinition Width="Auto"/><ColumnDefinition Width="Auto"/>
        </Grid.ColumnDefinitions>
        <Grid.RowDefinitions>
          <RowDefinition Height="Auto"/><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/>
        </Grid.RowDefinitions>
        <TextBlock Grid.Row="0" Grid.Column="1" Text="5h" FontSize="10" Foreground="$Dim"/>
        <TextBlock Grid.Row="0" Grid.Column="2" Text="week" FontSize="10" Foreground="$Dim"/>
$compactRows
      </Grid>
    </Grid>
  </Border>
</Window>
"@
$win = [Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader $xaml))
$card         = $win.FindName('Card')
$updated      = $win.FindName('Updated')
$fullPanel    = $win.FindName('FullPanel')
$compactPanel = $win.FindName('CompactPanel')

function New-Row($panel, [string]$label, [string]$accent, [string]$key, [string]$name, $windowMin) {
  $dock = New-Object System.Windows.Controls.DockPanel
  $dock.Margin = New-Th 0 2 0 0
  $pct = New-Object System.Windows.Controls.TextBlock
  $pct.FontSize = 12; $pct.FontWeight = [System.Windows.FontWeights]::SemiBold
  $pct.Foreground = New-Brush '#F2FFFFFF'; $pct.Text = '...'
  [System.Windows.Controls.DockPanel]::SetDock($pct, [System.Windows.Controls.Dock]::Right)
  $lbl = New-Object System.Windows.Controls.TextBlock
  $lbl.FontSize = 12; $lbl.Foreground = New-Brush '#C8FFFFFF'; $lbl.Text = $label
  [void]$dock.Children.Add($pct); [void]$dock.Children.Add($lbl)
  [void]$panel.Children.Add($dock)

  # bar: track + fill + "even pace" marker
  $grid = New-Object System.Windows.Controls.Grid
  $grid.Height = 10; $grid.Width = $BarWidth; $grid.HorizontalAlignment = 'Left'; $grid.Margin = New-Th 0 2 0 0
  $track = New-Object System.Windows.Controls.Border
  $track.Height = 6; $track.CornerRadius = New-Object System.Windows.CornerRadius(3)
  $track.Background = New-Brush '#24FFFFFF'; $track.VerticalAlignment = 'Center'
  $fill = New-Object System.Windows.Controls.Border
  $fill.Height = 6; $fill.CornerRadius = New-Object System.Windows.CornerRadius(3)
  $fill.HorizontalAlignment = 'Left'; $fill.VerticalAlignment = 'Center'; $fill.Width = 0; $fill.Background = New-Brush $accent
  $marker = New-Object System.Windows.Controls.Border
  $marker.Width = 2; $marker.Height = 10; $marker.CornerRadius = New-Object System.Windows.CornerRadius(1)
  $marker.HorizontalAlignment = 'Left'; $marker.Background = New-Brush '#E6FFFFFF'; $marker.Visibility = 'Collapsed'
  $marker.ToolTip = 'Where usage would be if spread evenly over the window'
  foreach ($c in $track, $fill, $marker) { [void]$grid.Children.Add($c) }
  [void]$panel.Children.Add($grid)

  # history sparkline
  $spark = New-Object System.Windows.Controls.Canvas
  $spark.Width = $BarWidth; $spark.Height = 16; $spark.Margin = New-Th 0 4 0 0
  $spark.HorizontalAlignment = 'Left'; $spark.ClipToBounds = $true; $spark.Background = New-Brush '#00000000'
  [void]$panel.Children.Add($spark)

  $reset = New-Object System.Windows.Controls.TextBlock
  $reset.FontSize = 10.5; $reset.Foreground = New-Brush $Dim; $reset.Margin = New-Th 0 2 0 0
  [void]$panel.Children.Add($reset)
  $pace = New-Object System.Windows.Controls.TextBlock
  $pace.FontSize = 10.5; $pace.Foreground = New-Brush $Dim; $pace.Margin = New-Th 0 0 0 6
  $pace.TextTrimming = 'CharacterEllipsis'
  [void]$panel.Children.Add($pace)
  @{ Label = $lbl; Pct = $pct; Fill = $fill; Marker = $marker; Spark = $spark; Reset = $reset; Pace = $pace
     Accent = $accent; Key = $key; Name = $name; WindowMin = $windowMin; Value = $null; ResetAt = $null }
}

function New-Section($panel, [string]$title, [string]$accent, [string]$key, [string]$p) {
  $hdr = New-Object System.Windows.Controls.DockPanel
  $hdr.Margin = New-Th 0 0 0 6
  $status = New-Object System.Windows.Controls.TextBlock
  $status.FontSize = 10.5; $status.Foreground = New-Brush $Dim; $status.VerticalAlignment = 'Center'
  $status.TextTrimming = 'CharacterEllipsis'; $status.MaxWidth = 150
  [System.Windows.Controls.DockPanel]::SetDock($status, [System.Windows.Controls.Dock]::Right)
  [void]$hdr.Children.Add($status)
  $sp = New-Object System.Windows.Controls.StackPanel
  $sp.Orientation = 'Horizontal'
  $dot = New-Object System.Windows.Shapes.Ellipse
  $dot.Width = 8; $dot.Height = 8; $dot.Fill = New-Brush $accent
  $dot.Margin = New-Th 0 0 7 0; $dot.VerticalAlignment = 'Center'
  $t = New-Object System.Windows.Controls.TextBlock
  $t.Text = $title; $t.FontSize = 13; $t.FontWeight = [System.Windows.FontWeights]::SemiBold
  $t.Foreground = New-Brush '#F2FFFFFF'
  [void]$sp.Children.Add($dot); [void]$sp.Children.Add($t)
  [void]$hdr.Children.Add($sp)
  [void]$panel.Children.Add($hdr)
  $sec = @{
    Status = $status; Title = $t
    Five   = New-Row $panel 'Session (5h)' $accent "$key-five" "$title session" 300
    Week   = New-Row $panel 'Weekly' $accent "$key-week" "$title weekly" 10080
  }
  foreach ($w in 'Five', 'Week') {   # compact-layout twins of each row
    $sec[$w].MiniHost = $win.FindName("$p${w}Host")
    $sec[$w].MiniFill = $win.FindName("$p${w}Fill")
    $sec[$w].MiniPct  = $win.FindName("$p${w}Pct")
  }
  $sec
}

$claude = New-Section ($win.FindName('ClaudePanel')) 'Claude' $ClaudeAccent 'claude' 'c'
$codex  = New-Section ($win.FindName('CodexPanel'))  'Codex'  $CodexAccent 'codex' 'x'
$codex.Five.Key = 'codex-300'; $codex.Week.Key = 'codex-10080'   # Codex history is keyed by window length
$allRows = @($claude.Five, $claude.Week, $codex.Five, $codex.Week)

# ---- history (history.csv: time,key,percent,reset) ----
$script:hist = @{}
function Add-HistPoint([string]$key, [DateTimeOffset]$t, [double]$v, $r) {
  if (-not $script:hist.ContainsKey($key)) { $script:hist[$key] = New-Object System.Collections.Generic.List[object] }
  $script:hist[$key].Add(@{ T = $t; V = $v; R = $r })
  $rs = ''; if ($r) { $rs = $r.ToString('o') }
  return ('{0},{1},{2},{3}' -f $t.ToString('o'), $key, $v.ToString($Inv), $rs)
}
function Write-HistLines($lines) {
  if ($Snapshot -or $lines.Count -eq 0) { return }
  try { [IO.File]::AppendAllLines($HistoryPath, [string[]]$lines) } catch { Write-Log "history write: $($_.Exception.Message)" }
}
function Test-SameWindow($a, $b) {
  if ($null -eq $a -and $null -eq $b) { return $true }
  if ($null -eq $a -or $null -eq $b) { return $false }
  return ([Math]::Abs(($a - $b).TotalMinutes) -lt 10)
}

function Import-History {
  if (-not (Test-Path $HistoryPath)) { return }
  $cut = [DateTimeOffset]::Now.AddDays(-$HistoryDays)
  $keep = New-Object System.Collections.Generic.List[string]
  foreach ($line in [IO.File]::ReadAllLines($HistoryPath)) {
    $f = $line.Split(',')
    if ($f.Count -lt 3) { continue }
    try {
      $t = [DateTimeOffset]::Parse($f[0], $Inv)
      if ($t -lt $cut) { continue }
      $r = $null; if ($f.Count -ge 4 -and $f[3]) { $r = [DateTimeOffset]::Parse($f[3], $Inv) }
      [void](Add-HistPoint $f[1] $t ([double]::Parse($f[2], $Inv)) $r)
      $keep.Add($line)
    } catch {}
  }
  if (-not $Snapshot) { try { [IO.File]::WriteAllLines($HistoryPath, [string[]]$keep) } catch {} }
}

function Get-SharedLines([string]$path) {
  $fs = [System.IO.File]::Open($path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]'ReadWrite, Delete')
  $sr = New-Object System.IO.StreamReader($fs, [System.Text.Encoding]::UTF8)
  try { while ($null -ne ($l = $sr.ReadLine())) { $l } } finally { $sr.Dispose(); $fs.Dispose() }
}

# First run: rebuild the last week of Codex history from its session logs.
function Import-CodexBackfill {
  foreach ($k in $script:hist.Keys) { if ($k -like 'codex-*') { return } }
  if (-not (Test-Path $CodexSessions)) { return }
  $cut = [DateTimeOffset]::Now.AddDays(-7)
  $rxT = [regex]'^\{"timestamp":"([^"]+)"'
  $rxW = [regex]'"(primary|secondary)":\{"used_percent":([0-9.]+),"window_minutes":(\d+),"resets_at":(\d+)'
  $samples = New-Object System.Collections.Generic.List[object]
  $files = Get-ChildItem $CodexSessions -Recurse -Filter 'rollout-*.jsonl' -File -ErrorAction SilentlyContinue |
           Where-Object { $_.LastWriteTime -ge $cut.LocalDateTime }
  foreach ($f in $files) {
    try {
      foreach ($l in (Get-SharedLines $f.FullName)) {
        if (-not $l.Contains('"rate_limits":{')) { continue }
        $mt = $rxT.Match($l); if (-not $mt.Success) { continue }
        $t = [DateTimeOffset]::Parse($mt.Groups[1].Value, $Inv)
        if ($t -lt $cut) { continue }
        foreach ($m in $rxW.Matches($l)) {
          $samples.Add(@{ T = $t; Key = 'codex-' + $m.Groups[3].Value; V = [double]::Parse($m.Groups[2].Value, $Inv)
                          R = [DateTimeOffset]::FromUnixTimeSeconds([int64]$m.Groups[4].Value).ToLocalTime() })
        }
      }
    } catch { Write-Log "backfill $($f.Name): $($_.Exception.Message)" }
  }
  $lines = New-Object System.Collections.Generic.List[string]
  $last = @{}
  foreach ($s in ($samples | Sort-Object { $_.T })) {
    $p = $last[$s.Key]
    if ($p -and $p.V -eq $s.V -and (Test-SameWindow $p.R $s.R) -and ($s.T - $p.T).TotalMinutes -lt 5) { continue }
    $lines.Add((Add-HistPoint $s.Key $s.T $s.V $s.R))
    $last[$s.Key] = $s
  }
  Write-HistLines $lines
  Write-Log "codex backfill: $($lines.Count) points from $(@($files).Count) files"
}

function Sort-History {
  foreach ($k in @($script:hist.Keys)) {
    $sorted = New-Object System.Collections.Generic.List[object]
    foreach ($s in ($script:hist[$k] | Sort-Object { $_.T })) { $sorted.Add($s) }
    $script:hist[$k] = $sorted
  }
}

# Record the row's current value: on change, on a new window, or every 5 minutes.
function Save-Point($row) {
  if ($null -eq $row.Value) { return }
  $now = [DateTimeOffset]::Now
  $list = $script:hist[$row.Key]
  if ($list -and $list.Count -gt 0) {
    $last = $list[$list.Count - 1]
    if ($last.V -eq $row.Value -and (Test-SameWindow $last.R $row.ResetAt) -and ($now - $last.T).TotalMinutes -lt 5) { return }
  }
  Write-HistLines @(Add-HistPoint $row.Key $now $row.Value $row.ResetAt)
}

# Usage rate (% per minute) over the recent past within the current window, from history.
function Get-RecentRate($row) {
  $list = $script:hist[$row.Key]
  if (-not $list -or $list.Count -lt 2 -or $null -eq $row.ResetAt) { return $null }
  $look = 30.0
  if ($row.WindowMin -ge 1440) { $look = 1440.0 }
  $now = [DateTimeOffset]::Now
  $t0 = $now.AddMinutes(-$look)
  foreach ($s in $list) {
    if ($s.T -ge $t0 -and (Test-SameWindow $s.R $row.ResetAt)) {
      $span = ($now - $s.T).TotalMinutes
      if ($span -lt $look * 0.5) { return $null }
      return [Math]::Max(0.0, ($row.Value - $s.V) / $span)
    }
  }
  return $null
}

# Points (time, %) to draw: holds each value until the next sample, drops to 0 at a window reset.
function Get-SparkSeries($row, [DateTimeOffset]$t0, [DateTimeOffset]$now) {
  $out = New-Object System.Collections.Generic.List[object]
  $list = $script:hist[$row.Key]
  if (-not $list -or $list.Count -eq 0) { return ,$out }
  $start = -1
  for ($i = $list.Count - 1; $i -ge 0; $i--) { if ($list[$i].T -lt $t0) { $start = $i; break } }
  if ($start -lt 0) { $start = 0 }
  for ($i = $start; $i -lt $list.Count; $i++) {
    $s = $list[$i]
    $out.Add(@($s.T, $s.V))
    $nextT = $now
    if ($i + 1 -lt $list.Count) { $nextT = $list[$i + 1].T }
    if ($s.R -and $s.R -gt $s.T -and $s.R -lt $nextT) { $out.Add(@($s.R, $s.V)); $out.Add(@($s.R, 0.0)) }
  }
  $lastPt = $out[$out.Count - 1]
  if ($lastPt[0] -lt $now) { $out.Add(@($now, $lastPt[1])) }
  return ,$out
}

function Update-Spark($row) {
  $c = $row.Spark
  $c.Children.Clear()
  if (-not $settings.ShowHistory) { $c.Visibility = 'Collapsed'; return }
  $c.Visibility = 'Visible'
  $now = [DateTimeOffset]::Now
  $spanMin = 1440.0; $c.ToolTip = 'Last 24 hours'
  if ($row.WindowMin -ge 1440) { $spanMin = 10080.0; $c.ToolTip = 'Last 7 days' }
  $t0 = $now.AddMinutes(-$spanMin)
  $W = $c.Width; $H = $c.Height
  $base = New-Object System.Windows.Shapes.Line
  $base.X1 = 0; $base.X2 = $W; $base.Y1 = $H - 0.5; $base.Y2 = $H - 0.5
  $base.Stroke = New-Brush '#1FFFFFFF'; $base.StrokeThickness = 1
  [void]$c.Children.Add($base)
  $series = Get-SparkSeries $row $t0 $now
  if ($series.Count -lt 2) { return }
  $pts = New-Object System.Windows.Media.PointCollection
  foreach ($p in $series) {
    $x = [Math]::Max(0.0, [Math]::Min($W, ($p[0] - $t0).TotalMinutes / $spanMin * $W))
    $y = $H - 1 - ([Math]::Min(100.0, $p[1]) / 100.0) * ($H - 2)
    $pts.Add((New-Object System.Windows.Point($x, $y)))
  }
  $area = New-Object System.Windows.Media.PointCollection
  foreach ($p in $pts) { $area.Add($p) }
  $area.Add((New-Object System.Windows.Point($pts[$pts.Count - 1].X, $H)))
  $area.Add((New-Object System.Windows.Point($pts[0].X, $H)))
  $poly = New-Object System.Windows.Shapes.Polygon
  $poly.Points = $area; $poly.Fill = New-Brush ('#33' + $row.Accent.Substring(3))
  $line = New-Object System.Windows.Shapes.Polyline
  $line.Points = $pts; $line.Stroke = New-Brush $row.Accent; $line.StrokeThickness = 1.2
  $line.StrokeLineJoin = 'Round'
  [void]$c.Children.Add($poly); [void]$c.Children.Add($line)
}

# ---- pace forecast ----
# Burn rate = the faster of (average since the window opened) and (recent rate from history:
# last 30 min for 5h windows, last 24 h for weekly), extrapolated to the reset.
function Get-Pace($row) {
  if ($null -eq $row.Value -or $null -eq $row.ResetAt -or -not $row.WindowMin) { return $null }
  $now = [DateTimeOffset]::Now
  $len = [double]$row.WindowMin
  $left = ($row.ResetAt - $now).TotalMinutes
  if ($left -le 0) { return $null }
  $elapsed = $len - $left
  if ($elapsed -le 0) { return $null }
  $p = [double]$row.Value
  if ($p -ge 100) { return @{ Text = 'limit reached'; Color = $Red; Short = 'Limit reached.' } }
  if ($p -le 0)   { return @{ Text = 'no usage yet this window'; Color = $Dim; Short = '' } }
  if ($elapsed -lt [Math]::Max(10.0, 0.04 * $len)) { return @{ Text = 'pace: too early to tell'; Color = $Dim; Short = '' } }
  $rate = $p / $elapsed                      # % per minute
  $recent = Get-RecentRate $row
  if ($null -ne $recent -and $recent -gt $rate) { $rate = $recent }
  $minsToFull = (100.0 - $p) / $rate
  if ($minsToFull -lt $left) {
    $hit = $now.AddMinutes($minsToFull)
    $early = [TimeSpan]::FromMinutes($left - $minsToFull)
    $color = $Amber
    if ($minsToFull -lt 60) { $color = $Red }
    $txt = 'pace: runs out ~' + (Format-When $hit) + ', ' + (Format-Span $early) + ' early'
    return @{ Text = $txt; Color = $color; Short = 'On pace to run out ~' + (Format-When $hit) + '.' }
  }
  $proj = [Math]::Min(100.0, $p + $rate * $left)
  return @{ Text = ('pace: ~{0:0}% by reset' -f $proj); Color = $Dim; Short = ('On pace for ~{0:0}% by reset.' -f $proj) }
}

function Update-Timing($row) {
  $now = [DateTimeOffset]::Now
  # reset countdown
  if ($null -eq $row.ResetAt) {
    $row.Reset.Text = ''
    if ($row.Value -eq 0) { $row.Reset.Text = 'no active window' }
  } elseif (($row.ResetAt - $now).TotalSeconds -le 0) {
    $row.Reset.Text = 'window reset'
  } else {
    $row.Reset.Text = 'resets in ' + (Format-Span ($row.ResetAt - $now)) + '  ·  ' + $row.ResetAt.LocalDateTime.ToString('ddd HH:mm')
  }
  # even-pace marker
  $row.Marker.Visibility = 'Collapsed'
  if ($row.ResetAt -and $row.WindowMin) {
    $left = ($row.ResetAt - $now).TotalMinutes
    $e = ([double]$row.WindowMin - $left) / [double]$row.WindowMin
    if ($left -gt 0 -and $e -ge 0 -and $e -le 1) {
      $row.Marker.Margin = New-Th ([Math]::Max(0.0, $e * $BarWidth - 1)) 0 0 0
      $row.Marker.Visibility = 'Visible'
    }
  }
  # forecast line
  $pace = Get-Pace $row
  $row.MiniPct.Foreground = New-Brush '#F2FFFFFF'
  if ($pace) {
    $row.Pace.Text = $pace.Text; $row.Pace.Foreground = New-Brush $pace.Color; $row.Pace.Visibility = 'Visible'
    if ($pace.Color -ne $Dim) { $row.MiniPct.Foreground = New-Brush $pace.Color }
  } else { $row.Pace.Text = ''; $row.Pace.Visibility = 'Collapsed' }
  # compact tooltip
  $tip = $row.Label.Text + ': ' + (Format-Pct $row.Value)
  if ($row.Reset.Text) { $tip += "`n" + $row.Reset.Text }
  if ($row.Pace.Text)  { $tip += "`n" + $row.Pace.Text }
  $row.MiniHost.ToolTip = $tip
  Update-Spark $row
}

function Set-Row($row, $pct, $resetAt) {
  $row.ResetAt = $resetAt
  if ($null -eq $pct) {
    $row.Value = $null; $row.Pct.Text = '-'; $row.Fill.Width = 0; $row.MiniPct.Text = '-'; $row.MiniFill.Width = 0
    Update-Timing $row; return
  }
  $p = [Math]::Max(0.0, [Math]::Min(100.0, [double]$pct))
  $row.Value = $p
  $row.Pct.Text = Format-Pct $p; $row.MiniPct.Text = Format-Pct $p
  $row.Fill.Width = $BarWidth * $p / 100.0
  $row.MiniFill.Width = $MiniWidth * $p / 100.0
  $color = $row.Accent
  if ($p -ge 90) { $color = $Red } elseif ($p -ge 75) { $color = $Amber }
  $row.Fill.Background = New-Brush $color; $row.MiniFill.Background = New-Brush $color
  Save-Point $row
  Update-Timing $row
  Test-Alert $row
}

# ---- threshold + reset alerts ----
# alerts.json: key -> { Reset = window reset time (ISO), Level = highest threshold already alerted, Name }
$script:alertState = @{}
if (Test-Path $AlertPath) {
  try { $a = Get-Content $AlertPath -Raw | ConvertFrom-Json
        foreach ($p in $a.PSObject.Properties) { $script:alertState[$p.Name] = @{ Reset = $p.Value.Reset; Level = [double]$p.Value.Level; Name = $p.Value.Name } } } catch {}
}
function Save-AlertState { try { $script:alertState | ConvertTo-Json | Set-Content -Path $AlertPath -Encoding UTF8 } catch {} }

function Test-Alert($row) {
  if (-not $settings.Alerts -or $Snapshot -or $null -eq $row.Value -or $null -eq $row.ResetAt) { return }
  if ($row.ResetAt -le [DateTimeOffset]::Now) { return }
  $st = $script:alertState[$row.Key]
  if ($st -and -not (Test-SameWindow ([DateTimeOffset]::Parse($st.Reset)) $row.ResetAt)) { $st = $null }  # a new window
  $level = 0.0
  if ($st) { $level = [double]$st.Level }
  $hit = $null
  foreach ($t in $Thresholds) { if ($row.Value -ge $t) { $hit = $t } }
  if ($null -eq $hit -or $hit -le $level) { return }
  $body = 'Resets in ' + (Format-Span ($row.ResetAt - [DateTimeOffset]::Now)) + ' (' + (Format-When $row.ResetAt) + ').'
  $pace = Get-Pace $row
  if ($pace -and $pace.Short) { $body += ' ' + $pace.Short }
  Show-Toast ('{0} at {1:0}%' -f $row.Name, $row.Value) $body $row.Key
  $script:alertState[$row.Key] = @{ Reset = $row.ResetAt.ToString('o'); Level = $hit; Name = $row.Name }
  Save-AlertState
}

# a window that crossed a threshold has now reset -> say so (once; stale ones are dropped quietly)
function Test-Resets {
  if ($Snapshot) { return }
  $now = [DateTimeOffset]::Now
  $changed = $false
  foreach ($k in @($script:alertState.Keys)) {
    $st = $script:alertState[$k]
    try { $r = [DateTimeOffset]::Parse($st.Reset) } catch { $script:alertState.Remove($k); $changed = $true; continue }
    if ($r -gt $now) { continue }
    if ($settings.Alerts -and ($now - $r).TotalMinutes -lt 30) {
      Show-Toast "$($st.Name) limit reset" 'Back to 0%. Full allowance available again.' $k
    }
    $script:alertState.Remove($k); $changed = $true
  }
  if ($changed) { Save-AlertState }
}

function ConvertTo-Title([string]$s) {
  if ([string]::IsNullOrWhiteSpace($s)) { return '' }
  (Get-Culture).TextInfo.ToTitleCase($s.ToLower())
}

# ---- Claude: async fetch of https://api.anthropic.com/api/oauth/usage ----
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$http = New-Object System.Net.Http.HttpClient
$http.Timeout = [TimeSpan]::FromSeconds(20)
$script:claudeTask = $null

function Start-ClaudeFetch {
  if ($null -ne $script:claudeTask) { return }
  try {
    $o = (Get-Content $ClaudeCred -Raw | ConvertFrom-Json).claudeAiOauth
    $plan = ConvertTo-Title $o.subscriptionType
    if ($plan) { $claude.Title.Text = "Claude  ·  $plan" }
    if ($o.expiresAt -and [DateTimeOffset]::FromUnixTimeMilliseconds([int64]$o.expiresAt) -lt [DateTimeOffset]::UtcNow) {
      $claude.Status.Text = 'login expired: run claude'
      return
    }
    $req = New-Object System.Net.Http.HttpRequestMessage([System.Net.Http.HttpMethod]::Get, 'https://api.anthropic.com/api/oauth/usage')
    $req.Headers.Authorization = New-Object System.Net.Http.Headers.AuthenticationHeaderValue('Bearer', $o.accessToken)
    [void]$req.Headers.TryAddWithoutValidation('anthropic-beta', 'oauth-2025-04-20')
    [void]$req.Headers.TryAddWithoutValidation('User-Agent', "ai-usage-widget/$Version")
    $script:claudeTask = $http.SendAsync($req)
  } catch {
    $claude.Status.Text = 'no Claude login found'
    Write-Log "claude start: $($_.Exception.Message)"
  }
}

function Complete-ClaudeFetch {
  $t = $script:claudeTask
  if ($null -eq $t -or -not $t.IsCompleted) { return }
  $script:claudeTask = $null
  try {
    if ($t.IsFaulted -or $t.IsCanceled) { $claude.Status.Text = 'offline'; return }
    $resp = $t.Result
    $code = [int]$resp.StatusCode
    $body = $resp.Content.ReadAsStringAsync().Result
    if ($code -eq 401) { $claude.Status.Text = 'login expired: run claude'; return }
    if ($code -eq 429) { $claude.Status.Text = 'API busy, retrying'; return }
    if ($code -ne 200) { $claude.Status.Text = "HTTP $code"; Write-Log "claude HTTP $code $body"; return }
    $j = $body | ConvertFrom-Json
    foreach ($pair in @(@($claude.Five, $j.five_hour), @($claude.Week, $j.seven_day))) {
      $w = $pair[1]; $u = $null; $r = $null
      if ($w) { $u = $w.utilization; if ($w.resets_at) { $r = [DateTimeOffset]::Parse($w.resets_at) } }
      Set-Row $pair[0] $u $r
    }
    $claude.Status.Text = 'live'
    $updated.Text = 'updated ' + (Get-Date).ToString('HH:mm')
    Update-Tray
  } catch {
    $claude.Status.Text = 'parse error'
    Write-Log "claude parse: $($_.Exception.Message)"
  }
}

# ---- Codex: newest rate_limits event in ~/.codex/sessions ----
$script:codexNewest = $null

function Read-Tail([string]$path, [int64]$bytes) {
  $fs = [System.IO.File]::Open($path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]'ReadWrite, Delete')
  try {
    $len = $fs.Length
    $start = [Math]::Max([int64]0, $len - $bytes)
    [void]$fs.Seek($start, [System.IO.SeekOrigin]::Begin)
    $buf = New-Object byte[] ([int]($len - $start))
    $n = $fs.Read($buf, 0, $buf.Length)
    [System.Text.Encoding]::UTF8.GetString($buf, 0, $n)
  } finally { $fs.Dispose() }
}

function Get-WindowLabel($minutes) {
  if ($null -eq $minutes) { return $null }
  $m = [int]$minutes
  if ($m -eq 10080) { return 'Weekly' }
  if ($m % 1440 -eq 0) { return ('{0}-day' -f ($m / 1440)) }
  if ($m % 60 -eq 0) { return ('Session ({0}h)' -f ($m / 60)) }
  return ('{0}m window' -f $m)
}

function Update-Codex {
  try {
    if (-not (Test-Path $CodexSessions)) { $codex.Status.Text = 'no Codex logs'; return }
    $files = @(Get-ChildItem $CodexSessions -Recurse -Filter 'rollout-*.jsonl' -File -ErrorAction SilentlyContinue |
               Sort-Object LastWriteTime -Descending | Select-Object -First 6)
    if ($files.Count -eq 0) { $codex.Status.Text = 'no Codex sessions'; return }
    $stamp = $files[0].FullName + '|' + $files[0].LastWriteTimeUtc.Ticks + '|' + $files[0].Length
    if ($stamp -ne $script:codexNewest) {
      $found = $null
      foreach ($f in $files) {
        $lines = (Read-Tail $f.FullName 1048576) -split "`n"
        for ($i = $lines.Count - 1; $i -ge 0 -and $null -eq $found; $i--) {
          $l = $lines[$i]
          if ($l -notlike '*"token_count"*' -or $l -notlike '*"rate_limits"*') { continue }
          try { $j = $l | ConvertFrom-Json } catch { continue }
          $rl = $j.payload.rate_limits
          if ($rl -and $rl.primary) { $found = @{ RL = $rl; At = [DateTimeOffset]::Parse($j.timestamp) } }
        }
        if ($found) { break }
      }
      $script:codexNewest = $stamp
      $script:codexData = $found
    }
    $d = $script:codexData
    if ($null -eq $d) { $codex.Status.Text = 'no limit data yet'; return }
    $rl = $d.RL
    $plan = ConvertTo-Title $rl.plan_type
    if ($plan) { $codex.Title.Text = "Codex  ·  $plan" }
    $now = [DateTimeOffset]::Now
    foreach ($pair in @(@($codex.Five, $rl.primary), @($codex.Week, $rl.secondary))) {
      $row = $pair[0]; $lim = $pair[1]
      if ($null -eq $lim) { Set-Row $row $null $null; continue }
      $lab = Get-WindowLabel $lim.window_minutes
      if ($lab) { $row.Label.Text = $lab }
      if ($lim.window_minutes) { $row.WindowMin = [double]$lim.window_minutes; $row.Key = 'codex-' + [int]$lim.window_minutes }
      $ra = $null
      if ($lim.resets_at) { $ra = [DateTimeOffset]::FromUnixTimeSeconds([int64]$lim.resets_at).ToLocalTime() }
      $u = $lim.used_percent
      if ($ra -and $ra -lt $now) { $u = 0 }   # window rolled over since the last Codex call
      Set-Row $row $u $ra
    }
    $codex.Status.Text = 'as of ' + (Format-Span ($now - $d.At)) + ' ago'
    Update-Tray
  } catch {
    $codex.Status.Text = 'read error'
    Write-Log "codex: $($_.Exception.Message)"
  }
}

# ---- tray icon: highest percentage, colour-coded ----
$tray = New-Object System.Windows.Forms.NotifyIcon
$tray.Text = 'AI Usage'
$script:trayKey = ''
$script:trayHandle = [IntPtr]::Zero

function New-RoundRect([float]$x, [float]$y, [float]$w, [float]$h, [float]$r) {
  $p = New-Object System.Drawing.Drawing2D.GraphicsPath
  $d = $r * 2
  $p.AddArc($x, $y, $d, $d, 180, 90); $p.AddArc($x + $w - $d, $y, $d, $d, 270, 90)
  $p.AddArc($x + $w - $d, $y + $h - $d, $d, $d, 0, 90); $p.AddArc($x, $y + $h - $d, $d, $d, 90, 90)
  $p.CloseFigure(); $p
}

function New-TrayBitmap([string]$txt, [System.Drawing.Color]$col) {
  $bmp = New-Object System.Drawing.Bitmap 32, 32
  $g = [System.Drawing.Graphics]::FromImage($bmp)
  $g.SmoothingMode = 'AntiAlias'; $g.TextRenderingHint = 'AntiAlias'
  $g.Clear([System.Drawing.Color]::Transparent)
  $g.FillPath((New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(255, 27, 28, 34))), (New-RoundRect 0 0 32 32 7))
  $size = 19; if ($txt.Length -ge 3) { $size = 13 }
  $font = New-Object System.Drawing.Font('Segoe UI', $size, [System.Drawing.FontStyle]::Bold, [System.Drawing.GraphicsUnit]::Pixel)
  $sf = New-Object System.Drawing.StringFormat
  $sf.Alignment = 'Center'; $sf.LineAlignment = 'Center'
  $g.DrawString($txt, $font, (New-Object System.Drawing.SolidBrush $col), (New-Object System.Drawing.RectangleF(0, 1, 32, 32)), $sf)
  $g.Dispose(); $font.Dispose()
  $bmp
}

function Get-TrayState {
  $max = $null
  foreach ($r in $allRows) { if ($null -ne $r.Value -and ($null -eq $max -or $r.Value -gt $max)) { $max = $r.Value } }
  $txt = '-'; $col = [System.Drawing.Color]::White
  if ($null -ne $max) {
    $txt = '{0:0}' -f $max
    if ($max -ge 90) { $col = [System.Drawing.Color]::FromArgb(255, 239, 83, 80) }
    elseif ($max -ge 75) { $col = [System.Drawing.Color]::FromArgb(255, 255, 183, 77) }
  }
  @{ Text = $txt; Color = $col }
}

function Update-Tray {
  if ($Snapshot) { return }
  try {
    $st = Get-TrayState
    $key = $st.Text + '|' + $st.Color.ToArgb()
    if ($key -ne $script:trayKey) {
      $bmp = New-TrayBitmap $st.Text $st.Color
      $h = $bmp.GetHicon(); $bmp.Dispose()
      $tray.Icon = [System.Drawing.Icon]::FromHandle($h)
      if ($script:trayHandle -ne [IntPtr]::Zero) { [void][AIUsage.Native]::DestroyIcon($script:trayHandle) }
      $script:trayHandle = $h; $script:trayKey = $key
    }
    $tip = 'Claude ' + (Format-Pct $claude.Five.Value) + ' / ' + (Format-Pct $claude.Week.Value) + "`n" +
           'Codex ' + (Format-Pct $codex.Five.Value) + ' / ' + (Format-Pct $codex.Week.Value) + "`n(5h / week)"
    if ($tip.Length -gt 63) { $tip = $tip.Substring(0, 63) }
    $tray.Text = $tip
  } catch { Write-Log "tray: $($_.Exception.Message)" }
}

# ---- actions shared by the card menu and the tray menu ----
function New-Shortcut {
  $sh = New-Object -ComObject WScript.Shell
  $lnk = $sh.CreateShortcut($StartupLnk)
  $lnk.TargetPath = Join-Path $env:WINDIR 'System32\wscript.exe'
  $lnk.Arguments = '"' + (Join-Path $Dir 'Launch.vbs') + '"'
  $lnk.WorkingDirectory = $Dir
  $lnk.Description = 'AI Usage desktop widget'
  $lnk.Save()
}
function Save-Settings {
  if ($Snapshot) { return }
  try {
    @{ Left = $win.Left; Top = $win.Top; Topmost = $win.Topmost; Alerts = [bool]$settings.Alerts; AlertThresholds = $Thresholds
       Compact = [bool]$settings.Compact; ShowHistory = [bool]$settings.ShowHistory; Hidden = [bool]$settings.Hidden } |
      ConvertTo-Json | Set-Content -Path $SettingsPath -Encoding UTF8
  } catch {}
}
function Set-Layout {
  if ($settings.Compact) {
    $fullPanel.Visibility = 'Collapsed'; $compactPanel.Visibility = 'Visible'
    $card.Width = [double]::NaN; $card.Padding = New-Th 12 8 12 8; $card.CornerRadius = New-Object System.Windows.CornerRadius(12)
  } else {
    $fullPanel.Visibility = 'Visible'; $compactPanel.Visibility = 'Collapsed'
    $card.Width = 270; $card.Padding = New-Th 16 13 16 10; $card.CornerRadius = New-Object System.Windows.CornerRadius(16)
  }
  foreach ($r in $allRows) { Update-Spark $r }
}
function Update-All { Start-ClaudeFetch; $script:codexNewest = $null; Update-Codex }
function Switch-Visible {
  if ($win.IsVisible) { $win.Hide(); $settings.Hidden = $true } else { $win.Show(); $settings.Hidden = $false }
  Save-Settings
}
function Switch-Compact { $settings.Compact = -not [bool]$settings.Compact; Set-Layout; Save-Settings }
function Switch-History { $settings.ShowHistory = -not [bool]$settings.ShowHistory; Set-Layout; Save-Settings }
function Switch-Alerts  { $settings.Alerts = -not [bool]$settings.Alerts; Save-Settings }
function Switch-Topmost { $win.Topmost = -not $win.Topmost; Save-Settings }
function Switch-Startup {
  try { if (Test-Path $StartupLnk) { Remove-Item $StartupLnk -Force } else { New-Shortcut } }
  catch { Write-Log "startup: $($_.Exception.Message)" }
}
function Send-TestAlert { Show-Toast 'AI Usage test alert' 'Alerts are working. You will get one like this when a limit passes a threshold.' 'test' }
function Exit-Widget {
  if ($script:exiting) { return }
  $script:exiting = $true
  Save-Settings
  try { $timer.Stop() } catch {}
  try { $tray.Visible = $false; $tray.Dispose() } catch {}
  if ($script:trayHandle -ne [IntPtr]::Zero) { [void][AIUsage.Native]::DestroyIcon($script:trayHandle) }
  try { $win.Close() } catch {}
  $app.Shutdown()
}
$AlertsLabel = 'Alerts at ' + (($Thresholds | ForEach-Object { '{0:0}%' -f $_ }) -join ' / ') + ' and on reset'
$AboutLabel  = "AI Usage Widget v$Version"

# card (right-click) menu
$menu = New-Object System.Windows.Controls.ContextMenu
function New-MI([string]$header, [scriptblock]$action) {
  $m = New-Object System.Windows.Controls.MenuItem
  $m.Header = $header
  if ($action) { $m.Add_Click($action) } else { $m.IsEnabled = $false }
  [void]$menu.Items.Add($m); $m
}
function Add-Sep { [void]$menu.Items.Add((New-Object System.Windows.Controls.Separator)) }
$mCompact = New-MI 'Compact mode' { Switch-Compact }
$mHist    = New-MI 'Show history graphs' { Switch-History }
$null     = New-MI 'Hide to tray' { Switch-Visible }
Add-Sep
$null     = New-MI 'Refresh now' { Update-All }
$mAlerts  = New-MI $AlertsLabel { Switch-Alerts }
$null     = New-MI 'Send test alert' { Send-TestAlert }
$mTop     = New-MI 'Always on top' { Switch-Topmost }
$mStart   = New-MI 'Start with Windows' { Switch-Startup }
Add-Sep
$null     = New-MI $AboutLabel $null
$null     = New-MI 'Exit' { Exit-Widget }
$card.ContextMenu = $menu
$menu.Add_Opened({
  $mCompact.IsChecked = [bool]$settings.Compact; $mHist.IsChecked = [bool]$settings.ShowHistory
  $mAlerts.IsChecked = [bool]$settings.Alerts; $mTop.IsChecked = $win.Topmost; $mStart.IsChecked = Test-Path $StartupLnk
})

# tray menu
$tm = New-Object System.Windows.Forms.ContextMenuStrip
function New-TI([string]$text, [scriptblock]$action) {
  $i = New-Object System.Windows.Forms.ToolStripMenuItem $text
  if ($action) { $i.Add_Click($action) } else { $i.Enabled = $false }
  [void]$tm.Items.Add($i); $i
}
function Add-TSep { [void]$tm.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator)) }
$tShow    = New-TI 'Hide widget' { Switch-Visible }
$tCompact = New-TI 'Compact mode' { Switch-Compact }
$tHist    = New-TI 'Show history graphs' { Switch-History }
Add-TSep
$null     = New-TI 'Refresh now' { Update-All }
$tAlerts  = New-TI $AlertsLabel { Switch-Alerts }
$null     = New-TI 'Send test alert' { Send-TestAlert }
$tTop     = New-TI 'Always on top' { Switch-Topmost }
$tStart   = New-TI 'Start with Windows' { Switch-Startup }
Add-TSep
$null     = New-TI $AboutLabel $null
$null     = New-TI 'Exit' { Exit-Widget }
$tm.Add_Opening({
  if ($win.IsVisible) { $tShow.Text = 'Hide widget' } else { $tShow.Text = 'Show widget' }
  $tCompact.Checked = [bool]$settings.Compact; $tHist.Checked = [bool]$settings.ShowHistory
  $tAlerts.Checked = [bool]$settings.Alerts; $tTop.Checked = $win.Topmost; $tStart.Checked = Test-Path $StartupLnk
})
$tray.ContextMenuStrip = $tm
$tray.Add_MouseClick({ param($s, $e) if ($e.Button -eq [System.Windows.Forms.MouseButtons]::Left) { Switch-Visible } })

# drag anywhere to move; position is remembered
$card.Add_MouseLeftButtonDown({ try { $win.DragMove(); Save-Settings } catch {} })

# ---- position ----
$wa = [System.Windows.SystemParameters]::WorkArea
$vl = [System.Windows.SystemParameters]::VirtualScreenLeft; $vt = [System.Windows.SystemParameters]::VirtualScreenTop
$vw = [System.Windows.SystemParameters]::VirtualScreenWidth; $vh = [System.Windows.SystemParameters]::VirtualScreenHeight
$win.WindowStartupLocation = 'Manual'
if ($null -ne $settings.Left -and $settings.Left -ge $vl -and $settings.Left -lt ($vl + $vw - 60) -and
    $null -ne $settings.Top  -and $settings.Top  -ge $vt -and $settings.Top  -lt ($vt + $vh - 60)) {
  $win.Left = [double]$settings.Left; $win.Top = [double]$settings.Top
} else {
  $win.Left = $wa.Right - 310; $win.Top = $wa.Top + 20
}
$win.Topmost = [bool]$settings.Topmost

# ---- timers ----
$script:tick = 0
$timer = New-Object System.Windows.Threading.DispatcherTimer
$timer.Interval = [TimeSpan]::FromSeconds(1)
$timer.Add_Tick({
  try {
    $script:tick++
    Complete-ClaudeFetch
    if ($script:tick % $ClaudePollSec -eq 0) { Start-ClaudeFetch }
    if ($script:tick % $CodexPollSec -eq 0)  { Update-Codex }
    if ($script:tick % 15 -eq 0) {
      foreach ($r in $allRows) { Update-Timing $r }
      Test-Resets
      Update-Tray
    }
  } catch { Write-Log "tick: $($_.Exception.Message)" }
})
$win.Add_Closed({ Exit-Widget })

# ---- run ----
Import-History
try { Import-CodexBackfill } catch { Write-Log "backfill: $($_.Exception.Message)" }
Sort-History

$app = New-Object System.Windows.Application
$app.ShutdownMode = 'OnExplicitShutdown'
Set-Layout
if (-not $settings.Hidden -or $Snapshot) { $win.Show() }
if (-not $Snapshot) { Update-Tray; $tray.Visible = $true }
Update-All
$timer.Start()

if ($Snapshot) {
  $script:snapTimer = New-Object System.Windows.Threading.DispatcherTimer
  $script:snapTimer.Interval = [TimeSpan]::FromSeconds(6)
  $script:snapTimer.Add_Tick({
    $script:snapTimer.Stop()
    try {
      foreach ($r in $allRows) { Update-Timing $r }
      $win.UpdateLayout()
      $root = $win.Content
      $pw = [int](($root.ActualWidth + 20) * 2); $ph = [int](($root.ActualHeight + 20) * 2)
      $rtb = New-Object System.Windows.Media.Imaging.RenderTargetBitmap($pw, $ph, 192.0, 192.0, [System.Windows.Media.PixelFormats]::Pbgra32)
      $rtb.Render($root)
      $enc = New-Object System.Windows.Media.Imaging.PngBitmapEncoder
      $enc.Frames.Add([System.Windows.Media.Imaging.BitmapFrame]::Create([System.Windows.Media.Imaging.BitmapSource]$rtb))
      $fs = [System.IO.File]::Create($Snapshot); $enc.Save($fs); $fs.Dispose()
      $st = Get-TrayState
      $tb = New-TrayBitmap $st.Text $st.Color
      $tb.Save([IO.Path]::ChangeExtension($Snapshot, '.tray.png'), [System.Drawing.Imaging.ImageFormat]::Png); $tb.Dispose()
    } catch { Write-Log "snapshot: $($_.Exception.Message)" }
    Exit-Widget
  })
  $script:snapTimer.Start()
}

[void]$app.Run()
$http.Dispose()
$mutex.ReleaseMutex()
