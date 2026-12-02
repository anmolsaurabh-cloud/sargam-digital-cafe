$ErrorActionPreference = 'SilentlyContinue'
# Background 1-hour auto-sync script for Sargam Digital Cafe
# Ensures server is running and refreshes all feeds, universities, and expired filter
$task = Get-ScheduledTask -TaskName "SargamDigitalCafe_Server" -ErrorAction SilentlyContinue
$running = $false
try {
  $h = Invoke-RestMethod "http://localhost:8080/api/health" -TimeoutSec 3
  if ($h.ok) { $running = $true }
} catch {}

if (-not $running -and $task) {
  Start-ScheduledTask -TaskName "SargamDigitalCafe_Server"
  Start-Sleep -Seconds 3
}

try {
  Invoke-RestMethod "http://localhost:8080/api/feeds?refresh=1" -TimeoutSec 35 | Out-Null
} catch {}
