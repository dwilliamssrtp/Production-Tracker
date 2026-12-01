# SRTP - scale capture, guided runner
#
# Double-click RUN-SCALE-CAPTURE.cmd instead of running this directly.
#
# This picks the COM port for you, runs the capture, and leaves the window
# open at the end so you can read what happened. scale-capture.ps1 does the
# actual work; this is only the front door.

$ErrorActionPreference = 'Stop'

function Pause-Here {
  Write-Host ""
  # ReadKey is nicer, but it throws on consoles that have no raw input (a
  # redirected or hosted window), which would kill the script at the very end
  # and close the window on the one message worth reading.
  try {
    Write-Host "Press any key to close..." -ForegroundColor DarkGray
    $null = $Host.UI.RawUI.ReadKey('NoEcho,IncludeKeyDown')
  } catch {
    $null = Read-Host "Press Enter to close"
  }
}

Write-Host ""
Write-Host "  SRTP scale capture" -ForegroundColor Cyan
Write-Host "  ------------------" -ForegroundColor Cyan
Write-Host ""

$worker = Join-Path $PSScriptRoot 'scale-capture.ps1'
if (-not (Test-Path $worker)) {
  Write-Host "  Cannot find scale-capture.ps1 next to this file." -ForegroundColor Red
  Write-Host "  Both files must sit in the same folder. Copy them over together." -ForegroundColor Yellow
  Pause-Here; return
}

# @() matters: with exactly one port the pipeline unrolls to a bare string and
# $ports[0] would index its first CHARACTER instead.
$ports = @([System.IO.Ports.SerialPort]::GetPortNames() | Sort-Object)

if ($ports.Count -eq 0) {
  Write-Host "  No COM ports found." -ForegroundColor Red
  Write-Host ""
  Write-Host "  The USB-to-serial adapter is not installed. Open Device Manager" -ForegroundColor Yellow
  Write-Host "  and look under 'Ports (COM & LPT)'. A yellow warning triangle means"
  Write-Host "  the driver did not install."
  Pause-Here; return
}

if ($ports.Count -eq 1) {
  $port = $ports[0]
  Write-Host "  Using $port (the only serial port on this laptop)." -ForegroundColor Green
} else {
  Write-Host "  More than one serial port. Which one is the scale?" -ForegroundColor Yellow
  Write-Host ""
  for ($i = 0; $i -lt $ports.Count; $i++) {
    Write-Host ("    {0}. {1}" -f ($i + 1), $ports[$i])
  }
  Write-Host ""
  Write-Host "  (Not sure? Unplug the scale's adapter, close this, run it again," -ForegroundColor DarkGray
  Write-Host "   and see which port disappeared.)" -ForegroundColor DarkGray
  Write-Host ""
  $choice = Read-Host "  Enter a number (1-$($ports.Count))"
  $n = 0
  if (-not [int]::TryParse($choice, [ref]$n) -or $n -lt 1 -or $n -gt $ports.Count) {
    Write-Host "  '$choice' is not one of the numbers listed." -ForegroundColor Red
    Pause-Here; return
  }
  $port = $ports[$n - 1]
}

Write-Host ""
Write-Host "  IMPORTANT: while this runs, put weight on the scale and take it" -ForegroundColor Yellow
Write-Host "  off again. The capture needs both a settled and a moving reading." -ForegroundColor Yellow
Write-Host ""
Read-Host "  Press Enter to start the 30 second capture"

& $worker -Port $port -Seconds 30

Pause-Here
