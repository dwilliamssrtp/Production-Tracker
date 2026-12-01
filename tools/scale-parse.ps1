# SRTP - scale frame parser
#
# Dot-source this to get Convert-ScaleFrame, or run it against a capture file
# to replay that capture and see what the parser makes of it:
#
#     .\scale-parse.ps1 -File "C:\path\to\scale-raw_2026-12-01_131151.txt"
#
# The parser is deliberately strict. A frame that does not match exactly is
# REJECTED rather than guessed at - a wrong weight silently logged against a
# footage marker is worse than no weight at all.

param(
  [string]$File
)

$ErrorActionPreference = 'Stop'

# The indicator reports "kg" even when it is weighing in pounds. Verified
# 2026-12-01: a 160 lb person read "ST,GS,+    158kg" while the display showed
# lb. The unit field is therefore NOT trustworthy and the physical unit is a
# property of the scale, not of the frame.
$script:SCALE_UNIT = 'lb'

# ST,GS,+    158kg<CR><LF>
#  |  |  |     |   |
#  |  |  |     |   +-- unit as reported (unreliable, see above)
#  |  |  |     +------ weight, right-aligned in a 7 char field, may have a '.'
#  |  |  +------------ sign
#  |  +--------------- GS gross / NT net
#  +------------------ ST stable / US moving / OL overload
$script:FRAME_RE = '^(ST|US|OL),(GS|NT),([+-])\s*([0-9]+(?:\.[0-9]+)?)(kg|lb)$'

function Convert-ScaleFrame {
  <#
    Takes one line from the indicator. Returns an object that always has .Ok;
    when .Ok is $false, .Reason says why and .Value is $null.
  #>
  param([Parameter(Mandatory)][AllowEmptyString()][string]$Line)

  $out = [pscustomobject]@{
    Raw          = $Line
    Ok           = $false
    Stable       = $false
    Motion       = $false
    Overload     = $false
    Net          = $false
    Value        = $null      # in $script:SCALE_UNIT, sign applied
    UnitReported = $null      # what the frame claimed - kept for diagnostics
    Unit         = $null      # what it actually is
    Reason       = $null
  }

  $t = $Line -replace "`r", '' -replace "`n", ''
  $t = $t.Trim()

  if ($t.Length -eq 0) { $out.Reason = 'empty'; return $out }

  $m = [regex]::Match($t, $script:FRAME_RE)
  if (-not $m.Success) {
    # The commonest case by far is the first line of a capture: the listener
    # attaches mid-frame, so the opening bytes are the tail of someone else's
    # frame. Call it out specifically rather than lumping it in with corruption.
    $out.Reason = if ($t -match '(kg|lb)$') { 'partial frame (started mid-stream)' } else { 'unrecognised' }
    return $out
  }

  $status = $m.Groups[1].Value
  $mode   = $m.Groups[2].Value
  $sign   = $m.Groups[3].Value
  $num    = [double]$m.Groups[4].Value

  $out.Stable       = ($status -eq 'ST')
  $out.Motion       = ($status -eq 'US')
  $out.Overload     = ($status -eq 'OL')
  $out.Net          = ($mode -eq 'NT')
  $out.UnitReported = $m.Groups[5].Value
  $out.Unit         = $script:SCALE_UNIT
  $out.Value        = if ($sign -eq '-') { -$num } else { $num }
  $out.Ok           = $true

  # An overload frame still parses, but its number is meaningless.
  if ($out.Overload) { $out.Value = $null; $out.Reason = 'overload' }

  return $out
}

function Test-ScaleCapture {
  <#
    Replays a captured file through the parser and prints what it found. This
    is how the parser gets proven against real bytes without the hardware.
  #>
  param([Parameter(Mandatory)][string]$Path)

  if (-not (Test-Path $Path)) { throw "No such file: $Path" }
  $lines = Get-Content -Path $Path

  $parsed = @()
  $rejects = @()
  foreach ($l in $lines) {
    if (($l -replace '\s', '').Length -eq 0) { continue }
    $r = Convert-ScaleFrame -Line $l
    if ($r.Ok) { $parsed += $r } else { $rejects += $r }
  }

  $stable = @($parsed | Where-Object { $_.Stable -and $_.Value -ne $null })
  $motion = @($parsed | Where-Object { $_.Motion })
  $net    = @($parsed | Where-Object { $_.Net })
  $over   = @($parsed | Where-Object { $_.Overload })
  $badUnit= @($parsed | Where-Object { $_.UnitReported -ne $_.Unit })

  Write-Host ""
  Write-Host "  Replay of $(Split-Path $Path -Leaf)" -ForegroundColor Cyan
  Write-Host ("  " + ("-" * 50)) -ForegroundColor Cyan
  Write-Host ("    frames read      {0}" -f ($parsed.Count + $rejects.Count))
  Write-Host ("    parsed OK        {0}" -f $parsed.Count) -ForegroundColor Green
  Write-Host ("    rejected         {0}" -f $rejects.Count) -ForegroundColor $(if ($rejects.Count -gt 1) { 'Red' } else { 'Yellow' })
  foreach ($r in $rejects) {
    Write-Host ("      '{0}'  ->  {1}" -f $r.Raw, $r.Reason) -ForegroundColor DarkGray
  }
  Write-Host ""
  Write-Host ("    stable (ST)      {0}" -f $stable.Count)
  Write-Host ("    in motion (US)   {0}" -f $motion.Count)
  Write-Host ("    overload (OL)    {0}" -f $over.Count)
  Write-Host ("    net mode (NT)    {0}  <- non-zero means somebody tared" -f $net.Count)
  Write-Host ""

  if ($stable.Count) {
    $vals = $stable | ForEach-Object { $_.Value }
    $nz = @($vals | Where-Object { $_ -ne 0 })
    Write-Host ("    stable range     {0} .. {1} {2}" -f ($vals | Measure-Object -Minimum).Minimum, ($vals | Measure-Object -Maximum).Maximum, $script:SCALE_UNIT)
    if ($nz.Count) {
      $m = ($nz | Measure-Object -Average -Minimum -Maximum)
      Write-Host ("    non-zero stable  n={0}  min={1}  max={2}  mean={3:N1} {4}" -f $nz.Count, $m.Minimum, $m.Maximum, $m.Average, $script:SCALE_UNIT)
      Write-Host ("    spread while 'stable'  {0} {1}" -f ($m.Maximum - $m.Minimum), $script:SCALE_UNIT) -ForegroundColor Yellow
    }
  }

  if ($badUnit.Count) {
    Write-Host ""
    Write-Host ("    NOTE: {0} frames reported unit '{1}' but are being read as '{2}'." -f $badUnit.Count, $badUnit[0].UnitReported, $script:SCALE_UNIT) -ForegroundColor Yellow
    Write-Host "    This indicator mislabels the unit; the number is correct." -ForegroundColor Yellow
  }
  Write-Host ""

  return [pscustomobject]@{
    Total    = $parsed.Count + $rejects.Count
    Parsed   = $parsed.Count
    Rejected = $rejects.Count
    Stable   = $stable.Count
    Motion   = $motion.Count
    Readings = $parsed
  }
}

if ($File) { $null = Test-ScaleCapture -Path $File }
