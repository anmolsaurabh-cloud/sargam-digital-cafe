$ErrorActionPreference = 'Continue'
# Autonomous 1-hour auto-sync script for Sargam Digital Cafe (No AI / Antigravity required)
# 1. Ensures local server is running cleanly
# 2. Scrapes latest feeds, updates feeds.json, details_cache.json, custom_items.json & sitemap.xml
# 3. Auto-commits and pushes updated feed JSON/sitemap to GitHub (triggers GitHub Pages & Cloudflare Pages)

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
  $line = "[$ts] SCRAPE OK: $($out.Trim())"
} catch {
  $line = "[$ts] SCRAPE ERR: $($_.Exception.Message)"
}

# Auto-commit & push updated public data to GitHub if changed
try {
  $gitCandidates = @(
    "git",
    "$env:LOCALAPPDATA\GitHubDesktop\app-3.7.1\resources\app\git\cmd\git.exe",
    "C:\Program Files\Git\cmd\git.exe"
  )
  $gitExe = $null
  foreach ($gc in $gitCandidates) {
    if (Get-Command $gc -ErrorAction SilentlyContinue) { $gitExe = $gc; break }
    elseif (Test-Path $gc) { $gitExe = $gc; break }
  }
  if ($gitExe) {
    Set-Location $RootDir
    $diff = & $gitExe status --porcelain public/data/feeds.json public/data/details_cache.json public/data/custom_items.json public/sitemap.xml 2>$null
    if ($diff) {
      & $gitExe add public/data/feeds.json public/data/details_cache.json public/data/custom_items.json public/sitemap.xml data/details_cache.json data/custom_items.json 2>$null
      & $gitExe commit -m "Auto-sync feeds ($ts IST)" 2>$null | Out-Null
      $pushOut = & $gitExe push origin main 2>&1 | Out-String
      $line += " | GIT_PUSH: $($pushOut.Trim() -replace '\r?\n', ' ')"
    } else {
      $line += " | GIT: no feed changes"
    }
  }
} catch {
  $line += " | GIT ERR: $($_.Exception.Message)"
}

try {
  $lines = @()
  if (Test-Path $LogPath) { $lines = @(Get-Content $LogPath -Tail 79 -ErrorAction SilentlyContinue) }
  $lines += $line
  [System.IO.File]::WriteAllLines($LogPath, $lines, [System.Text.UTF8Encoding]::new($false))
} catch {}
