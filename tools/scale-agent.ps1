<#
  SRTP scale agent.

  Reads the floor scales over serial and posts their weight to the production
  tracker. Runs as a scheduled task at boot on the factory laptop. Nothing is
  installed: SerialPort and Invoke-RestMethod are built into Windows.

  THE AGENT IS DELIBERATELY DUMB. It reads, parses, takes a median and posts.
  Gaylord segmentation, lb/ft and every other derived number happen in the
  backend, because this is the half nobody can debug without walking out to the
  machine. Logic put here is logic that needs a trip to change.

  Usage:
    .\scale-agent.ps1                     run against scale-agent.config.json
    .\scale-agent.ps1 -ListPorts          show COM ports and their FTDI serials
    .\scale-agent.ps1 -DryRun             print what it would post, post nothing
    .\scale-agent.ps1 -Replay cap.txt -ReplayScale liner -DryRun
                                          replay a capture, no hardware needed
    .\scale-agent.ps1 -Install            register the scheduled task
#>

param(
  [string]$Config      = (Join-Path $PSScriptRoot 'scale-agent.config.json'),
  [string]$Replay,
  [string]$ReplayScale = 'liner',
  # The LP7510A streams about 12.5 frames a second. A replay has to advance a
  # simulated clock at that rate: fed as fast as the disk allows, every frame
  # would land inside one window and the median would be taken across the whole
  # run instead of across three seconds of it.
  [double]$ReplayHz    = 12.5,
  [switch]$DryRun,
  [switch]$Once,
  [switch]$Install,
  [switch]$ListPorts
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'scale-parse.ps1')   # Convert-ScaleFrame

# Every time-dependent decision goes through this, so a replay can drive the
# agent off a simulated clock. Live, it is just Get-Date.
$script:SimNow = $null
function Get-Now { if ($script:SimNow) { return $script:SimNow } else { return Get-Date } }

# --------------------------------------------------------------------- log --
# A local log is the only way to find out why the agent stopped, because that
# machine is not reachable from anywhere else.
$script:LogPath = Join-Path $PSScriptRoot 'scale-agent.log'
function Write-AgentLog {
  param([string]$Message, [string]$Level = 'INFO')
  $line = '{0}  {1,-5}  {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
  $colour = switch ($Level) { 'ERROR' { 'Red' } 'WARN' { 'Yellow' } default { 'Gray' } }
  Write-Host $line -ForegroundColor $colour
  try {
    Add-Content -Path $script:LogPath -Value $line -Encoding UTF8
    # Keep the log bounded on a machine nobody tidies.
    if ((Get-Item $script:LogPath).Length -gt 5MB) {
      Move-Item $script:LogPath ($script:LogPath + '.1') -Force
    }
  } catch { }
}

# ------------------------------------------------------------------ config --
function Read-AgentConfig {
  param([string]$Path)
  if (-not (Test-Path $Path)) {
    throw "No config at $Path. Copy scale-agent.config.example.json to scale-agent.config.json and fill it in."
  }
  $c = Get-Content $Path -Raw | ConvertFrom-Json
  foreach ($req in 'apiUrl', 'apiKey', 'deviceKey') {
    if (-not $c.$req) { throw "Config is missing '$req'." }
  }
  if (-not $c.changeLb)         { $c | Add-Member changeLb 5 -Force }
  if (-not $c.heartbeatSeconds) { $c | Add-Member heartbeatSeconds 30 -Force }
  if (-not $c.windowSeconds)    { $c | Add-Member windowSeconds 3 -Force }
  if (-not $c.settledSpreadLb)  { $c | Add-Member settledSpreadLb 10 -Force }
  return $c
}

# ------------------------------------------------------------------- ports --
# COM numbers are not stable. Windows can renumber adapters after a reboot, and
# with three scales on one laptop that silently attributes the backer's weight
# to the liner - every number still plausible, every number wrong. FTDI chips
# carry a unique serial, so the config pins a scale to a SERIAL and the port is
# looked up fresh each time.
function Get-SerialPortMap {
  $map = @{}
  try {
    Get-CimInstance Win32_PnPEntity -ErrorAction Stop |
      Where-Object { $_.Name -match '\((COM\d+)\)' } |
      ForEach-Object {
        $port = $Matches[1]
        # FTDIBUS\VID_0403+PID_6001+A50285BIA\0000  ->  A50285BIA
        if ($_.DeviceID -match '\+([A-Z0-9]+)A?\\') { $map[$Matches[1]] = $port }
        $map[('PORT:' + $port)] = $port
      }
  } catch {
    Write-AgentLog "Could not read the device list: $($_.Exception.Message)" 'WARN'
  }
  return $map
}

<#
  What this agent reports is "adapter A94RUT07A reads 56 lb" - never "the liner
  reads 56 lb". Which extruder an adapter feeds is decided in the tracker, where
  somebody can see the weight move and say what it is. That means a new scale is
  plug-and-play: it appears in Admin with a live reading, waiting to be named.

  With no "scales" list in the config, every adapter that has a hardware serial
  is picked up automatically. Ports without one - the Intel AMT console is the
  usual example - are left alone, since they are not scales.
#>
function Get-ScaleFeeds {
  param($Cfg)
  $found = @()
  try {
    Get-CimInstance Win32_PnPEntity -ErrorAction Stop |
      Where-Object { $_.Name -match '\((COM\d+)\)' } |
      ForEach-Object {
        $port = $Matches[1]
        $serial = ''
        if ($_.DeviceID -match '\+([A-Z0-9]+)A?\\') { $serial = $Matches[1] }
        $found += [pscustomobject]@{ Port = $port; Serial = $serial; Name = $_.Name }
      }
  } catch { }

  $listed = @($Cfg.scales)
  if ($listed.Count -and $listed[0]) {
    # An explicit list still works, for a machine where auto-discovery picks up
    # something it should not.
    return @($listed | ForEach-Object {
      $want = $_
      $hit = $found | Where-Object { ($want.serial -and $_.Serial -eq $want.serial) -or
                                     (-not $want.serial -and $_.Port -eq $want.port) } | Select-Object -First 1
      $ser = if ($want.serial) { $want.serial } elseif ($hit -and $hit.Serial) { $hit.Serial } else { 'port:' + $want.port }
      [pscustomobject]@{
        scale  = $ser                                     # the key everything is tracked by
        serial = $ser
        port   = if ($hit) { $hit.Port } else { $want.port }
        baud   = if ($want.baud) { [int]$want.baud } else { 9600 }
        name   = if ($hit) { $hit.Name } else { '' }
      }
    })
  }

  return @($found | Where-Object { $_.Serial } | ForEach-Object {
    [pscustomobject]@{ scale = $_.Serial; serial = $_.Serial; port = $_.Port; baud = 9600; name = $_.Name }
  })
}

function Get-ScaleBaud {
  param($ScaleCfg)
  if ($ScaleCfg.baud) { return [int]$ScaleCfg.baud }
  return 9600
}

function Resolve-ScalePort {
  param($ScaleCfg, $PortMap)
  if ($ScaleCfg.serial -and $PortMap.ContainsKey($ScaleCfg.serial)) {
    return $PortMap[$ScaleCfg.serial]
  }
  if ($ScaleCfg.serial) {
    # Falling back to a fixed COM number is allowed, but it is exactly the
    # configuration that can silently swap two scales, so say so every time.
    Write-AgentLog "Scale '$($ScaleCfg.scale)': adapter serial $($ScaleCfg.serial) not found, falling back to $($ScaleCfg.port)" 'WARN'
  }
  return $ScaleCfg.port
}

function Open-ScalePort {
  param($ScaleCfg, $PortMap)
  $p = Resolve-ScalePort -ScaleCfg $ScaleCfg -PortMap $PortMap
  $sp = New-Object System.IO.Ports.SerialPort $p, (Get-ScaleBaud $ScaleCfg), 'None', 8, 'One'
  $sp.ReadTimeout = 500
  # Some adapters hold the line low until these are asserted, and you get silence.
  $sp.DtrEnable = $true
  $sp.RtsEnable = $true
  $sp.Open()
  return $sp
}

# ------------------------------------------------------------------ window --
# Frames are kept for a few seconds and reduced to a MEDIAN, not taken one at a
# time. A 'stable' frame only means "not in motion" - on the real scale the
# stable readings still spanned 12 lb with a load settling on it.
function New-ScaleWindow {
  @{ Frames = New-Object System.Collections.ArrayList; LastPostLb = $null; LastPostAt = $null }
}

function Add-ScaleFrame {
  param($Window, $Parsed, [double]$WindowSeconds)
  if (-not $Parsed.Ok -or $null -eq $Parsed.Value) { return }
  $null = $Window.Frames.Add([pscustomobject]@{
    At = Get-Now; Lb = [double]$Parsed.Value; Stable = $Parsed.Stable; Net = $Parsed.Net
  })
  $cut = (Get-Now).AddSeconds(-$WindowSeconds)
  while ($Window.Frames.Count -gt 0 -and $Window.Frames[0].At -lt $cut) { $Window.Frames.RemoveAt(0) }
}

function Get-WindowReading {
  param($Window, [double]$SettledSpreadLb = 10)
  if ($Window.Frames.Count -eq 0) { return $null }
  # Prefer settled frames; fall back to all of them so a scale in constant
  # motion still reports rather than looking dead.
  $use = @($Window.Frames | Where-Object { $_.Stable })
  $stable = $true
  if ($use.Count -eq 0) { $use = @($Window.Frames); $stable = $false }

  $vals = @($use | ForEach-Object { $_.Lb } | Sort-Object)
  if ($vals.Count % 2) {
    $median = $vals[[int][math]::Floor($vals.Count / 2)]
  } else {
    $median = ($vals[$vals.Count / 2 - 1] + $vals[$vals.Count / 2]) / 2
  }

  $spread = [math]::Round([double]($vals[-1] - $vals[0]), 2)

  # A window can be full of frames that each said ST and still not be a settled
  # weight: while a load goes on or comes off, or a gaylord is swapped, the window
  # straddles the step and the median lands halfway up it, measuring nothing. The
  # frames disagreeing by more than a settled scale ever should is the tell, so
  # the reading is posted but marked unstable rather than passed off as fact.
  if ($spread -gt $SettledSpreadLb) { $stable = $false }

  [pscustomobject]@{
    Lb     = [math]::Round([double]$median, 2)
    Stable = $stable
    Net    = [bool](@($use | Where-Object { $_.Net }).Count)
    Spread = $spread
    N      = $vals.Count
  }
}

function Test-ShouldPost {
  param($Window, $Reading, $Cfg)
  if ($null -eq $Reading) { return $false }
  if ($null -eq $Window.LastPostAt) { return $true }
  if ([math]::Abs($Reading.Lb - $Window.LastPostLb) -ge [double]$Cfg.changeLb) { return $true }
  # The heartbeat is not decoration: it is the only thing that tells a scale
  # sitting at a steady weight apart from an agent that has died.
  if (((Get-Now) - $Window.LastPostAt).TotalSeconds -ge [double]$Cfg.heartbeatSeconds) { return $true }
  return $false
}

function New-Sample {
  param([string]$Scale, $Reading)
  @{ serial = $Scale; lb = $Reading.Lb; stable = $Reading.Stable; net = $Reading.Net
     spread = $Reading.Spread; n = $Reading.N
     at = (Get-Now).ToUniversalTime().ToString('o') }
}

# -------------------------------------------------------------------- post --
function Send-Samples {
  param($Cfg, $Samples)
  if ($Samples.Count -eq 0) { return $null }
  $body = @{ p_device_key = $Cfg.deviceKey; p_samples = $Samples } | ConvertTo-Json -Depth 6 -Compress
  $headers = @{
    'apikey'        = $Cfg.apiKey
    'Authorization' = 'Bearer ' + $Cfg.apiKey
    'Content-Type'  = 'application/json'
  }
  return Invoke-RestMethod -Method Post -Uri $Cfg.apiUrl -Headers $headers -Body $body -TimeoutSec 20
}

# ----------------------------------------------------------------- install --
function Stop-StrayAgents {
  <#
    A COM port opens exactly once. A leftover test window still holding it means
    the service starts, finds the port taken and has nothing to do - which looks
    like "the scale is broken" and is not. So clear the field before installing.
    $PID is excluded: this very process was started from the same script.
  #>
  try { Stop-ScheduledTask -TaskName 'SRTP Scale Agent' -ErrorAction SilentlyContinue } catch { }
  $stray = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
    Where-Object { $_.ProcessId -ne $PID -and $_.CommandLine -and $_.CommandLine -like '*scale-agent.ps1*' })
  foreach ($p in $stray) {
    try {
      Stop-Process -Id $p.ProcessId -Force -ErrorAction Stop
      Write-AgentLog "Closed a leftover agent (PID $($p.ProcessId)) that was holding the port."
    } catch {
      Write-AgentLog "Could not close PID $($p.ProcessId): $($_.Exception.Message)" 'WARN'
    }
  }
  if ($stray.Count) { Start-Sleep -Seconds 2 }   # let Windows release the handle
}

function Install-AgentTask {
  Stop-StrayAgents
  $ps  = (Get-Command powershell.exe).Source
  $arg = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}"' -f $PSCommandPath
  $act = New-ScheduledTaskAction -Execute $ps -Argument $arg -WorkingDirectory $PSScriptRoot
  $trg = New-ScheduledTaskTrigger -AtStartup
  # RestartCount matters: a USB hiccup or a reboot of the indicator must not
  # leave the agent dead until somebody notices weeks of missing weights.
  $set = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
           -StartWhenAvailable -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1) `
           -ExecutionTimeLimit ([TimeSpan]::Zero)
  Register-ScheduledTask -TaskName 'SRTP Scale Agent' -Action $act -Trigger $trg -Settings $set `
    -RunLevel Highest -User 'SYSTEM' -Force | Out-Null
  Write-AgentLog "Scheduled task 'SRTP Scale Agent' registered - runs at startup as SYSTEM."
  Write-AgentLog "Start it now with:  Start-ScheduledTask -TaskName 'SRTP Scale Agent'"
}

# -------------------------------------------------------------------- main --
if ($ListPorts) {
  # Every COM port is listed whether or not a serial could be read off it. If the
  # serial does not parse on some adapter, showing nothing would leave somebody
  # standing at the machine with no way forward; the port alone still works.
  $rows = @()
  try {
    Get-CimInstance Win32_PnPEntity -ErrorAction Stop |
      Where-Object { $_.Name -match '\((COM\d+)\)' } |
      ForEach-Object {
        $port = $Matches[1]
        $serial = ''
        if ($_.DeviceID -match '\+([A-Z0-9]+)A?\\') { $serial = $Matches[1] }
        $rows += [pscustomobject]@{ Port = $port; Serial = $serial; Name = $_.Name }
      }
  } catch {
    Write-Host "  Could not read the device list: $($_.Exception.Message)" -ForegroundColor Red
  }

  Write-Host ""
  if (-not $rows.Count) {
    Write-Host "  No COM ports at all." -ForegroundColor Yellow
    Write-Host ""
    Write-Host "  The USB-to-serial adapter is not installed. Open Device Manager and look"
    Write-Host "  under 'Ports (COM & LPT)'. A yellow warning triangle means the driver did"
    Write-Host "  not install - get the FTDI VCP driver from ftdichip.com."
    Write-Host ""
    return
  }

  Write-Host "  Port    Adapter serial          Device" -ForegroundColor Cyan
  Write-Host "  ------  ---------------------   ------" -ForegroundColor Cyan
  $rows | Sort-Object Port | ForEach-Object {
    $s = if ($_.Serial) { $_.Serial } else { '(none found)' }
    Write-Host ('  {0,-6}  {1,-21}   {2}' -f $_.Port, $s, $_.Name)
  }
  Write-Host ""
  Write-Host "  Put the serial in scale-agent.config.json. Pinning to the serial is what" -ForegroundColor Yellow
  Write-Host "  stops two scales swapping when Windows renumbers the COM ports." -ForegroundColor Yellow
  Write-Host "  If no serial showed for your adapter, leave 'serial' blank and set 'port'." -ForegroundColor Yellow
  Write-Host ""
  Write-Host "  Not sure which port is the scale? Unplug its adapter, run this again, and" -ForegroundColor Yellow
  Write-Host "  see which line disappeared." -ForegroundColor Yellow
  Write-Host ""
  return
}

if ($Install) { Install-AgentTask; return }

$cfg   = Read-AgentConfig -Path $Config
$feeds = Get-ScaleFeeds -Cfg $cfg
$dry   = if ($DryRun) { ', DRY RUN' } else { '' }
Write-AgentLog "Starting. $(@($feeds).Count) adapter(s), change >= $($cfg.changeLb) lb, heartbeat $($cfg.heartbeatSeconds)s$dry"
foreach ($f in $feeds) { Write-AgentLog "  $($f.serial) on $($f.port)  $($f.name)" }

$windows = @{}
$ports   = @{}
$buffers = @{}
$lastFrameAt = @{}   # last frame that PARSED
$lastByteAt  = @{}   # last byte of any kind - garbage counts
$lastRaw     = @{}   # a sample of it, for when those two disagree
$postCount   = @{}
$mutedWarned = @{}

# State is created per adapter and has to exist before that adapter is read, so
# a scale plugged in while the agent is already running gets it too.
function Initialize-FeedState {
  param($Feed)
  if ($windows.ContainsKey($Feed.scale)) { return }
  $windows[$Feed.scale]     = New-ScaleWindow
  $buffers[$Feed.scale]     = ''
  $ports[$Feed.scale]       = $null
  $lastFrameAt[$Feed.scale] = $null
  $lastByteAt[$Feed.scale]  = $null
  $lastRaw[$Feed.scale]     = ''
  $postCount[$Feed.scale]   = 0
  $mutedWarned[$Feed.scale] = $false
}

if ($Replay) {
  # Replaying a capture exercises the whole pipeline - parse, window, median,
  # change detection, post - with no hardware and no trip to the floor.
  if (-not (Test-Path $Replay)) { throw "No such capture: $Replay" }
  $windows[$ReplayScale] = New-ScaleWindow
  $lines = Get-Content $Replay
  $step  = [TimeSpan]::FromSeconds(1.0 / $ReplayHz)
  $script:SimNow = Get-Date
  $t0 = $script:SimNow
  Write-AgentLog ("Replaying {0} frames from {1} as scale '{2}' at {3} Hz ({4:N0}s of line time)" -f `
    $lines.Count, (Split-Path $Replay -Leaf), $ReplayScale, $ReplayHz, ($lines.Count / $ReplayHz))
  $posts = 0
  foreach ($line in $lines) {
    $script:SimNow = $script:SimNow.Add($step)
    Add-ScaleFrame -Window $windows[$ReplayScale] -Parsed (Convert-ScaleFrame -Line $line) -WindowSeconds $cfg.windowSeconds
    $r = Get-WindowReading -Window $windows[$ReplayScale] -SettledSpreadLb $cfg.settledSpreadLb
    if (Test-ShouldPost -Window $windows[$ReplayScale] -Reading $r -Cfg $cfg) {
      $sample = New-Sample -Scale $ReplayScale -Reading $r
      if ($DryRun) {
        Write-AgentLog ("POST (dry) t+{0,5:N1}s  {1} = {2} lb  stable={3} spread={4} n={5}" -f `
          ($script:SimNow - $t0).TotalSeconds, $ReplayScale, $r.Lb, $r.Stable, $r.Spread, $r.N)
      } else {
        $null = Send-Samples -Cfg $cfg -Samples @($sample)
      }
      $windows[$ReplayScale].LastPostLb = $r.Lb
      $windows[$ReplayScale].LastPostAt = Get-Now
      $posts++
    }
  }
  Write-AgentLog "Replay done: $($lines.Count) frames in, $posts post(s) out."
  return
}

$portMap = Get-SerialPortMap
foreach ($s in $feeds) {
  Initialize-FeedState -Feed $s
  try {
    $ports[$s.scale] = Open-ScalePort -ScaleCfg $s -PortMap $portMap
    Write-AgentLog "Scale '$($s.scale)' listening on $($ports[$s.scale].PortName)"
  } catch {
    $ports[$s.scale] = $null
    $msg = $_.Exception.Message
    Write-AgentLog "Scale '$($s.scale)': could not open its port - $msg" 'ERROR'
    # A serial port opens once. "Access is denied" almost always means another
    # copy of the agent, or a capture window, still has it - which is not
    # obvious from the wording, so say it plainly.
    if ($msg -match 'denied') {
      Write-AgentLog "  Something else already has that port open. Close any other agent or" 'ERROR'
      Write-AgentLog "  capture windows, then start this again. Only one may hold a COM port." 'ERROR'
    }
  }
}
if (@($ports.Values | Where-Object { $_ }).Count -eq 0) {
  # Deliberately NOT fatal. The reconnect loop below retries every 10 seconds, so
  # an agent that starts while something else holds the port picks it up as soon
  # as that clears instead of dying and waiting for someone to notice.
  Write-AgentLog "No ports opened yet - will keep retrying every 10 seconds." 'WARN'
}

<#
  Silence used to mean two completely different things: "everything is fine, the
  weight has not changed" and "the port is open but the scale is not sending a
  byte". Both looked identical in the log, which is the worst possible property
  for the one file somebody reads when they are standing at the machine.

  So: say when the first weight lands, warn when a port is open but mute, and
  print a summary now and then so a healthy agent still proves it is alive.
#>
$startedAt    = Get-Date
$lastSummary  = Get-Date
$lastReopen   = Get-Date
while ($true) {
  foreach ($s in $feeds) {
    $sp = $ports[$s.scale]
    if ($null -eq $sp -or -not $sp.IsOpen) { continue }
    try {
      if ($sp.BytesToRead -gt 0) {
        $chunk = $sp.ReadExisting()
        if ($chunk.Length) {
          # Bytes arriving and frames parsing are different facts. Tracking only
          # the second made a garbled line look identical to a silent one.
          $lastByteAt[$s.scale] = Get-Date
          $lastRaw[$s.scale] = $chunk
        }
        $buffers[$s.scale] += $chunk
        # Frames are CRLF delimited. KEEP the trailing fragment - the next read
        # completes it. Parsing half a frame is how a 158 becomes a 15.
        $parts = $buffers[$s.scale] -split "`r`n"
        $buffers[$s.scale] = $parts[-1]
        for ($i = 0; $i -lt $parts.Count - 1; $i++) {
          $parsed = Convert-ScaleFrame -Line $parts[$i]
          if ($parsed.Ok) {
            if ($null -eq $lastFrameAt[$s.scale]) {
              Write-AgentLog "Scale '$($s.scale)': first frame received - $($parts[$i].Trim())"
            }
            $lastFrameAt[$s.scale] = Get-Date
            $mutedWarned[$s.scale] = $false
          }
          Add-ScaleFrame -Window $windows[$s.scale] -Parsed $parsed -WindowSeconds $cfg.windowSeconds
        }
      }
    } catch {
      Write-AgentLog "Scale '$($s.scale)': read failed - $($_.Exception.Message)" 'WARN'
      try { $sp.Close() } catch { }
      $ports[$s.scale] = $null
    }
  }

  $due = @()
  foreach ($s in $feeds) {
    $w = $windows[$s.scale]
    $r = Get-WindowReading -Window $w -SettledSpreadLb $cfg.settledSpreadLb
    if (Test-ShouldPost -Window $w -Reading $r -Cfg $cfg) {
      $due += New-Sample -Scale $s.scale -Reading $r
      $w.LastPostLb = $r.Lb
      $w.LastPostAt = Get-Now
    }
  }

  if ($due.Count) {
    if ($DryRun) {
      # A sample carries 'serial', not 'scale' - reading the old field printed a
      # blank where the adapter should be, which is the one thing a dry run is
      # for when more than one scale is connected.
      $due | ForEach-Object { Write-AgentLog ("POST (dry) {0} = {1} lb  stable={2} spread={3}" -f $_.serial, $_.lb, $_.stable, $_.spread) }
    } else {
      try {
        $res = Send-Samples -Cfg $cfg -Samples $due
        foreach ($d in $due) {
          if ($postCount[$d.scale] -eq 0) {
            Write-AgentLog "Scale '$($d.scale)': FIRST WEIGHT POSTED - $($d.lb) lb. It is working."
          }
          $postCount[$d.scale] = $postCount[$d.scale] + 1
        }
        if ($res.rejected -and @($res.rejected).Count) {
          Write-AgentLog ("Server rejected: " + ($res.rejected | ConvertTo-Json -Compress)) 'WARN'
        }
      } catch {
        # A failed post is DROPPED, not queued. The backend only ever uses the
        # latest value, so replaying stale weights after an outage would be
        # worse than the gap - and the gap shows on the dashboard as a stale
        # scale, which is the truth.
        Write-AgentLog "Post failed: $($_.Exception.Message)" 'WARN'
      }
    }
  }

  # An open port that never says anything is the failure this agent used to
  # report by staying quiet. Name it instead, with the thing to go and check.
  foreach ($s in $feeds) {
    $sp = $ports[$s.scale]
    if ($null -eq $sp -or -not $sp.IsOpen) { continue }
    if ($mutedWarned[$s.scale]) { continue }
    $since = if ($lastFrameAt[$s.scale]) { $lastFrameAt[$s.scale] } else { $startedAt }
    if (((Get-Date) - $since).TotalSeconds -ge 30) {
      $mutedWarned[$s.scale] = $true

      # Bytes must have arrived RECENTLY, not merely at some point since start.
      # Testing only "has a byte ever arrived" reported a line that had gone
      # quiet as a line full of unparseable noise, and printed a perfectly valid
      # frame from two minutes earlier as the evidence for it.
      $bytesRecent = $lastByteAt[$s.scale] -and ((Get-Date) - $lastByteAt[$s.scale]).TotalSeconds -lt 30
      if ($bytesRecent) {
        # Bytes ARE arriving, they just do not parse. Completely different fault,
        # and the raw text is the evidence that identifies it.
        $raw = $lastRaw[$s.scale]
        $hex = (($raw.ToCharArray() | Select-Object -First 24 | ForEach-Object { '{0:X2}' -f [int]$_ }) -join ' ')
        $vis = ($raw -replace '[^\x20-\x7E]', '.')
        if ($vis.Length -gt 60) { $vis = $vis.Substring(0, 60) }
        Write-AgentLog "Scale '$($s.scale)': data IS arriving on $($sp.PortName) but none of it parses." 'WARN'
        Write-AgentLog "  Expected:  ST,GS,+   123lb" 'WARN'
        Write-AgentLog "  Got:       $vis" 'WARN'
        Write-AgentLog "  Hex:       $hex" 'WARN'
        Write-AgentLog "  Readable but wrong shape means the indicator is in the wrong output" 'WARN'
        Write-AgentLog "  mode (C18 should be 4). Unreadable symbols mean the speed is wrong" 'WARN'
        Write-AgentLog "  (C19 should be 3 for 9600). Send these lines to Claude." 'WARN'
      } else {
        Write-AgentLog "Scale '$($s.scale)': port $($sp.PortName) is OPEN but NOT ONE BYTE has arrived for 30s." 'WARN'
        Write-AgentLog "  The adapter and driver are fine - the port opened. Nothing is coming" 'WARN'
        Write-AgentLog "  down the wire at all, which points at the cable or the indicator," 'WARN'
        Write-AgentLog "  not at the settings: a wrong C18 or C19 still produces bytes." 'WARN'
        Write-AgentLog "  Try the adapter plugged straight into the indicator, no extension." 'WARN'
      }
    }
  }

  # A healthy agent should still prove it is alive in the log, not only in the
  # database - the log is what somebody reads when standing at the machine.
  if (((Get-Date) - $lastSummary).TotalMinutes -ge 5) {
    $lastSummary = Get-Date
    foreach ($s in $feeds) {
      $age = if ($lastFrameAt[$s.scale]) { [int]((Get-Date) - $lastFrameAt[$s.scale]).TotalSeconds } else { $null }
      $last = if ($windows[$s.scale].LastPostLb -ne $null) { "$($windows[$s.scale].LastPostLb) lb" } else { 'none' }
      Write-AgentLog ("Scale '{0}': {1} post(s), last {2}, newest frame {3}" -f `
        $s.scale, $postCount[$s.scale], $last, $(if ($null -eq $age) { 'never' } else { "${age}s ago" }))
    }
  }

  # Re-open anything that dropped. An adapter pulled out and plugged back in
  # must recover on its own rather than wait for somebody to notice.
  if (((Get-Date) - $lastReopen).TotalSeconds -ge 10) {
    $lastReopen = Get-Date
    $portMap = Get-SerialPortMap

    # Re-discover rather than only re-open: an adapter plugged in while this is
    # running should start reporting on its own. That is what makes adding the
    # next scale a matter of plugging it in and naming it in the tracker.
    $now = Get-ScaleFeeds -Cfg $cfg
    foreach ($f in $now) {
      if (-not $windows.ContainsKey($f.scale)) {
        Initialize-FeedState -Feed $f
        $feeds += $f
        Write-AgentLog "New adapter found: $($f.serial) on $($f.port). It will appear in the tracker once it reports."
      }
    }

    foreach ($s in $feeds) {
      if ($null -ne $ports[$s.scale] -and $ports[$s.scale].IsOpen) { continue }
      # Use the port the adapter is on NOW - Windows renumbers them.
      $cur = $now | Where-Object { $_.scale -eq $s.scale } | Select-Object -First 1
      try {
        $ports[$s.scale] = Open-ScalePort -ScaleCfg ($(if ($cur) { $cur } else { $s })) -PortMap $portMap
        Write-AgentLog "Adapter $($s.serial) connected on $($ports[$s.scale].PortName)"
      } catch { }
    }
  }

  if ($Once) { Write-AgentLog "-Once: exiting after one cycle."; break }
  Start-Sleep -Milliseconds 250
}

foreach ($sp in $ports.Values) { if ($sp -and $sp.IsOpen) { $sp.Close() } }
