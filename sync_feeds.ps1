$ErrorActionPreference = 'Continue'
# Background 1-hour auto-sync script for Sargam Digital Cafe
# Ensures server is running and runs non-blocking -ScrapeOnly refresh (no HTTP timeout)
$RootDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$DataDir = Join-Path $RootDir "data"
$LogPath = Join-Path $DataDir "sync.log"
if (-not (Test-Path $DataDir)) { New-Item -Path $DataDir -ItemType Directory -Force | Out-Null }

$task = Get-ScheduledTask -TaskName "SargamDigitalCafe_Server" -ErrorAction SilentlyContinue
$running = $false
try {
  $h = Invoke-RestMethod "http://localhost:8080/api/health" -TimeoutSec 3
  if ($h.ok) { $running = $true }
} catch {}

if (-not $running) {
  if ($task) {
    Start-ScheduledTask -TaskName "SargamDigitalCafe_Server" -ErrorAction SilentlyContinue
  } else {
    Start-Process -FilePath "powershell.exe" -WindowStyle Hidden -ArgumentList @(
      "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", "`"$(Join-Path $RootDir 'server.ps1')`""
    ) | Out-Null
  }
  Start-Sleep -Seconds 3
}

$ts = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
try {
  $out = & (Join-Path $RootDir "server.ps1") -ScrapeOnly 2>&1 | Out-String
  $line = "[$ts] OK: $($out.Trim())"
} catch {
  $line = "[$ts] ERR: $($_.Exception.Message)"
}

try {
  $lines = @()
  if (Test-Path $LogPath) { $lines = @(Get-Content $LogPath -Tail 79 -ErrorAction SilentlyContinue) }
  $lines += $line
  [System.IO.File]::WriteAllLines($LogPath, $lines, [System.Text.UTF8Encoding]::new($false))
} catch {}
