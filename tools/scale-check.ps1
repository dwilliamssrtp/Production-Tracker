<#
  SRTP scale agent - one-shot health check.

  Run this when weights are not arriving. It answers, in order, the questions
  that actually separate the possible causes: is the task installed, is it
  running, can this machine reach the server, is the config sane, and what did
  the agent last say. Guessing between those costs a walk to the floor each
  time; printing all five costs nothing.
#>

$ErrorActionPreference = 'Continue'

function Section { param($T) Write-Host ''; Write-Host "  $T" -ForegroundColor Cyan; Write-Host ('  ' + ('-' * 58)) -ForegroundColor DarkGray }
function Good    { param($T) Write-Host "    [ok]   $T" -ForegroundColor Green }
function Bad     { param($T) Write-Host "    [BAD]  $T" -ForegroundColor Red }
function Info    { param($T) Write-Host "           $T" -ForegroundColor Gray }

Write-Host ''
Write-Host '  SRTP scale agent health check' -ForegroundColor White

# ------------------------------------------------------------ 1. the task --
Section '1. Scheduled task'
$task = $null
try { $task = Get-ScheduledTask -TaskName 'SRTP Scale Agent' -ErrorAction Stop } catch { }
if (-not $task) {
  Bad 'Not installed.'
  Info 'Run 4-INSTALL-AS-SERVICE.cmd and say yes to the Windows prompt.'
} else {
  Good "Installed. State: $($task.State)"
  if ($task.State -ne 'Running') {
    Bad "The task exists but is not running."
    Info "Start it from 4-INSTALL-AS-SERVICE.cmd, or Task Scheduler."
  }
  try {
    $i = Get-ScheduledTaskInfo -TaskName 'SRTP Scale Agent' -ErrorAction Stop
    Info "Last run:    $($i.LastRunTime)"
    # 267009 = currently running. 0 = finished cleanly, which for an agent that
    # is supposed to run forever usually means it exited early with an error.
    Info "Last result: $($i.LastTaskResult)"
    if ($i.LastTaskResult -ne 267009 -and $task.State -ne 'Running') {
      Bad 'The task ran and then stopped. The log below says why.'
    }
  } catch { }
}

# --------------------------------------------------------- 2. the process --
Section '2. Agent process'
$procs = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
  Where-Object { $_.CommandLine -and $_.CommandLine -like '*scale-agent.ps1*' })
if ($procs.Count) {
  Good "$($procs.Count) agent process(es) running."
  foreach ($p in $procs) { Info "PID $($p.ProcessId)" }
  if ($procs.Count -gt 1) {
    Bad 'More than one. Two agents fight over the same COM port and one of them loses.'
  }
} else {
  Bad 'No agent process is running.'
}

# ------------------------------------------------------------- 3. network --
Section '3. Can this machine reach the tracker'
$cfgPath = Join-Path $PSScriptRoot 'scale-agent.config.json'
$cfg = $null
if (Test-Path $cfgPath) { try { $cfg = Get-Content $cfgPath -Raw | ConvertFrom-Json } catch { } }
$host_ = 'mkgbaprutwznmvegpqak.supabase.co'
if ($cfg -and $cfg.apiUrl) { try { $host_ = ([uri]$cfg.apiUrl).Host } catch { } }
try {
  $t = Test-NetConnection -ComputerName $host_ -Port 443 -WarningAction SilentlyContinue
  if ($t.TcpTestSucceeded) { Good "Reached $host_ on port 443." }
  else { Bad "Cannot reach $host_ on port 443 - no internet, or it is blocked." }
} catch { Bad "Network test failed: $($_.Exception.Message)" }

# -------------------------------------------------------------- 4. config --
Section '4. Config'
if (-not $cfg) {
  Bad "Could not read $cfgPath"
} else {
  $k = [string]$cfg.deviceKey
  if (-not $k -or $k -like '*PASTE*') { Bad 'deviceKey is still the placeholder text.' }
  elseif ($k -notlike 'scl_*')        { Bad "deviceKey does not start with 'scl_' - it may be truncated." }
  elseif ($k.Length -lt 40)           { Bad "deviceKey looks short ($($k.Length) chars) - probably a partial copy." }
  else                                { Good "deviceKey present ($($k.Length) chars, starts $($k.Substring(0,8))...)" }

  foreach ($s in $cfg.scales) {
    $line = "scale '$($s.scale)'  port=$($s.port)  serial=$($s.serial)"
    if ($s.serial -like '*PASTE*') { Bad "$line  <- serial is still placeholder text" } else { Good $line }
  }
}

# -------------------------------------------------------- 5. live attempt --
Section '5. Try posting a test weight right now'
if ($cfg -and $cfg.deviceKey -and $cfg.deviceKey -notlike '*PASTE*') {
  $body = @{ p_device_key = $cfg.deviceKey
             p_samples = @(@{ scale = $cfg.scales[0].scale; lb = 1; stable = $true; n = 1; spread = 0
                              at = (Get-Date).ToUniversalTime().ToString('o') }) } | ConvertTo-Json -Depth 6 -Compress
  try {
    $res = Invoke-RestMethod -Method Post -Uri $cfg.apiUrl -TimeoutSec 20 -Body $body -Headers @{
      'apikey' = $cfg.apiKey; 'Authorization' = 'Bearer ' + $cfg.apiKey; 'Content-Type' = 'application/json' }
    Good ("Server replied: " + ($res | ConvertTo-Json -Compress))
    Info 'If accepted is 1, the key and the network are fine and the problem is the serial side.'
  } catch {
    Bad "Post failed: $($_.Exception.Message)"
    try {
      $r = $_.Exception.Response.GetResponseStream()
      $txt = (New-Object System.IO.StreamReader($r)).ReadToEnd()
      if ($txt) { Info "Server said: $txt" }
    } catch { }
  }
} else {
  Info 'Skipped - no usable device key in the config.'
}

# ----------------------------------------------------------------- 6. log --
Section '6. Last 20 log lines'
$log = Join-Path $PSScriptRoot 'scale-agent.log'
if (Test-Path $log) { Get-Content $log -Tail 20 | ForEach-Object { Write-Host "    $_" -ForegroundColor Gray } }
else { Bad "No log at $log - the agent has never run from this folder." }

Write-Host ''
Write-Host '  Send this whole window to Claude.' -ForegroundColor Yellow
Write-Host ''
