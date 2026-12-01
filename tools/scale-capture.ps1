# SRTP - scale capture
#
# Run this on the factory laptop with the scale plugged in. It listens to a serial port
# and shows you exactly what the indicator sends, then saves it to your Desktop.
#
# This is a DIAGNOSTIC, not the real agent. Its job is to prove data is arriving and to
# capture the exact bytes, so the parser gets written against your actual scale rather
# than against a manual that may not match your model.
#
# Usage (right-click the file -> Run with PowerShell, or from a PowerShell window):
#
#     .\scale-capture.ps1                 # lists the COM ports it can see, then stops
#     .\scale-capture.ps1 -Port COM3      # listen on COM3 at 9600 8-N-1 for 30 seconds
#     .\scale-capture.ps1 -Port COM3 -Seconds 60
#     .\scale-capture.ps1 -Port COM3 -DataBits 7 -Parity Even   # if the output is garbage
#
# If Windows refuses to run it ("running scripts is disabled"), use:
#     powershell -ExecutionPolicy Bypass -File .\scale-capture.ps1 -Port COM3

param(
  [string]$Port,
  [int]$Baud = 9600,
  [int]$DataBits = 8,
  [ValidateSet('None','Even','Odd','Mark','Space')]
  [string]$Parity = 'None',
  [ValidateSet('One','Two','OnePointFive')]
  [string]$StopBits = 'One',
  [int]$Seconds = 30
)

$ErrorActionPreference = 'Stop'

# No port given: show what is available and stop. On a laptop with three adapters this is
# also how you work out which COM number belongs to which scale - unplug one and re-run.
if (-not $Port) {
  Write-Host ""
  Write-Host "Serial ports this laptop can see:" -ForegroundColor Cyan
  # @() matters: with exactly one port the pipeline unrolls to a bare string, and $ports[0]
  # would then index its first CHARACTER and suggest "-Port C".
  $ports = @([System.IO.Ports.SerialPort]::GetPortNames() | Sort-Object)
  if (-not $ports) {
    Write-Host "  (none)" -ForegroundColor Yellow
    Write-Host ""
    Write-Host "  No COM ports at all. The USB-to-serial adapter is not installed." -ForegroundColor Yellow
    Write-Host "  Open Device Manager and look under 'Ports (COM & LPT)'. If there is a"
    Write-Host "  yellow warning triangle, the driver did not install - get the FTDI driver."
  } else {
    $ports | ForEach-Object { Write-Host "  $_" }
    Write-Host ""
    Write-Host "Run again with one of them, e.g.:" -ForegroundColor Cyan
    Write-Host "  .\scale-capture.ps1 -Port $($ports[0])"
  }
  Write-Host ""
  return
}

$stamp   = Get-Date -Format 'yyyy-MM-dd_HHmmss'
$rawFile = Join-Path ([Environment]::GetFolderPath('Desktop')) "scale-raw_$stamp.txt"
$hexFile = Join-Path ([Environment]::GetFolderPath('Desktop')) "scale-hex_$stamp.txt"

Write-Host ""
Write-Host "Port     : $Port" -ForegroundColor Cyan
Write-Host "Settings : $Baud baud, $DataBits data bits, $Parity parity, $StopBits stop bit"
Write-Host "Listening: $Seconds seconds"
Write-Host ""
Write-Host "Put something on the scale and take it off again while this runs," -ForegroundColor Yellow
Write-Host "so the capture contains both a settled weight and a moving one." -ForegroundColor Yellow
Write-Host ""

$sp = New-Object System.IO.Ports.SerialPort $Port, $Baud, $Parity, $DataBits, $StopBits
$sp.ReadTimeout  = 500
$sp.Handshake    = 'None'
# Some adapters hold the line low until these are asserted, and you get silence otherwise.
$sp.DtrEnable    = $true
$sp.RtsEnable    = $true

$total = 0
try {
  $sp.Open()
} catch {
  Write-Host "Could not open $Port - $($_.Exception.Message)" -ForegroundColor Red
  Write-Host ""
  Write-Host "Usually this means the port name is wrong, or something else already has it" -ForegroundColor Yellow
  Write-Host "open (a scale utility, PuTTY, another copy of this script)." -ForegroundColor Yellow
  return
}

try {
  $sw = [Diagnostics.Stopwatch]::StartNew()
  while ($sw.Elapsed.TotalSeconds -lt $Seconds) {
    if ($sp.BytesToRead -gt 0) {
      $chunk = $sp.ReadExisting()
      $total += $chunk.Length

      # Printable view - what you would see in a terminal.
      Write-Host -NoNewline $chunk
      Add-Content -Path $rawFile -Value $chunk -NoNewline -Encoding UTF8

      # Hex view. Carriage returns, line feeds, STX/ETX and any stray high bytes are
      # invisible in the printable view but decide where one frame ends and the next
      # begins - which is exactly what the parser needs to know.
      $hex = ($chunk.ToCharArray() | ForEach-Object { '{0:X2}' -f [int]$_ }) -join ' '
      Add-Content -Path $hexFile -Value $hex -Encoding UTF8
    }
    Start-Sleep -Milliseconds 100
  }
} finally {
  if ($sp.IsOpen) { $sp.Close() }
  $sp.Dispose()
}

Write-Host ""
Write-Host ""
if ($total -eq 0) {
  Write-Host "Nothing arrived - 0 bytes." -ForegroundColor Red
  Write-Host ""
  Write-Host "Work through these in order:" -ForegroundColor Yellow
  Write-Host "  1. Is the indicator set to send?  C18 = 4  (PC continuous sending)"
  Write-Host "  2. Does its baud match?           C19 = 3  (9600)"
  Write-Host "  3. Right COM port? Re-run with no -Port to list them, unplug the adapter,"
  Write-Host "     run again, and see which one disappeared."
  Write-Host "  4. Cable. The scale sends on pin 2 and a PC listens on pin 2, so a"
  Write-Host "     STRAIGHT-THROUGH cable is correct. If you have a null-modem cable it"
  Write-Host "     swaps 2 and 3 and you will get silence - try the other kind."
} else {
  Write-Host "Captured $total characters." -ForegroundColor Green
  Write-Host "  text: $rawFile"
  Write-Host "  hex : $hexFile"
  Write-Host ""
  Write-Host "Expected shape is lines like:  ST,GS,+   12.34lb" -ForegroundColor Cyan
  Write-Host "  ST = stable, US = moving, OL = overload"
  Write-Host "  GS = gross,  NT = net"
  Write-Host ""
  Write-Host "If it looks like random symbols instead, the speed or framing is wrong." -ForegroundColor Yellow
  Write-Host "Try:  .\scale-capture.ps1 -Port $Port -DataBits 7 -Parity Even"
  Write-Host "Then: -Baud 4800, then -Baud 2400, then -Baud 1200."
}
Write-Host ""
