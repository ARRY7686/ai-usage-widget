#requires -Version 5.1
# AI Usage desktop widget: Claude (plan limits via the OAuth usage endpoint Claude Code uses)
# and Codex (rate limits Codex writes into its local session logs). No installs needed.
#   -Snapshot <png> : render the widget to a PNG after data loads, then exit (debugging)
#   -TestAlert      : show a sample alert notification, then exit
param([string]$Snapshot, [switch]$TestAlert)
Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Net.Http, System.Drawing

$Dir           = Split-Path -Parent $MyInvocation.MyCommand.Path
$SettingsPath  = Join-Path $Dir 'settings.json'
$AlertPath     = Join-Path $Dir 'alerts.json'
$IconPath      = Join-Path $Dir 'icon.png'
$LogPath       = Join-Path $Dir 'widget.log'
$ClaudeCred    = Join-Path $env:USERPROFILE '.claude\.credentials.json'
$CodexSessions = Join-Path $env:USERPROFILE '.codex\sessions'
$StartupLnk    = Join-Path ([Environment]::GetFolderPath('Startup')) 'AI Usage Widget.lnk'
$AppId         = 'AIUsageWidget'
$ClaudePollSec = 120   # Claude API poll interval
$CodexPollSec  = 20    # Codex log re-read interval
$BarWidth      = 236
$ClaudeAccent  = '#FFD97757'
$CodexAccent   = '#FF4FB8A0'
$Amber         = '#FFFFB74D'
$Red           = '#FFEF5350'
$Dim           = '#80FFFFFF'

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

# ---- settings ----
$settings = @{ Left = $null; Top = $null; Topmost = $false; Alerts = $true; AlertThresholds = @(80, 95) }
if (Test-Path $SettingsPath) {
  try {
    $s = Get-Content $SettingsPath -Raw | ConvertFrom-Json
    foreach ($k in @($settings.Keys)) { if ($null -ne $s.$k) { $settings[$k] = $s.$k } }
  } catch {}
}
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
[xml]$xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="AI Usage" WindowStyle="None" AllowsTransparency="True" Background="Transparent"
        ResizeMode="NoResize" ShowInTaskbar="False" SizeToContent="WidthAndHeight"
        FontFamily="Segoe UI Variable Text, Segoe UI" UseLayoutRounding="True">
  <Border x:Name="Card" Margin="10" CornerRadius="16" Background="#EB1B1C22" BorderBrush="#2EFFFFFF"
          BorderThickness="1" Padding="16,13,16,10" Width="270">
    <Border.Effect><DropShadowEffect BlurRadius="16" ShadowDepth="2" Opacity="0.4"/></Border.Effect>
    <StackPanel>
      <DockPanel Margin="0,0,0,10">
        <TextBlock x:Name="Updated" DockPanel.Dock="Right" Foreground="#73FFFFFF" FontSize="10.5" VerticalAlignment="Center"/>
        <TextBlock Text="AI Usage" Foreground="#F2FFFFFF" FontSize="14" FontWeight="SemiBold"/>
      </DockPanel>
      <StackPanel x:Name="ClaudePanel"/>
      <Border Height="1" Background="#1AFFFFFF" Margin="0,6,0,10"/>
      <StackPanel x:Name="CodexPanel"/>
    </StackPanel>
  </Border>
</Window>
'@
$win = [Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader $xaml))
$card    = $win.FindName('Card')
$updated = $win.FindName('Updated')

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

  $reset = New-Object System.Windows.Controls.TextBlock
  $reset.FontSize = 10.5; $reset.Foreground = New-Brush $Dim; $reset.Margin = New-Th 0 2 0 0
  [void]$panel.Children.Add($reset)
  $pace = New-Object System.Windows.Controls.TextBlock
  $pace.FontSize = 10.5; $pace.Foreground = New-Brush $Dim; $pace.Margin = New-Th 0 0 0 6
  $pace.TextTrimming = 'CharacterEllipsis'
  [void]$panel.Children.Add($pace)
  @{ Label = $lbl; Pct = $pct; Fill = $fill; Marker = $marker; Reset = $reset; Pace = $pace
     Accent = $accent; Key = $key; Name = $name; WindowMin = $windowMin; Value = $null; ResetAt = $null }
}

function New-Section($panel, [string]$title, [string]$accent, [string]$key) {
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
  @{
    Status = $status; Title = $t
    Five   = New-Row $panel 'Session (5h)' $accent "$key-five" "$title session" 300
    Week   = New-Row $panel 'Weekly' $accent "$key-week" "$title weekly" 10080
  }
}

$claude = New-Section ($win.FindName('ClaudePanel')) 'Claude' $ClaudeAccent 'claude'
$codex  = New-Section ($win.FindName('CodexPanel'))  'Codex'  $CodexAccent 'codex'
$allRows = @($claude.Five, $claude.Week, $codex.Five, $codex.Week)

# ---- pace forecast ----
# Average burn rate since the window opened (window start = reset time - window length),
# extrapolated to the reset. Returns @{ Text; Color; Short } or $null.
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
  $minsToFull = (100.0 - $p) / $rate
  if ($minsToFull -lt $left) {
    $hit = $now.AddMinutes($minsToFull)
    $early = [TimeSpan]::FromMinutes($left - $minsToFull)
    $color = $Amber
    if ($minsToFull -lt 60) { $color = $Red }
    $txt = 'pace: runs out ~' + (Format-When $hit) + ', ' + (Format-Span $early) + ' early'
    return @{ Text = $txt; Color = $color; Short = 'On pace to run out ~' + (Format-When $hit) + '.' }
  }
  $proj = [Math]::Min(100.0, $p * $len / $elapsed)
  $txt = 'pace: ~{0:0}% by reset' -f $proj
  return @{ Text = $txt; Color = $Dim; Short = ('On pace for ~{0:0}% by reset.' -f $proj) }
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
  if ($pace) { $row.Pace.Text = $pace.Text; $row.Pace.Foreground = New-Brush $pace.Color; $row.Pace.Visibility = 'Visible' }
  else { $row.Pace.Text = ''; $row.Pace.Visibility = 'Collapsed' }
}

function Set-Row($row, $pct, $resetAt) {
  $row.ResetAt = $resetAt
  if ($null -eq $pct) { $row.Value = $null; $row.Pct.Text = '-'; $row.Fill.Width = 0; Update-Timing $row; return }
  $p = [Math]::Max(0.0, [Math]::Min(100.0, [double]$pct))
  $row.Value = $p
  $row.Pct.Text = ('{0:0}%' -f $p)
  $row.Fill.Width = [Math]::Max(0.0, $BarWidth * $p / 100.0)
  $color = $row.Accent
  if ($p -ge 90) { $color = $Red } elseif ($p -ge 75) { $color = $Amber }
  $row.Fill.Background = New-Brush $color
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
  if ($st -and [Math]::Abs(([DateTimeOffset]::Parse($st.Reset) - $row.ResetAt).TotalMinutes) -gt 10) { $st = $null }  # a new window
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
    [void]$req.Headers.TryAddWithoutValidation('User-Agent', 'ai-usage-widget/1.0')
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
      if ($lim.window_minutes) { $row.WindowMin = [double]$lim.window_minutes }
      $ra = $null
      if ($lim.resets_at) { $ra = [DateTimeOffset]::FromUnixTimeSeconds([int64]$lim.resets_at).ToLocalTime() }
      $u = $lim.used_percent
      if ($ra -and $ra -lt $now) { $u = 0 }   # window rolled over since the last Codex call
      Set-Row $row $u $ra
    }
    $codex.Status.Text = 'as of ' + (Format-Span ($now - $d.At)) + ' ago'
  } catch {
    $codex.Status.Text = 'read error'
    Write-Log "codex: $($_.Exception.Message)"
  }
}

# ---- context menu ----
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
    @{ Left = $win.Left; Top = $win.Top; Topmost = $win.Topmost; Alerts = [bool]$settings.Alerts; AlertThresholds = $Thresholds } |
      ConvertTo-Json | Set-Content -Path $SettingsPath -Encoding UTF8
  } catch {}
}
function Update-All { Start-ClaudeFetch; $script:codexNewest = $null; Update-Codex }

$menu = New-Object System.Windows.Controls.ContextMenu
$miRefresh = New-Object System.Windows.Controls.MenuItem; $miRefresh.Header = 'Refresh now'
$miAlerts  = New-Object System.Windows.Controls.MenuItem; $miAlerts.IsCheckable = $true
$miAlerts.Header = 'Alerts at ' + (($Thresholds | ForEach-Object { '{0:0}%' -f $_ }) -join ' / ') + ' and on reset'
$miTestAl  = New-Object System.Windows.Controls.MenuItem; $miTestAl.Header = 'Send test alert'
$miTop     = New-Object System.Windows.Controls.MenuItem; $miTop.Header = 'Always on top'; $miTop.IsCheckable = $true
$miStart   = New-Object System.Windows.Controls.MenuItem; $miStart.Header = 'Start with Windows'; $miStart.IsCheckable = $true
$miExit    = New-Object System.Windows.Controls.MenuItem; $miExit.Header = 'Exit'
foreach ($m in $miRefresh, $miAlerts, $miTestAl, $miTop, $miStart) { [void]$menu.Items.Add($m) }
[void]$menu.Items.Add((New-Object System.Windows.Controls.Separator))
[void]$menu.Items.Add($miExit)
$card.ContextMenu = $menu

$miRefresh.Add_Click({ Update-All })
$miAlerts.Add_Click({ $settings.Alerts = $miAlerts.IsChecked; Save-Settings })
$miTestAl.Add_Click({ Show-Toast 'AI Usage test alert' 'Alerts are working. You will get one like this when a limit passes a threshold.' 'test' })
$miTop.Add_Click({ $win.Topmost = $miTop.IsChecked; Save-Settings })
$miStart.Add_Click({
  try { if ($miStart.IsChecked) { New-Shortcut } elseif (Test-Path $StartupLnk) { Remove-Item $StartupLnk -Force } }
  catch { Write-Log "startup: $($_.Exception.Message)" }
  $miStart.IsChecked = Test-Path $StartupLnk
})
$miExit.Add_Click({ $win.Close() })
$menu.Add_Opened({
  $miStart.IsChecked = Test-Path $StartupLnk; $miTop.IsChecked = $win.Topmost; $miAlerts.IsChecked = [bool]$settings.Alerts
})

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
    }
  } catch { Write-Log "tick: $($_.Exception.Message)" }
})

$win.Add_ContentRendered({
  Update-All; $timer.Start()
  if ($Snapshot) {
    $script:snapTimer = New-Object System.Windows.Threading.DispatcherTimer
    $script:snapTimer.Interval = [TimeSpan]::FromSeconds(6)
    $script:snapTimer.Add_Tick({
      $script:snapTimer.Stop()
      $root = $win.Content
      $pw = [int](($root.ActualWidth + 20) * 2); $ph = [int](($root.ActualHeight + 20) * 2)
      $rtb = New-Object System.Windows.Media.Imaging.RenderTargetBitmap($pw, $ph, 192.0, 192.0, [System.Windows.Media.PixelFormats]::Pbgra32)
      $rtb.Render($root)
      $enc = New-Object System.Windows.Media.Imaging.PngBitmapEncoder
      $enc.Frames.Add([System.Windows.Media.Imaging.BitmapFrame]::Create([System.Windows.Media.Imaging.BitmapSource]$rtb))
      $fs = [System.IO.File]::Create($Snapshot); $enc.Save($fs); $fs.Dispose()
      $win.Close()
    })
    $script:snapTimer.Start()
  }
})
$win.Add_Closing({ Save-Settings; $timer.Stop() })

[void]$win.ShowDialog()
$http.Dispose()
$mutex.ReleaseMutex()
