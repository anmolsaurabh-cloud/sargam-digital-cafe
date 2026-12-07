param(
  [int]$Port = 8080,
  [switch]$ScrapeOnly
)

$ErrorActionPreference = 'Continue'
$RootDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$PublicDir = Join-Path $RootDir "public"
$DataDir = Join-Path $RootDir "data"
$ConfigPath = Join-Path $DataDir "config.json"
$CustomPath = Join-Path $DataDir "custom_items.json"
$CachePath = Join-Path $DataDir "feeds_cache.json"
$PubFeedsPath = Join-Path (Join-Path $PublicDir "data") "feeds.json"
$DetailsCachePath = Join-Path $DataDir "details_cache.json"
$PubDetailsCachePath = Join-Path (Join-Path $PublicDir "data") "details_cache.json"
$SyncLockPath = Join-Path $DataDir "sync.lock"
$AdminPath = Join-Path $DataDir "admin.json"

if (-not (Test-Path $DataDir)) { New-Item -Path $DataDir -ItemType Directory -Force | Out-Null }

Add-Type -AssemblyName System.Net.Http
Add-Type -AssemblyName System.Web
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 -bor [Net.SecurityProtocolType]::Tls11

$script:HttpClient = New-Object System.Net.Http.HttpClient
$script:HttpClient.Timeout = [TimeSpan]::FromSeconds(10)
$script:HttpClient.DefaultRequestHeaders.UserAgent.ParseAdd("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 Chrome/131.0.0.0 Safari/537.36")
$script:DetailsCache = @{}
$script:DetailsById = @{}
$script:DetailsCacheMtime = [DateTime]::MinValue
$script:LastBgSyncTrigger = [DateTime]::MinValue

function Read-JsonFile($path, $defaultObj) {
  if (Test-Path $path) {
    try {
      $raw = [System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8)
      if ($raw.Trim()) { return ($raw | ConvertFrom-Json) }
    } catch {}
  }
  return $defaultObj
}

function Write-JsonFile($path, $obj) {
  $dir = Split-Path -Parent $path
  if ($dir -and -not (Test-Path $dir)) { New-Item -Path $dir -ItemType Directory -Force | Out-Null }
  $json = $obj | ConvertTo-Json -Depth 12
  $tmp = "$path.tmp.$PID"
  [System.IO.File]::WriteAllText($tmp, $json, [System.Text.UTF8Encoding]::new($false))
  [System.IO.File]::Copy($tmp, $path, $true)
  Remove-Item $tmp -Force -ErrorAction SilentlyContinue
}

function Sync-DetailsCacheFromDisk {
  if (-not (Test-Path $DetailsCachePath)) { return }
  try {
    $mtime = (Get-Item $DetailsCachePath).LastWriteTimeUtc
    if ($mtime -gt $script:DetailsCacheMtime -or $script:DetailsById.Count -eq 0) {
      $dc = Read-JsonFile $DetailsCachePath $null
      if ($dc) {
        $next = @{}
        foreach ($prop in $dc.PSObject.Properties) { $next[$prop.Name] = $prop.Value }
        $script:DetailsById = $next
        $script:DetailsCacheMtime = $mtime
      }
    }
  } catch {}
}

function Test-ScrapeRunning {
  if (Test-Path $SyncLockPath) {
    try {
      $ageSec = ((Get-Date) - (Get-Item $SyncLockPath).LastWriteTime).TotalSeconds
      if ($ageSec -lt 300) { return $true }
      Remove-Item $SyncLockPath -Force -ErrorAction SilentlyContinue
    } catch {}
  }
  return $false
}

function Start-BackgroundScrape {
  if (Test-ScrapeRunning) { return $false }
  if (((Get-Date) - $script:LastBgSyncTrigger).TotalMinutes -lt 5) { return $false }
  try {
    $script:LastBgSyncTrigger = Get-Date
    $selfPath = Join-Path $RootDir "server.ps1"
    Start-Process -FilePath "powershell.exe" -WindowStyle Hidden -ArgumentList @(
      "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", "`"$selfPath`"", "-ScrapeOnly"
    ) | Out-Null
    return $true
  } catch {
    return $false
  }
}

function Fetch-Text($url) {
  try {
    $task = $script:HttpClient.GetStringAsync($url)
    return $task.GetAwaiter().GetResult()
  } catch {
    return $null
  }
}

function Clean-Text($s) {
  if (-not $s) { return "" }
  return [System.Web.HttpUtility]::HtmlDecode(($s -replace '<[^>]+>', ' ' -replace '\s+', ' ')).Trim()
}

function Html-ToLines($htmlFrag) {
  if (-not $htmlFrag) { return @() }
  $prep = $htmlFrag -replace '<(li|tr|p|br|h[1-6]|div)[^>]*>', "`n"
  $prep = [System.Web.HttpUtility]::HtmlDecode(($prep -replace '<[^>]+>', ' '))
  $lines = New-Object System.Collections.Generic.List[string]
  foreach ($ln in ($prep -split "`r?`n")) {
    $clean = ($ln -replace '[ \t]+', ' ' -replace '^[\s\*•\-–—|]+', '').Trim()
    if ($clean.Length -ge 3) { $lines.Add($clean) }
  }
  return @($lines)
}

function Parse-LastDate([string]$text, [bool]$strictLastDateOnly = $false) {
  if (-not $text) { return $null }
  $formats = @('dd/MM/yyyy','d/M/yyyy','dd-MM-yyyy','d-M-yyyy','dd/MM/yy','d/M/yy','dd-MMM-yyyy','d-MMM-yyyy','dd MMM yyyy','d MMM yyyy','dd-MMM-yy')
  $cultures = [System.Globalization.CultureInfo]::InvariantCulture

  $patterns = New-Object System.Collections.Generic.List[string]
  $patterns.Add('Last\s*Date[^0-9A-Za-z]{0,8}([0-9]{1,2}[/\-][0-9]{1,2}[/\-][0-9]{2,4})')
  $patterns.Add('Last\s*Date[^0-9A-Za-z]{0,8}([0-9]{1,2}[\s\-][A-Za-z]{3,9}[\s\-][0-9]{2,4})')
  if (-not $strictLastDateOnly) {
    $patterns.Add('\b([0-9]{1,2}/[0-9]{1,2}/20[0-9]{2})\b')
    $patterns.Add('\b([0-9]{1,2}-[0-9]{1,2}-20[0-9]{2})\b')
  }

  foreach ($pat in $patterns) {
    if ($text -match $pat) {
      $raw = $Matches[1].Trim()
      foreach ($fmt in $formats) {
        $dt = [DateTime]::MinValue
        if ([DateTime]::TryParseExact($raw, $fmt, $cultures, [System.Globalization.DateTimeStyles]::None, [ref]$dt)) {
          return $dt.Date
        }
      }
      try { return ([DateTime]::Parse($raw, $cultures)).Date } catch {}
    }
  }
  return $null
}

function Classify-Title($title, $defaultCat = "forms") {
  $t = $title.ToLowerInvariant()
  if ($t -match 'apply\s*offline|\boffline\b.*form|\bwalk-?in\b|\boffline\b') { return "offline_forms" }
  if ($t -match 'scholarship|protsahan|fellowship|\bnsp\b|\bpms\b|post[\s-]*matric|pre[\s-]*matric|medhasoft|nmms|student\s*credit\s*card') { return "scholarships" }
  if ($t -match 'admit\s*card|hall\s*ticket|call\s*letter|exam\s*date|exam\s*city|city\s*slip|pet/pst|interview\s*letter|dummy\s*admit') { return "admit_cards" }
  if ($t -match '\bresult\b|merit\s*list|answer\s*key|cut\s*off|score\s*card|marksheet|allotment\s*result') { return "results" }
  if ($t -match '\badmission\b|counselling|jeecup|deled|d\.el\.ed|b\.ed|cuet|neet|jee\s*main|cmat|polytechnic|ofss|iticat|spot\s*admission') { return "admission" }
  if ($t -match 'yojana|scheme|\bpension\b|\bration\s*card\b|ayushman|\bpm\s*kisan\b|\bpm\s*awas\b|vishwakarma|eshram|e-shram|fasal\s*sahayata') { return "schemes" }
  return $defaultCat
}

function Extract-UnivMeta([string]$text, [string]$hint = "") {
  $t = "$text $hint"
  $purpose = "Official Notice"
  if ($t -match '(?i)admit\s*card|hall\s*ticket') { $purpose = "Admit Card" }
  elseif ($t -match '(?i)exam(?:ination)?\s*form|fill.*exam|exam.*fill') { $purpose = "Exam Form" }
  elseif ($t -match '(?i)exam(?:ination)?\s*program|routine|schedule|date\s*sheet|time\s*table') { $purpose = "Exam Program" }
  elseif ($t -match '(?i)registration|reg\.?\s*(?:form|slip|card)|newregistration') { $purpose = "Registration" }
  elseif ($t -match '(?i)\bresult\b|marksheet|transcript|correction\s*slip|merit\s*list') { $purpose = "Result / Marksheet" }
  elseif ($t -match '(?i)admi[s]{1,2}i[so]n|spot|counselling|entrance') { $purpose = "Admission" }
  elseif ($t -match '(?i)degree|migration|provisional') { $purpose = "Degree / Migration" }
  elseif ($t -match '(?i)payment|receipt|fee') { $purpose = "Fee / Receipt" }
  elseif ($t -match '(?i)exam') { $purpose = "Exam Notice" }

  $course = "UG & PG"
  if ($t -match '(?i)b\.?\s*ed|m\.?\s*ed') { $course = "B.Ed / M.Ed" }
  elseif ($t -match '(?i)bba\s*llb|\bllb\b|law') { $course = "LLB / Law" }
  elseif ($t -match '(?i)ph\.?\s*d') { $course = "Ph.D" }
  elseif ($t -match '(?i)physiotherapy') { $course = "Physiotherapy" }
  elseif ($t -match '(?i)\bb\.?\s*com\b|bachelor\s*of\s*commerce') { $course = "UG (B.Com)" }
  elseif ($t -match '(?i)\bb\.?\s*sc\b|bachelor\s*of\s*science') { $course = "UG (B.Sc)" }
  elseif ($t -match '(?i)\bb\.?\s*a\b|bachelor\s*of\s*arts') { $course = "UG (B.A)" }
  elseif ($t -match '(?i)\bug\s*(?:&|/|and)\s*pg\b') { $course = "UG & PG" }
  elseif ($t -match '(?i)\bp\.?\s*g\.?\b|post\s*grad|\bm\.?\s*a\b|\bm\.?\s*sc\b|\bm\.?\s*com\b') { $course = "PG (MA/MSc/MCom)" }
  elseif ($t -match '(?i)\bu\.?\s*g\.?\b|under\s*grad|cbcs|4[\s-]*year') { $course = "UG (BA/BSc/BCom)" }
  elseif ($t -match '(?i)vocational|bba|bca|blis') { $course = "Vocational (BBA/BCA)" }

  $sem = "All / Check Notice"
  if ($t -match '(?i)sem(?:ester)?[\s\-]*(III\s*&\s*V|I{1,3}|IV|VI|V|[1-6])') {
    $sem = "Sem-" + $Matches[1].ToUpperInvariant().Replace(" ", "")
  } elseif ($t -match '(?i)part[\s\-]*(I{1,3}|[1-3])') {
    $sem = "Part-" + $Matches[1].ToUpperInvariant()
  } elseif ($t -match '(?i)\b([1-6])(?:st|nd|rd|th)\s*(?:sem|semester|year)\b') {
    $sem = "Sem / Yr " + $Matches[1]
  } elseif ($t -match '(?i)1st\b') {
    $sem = "1st Year / Sem-1"
  }

  $session = "2026 Current"
  if ($t -match '(20[2-3][0-9][\s\-–]+(?:20)?[2-3][0-9])') {
    $session = ($Matches[1] -replace '\s+', '')
  } elseif ($t -match '(202[4-7])') {
    $session = "Year " + $Matches[1]
  }

  return [PSCustomObject]@{
    purpose = $purpose
    course  = $course
    sem     = $sem
    session = $session
  }
}

function Get-PubTimestamp([string]$pubStr, [int]$rankIdx = 0, [double]$stepHours = 4.0) {
  $now = [DateTimeOffset]::UtcNow
  $clean = if ($pubStr) { ($pubStr -replace '\s+', ' ').Trim() } else { "" }
  if ($clean -and $clean -notmatch '(?i)^Active\s*Portal$') {
    $hasTime = ($clean -match '\d{1,2}:\d{2}')
    try {
      $formats = [string[]]@(
        "dd MMM yyyy, hh:mm tt",
        "dd MMM yyyy, HH:mm",
        "dd MMM yyyy",
        "d MMM yyyy",
        "dd-MMM-yy",
        "d-MMM-yy",
        "dd-MMM-yyyy",
        "d-MMM-yyyy",
        "dd-MM-yyyy",
        "d-MM-yyyy",
        "dd/MM/yyyy",
        "d/MM/yyyy",
        "yyyy-MM-dd"
      )
      $parsed = [DateTimeOffset]::MinValue
      $ok = [DateTimeOffset]::TryParseExact($clean, $formats, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AssumeLocal, [ref]$parsed)
      if (-not $ok) {
        $ok = [DateTimeOffset]::TryParse($clean, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AssumeLocal, [ref]$parsed)
      }
      if ($ok) {
        if (-not $hasTime) {
          # Date-only notice: preserve same-day listing order by subtracting a small per-row offset from 18:00
          $parsed = (New-Object DateTimeOffset($parsed.Year, $parsed.Month, $parsed.Day, 18, 0, 0, $parsed.Offset)).AddMinutes(-([Math]::Min($rankIdx, 60) * 5))
        }
        $ms = $parsed.ToUnixTimeMilliseconds()
        # Guard against far-future typos
        $maxMs = $now.AddHours(24).ToUnixTimeMilliseconds()
        if ($ms -gt $maxMs) { $ms = $maxMs }
        return [long]$ms
      }
    } catch {}
  }
  if ($clean -match '(?i)^Active\s*Portal$') {
    return [long]0
  }
  # Undated listing item: decay by listing rank so older rows naturally sink below recent dated posts
  $stepMs = [long]([Math]::Max(1, $rankIdx) * $stepHours * 3600.0 * 1000.0)
  return [long]($now.ToUnixTimeMilliseconds() - $stepMs)
}

$script:BlockedPortalHostsRe = '(?i)(?:sarkariresult|sarkariexam|rojgarresult|riktiresult|resultbharat|fastjobsearchers|biharhelp|biharjobportal|freejobalert|indgovtjobs|sarkarijobfind|sarkariyojana|sarkariupdate|mysarkarinaukri|fresherslive|freshersnow|jobriya|naukriguru|dshelpingforever|indiaexaminfo|jagranjosh|timesofindia|hindustantimes|livehindustan|ndtv|aajtak|abplive|zeenews|news18|amarujala|bhaskar|prabhatkhabar|patrika|careers360|shiksha|collegedunia|embibe|byjus|testbook|adda247|oliveboard|facebook|fb\.com|twitter|x\.com|t\.me|telegram|whatsapp|wa\.me|youtube|youtu\.be|instagram|linkedin|pinterest|threads\.(?:net|com)|snapchat|reddit\.com|quora\.com|arattai|play\.google|apps\.apple|itunes\.apple|news\.google|drive\.google|docs\.google|linktr\.ee|bit\.ly|tinyurl\.com|goo\.gl|ow\.ly|cutt\.ly|t\.co|blogspot|wordpress|medium\.com|w3\.org|schema\.org|fonts\.|googleapis|addtoany|gravatar|cloudflare|jsdelivr|wikipedia\.org)'
$script:OfficialGovTldRe = '(?i)\.(?:gov|nic|ac|edu|res|ernet|bank|mil)\.in$'
$script:KnownOfficialHostRe = '(?i)(?:ibps|sbi\.bank|sbi\.co\.in|rbi\.org|bhel|ongc|iocl|ntpc|sail|nhpc|gail|licindia|digialm|cbrt|onlinebssc|apply-csbc|biharboard|bseb|ofssbihar|ppuponline|rrbcdg|rrbapply|rrbonlinereg|rrc|icar|aiims|drdo|isro|ecourts|upanganwadi|nbe|natboard|samarth\.edu|protean|utiitsl|uidai|nsdl|registernow|applypost|sletregistration|bsebdeled|csbc|bpssc|bssc|upsc|ssc|nta)'
$script:SuspectBlogHostRe = '(?i)(?:sarkari|rojgar|rikti|result|jobalert|fastjob|biharhelp|helping|freshers|naukri|jobportal|jobfind|career|news|times|blog|pdfdownload|coaching|academy|update|vacancy|guide|info)'
$script:BadAssetExtRe = '(?i)\.(?:png|jpe?g|webp|gif|svg|ico|css|js|mp4|mp3)(\?|$)'
$script:GenericLinkTxtRe = '(?i)^(?:home|about|contact|privacy|policy|disclaimer|terms|skip|menu|search|login|register|previous|next|share|tweet|comment|read\s*more|click\s*here)?$'

function Clean-OfficialUrl([string]$url) {
  if (-not $url) { return "" }
  $u = [System.Web.HttpUtility]::HtmlDecode($url.Trim())
  $u = ($u -split '#')[0]
  $u = [regex]::Replace($u, '([?&])(?:utm_[^=&]+|fbclid|gclid)=[^&]*', '$1', 'IgnoreCase')
  $u = ($u -replace '[?&]+$', '').Replace('?&', '?')
  return $u
}

function Get-UrlHost([string]$url) {
  if ($url -match '^https?://([^/:?#]+)') { return $Matches[1].ToLowerInvariant() }
  return ""
}

function Test-OfficialUrl([string]$url) {
  $u = Clean-OfficialUrl $url
  if ($u -notmatch '^https?://') { return $false }
  if ($u -match $script:BadAssetExtRe) { return $false }
  if ($u -match '(?i)(?:@|\b)(?:sarkariresult|fastjobsearchers|biharhelp|freejobalert|indgovtjobs|rojgarresult|riktiresult)') { return $false }
  $h = Get-UrlHost $u
  if (-not $h -or -not $h.Contains('.')) { return $false }
  if ($h -match $script:BlockedPortalHostsRe) { return $false }
  if ($h -match $script:OfficialGovTldRe -or $h -match $script:KnownOfficialHostRe) { return $true }
  if ($h -match $script:SuspectBlogHostRe) { return $false }
  return $true
}

function Get-OfficialLinkScore([string]$url, [string]$label, [string]$cat = "forms") {
  $h = Get-UrlHost $url
  $score = 0
  if ($h -match $script:OfficialGovTldRe) { $score += 55 }
  elseif ($h -match $script:KnownOfficialHostRe) { $score += 40 }
  else { $score += 10 }
  if ($url -match '(?i)\.pdf(\?|$)') { $score += 15 }
  $combo = "$label $url"
  if ($cat -eq "results") {
    if ($combo -match '(?i)check\s*result|download\s*result|score\s*card|merit\s*list|answer\s*key|cut\s*off|final\s*select') { $score += 75 }
    elseif ($combo -match '(?i)\bresult\b') { $score += 55 }
    elseif ($combo -match '(?i)notification|notice|pdf') { $score += 20 }
    elseif ($combo -match '(?i)official\s*website') { $score += 15 }
    if ($combo -match '(?i)apply\s*online|registration|new\s*reg|fill\s*form|admit\s*card|hall\s*ticket') { $score -= 70 }
  } elseif ($cat -eq "admit_cards") {
    if ($combo -match '(?i)admit\s*card|exam\s*city|hall\s*ticket|call\s*letter|dummy|admitlogin') { $score += 75 }
    elseif ($combo -match '(?i)exam\s*(?:date|notice|schedule)|mains?\s*exam|pre\s*exam|time\s*table|schedule') { $score += 65 }
    elseif ($combo -match '(?i)notification|notice|pdf') { $score += 22 }
    elseif ($combo -match '(?i)official\s*website') { $score += 15 }
    if ($combo -match '(?i)apply\s*online|registration|new\s*reg|check\s*result|score\s*card') { $score -= 70 }
  } else {
    if ($combo -match '(?i)apply\s*online|online\s*form|registration|otr|applicant\s*login|login|apply\s*for') { $score += 65 }
    elseif ($combo -match '(?i)notification|advertisement|notice|prospectus|brochure') { $score += 25 }
    elseif ($combo -match '(?i)official\s*website') { $score += 15 }
  }
  $pathPart = ($url -replace '^https?://[^/]+', '').Trim('/')
  if ($pathPart.Length -gt 2) { $score += 8 }
  return $score
}

function Pick-PurposeAndNotifUrls($cleanActs, [string]$cat) {
  if (-not $cleanActs -or $cleanActs.Count -eq 0) { return @{ direct = ""; notif = "" } }
  $matchFn = {
    param([string]$rx, [string]$exRx = "")
    foreach ($a in $cleanActs) {
      $txt = "$($a.label) $($a.url)"
      if ($exRx -and ($txt -match $exRx)) { continue }
      if ($txt -match $rx) { return "$($a.url)" }
    }
    return ""
  }
  $direct = ""
  $notif = ""
  if ($cat -eq "admit_cards") {
    $direct = & $matchFn '(?i)admit\s*card|hall\s*ticket|exam\s*city|call\s*letter|dummy|admitlogin' '(?i)apply\s*online|registration'
    if (-not $direct) { $direct = & $matchFn '(?i)exam\s*(?:date|notice|schedule)|mains?\s*exam|time\s*table|notice' '(?i)apply\s*online|registration|advt' }
    if (-not $direct) { $direct = & $matchFn '(?i)\.pdf(\?|$)' '(?i)apply\s*online|registration' }
    if (-not $direct) {
      $fallback = $cleanActs | Where-Object { "$($_.label) $($_.url)" -notmatch '(?i)apply\s*online|registration' } | Select-Object -First 1
      $direct = if ($fallback) { "$($fallback.url)" } else { "$($cleanActs[0].url)" }
    }
    $notif = & $matchFn '(?i)(?:exam|admit|schedule|date).*\.pdf|exam\s*notice|download\s*.*notice' '(?i)apply\s*online|registration'
    if (-not $notif) { $notif = & $matchFn '(?i)notification|advertisement|notice|\.pdf(\?|$)' '(?i)apply\s*online|registration' }
  } elseif ($cat -eq "results") {
    $direct = & $matchFn '(?i)check\s*result|download\s*result|score\s*card|merit\s*list|answer\s*key|cut\s*off|final\s*select|\bresult\b' '(?i)apply\s*online|registration|admit\s*card'
    if (-not $direct) { $direct = & $matchFn '(?i)\.pdf(\?|$)' '(?i)apply\s*online|registration|admit\s*card' }
    if (-not $direct) {
      $fallback = $cleanActs | Where-Object { "$($_.label) $($_.url)" -notmatch '(?i)apply\s*online|registration|admit\s*card' } | Select-Object -First 1
      $direct = if ($fallback) { "$($fallback.url)" } else { "$($cleanActs[0].url)" }
    }
    $notif = & $matchFn '(?i)(?:result|cutoff|merit|key|select).*\.pdf|result\s*notice|download\s*.*notice' '(?i)apply\s*online|registration'
    if (-not $notif) { $notif = & $matchFn '(?i)notification|advertisement|notice|\.pdf(\?|$)' '(?i)apply\s*online|registration' }
  } else {
    $direct = & $matchFn '(?i)apply\s*online|online\s*form|registration|otr|applicant|form|login' '(?i)official\s*website'
    if (-not $direct) { $direct = "$($cleanActs[0].url)" }
    $notif = & $matchFn '(?i)notification|advertisement|notice|prospectus|brochure|\.pdf(\?|$)' '(?i)apply\s*online|registration|login'
  }
  return @{ direct = $direct; notif = $notif }
}

$script:ParentOfficialMap = @(
  @{ re = '(?i)bpsconline\.bihar\.gov\.in'; url = 'https://bpsc.bihar.gov.in/' },
  @{ re = '(?i)onlinebssc\.com|bsscsteno\.cbrt\.co\.in|bsscfield\.cbrt\.co\.in'; url = 'https://bssc.bihar.gov.in/' },
  @{ re = '(?i)apply-csbc\.com'; url = 'https://csbc.bihar.gov.in/' },
  @{ re = '(?i)apply-bpssc\.com'; url = 'https://bpssc.bihar.gov.in/' },
  @{ re = '(?i)ibpsreg\.ibps\.in|ibpsonline\.ibps\.in'; url = 'https://www.ibps.in/' },
  @{ re = '(?i)upsconline\.nic\.in'; url = 'https://upsc.gov.in/' },
  @{ re = '(?i)exams\.nta\.nic\.in'; url = 'https://www.nta.ac.in/' },
  @{ re = '(?i)bsebdeled\.com|biharboardonline'; url = 'https://biharboardonline.com/' },
  @{ re = '(?i)sletregistration\.cbrt'; url = 'https://biharslet.com/' }
)

function Get-OfficialSiteUrl([string]$applyU, $actions = $null, [string]$explicitOfficial = "") {
  if ($explicitOfficial -and (Test-OfficialUrl $explicitOfficial)) { return $explicitOfficial }
  $bestSite = ""
  $bestS = -1
  if ($actions) {
    foreach ($a in $actions) {
      $u = Clean-OfficialUrl "$($a.url)"
      $lbl = "$($a.label)"
      if (-not $u -or -not (Test-OfficialUrl $u)) { continue }
      $h = Get-UrlHost $u
      $s = 0
      if ($lbl -match '(?i)official\s*(?:website|site|portal|home)|home\s*page') { $s += 70 }
      if ($h -match $script:OfficialGovTldRe) { $s += 50 }
      elseif ($h -match $script:KnownOfficialHostRe) { $s += 25 }
      $pathP = ($u -replace '^https?://[^/]+', '').Trim('/')
      if ($pathP.Length -le 2 -and $h -notmatch '(?i)digialm|ibpsreg|s3waas') { $s += 25 }
      if ($u -match '(?i)\.pdf(\?|$)|login|registration|apply') { $s -= 20 }
      if ($s -gt $bestS) { $bestS = $s; $bestSite = $u }
    }
  }
  if ($bestSite -and $bestS -ge 60) { return $bestSite }
  foreach ($m in $script:ParentOfficialMap) {
    if ($applyU -match $m.re) { return $m.url }
  }
  if ($actions) {
    foreach ($a in $actions) {
      $u = Clean-OfficialUrl "$($a.url)"
      $h = Get-UrlHost $u
      if ($h -match $script:OfficialGovTldRe -and $h -notmatch '(?i)s3waas|cdn|digialm') { return "https://$h/" }
    }
  }
  $h0 = Get-UrlHost $applyU
  if ($h0 -and ($h0 -match $script:OfficialGovTldRe) -and ($h0 -notmatch '(?i)s3waas|cdn')) { return "https://$h0/" }
  return $(if ($bestSite) { $bestSite } else { $applyU })
}

function Make-FeedItem($id, $title, $cat, $url, $source, $lastDateStr, $pubDate, $isNew, $univ = "", $summary = "", $uHint = "", [int]$rankIdx = 0, [double]$stepHours = 4.0) {
  $today = (Get-Date).Date
  $strictMode = ($cat -in @('admit_cards','results','universities'))
  $dt = Parse-LastDate "$title $lastDateStr" $strictMode
  $daysLeft = $null
  $closingSoon = $false
  $isExpired = $false
  $finalDateStr = if ($strictMode -and $lastDateStr -notmatch 'Last\s*Date') { "" } else { $lastDateStr }

  if ($dt) {
    $daysLeft = [int][Math]::Floor(($dt - $today).TotalDays)
    $finalDateStr = $dt.ToString("dd MMM yyyy")
    if ($daysLeft -lt 0) {
      $isExpired = $true
    } elseif ($daysLeft -le 5) {
      $closingSoon = $true
    }
  }

  $uMeta = if ($cat -eq "universities") { Extract-UnivMeta "$title" $uHint } else { $null }
  $sortTs = Get-PubTimestamp $pubDate $rankIdx $stepHours
  $nowMs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
  $computedNew = ($sortTs -gt 0 -and ($nowMs - $sortTs) -le (3 * 24 * 3600 * 1000) -and ($isNew -or $pubDate))
  $isBihar = ($cat -eq "bihar_special") -or ($source -match '(?i)FastJob\s*Bihar|BiharHelp|Bihar') -or ("$title $url" -match '(?i)\bbihar\b|\bbpsc\b|\bbssc\b|\bcsbc\b|\bbpssc\b|\bbtsc\b|\bbeltron\b|\bofss\b|\bbceceb\b|\bmedhasoft\b|\bpmsonline\b|\bbseb\b|\.bihar\.gov\.in|\.bih\.nic\.in')
  $cleanSource = if ($univ) { $univ } else { "Official Portal" }
  $cleanUrl = Clean-OfficialUrl $url
  if (-not $cleanUrl) { $cleanUrl = $url }
  $hostDom = Get-UrlHost $cleanUrl
  $vLevel = if ($hostDom -match $script:OfficialGovTldRe) { "govt" } else { "official" }
  $notifU = if ($cleanUrl -match '(?i)\.pdf(\?|$)') { $cleanUrl } else { "" }
  $offU = Get-OfficialSiteUrl $cleanUrl $null
  $cleanSummary = if ($summary) { ($summary -replace '(?i)The\s+post\s+.*?appeared\s+first\s+on.*$', '' -replace '(?i)\b(?:biharhelp\.in|biharhelp|freejobalert\.com|freejobalert|sarkariresult\.com|sarkariresult|fastjobsearchers|indgovtjobs)\b', '').Trim() } else { "" }

  return [PSCustomObject]@{
    id             = $id
    title          = $title
    category       = $cat
    url            = $cleanUrl
    applyUrl       = $cleanUrl
    officialUrl    = $offU
    notifUrl       = $notifU
    officialDomain = $hostDom
    verified       = $true
    verifiedLevel  = $vLevel
    source         = $cleanSource
    isBihar        = [bool]$isBihar
    univ           = $univ
    summary        = $cleanSummary
    lastDate    = $finalDateStr
    daysLeft    = $daysLeft
    closingSoon = $closingSoon
    isExpired   = $isExpired
    pubDate     = $pubDate
    sortTs      = $sortTs
    isNew       = [bool]$computedNew
    uPurpose    = if ($uMeta) { $uMeta.purpose } else { "" }
    uCourse     = if ($uMeta) { $uMeta.course } else { "" }
    uSem        = if ($uMeta) { $uMeta.sem } else { "" }
    uSession    = if ($uMeta) { $uMeta.session } else { "" }
  }
}

function Parse-SarkariPage($url, $defaultCategory, [int]$limit = 45) {
  $html = Fetch-Text $url
  $items = New-Object System.Collections.Generic.List[object]
  if (-not $html) { return $items }

  $skip = 'terms-and-conditions|privacy-policy|contact-us|contactus|about-us|disclaimer|sitemap|/latestjob/?$|/admitcard/?$|/result/?$|/admission/?$|/syllabus/?$|/answerkey/?$|/important/?$|/up-scholarship/?$|android-app|youtube|twitter|facebook|instagram|telegram'
  $linkMatches = [regex]::Matches($html, '<li[^>]*>\s*<a[^>]+href="(https?://(?:www\.)?sarkariresult\.com/[^"]+)"[^>]*>(.*?)</a>([^<]*)', 'IgnoreCase,Singleline')
  if ($linkMatches.Count -eq 0) {
    $linkMatches = [regex]::Matches($html, '<a[^>]+href="(https?://(?:www\.)?sarkariresult\.com/20\d{2}/[^"]+)"[^>]*>(.*?)</a>([^<]*)', 'IgnoreCase,Singleline')
  }

  $seen = @{}
  foreach ($m in $linkMatches) {
    $link = $m.Groups[1].Value.Trim()
    if ($link -match $skip) { continue }
    $rawTitle = Clean-Text $m.Groups[2].Value
    if ($rawTitle.Length -lt 10) { continue }
    if ($seen.ContainsKey($link)) { continue }
    $seen[$link] = $true

    $extra = Clean-Text $m.Groups[3].Value
    $cat = Classify-Title $rawTitle $defaultCategory
    $idx = $items.Count
    $pub = if ($idx -lt 6) { (Get-Date).ToString("dd MMM yyyy") } else { "" }
    $it = Make-FeedItem ("sr-" + [Math]::Abs($link.GetHashCode())) $rawTitle $cat $link "SarkariResult" $extra $pub ($idx -lt 6) "" "" "" $idx 4.0
    $items.Add($it)
    if ($items.Count -ge $limit) { break }
  }
  return $items
}

function Parse-FastJobSearchers([int]$limit = 34) {
  $items = New-Object System.Collections.Generic.List[object]
  $seen = @{}
  $skipPath = 'current-job|admit-card|results|syllabuses|admissions|contact-us|privacy-policy|disclaimer|syllabus'
  foreach ($src in @(
    @{ url = "https://www.fastjobsearchers.com/bihar"; tag = "FastJob Bihar" },
    @{ url = "https://www.fastjobsearchers.com/"; tag = "FastJob" }
  )) {
    $html = Fetch-Text $src.url
    if (-not $html) { continue }
    $ms = [regex]::Matches($html, '<li[^>]*>\s*<a[^>]+href="(https://www\.fastjobsearchers\.com/[^"]+)"[^>]*>(.*?)</a>([^<]*)', 'IgnoreCase,Singleline')
    foreach ($m in $ms) {
      $link = $m.Groups[1].Value.Trim()
      if ($link -match "/($skipPath|ap|assam|bihar|cg|delhi|jharkhand|haryana|hp|mp|odisha|rajasthan|tn|telangana|uk|up|wb)/?$") { continue }
      if ($link -notmatch '/(job|br|admitcard|admission|result|ssc|rrb|upsc)/' -and $link -notmatch 'scholarship|vidhan|deled|chsl') { continue }
      if ($seen.ContainsKey($link)) { continue }
      $rawTitle = Clean-Text $m.Groups[2].Value
      if ($rawTitle.Length -lt 10 -or $rawTitle -match '(?i)syllabus|question\s*paper') { continue }
      if ($rawTitle -match '\b202[0-4]\b' -and $rawTitle -notmatch '\b202[5-7]\b') { continue }
      $seen[$link] = $true

      $extra = Clean-Text $m.Groups[3].Value
      $cat = Classify-Title $rawTitle "forms"
      $idx = $items.Count
      $pub = if ($idx -lt 8) { (Get-Date).ToString("dd MMM yyyy") } else { "" }
      $it = Make-FeedItem ("fjs-" + [Math]::Abs($link.GetHashCode())) $rawTitle $cat $link $src.tag $extra $pub ($idx -lt 8) "" "" "" $idx 4.0
      $items.Add($it)
      if ($items.Count -ge $limit) { return $items }
    }
  }
  return $items
}

function Parse-BiharHelp([int]$limit = 16) {
  $items = New-Object System.Collections.Generic.List[object]
  $raw = Fetch-Text "https://biharhelp.in/wp-json/wp/v2/posts?per_page=$limit&_fields=id,date,link,title,excerpt"
  if (-not $raw) { return $items }
  try {
    $posts = $raw | ConvertFrom-Json
    $list = if ($posts -is [System.Array]) { $posts } else { @($posts) }
    foreach ($p in $list) {
      $title = Clean-Text "$($p.title.rendered)"
      $link = "$($p.link)".Trim()
      if (-not $title -or -not $link) { continue }
      if ($title -match '(?i)demanding\s*skills|best\s*laptop|smartphone|recharge\s*plan|share\s*price') { continue }
      $cat = Classify-Title $title "forms"
      $desc = Clean-Text "$($p.excerpt.rendered)"
      if ($desc.Length -gt 190) { $desc = $desc.Substring(0, 187) + "..." }
      $pub = ""
      try { $pub = ([DateTime]::Parse("$($p.date)")).ToString("dd MMM yyyy, hh:mm tt") } catch {}
      $it = Make-FeedItem ("bh-$($p.id)") $title $cat $link "BiharHelp" "" $pub ($items.Count -lt 6) "" $desc "" $items.Count 3.0
      $items.Add($it)
    }
  } catch {}
  return $items
}

function Parse-FreeJobAlert([int]$limit = 20) {
  $xmlStr = Fetch-Text "https://www.freejobalert.com/feed/"
  $items = New-Object System.Collections.Generic.List[object]
  if (-not $xmlStr) { return $items }
  try {
    $xml = [xml]$xmlStr
    $idx = 0
    foreach ($it in $xml.rss.channel.item) {
      $rawTitle = if ($it.title -is [System.Xml.XmlElement]) { $it.title.InnerText } else { "$($it.title)" }
      $title = [System.Web.HttpUtility]::HtmlDecode($rawTitle).Trim()
      $rawLink = if ($it.link -is [System.Xml.XmlElement]) { $it.link.InnerText } else { "$($it.link)" }
      $link = $rawLink.Trim()
      if (-not $title -or -not $link) { continue }
      $cat = Classify-Title $title "forms"
      $pub = ""
      try { $pub = ([DateTime]::Parse("$($it.pubDate)")).ToString("dd MMM yyyy, hh:mm tt") } catch { $pub = "$($it.pubDate)" }

      $rawDesc = if ($it.description -is [System.Xml.XmlElement]) { $it.description.InnerText } else { "$($it.description)" }
      $desc = Clean-Text $rawDesc
      $desc = ($desc -replace '(?i)The\s+post\s+.*?appeared\s+first\s+on.*$', '').Trim()
      if ($desc.Length -gt 190) { $desc = $desc.Substring(0, 187) + "..." }
      $ldMatch = ""
      if ($desc -match '(Last\s*Date\s*:?\s*[0-9]{1,2}[/\-\s][0-9A-Za-z]{2,9}[/\-\s]20[0-9]{2})') {
        $ldMatch = $Matches[1]
      }
      $obj = Make-FeedItem ("fja-" + [Math]::Abs($link.GetHashCode())) $title $cat $link "FreeJobAlert" $ldMatch $pub ($idx -lt 5) "" $desc "" $idx 3.0
      $items.Add($obj)
      $idx++
      if ($items.Count -ge $limit) { break }
    }
  } catch {}
  return $items
}

function Parse-IndGovtJobs([int]$limit = 12) {
  $raw = Fetch-Text "https://www.indgovtjobs.in/feeds/posts/default?alt=json&max-results=$limit"
  $items = New-Object System.Collections.Generic.List[object]
  if (-not $raw) { return $items }
  try {
    $j = $raw | ConvertFrom-Json
    foreach ($entry in $j.feed.entry) {
      $title = "$($entry.title.'$t')".Trim()
      $altLink = ($entry.link | Where-Object { $_.rel -eq 'alternate' } | Select-Object -First 1).href
      if (-not $title -or -not $altLink) { continue }
      $cat = Classify-Title $title "forms"
      $pub = ""
      try { $pub = ([DateTime]::Parse("$($entry.published.'$t')")).ToString("dd MMM yyyy, hh:mm tt") } catch {}
      $obj = Make-FeedItem ("igj-" + [Math]::Abs($altLink.GetHashCode())) $title $cat $altLink "IndGovtJobs" "" $pub ($items.Count -lt 3) "" "" "" $items.Count 4.0
      $items.Add($obj)
    }
  } catch {}
  return $items
}

function Parse-DirectOfficialGovt() {
  $items = New-Object System.Collections.Generic.List[object]

  # 1. BPSC Official (https://bpsc.bihar.gov.in/)
  $bpscH = Fetch-Text "https://bpsc.bihar.gov.in/"
  if ($bpscH) {
    $seenBpsc = @{}
    $idx = 0
    foreach ($m in [regex]::Matches($bpscH, '<a[^>]+href="([^"]*Notices[^"]*\.pdf)"[^>]*>([\s\S]*?)</a>', 'IgnoreCase')) {
      $href = $m.Groups[1].Value.Trim()
      $txt = Clean-Text $m.Groups[2].Value
      if ($txt.Length -lt 10) { continue }
      if ($href -notmatch '^http') { $href = "https://bpsc.bihar.gov.in/" + $href.TrimStart('/') }
      if ($seenBpsc.ContainsKey($href)) { continue }
      $seenBpsc[$href] = $true
      $pubStr = ""
      if ($href -match 'BPSC-(202\d)(\d{2})(\d{2})') { $pubStr = "$($Matches[3])-$($Matches[2])-$($Matches[1])" }
      $cat = Classify-Title $txt "forms"
      $applyU = if ($txt -match '(?i)apply|online\s*application|registration|otr') { "https://bpsconline.bihar.gov.in/" } else { $href }
      $it = Make-FeedItem ("bpsc-" + [Math]::Abs($href.GetHashCode())) "BPSC Official: $txt" $cat $applyU "BPSC Bihar" "" $pubStr ($seenBpsc.Count -le 5) "" "Official BPSC Bihar commission notice verified directly from bpsc.bihar.gov.in." "" $idx 8.0
      $it.officialUrl = "https://bpsc.bihar.gov.in/"
      $it.applyUrl = $applyU
      $it.notifUrl = $href
      $it.officialDomain = "bpsc.bihar.gov.in"
      $it.verifiedLevel = "govt"
      $items.Add($it)
      $idx++
      if ($seenBpsc.Count -ge 12) { break }
    }
  }

  # 2. BSSC Official (https://bssc.bihar.gov.in/NoticeBoard.htm)
  $bsscH = Fetch-Text "https://bssc.bihar.gov.in/NoticeBoard.htm"
  if ($bsscH) {
    $seenBssc = @{}
    $idx = 0
    foreach ($rm in [regex]::Matches($bsscH, '<tr[^>]*>([\s\S]*?)</tr>', 'IgnoreCase')) {
      $tr = $rm.Groups[1].Value
      if ($tr -notmatch '<a[^>]+href="([^"]+)"[^>]*>([\s\S]*?)</a>') { continue }
      $href = $Matches[1].Trim()
      $trTxt = Clean-Text $tr
      if ($trTxt.Length -lt 12) { continue }
      if ($href -notmatch '^http') { $href = "https://bssc.bihar.gov.in/" + $href.TrimStart('/') }
      if (-not (Test-OfficialUrl $href) -or $seenBssc.ContainsKey($href)) { continue }
      $seenBssc[$href] = $true
      $pubStr = ""
      if ($trTxt -match '\b(\d{2}-\d{2}-202\d)\b') { $pubStr = $Matches[1] }
      $cat = Classify-Title $trTxt "forms"
      $titleShort = if ($trTxt.Length -gt 150) { $trTxt.Substring(0, 150) } else { $trTxt }
      $it = Make-FeedItem ("bssc-of-" + [Math]::Abs($href.GetHashCode())) "BSSC Official: $titleShort" $cat $href "BSSC Bihar" "" $pubStr ($seenBssc.Count -le 5) "" "Official BSSC Bihar notice verified directly from bssc.bihar.gov.in." "" $idx 8.0
      $it.officialUrl = "https://bssc.bihar.gov.in/"
      $it.applyUrl = $href
      $it.notifUrl = if ($href -match '(?i)\.pdf$') { $href } else { "" }
      $it.officialDomain = "bssc.bihar.gov.in"
      $it.verifiedLevel = "govt"
      $items.Add($it)
      $idx++
      if ($seenBssc.Count -ge 12) { break }
    }
  }

  # 3. CSBC Official (https://csbc.bihar.gov.in/)
  $csbcH = Fetch-Text "https://csbc.bihar.gov.in/"
  if ($csbcH) {
    $seenCsbc = @{}
    $idx = 0
    foreach ($m in [regex]::Matches($csbcH, '<a[^>]+href="([^"]*Advt/[^"]*\.pdf)"[^>]*>([\s\S]*?)</a>', 'IgnoreCase')) {
      $href = $m.Groups[1].Value.Trim()
      $txt = Clean-Text $m.Groups[2].Value
      if ($txt.Length -lt 12) { continue }
      if ($href -notmatch '^http') { $href = "https://csbc.bihar.gov.in/" + $href.TrimStart('/') }
      if ($seenCsbc.ContainsKey($href)) { continue }
      $seenCsbc[$href] = $true
      $pubStr = ""
      if ($href -match '(\d{2}-\d{2}-202\d)') { $pubStr = $Matches[1] }
      $cat = Classify-Title $txt "forms"
      $titleShort = if ($txt.Length -gt 150) { $txt.Substring(0, 150) } else { $txt }
      $it = Make-FeedItem ("csbc-" + [Math]::Abs($href.GetHashCode())) "CSBC Bihar Police: $titleShort" $cat $href "CSBC Bihar Police" "" $pubStr ($seenCsbc.Count -le 4) "" "Official Bihar Police CSBC notice verified directly from csbc.bihar.gov.in." "" $idx 10.0
      $it.officialUrl = "https://csbc.bihar.gov.in/"
      $it.applyUrl = $href
      $it.notifUrl = $href
      $it.officialDomain = "csbc.bihar.gov.in"
      $it.verifiedLevel = "govt"
      $items.Add($it)
      $idx++
      if ($seenCsbc.Count -ge 8) { break }
    }
  }

  return $items
}

function Parse-BiharUniversities() {
  $items = New-Object System.Collections.Generic.List[object]

  # 1. Magadh University (Official NodeAPI JSON + Student Portal Services)
  foreach ($ep in @(
    @{ url = "https://magadhuniversity.ac.in/nodeapi/notice?type=Notice"; tag = "Notice" },
    @{ url = "https://magadhuniversity.ac.in/nodeapi/notice?type=Ug"; tag = "UG" },
    @{ url = "https://magadhuniversity.ac.in/nodeapi/notice?type=Pg"; tag = "PG" }
  )) {
    $raw = Fetch-Text $ep.url
    if ($raw) {
      try {
        $parsed = $raw | ConvertFrom-Json
        $limit = if ($parsed -is [System.Array]) { [Math]::Min(5, $parsed.Count) } elseif ($parsed) { 1 } else { 0 }
        for ($i = 0; $i -lt $limit; $i++) {
          $n = if ($parsed -is [System.Array]) { $parsed[$i] } else { $parsed }
          $link = if ($n.pdf) { "$($n.pdf)" } elseif ($n.url -and "$($n.url)" -match '^http') { "$($n.url)" } else { "https://magadhuniversity.ac.in/" }
          $cleanT = Clean-Text $n.title
          $title = "Magadh Univ ($($ep.tag)): $cleanT"
          $dtStr = if ($n.date) { "$($n.date)" } else { "" }
          $summary = "Magadh University Bodh Gaya ($($ep.tag)) official PDF/Notice ($dtStr)."
          $items.Add((Make-FeedItem ("mu-$($n.id)-$($ep.tag)") $title "universities" $link "Magadh University" "" $dtStr ($n.status -eq 'new') "Magadh University" $summary $ep.tag $i 6.0))
        }
      } catch {}
    }
  }

  $muSp = Fetch-Text "https://sportal.magadhuniversity.ac.in/"
  if ($muSp) {
    $seenMu = @{}
    $ms = [regex]::Matches($muSp, '<a[^>]+href="([^"]+\.php)"[^>]*>([\s\S]*?)</a>', 'IgnoreCase')
    foreach ($m in $ms) {
      $href = $m.Groups[1].Value.Trim()
      $txt = Clean-Text $m.Groups[2].Value
      if ($txt.Length -lt 6 -or $txt -match '(?i)home|login|about|contact|faq') { continue }
      if ($href -notmatch '^http') { $href = "https://sportal.magadhuniversity.ac.in/" + $href.TrimStart('/') }
      if ($seenMu.ContainsKey($href)) { continue }
      $seenMu[$href] = $true
      $title = "Magadh Univ Service: $txt"
      $items.Add((Make-FeedItem ("musp-" + [Math]::Abs($href.GetHashCode())) $title "universities" $href "Magadh University" "" "Active Portal" $false "Magadh University" "Magadh University student certificate / registration / marksheet apply portal." "UG & PG"))
      if ($seenMu.Count -ge 7) { break }
    }
  }

  # 2. Patliputra University (ppup.ac.in/notice-board REAL detailed notices + ppuponline.in quick links)
  $ppuBoard = Fetch-Text "https://ppup.ac.in/notice-board"
  if ($ppuBoard) {
    $seenPb = @{}
    $msB = [regex]::Matches($ppuBoard, '<li[^>]*>[\s\S]*?<a[^>]+href="([^"]*details/\d+[^"]*)"[^>]*>?([\s\S]*?)</a>[\s\S]{0,160}?Updated\s*On\s*:\s*([0-9\-/]+)', 'IgnoreCase')
    foreach ($m in $msB) {
      $href = $m.Groups[1].Value.Trim()
      $txt = Clean-Text $m.Groups[2].Value
      $dt = $m.Groups[3].Value.Trim()
      if ($txt.Length -lt 10 -or $seenPb.ContainsKey($href)) { continue }
      if ($href -notmatch '^http') { $href = "https://ppup.ac.in/" + $href.TrimStart('/') }
      $seenPb[$href] = $true
      $title = "PPU Notice: $txt"
      $items.Add((Make-FeedItem ("ppub-" + [Math]::Abs($href.GetHashCode())) $title "universities" $href "Patliputra University" "" $dt ($seenPb.Count -le 5) "Patliputra University" "Patliputra University Patna official notice ($dt)." "" $seenPb.Count 6.0))
      if ($seenPb.Count -ge 10) { break }
    }
  }

  $ppuO = Fetch-Text "https://ppuponline.in/"
  if ($ppuO) {
    $seenPpu = @{}
    $ms = [regex]::Matches($ppuO, '<a[^>]+href="([^"]*(?:Examination|Admit|Result|examination|admit|result)[^"]*)"[^>]*>([\s\S]*?)</a>', 'IgnoreCase')
    $cnt = 0
    foreach ($m in $ms) {
      $href = $m.Groups[1].Value.Trim()
      $txt = Clean-Text $m.Groups[2].Value
      if ($txt.Length -lt 8 -or $href -match '^#') { continue }
      if ($href -notmatch '^http') { $href = "https://ppuponline.in/" + $href.TrimStart('/') }
      if ($seenPpu.ContainsKey($href)) { continue }
      $seenPpu[$href] = $true
      $title = "PPU Link: $txt"
      $items.Add((Make-FeedItem ("ppu-" + [Math]::Abs($href.GetHashCode())) $title "universities" $href "Patliputra University" "" "Active Portal" ($cnt -lt 3) "Patliputra University" "Patliputra University (PPU) Patna student exam / admit card / result link."))
      $cnt++
      if ($cnt -ge 6) { break }
    }
  }

  # 3. Patna University (pup.ac.in)
  foreach ($puUrl in @("https://pup.ac.in/ImpNotificationPortal.aspx", "https://pup.ac.in/")) {
    $puHtml = Fetch-Text $puUrl
    if ($puHtml) {
      $seenPu = @{}
      $ms = [regex]::Matches($puHtml, '<a[^>]+href="([^"]*(?:UploadFile|ImpNotification|\.pdf)[^"]*)"[^>]*>([\s\S]*?)</a>', 'IgnoreCase')
      $cnt = 0
      foreach ($m in $ms) {
        $href = $m.Groups[1].Value.Trim()
        $txt = Clean-Text $m.Groups[2].Value
        if ($txt.Length -lt 8 -or $txt -match 'Vision Document|Message from Hon|NIRF') { continue }
        if ($href -notmatch '^http') { $href = "https://pup.ac.in/" + $href.TrimStart('/') }
        if ($seenPu.ContainsKey($href)) { continue }
        $seenPu[$href] = $true
        $title = "Patna Univ: $txt"
        $items.Add((Make-FeedItem ("pup-" + [Math]::Abs($href.GetHashCode())) $title "universities" $href "Patna University" "" "" ($cnt -lt 2) "Patna University" "Patna University (PU) official circular / notification PDF." "" ($cnt + 1) 48.0))
        $cnt++
        if ($cnt -ge 6) { break }
      }
      if ($cnt -gt 0) { break }
    }
  }

  return $items
}

function Add-UniqueLine($list, [string]$line) {
  $t = ($line -replace '\s+', ' ').Trim()
  $t = ($t -replace '(?i)\s*(?:More\s+(?:Eligibility|Details)\s+)*Read\s+the\s+(?:Full\s+)?Notification\.?$', '').Trim()
  if (-not $t -or $t.Length -lt 3) { return }
  if ($t -match '(?i)^Sarkari\s*Result|^WWW\.|Android\s*App|Apple\s*IOS|Telegram|WhatsApp|Interested\s*Candidates|Pay\s*the\s*Exam\s*Fee\s*Through|adsbygoogle|window\.adsbygoogle|Push\(\{\}\)|^Read\s*the\s*Notification|^Check\s*Your\s*Details') { return }
  if (-not $list.Contains($t)) { $list.Add($t) }
}

function Get-PostDetails([string]$targetUrl, [string]$itemCat = "forms", [string]$preHtml = "") {
  if (-not $preHtml -and $script:DetailsCache.ContainsKey($targetUrl)) {
    $cachedEntry = $script:DetailsCache[$targetUrl]
    if (((Get-Date) - $cachedEntry.at).TotalMinutes -lt 90) {
      return $cachedEntry.data
    }
  }

  if ($targetUrl -match '\.(pdf|jpg|jpeg|png)(\?|$)') {
    $directRes = [PSCustomObject]@{
      ok              = $true
      url             = $targetUrl
      shortInfo       = "Direct official Notification PDF / Circular image hai. Neeche button se turant kholein ya print karein."
      totalPost       = ""
      dates           = @()
      fees            = @()
      ageLimit        = @()
      eligibility     = @()
      vacancyTables   = @()
      documents       = @("Admit Card / Application Form Printout", "Valid Photo ID Proof (Aadhaar / PAN / Voter ID)", "Passport Size Photograph")
      highlights      = @("Direct official notification file link.")
      actions         = @([PSCustomObject]@{ label = "Open / Download Notification"; url = $targetUrl })
      applyUrl        = $targetUrl
      notificationUrl = $targetUrl
    }
    return $directRes
  }

  $html = if ($preHtml) { $preHtml } else { Fetch-Text $targetUrl }
  if (-not $html) {
    $fallbackUrl = if (Test-OfficialUrl $targetUrl) { Clean-OfficialUrl $targetUrl } else { "" }
    return [PSCustomObject]@{
      ok            = $false
      error         = "Could not load detail page"
      dates         = @()
      fees          = @()
      ageLimit      = @()
      eligibility   = @()
      vacancyTables = @()
      documents     = @()
      highlights    = @()
      actions       = if ($fallbackUrl) { @([PSCustomObject]@{ label = "Open Official Website"; url = $fallbackUrl }) } else { @() }
      applyUrl      = $fallbackUrl
    }
  }

  $dates = New-Object System.Collections.Generic.List[string]
  $fees = New-Object System.Collections.Generic.List[string]
  $ageLimit = New-Object System.Collections.Generic.List[string]
  $eligibility = New-Object System.Collections.Generic.List[string]
  $documents = New-Object System.Collections.Generic.List[string]
  $highlights = New-Object System.Collections.Generic.List[string]
  $actions = New-Object System.Collections.Generic.List[object]
  $vacancyTables = New-Object System.Collections.Generic.List[object]

  $shortInfo = ""
  $totalPost = ""
  $applyUrl = ""
  $notificationUrl = ""
  $seenAction = @{}

  $bodyHtml = [regex]::Replace($html, '<(?:header|nav|footer|aside|script|style)[^>]*>[\s\S]*?</(?:header|nav|footer|aside|script|style)>', ' ', 'IgnoreCase')

  # 1. Extract structured rows cleanly (avoids nested <table> regex cutoff)
  $trMatches = [regex]::Matches($html, '<tr[^>]*>((?:(?!<tr\b)[\s\S])*?)</tr>', 'IgnoreCase')
  $activeTable = $null
  $eligCol = -1
  foreach ($r in $trMatches) {
    $rowHtml = $r.Groups[1].Value
    $cells = [regex]::Matches($rowHtml, '<t[dh][^>]*>([\s\S]*?)</t[dh]>', 'IgnoreCase')
    if ($cells.Count -eq 0) { continue }

    $rowTextClean = Clean-Text $rowHtml
    $anchors = [regex]::Matches($rowHtml, '<a[^>]+href="(https?://[^"]+)"[^>]*>(.*?)</a>', 'IgnoreCase,Singleline')
    if ($anchors.Count -gt 0 -and $cells.Count -le 2 -and $rowTextClean.Length -le 130 -and $rowTextClean -match '(?i)Apply\s*Online|Download\s*Admit|Exam\s*City|Check\s*Result|Download\s*Notification|Official\s*Website|Download\s*Form|OTR|Registration|Login|Click\s*Here|Download\s*Exam|Notice|PDF' -and $rowTextClean -notmatch '(?i)Eligibility|Qualification|Passed|Degree|Graduate|Master|Short\s*Information|Age\s*Limit|Application\s*Fee') {
      $addedLink = $false
      foreach ($a in $anchors) {
        $href = Clean-OfficialUrl $a.Groups[1].Value
        if (-not (Test-OfficialUrl $href) -or $href -match 'sarkariresult\.com/tools') { continue }
        $aText = Clean-Text $a.Groups[2].Value
        $lbl = if ($aText -and $aText -notmatch '(?i)^(?:Click\s*Here|Download\s*Now)(\s*To.*)?$') { $aText } else { ($rowTextClean -replace '(?i)(?:Click\s*Here|Download\s*Now)(\s*To)?', '').Trim() }
        if (-not $lbl -or $lbl.Length -lt 3) { $lbl = "Official Link" }
        if ($lbl.Length -gt 65) { $lbl = $lbl.Substring(0, 62) + "..." }
        if (-not $applyUrl -and "$rowTextClean $lbl" -match '(?i)Apply\s*Online|Exam\s*City|Admit\s*Card|Check\s*Result|Registration') { $applyUrl = $href }
        if (-not $notificationUrl -and "$rowTextClean $lbl $href" -match '(?i)Notification|Notice|\.pdf') { $notificationUrl = $href }
        if (-not $seenAction.ContainsKey($href)) {
          $seenAction[$href] = $true
          $sc = Get-OfficialLinkScore $href "$lbl $rowTextClean" $itemCat
          $actions.Add([PSCustomObject]@{ label = $lbl; url = $href; score = $sc })
          $addedLink = $true
        }
      }
      if ($addedLink) { continue }
    }

    if ($rowTextClean -match '(?i)Vacancy\s*Details.*Total\s*:?\s*([0-9,]+\s*Post)' -and -not $totalPost) {
      $totalPost = $Matches[1].Trim()
    }

    $cellTexts = @()
    $hasLongOrListCell = $false
    foreach ($c in $cells) {
      $ct = Clean-Text $c.Groups[1].Value
      $cellTexts += $ct
      if ($ct.Length -gt 75 -or $c.Groups[1].Value -match '(?i)<li\b') { $hasLongOrListCell = $true }
    }
    $joinedHead = ($cellTexts -join " | ")

    if ($cellTexts.Count -ge 2 -and -not $hasLongOrListCell -and $joinedHead -match '(?i)Post\s*Name|Category|\bUR\b|\bOBC\b|\bEBC\b|\bEWS\b|\bSC\b|\bST\b|Total\s*Post|Trade\s*Name|Eligibility|Qualification' -and $joinedHead -notmatch '(?i)Important\s*Dates|Application\s*Fee|Short\s*Information|Age\s*Limit') {
      if ($activeTable -and $activeTable.rows.Count -gt 0) { $vacancyTables.Add($activeTable) }
      $tTitle = if ($joinedHead -match '(?i)\bUR\b|\bEWS\b|\bBC\b|\bSC\b|\bST\b') { "Category-Wise Seat / Vacancy Details" } else { "Post-Wise Vacancy & Eligibility" }
      $eligCol = -1
      for ($ci = 0; $ci -lt $cellTexts.Count; $ci++) {
        if ($cellTexts[$ci] -match '(?i)Eligibility|Qualification|Education|Degree|Required') { $eligCol = $ci; break }
      }
      $activeTable = [PSCustomObject]@{
        title   = $tTitle
        headers = @($cellTexts)
        rows    = (New-Object System.Collections.Generic.List[object])
      }
      continue
    }

    if ($activeTable) {
      if ($cellTexts.Count -ge 2 -and $joinedHead -notmatch '(?i)How\s*to\s*Fill|Important\s*Links|Sarkari\s*Result|Interested\s*Candidates|Some\s*Useful|Important\s*Dates|Application\s*Fee') {
        if ($cellTexts[0].Length -ge 2) { $activeTable.rows.Add(@($cellTexts)) }
        if ($eligCol -ge 0 -and $eligCol -lt $cellTexts.Count -and $cellTexts[$eligCol].Length -ge 3) {
          Add-UniqueLine $eligibility "$($cellTexts[0]): $($cellTexts[$eligCol])"
        } elseif ($activeTable.headers.Count -eq 3 -and $cellTexts.Count -ge 3 -and $cellTexts[2].Length -ge 4) {
          Add-UniqueLine $eligibility "$($cellTexts[0]) ($($cellTexts[1]) Post): $($cellTexts[2])"
        }
      } else {
        if ($activeTable.rows.Count -gt 0) { $vacancyTables.Add($activeTable) }
        $activeTable = $null
        $eligCol = -1
      }
    }

    if ($cells.Count -eq 2 -and $cellTexts[0] -match '(?i)Short\s*Information' -and -not $shortInfo -and $cellTexts[1].Length -gt 20) {
      $v = $cellTexts[1]
      $shortInfo = if ($v.Length -gt 320) { $v.Substring(0, 317) + "..." } else { $v }
      continue
    }

    if ($cells.Count -eq 2 -and $cellTexts[0].Length -ge 3 -and $cellTexts[0].Length -le 60 -and $cellTexts[1].Length -ge 1 -and $cellTexts[1].Length -le 600 -and ($cells[0].Groups[1].Value -notmatch '<li')) {
      $k = $cellTexts[0]; $v = $cellTexts[1]; $kv = "${k}: ${v}"
      if ($k -match '(?i)Short\s*Information' -and -not $shortInfo -and $v.Length -gt 20) {
        $shortInfo = if ($v.Length -gt 320) { $v.Substring(0, 317) + "..." } else { $v }
        continue
      }
      if ($k -match '(?i)Total\s*Post|Vacanc' -and -not $totalPost) { $totalPost = $v }
      if ($k -match '(?i)Date|Slip|Begin|Last|Exam|Schedule') { Add-UniqueLine $dates $kv }
      elseif ($k -match '(?i)Fee|Payment|Charge') { Add-UniqueLine $fees $kv }
      elseif ($k -match '(?i)Age') { Add-UniqueLine $ageLimit $kv }
      elseif ($k -match '(?i)Eligibility|Qualification|Education|Who\s*Can\s*Apply') { Add-UniqueLine $eligibility $kv }
      continue
    }

    foreach ($c in $cells) {
      $cHtml = $c.Groups[1].Value
      $cLines = Html-ToLines $cHtml
      if ($cLines.Count -eq 0) { continue }
      $first = $cLines[0]

      if ($first -match '(?i)^Short\s*Information') {
        $joined = ($cLines | Select-Object -Skip 1) -join ' '
        if (-not $shortInfo -and $joined.Length -gt 20) {
          $shortInfo = if ($joined.Length -gt 320) { $joined.Substring(0, 317) + "..." } else { $joined }
        }
        continue
      }
      if ($first -match '(?i)Important\s*Dates') {
        foreach ($ln in ($cLines | Select-Object -Skip 1)) {
          if ($ln.Length -le 135 -and $ln -match '(?i)\d{2,4}|Before\s*Exam|As\s*per\s*Schedule|Notified\s*Soon|Begin|Last\s*Date|Exam\s*Date|Admit\s*Card|Result') { Add-UniqueLine $dates $ln }
        }
      }
      elseif ($first -match '(?i)Application\s*Fee|Exam\s*Fee') {
        foreach ($ln in ($cLines | Select-Object -Skip 1)) { Add-UniqueLine $fees $ln }
      }
      elseif ($first -match '(?i)Age\s*Limit') {
        foreach ($ln in ($cLines | Select-Object -Skip 1)) { Add-UniqueLine $ageLimit $ln }
      }
      elseif ($first -match '(?i)Eligibility|Educational?\s*Qualif|Who\s*Can\s*Apply') {
        foreach ($ln in ($cLines | Select-Object -Skip 1)) { if ($ln.Length -ge 4) { Add-UniqueLine $eligibility $ln } }
      }
      elseif ($first -match '(?i)How\s*to\s*|Documents|Document\s*Required') {
        foreach ($ln in ($cLines | Select-Object -Skip 1)) {
          if ($ln -match '(?i)Document|Photo|Sign|Marksheet|Aadhaar|Certificate|ID\s*Proof|Thumb|Print') {
            $docClean = $ln -replace '(?i)^Kindly\s*(Check|Ready|Scan)\s*(and\s*)?(Collect|Scan)?\s*(the\s*)?(All\s*)?(Document)?\s*(Related\s*to\s*Recruitment\s*Form)?\s*[–\-:]*\s*', ''
            Add-UniqueLine $documents $docClean
          }
        }
      }
    }
  }
  if ($activeTable -and $activeTable.rows.Count -gt 0) { $vacancyTables.Add($activeTable) }

  # 2. Article / Blog headings & lists fallback (BiharHelp, FastJobSearchers, IndGovtJobs, FreeJobAlert)
  try {
    $headings = [regex]::Matches($html, '<h([2-4])[^>]*>([\s\S]{3,160}?)</h\1>[\s\S]{0,500}?<ul[^>]*>([\s\S]{5,3500}?)</ul>', 'IgnoreCase', [TimeSpan]::FromMilliseconds(800))
    foreach ($hm in $headings) {
      $sec = Clean-Text $hm.Groups[2].Value
      $lis = [regex]::Matches($hm.Groups[3].Value, '<li[^>]*>([\s\S]{3,400}?)</li>', 'IgnoreCase')
      foreach ($li in $lis) {
        $txt = Clean-Text $li.Groups[1].Value
        if ($txt.Length -lt 5 -or $txt.Length -gt 240) { continue }
        if ($sec -match '(?i)Important\s*Date|Date|Schedule|Exam') { Add-UniqueLine $dates $txt }
        elseif ($sec -match '(?i)Fee') { Add-UniqueLine $fees $txt }
        elseif ($sec -match '(?i)Age') { Add-UniqueLine $ageLimit $txt }
        elseif ($sec -match '(?i)Eligibil|Qualif|Who\s*Can\s*Apply|Post') { Add-UniqueLine $eligibility $txt }
        elseif ($sec -match '(?i)Document|Kagazat') { Add-UniqueLine $documents $txt }
        else { Add-UniqueLine $highlights $txt }
      }
    }
  } catch {}

  # 3. Fallback anchors for Apply / Notification / Exam City if table didn't catch them
  if ($actions.Count -eq 0) {
    $allLinks = [regex]::Matches($html, '<a[^>]+href="(https?://[^"]+)"[^>]*>(.*?)</a>', 'IgnoreCase,Singleline')
    foreach ($a in $allLinks) {
      $href = $a.Groups[1].Value.Trim()
      $lbl = Clean-Text $a.Groups[2].Value
      if ($href -match $spamLinks -or $href -eq $targetUrl -or $lbl.Length -lt 4) { continue }
      if ($lbl -match '(?i)Apply\s*Online|Official\s*Website|Notification|Admit\s*Card|Exam\s*City|Download\s*PDF|Check\s*Result') {
        if (-not $seenAction.ContainsKey($href)) {
          $seenAction[$href] = $true
          $actions.Add([PSCustomObject]@{ label = $lbl; url = $href })
        }
      }
      if ($actions.Count -ge 6) { break }
    }
  }

  # 4. Standard Cyber Cafe Documents fallback when notification didn't list individual docs cleanly
  if ($documents.Count -le 1) {
    $lowUrl = ($targetUrl + " " + $shortInfo).ToLowerInvariant()
    if ($lowUrl -match 'admit|exam-city|hall-ticket|result') {
      Add-UniqueLine $documents "Registration Number / Application ID & Date of Birth / Password"
      Add-UniqueLine $documents "Original Valid Photo ID Proof (Aadhaar Card / Voter ID / PAN / DL)"
      Add-UniqueLine $documents "2 Passport Size Color Photographs (Same as Form)"
    } else {
      Add-UniqueLine $documents "Passport Size Recent Color Photo & Signature (Hindi/English)"
      Add-UniqueLine $documents "Aadhaar Card / Valid Photo ID Proof"
      Add-UniqueLine $documents "10th / 12th / Graduation Marksheet & Certificate (As per Eligibility)"
      Add-UniqueLine $documents "Caste / NCL / EWS / Niwas (Domicile) Certificate (If Category Benefit Claimed)"
      Add-UniqueLine $documents "Active Mobile Number & Email ID (For OTP & Admit Card Alerts)"
    }
  }

  # Scan all content anchors for official websites/PDFs (WordPress/Blogger portals like BiharHelp, FreeJobAlert, IndGovtJobs)
  foreach ($mA in [regex]::Matches($bodyHtml, '<a[^>]+href="(https?://[^"]+)"[^>]*>([\s\S]*?)</a>', 'IgnoreCase')) {
    $href = Clean-OfficialUrl $mA.Groups[1].Value
    if (-not $href -or $seenAction.ContainsKey($href) -or -not (Test-OfficialUrl $href)) { continue }
    $at = Clean-Text $mA.Groups[2].Value
    $startPos = [Math]::Max(0, $mA.Index - 100)
    $ctxBefore = Clean-Text ($bodyHtml.Substring($startPos, $mA.Index - $startPos))
    $hostName = Get-UrlHost $href
    $hasGovDom = ($hostName -match $script:OfficialGovTldRe) -or ($hostName -match $script:KnownOfficialHostRe)
    $ctxTail = if ($ctxBefore.Length -gt 60) { $ctxBefore.Substring($ctxBefore.Length - 60) } else { $ctxBefore }
    $comboTxt = "$ctxTail $at"
    if (-not $hasGovDom -and "$comboTxt $href" -notmatch '(?i)Apply|Official|Admit|Result|Notification|Exam|Registration|Login|Website|\.pdf(\?|$)') { continue }
    if ($at -match $script:GenericLinkTxtRe -and $ctxBefore.Length -ge 4) {
      $parts = @($ctxBefore -split '[:|\-–—•]')
      $tail = $parts[$parts.Length - 1].Trim()
      $lbl = if ($tail.Length -ge 3 -and $tail.Length -le 55) { $tail } elseif ($at) { $at } else { $hostName }
    } else {
      $lbl = if ($at) { $at } else { $hostName }
    }
    if ($lbl -match $script:GenericLinkTxtRe) {
      $lbl = if ($href -match '(?i)\.pdf(\?|$)') { "Official Notification PDF" } else { "Official Portal ($hostName)" }
    }
    if ($lbl.Length -gt 65) { $lbl = $lbl.Substring(0, 62) + "..." }
    $seenAction[$href] = $true
    $sc = Get-OfficialLinkScore $href "$lbl $comboTxt" $itemCat
    $actions.Add([PSCustomObject]@{ label = $lbl; url = $href; score = $sc })
  }

  $sortedActs = @($actions | Sort-Object -Property score -Descending | Select-Object -First 8)
  $cleanActs = @($sortedActs | ForEach-Object { [PSCustomObject]@{ label = $_.label; url = $_.url } })
  $bestUrl = if ($cleanActs.Count -gt 0) { $cleanActs[0].url } else { "" }
  $picked = Pick-PurposeAndNotifUrls $cleanActs $itemCat
  $directApply = if ($picked.direct) { $picked.direct } else { $bestUrl }
  if ($picked.notif) {
    $notificationUrl = $picked.notif
  } elseif (-not $notificationUrl) {
    $notifObj = $cleanActs | Where-Object { "$($_.label) $($_.url)" -match '(?i)Notification|Notice|\.pdf' } | Select-Object -First 1
    if ($notifObj) { $notificationUrl = $notifObj.url }
  }
  $orgOfficialSite = Get-OfficialSiteUrl $directApply $cleanActs

  $result = [PSCustomObject]@{
    ok              = $true
    url             = $directApply
    officialUrl     = $orgOfficialSite
    shortInfo       = $shortInfo
    totalPost       = $totalPost
    dates           = @($dates | Select-Object -First 10)
    fees            = @($fees | Select-Object -First 10)
    ageLimit        = @($ageLimit | Select-Object -First 6)
    eligibility     = @($eligibility | Select-Object -First 10)
    vacancyTables   = @($vacancyTables | Where-Object { $_.rows.Count -gt 0 } | Select-Object -First 3)
    documents       = @($documents | Select-Object -First 8)
    highlights      = @($highlights | Select-Object -First 12)
    actions         = $cleanActs
    applyUrl        = $directApply
    notificationUrl = $notificationUrl
  }
  $script:DetailsCache[$targetUrl] = @{ at = (Get-Date); data = $result }
  if ($directApply -and $directApply -ne $targetUrl) {
    $script:DetailsCache[$directApply] = @{ at = (Get-Date); data = $result }
  }
  return $result
}

function Get-LiveFeeds([bool]$forceRefresh = $false) {
  if (-not $forceRefresh -and (Test-Path $CachePath)) {
    $ageMins = ((Get-Date) - (Get-Item $CachePath).LastWriteTime).TotalMinutes
    if ($ageMins -lt 55) {
      $cached = Read-JsonFile $CachePath $null
      if ($cached -and $cached.items -and $cached.items.Count -gt 0 -and $null -ne $cached.expiredHidden -and $cached.schemaVer -ge 8) {
        Sync-DetailsCacheFromDisk
        return $cached
      }
    }
  }

  $all = New-Object System.Collections.Generic.List[object]
  foreach ($x in (Parse-DirectOfficialGovt)) { $all.Add($x) }
  foreach ($x in (Parse-BiharUniversities)) { $all.Add($x) }
  foreach ($x in (Parse-SarkariPage "https://www.sarkariresult.com/latestjob/" "forms" 85)) { $all.Add($x) }
  foreach ($x in (Parse-SarkariPage "https://www.sarkariresult.com/admitcard/" "admit_cards" 45)) { $all.Add($x) }
  foreach ($x in (Parse-SarkariPage "https://www.sarkariresult.com/admission/" "admission" 30)) { $all.Add($x) }
  foreach ($x in (Parse-SarkariPage "https://www.sarkariresult.com/result/" "results" 24)) { $all.Add($x) }
  foreach ($x in (Parse-FastJobSearchers 34)) { $all.Add($x) }
  foreach ($x in (Parse-BiharHelp 16)) { $all.Add($x) }
  foreach ($x in (Parse-FreeJobAlert 18)) { $all.Add($x) }
  foreach ($x in (Parse-IndGovtJobs 10)) { $all.Add($x) }

  $candidates = New-Object System.Collections.Generic.List[object]
  $seenListing = @{}
  $expiredHidden = 0
  foreach ($item in $all) {
    if ($item.isExpired) {
      $expiredHidden++
      continue
    }
    if (-not $seenListing.ContainsKey($item.url)) {
      $seenListing[$item.url] = $true
      $candidates.Add($item)
    }
  }

  # Parallel async HTTP fetch for all non-university / non-direct-govt aggregator detail pages
  $toResolve = @($candidates | Where-Object { $_.category -ne 'universities' -and -not (Test-OfficialUrl $_.url) -and $_.url -notmatch '(?i)\.(pdf|jpg|jpeg|png)(\?|$)' })
  $rawHtmlMap = @{}
  $fastHttp = New-Object System.Net.Http.HttpClient
  $fastHttp.Timeout = [TimeSpan]::FromSeconds(8)
  $fastHttp.DefaultRequestHeaders.UserAgent.ParseAdd("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 Chrome/131.0.0.0 Safari/537.36")
  try {
    $batchSize = 20
    for ($off = 0; $off -lt $toResolve.Count; $off += $batchSize) {
      $endIdx = [Math]::Min($toResolve.Count - 1, $off + $batchSize - 1)
      $batch = $toResolve[$off..$endIdx]
      $taskMap = @()
      foreach ($it in $batch) {
        try {
          $taskMap += [PSCustomObject]@{ url = $it.url; task = $fastHttp.GetStringAsync($it.url) }
        } catch {}
      }
      foreach ($tm in $taskMap) {
        try {
          $h = $tm.task.GetAwaiter().GetResult()
          if ($h) { $rawHtmlMap[$tm.url] = $h }
        } catch {}
      }
    }
  } finally {
    $fastHttp.Dispose()
  }

  $active = New-Object System.Collections.Generic.List[object]
  $seenKey = @{}
  $detailsById = @{}
  $droppedNonOfficial = 0

  foreach ($it in $candidates) {
    $listingUrl = $it.url
    $det = $null
    if ($rawHtmlMap.ContainsKey($listingUrl)) {
      $det = Get-PostDetails $listingUrl $it.category $rawHtmlMap[$listingUrl]
    }
    if ($it.category -ne 'universities' -and -not (Test-OfficialUrl $listingUrl)) {
      $bestU = if ($det -and $det.applyUrl) { "$($det.applyUrl)" } else { "" }
      $offU = if ($det -and $det.officialUrl) { "$($det.officialUrl)" } else { "" }
      if (-not $bestU -or -not (Test-OfficialUrl $bestU)) {
        $droppedNonOfficial++
        continue
      }
      if (-not $offU -or -not (Test-OfficialUrl $offU)) {
        $offU = Get-OfficialSiteUrl $bestU $(if ($det) { $det.actions } else { $null })
      }
      $it.url = $bestU
      $it.applyUrl = $bestU
      $it.officialUrl = $offU
      $it.notifUrl = if ($det -and $det.notificationUrl) { "$($det.notificationUrl)" } else { "" }
      $dom1 = Get-UrlHost $offU
      $dom2 = Get-UrlHost $bestU
      $it.officialDomain = if ($dom1) { $dom1 } else { $dom2 }
      $it.verified = $true
      $it.verifiedLevel = if ($dom2 -match $script:OfficialGovTldRe -or $dom1 -match $script:OfficialGovTldRe) { "govt" } else { "official" }
      if ("$bestU $offU" -match '(?i)\.bihar\.gov\.in|\.bih\.nic\.in|onlinebssc|biharboard|ofssbihar|sletregistration') {
        $it.isBihar = $true
      }
    } elseif (-not (Test-OfficialUrl $listingUrl)) {
      $droppedNonOfficial++
      continue
    } elseif (-not $it.officialUrl) {
      $it.applyUrl = $listingUrl
      $it.officialUrl = Get-OfficialSiteUrl $listingUrl
      $dom0 = Get-UrlHost $it.officialUrl
      $it.officialDomain = if ($dom0) { $dom0 } else { (Get-UrlHost $listingUrl) }
      $it.verified = $true
      $it.verifiedLevel = if ($it.officialDomain -match $script:OfficialGovTldRe) { "govt" } else { "official" }
    }

    $dKey = "$($it.title.ToLowerInvariant())|$($it.url)"
    if ($seenKey.ContainsKey($dKey)) { continue }
    $seenKey[$dKey] = $true

    if ($det) {
      $det.url = $it.url
      if ($det.dates) {
        foreach ($dLn in $det.dates) {
          if ($dLn -match '(?i)Post\s*Date|Update') {
            $cleanD = ($dLn -replace '(?i)Post\s*Date\s*/?\s*Update\s*:?', '').Trim()
            $tsDet = Get-PubTimestamp $cleanD
            if ($tsDet -gt 0) {
              $it.sortTs = $tsDet
              $it.pubDate = [DateTimeOffset]::FromUnixTimeMilliseconds([long]$tsDet).ToLocalTime().ToString("dd MMM yyyy, hh:mm tt")
              $nowMs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
              $it.isNew = (($nowMs - $tsDet) -le (3 * 24 * 3600 * 1000))
            }
            break
          }
        }
      }
      $qual = ""
      if ($det.eligibility -and $det.eligibility.Count -gt 0) {
        $qual = "$($det.eligibility[0])"
      } elseif ($det.vacancyTables) {
        foreach ($tbl in $det.vacancyTables) {
          $ec = -1
          for ($hi = 0; $hi -lt $tbl.headers.Count; $hi++) {
            if ($tbl.headers[$hi] -match '(?i)Eligibility|Qualification|Education|Degree') { $ec = $hi; break }
          }
          if ($ec -ge 0 -and $tbl.rows.Count -gt 0 -and $tbl.rows[0].Count -gt $ec) {
            $qual = "$($tbl.rows[0][$ec])"
            if ($qual) { break }
          }
        }
      }
      if ($qual) {
        $qual = ($qual -replace '^[^:]{2,35}:\s*', '').Trim()
        if ($qual.Length -gt 70) { $qual = $qual.Substring(0, 67) + "..." }
        $it | Add-Member -NotePropertyName qualification -NotePropertyValue $qual -Force
      }
      $detailsById[$it.id] = $det
      $script:DetailsById[$it.id] = $det
    }
    $active.Add($it)
  }

  # Strict latest-first ordering across every source & category
  $sortedActive = @($active | Sort-Object -Property @{ Expression = { if ($null -ne $_.sortTs) { [long]$_.sortTs } else { [long]0 } }; Descending = $true })

  if ($sortedActive.Count -eq 0 -and (Test-Path $CachePath)) {
    $fallback = Read-JsonFile $CachePath $null
    if ($fallback) { return $fallback }
  }

  if ($detailsById.Count -gt 0) {
    Write-JsonFile $DetailsCachePath $detailsById
    if (Test-Path (Split-Path $PubDetailsCachePath)) {
      Write-JsonFile $PubDetailsCachePath $detailsById
    }
  }

  $payload = [PSCustomObject]@{
    schemaVer          = 8
    fetchedAt          = (Get-Date).ToString("dd MMM yyyy, hh:mm:ss tt")
    fetchedIso         = (Get-Date).ToString("o")
    count              = $sortedActive.Count
    expiredHidden      = $expiredHidden
    droppedNonOfficial = $droppedNonOfficial
    items              = $sortedActive
  }
  Write-JsonFile $CachePath $payload
  if (Test-Path (Split-Path $PubFeedsPath)) {
    Write-JsonFile $PubFeedsPath $payload
  }
  return $payload
}

function Send-Response($ctx, [int]$statusCode, [string]$contentType, [byte[]]$bytes, [string]$cacheControl = "no-store", [string]$setCookie = "") {
  $resp = $ctx.Response
  $resp.StatusCode = $statusCode
  $resp.ContentType = $contentType
  $resp.Headers.Add("Cache-Control", $cacheControl)
  if ($setCookie) { $resp.Headers.Add("Set-Cookie", $setCookie) }
  $resp.ContentLength64 = $bytes.Length
  if ($ctx.Request.HttpMethod -ne "HEAD" -and $bytes.Length -gt 0) {
    $resp.OutputStream.Write($bytes, 0, $bytes.Length)
  }
  $resp.OutputStream.Close()
}

function Send-Json($ctx, $obj, [int]$status = 200, [string]$setCookie = "") {
  $json = $obj | ConvertTo-Json -Depth 12
  $bytes = [System.Text.Encoding]::UTF8.GetBytes($json)
  Send-Response $ctx $status "application/json; charset=utf-8" $bytes "no-store" $setCookie
}

function Get-RandomHex([int]$byteCount = 16) {
  $bytes = New-Object byte[] $byteCount
  $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
  $rng.GetBytes($bytes)
  $rng.Dispose()
  return ([BitConverter]::ToString($bytes) -replace '-', '').ToLowerInvariant()
}

function Test-TimingSafeEqual([string]$a, [string]$b) {
  if ($null -eq $a -or $null -eq $b -or $a.Length -ne $b.Length) { return $false }
  $diff = 0
  for ($i = 0; $i -lt $a.Length; $i++) { $diff = $diff -bor ([int][char]$a[$i] -bxor [int][char]$b[$i]) }
  return ($diff -eq 0)
}

function Get-PasswordHash([string]$password, [string]$salt) {
  $sha = [System.Security.Cryptography.SHA256]::Create()
  $cur = "$salt`:$password"
  for ($i = 0; $i -lt 2000; $i++) {
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($cur)
    $hashBytes = $sha.ComputeHash($bytes)
    $cur = ([BitConverter]::ToString($hashBytes) -replace '-', '').ToLowerInvariant()
  }
  $sha.Dispose()
  return $cur
}

function ConvertTo-Base64Url([byte[]]$bytes) {
  return [Convert]::ToBase64String($bytes).Replace('+', '-').Replace('/', '_').TrimEnd('=')
}

function ConvertFrom-Base64Url([string]$s) {
  $pad = '=' * ((4 - ($s.Length % 4)) % 4)
  return [Convert]::FromBase64String($s.Replace('-', '+').Replace('_', '/') + $pad)
}

function Get-HmacSig([string]$data, [string]$secret) {
  $hmac = New-Object System.Security.Cryptography.HMACSHA256 (,[System.Text.Encoding]::UTF8.GetBytes($secret))
  $sigBytes = $hmac.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($data))
  $hmac.Dispose()
  return (ConvertTo-Base64Url $sigBytes)
}

function New-AdminCookie($adminObj, [int]$maxAge = 604800) {
  $exp = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() + ([int64]$maxAge * 1000)
  $payloadJson = @{ u = "$($adminObj.userId)"; exp = $exp } | ConvertTo-Json -Compress
  $payloadB64 = ConvertTo-Base64Url ([System.Text.Encoding]::UTF8.GetBytes($payloadJson))
  $sig = Get-HmacSig $payloadB64 "$($adminObj.sessionSecret)"
  return "sdc_admin=$payloadB64.$sig; Path=/; HttpOnly; SameSite=Lax; Max-Age=$maxAge"
}

function Get-AdminSession($req, $adminObj) {
  if (-not $adminObj -or -not $adminObj.sessionSecret) { return $null }
  $cookieHdr = $req.Headers["Cookie"]
  if (-not $cookieHdr) { return $null }
  $token = ""
  foreach ($part in ($cookieHdr -split ';')) {
    $kv = $part.Trim() -split '=', 2
    if ($kv.Count -eq 2 -and $kv[0] -eq 'sdc_admin') { $token = $kv[1]; break }
  }
  $dot = $token.IndexOf('.')
  if ($dot -le 0) { return $null }
  $payloadB64 = $token.Substring(0, $dot)
  $sigB64 = $token.Substring($dot + 1)
  try {
    $expected = Get-HmacSig $payloadB64 "$($adminObj.sessionSecret)"
    if (-not (Test-TimingSafeEqual $sigB64 $expected)) { return $null }
    $payload = ([System.Text.Encoding]::UTF8.GetString((ConvertFrom-Base64Url $payloadB64))) | ConvertFrom-Json
    $nowMs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    if (-not $payload -or $nowMs -gt [int64]$payload.exp) { return $null }
    if (-not (Test-TimingSafeEqual "$($payload.u)" "$($adminObj.userId)")) { return $null }
    return @{ authenticated = $true; userId = "$($adminObj.userId)" }
  } catch { return $null }
}

function Read-Body($req) {
  $sr = New-Object System.IO.StreamReader($req.InputStream, $req.ContentEncoding)
  $txt = $sr.ReadToEnd()
  $sr.Close()
  return $txt
}

function Get-MimeType($filePath) {
  switch ([System.IO.Path]::GetExtension($filePath).ToLowerInvariant()) {
    ".html" { return "text/html; charset=utf-8" }
    ".css"  { return "text/css; charset=utf-8" }
    ".js"   { return "application/javascript; charset=utf-8" }
    ".mjs"  { return "application/javascript; charset=utf-8" }
    ".wasm" { return "application/wasm" }
    ".onnx" { return "application/octet-stream" }
    ".json" { return "application/json; charset=utf-8" }
    ".png"  { return "image/png" }
    ".jpg"  { return "image/jpeg" }
    ".jpeg" { return "image/jpeg" }
    ".webp" { return "image/webp" }
    ".svg"  { return "image/svg+xml" }
    ".ico"  { return "image/x-icon" }
    default { return "application/octet-stream" }
  }
}

function Send-LocalResetEmail($adminObj, [string]$toEmail, [string]$resetUrl) {
  $subject = "Sargam Digital Cafe — Admin Password Reset Link"
  $bodyTxt = "Sargam Digital Cafe Admin Password Reset`n`nApna naya Admin User ID aur Password set karne ke liye is link ko kholein (15 minutes tak valid):`n$resetUrl`n`nAgar aapne yeh request nahi ki toh ignore karein."
  if ($adminObj.mailerUrl) {
    $payload = @{ secret = "$($adminObj.mailerSecret)"; to = $toEmail; subject = $subject; text = $bodyTxt; html = "<p><a href='$resetUrl'>Reset Admin Password</a></p>" } | ConvertTo-Json
    $null = Invoke-RestMethod -Uri "$($adminObj.mailerUrl)" -Method Post -ContentType "application/json" -Body $payload -TimeoutSec 15
    return
  }
  if ($adminObj.smtpUser -and $adminObj.smtpPass) {
    $msg = New-Object System.Net.Mail.MailMessage
    $msg.From = "$($adminObj.smtpUser)"
    $msg.To.Add($toEmail)
    $msg.Subject = $subject
    $msg.Body = $bodyTxt
    $smtp = New-Object System.Net.Mail.SmtpClient("smtp.gmail.com", 587)
    $smtp.EnableSsl = $true
    $smtp.Credentials = New-Object System.Net.NetworkCredential("$($adminObj.smtpUser)", "$($adminObj.smtpPass)")
    $smtp.Send($msg)
    $msg.Dispose(); $smtp.Dispose()
    return
  }
  throw "Local recovery email / mailer abhi setup nahi hai. Admin Panel me email settings save karein."
}

if ($ScrapeOnly) {
  try {
    [System.IO.File]::WriteAllText($SyncLockPath, "$PID", [System.Text.UTF8Encoding]::new($false))
    $res = Get-LiveFeeds $true
    Write-Output "Synced feeds=$($res.count) expiredHidden=$($res.expiredHidden) at $($res.fetchedAt)"
  } finally {
    Remove-Item $SyncLockPath -Force -ErrorAction SilentlyContinue
  }
  exit 0
}

Sync-DetailsCacheFromDisk

function Invoke-AutoSyncIfStale {
  $needsSync = $false
  if (-not (Test-Path $CachePath)) {
    $needsSync = $true
  } else {
    try {
      $ageMins = ((Get-Date) - (Get-Item $CachePath).LastWriteTime).TotalMinutes
      if ($ageMins -ge 55) { $needsSync = $true }
    } catch { $needsSync = $true }
  }
  if ($needsSync) {
    $null = Start-BackgroundScrape
  }
}

$listener = New-Object System.Net.HttpListener
$listener.Prefixes.Add("http://localhost:$Port/")
$listener.Prefixes.Add("http://127.0.0.1:$Port/")
$listener.Start()
Write-Output "Sargam Digital Cafe v4 running at http://localhost:$Port/"
Invoke-AutoSyncIfStale

try {
  while ($listener.IsListening) {
    $async = $listener.BeginGetContext($null, $null)
    while (-not $async.AsyncWaitHandle.WaitOne(15000)) {
      Invoke-AutoSyncIfStale
      if (-not $listener.IsListening) { break }
    }
    if (-not $listener.IsListening) { break }
    $ctx = $listener.EndGetContext($async)
    Invoke-AutoSyncIfStale
    $req = $ctx.Request
    $path = $req.Url.AbsolutePath.ToLowerInvariant()
    $method = $req.HttpMethod.ToUpperInvariant()

    try {
      if ($path -eq "/api/health") {
        Send-Json $ctx @{ ok = $true; mode = "local"; version = 5; hasStore = $true; time = (Get-Date).ToString("o") }
      }
      elseif ($path -eq "/api/auth/status" -and $method -eq "GET") {
        $adminObj = Read-JsonFile $AdminPath $null
        $sess = Get-AdminSession $req $adminObj
        Send-Json $ctx @{
          ok            = $true
          mode          = "local"
          hasStore      = $true
          initialized   = [bool]$adminObj
          authenticated = [bool]$sess
          userId        = if ($sess) { $sess.userId } else { "" }
        }
      }
      elseif ($path -eq "/api/auth/setup" -and $method -eq "POST") {
        $existing = Read-JsonFile $AdminPath $null
        if ($existing) {
          Send-Json $ctx @{ ok = $false; error = "Admin pehle se setup hai. Login karein." } 403
        } else {
          $body = (Read-Body $req) | ConvertFrom-Json
          $uid = "$($body.userId)".Trim()
          $pwd = "$($body.password)"
          if ($uid.Length -lt 3 -or $pwd.Length -lt 6) {
            Send-Json $ctx @{ ok = $false; error = "User ID kam se kam 3 aur Password 6 characters ka rakhein." } 400
          } else {
            $salt = Get-RandomHex 16
            $sec = Get-RandomHex 32
            $adminObj = [PSCustomObject]@{
              userId        = $uid
              adminEmail    = if ($body.adminEmail) { "$($body.adminEmail)".Trim() } else { "" }
              salt          = $salt
              hash          = (Get-PasswordHash $pwd $salt)
              sessionSecret = $sec
              createdAt     = (Get-Date).ToString("o")
            }
            Write-JsonFile $AdminPath $adminObj
            $cookie = New-AdminCookie $adminObj
            Send-Json $ctx @{ ok = $true; authenticated = $true; userId = $uid } 200 $cookie
          }
        }
      }
      elseif ($path -eq "/api/auth/login" -and $method -eq "POST") {
        $adminObj = Read-JsonFile $AdminPath $null
        if (-not $adminObj) {
          Send-Json $ctx @{ ok = $false; error = "Pehle Admin User ID aur Password setup karein." } 400
        } else {
          $body = (Read-Body $req) | ConvertFrom-Json
          $uid = "$($body.userId)".Trim()
          $pwd = "$($body.password)"
          $hash = Get-PasswordHash $pwd "$($adminObj.salt)"
          if ((Test-TimingSafeEqual $uid "$($adminObj.userId)") -and (Test-TimingSafeEqual $hash "$($adminObj.hash)")) {
            $cookie = New-AdminCookie $adminObj
            Send-Json $ctx @{ ok = $true; authenticated = $true; userId = "$($adminObj.userId)" } 200 $cookie
          } else {
            Send-Json $ctx @{ ok = $false; error = "Galat User ID ya Password." } 401
          }
        }
      }
      elseif ($path -eq "/api/auth/logout" -and $method -eq "POST") {
        Send-Json $ctx @{ ok = $true; authenticated = $false } 200 "sdc_admin=; Path=/; HttpOnly; SameSite=Lax; Max-Age=0"
      }
      elseif ($path -eq "/api/auth/request-reset" -and $method -eq "POST") {
        $adminObj = Read-JsonFile $AdminPath $null
        if (-not $adminObj -or -not $adminObj.adminEmail -or (-not $adminObj.mailerUrl -and -not ($adminObj.smtpUser -and $adminObj.smtpPass))) {
          Send-Json $ctx @{ ok = $false; error = "Local recovery email/mailer set nahi hai (ya data\\admin.json delete karke reset kar sakte hain)." } 503
        } else {
          $body = (Read-Body $req) | ConvertFrom-Json
          $inpEmail = "$($body.email)".Trim().ToLowerInvariant()
          if (-not $inpEmail -or $inpEmail -notmatch '@') {
            Send-Json $ctx @{ ok = $false; error = "Sahi registered email daalein." } 400
          } else {
            if (Test-TimingSafeEqual $inpEmail "$($adminObj.adminEmail)".Trim().ToLowerInvariant()) {
              $rawTok = Get-RandomHex 32
              $tokHash = Get-PasswordHash $rawTok "reset-v1"
              $adminObj | Add-Member -NotePropertyName resetHash -NotePropertyValue $tokHash -Force
              $adminObj | Add-Member -NotePropertyName resetExp -NotePropertyValue ([DateTimeOffset]::UtcNow.AddMinutes(15).ToUnixTimeMilliseconds()) -Force
              Write-JsonFile $AdminPath $adminObj
              $resetUrl = "http://localhost:$Port/?reset_token=$rawTok"
              Send-LocalResetEmail $adminObj "$($adminObj.adminEmail)" $resetUrl
            }
            Send-Json $ctx @{ ok = $true; message = "Agar yeh email registered Admin Email se match karta hai, toh reset link bhej diya gaya hai." }
          }
        }
      }
      elseif ($path -eq "/api/auth/reset-password" -and $method -eq "POST") {
        $adminObj = Read-JsonFile $AdminPath $null
        $body = (Read-Body $req) | ConvertFrom-Json
        $rawTok = "$($body.token)".Trim()
        $newUid = "$($body.newUserId)".Trim()
        $newPwd = "$($body.newPassword)"
        if ($rawTok.Length -lt 32) {
          Send-Json $ctx @{ ok = $false; error = "Invalid reset token." } 400
        } elseif ($newUid.Length -lt 3 -or $newPwd.Length -lt 6) {
          Send-Json $ctx @{ ok = $false; error = "User ID kam se kam 3 aur Password 6 characters ka rakhein." } 400
        } else {
          $tokHash = Get-PasswordHash $rawTok "reset-v1"
          $nowMs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
          if (-not $adminObj -or -not $adminObj.resetHash -or $nowMs -gt [int64]$adminObj.resetExp -or -not (Test-TimingSafeEqual $tokHash "$($adminObj.resetHash)")) {
            Send-Json $ctx @{ ok = $false; error = "Reset link galat ya expire ho chuka hai." } 400
          } else {
            $salt = Get-RandomHex 16
            $sec = Get-RandomHex 32
            $adminObj.userId = $newUid
            $adminObj.salt = $salt
            $adminObj.hash = (Get-PasswordHash $newPwd $salt)
            $adminObj.sessionSecret = $sec
            $adminObj | Add-Member -NotePropertyName resetHash -NotePropertyValue "" -Force
            $adminObj | Add-Member -NotePropertyName resetExp -NotePropertyValue 0 -Force
            Write-JsonFile $AdminPath $adminObj
            $cookie = New-AdminCookie $adminObj
            Send-Json $ctx @{ ok = $true; authenticated = $true; userId = $newUid } 200 $cookie
          }
        }
      }
      elseif ($path -eq "/api/auth/recovery-config" -and $method -eq "POST") {
        $adminObj = Read-JsonFile $AdminPath $null
        $sess = Get-AdminSession $req $adminObj
        if (-not $sess) { Send-Json $ctx @{ ok = $false; error = "Admin login required." } 401 } else {
          $body = (Read-Body $req) | ConvertFrom-Json
          if ($null -ne $body.adminEmail) { $adminObj | Add-Member -NotePropertyName adminEmail -NotePropertyValue "$($body.adminEmail)".Trim() -Force }
          if ($null -ne $body.mailerUrl)  { $adminObj | Add-Member -NotePropertyName mailerUrl -NotePropertyValue "$($body.mailerUrl)".Trim() -Force }
          if ($null -ne $body.smtpUser)   { $adminObj | Add-Member -NotePropertyName smtpUser -NotePropertyValue "$($body.smtpUser)".Trim() -Force }
          if ($body.smtpPass)             { $adminObj | Add-Member -NotePropertyName smtpPass -NotePropertyValue "$($body.smtpPass)".Trim() -Force }
          Write-JsonFile $AdminPath $adminObj
          Send-Json $ctx @{ ok = $true }
        }
      }
      elseif ($path -eq "/api/auth/change-password" -and $method -eq "POST") {
        $adminObj = Read-JsonFile $AdminPath $null
        $sess = Get-AdminSession $req $adminObj
        if (-not $sess) {
          Send-Json $ctx @{ ok = $false; error = "Admin login required." } 401
        } else {
          $body = (Read-Body $req) | ConvertFrom-Json
          $curPwd = "$($body.currentPassword)"
          $newUid = if ($body.newUserId) { "$($body.newUserId)".Trim() } else { "$($adminObj.userId)" }
          $newPwd = "$($body.newPassword)"
          $curHash = Get-PasswordHash $curPwd "$($adminObj.salt)"
          if (-not (Test-TimingSafeEqual $curHash "$($adminObj.hash)")) {
            Send-Json $ctx @{ ok = $false; error = "Purana password galat hai." } 401
          } elseif ($newUid.Length -lt 3 -or $newPwd.Length -lt 6) {
            Send-Json $ctx @{ ok = $false; error = "User ID kam se kam 3 aur Password 6 characters ka rakhein." } 400
          } else {
            $salt = Get-RandomHex 16
            $sec = Get-RandomHex 32
            $nextObj = [PSCustomObject]@{
              userId        = $newUid
              salt          = $salt
              hash          = (Get-PasswordHash $newPwd $salt)
              sessionSecret = $sec
              updatedAt     = (Get-Date).ToString("o")
            }
            Write-JsonFile $AdminPath $nextObj
            $cookie = New-AdminCookie $nextObj
            Send-Json $ctx @{ ok = $true; userId = $newUid } 200 $cookie
          }
        }
      }
      elseif ($path -eq "/api/feeds" -and $method -eq "GET") {
        $force = ($req.QueryString["refresh"] -eq "1")
        if ($force) {
          $feeds = Get-LiveFeeds $true
          Send-Json $ctx $feeds
        } else {
          $cached = $null
          $ageMins = 9999
          if (Test-Path $CachePath) {
            $ageMins = ((Get-Date) - (Get-Item $CachePath).LastWriteTime).TotalMinutes
            $cached = Read-JsonFile $CachePath $null
          }
          if ($cached -and $cached.items -and $cached.items.Count -gt 0 -and $null -ne $cached.expiredHidden -and $cached.schemaVer -ge 8) {
            Sync-DetailsCacheFromDisk
            if ($ageMins -ge 55) {
              $started = Start-BackgroundScrape
              $cached | Add-Member -NotePropertyName syncing -NotePropertyValue ([bool]($started -or (Test-ScrapeRunning))) -Force
            }
            Send-Json $ctx $cached
          } else {
            $feeds = Get-LiveFeeds $true
            Send-Json $ctx $feeds
          }
        }
      }
      elseif ($path -eq "/api/details" -and $method -eq "GET") {
        $id = $req.QueryString["id"]
        $u = $req.QueryString["url"]
        if ($id) {
          Sync-DetailsCacheFromDisk
          if ($script:DetailsById.ContainsKey($id)) {
            Send-Json $ctx $script:DetailsById[$id]
            continue
          }
        }
        if (-not $u) { Send-Json $ctx @{ ok = $false; error = "Missing url" } 400 }
        else { Send-Json $ctx (Get-PostDetails $u) }
      }
      elseif ($path -eq "/api/config" -and $method -eq "GET") {
        $cfg = Read-JsonFile $ConfigPath @{ cafeName = "Sargam Digital Cafe"; tagline = ""; phone = ""; address = ""; tickerNote = ""; logoFile = ""; hiddenSections = @("resume_tools", "bg_remover", "doc_scanner") }
        if ($null -eq $cfg.hiddenSections) {
          $cfg | Add-Member -NotePropertyName hiddenSections -NotePropertyValue @("resume_tools", "bg_remover", "doc_scanner") -Force
        }
        Send-Json $ctx $cfg
      }
      elseif ($path -eq "/api/config" -and $method -eq "POST") {
        $sess = Get-AdminSession $req (Read-JsonFile $AdminPath $null)
        if (-not $sess) { Send-Json $ctx @{ ok = $false; error = "Admin login required." } 401 } else {
        $body = (Read-Body $req) | ConvertFrom-Json
        $cfg = Read-JsonFile $ConfigPath @{ cafeName = "Sargam Digital Cafe"; tagline = ""; phone = ""; address = ""; tickerNote = ""; logoFile = ""; hiddenSections = @() }
        if ($null -ne $body.cafeName)       { $cfg.cafeName = "$($body.cafeName)".Trim() }
        if ($null -ne $body.tagline)        { $cfg.tagline = "$($body.tagline)".Trim() }
        if ($null -ne $body.phone)          { $cfg.phone = "$($body.phone)".Trim() }
        if ($null -ne $body.address)        { $cfg | Add-Member -NotePropertyName address -NotePropertyValue "$($body.address)".Trim() -Force }
        if ($null -ne $body.tickerNote)     { $cfg.tickerNote = "$($body.tickerNote)".Trim() }
        if ($null -ne $body.hiddenSections) {
          $hs = @($body.hiddenSections | ForEach-Object { "$_".Trim() } | Where-Object { $_ })
          $cfg | Add-Member -NotePropertyName hiddenSections -NotePropertyValue $hs -Force
        }
        Write-JsonFile $ConfigPath $cfg
        Send-Json $ctx @{ ok = $true; config = $cfg }
        }
      }
      elseif ($path -eq "/api/logo" -and $method -eq "POST") {
        $sess = Get-AdminSession $req (Read-JsonFile $AdminPath $null)
        if (-not $sess) { Send-Json $ctx @{ ok = $false; error = "Admin login required." } 401 } else {
        $body = (Read-Body $req) | ConvertFrom-Json
        $dataUrl = "$($body.dataUrl)"
        if ($dataUrl -match '^data:image/(png|jpeg|jpg|webp|svg\+xml);base64,(.+)$') {
          $ext = switch ($matches[1]) {
            "jpeg" { "jpg" }
            "svg+xml" { "svg" }
            default { $matches[1] }
          }
          $imgBytes = [Convert]::FromBase64String($matches[2])
          Get-ChildItem $DataDir -Filter "logo.*" -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue
          $logoName = "logo.$ext"
          $logoPath = Join-Path $DataDir $logoName
          [System.IO.File]::WriteAllBytes($logoPath, $imgBytes)

          $cfg = Read-JsonFile $ConfigPath @{ cafeName = "Sargam Digital Cafe"; tagline = ""; phone = ""; address = ""; tickerNote = ""; logoFile = "" }
          $cfg.logoFile = $logoName
          Write-JsonFile $ConfigPath $cfg
          Send-Json $ctx @{ ok = $true; logoUrl = "/logo/$logoName?v=$([DateTimeOffset]::UtcNow.ToUnixTimeSeconds())" }
        } else {
          Send-Json $ctx @{ ok = $false; error = "Invalid image format. Use PNG, JPG, WEBP, or SVG." } 400
        }
        }
      }
      elseif ($path -eq "/api/custom" -and $method -eq "GET") {
        $sess = Get-AdminSession $req (Read-JsonFile $AdminPath $null)
        $items = @(Read-JsonFile $CustomPath @())
        if (-not $sess) {
          $cfg = Read-JsonFile $ConfigPath @{}
          $hs = @('resume_tools', 'bg_remover', 'doc_scanner')
          if ($cfg -and $null -ne $cfg.hiddenSections) { $hs = @($cfg.hiddenSections) }
          $aiLocked = ($hs -contains 'resume_tools') -or ($hs -contains 'doc_scanner')
          $items = @($items | Where-Object {
            (-not [bool]$_.adminOnly) -and ($hs -notcontains $_.category) -and (-not ($hs -contains 'doc_scanner' -and $_.url -eq './doc-scanner.html')) -and (-not ($aiLocked -and "$($_.url)" -match '(?i)#ai-photo-maker|resume\.html|biodata\.html|photo-sheet\.html|doc-scanner\.html'))
          })
        }
        Send-Json $ctx @{ items = $items }
      }
      elseif ($path -eq "/api/custom" -and $method -eq "POST") {
        $sess = Get-AdminSession $req (Read-JsonFile $AdminPath $null)
        if (-not $sess) { Send-Json $ctx @{ ok = $false; error = "Admin login required." } 401 } else {
        $body = (Read-Body $req) | ConvertFrom-Json
        $items = [System.Collections.Generic.List[object]]::new()
        foreach ($x in @(Read-JsonFile $CustomPath @())) { $items.Add($x) }

        if ($body.action -eq "togglePin" -and $body.id) {
          foreach ($it in $items) {
            if ($it.id -eq $body.id) { $it.pinned = -not [bool]$it.pinned }
          }
          Write-JsonFile $CustomPath $items
          Send-Json $ctx @{ ok = $true; items = $items }
        } elseif ($body.action -eq "toggleAdminOnly" -and $body.id) {
          foreach ($it in $items) {
            if ($it.id -eq $body.id) {
              $nextVal = -not [bool]$it.adminOnly
              $it | Add-Member -NotePropertyName adminOnly -NotePropertyValue $nextVal -Force
            }
          }
          Write-JsonFile $CustomPath $items
          Send-Json $ctx @{ ok = $true; items = $items }
        } else {
          $title = "$($body.title)".Trim()
          $url = "$($body.url)".Trim()
          if (-not $title -or -not $url) {
            Send-Json $ctx @{ ok = $false; error = "Title and URL are required." } 400
          } else {
            if ($url -notmatch '^https?://') { $url = "https://$url" }
            $dt = Parse-LastDate "$title $($body.badge)"
            $daysLeft = if ($dt) { [int][Math]::Floor(($dt - (Get-Date).Date).TotalDays) } else { $null }
            $newItem = [PSCustomObject]@{
              id          = "cust-" + [Guid]::NewGuid().ToString("N").Substring(0, 8)
              title       = $title
              category    = if ($body.category) { "$($body.category)" } else { "forms" }
              url         = $url
              badge       = if ($body.badge) { "$($body.badge)".Trim() } else { "Cafe Link" }
              lastDate    = if ($dt) { $dt.ToString("dd MMM yyyy") } else { "" }
              daysLeft    = $daysLeft
              closingSoon = ($null -ne $daysLeft -and $daysLeft -ge 0 -and $daysLeft -le 5)
              summary     = if ($body.summary) { "$($body.summary)".Trim() } else { "" }
              fee         = if ($body.fee) { "$($body.fee)".Trim() } else { "" }
              eligibility = if ($body.eligibility) { "$($body.eligibility)".Trim() } else { "" }
              seats       = if ($body.seats) { "$($body.seats)".Trim() } else { "" }
              docs        = if ($body.docs) { "$($body.docs)".Trim() } else { "" }
              pinned      = [bool]$body.pinned
              adminOnly   = [bool]$body.adminOnly
              source      = "Sargam Cafe"
              sortTs      = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
              pubDate     = (Get-Date).ToString("dd MMM yyyy, hh:mm tt")
            }
            $items.Insert(0, $newItem)
            Write-JsonFile $CustomPath $items
            Send-Json $ctx @{ ok = $true; item = $newItem; items = $items }
          }
        }
        }
      }
      elseif ($path -eq "/api/custom" -and $method -eq "DELETE") {
        $sess = Get-AdminSession $req (Read-JsonFile $AdminPath $null)
        if (-not $sess) { Send-Json $ctx @{ ok = $false; error = "Admin login required." } 401 } else {
        $delId = $req.QueryString["id"]
        $items = @((Read-JsonFile $CustomPath @()) | Where-Object { $_.id -ne $delId })
        Write-JsonFile $CustomPath $items
        Send-Json $ctx @{ ok = $true; items = $items }
        }
      }
      elseif ($path -like "/logo/*") {
        $fname = Split-Path -Leaf $path
        $logoPath = Join-Path $DataDir $fname
        if ((Test-Path $logoPath) -and ($fname -match '^logo\.(png|jpg|webp|svg)$')) {
          $bytes = [System.IO.File]::ReadAllBytes($logoPath)
          Send-Response $ctx 200 (Get-MimeType $logoPath) $bytes
        } else {
          Send-Response $ctx 404 "text/plain" ([System.Text.Encoding]::UTF8.GetBytes("Not found"))
        }
      }
      else {
        $rel = if ($path -eq "/") { "index.html" } else { $path.TrimStart('/') -replace '/', '\' }
        $filePath = Join-Path $PublicDir $rel
        if ((Test-Path $filePath) -and -not (Get-Item $filePath).PSIsContainer) {
          $bytes = [System.IO.File]::ReadAllBytes($filePath)
          $cc = if ($path -like "/lib/*") { "public, max-age=604800" } else { "no-store" }
          Send-Response $ctx 200 (Get-MimeType $filePath) $bytes $cc
        } else {
          Send-Response $ctx 404 "text/plain" ([System.Text.Encoding]::UTF8.GetBytes("404 Not Found"))
        }
      }
    } catch {
      try { Send-Json $ctx @{ ok = $false; error = "$_" } 500 } catch { try { $ctx.Response.Abort() } catch {} }
    }
  }
} finally {
  $listener.Stop()
  $listener.Close()
}
