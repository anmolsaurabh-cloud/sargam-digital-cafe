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
$AnalyticsPath = Join-Path $DataDir "analytics.json"
$ApprovalsPath = Join-Path $DataDir "approvals.json"
$PubApprovalsPath = Join-Path (Join-Path $PublicDir "data") "approvals.json"

if (-not (Test-Path $DataDir)) { New-Item -Path $DataDir -ItemType Directory -Force | Out-Null }

Add-Type -AssemblyName System.Net.Http
Add-Type -AssemblyName System.Web
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 -bor [Net.SecurityProtocolType]::Tls11

$script:HttpClient = New-Object System.Net.Http.HttpClient
$script:HttpClient.Timeout = [TimeSpan]::FromSeconds(5)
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

function Fetch-Text([string]$url, [int]$timeoutSec = 7) {
  try {
    $task = $script:HttpClient.GetStringAsync($url)
    $res = $task.GetAwaiter().GetResult()
    if ($res -and $res.Length -gt 100) { return $res }
  } catch {}
  try {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = "curl.exe"
    $psi.Arguments = "-fsSLk --compressed --connect-timeout 4 --max-time $timeoutSec -A `"Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 Chrome/131.0.0.0 Safari/537.36`" -H `"Accept-Language: en-IN,en-US;q=0.9,en;q=0.8`" `"$url`""
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $false
    $psi.CreateNoWindow = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $proc = [System.Diagnostics.Process]::Start($psi)
    $out = $proc.StandardOutput.ReadToEnd()
    $null = $proc.WaitForExit(($timeoutSec + 3) * 1000)
    if ($proc.ExitCode -eq 0 -and $out -and $out.Length -gt 100) { return $out }
  } catch {}
  return $null
}

function Resolve-AbsUrl([string]$baseUrl, [string]$rel) {
  if (-not $rel) { return "" }
  $r = $rel.Trim()
  try {
    return ([Uri]::new([Uri]$baseUrl, $r)).AbsoluteUri
  } catch {
    return $r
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
  $norm = ($text -replace '\s+', ' ').Trim()
  $formats = @('dd/MM/yyyy','d/M/yyyy','dd-MM-yyyy','d-M-yyyy','dd.MM.yyyy','d.M.yyyy','yyyy-MM-dd','dd/MM/yy','d/M/yy','dd-MMM-yyyy','d-MMM-yyyy','dd MMM yyyy','d MMM yyyy','dd-MMM-yy','dd MMMM yyyy','d MMMM yyyy','dd-MMMM-yyyy','d-MMMM-yyyy')
  $cultures = [System.Globalization.CultureInfo]::InvariantCulture

  $patterns = New-Object System.Collections.Generic.List[string]
  $patterns.Add('(?:Last|Walk-in)\s*Date[^0-9A-Za-z]{0,12}([0-9]{1,2}[/\-\.][0-9]{1,2}[/\-\.][0-9]{2,4})')
  $patterns.Add('(?:Last|Walk-in)\s*Date[^0-9A-Za-z]{0,12}([0-9]{1,2}[\s\-][A-Za-z]{3,9}[\s\-][0-9]{2,4})')
  if (-not $strictLastDateOnly) {
    $patterns.Add('\b([0-9]{1,2}[/\-\.][0-9]{1,2}[/\-\.]20[0-9]{2})\b')
    $patterns.Add('\b(20[0-9]{2}-[0-9]{1,2}-[0-9]{1,2})\b')
    $patterns.Add('\b([0-9]{1,2}\s+[A-Za-z]{3,9}\s+20[0-9]{2})\b')
    $patterns.Add('\b([0-9]{1,2}-[A-Za-z]{3,9}-20[0-9]{2})\b')
  }

  $found = New-Object System.Collections.Generic.List[DateTime]
  foreach ($pat in $patterns) {
    foreach ($m in [regex]::Matches($norm, $pat, 'IgnoreCase')) {
      $raw = ($m.Groups[1].Value -replace '\s+', ' ').Trim()
      $parsed = $false
      foreach ($fmt in $formats) {
        $dt = [DateTime]::MinValue
        if ([DateTime]::TryParseExact($raw, $fmt, $cultures, [System.Globalization.DateTimeStyles]::None, [ref]$dt)) {
          $found.Add($dt.Date)
          $parsed = $true
          break
        }
      }
      if (-not $parsed) {
        try { $found.Add(([DateTime]::Parse($raw, $cultures)).Date) } catch {}
      }
    }
  }
  if ($found.Count -gt 0) {
    return ($found | Sort-Object -Descending | Select-Object -First 1)
  }
  if (-not $strictLastDateOnly) {
    $compact = $norm -replace '\s*([/\-\.])\s*', '$1'
    if ($compact -ne $norm) { return Parse-LastDate $compact $false }
  }
  return $null
}

function Classify-Title($title, $defaultCat = "forms") {
  $t = $title.ToLowerInvariant()
  if ($t -match 'apply\s*offline|\boffline\b.*form|\bwalk-?in\b|\boffline\b') { return "offline_forms" }
  if ($t -match 'scholarship|protsahan|fellowship|\bnsp\b|\bpms\b|post[\s-]*matric|pre[\s-]*matric|medhasoft|nmms|student\s*credit\s*card') { return "scholarships" }
  if ($t -match 'admit\s*card|hall\s*ticket|call\s*letter|exam\s*city|city\s*slip|pet/pst|interview\s*letter|dummy\s*admit') { return "admit_cards" }
  if ($t -match 'exam\s*date|re-?exam\s*date' -and $t -notmatch 'apply\s*(?:online|start)|recruitment|vacanc|bharti|online\s*form|exam\s*pattern\s*&\s*exam\s*date') { return "admit_cards" }
  if ($t -match 'answer\s*key|provisional\s*key|final\s*key|response\s*sheet|objection\s*tracker|raise\s*objection|omr\s*sheet|question\s*paper.*key') { return "answer_keys" }
  if ($t -match '\bresult\b|merit\s*list|cut\s*off|score\s*card|marksheet|allotment\s*result') { return "results" }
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
      # Fallback: extract date portion even if time has invalid AM/PM like "30 October 2026 | 22:50 PM"
      $dtFb = Parse-LastDate $clean $false
      if ($dtFb) {
        $dtoFb = New-Object DateTimeOffset($dtFb.Year, $dtFb.Month, $dtFb.Day, 18, 0, 0, [TimeSpan]::FromHours(5.5))
        $dtoFb = $dtoFb.AddMinutes(-([Math]::Min($rankIdx, 60) * 5))
        $ms = $dtoFb.ToUnixTimeMilliseconds()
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

$script:BlockedPortalHostsRe = '(?i)(?:sarkariresult|sarkariresulttools|sarkariresultvacancy|sarkariexam|rojgarresult|riktiresult|resultbharat|fastjobsearchers|biharhelp|biharjobportal|freejobalert|slate\.freejobalert|indgovtjobs|sarkarijobfind|sarkariyojana|sarkariupdate|mysarkarinaukri|fresherslive|freshersnow|jobriya|naukriguru|dshelpingforever|indiaexaminfo|jagranjosh|timesofindia|hindustantimes|livehindustan|ndtv|aajtak|abplive|zeenews|news18|amarujala|bhaskar|prabhatkhabar|patrika|careers360|shiksha|collegedunia|embibe|byjus|testbook|adda247|oliveboard|buddy4study|unstop|indeed|prepp\.in|getmyuni|aglasem|careerpower|bankersadda|studyiq|gradeup|facebook|twitter|telegram|whatsapp|youtube|youtu\.be|instagram|linkedin|pinterest|threads\.(?:net|com)|snapchat|reddit\.com|quora\.com|arattai|play\.google|apps\.apple|itunes\.apple|news\.google|drive\.google|docs\.google|linktr\.ee|tinyurl\.com|blogspot|wordpress|medium\.com|schema\.org|fonts\.|googleapis|addtoany|gravatar|cloudflare|jsdelivr|wikipedia\.org|(?:^|\.)(?:t\.co|x\.com|fb\.com|t\.me|wa\.me|w3\.org|goo\.gl|bit\.ly|ow\.ly|cutt\.ly)$)'

function Get-BiharUniversityName([string]$title) {
  $t = "$title"
  $rules = @(
    @{ re = '(?i)\bmagadh\b|magadh\s*univ'; name = 'Magadh University' },
    @{ re = '(?i)patliputra|\bppu\b'; name = 'Patliputra University' },
    @{ re = '(?i)patna\s*univ|\bpup\.ac'; name = 'Patna University' },
    @{ re = '(?i)\blnmu\b|lalit\s*narayan|mithila\s*univ'; name = 'LNMU Darbhanga' },
    @{ re = '(?i)\bbrabu\b|babasaheb.*bhimrao.*bihar|bhimrao.*ambedkar.*bihar'; name = 'BRABU Muzaffarpur' },
    @{ re = '(?i)\bvksu\b|veer\s*kunwar\s*singh'; name = 'VKSU Ara' },
    @{ re = '(?i)\btmbu\b|tilka\s*manjhi'; name = 'TMBU Bhagalpur' },
    @{ re = '(?i)\bbnmu\b|bhupendra\s*narayan'; name = 'BNMU Madhepura' },
    @{ re = '(?i)\bjpu\b|jai\s*prakash\s*univ'; name = 'JP University Chapra' },
    @{ re = '(?i)purnea\s*univ|purneau'; name = 'Purnea University' },
    @{ re = '(?i)munger\s*univ'; name = 'Munger University' },
    @{ re = '(?i)aryabhatta\s*knowledge|\baku\s*patna\b|\baku\s*bihar\b'; name = 'AKU Patna' },
    @{ re = '(?i)bihar\s*animal\s*sciences|\bbasu\s*patna\b'; name = 'BASU Patna' },
    @{ re = '(?i)chanakya\s*national\s*law|\bcnlu\b'; name = 'CNLU Patna' },
    @{ re = '(?i)bihar\s*engineering\s*univ|\bbeu\s*(?:patna|bihar)\b'; name = 'BEU Patna' },
    @{ re = '(?i)nalanda\s*open\s*univ|\bnou\s*(?:patna|bihar)\b'; name = 'Nalanda Open University' },
    @{ re = '(?i)kameshwar\s*singh|\bksdsu\b|darbhanga\s*sanskrit'; name = 'KSDSU Darbhanga' },
    @{ re = '(?i)central\s*univ(?:ersity)?\s*of\s*south\s*bihar|\bcusb\b'; name = 'CUSB Gaya' },
    @{ re = '(?i)mahatma\s*gandhi\s*central\s*univ|\bmgcub\b'; name = 'MGCUB Motihari' }
  )
  foreach ($r in $rules) {
    if ($t -match $r.re) { return $r.name }
  }
  return ""
}
$script:OfficialGovTldRe = '(?i)\.(?:gov|nic|ac|edu|res|ernet|bank|mil)\.in$'
$script:KnownOfficialHostRe = '(?i)(?:ibps|sbi\.bank|sbi\.co\.in|rbi\.org|bhel|ongc|iocl|ntpc|sail|nhpc|gail|licindia|digialm|cbrt|onlinebssc|apply-csbc|biharboard|bseb|ofssbihar|ppuponline|rrbcdg|rrbapply|rrbonlinereg|rrc|icar|aiims|drdo|isro|ecourts|upanganwadi|nbe|natboard|samarth\.edu|protean|utiitsl|uidai|nsdl|registernow|applypost|sletregistration|bsebdeled|buhs\.ac\.in|buhsparadiploma\.in|buhsjet\.net\.in|csbc|bpssc|bssc|upsc|ssc|nta)'
$script:SuspectBlogHostRe = '(?i)(?:sarkari|rojgar|rikti|result|jobalert|fastjob|biharhelp|helping|freshers|naukri|jobportal|jobfind|career|news|times|blog|pdfdownload|coaching|academy|update|vacancy|guide|info)'
$script:BadAssetExtRe = '(?i)\.(?:png|jpe?g|webp|gif|svg|ico|css|js|mp4|mp3)(\?|$)'
$script:GenericLinkTxtRe = '(?i)^(?:home|about|contact|privacy|policy|disclaimer|terms|skip|menu|search|login|register|previous|next|share|tweet|comment|read\s*more|click\s*here)?$'

function Clean-OfficialUrl([string]$url) {
  if (-not $url) { return "" }
  $u = [System.Web.HttpUtility]::HtmlDecode($url.Trim())
  $u = ($u -split '#')[0]
  $u = [regex]::Replace($u, '([?&])(?:utm_[^=&]+|fbclid|gclid)=[^&]*', '$1', 'IgnoreCase')
  $u = ($u -replace '[?&]+$', '').Replace('?&', '?')
  $u = [regex]::Replace($u, '^(https?://[^/?#]+?)\.(?=[/?#]|$)', '$1')
  return $u
}

function Get-UrlHost([string]$url) {
  if ($url -match '^https?://([^/:?#]+)') { return $Matches[1].TrimEnd('.').ToLowerInvariant() }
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
  if ($cat -eq "answer_keys") {
    if ($combo -match '(?i)answer\s*key|response\s*sheet|objection|omr|question\s*paper|provisional\s*key') { $score += 75 }
    elseif ($combo -match '(?i)notification|notice|pdf') { $score += 22 }
    elseif ($combo -match '(?i)official\s*website') { $score += 15 }
    if ($combo -match '(?i)apply\s*online|registration|new\s*reg|fill\s*form|admit\s*card|hall\s*ticket') { $score -= 70 }
  } elseif ($cat -eq "results") {
    if ($combo -match '(?i)check\s*result|download\s*result|score\s*card|merit\s*list|cut\s*off|final\s*select') { $score += 75 }
    elseif ($combo -match '(?i)\bresult\b') { $score += 55 }
    elseif ($combo -match '(?i)notification|notice|pdf') { $score += 20 }
    elseif ($combo -match '(?i)official\s*website') { $score += 15 }
    if ($combo -match '(?i)apply\s*online|registration|new\s*reg|fill\s*form|admit\s*card|hall\s*ticket') { $score -= 70 }
  } elseif ($cat -eq "admit_cards") {
    if ($combo -match '(?i)admit\s*card|exam\s*city|hall\s*ticket|call\s*letter|dummy|admitlogin') { $score += 75 }
    elseif ($combo -match '(?i)exam\s*(?:date|notice|schedule)|mains?\s*exam|pre\s*exam|time\s*table|schedule') { $score += 65 }
    elseif ($combo -match '(?i)notification|notice|pdf') { $score += 22 }
    elseif ($combo -match '(?i)official\s*website') { $score += 15 }
    if ($combo -match '(?i)apply\s*online|registration|new\s*reg|check\s*result|score\s*card|an?wer[_\s-]*key|response[_\s-]*sheet') { $score -= 70 }
  } else {
    if ($combo -match '(?i)apply\s*online|online\s*form|registration|otr|applicant\s*login|login|apply\s*for') { $score += 65 }
    elseif ($combo -match '(?i)notification|advertisement|notice|prospectus|brochure') { $score += 25 }
    elseif ($combo -match '(?i)official\s*website') { $score += 15 }
  }
  $pathPart = ($url -replace '^https?://[^/]+', '').Trim('/')
  if ($pathPart.Length -gt 2) { $score += 8 }
  return $score
}

function Extract-AdvtNo([string]$text, [string]$url = "") {
  $uPath = [System.Web.HttpUtility]::UrlDecode(($url -split '\?')[0])
  $txt = if ($text) { $text } else { "" }
  $checks = @(
    @{ src = $txt; pat = '(?i)\b(?:Advt?\.?\s*No\.?|Advertisement\s*No\.?|Notification\s*No\.?|PR\s*No\.?|CEN\s*(?:No\.?\s*)?(?=[:\-–.\s]*0?\d))\s*[:\-–.]?\s*([A-Za-z0-9][A-Za-z0-9/\-\.]{0,14}\d[A-Za-z0-9/\-\.]{0,6})'; slash = $false; strict = $false },
    @{ src = $txt; pat = '(?i)(?:विज्ञापन\s*(?:सं\.?|संख्या)|ज्ञापांक(?:\s*(?:सं\.?|संख्या))?)\s*[:\-–.]?\s*([A-Za-z0-9/\-\.]{1,18}\d[A-Za-z0-9/\-\.]{0,8})'; slash = $false; strict = $false },
    @{ src = "$txt $uPath"; pat = '(?i)\b(CEN[\s\-]*0?\d/20\d{2})\b'; slash = $false; strict = $false },
    @{ src = $uPath; pat = '(?i)/Advertisement/\d+_(\d{2}_2[4-9])_'; slash = $true; strict = $false },
    @{ src = $uPath; pat = '(?i)/Advt/Notice-(\d{2}-\d{4})'; slash = $true; strict = $false },
    @{ src = "$txt $uPath"; pat = '(?i)\b(\d{1,3}/202\d|\d{2}/2[4-7])\b'; slash = $false; strict = $true },
    @{ src = $txt; pat = '(?i)\b(?:Memo\s*No\.?|Letter\s*No\.?)\s*[:\-–.]?\s*([A-Za-z0-9/\-\.]{1,14}\d[A-Za-z0-9/\-\.]{0,6})'; slash = $false; strict = $false }
  )
  foreach ($chk in $checks) {
    if ($chk.src -match $chk.pat) {
      $fullM = $Matches[0]
      $val = $Matches[1]
      $val = if ($chk.slash) { ($val -replace '[_\-]+', '/') } else { ($val -replace '\s+', ' ') }
      $val = $val.Trim(' ', '.', '-', ':', '/')
      if ($chk.strict -and $txt -notmatch '(?i)advt|notice|bpsc|bssc|csbc|steno|field|trainer|aedo|ज्ञापांक|विज्ञापन') { continue }
      if ($val -match '(?i)project|prelim|pressnote|integrated|apprentice') { continue }
      if ($val -match '^\d{4}/\d{2}/\d{2}$') { continue }
      if ($val.Length -ge 3 -and $val -match '\d' -and $val -notmatch '^202\d$') {
        if ($fullM -match 'ज्ञापांक' -and -not $val.StartsWith('ज्ञापांक')) { $val = "ज्ञापांक-$val" }
        return $(if ($val.Length -gt 28) { $val.Substring(0, 28) } else { $val })
      }
    }
  }
  return ""
}

function Extract-RoleLinks($cleanActs, [string]$cat, [string]$title = "") {
  $acts = if ($cleanActs) { @($cleanActs) } else { @() }
  $pick = {
    param([string]$rx, [string]$exRx = "")
    foreach ($a in $acts) {
      $u = Clean-OfficialUrl "$($a.url)"
      $lbl = "$($a.label)"
      $uPath = $u -replace '^https?://[^/]+', ''
      $txt = "$lbl $uPath"
      if (-not $u -or -not (Test-OfficialUrl $u)) { continue }
      if ($exRx -and ($txt -match $exRx)) { continue }
      if ($txt -match $rx) { return $u }
    }
    return ""
  }
  $exAdmit = '(?i)apply\s*online|new\s*registration|registration\.php|fill\s*form|/register\b'
  $exRes = '(?i)apply\s*online|new\s*registration|registration\.php|admit\s*card|/register\b'
  $loginU = & $pick '(?i)candidate\s*login|applicant\s*login|sign\s*in|\blogin\b|user\s*login|/login\b' '(?i)\.pdf(\?|$)'
  $payU = & $pick '(?i)pay\s*(?:exam\s*)?fee|fee\s*payment|make\s*payment|payment\s*receipt|re-?payment|online\s*fee' '(?i)\.pdf(\?|$)'
  $cityU = & $pick '(?i)exam\s*city|city\s*intimation|advance\s*city|city\s*slip' "$exAdmit|\.pdf(\?|$)"
  $applyU = ""; $admitU = ""; $resU = ""; $akU = ""; $objU = ""; $notifU = ""; $primU = ""
  if ($cat -eq "admit_cards" -or $title -match '(?i)admit\s*card|hall\s*ticket|exam\s*date|exam\s*city') {
    $admitU = & $pick '(?i)admit\s*card|hall\s*ticket|call\s*letter|dummy|admitlogin' "$exAdmit|\.pdf(\?|$)"
    if (-not $admitU) { $admitU = & $pick '(?i)admit\s*card|hall\s*ticket|call\s*letter|dummy|admitlogin' $exAdmit }
    if (-not $admitU) { $admitU = & $pick '(?i)exam\s*(?:date|notice|schedule)|mains?\s*exam|time\s*table' $exAdmit }
    if (-not $admitU) { $admitU = $cityU }
    $notifU = & $pick '(?i)(?:exam|admit|schedule|date|postpone).*\.pdf|exam\s*notice|download\s*.*notice' $exAdmit
    if (-not $notifU) { $notifU = & $pick '(?i)notification|advertisement|notice|\.pdf(\?|$)' $exAdmit }
    $primU = $(if ($admitU) { $admitU } elseif ($cityU) { $cityU } elseif ($notifU) { $notifU } elseif ($loginU) { $loginU } elseif ($acts.Count -gt 0) { "$($acts[0].url)" } else { "" })
  } elseif ($cat -eq "answer_keys" -or $title -match '(?i)answer\s*key|response\s*sheet|provisional\s*key|objection\s*tracker') {
    $akU = & $pick '(?i)answer\s*key|response\s*sheet|provisional\s*key|final\s*key|omr|question\s*paper' "$exRes|\.pdf(\?|$)"
    if (-not $akU) { $akU = & $pick '(?i)answer\s*key|response\s*sheet|provisional\s*key|final\s*key|\.pdf(\?|$)' $exRes }
    $objU = & $pick '(?i)objection|raise\s*objection|challenge|representation' '(?i)\.pdf(\?|$)'
    $notifU = & $pick '(?i)(?:answer|key|objection|notice).*\.pdf|key\s*notice|press\s*note' $exRes
    if (-not $notifU) { $notifU = & $pick '(?i)notification|advertisement|notice|\.pdf(\?|$)' $exRes }
    $primU = $(if ($akU) { $akU } elseif ($objU) { $objU } elseif ($notifU) { $notifU } elseif ($loginU) { $loginU } elseif ($acts.Count -gt 0) { "$($acts[0].url)" } else { "" })
  } elseif ($cat -eq "results" -or $title -match '(?i)\bresult\b|score\s*card|merit\s*list|answer\s*key|cut\s*off') {
    $resU = & $pick '(?i)check\s*result|download\s*result|score\s*card|merit\s*list|answer\s*key|cut\s*off|final\s*select|\bresult\b|rank\s*card' "$exRes|\.pdf(\?|$)"
    if (-not $resU) { $resU = & $pick '(?i)check\s*result|download\s*result|score\s*card|merit\s*list|answer\s*key|cut\s*off|final\s*select|\bresult\b|rank\s*card' $exRes }
    if (-not $resU) { $resU = & $pick '(?i)\.pdf(\?|$)' $exRes }
    $notifU = & $pick '(?i)(?:result|cutoff|merit|key|select).*\.pdf|result\s*notice|press\s*note' $exRes
    if (-not $notifU) { $notifU = & $pick '(?i)notification|advertisement|notice|\.pdf(\?|$)' $exRes }
    $primU = $(if ($resU) { $resU } elseif ($notifU) { $notifU } elseif ($loginU) { $loginU } elseif ($acts.Count -gt 0) { "$($acts[0].url)" } else { "" })
  } else {
    $applyU = & $pick '(?i)apply\s*online|online\s*(?:form|application)|new\s*registration|/register\b|otr|counselling|applicant.*form' '(?i)official\s*website|login\.php|/login\b|\.pdf(\?|$)'
    if (-not $applyU) { $applyU = & $pick '(?i)apply|registration|form|counselling|/register\b' '(?i)official\s*website|/login\b|\.pdf(\?|$)' }
    if (-not $applyU) { $applyU = & $pick '(?i)apply|registration|form|counselling' '(?i)official\s*website|\.pdf(\?|$)' }
    $notifU = & $pick '(?i)notification|advertisement|advt|prospectus|brochure|information\s*bulletin|\.pdf(\?|$)' '(?i)apply\s*online|new\s*registration|/register\b|login'
    if (-not $notifU) { $notifU = & $pick '(?i)\.pdf(\?|$)' '(?i)/register\b|/login\b' }
    $primU = $(if ($applyU) { $applyU } elseif ($loginU) { $loginU } elseif ($notifU) { $notifU } elseif ($acts.Count -gt 0) { "$($acts[0].url)" } else { "" })
  }
  $offSeed = if ($primU) { $primU } elseif ($acts.Count -gt 0) { "$($acts[0].url)" } else { "" }
  $offU = Get-OfficialSiteUrl $offSeed $acts "" $title
  if (-not $applyU -and ($cat -in @('forms','admission','scholarships','schemes','offline_forms','bihar_special'))) {
    $applyU = if ($primU -and $primU -notmatch '(?i)\.pdf(\?|$)') { $primU } else { $offU }
  }
  return [PSCustomObject]@{
    primaryUrl   = if ($primU) { $primU } else { $offU }
    applyUrl     = $applyU
    admitCardUrl = $admitU
    examCityUrl  = $cityU
    answerKeyUrl = $akU
    objectionUrl = $objU
    resultUrl    = $resU
    loginUrl     = if ($loginU -ne $primU) { $loginU } else { "" }
    paymentUrl   = $payU
    notifUrl     = $notifU
    officialUrl  = $offU
  }
}

function Inspect-PortalHtml([string]$portalUrl, [string]$portalHtml, [string]$itemTitle, [string]$itemCat) {
  $res = @{ ok = $true; extraActions = @(); advtNo = "" }
  $u = Clean-OfficialUrl $portalUrl
  if (-not $u -or -not $portalHtml) { return $res }
  $pTitle = if ($portalHtml -match '(?i)<title[^>]*>([\s\S]*?)</title>') { Clean-Text $Matches[1] } else { "" }
  $sample = Clean-Text $portalHtml.Substring(0, [Math]::Min(15000, $portalHtml.Length))
  $combo = "$pTitle $($sample.Substring(0, [Math]::Min(3000, $sample.Length)))"
  if ($portalHtml.Trim().Length -lt 650 -and $portalHtml -notmatch '(?i)<form|<input|apply|login|register') {
    $res.ok = $false; return $res
  }
  if ($itemTitle -match '(?i)2027[\s\-–]+29|\b2027\b') {
    if ($combo -match '(?i)2026[\s\-–]+28|2025[\s\-–]+27' -and $combo -notmatch '2027') {
      $res.ok = $false; return $res
    }
  }
  $res.advtNo = Extract-AdvtNo $combo $u
  $extras = @(); $seenP = @{}; $baseUri = $null
  try { $baseUri = [Uri]$u } catch {}
  $sliceLen = [Math]::Min(40000, $portalHtml.Length)
  foreach ($m in [regex]::Matches($portalHtml.Substring(0, $sliceLen), '<a[^>]+href=["\x27]([^"\x27#]+)["\x27][^>]*>([\s\S]*?)</a>', 'IgnoreCase')) {
    $rawH = [System.Web.HttpUtility]::HtmlDecode($m.Groups[1].Value.Trim())
    if (-not $rawH -or $rawH -match '^(?:mailto:|tel:|javascript:)') { continue }
    $absU = $rawH
    if ($absU -notmatch '^https?://' -and $baseUri) {
      try { $absU = ([Uri]::new($baseUri, $rawH)).AbsoluteUri } catch { continue }
    }
    $absU = Clean-OfficialUrl $absU
    if (-not $absU -or $seenP.ContainsKey($absU) -or -not (Test-OfficialUrl $absU)) { continue }
    $lbl = Clean-Text $m.Groups[2].Value
    if (-not $lbl -or $lbl.Length -lt 3) {
      if ($absU -match '(?i)\.pdf(\?|$)') { $lbl = "Official Notification PDF" }
      elseif ($absU -match '(?i)/login') { $lbl = "Candidate Login" }
      elseif ($absU -match '(?i)/register|apply') { $lbl = "Apply / Registration" }
      else { continue }
    }
    if ("$lbl $absU" -match '(?i)apply|register|sign\s*in|login|admit|result|fee|pay|notification|advt|download|prospectus|brochure|exam\s*city|\.pdf(\?|$)') {
      $seenP[$absU] = $true
      if ($absU -match '(?i)\.pdf(\?|$)' -and $lbl -match '^(?i)(download|click here|view)$') { $lbl = "Official Notification PDF" }
      elseif ($lbl -match '^(?i)sign\s*in$') { $lbl = "Candidate Login" }
      if ($lbl.Length -gt 60) { $lbl = $lbl.Substring(0, 57) + "..." }
      $sc = (Get-OfficialLinkScore $absU $lbl $itemCat) + 15
      $extras += [PSCustomObject]@{ label = $lbl; url = $absU; score = $sc }
    }
  }
  $res.extraActions = $extras
  return $res
}

function Normalize-AdvtKey([string]$advt) {
  $a = (($advt -replace '[\s\-_]+', '/').Trim().ToLowerInvariant())
  return ($a -replace '/20(\d{2})$', '/$1')
}

function Get-CoreExamInfo([string]$title) {
  $t = $title -replace '(?i)^(?:BPSC\s*Official|BSSC\s*Official|CSBC\s*Bihar\s*Police)\s*:\s*', ''
  $t = $t -replace '[:(\[\|].*$', ''
  $t = $t -replace '\b\d{2}-\d{2}-202\d\b', ' '
  $t = $t -replace '\b(202\d)[\s\-–]+(?:20)?2\d\b', '$1'
  $stage = "form"
  if ($title -match '(?i)admit\s*card|hall\s*ticket|exam\s*date|exam\s*city|dummy') { $stage = "admit" }
  elseif ($title -match '(?i)answer\s*key|response\s*sheet|provisional\s*key|objection') { $stage = "anskey" }
  elseif ($title -match '(?i)\bresult\b|score\s*card|merit\s*list|cut\s*off') { $stage = "result" }
  elseif ($title -match '(?i)\badmission\b|entrance|counselling|deled') { $stage = "adm" }
  $orgKey = ""
  if ($title -match '(?i)\b(bpsc|bssc|csbc|bpssc|btsc|ssc|upsc|rrb|ibps|sbi|nta|rpsc|upsssc|uppsc|hssc)\b') { $orgKey = $Matches[1].ToLowerInvariant() }
  elseif ($title -match '(?i)\b(bseb|bihar)\b') { $orgKey = "bihar" }
  $stop = @('online','form','recruitment','vacancy','notification','out','apply','start','check','download','link','eligible','eligibility','salary','date','last','important','regarding','post','posts','various','exam','examination','pdf','new','update','official','india','the','for','and','of','in','to','adv','advt','no','admission','admissions','entrance','joint','notice','click','here','integrated','combined','preliminary','competitive','session')
  $tn = $t.ToLowerInvariant() -replace '\bd\.?\s*el\.?\s*ed\b', 'deled' -replace '\bb\.?\s*ed\b', 'bed' -replace '\bbseb\b', 'bihar'
  $seenTok = @{}
  $toks = New-Object System.Collections.Generic.List[string]
  foreach ($m in [regex]::Matches($tn, '[a-z0-9]+')) {
    $w = $m.Value
    if ($stop -notcontains $w -and $w.Length -gt 1 -and -not $seenTok.ContainsKey($w)) {
      $seenTok[$w] = $true
      $toks.Add($w)
    }
  }
  return [PSCustomObject]@{ org = $orgKey; tokens = @($toks); stage = $stage }
}

function Get-CanonicalExamKey([string]$title, [string]$cat, [string]$advtNo = "") {
  $info = Get-CoreExamInfo $title
  $stage = $info.stage
  if ($cat -eq "admit_cards") { $stage = "admit" }
  elseif ($cat -eq "answer_keys") { $stage = "anskey" }
  elseif ($cat -eq "results") { $stage = "result" }
  elseif ($cat -eq "admission") { $stage = "adm" }
  $na = Normalize-AdvtKey $advtNo
  if ($na -and $na.Length -ge 4 -and $info.org) {
    return "advt:$($info.org):${na}:$stage"
  }
  $top5 = @($info.tokens | Select-Object -First 5)
  return "tok:${stage}:$($top5 -join '_')"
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
  @{ re = '(?i)onlinebssc\.com|bsscsteno\.cbrt\.co\.in|bsscfield\.cbrt\.co\.in|bssc.*\.cbrt\.co\.in'; url = 'https://bssc.bihar.gov.in/' },
  @{ re = '(?i)apply-csbc\.com'; url = 'https://csbc.bihar.gov.in/' },
  @{ re = '(?i)apply-bpssc\.com'; url = 'https://bpssc.bihar.gov.in/' },
  @{ re = '(?i)ibpsreg\.ibps\.in|ibpsonline\.ibps\.in'; url = 'https://www.ibps.in/' },
  @{ re = '(?i)upsconline\.nic\.in'; url = 'https://upsc.gov.in/' },
  @{ re = '(?i)exams\.nta\.nic\.in'; url = 'https://www.nta.ac.in/' },
  @{ re = '(?i)deledregistration\.cbrt|bsebdeled\.com|biharboardonline'; url = 'https://biharboardonline.com/' },
  @{ re = '(?i)sletregistration\.cbrt'; url = 'https://biharslet.com/' },
  @{ re = '(?i)pmsonline\.bihar\.gov\.in|scstpmsonline\.bihar\.gov\.in'; url = 'https://pmsonline.bihar.gov.in/' },
  @{ re = '(?i)medhasoft\.bihar\.gov\.in'; url = 'https://medhasoft.bihar.gov.in/' },
  @{ re = '(?i)udyami\.bihar\.gov\.in'; url = 'https://udyami.bihar.gov.in/' },
  @{ re = '(?i)7nishchay-yuvaupmission\.bihar\.gov\.in'; url = 'https://www.7nishchay-yuvaupmission.bihar.gov.in/' },
  @{ re = '(?i)dbtagriculture\.bihar\.gov\.in'; url = 'https://dbtagriculture.bihar.gov.in/' },
  @{ re = '(?i)elabharthi\.bihar\.gov\.in'; url = 'https://elabharthi.bihar.gov.in/' },
  @{ re = '(?i)scholarships\.gov\.in'; url = 'https://scholarships.gov.in/' },
  @{ re = '(?i)pmkisan\.gov\.in'; url = 'https://pmkisan.gov.in/' },
  @{ re = '(?i)pmsuryaghar\.gov\.in'; url = 'https://pmsuryaghar.gov.in/' },
  @{ re = '(?i)pmvishwakarma\.gov\.in'; url = 'https://pmvishwakarma.gov.in/' }
)

function Get-OfficialSiteUrl([string]$applyU, $actions = $null, [string]$explicitOfficial = "", [string]$title = "") {
  if ($explicitOfficial -and (Test-OfficialUrl $explicitOfficial)) { return $explicitOfficial }
  $candUrls = [System.Collections.Generic.List[string]]::new()
  if ($applyU) { $candUrls.Add((Clean-OfficialUrl $applyU)) }
  if ($actions) { foreach ($a in $actions) { if ($a.url) { $candUrls.Add((Clean-OfficialUrl "$($a.url)")) } } }
  foreach ($m in $script:ParentOfficialMap) {
    foreach ($cu in $candUrls) {
      if ($cu -and ($cu -match $m.re)) { return $m.url }
    }
  }
  $bestSite = ""
  $bestS = -1
  $nonBankTitle = ($title -match '(?i)\b(bpsc|bssc|csbc|bpssc|bseb|deled|ssc|upsc|rrb|nta|police|bihar)\b')
  $schTitle = ($title -match '(?i)scholarship|nsp|pms|medhasoft|yojana|scheme|protsahan|kanya\s*utthan|udyami|kisan|awas') -and ($title -notmatch '(?i)aadhaar|uidai|digilocker')
  if ($actions) {
    foreach ($a in $actions) {
      $u = Clean-OfficialUrl "$($a.url)"
      $lbl = "$($a.label)"
      if (-not $u -or -not (Test-OfficialUrl $u)) { continue }
      $h = Get-UrlHost $u
      if ($nonBankTitle -and ($h -match '(?i)\.bank\.in$')) { continue }
      if ($schTitle -and ($h -match '(?i)uidai\.gov\.in|digilocker\.gov\.in')) { continue }
      $s = 0
      if ($lbl -match '(?i)official\s*(?:website|site|portal|home)|home\s*page') { $s += 70 }
      if ($h -match $script:OfficialGovTldRe) { $s += 50 }
      elseif ($h -match $script:KnownOfficialHostRe) { $s += 25 }
      $pathP = ($u -replace '^https?://[^/]+', '').Trim('/')
      if ($pathP.Length -le 2 -and $h -notmatch '(?i)digialm|ibpsreg|s3waas') { $s += 25 }
      if ($u -match '(?i)\.pdf(\?|$)|login|registration|apply|/register\b') { $s -= 20 }
      if ($s -gt $bestS) { $bestS = $s; $bestSite = $u }
    }
  }
  if ($bestSite -and $bestS -ge 60) { return $bestSite }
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
      if (($cat -in @('scholarships','schemes')) -and $daysLeft -ge -60) { $isExpired = $false }
      else { $isExpired = $true }
    } elseif ($daysLeft -le 5) {
      $closingSoon = $true
    }
  }

  $uMeta = if ($cat -eq "universities") { Extract-UnivMeta "$title" $uHint } else { $null }
  $sortTs = Get-PubTimestamp $pubDate $rankIdx $stepHours
  $exactPub = [bool]($pubDate -and "$pubDate".Trim() -notmatch '(?i)^(?:Active\s*Portal|Portal|Recent)$')
  $nowMs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
  $computedNew = ($exactPub -and $sortTs -gt 0 -and ($nowMs - $sortTs) -le (3 * 24 * 3600 * 1000) -and $isNew)
  $isBihar = ($cat -eq "bihar_special") -or ($source -match '(?i)FastJob\s*Bihar|BiharHelp|Bihar') -or ("$title $url" -match '(?i)\bbihar\b|\bbpsc\b|\bbssc\b|\bcsbc\b|\bbpssc\b|\bbtsc\b|\bbeltron\b|\bofss\b|\bbceceb\b|\bmedhasoft\b|\bpmsonline\b|\budyami\b|\bmnssby\b|\belabharthi\b|\bkarpoori\b|\bjeevika\b|\bbseb\b|\.bihar\.gov\.in|\.bih\.nic\.in')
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
    exactPub    = $exactPub
    sortTs      = $sortTs
    isNew       = [bool]$computedNew
    uPurpose    = if ($uMeta) { $uMeta.purpose } else { "" }
    uCourse     = if ($uMeta) { $uMeta.course } else { "" }
    uSem        = if ($uMeta) { $uMeta.sem } else { "" }
    uSession    = if ($uMeta) { $uMeta.session } else { "" }
  }
}

function Parse-SarkariPage($url, $defaultCategory, [int]$limit = 45) {
  $html = Fetch-Text $url 11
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
  $seenIds = @{}
  $eps = @(
    @{ url = "https://biharhelp.in/wp-json/wp/v2/posts?per_page=$limit&_fields=id,date,link,title,excerpt"; def = "forms" },
    @{ url = "https://biharhelp.in/wp-json/wp/v2/posts?categories=10&per_page=12&_fields=id,date,link,title,excerpt"; def = "scholarships" },
    @{ url = "https://biharhelp.in/wp-json/wp/v2/posts?categories=5674&per_page=15&_fields=id,date,link,title,excerpt"; def = "schemes" }
  )
  foreach ($ep in $eps) {
    $raw = Fetch-Text $ep.url
    if (-not $raw) { continue }
    try {
      $posts = $raw | ConvertFrom-Json
      $list = if ($posts -is [System.Array]) { $posts } else { @($posts) }
      foreach ($p in $list) {
        $postId = "$($p.id)"
        if (-not $postId -or $seenIds.ContainsKey($postId)) { continue }
        $title = Clean-Text "$($p.title.rendered)"
        $link = "$($p.link)".Trim()
        if (-not $title -or -not $link) { continue }
        if ($title -match '(?i)demanding\s*skills|best\s*laptop|smartphone|recharge\s*plan|share\s*price|gold\s*rate|petrol') { continue }
        $seenIds[$postId] = $true
        $cat = Classify-Title $title $ep.def
        $desc = Clean-Text "$($p.excerpt.rendered)"
        if ($desc.Length -gt 190) { $desc = $desc.Substring(0, 187) + "..." }
        $pub = ""
        try { $pub = ([DateTime]::Parse("$($p.date)")).ToString("dd MMM yyyy, hh:mm tt") } catch {}
        $it = Make-FeedItem ("bh-$postId") $title $cat $link "BiharHelp" "" $pub ($items.Count -lt 6) "" $desc "" $items.Count 3.0
        $items.Add($it)
      }
    } catch {}
  }
  return $items
}

function Parse-FreeJobAlert([int]$limit = 55) {
  $items = New-Object System.Collections.Generic.List[object]
  $seenU = @{}

  foreach ($pg in @(
    @{ url = "https://www.freejobalert.com/bihar-government-jobs/"; cat = "forms" },
    @{ url = "https://www.freejobalert.com/latest-notifications/"; cat = "forms" },
    @{ url = "https://www.freejobalert.com/admit-card/"; cat = "admit_cards" },
    @{ url = "https://www.freejobalert.com/exam-results/"; cat = "results" }
  )) {
    $html = Fetch-Text $pg.url 12
    if (-not $html) { continue }
    $rowMs = [regex]::Matches($html, '<tr[^>]*class=["''][^"'']*lattr[^"'']*["''][^>]*>([\s\S]*?)</tr>', 'IgnoreCase')
    foreach ($rm in $rowMs) {
      $row = $rm.Groups[1].Value
      $lm = [regex]::Match($row, '<a[^>]+href="(https://www\.freejobalert\.com/[^"]+)"[^>]*>([\s\S]*?)</a>', 'IgnoreCase')
      if (-not $lm.Success) { continue }
      $href = $lm.Groups[1].Value.Trim()
      if ($seenU.ContainsKey($href) -or $href -match '(?i)/feed/?$|\.(?:png|jpg|pdf)$') { continue }
      $om = [regex]::Match($row, 'class=["''][^"'']*latcr[^"'']*["''][^>]*>([\s\S]*?)</td>', 'IgnoreCase')
      $pm = [regex]::Match($row, 'class=["''][^"'']*latceb[^"'']*["''][^>]*>([\s\S]*?)</td>', 'IgnoreCase')
      $ldm = [regex]::Match($row, 'class=["''][^"'']*latclb[^"'']*["''][^>]*>([\s\S]*?)</td>', 'IgnoreCase')
      $dtm = [regex]::Match($row, 'class=["''][^"'']*latcpb[^"'']*["''][^>]*>([\s\S]*?)</td>', 'IgnoreCase')
      $org = if ($om.Success) { Clean-Text $om.Groups[1].Value } else { "" }
      $post = if ($pm.Success) { Clean-Text $pm.Groups[1].Value } else { "" }
      $aTxt = Clean-Text $lm.Groups[2].Value
      if ($org -and $post) {
        $title = if ($post.ToLowerInvariant().Contains($org.ToLowerInvariant())) { $post } else { "$org $post" }
      } elseif ($aTxt -notmatch '(?i)^(?:Get\s*Details|Click\s*Here|Apply)$') {
        $title = $aTxt
      } else {
        $title = if ($post) { $post } else { $org }
      }
      $title = ($title -replace '\s+', ' ').Trim(' ', '-', '|', ':')
      if ($title.Length -lt 10) { continue }
      if ($title -match '\b202[0-4]\b' -and $title -notmatch '\b202[5-7]\b') { continue }
      $seenU[$href] = $true
      $ldTxt = if ($ldm.Success) { Clean-Text $ldm.Groups[1].Value } else { "" }
      $pubTxt = if ($dtm.Success) { Clean-Text $dtm.Groups[1].Value } else { "" }
      $idx = $items.Count
      $ldArg = if ($ldTxt) { "Last Date: $ldTxt" } else { "" }
      $tShort = if ($title.Length -gt 160) { $title.Substring(0, 160) } else { $title }
      $items.Add((Make-FeedItem ("fja-" + [Math]::Abs($href.GetHashCode())) $tShort (Classify-Title $tShort $pg.cat) $href "FreeJobAlert" $ldArg $pubTxt ($idx -lt 8) "" "" "" $idx 4.0))
      if ($items.Count -ge $limit) { return $items }
    }
  }

  $xmlStr = Fetch-Text "https://www.freejobalert.com/feed/"
  if (-not $xmlStr) { return $items }
  try {
    $xml = [xml]$xmlStr
    $idx = 0
    foreach ($it in $xml.rss.channel.item) {
      $rawTitle = if ($it.title -is [System.Xml.XmlElement]) { $it.title.InnerText } else { "$($it.title)" }
      $title = [System.Web.HttpUtility]::HtmlDecode($rawTitle).Trim()
      $rawLink = if ($it.link -is [System.Xml.XmlElement]) { $it.link.InnerText } else { "$($it.link)" }
      $link = $rawLink.Trim()
      if (-not $title -or -not $link -or $seenU.ContainsKey($link)) { continue }
      $seenU[$link] = $true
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
      if ($items.Count -ge ($limit + 15)) { break }
    }
  } catch {}
  return $items
}

function Parse-SarkariCm([int]$limit = 75) {
  $items = New-Object System.Collections.Generic.List[object]
  $seen = @{}
  $raw = Fetch-Text "https://sarkariresult.com.cm/wp-json/wp/v2/posts?per_page=40&_fields=id,date,link,title,excerpt" 12
  if ($raw) {
    try {
      foreach ($p in ($raw | ConvertFrom-Json)) {
        $title = Clean-Text $p.title.rendered
        $link = "$($p.link)".Trim()
        if (-not $title -or $title.Length -lt 10 -or -not $link -or $seen.ContainsKey($link)) { continue }
        if ($title -match '(?i)walkthrough|app\s*download|android\s*app|syllabus\s*only') { continue }
        if ($title -match '(?i)syllabus|question\s*paper') { continue }
        $seen[$link] = $true
        $desc = Clean-Text $p.excerpt.rendered
        if ($desc.Length -gt 180) { $desc = $desc.Substring(0, 180) }
        $pub = ""
        try { $pub = ([DateTime]::Parse("$($p.date)")).ToString("dd MMM yyyy, hh:mm tt") } catch {}
        $tShort = if ($title.Length -gt 160) { $title.Substring(0, 160) } else { $title }
        $items.Add((Make-FeedItem ("srcm-" + [Math]::Abs($link.GetHashCode())) $tShort (Classify-Title $tShort "forms") $link "SarkariResult CM" "" $pub ($items.Count -lt 8) "" $desc "" $items.Count 4.0))
        if ($items.Count -ge $limit) { return $items }
      }
    } catch {}
  }

  $skipCm = '(?i)/(?:latest-jobs|admit-card|result|answer-key|admission|syllabus|privacy-policy|disclaimer|contact-us|about-us)/?$|\.(?:png|jpg|webp|css|js)$'
  foreach ($pg in @(
    @{ url = "https://sarkariresult.com.cm/latest-jobs/"; cat = "forms"; cap = 25 },
    @{ url = "https://sarkariresult.com.cm/admit-card/"; cat = "admit_cards"; cap = 15 },
    @{ url = "https://sarkariresult.com.cm/result/"; cat = "results"; cap = 15 },
    @{ url = "https://sarkariresult.com.cm/answer-key/"; cat = "answer_keys"; cap = 10 },
    @{ url = "https://sarkariresult.com.cm/admission/"; cat = "admission"; cap = 10 }
  )) {
    $html = Fetch-Text $pg.url 12
    if (-not $html) { continue }
    $addedHere = 0
    foreach ($m in [regex]::Matches($html, '<a[^>]+href="(https?://sarkariresult\.com\.cm/[^"]+)"[^>]*>([\s\S]*?)</a>', 'IgnoreCase')) {
      $link = $m.Groups[1].Value.Trim()
      if ($link -match $skipCm -or $seen.ContainsKey($link) -or $link -match '/wp-|/category/|/tag/') { continue }
      $t = Clean-Text $m.Groups[2].Value
      if ($t.Length -lt 12 -or $t -match '(?i)^(?:Home|Next|Prev|Read\s*More|Latest\s*Jobs|Admit\s*Card|Result)$') { continue }
      $seen[$link] = $true
      $idx = $items.Count
      $tShort = if ($t.Length -gt 160) { $t.Substring(0, 160) } else { $t }
      $items.Add((Make-FeedItem ("srcm-" + [Math]::Abs($link.GetHashCode())) $tShort (Classify-Title $tShort $pg.cat) $link "SarkariResult CM" "" "" ($idx -lt 6) "" "" "" $idx 5.0))
      $addedHere++
      if ($addedHere -ge $pg.cap -or $items.Count -ge $limit) { break }
    }
    if ($items.Count -ge $limit) { break }
  }
  return $items
}

function Parse-BiharJobPortal([int]$limit = 50) {
  $items = New-Object System.Collections.Generic.List[object]
  $seen = @{}
  $raw = Fetch-Text "https://www.biharjobportal.com/wp-json/wp/v2/posts?per_page=45&_fields=id,date,link,title,excerpt" 12
  if ($raw) {
    try {
      foreach ($p in ($raw | ConvertFrom-Json)) {
        $title = Clean-Text $p.title.rendered
        $link = "$($p.link)".Trim()
        if (-not $title -or $title.Length -lt 10 -or -not $link -or $seen.ContainsKey($link)) { continue }
        if ($title -match '(?i)walkthrough|app\s*download|android\s*app|syllabus\s*only') { continue }
        if ($title -match '(?i)recharge|share\s*price|gold\s*rate|laptop\s*yojana\s*fake|best\s*phone') { continue }
        $seen[$link] = $true
        $desc = Clean-Text $p.excerpt.rendered
        if ($desc.Length -gt 180) { $desc = $desc.Substring(0, 180) }
        $pub = ""
        try { $pub = ([DateTime]::Parse("$($p.date)")).ToString("dd MMM yyyy, hh:mm tt") } catch {}
        $tShort = if ($title.Length -gt 160) { $title.Substring(0, 160) } else { $title }
        $obj = Make-FeedItem ("bjp-" + [Math]::Abs($link.GetHashCode())) $tShort (Classify-Title $tShort "forms") $link "BiharJobPortal" "" $pub ($items.Count -lt 8) "" $desc "" $items.Count 4.0
        $obj.isBihar = $true
        $items.Add($obj)
        if ($items.Count -ge $limit) { return $items }
      }
    } catch {}
  }

  $html = Fetch-Text "https://www.biharjobportal.com/" 12
  if ($html) {
    foreach ($m in [regex]::Matches($html, '<a[^>]+href="(https?://(?:www\.)?biharjobportal\.com/[^"]+)"[^>]*>([\s\S]*?)</a>', 'IgnoreCase')) {
      $link = $m.Groups[1].Value.Trim()
      if ($seen.ContainsKey($link) -or $link -match '(?i)/category/|/tag/|/wp-|contact|privacy|disclaimer|about-us|/?$') { continue }
      $t = Clean-Text $m.Groups[2].Value
      if ($t.Length -lt 14) { continue }
      $seen[$link] = $true
      $idx = $items.Count
      $tShort = if ($t.Length -gt 160) { $t.Substring(0, 160) } else { $t }
      $obj = Make-FeedItem ("bjp-" + [Math]::Abs($link.GetHashCode())) $tShort (Classify-Title $tShort "forms") $link "BiharJobPortal" "" "" ($idx -lt 6) "" "" "" $idx 5.0
      $obj.isBihar = $true
      $items.Add($obj)
      if ($items.Count -ge $limit) { break }
    }
  }
  return $items
}

function Parse-RojgarResult([int]$limit = 40) {
  $items = New-Object System.Collections.Generic.List[object]
  $seen = @{}
  $raw = Fetch-Text "https://www.rojgarresult.com/wp-json/wp/v2/posts?per_page=35&_fields=id,date,link,title,excerpt" 12
  if ($raw) {
    try {
      foreach ($p in ($raw | ConvertFrom-Json)) {
        $title = Clean-Text $p.title.rendered
        $link = "$($p.link)".Trim()
        if (-not $title -or $title.Length -lt 10 -or -not $link -or $seen.ContainsKey($link)) { continue }
        if ($title -match '(?i)walkthrough|app\s*download|android\s*app|syllabus\s*only') { continue }
        $seen[$link] = $true
        $desc = Clean-Text $p.excerpt.rendered
        if ($desc.Length -gt 180) { $desc = $desc.Substring(0, 180) }
        $pub = ""
        try { $pub = ([DateTime]::Parse("$($p.date)")).ToString("dd MMM yyyy, hh:mm tt") } catch {}
        $tShort = if ($title.Length -gt 160) { $title.Substring(0, 160) } else { $title }
        $items.Add((Make-FeedItem ("rr-" + [Math]::Abs($link.GetHashCode())) $tShort (Classify-Title $tShort "forms") $link "RojgarResult" "" $pub ($items.Count -lt 6) "" $desc "" $items.Count 4.0))
        if ($items.Count -ge $limit) { return $items }
      }
    } catch {}
  }

  $html = Fetch-Text "https://www.rojgarresult.com/" 12
  if ($html) {
    foreach ($m in [regex]::Matches($html, '<li[^>]*>\s*<a[^>]+href="(https?://(?:www\.)?rojgarresult\.com/[^"]+)"[^>]*>([\s\S]*?)</a>', 'IgnoreCase')) {
      $link = $m.Groups[1].Value.Trim()
      if ($seen.ContainsKey($link) -or $link -match '(?i)/(?:latest-jobs|admit-card|result|answer-key|syllabus|contact|privacy)/?$') { continue }
      $t = Clean-Text $m.Groups[2].Value
      if ($t.Length -lt 12 -or $t -match '(?i)walkthrough|app\s*download|android\s*app') { continue }
      $seen[$link] = $true
      $idx = $items.Count
      $tShort = if ($t.Length -gt 160) { $t.Substring(0, 160) } else { $t }
      $items.Add((Make-FeedItem ("rr-" + [Math]::Abs($link.GetHashCode())) $tShort (Classify-Title $tShort "forms") $link "RojgarResult" "" "" ($idx -lt 5) "" "" "" $idx 5.0))
      if ($items.Count -ge $limit) { break }
    }
  }
  return $items
}

function Parse-ResultBharat([int]$limit = 35) {
  $items = New-Object System.Collections.Generic.List[object]
  $seen = @{}
  $html = Fetch-Text "https://www.resultbharat.com/" 12
  if (-not $html) { return $items }
  foreach ($m in [regex]::Matches($html, '<a[^>]+href="(https?://(?:www\.)?resultbharat\.com/[^"]+\.html)"[^>]*>([\s\S]*?)</a>', 'IgnoreCase')) {
    $link = $m.Groups[1].Value.Trim()
    if ($seen.ContainsKey($link) -or $link -match '(?i)index\.html|privacy|contact|about|disclaimer') { continue }
    $t = Clean-Text $m.Groups[2].Value
    if ($t.Length -lt 12) { continue }
    if ($t -match '\b202[0-4]\b' -and $t -notmatch '\b202[5-7]\b') { continue }
    $seen[$link] = $true
    $idx = $items.Count
    $tShort = if ($t.Length -gt 160) { $t.Substring(0, 160) } else { $t }
    $items.Add((Make-FeedItem ("rb-" + [Math]::Abs($link.GetHashCode())) $tShort (Classify-Title $tShort "forms") $link "ResultBharat" "" "" ($idx -lt 5) "" "" "" $idx 6.0))
    if ($items.Count -ge $limit) { break }
  }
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

  # 4. BPSSC Official (https://bpssc.bihar.gov.in/)
  $bpsscH = Fetch-Text "https://bpssc.bihar.gov.in/"
  if ($bpsscH) {
    $seenBpssc = @{}
    $idx = 0
    foreach ($m in [regex]::Matches($bpsscH, '<a[^>]+href="([^"]*Notices[^"]*\.pdf)"[^>]*>([\s\S]*?)</a>', 'IgnoreCase')) {
      $href = $m.Groups[1].Value.Trim()
      $txt = Clean-Text $m.Groups[2].Value
      if ($txt.Length -lt 12) { continue }
      if ($href -notmatch '^http') { $href = "https://bpssc.bihar.gov.in/" + $href.TrimStart('/') }
      if ($seenBpssc.ContainsKey($href)) { continue }
      $seenBpssc[$href] = $true
      $cat = Classify-Title $txt "forms"
      $titleShort = if ($txt.Length -gt 150) { $txt.Substring(0, 150) } else { $txt }
      $applyU = if ($txt -match '(?i)apply|online\s*application|registration') { "https://apply-bpssc.com/" } else { $href }
      $it = Make-FeedItem ("bpssc-" + [Math]::Abs($href.GetHashCode())) "BPSSC Official: $titleShort" $cat $applyU "BPSSC Bihar" "" "" ($seenBpssc.Count -le 4) "" "Official Bihar Police SI / Sub-Ordinate Services notice verified directly from bpssc.bihar.gov.in." "" $idx 10.0
      $it.officialUrl = "https://bpssc.bihar.gov.in/"
      $it.applyUrl = $applyU
      $it.notifUrl = $href
      $it.officialDomain = "bpssc.bihar.gov.in"
      $it.verifiedLevel = "govt"
      $items.Add($it)
      $idx++
      if ($seenBpssc.Count -ge 8) { break }
    }
  }

  # 5. BTSC Official (https://btsc.bihar.gov.in/)
  $btscH = Fetch-Text "https://btsc.bihar.gov.in/"
  if ($btscH) {
    $seenBtsc = @{}
    $idx = 0
    foreach ($m in [regex]::Matches($btscH, '<a[^>]+href="(/node/\d+|[^"]*\.pdf)"[^>]*>([\s\S]*?)</a>', 'IgnoreCase')) {
      $href = $m.Groups[1].Value.Trim()
      $txt = Clean-Text $m.Groups[2].Value
      if ($txt.Length -lt 12) { continue }
      if ($href -notmatch '^http') { $href = "https://btsc.bihar.gov.in/" + $href.TrimStart('/') }
      if ($seenBtsc.ContainsKey($href)) { continue }
      $seenBtsc[$href] = $true
      $cat = Classify-Title $txt "forms"
      $titleShort = if ($txt.Length -gt 150) { $txt.Substring(0, 150) } else { $txt }
      $it = Make-FeedItem ("btsc-" + [Math]::Abs($href.GetHashCode())) "BTSC Official: $titleShort" $cat $href "BTSC Bihar" "" "" ($seenBtsc.Count -le 5) "" "Official Bihar Technical Service Commission (BTSC) notice verified directly from btsc.bihar.gov.in." "" $idx 10.0
      $it.officialUrl = "https://btsc.bihar.gov.in/"
      $it.applyUrl = $href
      $it.notifUrl = if ($href -match '(?i)\.pdf$') { $href } else { "" }
      $it.officialDomain = "btsc.bihar.gov.in"
      $it.verifiedLevel = "govt"
      $items.Add($it)
      $idx++
      if ($seenBtsc.Count -ge 8) { break }
    }
  }

  # 6. BCECEB Official (https://bceceboard.bihar.gov.in/NoticeBoard.php)
  $bceH = Fetch-Text "https://bceceboard.bihar.gov.in/NoticeBoard.php" 12
  if ($bceH) {
    $seenBce = @{}
    $idx = 0
    foreach ($m in [regex]::Matches($bceH, '<a[^>]+href="([^"]*\.pdf[^"]*)"[^>]*>([\s\S]*?)</a>', 'IgnoreCase')) {
      $href = $m.Groups[1].Value.Trim()
      $txt = Clean-Text $m.Groups[2].Value
      if ($txt.Length -lt 12) { continue }
      if ($txt -match '\b202[0-4]\b' -and $txt -notmatch '\b202[5-7]\b') { continue }
      $fullU = Resolve-AbsUrl "https://bceceboard.bihar.gov.in/" $href
      if ($seenBce.ContainsKey($fullU) -or -not (Test-OfficialUrl $fullU)) { continue }
      $seenBce[$fullU] = $true
      $pubStr = ""
      if ($txt -match '(?i)Dated\s*([0-9]{2}\.[0-9]{2}\.202\d)') { $pubStr = $Matches[1].Replace('.', '-') }
      $cat = Classify-Title $txt "admission"
      $tShort = if ($txt.Length -gt 150) { $txt.Substring(0, 150) } else { $txt }
      $it = Make-FeedItem ("bceceb-" + [Math]::Abs($fullU.GetHashCode())) "BCECEB Official: $tShort" $cat $fullU "BCECEB Bihar" "" $pubStr ($seenBce.Count -le 4) "" "Official BCECEB Bihar notice verified directly from bceceboard.bihar.gov.in." "" $idx 10.0
      $it.officialUrl = "https://bceceboard.bihar.gov.in/"
      $it.applyUrl = $fullU
      $it.notifUrl = $fullU
      $it.officialDomain = "bceceboard.bihar.gov.in"
      $it.verifiedLevel = "govt"
      $items.Add($it)
      $idx++
      if ($seenBce.Count -ge 10) { break }
    }
  }

  # 7. State Health Society Bihar (https://shs.bihar.gov.in/)
  $shsH = Fetch-Text "https://shs.bihar.gov.in/" 12
  if ($shsH) {
    $seenShs = @{}
    $idx = 0
    foreach ($m in [regex]::Matches($shsH, '<a[^>]+href="([^"]*notice_board[^"]*\.pdf[^"]*)"[^>]*>([\s\S]*?)</a>', 'IgnoreCase')) {
      $href = $m.Groups[1].Value.Trim()
      $txt = Clean-Text $m.Groups[2].Value
      if ($txt.Length -lt 12) { continue }
      $fullU = Resolve-AbsUrl "https://shs.bihar.gov.in/" $href
      if ($seenShs.ContainsKey($fullU)) { continue }
      $seenShs[$fullU] = $true
      $pubStr = ""
      if ($txt -match '(?i)DATED\s*([0-9]{2}\.[0-9]{2}\.202\d)') { $pubStr = $Matches[1].Replace('.', '-') }
      $cat = Classify-Title $txt "forms"
      $tShort = if ($txt.Length -gt 150) { $txt.Substring(0, 150) } else { $txt }
      $it = Make-FeedItem ("shs-" + [Math]::Abs($fullU.GetHashCode())) "SHS Bihar Official: $tShort" $cat $fullU "SHS Bihar" "" $pubStr ($seenShs.Count -le 4) "" "Official State Health Society Bihar notice verified directly from shs.bihar.gov.in." "" $idx 10.0
      $it.officialUrl = "https://shs.bihar.gov.in/"
      $it.applyUrl = $fullU
      $it.notifUrl = $fullU
      $it.officialDomain = "shs.bihar.gov.in"
      $it.verifiedLevel = "govt"
      $items.Add($it)
      $idx++
      if ($seenShs.Count -ge 8) { break }
    }
  }

  # 8. RRB Official Indian Railways CEN Notice Portal
  $rrbH = Fetch-Text "https://rrb.indianrailways.gov.in/chandigarh" 12
  if ($rrbH) {
    $seenRrb = @{}
    $idx = 0
    foreach ($m in [regex]::Matches($rrbH, '<a[^>]+href="([^"]*(?:uploads|CEN|pdf|getdata)[^"]*)"[^>]*>([\s\S]*?)</a>', 'IgnoreCase')) {
      $href = $m.Groups[1].Value.Trim()
      $txt = Clean-Text $m.Groups[2].Value
      if ($txt.Length -lt 12 -or $txt -match '(?i)^(?:Indicative Notice|Exam Schedule|Document Verification|E-Call Letters)$') { continue }
      $fullU = Resolve-AbsUrl "https://rrb.indianrailways.gov.in/" $href
      if ($seenRrb.ContainsKey($fullU) -or -not (Test-OfficialUrl $fullU)) { continue }
      $seenRrb[$fullU] = $true
      $cat = Classify-Title $txt "forms"
      $tShort = if ($txt.Length -gt 150) { $txt.Substring(0, 150) } else { $txt }
      $it = Make-FeedItem ("rrb-" + [Math]::Abs($fullU.GetHashCode())) "RRB Railway Official: $tShort" $cat $fullU "RRB Indian Railways" "" "" ($seenRrb.Count -le 3) "" "Official Railway Recruitment Board notice from rrb.indianrailways.gov.in." "" $idx 12.0
      $it.officialUrl = "https://rrb.indianrailways.gov.in/chandigarh"
      $it.applyUrl = "https://www.rrbapply.gov.in/"
      $it.notifUrl = if ($fullU -match '(?i)\.pdf$') { $fullU } else { "" }
      $it.officialDomain = "rrb.indianrailways.gov.in"
      $it.verifiedLevel = "govt"
      $items.Add($it)
      $idx++
      if ($seenRrb.Count -ge 6) { break }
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

  # 4-12. Direct HTML PDF/Notice Scrapers for ALL Reachable Bihar Universities
  $directUnivSites = @(
    @{
      key = "brabu"; univ = "BRABU Muzaffarpur"; prefix = "BRABU"; page = "https://brabu.ac.in/"; base = "https://brabu.ac.in/"
      hrefRe = '(?i)(?:uploads/homeevent|Img/|result\.braburesults\.com)'
      skipRe = '(?i)Act\s*1976|Glance|PSO|2021|2022'
      summary = "Babasaheb Bhimrao Ambedkar Bihar University (BRABU) Muzaffarpur official notice / result portal."; timeout = 12
    },
    @{
      key = "vksu"; univ = "VKSU Ara"; prefix = "VKSU Ara"; page = "https://vksu.ac.in/"; base = "https://vksu.ac.in/"
      hrefRe = '(?i)(?:admin\.vksu\.ac\.in/uploads|vksuexams\.com|\.pdf)'
      skipRe = '(?i)NIRF|NAAC|AQAR|SSR|Ordinance'
      summary = "Veer Kunwar Singh University (VKSU) Ara official notification / student exam portal."; timeout = 12
    },
    @{
      key = "purneau"; univ = "Purnea University"; prefix = "Purnea Univ"; page = "https://www.purneau.ac.in/"; base = "https://purneau.ac.in/"
      hrefRe = '(?i)(?:public/files/.*\.pdf|pages/(?:exam|admission|pg-exam|ug-exam))'
      skipRe = '(?i)NIRF|NAAC|Holiday|Tender'
      summary = "Purnea University Bihar official examination, form & admission portal."; timeout = 12
    },
    @{
      key = "munger"; univ = "Munger University"; prefix = "Munger Univ"; page = "https://www.mungeruniversity.ac.in/"; base = "https://mungeruniversity.ac.in/"
      hrefRe = '(?i)images/document/.*\.pdf'
      skipRe = '(?i)Syllabus|Act|Holiday|Tender|Rules'
      summary = "Munger University Bihar official examination / admission / scrutiny notice PDF."; timeout = 10
    },
    @{
      key = "aku"; univ = "AKU Patna"; prefix = "AKU Patna"; page = "https://akubihar.ac.in/EN/Default.aspx"; base = "https://akubihar.ac.in/"
      hrefRe = '(?i)(?:assets/docs/|News_Events/Docs/).*\.pdf'
      skipRe = '(?i)Holiday|Tender|Minutes'
      summary = "Aryabhatta Knowledge University (AKU) Patna official academic / exam / PhD notice."; timeout = 12
    },
    @{
      key = "basu"; univ = "BASU Patna"; prefix = "BASU Patna"; page = "https://basu.org.in/"; base = "https://basu.org.in/"
      hrefRe = '(?i)wp-content/uploads/202[5-7]/.*\.pdf'
      skipRe = '(?i)202[0-3]|Tender|Newsletter'
      summary = "Bihar Animal Sciences University (BASU) Patna official notice / prospectus."; timeout = 12
    },
    @{
      key = "cusb"; univ = "CUSB Gaya"; prefix = "CUSB Gaya"; page = "https://www.cusb.ac.in/"; base = "https://www.cusb.ac.in/"
      hrefRe = '(?i)(?:images/202[5-7]/.*\.pdf|view=article&(?:amp;)?id=\d+:(?:admission|recruitment|exam|result))'
      skipRe = '(?i)Tender|Holiday'
      summary = "Central University of South Bihar (CUSB) Gaya admission, PhD & recruitment update."; timeout = 12
    },
    @{
      key = "mgcub"; univ = "MGCUB Motihari"; prefix = "MGCUB"; page = "https://mgcub.ac.in/"; base = "https://mgcub.ac.in/"
      hrefRe = '(?i)storage/content_files/.*\.pdf'
      skipRe = '(?i)Newsletter|Tender|Annual\s*Report'
      summary = "Mahatma Gandhi Central University (MGCUB) Motihari official admission & faculty notice."; timeout = 12
    },
    @{
      key = "cnlu"; univ = "CNLU Patna"; prefix = "CNLU Patna"; page = "https://cnlu.ac.in/"; base = "https://cnlu.ac.in/"
      hrefRe = '(?i)wp-content/uploads/202[5-7]/.*\.pdf'
      skipRe = '(?i)Tender|Holiday'
      summary = "Chanakya National Law University (CNLU) Patna examination & result notice."; timeout = 12
    }
  )

  foreach ($cfg in $directUnivSites) {
    $uh = Fetch-Text $cfg.page $cfg.timeout
    if (-not $uh) { continue }
    $seenU = @{}
    foreach ($m in [regex]::Matches($uh, '<a[^>]+href="([^"]{1,350})"[^>]{0,200}>((?:(?!</a>)[\s\S]){1,350}?)</a>', 'IgnoreCase')) {
      $rawHref = $m.Groups[1].Value.Trim()
      if ($rawHref -notmatch $cfg.hrefRe) { continue }
      $txt = Clean-Text $m.Groups[2].Value
      if ($txt.Length -lt 10 -or $txt -match $cfg.skipRe) { continue }
      $fullU = (Resolve-AbsUrl $cfg.base $rawHref).Replace(" ", "%20")
      if ($seenU.ContainsKey($fullU)) { continue }
      $seenU[$fullU] = $true
      $pubStr = ""
      if ($txt -match '(\d{1,2}[-/.]\d{1,2}[-/.]202\d)') { $pubStr = $Matches[1].Replace('/', '-').Replace('.', '-') }
      $idxU = $seenU.Count
      $tShort = if ($txt.Length -gt 140) { $txt.Substring(0, 140) } else { $txt }
      $items.Add((Make-FeedItem ("$($cfg.key)-" + [Math]::Abs($fullU.GetHashCode())) "$($cfg.prefix): $tShort" "universities" $fullU $cfg.univ "" $pubStr ($idxU -le 2) $cfg.univ $cfg.summary "" $idxU 16.0))
      if ($seenU.Count -ge 6) { break }
    }
  }

  # 13-19. Official Portals for WAF/JS Bihar Universities (paired with aggregator auto-routing)
  foreach ($cu in @(
    @{ id = "lnmu"; title = "LNMU Darbhanga: Official Portal, Result, Admit Card & Exam Form Notice Board"; url = "https://www.lnmu.ac.in/"; univ = "LNMU Darbhanga"; sum = "Lalit Narayan Mithila University (LNMU) Darbhanga UG/PG Admission, Admit Card & Result Portal." },
    @{ id = "tmbu"; title = "TMBU Bhagalpur: Official Examination, Result & Admission Notification Portal"; url = "https://tmbuniv.ac.in/"; univ = "TMBU Bhagalpur"; sum = "Tilka Manjhi Bhagalpur University (TMBU) Bhagalpur UG/PG Admission, Exam Form & Result Portal." },
    @{ id = "bnmu"; title = "BNMU Madhepura: UMIS Student Portal, Result, Admit Card & Exam Notice Board"; url = "https://bnmu.ac.in/"; univ = "BNMU Madhepura"; sum = "Bhupendra Narayan Mandal University (BNMU) Madhepura UMIS Admission, Exam & Result Portal." },
    @{ id = "jpu"; title = "JP University Chapra: Official Examination, Result & UG/PG Admission Portal"; url = "https://jpv.ac.in/"; univ = "JP University Chapra"; sum = "Jai Prakash University (JPU) Chapra UG/PG Registration, Exam Form & Result Portal." },
    @{ id = "nou"; title = "Nalanda Open University (NOU): Admission, Exam Schedule & Result Portal"; url = "https://nou.ac.in/"; univ = "Nalanda Open University"; sum = "Nalanda Open University (NOU) Patna Distance UG/PG/Certificate Admission & Result Portal." },
    @{ id = "beu"; title = "Bihar Engineering University (BEU): B.Tech / M.Tech Exam Notice & Result Portal"; url = "https://beu-bih.ac.in/"; univ = "BEU Patna"; sum = "Bihar Engineering University (BEU) Patna Engineering Semester Exam Notice & Result Portal." },
    @{ id = "ksdsu"; title = "KSDSU Darbhanga: Sanskrit University Examination & Admission Notice Portal"; url = "https://ksdsu.edu.in/"; univ = "KSDSU Darbhanga"; sum = "Kameshwar Singh Darbhanga Sanskrit University (KSDSU) Official Portal & Notifications." }
  )) {
    $items.Add((Make-FeedItem "$($cu.id)-portal" $cu.title "universities" $cu.url $cu.univ "" "Active Portal" $false $cu.univ $cu.sum "UG & PG"))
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

function Get-PostSlug([string]$title, [string]$itemId = "", [hashtable]$used = $null) {
  $s = "$title" -replace '(?i)^(?:BPSC\s*Official|BSSC\s*Official|BPSSC\s*Official|BTSC\s*Official)\s*:\s*', ''
  $s = $s -replace '(?i)\|\s*Last\s*Date.*$', ''
  $s = $s -replace '\[[^\]]+\]', ' '
  $s = $s.Replace('&', ' and ').ToLowerInvariant()
  $s = ($s -replace '[^a-z0-9]+', '-').Trim('-')
  if ($s.Length -gt 72) {
    $cut = $s.Substring(0, 72)
    $nextCh = if ($s.Length -gt 72) { $s[72] } else { '-' }
    if ($nextCh -ne '-' -and $cut.Contains('-')) {
      $cut = $cut.Substring(0, $cut.LastIndexOf('-'))
    }
    $s = $cut.Trim('-')
  }
  if ($s.Length -lt 6) {
    $tail = ("$itemId".ToLowerInvariant() -replace '[^a-z0-9]+', '-').Trim('-')
    $s = if ($tail) { "post-$tail" } else { "sargam-update" }
  }
  if ($null -ne $used) {
    $base = $s
    $n = 2
    while ($used.ContainsKey($s)) {
      $s = "$base-$n"
      $n++
    }
    $used[$s] = $true
  }
  return $s
}

function Clean-ShortInfo([string]$raw, [string]$title = "", [string]$cat = "forms", [string]$officialDomain = "", [string]$lastDate = "", [string]$totalPost = "", [string]$advtNo = "") {
  $txt = ("$raw" -replace '\s+', ' ').Trim()
  $txt = ($txt -replace '(?i)^(?:Short\s*Information|Post\s*(?:Name|Brief)\s*:?)\s*[\-–:]*\s*', '').Trim()
  $txt = ($txt -replace '(?i)(?:WWW\.SARKARIRESULT\.[A-Z]+|Sarkari\s*Result(?:\.com)?|BiharHelp\.in|FreeJobAlert\.com|FastJobSearchers\.com)', '').Trim()
  $txt = ($txt -replace '\s{2,}', ' ').Trim(' ', ',', ';', ':', '-')
  if ($txt.EndsWith("...") -or $txt.EndsWith("…")) {
    $wo = $txt.TrimEnd('.', '…', ' ')
    $lastSent = [Math]::Max($wo.LastIndexOf('.'), $wo.LastIndexOf([char]0x0964))
    if ($lastSent -ge 80) {
      $txt = $wo.Substring(0, $lastSent + 1).Trim()
    } else {
      $sp = $wo.LastIndexOf(' ')
      $txt = if ($sp -gt 40) { ($wo.Substring(0, $sp).Trim(' ', ',', ';', ':', '-') + ".") } else { "" }
    }
  }
  if ($txt.Length -gt 680) {
    $cand = $txt.Substring(0, 680)
    $endP = [Math]::Max($cand.LastIndexOf('. '), $cand.LastIndexOf(([char]0x0964) + ' '))
    if ($endP -ge 220) {
      $txt = $cand.Substring(0, $endP + 1).Trim()
    } else {
      $sp = $cand.LastIndexOf(' ')
      $txt = if ($sp -gt 200) { ($cand.Substring(0, $sp).Trim(' ', ',', ';', ':', '-') + ".") } else { ($cand.Trim() + ".") }
    }
  }
  if ($txt.Length -ge 55) {
    $lastCh = $txt[$txt.Length - 1]
    if ($lastCh -ne '.' -and $lastCh -ne '!' -and $lastCh -ne '?' -and [int]$lastCh -ne 0x0964) { $txt += "." }
    return $txt
  }

  $cleanTit = ("$title" -replace '(?i)\|\s*Last\s*Date.*$', '').Trim()
  $domStr = if ($officialDomain) { $officialDomain } else { "the official portal" }
  $catPhrase = switch ($cat) {
    "admit_cards"   { "admit card, exam date, and exam city slip schedule" }
    "answer_keys"   { "provisional/final answer key PDF and objection schedule" }
    "results"       { "official result, merit list, and scorecard details" }
    "admission"     { "online admission application, counselling dates, and seat allotment" }
    "scholarships"  { "scholarship registration, income eligibility, and DBT payment schedule" }
    "schemes"       { "government welfare scheme benefits, eligibility rules, and registration steps" }
    "offline_forms" { "offline application form download, postal submission, and document verification" }
    "govt_portals"  { "verified citizen service portal features, login instructions, and direct services" }
    "universities"  { "university exam form, notice schedule, and student portal updates" }
    default         { "online application schedule, eligibility criteria, and recruitment notification" }
  }
  $parts = New-Object System.Collections.Generic.List[string]
  $parts.Add("The concerned authority has released an official notification for $cleanTit on $domStr covering $catPhrase.")
  if ($advtNo) { $parts.Add("Candidates can refer to Advertisement / Notice No. $advtNo for complete official terms.") }
  if ($totalPost) { $parts.Add("This update covers $totalPost notified positions / seats as per the official notice.") }
  if ($cat -in @('admit_cards','answer_keys','results')) {
    if ($cat -eq 'admit_cards') { $parts.Add("Applicants are advised to download their official admit card, check exam city and shift timing carefully, and carry an original valid Photo ID to the exam center.") }
    elseif ($cat -eq 'answer_keys') { $parts.Add("Candidates should verify their responses against the official provisional or final answer key PDF and submit any objections before the closing deadline.") }
    else { $parts.Add("Candidates can check their roll number in the official result PDF or scorecard and keep a printout for document verification and counselling.") }
  }
  elseif ($lastDate) { $parts.Add("Eligible applicants should review all document requirements and complete the process before $lastDate.") }
  else { $parts.Add("Applicants are advised to read the official notification carefully and prepare scanned documents in advance before submitting online.") }
  return ($parts -join ' ')
}

function Normalize-DocLine([string]$raw) {
  $txt = ("$raw" -replace '\s+', ' ').Trim()
  if (-not $txt -or $txt.Length -lt 3) { return @() }
  $txt = ($txt -replace '(?i)^(?:Kindly\s*)?(?:Check\s*(?:and|&)?\s*(?:Collect|College)|Ready\s*(?:and\s*)?Scan|Collect|College)\s*(?:the\s*)?(?:All\s*)?(?:Documents?|Form)?\s*(?:Related\s*to\s*(?:Recruitment|Application)\s*Form)?\s*[\-–—:]*\s*', '').Trim()
  $txt = ($txt -replace '(?i)^(?:Kindly\s*Check\s*(?:and|&)?\s*(?:Collect|College)\s*(?:the)?\s*[\-–—:]*\s*)', '').Trim()
  $txt = ($txt -replace '(?i)^(?:Before\s*Apply\s*Online\s*Must\s*Check\s*(?:All\s*)?Columns\s*Carefully)\s*[\-–—:]*\s*', '').Trim()
  $txt = ($txt -replace '(?i),?\s*\b(?:Etc\.?|All\s*Document|Basic\s*Details)\b\.?', '').Trim(' ', ',', '.', '-', '–', ':')
  if (-not $txt -or $txt -match '(?i)^(?:Document|Documents|Required\s*Documents?|College\s*the\s*All\s*Document|Check\s*All|Kindly\s*Check)$') { return @() }
  if ($txt -match '(?i)Sarkari\s*Result|Read\s*(?:the\s*)?(?:Full\s*)?Notification|Before\s*(?:Apply|Submit)|Check\s*Your\s*Details\s*Before|Take\s*A\s*Print\s*Out\s*Of\s*Final') { return @() }

  if ($txt.Contains(',') -and $txt.Length -le 130 -and -not $txt.Contains('(')) {
    $mapLbl = @{
      "photo"           = "Passport Size Recent Color Photograph"
      "photograph"      = "Passport Size Recent Color Photograph"
      "sign"            = "Scanned Candidate Signature (White Paper, Black/Blue Ink)"
      "signature"       = "Scanned Candidate Signature (White Paper, Black/Blue Ink)"
      "id proof"        = "Valid Government Photo ID Proof (Aadhaar / PAN / Voter ID)"
      "eligibility"     = "Required Educational Qualification Marksheets & Certificates"
      "address details" = "Permanent & Correspondence Address Proof (Niwas / Aadhaar)"
      "hand writing"    = "Scanned Handwritten Declaration (If Prescribed)"
      "thumb"           = "Left/Right Thumb Impression Scan (If Applicable)"
    }
    $out = New-Object System.Collections.Generic.List[string]
    foreach ($chRaw in ($txt -split ',')) {
      $ch = $chRaw.Trim(' ', '.', ',', '-', '–', ':')
      if ($ch.Length -lt 3) { continue }
      $low = $ch.ToLowerInvariant()
      if ($mapLbl.ContainsKey($low)) { $out.Add($mapLbl[$low]) }
      else { $out.Add($ch.Substring(0, 1).ToUpperInvariant() + $ch.Substring(1)) }
    }
    return @($out)
  }

  $txt = if ($txt.Length -gt 1) { $txt.Substring(0, 1).ToUpperInvariant() + $txt.Substring(1) } else { $txt.ToUpperInvariant() }
  if ($txt.Length -ge 4) { return @($txt) }
  return @()
}

function Build-HowToApply([string]$title, [string]$cat = "forms", [string]$officialDomain = "", [string]$advtNo = "", [bool]$hasLogin = $false, [bool]$hasPay = $false) {
  $dom = if ($officialDomain) { $officialDomain } else { "the official portal" }
  $advtTxt = if ($advtNo) { " (Advt / Notice No. $advtNo)" } else { "" }
  if ($cat -eq "admit_cards") {
    return @(
      "Visit the official portal ($dom) using the verified link above$advtTxt.",
      "Click on the 'Download Admit Card / Hall Ticket / Exam City' link on the dashboard.",
      "Enter your Registration Number / Roll Number, Date of Birth (DOB), and security captcha.",
      "Verify your Exam Date, Shift Timing, Exam City, and Candidate Photo printed on the admit card.",
      "Download the PDF and take a clear A4 printout along with one original Aadhaar/Photo ID for the exam center."
    )
  }
  if ($cat -eq "answer_keys") {
    return @(
      "Open the official website ($dom) or click the 'Download Answer Key PDF' button above.",
      "Log in with your Registration ID / Roll Number and Password (if candidate login is required) or open the direct PDF notice.",
      "Match your Question Booklet Set / Shift code carefully against the official provisional or final Answer Key.",
      "If you find any discrepancy, use the 'Raise Objection' link before the closing deadline with valid textbook references."
    )
  }
  if ($cat -eq "results") {
    return @(
      "Go to the official result portal ($dom) from the verified link panel above$advtTxt.",
      "Select the relevant Result / Merit List / Scorecard PDF link for your exam.",
      "Check your Roll Number / Name in the merit PDF or log in using Application ID and Date of Birth for your Scorecard.",
      "Download and print the Scorecard / Allotment Letter for document verification and counselling rounds."
    )
  }
  if ($cat -in @('scholarships', 'schemes')) {
    $shortTit = if ($title.Length -gt 80) { $title.Substring(0, 80) } else { $title }
    return @(
      "Visit the official government portal ($dom) and confirm your eligibility criteria for $shortTit.",
      "Keep Aadhaar Card, active Mobile Number, Bank Passbook (NPCI Aadhaar-seeded), Income, Caste, and Residence certificates ready.",
      "Complete New Registration (OTP verification) and log in to enter bank, personal, and academic details accurately.",
      "Upload clean PDF/JPG scans of required documents and verify all entries before final lock.",
      "Download the Final Submitted Acknowledgement Receipt and track application / DBT payment status regularly on the portal."
    )
  }
  $steps = New-Object System.Collections.Generic.List[string]
  $steps.Add("Open the verified official portal ($dom) and carefully read the complete Official Notification PDF$advtTxt.")
  $steps.Add("Check age limit, educational qualification, category-wise seat distribution, and document requirements before starting.")
  $steps.Add("Keep scanned passport-size photograph, signature, Aadhaar/Photo ID, and relevant marksheets ready in the prescribed file size.")
  $steps.Add("Complete New Registration and Candidate Login, fill all personal and academic columns accurately, and upload required documents.")
  if ($hasPay -or ($cat -in @('forms', 'admission'))) {
    $steps.Add("Pay the prescribed application fee online via UPI, Debit/Credit Card, or Net Banking (if applicable to your category).")
  }
  $steps.Add("Preview the complete form, submit finally before the last date, and print/save the Final Confirmation Page PDF.")
  return @($steps)
}

function Split-DocsRequiredOptional($rawDocs, [string]$title = "", [string]$cat = "forms") {
  $optRx = '(?i)caste|category|sc/st|\bobc\b|\bncl\b|non-?creamy|\bews\b|income|domicile|niwas|residence|divyang|\bpwd\b|udid|ex-?serviceman|experience|\bnoc\b|\bncc\b|sports|marriage|affidavit|depend|applicable|if\s*any|optional'
  $req = [System.Collections.Generic.List[string]]::new()
  $opt = [System.Collections.Generic.List[object]]::new()
  $sReq = @{}; $sOpt = @{}
  foreach ($d in @($rawDocs)) {
    foreach ($c in (Normalize-DocLine "$d")) {
      if ($c -match $optRx) {
        $k = $c.ToLowerInvariant()
        if (-not $sOpt.ContainsKey($k)) {
          $sOpt[$k] = $true
          $rs = if ($k -match 'ews') { "Sirf General-EWS 10% reservation aur fee chhoot claim karne par chahiye." }
                elseif ($k -match 'ncl|non-creamy') { "BC/OBC Non-Creamy Layer reservation aur age relaxation ke liye zaruri." }
                elseif ($k -match 'caste|sc/st|obc|category') { "Sirf Reserved Category (BC/EBC/SC/ST) quota, fee chhoot ya PMS scholarship ke liye." }
                elseif ($k -match 'domicile|niwas|residence|address') { "Bihar / State niwasi reservation, female quota ya scholarship eligibility ke liye." }
                elseif ($k -match 'income') { "Scholarship income limit prove karne, EWS ya OBC-NCL certificate ke liye." }
                elseif ($k -match 'pwd|divyang|udid|disab') { "Sirf 40%+ Divyang reservation ya extra time/scribe lene par zaruri." }
                elseif ($k -match 'noc|experience|serviceman|ncc') { "Sirf tab chahiye jab post me experience manga ho, ya aap govt employee/Ex-Serviceman hon." }
                else { "Sirf laagu hone (reservation / special category / scholarship) par chahiye — sabhi ke liye compulsory nahi." }
          $opt.Add([PSCustomObject]@{ name = $c; reason = $rs })
        }
      } else {
        $k = $c.ToLowerInvariant()
        if (-not $sReq.ContainsKey($k)) { $sReq[$k] = $true; $req.Add($c) }
      }
    }
  }
  $defReq = if ($cat -in @('admit_cards','results','answer_keys')) {
    @(
      "Registration Number / Application ID / Roll Number",
      "Date of Birth / Candidate Login Password",
      "Original Valid Photo ID Proof (Aadhaar Card / PAN / Voter ID)"
    ) + $(if ($cat -eq 'admit_cards') { @("Printed Admit Card + 2 Recent Color Photos (Exam Center)") } else { @() })
  } else {
    @(
      "Passport Size Recent Color Photo & Hindi/English Signature",
      "Aadhaar Card / Valid Govt Photo ID Proof",
      "10th / 12th / Required Academic Marksheet & Certificate",
      "Active Personal Mobile Number & Email ID (OTP Verification)"
    ) + $(if ($cat -in @('scholarships','schemes')) { @("Aadhaar-Seeded (NPCI Link) Bank Passbook") } else { @() })
  }
  $defOpt = if ($cat -in @('admit_cards','results','answer_keys')) {
    @([PSCustomObject]@{ name = "Scribe / PwD Medical Certificate (Exam Day)"; reason = "Sirf unhi Divyang abhyarthiyon ke liye jinhone extra time ya scribe opt kiya hai." })
  } else {
    @(
      [PSCustomObject]@{ name = "Caste / EWS / OBC-NCL Certificate (RTPS)"; reason = "Sirf Reserved Category (BC/EBC/SC/ST/EWS) quota ya kam application fee lene par chahiye." },
      [PSCustomObject]@{ name = "Bihar Niwas / Domicile Certificate"; reason = "State reservation, female relaxation ya Bihar scholarship/yojana claim karne par zaruri." },
      [PSCustomObject]@{ name = "Income Certificate (आय प्रमाण पत्र)"; reason = "Scholarship income criteria ya OBC-NCL / EWS banana ho tabhi zaruri." },
      [PSCustomObject]@{ name = "PwD / Experience / NOC Certificate"; reason = "Sirf Divyang reservation, maange gaye experience ya pehle se govt service NOC ke liye." }
    )
  }
  foreach ($dr in $defReq) {
    if ($req.Count -ge 5) { break }
    $drUse = $dr
    $fw = ($drUse -split '\s+')[0].ToLowerInvariant()
    if ($drUse.ToLowerInvariant().Contains("printed admit card") -and (@($req | Where-Object { $_.ToLowerInvariant().Contains("photo") })).Count) {
      $drUse = "Printed Copy of Official Admit Card / Hall Ticket"
      $fw = "printed"
    }
    if (-not (@($req | Where-Object { $_.ToLowerInvariant().Contains($fw) })).Count) { $req.Add($drUse) }
  }
  foreach ($do in $defOpt) {
    if ($opt.Count -ge 5) { break }
    $fw = ($do.name -split '\s+')[0].ToLowerInvariant()
    if (-not (@($opt | Where-Object { $_.name.ToLowerInvariant().Contains($fw) })).Count) { $opt.Add($do) }
  }
  return [PSCustomObject]@{ required = @($req | Select-Object -First 7); optional = @($opt | Select-Object -First 6) }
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
      if ($cellTexts.Count -ge 2 -and $joinedHead -notmatch '(?i)How\s*to\s*Fill|Important\s*Links|Sarkari\s*Result|Interested\s*Candidates|Some\s*Useful|Important\s*Dates|Application\s*Fee|Download\s*(?:Pre|Mains|Admit|Result|Notice|PDF)|Click\s*Here|Apply\s*Online|Check\s*Result|Official\s*Website') {
        if ($cellTexts[0].Length -ge 2) { $activeTable.rows.Add(@($cellTexts)) }
        if ($eligCol -ge 0 -and $eligCol -lt $cellTexts.Count -and $cellTexts[$eligCol].Length -ge 4) {
          Add-UniqueLine $eligibility "$($cellTexts[0]): $($cellTexts[$eligCol])"
        } elseif ($activeTable.headers.Count -eq 3 -and $cellTexts.Count -ge 3 -and $cellTexts[2].Length -ge 8 -and ($activeTable.headers[2] -notmatch '(?i)Marks|Total|Age|Seat|Vacanc|Post') -and ($cellTexts[2] -match '(?i)Pass|Class|Graduate|Degree|Diploma|10th|12th|B\.|M\.|ITI|BSc|BA|BCom')) {
          Add-UniqueLine $eligibility "$($cellTexts[0]) ($($cellTexts[1]) Post): $($cellTexts[2])"
        }
      } else {
        if ($activeTable.rows.Count -gt 0) { $vacancyTables.Add($activeTable) }
        $activeTable = $null
        $eligCol = -1
      }
    }

    if ($cells.Count -eq 2 -and $cellTexts[0] -match '(?i)Short\s*Information' -and -not $shortInfo -and $cellTexts[1].Length -gt 20) {
      $shortInfo = Clean-ShortInfo $cellTexts[1]
      continue
    }

    if ($cells.Count -eq 2 -and $cellTexts[0].Length -ge 3 -and $cellTexts[0].Length -le 60 -and $cellTexts[1].Length -ge 1 -and $cellTexts[1].Length -le 900 -and ($cells[0].Groups[1].Value -notmatch '<li')) {
      $k = $cellTexts[0]; $v = $cellTexts[1]
      if ($k.Trim(' ', ':').ToLowerInvariant() -eq $v.Trim(' ', ':').ToLowerInvariant()) { continue }
      $kv = "${k}: ${v}"
      if ($k -match '(?i)Short\s*Information' -and -not $shortInfo -and $v.Length -gt 20) {
        $shortInfo = Clean-ShortInfo $v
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
          $shortInfo = Clean-ShortInfo $joined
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
            foreach ($cleanDoc in (Normalize-DocLine $ln)) {
              Add-UniqueLine $documents $cleanDoc
            }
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
      if ($sec -match '(?i)related|recent|popular|trending|category|quick\s*link|menu|footer|sidebar|navigation') { continue }
      $lis = [regex]::Matches($hm.Groups[3].Value, '<li[^>]*>([\s\S]{3,400}?)</li>', 'IgnoreCase')
      foreach ($li in $lis) {
        $txt = Clean-Text $li.Groups[1].Value
        if ($txt.Length -lt 5 -or $txt.Length -gt 240) { continue }
        if ($txt -match '(?i)Admission\s*Updates|Exam\s*Syllabus|Government\s*Schemes|Question\s*Papers|Career\s*Guidance') { continue }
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
      $href = Clean-OfficialUrl $a.Groups[1].Value.Trim()
      $lbl = Clean-Text $a.Groups[2].Value
      if (-not $href -or -not (Test-OfficialUrl $href) -or $href -eq $targetUrl -or $lbl.Length -lt 4) { continue }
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
    if ($lowUrl -match 'admit|exam-city|hall-ticket|result|answer' -or ($itemCat -in @('admit_cards','results','answer_keys'))) {
      Add-UniqueLine $documents "Registration Number / Roll Number & Date of Birth / Password"
      Add-UniqueLine $documents "Original Valid Photo ID Proof (Aadhaar Card / Voter ID / PAN / DL)"
      Add-UniqueLine $documents "2 Passport Size Color Photographs (Exam Day)"
    } else {
      Add-UniqueLine $documents "Passport Size Recent Color Photo & Signature (Hindi/English)"
      Add-UniqueLine $documents "Aadhaar Card / Valid Photo ID Proof"
      Add-UniqueLine $documents "10th / 12th / Graduation Marksheet & Certificate (As per Eligibility)"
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

  $sortedActs = @($actions | Sort-Object -Property score -Descending | Select-Object -First 10)
  $cleanActs = @($sortedActs | ForEach-Object { [PSCustomObject]@{ label = $_.label; url = $_.url } })
  $roles = Extract-RoleLinks $cleanActs $itemCat
  $pageAdvt = Extract-AdvtNo "$shortInfo $totalPost" "$($roles.notifUrl) $($roles.primaryUrl)"
  if (-not $roles.notifUrl -and $notificationUrl -and (Test-OfficialUrl $notificationUrl)) {
    $roles.notifUrl = $notificationUrl
  }

  $docSplit = Split-DocsRequiredOptional @($documents | Select-Object -First 10) $shortInfo $itemCat
  $result = [PSCustomObject]@{
    ok                = $true
    url               = $roles.primaryUrl
    officialUrl       = $roles.officialUrl
    applyUrl          = $roles.applyUrl
    admitCardUrl      = $roles.admitCardUrl
    examCityUrl       = $roles.examCityUrl
    answerKeyUrl      = $roles.answerKeyUrl
    objectionUrl      = $roles.objectionUrl
    resultUrl         = $roles.resultUrl
    loginUrl          = $roles.loginUrl
    paymentUrl        = $roles.paymentUrl
    advtNo            = $pageAdvt
    shortInfo         = $shortInfo
    totalPost         = $totalPost
    dates             = @($dates | Select-Object -First 10)
    fees              = @($fees | Select-Object -First 10)
    ageLimit          = @($ageLimit | Select-Object -First 6)
    eligibility       = @($eligibility | Select-Object -First 10)
    vacancyTables     = @($vacancyTables | Where-Object { $_.rows.Count -gt 0 } | Select-Object -First 3)
    documents         = @($documents | Select-Object -First 8)
    documentsRequired = $docSplit.required
    documentsOptional = $docSplit.optional
    highlights        = @($highlights | Select-Object -First 12)
    actions           = @($cleanActs | Select-Object -First 8)
    notificationUrl   = $roles.notifUrl
  }
  $script:DetailsCache[$targetUrl] = @{ at = (Get-Date); data = $result }
  if ($roles.primaryUrl -and $roles.primaryUrl -ne $targetUrl) {
    $script:DetailsCache[$roles.primaryUrl] = @{ at = (Get-Date); data = $result }
  }
  return $result
}

function Get-LiveFeeds([bool]$forceRefresh = $false) {
  if (-not $forceRefresh -and (Test-Path $CachePath)) {
    $ageMins = ((Get-Date) - (Get-Item $CachePath).LastWriteTime).TotalMinutes
    if ($ageMins -lt 55) {
      $cached = Read-JsonFile $CachePath $null
      if ($cached -and $cached.items -and $cached.items.Count -gt 0 -and $null -ne $cached.expiredHidden -and $cached.schemaVer -ge 9) {
        Sync-DetailsCacheFromDisk
        return $cached
      }
    }
  }

  $sw = [System.Diagnostics.Stopwatch]::StartNew()
  $all = New-Object System.Collections.Generic.List[object]
  foreach ($x in (Parse-DirectOfficialGovt)) { $all.Add($x) }
  foreach ($x in (Parse-BiharUniversities)) { $all.Add($x) }
  foreach ($x in (Parse-SarkariPage "https://www.sarkariresult.com/latestjob/" "forms" 90)) { $all.Add($x) }
  foreach ($x in (Parse-SarkariPage "https://www.sarkariresult.com/admitcard/" "admit_cards" 50)) { $all.Add($x) }
  foreach ($x in (Parse-SarkariPage "https://www.sarkariresult.com/admission/" "admission" 35)) { $all.Add($x) }
  foreach ($x in (Parse-SarkariPage "https://www.sarkariresult.com/answerkey/" "answer_keys" 35)) { $all.Add($x) }
  foreach ($x in (Parse-SarkariPage "https://www.sarkariresult.com/result/" "results" 35)) { $all.Add($x) }
  foreach ($x in (Parse-SarkariCm 60)) { $all.Add($x) }
  foreach ($x in (Parse-BiharJobPortal 45)) { $all.Add($x) }
  foreach ($x in (Parse-FreeJobAlert 45)) { $all.Add($x) }
  foreach ($x in (Parse-RojgarResult 35)) { $all.Add($x) }
  foreach ($x in (Parse-ResultBharat 20)) { $all.Add($x) }
  foreach ($x in (Parse-FastJobSearchers 40)) { $all.Add($x) }
  foreach ($x in (Parse-BiharHelp 20)) { $all.Add($x) }
  foreach ($x in (Parse-IndGovtJobs 10)) { $all.Add($x) }
  if ($ScrapeOnly) { [Console]::Error.WriteLine("[Scrape] Phase1 listings=$($all.Count) in $($sw.Elapsed.TotalSeconds.ToString('0.1'))s") }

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
  $fastHttp.Timeout = [TimeSpan]::FromSeconds(6)
  $fastHttp.DefaultRequestHeaders.UserAgent.ParseAdd("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 Chrome/131.0.0.0 Safari/537.36")
  try {
    $batchSize = 24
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
    # Gentle retry + curl fallback for WAF/rate-limited Scholarship, Scheme, BiharHelp, ResultBharat pages
    $missed = @($toResolve | Where-Object { -not $rawHtmlMap.ContainsKey($_.url) -and ($_.category -in @('scholarships','schemes') -or $_.url -match 'biharhelp|resultbharat') } | Select-Object -First 25)
    foreach ($mit in $missed) {
      $mh = Fetch-Text $mit.url 6
      if ($mh) { $rawHtmlMap[$mit.url] = $mh }
    }
  } finally {
    $fastHttp.Dispose()
  }
  if ($ScrapeOnly) { [Console]::Error.WriteLine("[Scrape] Phase2 resolved=$($rawHtmlMap.Count)/$($toResolve.Count) in $($sw.Elapsed.TotalSeconds.ToString('0.1'))s") }

  $rawDetails = @{}
  foreach ($it in $candidates) {
    if ($rawHtmlMap.ContainsKey($it.url)) {
      $rawDetails[$it.url] = Get-PostDetails $it.url $it.category $rawHtmlMap[$it.url]
    }
  }

  # Cross-source grouping by canonical exam key + Advt No
  $grouped = @{}
  $droppedNonOfficial = 0
  foreach ($it in $candidates) {
    $lu = $it.url
    $det = if ($rawDetails.ContainsKey($lu)) { $rawDetails[$lu] } else { $null }
    $actUrls = if ($det -and $det.actions) { ($det.actions | ForEach-Object { $_.url }) -join ' ' } else { "" }
    $advt = Extract-AdvtNo $it.title "$lu $actUrls"
    if (-not $advt -and $det -and $det.advtNo) { $advt = $det.advtNo }

    if ($it.category -ne 'universities' -and -not (Test-OfficialUrl $lu)) {
      if (-not $det -or -not $det.actions -or $det.actions.Count -eq 0) {
        $droppedNonOfficial++; continue
      }
    } elseif (-not (Test-OfficialUrl $lu)) {
      $droppedNonOfficial++; continue
    }

    $ckey = if ($it.category -eq 'universities' -or $it.id -like 'buhs-*') { $it.id } else { Get-CanonicalExamKey $it.title $it.category $advt }
    if (-not $grouped.ContainsKey($ckey)) {
      $grouped[$ckey] = [PSCustomObject]@{ items = [System.Collections.Generic.List[object]]::new(); dets = [System.Collections.Generic.List[object]]::new(); advt = $advt }
    }
    $grouped[$ckey].items.Add($it)
    if ($det) { $grouped[$ckey].dets.Add($det) }
    if (-not $grouped[$ckey].advt -and $advt) { $grouped[$ckey].advt = $advt }
  }

  # Secondary cross-source dedup pass
  function Get-GrpSig($grp) {
    $it0 = $grp.items[0]
    $ci = Get-CoreExamInfo $it0.title
    $st = if ($it0.category -eq 'admit_cards') { 'admit' } elseif ($it0.category -eq 'results') { 'result' } elseif ($it0.category -eq 'admission') { 'adm' } else { $ci.stage }
    $yrs = @($ci.tokens | Where-Object { $_ -match '^202\d$' })
    $core = @($ci.tokens | Where-Object { $_ -notmatch '^202\d$' -and $_ -ne 'bihar' })
    if ($core.Count -eq 0) { $core = @($ci.tokens | Where-Object { $_ -notmatch '^202\d$' }) }
    $urls = [System.Collections.Generic.HashSet[string]]::new()
    foreach ($x in $grp.items) {
      $xu = Clean-OfficialUrl $x.url
      if ((($xu -replace '^https?://[^/]+', '').Trim('/')).Length -gt 2) { [void]$urls.Add($xu.TrimEnd('/').ToLowerInvariant()) }
    }
    foreach ($d in $grp.dets) {
      if ($d.actions) {
        foreach ($a in $d.actions) {
          $au = Clean-OfficialUrl "$($a.url)"
          if ((($au -replace '^https?://[^/]+', '').Trim('/')).Length -gt 2) { [void]$urls.Add($au.TrimEnd('/').ToLowerInvariant()) }
        }
      }
    }
    $nAdvt = if ($grp.advt) { Normalize-AdvtKey $grp.advt } else { "" }
    return [PSCustomObject]@{ stage = $st; org = $ci.org; yrs = $yrs; core = $core; urls = $urls; advt = $nAdvt }
  }
  $mKeys = @($grouped.Keys)
  $sigs = @{}
  foreach ($k in $mKeys) { $sigs[$k] = Get-GrpSig $grouped[$k] }
  $absorbed = @{}
  for ($i = 0; $i -lt $mKeys.Count; $i++) {
    $ka = $mKeys[$i]
    if ($absorbed.ContainsKey($ka) -or $grouped[$ka].items[0].category -eq 'universities') { continue }
    $sa = $sigs[$ka]
    for ($j = $i + 1; $j -lt $mKeys.Count; $j++) {
      $kb = $mKeys[$j]
      if ($absorbed.ContainsKey($kb) -or $grouped[$kb].items[0].category -eq 'universities') { continue }
      $sb = $sigs[$kb]
      $sharedU = $false
      foreach ($u in $sa.urls) { if ($sb.urls.Contains($u)) { $sharedU = $true; break } }
      if ($sa.stage -ne $sb.stage) { continue }
      if (-not $sharedU -and ($grouped[$ka].items[0].id -like 'buhs-*' -or $grouped[$kb].items[0].id -like 'buhs-*')) { continue }
      if (-not $sharedU) {
        if ($sa.org -and $sb.org -and $sa.org -ne $sb.org) { continue }
        if ($sa.advt -and $sb.advt -and $sa.advt -ne $sb.advt) { continue }
        if ($sa.stage -eq 'adm' -and $sa.yrs.Count -gt 0 -and $sb.yrs.Count -gt 0 -and (($sa.yrs -join ',') -ne ($sb.yrs -join ','))) { continue }
      }
      $ordA = @($sa.core | Where-Object { $_ -match '^\d+(?:st|nd|rd|th)$' }) -join ','
      $ordB = @($sb.core | Where-Object { $_ -match '^\d+(?:st|nd|rd|th)$' }) -join ','
      if (-not $sharedU -and $ordA -and $ordB -and $ordA -ne $ordB) { continue }
      $inter = @($sa.core | Where-Object { $sb.core -contains $_ })
      $unionCount = (@($sa.core + $sb.core | Select-Object -Unique)).Count
      $ov = if ($unionCount -gt 0) { $inter.Count / $unionCount } else { 0.0 }
      $subMatch = ($inter.Count -eq $sa.core.Count -or $inter.Count -eq $sb.core.Count)
      $tokMatch = ($inter.Count -ge 2 -and ($ov -ge 0.65 -or $subMatch)) -or ($sa.org -and ($sa.org -eq $sb.org) -and $inter.Count -ge 1 -and $subMatch)
      if ($sharedU -or $tokMatch) {
        $isAGovt = (@($grouped[$ka].items | Where-Object { $_.verifiedLevel -eq 'govt' })).Count -gt 0
        $isBGovt = (@($grouped[$kb].items | Where-Object { $_.verifiedLevel -eq 'govt' })).Count -gt 0
        foreach ($x in $grouped[$kb].items) { $grouped[$ka].items.Add($x) }
        foreach ($d in $grouped[$kb].dets) { $grouped[$ka].dets.Add($d) }
        if ((-not $grouped[$ka].advt -or ($isBGovt -and -not $isAGovt)) -and $grouped[$kb].advt) { $grouped[$ka].advt = $grouped[$kb].advt }
        $absorbed[$kb] = $true
        $sigs[$ka] = Get-GrpSig $grouped[$ka]
        $sa = $sigs[$ka]
      }
    }
  }
  foreach ($kb in $absorbed.Keys) { $grouped.Remove($kb) }

  # Parallel 1-hop fetch of unique non-PDF official portal targets to catch session mismatch & discover PDF/Login/Pay links
  $portalTargets = New-Object System.Collections.Generic.List[object]
  $seenPt = @{}
  foreach ($ckey in $grouped.Keys) {
    $grp = $grouped[$ckey]
    $baseIt = $grp.items[0]
    if ($baseIt.category -eq 'universities') { continue }
    foreach ($det in $grp.dets) {
      if ($det.actions) {
        foreach ($a in ($det.actions | Select-Object -First 3)) {
          $pu = Clean-OfficialUrl "$($a.url)"
          if ($pu -and -not $seenPt.ContainsKey($pu) -and $pu -notmatch '(?i)\.(pdf|docx?|jpg|png)(\?|$)') {
            $seenPt[$pu] = $true
            $portalTargets.Add([PSCustomObject]@{ url = $pu; title = $baseIt.title; cat = $baseIt.category })
          }
        }
      }
    }
    if ((Test-OfficialUrl $baseIt.url) -and -not $seenPt.ContainsKey($baseIt.url) -and $baseIt.url -notmatch '(?i)\.(pdf|docx?|jpg|png)(\?|$)') {
      $seenPt[$baseIt.url] = $true
      $portalTargets.Add([PSCustomObject]@{ url = $baseIt.url; title = $baseIt.title; cat = $baseIt.category })
    }
  }

  $portalInfoMap = @{}
  $portalHttp = New-Object System.Net.Http.HttpClient
  $portalHttp.Timeout = [TimeSpan]::FromSeconds(4)
  $portalHttp.DefaultRequestHeaders.UserAgent.ParseAdd("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 Chrome/131.0.0.0 Safari/537.36")
  try {
    $maxCheck = [Math]::Min(320, $portalTargets.Count)
    $batchSize = 40
    for ($off = 0; $off -lt $maxCheck; $off += $batchSize) {
      $endIdx = [Math]::Min($maxCheck - 1, $off + $batchSize - 1)
      $tMap = @()
      for ($k = $off; $k -le $endIdx; $k++) {
        $pt = $portalTargets[$k]
        try { $tMap += [PSCustomObject]@{ pt = $pt; task = $portalHttp.GetStringAsync($pt.url) } } catch {}
      }
      foreach ($tm in $tMap) {
        try {
          $ph = $tm.task.GetAwaiter().GetResult()
          if ($ph) {
            $portalInfoMap[$tm.pt.url] = Inspect-PortalHtml $tm.pt.url $ph $tm.pt.title $tm.pt.cat
          }
        } catch {}
      }
    }
  } finally {
    $portalHttp.Dispose()
  }

  $active = New-Object System.Collections.Generic.List[object]
  $detailsById = @{}

  foreach ($ckey in $grouped.Keys) {
    $grp = $grouped[$ckey]
    $grpItems = @($grp.items | Sort-Object -Property @{ Expression = { if ($_.verifiedLevel -eq 'govt') { 1 } else { 0 } }; Descending = $true }, @{ Expression = { if ($_.lastDate) { 1 } else { 0 } }; Descending = $true }, @{ Expression = { [long]$_.sortTs }; Descending = $true })
    $it = $grpItems[0]

    if ($it.category -eq 'universities') {
      $it | Add-Member -NotePropertyName advtNo -NotePropertyValue $grp.advt -Force
      if (-not $it.officialUrl) { $it | Add-Member -NotePropertyName officialUrl -NotePropertyValue (Get-OfficialSiteUrl $it.url) -Force }
      $it.officialDomain = $(if ($it.officialUrl) { Get-UrlHost $it.officialUrl } else { Get-UrlHost $it.url })
      $it | Add-Member -NotePropertyName verified -NotePropertyValue $true -Force
      $it.verifiedLevel = if ($it.officialDomain -match $script:OfficialGovTldRe) { "govt" } else { "official" }
      $active.Add($it)
      continue
    }

    $pooledActs = New-Object System.Collections.Generic.List[object]
    $seenActU = @{}
    $mergedDates = New-Object System.Collections.Generic.List[string]
    $mergedFees = New-Object System.Collections.Generic.List[string]
    $mergedAge = New-Object System.Collections.Generic.List[string]
    $mergedElig = New-Object System.Collections.Generic.List[string]
    $mergedDocs = New-Object System.Collections.Generic.List[string]
    $mergedHigh = New-Object System.Collections.Generic.List[string]
    $mergedTables = @()
    $mShort = ""; $mTotal = ""

    if (Test-OfficialUrl $it.url) {
      $seenActU[$it.url] = $true
      $sc0 = (Get-OfficialLinkScore $it.url $it.title $it.category) + 20
      $tLbl = if ($it.title.Length -gt 100) { $it.title.Substring(0, 100) } else { $it.title }
      $pooledActs.Add([PSCustomObject]@{ label = $tLbl; url = $it.url; score = $sc0 })
      if ($it.notifUrl -and (Test-OfficialUrl $it.notifUrl) -and -not $seenActU.ContainsKey($it.notifUrl)) {
        $seenActU[$it.notifUrl] = $true
        $scN = (Get-OfficialLinkScore $it.notifUrl "Notification PDF" $it.category) + 15
        $pooledActs.Add([PSCustomObject]@{ label = "Official Notification PDF"; url = $it.notifUrl; score = $scN })
      }
    }

    foreach ($det in $grp.dets) {
      if (-not $mShort -and $det.shortInfo) { $mShort = $det.shortInfo }
      if (-not $mTotal -and $det.totalPost) { $mTotal = $det.totalPost }
      foreach ($x in $det.dates) { if (-not $mergedDates.Contains($x)) { $mergedDates.Add($x) } }
      foreach ($x in $det.fees) { if (-not $mergedFees.Contains($x)) { $mergedFees.Add($x) } }
      foreach ($x in $det.ageLimit) { if (-not $mergedAge.Contains($x)) { $mergedAge.Add($x) } }
      foreach ($x in $det.eligibility) { if (-not $mergedElig.Contains($x)) { $mergedElig.Add($x) } }
      foreach ($x in $det.documents) { if (-not $mergedDocs.Contains($x)) { $mergedDocs.Add($x) } }
      foreach ($x in $det.highlights) { if (-not $mergedHigh.Contains($x)) { $mergedHigh.Add($x) } }
      if ($mergedTables.Count -eq 0 -and $det.vacancyTables) { $mergedTables = $det.vacancyTables }
      if ($det.actions) {
        foreach ($a in $det.actions) {
          $au = Clean-OfficialUrl "$($a.url)"
          if (-not $au -or -not (Test-OfficialUrl $au)) { continue }
          $pi = if ($portalInfoMap.ContainsKey($au)) { $portalInfoMap[$au] } else { $null }
          if ($pi -and -not $pi.ok) { continue }
          if (-not $seenActU.ContainsKey($au)) {
            $seenActU[$au] = $true
            $pooledActs.Add([PSCustomObject]@{ label = "$($a.label)"; url = $au; score = (Get-OfficialLinkScore $au "$($a.label)" $it.category) })
          }
          if ($pi) {
            if (-not $grp.advt -and $pi.advtNo) { $grp.advt = $pi.advtNo }
            foreach ($ea in $pi.extraActions) {
              if (-not $seenActU.ContainsKey($ea.url) -and (Test-OfficialUrl $ea.url)) {
                $seenActU[$ea.url] = $true
                $pooledActs.Add($ea)
              }
            }
          }
        }
      }
    }

    $sortedPooled = @($pooledActs | Sort-Object -Property score -Descending | Select-Object -First 10)
    $cleanPooled = @($sortedPooled | ForEach-Object { [PSCustomObject]@{ label = $_.label; url = $_.url } })
    if ($cleanPooled.Count -eq 0) { $droppedNonOfficial++; continue }

    $roles = Extract-RoleLinks $cleanPooled $it.category $it.title
    $primU = $roles.primaryUrl
    if (-not $primU -or -not (Test-OfficialUrl $primU)) { $droppedNonOfficial++; continue }

    $it.url = $primU
    $it | Add-Member -NotePropertyName applyUrl -NotePropertyValue $roles.applyUrl -Force
    $it | Add-Member -NotePropertyName admitCardUrl -NotePropertyValue $roles.admitCardUrl -Force
    $it | Add-Member -NotePropertyName examCityUrl -NotePropertyValue $roles.examCityUrl -Force
    $it | Add-Member -NotePropertyName answerKeyUrl -NotePropertyValue $roles.answerKeyUrl -Force
    $it | Add-Member -NotePropertyName objectionUrl -NotePropertyValue $roles.objectionUrl -Force
    $it | Add-Member -NotePropertyName resultUrl -NotePropertyValue $roles.resultUrl -Force
    $it | Add-Member -NotePropertyName loginUrl -NotePropertyValue $roles.loginUrl -Force
    $it | Add-Member -NotePropertyName paymentUrl -NotePropertyValue $roles.paymentUrl -Force
    $it | Add-Member -NotePropertyName notifUrl -NotePropertyValue $roles.notifUrl -Force
    $it | Add-Member -NotePropertyName officialUrl -NotePropertyValue $roles.officialUrl -Force
    $dom1 = Get-UrlHost $roles.officialUrl; $dom2 = Get-UrlHost $primU
    $it.officialDomain = if ($dom1) { $dom1 } else { $dom2 }
    $it | Add-Member -NotePropertyName advtNo -NotePropertyValue $grp.advt -Force
    $it | Add-Member -NotePropertyName verified -NotePropertyValue $true -Force
    $it.verifiedLevel = if ($dom2 -match $script:OfficialGovTldRe -or $dom1 -match $script:OfficialGovTldRe) { "govt" } else { "official" }
    $srcSet = @($grpItems | ForEach-Object { ($_.id -replace '-.*$', '') }) + @($grpItems | ForEach-Object { Get-UrlHost $_.url } | Where-Object { $_ }) | Select-Object -Unique
    $srcCnt = [Math]::Max(1, $srcSet.Count)
    $vNote = if ($it.verifiedLevel -eq "govt") {
      if ($srcCnt -ge 2) { "🏛️ Direct Govt Verified • Cross-Matched ($srcCnt Sites)" } else { "🏛️ Direct Govt Verified" }
    } else {
      if ($srcCnt -ge 2) { "🛡️ Cross-Matched ($srcCnt Sites)" } else { "🛡️ Verified Official Portal" }
    }
    $it | Add-Member -NotePropertyName sourceCount -NotePropertyValue $srcCnt -Force
    $it | Add-Member -NotePropertyName verificationNote -NotePropertyValue $vNote -Force
    if ((@($grpItems | Where-Object { $_.isBihar })).Count -gt 0 -or "$primU $($roles.officialUrl)" -match '(?i)\.bihar\.gov\.in|\.bih\.nic\.in|onlinebssc|biharboard|ofssbihar|sletregistration|deledregistration') {
      $it.isBihar = $true
    }
    $exactGrp = @($grpItems | Where-Object { $_.exactPub -and [long]$_.sortTs -gt 0 })
    if ($exactGrp.Count -gt 0) {
      $bestEx = $exactGrp | Sort-Object -Property @{ Expression = { [long]$_.sortTs }; Descending = $true } | Select-Object -First 1
      $it.sortTs = $bestEx.sortTs
      $it.pubDate = if ($bestEx.pubDate) { $bestEx.pubDate } else { [DateTimeOffset]::FromUnixTimeMilliseconds([long]$bestEx.sortTs).ToLocalTime().ToString("dd MMM yyyy, hh:mm tt") }
      $it | Add-Member -NotePropertyName exactPub -NotePropertyValue $true -Force
    } else {
      $maxTs = [long](($grpItems | ForEach-Object { [long]$_.sortTs } | Measure-Object -Maximum).Maximum)
      if ($maxTs -gt [long]$it.sortTs) { $it.sortTs = $maxTs }
      $it.pubDate = ""
      $it | Add-Member -NotePropertyName exactPub -NotePropertyValue $false -Force
    }
    if (-not $it.lastDate) {
      $wld = $grpItems | Where-Object { $_.lastDate } | Select-Object -First 1
      if ($wld) { $it.lastDate = $wld.lastDate; $it.daysLeft = $wld.daysLeft; $it.closingSoon = $wld.closingSoon }
    }
    if (($it.category -in @('admit_cards','results','answer_keys')) -and ("$($it.lastDate)" -match '\(Closed\)')) {
      $it.lastDate = ""
      $it.daysLeft = $null
      $it.closingSoon = $false
    }

    $maxDetailDt = $null
    $maxExamDt = $null
    $maxAdmitDt = $null
    $maxApplyLastDt = $null
    $hasResultOrKeyAlready = $false
    $isOpenCat = $it.category -in @('forms', 'offline_forms', 'admission', 'scholarships', 'schemes')
    if ($it.category -in @('admit_cards', 'results', 'answer_keys') -and $it.PSObject.Properties['startDate']) {
      $it.startDate = ""
    }
    $todayDate = (Get-Date).Date
    $nowMsCur = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    foreach ($dLn in $mergedDates) {
      if ($dLn -match '(?i)Post\s*Date|Update') {
        $cleanD = ($dLn -replace '(?i)Post\s*Date\s*/?\s*Update\s*:?', '').Trim()
        $tsDet = Get-PubTimestamp $cleanD
        if ($tsDet -gt 0 -and $tsDet -le ($nowMsCur + 3600000)) {
          $pubD = [DateTimeOffset]::FromUnixTimeMilliseconds([long]$tsDet).ToLocalTime().Date
          if ($null -eq $maxDetailDt -or $pubD -gt $maxDetailDt) { $maxDetailDt = $pubD }
          if (-not $it.exactPub -or $tsDet -gt [long]$it.sortTs) {
            $it.sortTs = $tsDet
            $it.pubDate = [DateTimeOffset]::FromUnixTimeMilliseconds([long]$tsDet).ToLocalTime().ToString("dd MMM yyyy, hh:mm tt")
            $it | Add-Member -NotePropertyName exactPub -NotePropertyValue $true -Force
          }
        }
      }
      $sdPat = if ($isOpenCat) { '(?i)Application\s*Begin|Start\s*Date|Apply\s*Start|Re-?Open|Opening\s*Date' } else { '(?i)Admit\s*Card\s*Available|Exam\s*City|Result\s*(?:Declared|Available)' }
      if ((-not $it.PSObject.Properties['startDate'] -or -not $it.startDate) -and $dLn -match $sdPat) {
        $sdV = ($dLn -replace '^[^:]{2,35}:\s*', '').Trim()
        if ($sdV.Length -ge 4 -and $sdV.Length -le 45 -and $sdV -match '\d') {
          $it | Add-Member -NotePropertyName startDate -NotePropertyValue $sdV -Force
        }
      }
      $dValTxt = ($dLn -replace '^[^:]{2,45}:\s*', '').Trim()
      $evDt = Parse-LastDate $dValTxt $false
      if ($evDt -and ($dLn -notmatch '(?i)Post\s*Date|Update') -and ($null -eq $maxDetailDt -or $evDt -gt $maxDetailDt)) { $maxDetailDt = $evDt }

      if ($evDt -and $dLn -match '(?i)Last\s*Date|Apply\s*Last' -and $dLn -notmatch '(?i)Fee|Correction|Age|Admit|Exam') {
        if ($null -eq $maxApplyLastDt -or $evDt -gt $maxApplyLastDt) { $maxApplyLastDt = $evDt }
      }

      if ($it.category -eq 'admit_cards') {
        if ($dLn -match '(?i)(?:Result|Score\s*Card|Answer\s*Key).*[:\s]+[0-9]{1,2}[/\-\.]' -and $evDt -and $evDt -lt $todayDate) {
          $hasResultOrKeyAlready = $true
        }
        if ($dLn -match '(?i)Exam\s*Date|Date\s*of\s*Exam|Mains?\s*Exam|Re-?Exam|Interview\s*Date|Walk-?in\s*Date|Exam\s*Start|PET\s*/?\s*PST(?:\s*Exam)?\s*(?:Date|Start)|Tier[-\s]*I+\s*Exam' -and $dLn -notmatch '(?i)Application|Apply|Result|Answer|Admit|City') {
          if ($evDt -and ($null -eq $maxExamDt -or $evDt -gt $maxExamDt)) { $maxExamDt = $evDt }
        } elseif ($dLn -match '(?i)Admit\s*Card|Exam\s*City|Call\s*Letter|Hall\s*Ticket') {
          if ($evDt -and ($null -eq $maxAdmitDt -or $evDt -gt $maxAdmitDt)) { $maxAdmitDt = $evDt }
        }
      }

      $isAkObj = ($it.category -eq 'answer_keys') -and ($dLn -match '(?i)Objection|Challenge|Last\s*Date') -and ($dLn -notmatch '(?i)Application|Apply')
      $isFormDl = $isOpenCat -and ($dLn -match '(?i)Last\s*Date|Apply\s*Last|Extended\s*(?:Last|Date)|Walk-?in\s*Date|(?:Dummy.*)?Download\s*Date') -and ($dLn -notmatch '(?i)Fee\s*Payment|Correction|Age\s*Calc')
      if ($isFormDl -or $isAkObj) {
        if ($evDt) {
          $dlD = [int][Math]::Floor(($evDt - $todayDate).TotalDays)
          $it.lastDate = $evDt.ToString("dd MMM yyyy") + $(if ($dlD -lt 0) { " (Closed)" } else { "" })
          $it.daysLeft = $dlD
          $it.closingSoon = ($dlD -ge 0 -and $dlD -le 5)
        }
      }
    }

    if ($it.category -eq 'admit_cards') {
      if ($maxExamDt) {
        $dlEx = [int][Math]::Floor(($maxExamDt - $todayDate).TotalDays)
        $it.lastDate = "Exam: " + $maxExamDt.ToString("dd MMM yyyy") + $(if ($dlEx -lt 0) { " (Closed)" } else { "" })
        $it.daysLeft = $dlEx
        $it.closingSoon = ($dlEx -ge 0 -and $dlEx -le 5)
      } elseif ($maxAdmitDt -and (-not $it.PSObject.Properties['startDate'] -or -not $it.startDate)) {
        $it | Add-Member -NotePropertyName startDate -NotePropertyValue ("Admit Card: " + $maxAdmitDt.ToString("dd MMM yyyy")) -Force
      }
    }

    $skipExpired = $false
    if ($isOpenCat) {
      if ($null -ne $it.daysLeft -and [int]$it.daysLeft -lt 0) { $skipExpired = $true }
      elseif ($it.category -in @('forms','offline_forms','admission') -and $null -eq $it.daysLeft -and $null -ne $maxDetailDt -and [int]($maxDetailDt - $todayDate).TotalDays -lt -28) { $skipExpired = $true }
    } elseif ($it.category -eq 'answer_keys') {
      if ($null -ne $it.daysLeft -and [int]$it.daysLeft -lt 0) { $skipExpired = $true }
      elseif ($null -eq $it.daysLeft -and $null -ne $maxDetailDt -and [int]($maxDetailDt - $todayDate).TotalDays -lt -10) { $skipExpired = $true }
    } elseif ($it.category -eq 'admit_cards') {
      if ($hasResultOrKeyAlready) { $skipExpired = $true }
      elseif ($maxExamDt -and [int]($maxExamDt - $todayDate).TotalDays -lt 0) { $skipExpired = $true }
      elseif (-not $maxExamDt -and $maxAdmitDt -and [int]($maxAdmitDt - $todayDate).TotalDays -lt -15) { $skipExpired = $true }
      elseif (-not $maxExamDt -and -not $maxAdmitDt -and $null -ne $maxDetailDt -and [int]($maxDetailDt - $todayDate).TotalDays -lt -15) { $skipExpired = $true }
      elseif (-not $maxExamDt -and $maxApplyLastDt -and [int]($todayDate - $maxApplyLastDt).TotalDays -gt 75 -and (-not $maxAdmitDt -or [int]($todayDate - $maxAdmitDt).TotalDays -gt 15)) { $skipExpired = $true }
    } elseif ($it.category -eq 'results' -and $null -ne $maxDetailDt -and [int]($maxDetailDt - $todayDate).TotalDays -lt -35) {
      $skipExpired = $true
    }
    if ($skipExpired) {
      $expiredHidden++
      continue
    }

    $refDt = if ($maxExamDt) { $maxExamDt } else { $maxDetailDt }
    if ($null -ne $refDt -and $refDt -lt $todayDate -and [int]($todayDate - $refDt).TotalDays -gt 2) {
      $realMs = [DateTimeOffset]::new($refDt.Year, $refDt.Month, $refDt.Day, 12, 0, 0, [TimeSpan]::FromHours(5.5)).ToUnixTimeMilliseconds()
      if ($realMs -lt [long]$it.sortTs) {
        $it.sortTs = $realMs
        $it.pubDate = $refDt.ToString("dd MMM yyyy")
      }
    }
    if ($it.PSObject.Properties['exactPub']) { $it.PSObject.Properties.Remove('exactPub') }

    if (($it.category -in @('scholarships','schemes')) -and (-not $it.PSObject.Properties['amount'] -or -not $it.amount)) {
      $amtSrc = "$($it.title) $mShort"
      if ($amtSrc -match '(?i)((?:Up\s*to\s*)?(?:₹|Rs\.?\s*)[\d,\.]+\s*(?:Lakh|Crore|K)?(?:\s*(?:Per\s*Year|Per\s*Month|/yr|/month|Subsidy|Scholarship|Anudan|Stipend|Aid))?)') {
        $it | Add-Member -NotePropertyName amount -NotePropertyValue $Matches[1].Trim() -Force
      }
    }
    $nowMs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    $it.isNew = (($nowMs - [long]$it.sortTs) -le (4 * 24 * 3600 * 1000)) -and -not ($null -ne $it.daysLeft -and [int]$it.daysLeft -lt 0)

    $qual = ""
    if ($mergedElig.Count -gt 0) { $qual = $mergedElig[0] }
    elseif ($mergedTables) {
      foreach ($tbl in $mergedTables) {
        $ec = -1
        for ($hi = 0; $hi -lt $tbl.headers.Count; $hi++) {
          if ($tbl.headers[$hi] -match '(?i)Eligibility|Qualification|Education|Degree') { $ec = $hi; break }
        }
        if ($ec -ge 0 -and $tbl.rows.Count -gt 0 -and $tbl.rows[0].Count -gt $ec) {
          $qual = "$($tbl.rows[0][$ec])"; if ($qual) { break }
        }
      }
    }
    if ($qual) {
      $qual = ($qual -replace '^[^:]{2,35}:\s*', '').Trim()
      if ($qual.Length -gt 70) { $qual = $qual.Substring(0, 67) + "..." }
      $it | Add-Member -NotePropertyName qualification -NotePropertyValue $qual -Force
    }

    $cleanRawDocs = New-Object System.Collections.Generic.List[string]
    foreach ($rd in ($mergedDocs | Select-Object -First 12)) {
      foreach ($nd in (Normalize-DocLine "$rd")) { Add-UniqueLine $cleanRawDocs $nd }
    }
    $mDocSplit = Split-DocsRequiredOptional @($cleanRawDocs) $it.title $it.category
    $cleanShort = Clean-ShortInfo $mShort $it.title $it.category $it.officialDomain $it.lastDate $mTotal $grp.advt
    $howSteps = Build-HowToApply $it.title $it.category $it.officialDomain $grp.advt ([bool]$roles.loginUrl) ([bool]$roles.paymentUrl)
    $detFinal = [PSCustomObject]@{
      ok                = $true
      url               = $primU
      officialUrl       = $roles.officialUrl
      applyUrl          = $primU
      answerKeyUrl      = $roles.answerKeyUrl
      objectionUrl      = $roles.objectionUrl
      loginUrl          = $roles.loginUrl
      paymentUrl        = $roles.paymentUrl
      examCityUrl       = $roles.examCityUrl
      notificationUrl   = $roles.notifUrl
      advtNo            = $grp.advt
      shortInfo         = $cleanShort
      howToApply        = $howSteps
      totalPost         = $mTotal
      dates             = @($mergedDates | Select-Object -First 10)
      fees              = @($mergedFees | Select-Object -First 10)
      ageLimit          = @($mergedAge | Select-Object -First 6)
      eligibility       = @($mergedElig | Select-Object -First 10)
      vacancyTables     = $mergedTables
      documents         = @($cleanRawDocs | Select-Object -First 8)
      documentsRequired = $mDocSplit.required
      documentsOptional = $mDocSplit.optional
      sourceCount       = $srcCnt
      verificationNote  = $vNote
      highlights        = @($mergedHigh | Select-Object -First 12)
      actions           = @($cleanPooled | Select-Object -First 8)
    }
    # Auto-route aggregator Bihar University updates into isolated Universities section
    $uMatch = Get-BiharUniversityName $it.title
    if ($uMatch) {
      $it.category = 'universities'
      $it.univ = $uMatch
      $it.source = $uMatch
      $it.isBihar = $true
      $um = Extract-UnivMeta $it.title ""
      $it.uPurpose = $um.purpose
      $it.uCourse = $um.course
      $it.uSem = $um.sem
      $it.uSession = $um.session
    }

    $detailsById[$it.id] = $detFinal
    $script:DetailsById[$it.id] = $detFinal
    $active.Add($it)
  }

  # Strict latest-first ordering across every source & category
  $sortedActive = @($active | Sort-Object -Property @{ Expression = { if ($null -ne $_.sortTs) { [long]$_.sortTs } else { [long]0 } }; Descending = $true })
  $usedSlugs = @{}
  foreach ($it in $sortedActive) {
    $sl = Get-PostSlug $it.title $it.id $usedSlugs
    $it | Add-Member -NotePropertyName slug -NotePropertyValue $sl -Force
    if ($detailsById.ContainsKey($it.id)) {
      $detailsById[$it.id] | Add-Member -NotePropertyName slug -NotePropertyValue $sl -Force
    }
  }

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
    schemaVer          = 10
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
  try {
    $cList = @(Read-JsonFile $CustomPath @())
    foreach ($ci in $cList) {
      $cSlug = Get-PostSlug $ci.title $ci.id $usedSlugs
      $ci | Add-Member -NotePropertyName slug -NotePropertyValue $cSlug -Force
    }
    Write-JsonFile $CustomPath $cList
    $pubCustom = Join-Path (Split-Path $PubFeedsPath) "custom_items.json"
    Write-JsonFile $pubCustom $cList
    $siteOrigin = "https://sargamcafe.pages.dev"
    $todayIso = (Get-Date).ToString("yyyy-MM-dd")
    $uNodes = New-Object System.Collections.Generic.List[string]
    $uNodes.Add("  <url><loc>$siteOrigin/</loc><lastmod>$todayIso</lastmod><changefreq>hourly</changefreq><priority>1.0</priority></url>")
    $uNodes.Add("  <url><loc>$siteOrigin/about-us</loc><lastmod>$todayIso</lastmod><changefreq>monthly</changefreq><priority>0.5</priority></url>")
    $uNodes.Add("  <url><loc>$siteOrigin/contact-us</loc><lastmod>$todayIso</lastmod><changefreq>monthly</changefreq><priority>0.5</priority></url>")
    $uNodes.Add("  <url><loc>$siteOrigin/privacy-policy</loc><lastmod>$todayIso</lastmod><changefreq>monthly</changefreq><priority>0.5</priority></url>")
    $uNodes.Add("  <url><loc>$siteOrigin/disclaimer</loc><lastmod>$todayIso</lastmod><changefreq>monthly</changefreq><priority>0.5</priority></url>")
    foreach ($ci in @($cList | Where-Object { -not $_.adminOnly })) {
      $lm = if ($ci.sortTs) { [DateTimeOffset]::FromUnixTimeMilliseconds([long]$ci.sortTs).ToLocalTime().ToString("yyyy-MM-dd") } else { $todayIso }
      $uNodes.Add("  <url><loc>$siteOrigin/post/$($ci.slug)</loc><lastmod>$lm</lastmod><changefreq>daily</changefreq><priority>0.8</priority></url>")
    }
    foreach ($it in $sortedActive) {
      $lm = if ($it.sortTs) { [DateTimeOffset]::FromUnixTimeMilliseconds([long]$it.sortTs).ToLocalTime().ToString("yyyy-MM-dd") } else { $todayIso }
      $uNodes.Add("  <url><loc>$siteOrigin/post/$($it.slug)</loc><lastmod>$lm</lastmod><changefreq>daily</changefreq><priority>0.8</priority></url>")
    }
    $smXml = "<?xml version=`"1.0`" encoding=`"UTF-8`"?>`n<urlset xmlns=`"http://www.sitemaps.org/schemas/sitemap/0.9`">`n" + ($uNodes -join "`n") + "`n</urlset>`n"
    [System.IO.File]::WriteAllText((Join-Path $PublicDir "sitemap.xml"), $smXml, [System.Text.UTF8Encoding]::new($false))
  } catch {}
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

function Escape-Html([string]$s) {
  if (-not $s) { return "" }
  return [System.Net.WebUtility]::HtmlEncode($s)
}

function Render-LocalPostHtml([object]$item, [object]$det, [object]$cfg, [object[]]$related) {
  $slug = if ($item.slug) { "$($item.slug)" } else { Get-PostSlug $item.title $item.id }
  $title = "$($item.title)"
  $cafeName = if ($cfg -and $cfg.cafeName) { "$($cfg.cafeName)" } else { "Sargam Digital Cafe" }
  $shortInfo = if ($det -and $det.shortInfo) { "$($det.shortInfo)" } elseif ($item.summary) { "$($item.summary)" } else { Clean-ShortInfo "" $title $item.category $item.officialDomain $item.lastDate $item.seats $item.advtNo }
  $metaDesc = if ($shortInfo.Length -gt 158) {
    $sub = $shortInfo.Substring(0, 158)
    $sp = $sub.LastIndexOf(' ')
    $(if ($sp -gt 90) { $sub.Substring(0, $sp) } else { $sub }).Trim(' ', ',', ';', ':') + "."
  } else { $shortInfo }
  $canonical = "https://sargamcafe.pages.dev/post/$slug"
  $catMap = @{
    forms = "Online Form"; offline_forms = "Offline Form"; admit_cards = "Admit Card"
    answer_keys = "Answer Key"; results = "Result"; admission = "Admission"
    universities = "University"; scholarships = "Scholarship"; schemes = "Govt Scheme"; govt_portals = "Govt Portal"
  }
  $catLbl = if ($catMap.ContainsKey("$($item.category)")) { $catMap["$($item.category)"] } else { "Latest Update" }
  $applyHref = if ($item.answerKeyUrl) { "$($item.answerKeyUrl)" } elseif ($item.applyUrl) { "$($item.applyUrl)" } elseif ($item.admitCardUrl) { "$($item.admitCardUrl)" } elseif ($item.resultUrl) { "$($item.resultUrl)" } else { "$($item.url)" }
  $officialHref = if ($det -and $det.officialUrl) { "$($det.officialUrl)" } elseif ($item.officialUrl) { "$($item.officialUrl)" } else { $applyHref }
  $notifHref = if ($det -and $det.notificationUrl) { "$($det.notificationUrl)" } elseif ($item.notifUrl) { "$($item.notifUrl)" } else { "" }
  $loginHref = if ($det -and $det.loginUrl) { "$($det.loginUrl)" } elseif ($item.loginUrl) { "$($item.loginUrl)" } else { "" }
  $payHref = if ($det -and $det.paymentUrl) { "$($det.paymentUrl)" } elseif ($item.paymentUrl) { "$($item.paymentUrl)" } else { "" }
  $cityHref = if ($det -and $det.examCityUrl) { "$($det.examCityUrl)" } elseif ($item.examCityUrl) { "$($item.examCityUrl)" } else { "" }
  $advt = if ($det -and $det.advtNo) { "$($det.advtNo)" } elseif ($item.advtNo) { "$($item.advtNo)" } else { "" }
  $dom = if ($item.officialDomain) { "$($item.officialDomain)" } else { Get-UrlHost $officialHref }

  $dates = if ($det -and $det.dates) { @($det.dates) } else { @(if ($item.startDate) { "Application Begin: $($item.startDate)" }; if ($item.lastDate) { "Last Date: $($item.lastDate)" }) | Where-Object { $_ } }
  $fees = if ($det -and $det.fees) { @($det.fees) } elseif ($item.fee) { @("$($item.fee)") } else { @() }
  $age = if ($det -and $det.ageLimit) { @($det.ageLimit) } else { @() }
  $elig = if ($det -and $det.eligibility) { @($det.eligibility) } elseif ($item.eligibility) { @("$($item.eligibility)") } else { @() }
  $howSteps = if ($det -and $det.howToApply -and $det.howToApply.Count -gt 0) { @($det.howToApply) } else { Build-HowToApply $title $item.category $dom $advt ([bool]$loginHref) ([bool]$payHref) }
  $reqDocs = if ($det -and $det.documentsRequired) { @($det.documentsRequired) } else { @("Passport Size Photo & Signature", "Aadhaar Card / Valid Photo ID Proof", "Required Academic Marksheets & Certificates") }
  $optDocs = if ($det -and $det.documentsOptional) { @($det.documentsOptional) } else { @() }
  $totalPost = if ($det -and $det.totalPost) { "$($det.totalPost)" } elseif ($item.seats) { "$($item.seats)" } else { "" }

  $logoInner = if ($cfg -and $cfg.logoFile) { "<img src=`"/logo/$($cfg.logoFile)`" alt=`"$($cafeName) Logo`" width=`"52`" height=`"52`" />" } else { "<span>SC</span>" }
  $ldJson = (@{
    "@context" = "https://schema.org"
    "@type" = if ($item.category -in @('forms','offline_forms')) { "JobPosting" } else { "Article" }
    title = $title
    headline = $title
    description = $metaDesc
    datePosted = if ($item.sortTs) { [DateTimeOffset]::FromUnixTimeMilliseconds([long]$item.sortTs).UtcDateTime.ToString("yyyy-MM-dd") } else { (Get-Date).ToString("yyyy-MM-dd") }
    url = $canonical
    publisher = @{ "@type" = "Organization"; name = $cafeName; url = "https://sargamcafe.pages.dev/" }
  } | ConvertTo-Json -Depth 6 -Compress)

  $datesHtml = if ($dates.Count) { "<div class=`"det-box`"><h4>Important Dates</h4><ul>" + (($dates | ForEach-Object { "<li>$(Escape-Html $_)</li>" }) -join "") + "</ul></div>" } else { "" }
  $feesHtml = if ($fees.Count) { "<div class=`"det-box`"><h4>Application Fee</h4><ul>" + (($fees | ForEach-Object { "<li>$(Escape-Html $_)</li>" }) -join "") + "</ul></div>" } else { "" }
  $ageHtml = if ($age.Count -or $totalPost) {
    $tLine = if ($totalPost) { "<li><b>Total Post / Vacancy:</b> $(Escape-Html $totalPost)</li>" } else { "" }
    "<div class=`"det-box`"><h4>Age Limit &amp; Total Post</h4><ul>$tLine" + (($age | ForEach-Object { "<li>$(Escape-Html $_)</li>" }) -join "") + "</ul></div>"
  } else { "" }
  $eligHtml = if ($elig.Count) { "<div class=`"det-box`"><h4>Eligibility / Qualification</h4><ul>" + (($elig | ForEach-Object { "<li>$(Escape-Html $_)</li>" }) -join "") + "</ul></div>" } else { "" }
  $howHtml = "<section class=`"det-box how-to-apply-box`"><h2>How to Apply / Download (Step-by-Step)</h2><ol class=`"how-steps-list`">" + (($howSteps | ForEach-Object { "<li>$(Escape-Html $_)</li>" }) -join "") + "</ol></section>"
  $reqDocsHtml = ($reqDocs | ForEach-Object { "<label class=`"doc-check-item`"><input type=`"checkbox`" value=`"$(Escape-Html $_)`" /><span>$(Escape-Html $_)</span></label>" }) -join ""
  $optDocsHtml = if ($optDocs.Count) {
    "<div class=`"doc-group-title opt`">Optional / Category-Wise Documents (Kyu Chahiye?)</div><div class=`"doc-checklist`">" + (($optDocs | ForEach-Object {
      $nm = if ($_ -is [string]) { $_ } else { "$($_.name)" }
      $rs = if ($_ -is [string] -or -not $_.reason) { "Only required if claiming reservation or special category benefit." } else { "$($_.reason)" }
      "<label class=`"doc-check-item optional`"><div class=`"doc-check-main`"><input type=`"checkbox`" value=`"$(Escape-Html $nm)`" /><span>$(Escape-Html $nm)</span></div><div class=`"doc-reason`"><b>Kyu chahiye:</b> $(Escape-Html $rs)</div></label>"
    }) -join "") + "</div>"
  } else { "" }
  $relHtml = if ($related.Count) {
    "<section class=`"det-box related-posts-box`"><h2>Related Verified Official Updates</h2><ul class=`"related-links-list`">" + (($related | ForEach-Object {
      $rs = if ($_.slug) { "$($_.slug)" } else { Get-PostSlug $_.title $_.id }
      "<li><a href=`"/post/$rs`">$(Escape-Html $_.title)</a></li>"
    }) -join "") + "</ul></section>"
  } else { "" }

  $waLines = @("*$title*", "", "Official Website: $officialHref", "Direct Link: $applyHref")
  if ($item.lastDate) { $waLines += "Last Date: $($item.lastDate)" }
  $waLines += @("", "*Required Documents:*") + ($reqDocs | Select-Object -First 5 | ForEach-Object { "- $_" })
  $waLines += @("", "Full Details: $canonical", "-- $cafeName")
  $waText = $waLines -join "`n"

  return @"
<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="UTF-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1.0" />
  <title>$(Escape-Html $title) — $(Escape-Html $cafeName)</title>
  <meta name="description" content="$(Escape-Html $metaDesc)" />
  <link rel="canonical" href="$(Escape-Html $canonical)" />
  <meta property="og:type" content="article" />
  <meta property="og:title" content="$(Escape-Html $title)" />
  <meta property="og:description" content="$(Escape-Html $metaDesc)" />
  <meta property="og:url" content="$(Escape-Html $canonical)" />
  <!-- Google AdSense Verification Script Slot: Paste your <script async src="https://pagead2.googlesyndication.com/pagead/js/adsbygoogle.js?client=ca-pub-XXXX" crossorigin="anonymous"></script> here -->
  <link rel="stylesheet" href="/styles.css" />
  <script type="application/ld+json">$ldJson</script>
</head>
<body>
  <header class="top-header">
    <div class="brand-wrap">
      <a href="/" class="logo-box" aria-label="Home">$logoInner</a>
      <div class="brand-text">
        <a href="/" class="brand-link"><span class="brand-name-span">$(Escape-Html $cafeName)</span></a>
        <p class="brand-sub">Official Sarkari Portal — Bihar &amp; All-India Updates</p>
      </div>
    </div>
    <div class="header-actions">
      <a class="btn btn-outline" href="/">← All Updates</a>
      <button class="btn" id="btnThemePost" title="Toggle Dark Mode">🌙 Theme</button>
    </div>
  </header>

  <main class="container post-page-wrap">
    <nav class="breadcrumb-nav" aria-label="Breadcrumb">
      <a href="/">Home</a> <span>/</span> <span>$(Escape-Html $catLbl)</span> <span>/</span> <span aria-current="page">$(Escape-Html ($title.Substring(0, [Math]::Min(65, $title.Length))))</span>
    </nav>

    <article class="post-article">
      <div class="post-meta-strip">
        <span class="cat-badge cat-$(Escape-Html $item.category)">$(Escape-Html $catLbl)</span>
        $(if ($advt) { "<span class=`"advt-badge`">Advt / Notice: $(Escape-Html $advt)</span>" } else { "" })
        $(if ($item.lastDate) { "<span class=`"cd-pill cd-last`">Last Date: <b>$(Escape-Html $item.lastDate)</b></span>" } else { "" })
        $(if ($dom) { "<span class=`"verified-bar`">Official Portal: <code>$(Escape-Html $dom)</code></span>" } else { "" })
      </div>

      <h1 class="post-h1">$(Escape-Html $title)</h1>
      $(
        $isPostExp = ($null -ne $item.daysLeft -and [int]$item.daysLeft -lt 0) -or ("$($item.lastDate)" -match '\(Closed\)')
        if ($isPostExp) {
          "<div style=`"background:rgba(220,38,38,.12);border:1.5px solid #dc2626;color:#991b1b;padding:10px 14px;border-radius:10px;margin:10px 0 14px;font-weight:700;font-size:13.5px`">⚠️ EXPIRED / DATE CLOSED ($($item.lastDate)) — Yeh update ya form deadline khatam ho chuki hai.</div>"
        } else { "" }
      )

      <div class="det-official-banner">
        <div>
          <div style="font-size:12.5px;font-weight:700;color:var(--green)">Verified Official Notification &amp; Direct Portal Links</div>
          <div style="font-size:12px;color:var(--text-muted)">Official Domain: <b>$(Escape-Html $(if ($dom) { $dom } else { 'Official Portal' }))</b>$(if ($item.pubDate) { " • Updated: $(Escape-Html $item.pubDate)" } else { "" })</div>
        </div>
        <div class="det-official-btns">
          <a class="btn btn-primary" href="$(Escape-Html $applyHref)" target="_blank" rel="noopener">Direct Official Link ↗</a>
          $(if ($cityHref -and $cityHref -ne $applyHref) { "<a class=`"btn btn-outline`" href=`"$(Escape-Html $cityHref)`" target=`"_blank`" rel=`"noopener`">Exam City ↗</a>" } else { "" })
          $(if ($loginHref -and $loginHref -ne $applyHref) { "<a class=`"btn btn-outline`" href=`"$(Escape-Html $loginHref)`" target=`"_blank`" rel=`"noopener`">Candidate Login ↗</a>" } else { "" })
          $(if ($payHref -and $payHref -ne $applyHref) { "<a class=`"btn btn-outline`" href=`"$(Escape-Html $payHref)`" target=`"_blank`" rel=`"noopener`">Fee Payment ↗</a>" } else { "" })
          $(if ($notifHref -and $notifHref -ne $officialHref) { "<a class=`"btn btn-outline`" href=`"$(Escape-Html $notifHref)`" target=`"_blank`" rel=`"noopener`">Official Notice PDF ↗</a>" } else { "" })
          $(if ($officialHref -and $officialHref -ne $applyHref) { "<a class=`"btn btn-success`" href=`"$(Escape-Html $officialHref)`" target=`"_blank`" rel=`"noopener`">Official Website ↗</a>" } else { "" })
          $(
            $exList = if ($det -and $det.PSObject.Properties['extraLinks'] -and $det.extraLinks) { @($det.extraLinks) } elseif ($item.PSObject.Properties['extraLinks'] -and $item.extraLinks) { @($item.extraLinks) } else { @() }
            ($exList | Where-Object { $_ -and $_.url } | ForEach-Object { "<a class=`"btn btn-outline`" href=`"$(Escape-Html $_.url)`" target=`"_blank`" rel=`"noopener`">$(Escape-Html $(if ($_.label) { $_.label } else { 'Open Link' })) ↗</a>" }) -join ""
          )
        </div>
      </div>

      <!-- AdSense In-Article Unit Slot 1: Insert <ins class="adsbygoogle"> block here after approval -->
      <div class="ad-slot-anchor" data-ad-slot="post-top" aria-hidden="true"></div>

      <section class="det-box">
        <h2>Short Information &amp; Overview</h2>
        <p class="det-short-para">$(Escape-Html $shortInfo)</p>
      </section>

      <div class="det-grid">$datesHtml$feesHtml$ageHtml$eligHtml</div>

      $howHtml

      <section class="det-box doc-check-wrap" id="detDocChecklistBox">
        <div class="doc-check-head">
          <h2>Interactive Documents Checklist (Click Ready Items)</h2>
          <span class="doc-ready-pill" id="docReadyCounter">0 / $($reqDocs.Count + $optDocs.Count) Ready</span>
        </div>
        <div class="doc-group-title req">Required / Compulsory Documents ($($reqDocs.Count))</div>
        <div class="doc-checklist">$reqDocsHtml</div>
        $optDocsHtml
      </section>

      <!-- AdSense In-Article Unit Slot 2 -->
      <div class="ad-slot-anchor" data-ad-slot="post-mid" aria-hidden="true"></div>

      $(
        $rawActs = if ($det -and $det.PSObject.Properties['actions'] -and $null -ne $det.actions) { @($det.actions) } elseif ($item.PSObject.Properties['actions'] -and $null -ne $item.actions) { @($item.actions) } else { @() }
        $validActs = @($rawActs | Where-Object { $_ -and $_.url })
        if ($validActs.Count -gt 0) {
          "<section class=`"det-box`"><h2>🔗 All Verified Official Portal Links</h2><div class=`"det-actions`">" + (($validActs | ForEach-Object { "<a class=`"btn btn-primary`" href=`"$(Escape-Html $_.url)`" target=`"_blank`" rel=`"noopener`">$(Escape-Html $(if ($_.label) { $_.label } else { 'Open Link' })) ↗</a>" }) -join "") + "</div></section>"
        } else { "" }
      )

      <section class="wa-share-box">
        <div class="wa-head">
          <h2>WhatsApp Group Post (Editable)</h2>
          <div style="display:flex;gap:6px;flex-wrap:wrap">
            <button type="button" class="btn btn-wa" id="btnPostWaCopy">Copy WhatsApp Message</button>
            <a class="btn btn-outline" id="btnPostWaOpen" href="https://wa.me/?text=$([System.Uri]::EscapeDataString($waText))" target="_blank" rel="noopener">Share on WhatsApp</a>
          </div>
        </div>
        <textarea class="wa-textarea" id="postWaTextarea" spellcheck="false">$(Escape-Html $waText)</textarea>
      </section>

      $relHtml
    </article>
  </main>

  <footer class="site-footer">
    <div class="footer-inner">
      <div class="footer-brand">
        <strong>$(Escape-Html $cafeName)</strong>
        <p>Independent Educational, Exam &amp; Government Scheme Information Portal. Always verify official notices on respective .gov.in websites.</p>
      </div>
      <nav class="footer-links" aria-label="Legal &amp; Information">
        <a href="/">Home</a>
        <a href="/about-us">About Us</a>
        <a href="/contact-us">Contact Us</a>
        <a href="/privacy-policy">Privacy Policy</a>
        <a href="/disclaimer">Disclaimer</a>
      </nav>
    </div>
  </footer>

  <script>
    (function(){
      if (localStorage.getItem('sdc_theme') === 'dark') document.body.classList.add('dark');
      var tBtn = document.getElementById('btnThemePost');
      if (tBtn) tBtn.addEventListener('click', function(){
        document.body.classList.toggle('dark');
        localStorage.setItem('sdc_theme', document.body.classList.contains('dark') ? 'dark' : 'light');
      });
      var key = $(ConvertTo-Json "$($item.id)");
      var saved = {};
      try { saved = JSON.parse(localStorage.getItem('sdc_doc_checks') || '{}'); } catch(e) {}
      var set = new Set(Array.isArray(saved[key]) ? saved[key] : []);
      var box = document.getElementById('detDocChecklistBox');
      var cnt = document.getElementById('docReadyCounter');
      if (box) {
        var cbs = Array.prototype.slice.call(box.querySelectorAll('input[type="checkbox"]'));
        function upd() {
          var ch = cbs.filter(function(x){ return x.checked; }).map(function(x){ return x.value; });
          saved[key] = ch;
          try { localStorage.setItem('sdc_doc_checks', JSON.stringify(saved)); } catch(e) {}
          if (cnt) cnt.textContent = ch.length + ' / ' + cbs.length + ' Ready' + (ch.length === cbs.length ? ' ✅' : '');
        }
        cbs.forEach(function(cb){
          if (set.has(cb.value)) { cb.checked = true; cb.closest('.doc-check-item').classList.add('checked'); }
          cb.addEventListener('change', function(){ cb.closest('.doc-check-item').classList.toggle('checked', cb.checked); upd(); });
        });
        upd();
      }
      var waBtn = document.getElementById('btnPostWaCopy');
      var waTa = document.getElementById('postWaTextarea');
      var waOpen = document.getElementById('btnPostWaOpen');
      if (waBtn && waTa) {
        waBtn.addEventListener('click', function(){
          if (navigator.clipboard) navigator.clipboard.writeText(waTa.value);
          waBtn.textContent = 'Copied ✅';
          setTimeout(function(){ waBtn.textContent = 'Copy WhatsApp Message'; }, 2000);
        });
        waTa.addEventListener('input', function(){
          if (waOpen) waOpen.href = 'https://wa.me/?text=' + encodeURIComponent(waTa.value);
        });
      }
    })();
  </script>
</body>
</html>
"@
}

function Read-ModerationState {
  $st = Read-JsonFile $ApprovalsPath $null
  if (-not $st) { $st = Read-JsonFile $PubApprovalsPath $null }
  if (-not $st) { return [PSCustomObject]@{ requireApproval = $false; posts = [PSCustomObject]@{} } }
  $posts = if ($st.posts) { $st.posts } else { [PSCustomObject]@{} }
  return [PSCustomObject]@{ requireApproval = $false; posts = $posts }
}

function Write-ModerationState($st) {
  Write-JsonFile $ApprovalsPath $st
  if (Test-Path (Split-Path $PubApprovalsPath)) { Write-JsonFile $PubApprovalsPath $st }
}

function Get-DefaultTagForCategory([string]$cat) {
  $list = New-Object System.Collections.Generic.List[string]
  switch ($cat) {
    "admit_cards"   { $list.Add("admit_card") }
    "answer_keys"   { $list.Add("answer_key") }
    "results"       { $list.Add("result") }
    "admission"     { $list.Add("admission") }
    "scholarships"  { $list.Add("scholarship") }
    "schemes"       { $list.Add("govt_scheme") }
    "offline_forms" { $list.Add("offline_form") }
    "forms"         { $list.Add("jobs") }
    "bihar_special" { $list.Add("bihar_special") }
  }
  return ,($list.ToArray())
}

function Apply-ModerationToItem($item, $modPosts, [bool]$isCustom = $false) {
  $modEntry = if ($modPosts -and $modPosts.PSObject.Properties["$($item.id)"]) { $modPosts."$($item.id)" } else { $null }
  $status = if ($modEntry -and $modEntry.status -eq 'rejected') { "rejected" } else { "approved" }
  $copyObj = [PSCustomObject]@{}
  foreach ($p in $item.PSObject.Properties) { $copyObj | Add-Member -NotePropertyName $p.Name -NotePropertyValue $p.Value -Force }

  if ($modEntry) {
    $clearUrls = @('officialUrl','applyUrl','loginUrl','paymentUrl','notifUrl','examCityUrl','answerKeyUrl','objectionUrl')
    foreach ($k in @('title','slug','category','advtNo','officialDomain','officialUrl','applyUrl','loginUrl','paymentUrl','notifUrl','examCityUrl','answerKeyUrl','objectionUrl','startDate','lastDate','fee','eligibility','ageLimit','summary','verificationNote','badge')) {
      if ($modEntry.PSObject.Properties[$k] -and $null -ne $modEntry.$k) {
        $sv = "$($modEntry.$k)".Trim()
        if ($sv -ne "" -or ($clearUrls -contains $k)) {
          $copyObj | Add-Member -NotePropertyName $k -NotePropertyValue $sv -Force
        }
      }
    }
    if ($modEntry.PSObject.Properties['extraLinks'] -and $null -ne $modEntry.extraLinks) {
      $exL = New-Object System.Collections.Generic.List[object]
      foreach ($lk in @($modEntry.extraLinks)) {
        if ($lk -and $lk.url -and "$($lk.url)".Trim()) {
          $exL.Add([PSCustomObject]@{ label = $(if ($lk.label) { "$($lk.label)".Trim() } else { "Official Link" }); url = "$($lk.url)".Trim() })
        }
      }
      $copyObj | Add-Member -NotePropertyName extraLinks -NotePropertyValue ($exL.ToArray()) -Force
    }
    if ($modEntry.PSObject.Properties['actions'] -and $null -ne $modEntry.actions) {
      $actL = New-Object System.Collections.Generic.List[object]
      foreach ($lk in @($modEntry.actions)) {
        if ($lk -and $lk.url -and "$($lk.url)".Trim()) {
          $actL.Add([PSCustomObject]@{ label = $(if ($lk.label) { "$($lk.label)".Trim() } else { "Official Link" }); url = "$($lk.url)".Trim() })
        }
      }
      $copyObj | Add-Member -NotePropertyName actions -NotePropertyValue ($actL.ToArray()) -Force
    }
    if ($modEntry.PSObject.Properties['totalPost'] -and "$($modEntry.totalPost)".Trim() -ne "") {
      $copyObj | Add-Member -NotePropertyName seats -NotePropertyValue "$($modEntry.totalPost)" -Force
    }
    if ($modEntry.PSObject.Properties['applyUrl'] -and $null -ne $modEntry.applyUrl) {
      $au = "$($modEntry.applyUrl)".Trim()
      if (-not $au) {
        if ($copyObj.PSObject.Properties['extraLinks'] -and @($copyObj.extraLinks).Count -gt 0) { $au = "$($copyObj.extraLinks[0].url)" }
        elseif ($copyObj.PSObject.Properties['actions'] -and @($copyObj.actions).Count -gt 0) { $au = "$($copyObj.actions[0].url)" }
        elseif ($copyObj.PSObject.Properties['officialUrl']) { $au = "$($copyObj.officialUrl)" }
      }
      $copyObj | Add-Member -NotePropertyName url -NotePropertyValue $au -Force
    }
    if ($modEntry.PSObject.Properties['isBihar'] -and $null -ne $modEntry.isBihar) {
      $copyObj | Add-Member -NotePropertyName isBihar -NotePropertyValue ([bool]$modEntry.isBihar) -Force
    }
    if ($modEntry.PSObject.Properties['pinned'] -and $null -ne $modEntry.pinned) {
      $copyObj | Add-Member -NotePropertyName pinned -NotePropertyValue ([bool]$modEntry.pinned) -Force
    }
  }
  $tagsRaw = if ($modEntry -and $null -ne $modEntry.tags) { $modEntry.tags } elseif ($item.PSObject.Properties['tags'] -and $null -ne $item.tags) { $item.tags } else { Get-DefaultTagForCategory "$($copyObj.category)" }
  $tagsList = New-Object System.Collections.Generic.List[string]
  foreach ($t in @($tagsRaw)) { if ($null -ne $t -and "$t".Trim() -ne "") { $tagsList.Add("$t".Trim()) } }
  $copyObj | Add-Member -NotePropertyName tags -NotePropertyValue ($tagsList.ToArray()) -Force
  $copyObj | Add-Member -NotePropertyName modStatus -NotePropertyValue $status -Force
  return $copyObj
}

function Overlay-ModerationDetails($det, $modEntry) {
  if (-not $modEntry) { return $det }
  $next = [PSCustomObject]@{}
  if ($det) { foreach ($p in $det.PSObject.Properties) { $next | Add-Member -NotePropertyName $p.Name -NotePropertyValue $p.Value -Force } }
  else { $next | Add-Member -NotePropertyName ok -NotePropertyValue $true -Force }
  foreach ($k in @('shortInfo','totalPost','advtNo')) {
    if ($modEntry.PSObject.Properties[$k] -and "$($modEntry.$k)".Trim() -ne "") {
      $next | Add-Member -NotePropertyName $k -NotePropertyValue "$($modEntry.$k)" -Force
    }
  }
  foreach ($uk in @('officialUrl','applyUrl','loginUrl','paymentUrl','examCityUrl','answerKeyUrl','objectionUrl')) {
    if ($modEntry.PSObject.Properties[$uk] -and $null -ne $modEntry.$uk) {
      $next | Add-Member -NotePropertyName $uk -NotePropertyValue "$($modEntry.$uk)".Trim() -Force
    }
  }
  if ($modEntry.PSObject.Properties['notifUrl'] -and $null -ne $modEntry.notifUrl) {
    $next | Add-Member -NotePropertyName notificationUrl -NotePropertyValue "$($modEntry.notifUrl)".Trim() -Force
  }
  if ($modEntry.PSObject.Properties['extraLinks'] -and $null -ne $modEntry.extraLinks) {
    $exL = New-Object System.Collections.Generic.List[object]
    foreach ($lk in @($modEntry.extraLinks)) {
      if ($lk -and $lk.url -and "$($lk.url)".Trim()) {
        $exL.Add([PSCustomObject]@{ label = $(if ($lk.label) { "$($lk.label)".Trim() } else { "Official Link" }); url = "$($lk.url)".Trim() })
      }
    }
    $next | Add-Member -NotePropertyName extraLinks -NotePropertyValue ($exL.ToArray()) -Force
  }
  if ($modEntry.PSObject.Properties['actions'] -and $null -ne $modEntry.actions) {
    $actL = New-Object System.Collections.Generic.List[object]
    foreach ($lk in @($modEntry.actions)) {
      if ($lk -and $lk.url -and "$($lk.url)".Trim()) {
        $actL.Add([PSCustomObject]@{ label = $(if ($lk.label) { "$($lk.label)".Trim() } else { "Official Link" }); url = "$($lk.url)".Trim() })
      }
    }
    $next | Add-Member -NotePropertyName actions -NotePropertyValue ($actL.ToArray()) -Force
  }
  if ($modEntry.PSObject.Properties['howToApply'] -and @($modEntry.howToApply).Count -gt 0) {
    $l = New-Object System.Collections.Generic.List[string]; foreach ($x in @($modEntry.howToApply)) { $l.Add("$x") }
    $next | Add-Member -NotePropertyName howToApply -NotePropertyValue ($l.ToArray()) -Force
  }
  if ($modEntry.PSObject.Properties['documentsRequired'] -and @($modEntry.documentsRequired).Count -gt 0) {
    $l = New-Object System.Collections.Generic.List[string]; foreach ($x in @($modEntry.documentsRequired)) { $l.Add("$x") }
    $next | Add-Member -NotePropertyName documentsRequired -NotePropertyValue ($l.ToArray()) -Force
  }
  if ($modEntry.PSObject.Properties['documentsOptional']) {
    $l = New-Object System.Collections.Generic.List[object]; foreach ($x in @($modEntry.documentsOptional)) { $l.Add($x) }
    $next | Add-Member -NotePropertyName documentsOptional -NotePropertyValue ($l.ToArray()) -Force
  }
  if ($modEntry.PSObject.Properties['fee'] -and "$($modEntry.fee)".Trim() -ne "") {
    $l = New-Object System.Collections.Generic.List[string]; $l.Add("$($modEntry.fee)")
    $next | Add-Member -NotePropertyName fees -NotePropertyValue ($l.ToArray()) -Force
  }
  if ($modEntry.PSObject.Properties['eligibility'] -and "$($modEntry.eligibility)".Trim() -ne "") {
    $l = New-Object System.Collections.Generic.List[string]; $l.Add("$($modEntry.eligibility)")
    $next | Add-Member -NotePropertyName eligibility -NotePropertyValue ($l.ToArray()) -Force
  }
  if ($modEntry.PSObject.Properties['ageLimit'] -and "$($modEntry.ageLimit)".Trim() -ne "") {
    $l = New-Object System.Collections.Generic.List[string]; $l.Add("$($modEntry.ageLimit)")
    $next | Add-Member -NotePropertyName ageLimit -NotePropertyValue ($l.ToArray()) -Force
  }
  if ($modEntry.startDate -or $modEntry.lastDate) {
    $cDates = New-Object System.Collections.Generic.List[string]
    if ($modEntry.startDate) { $cDates.Add("Start Date: $($modEntry.startDate)") }
    if ($modEntry.lastDate)  { $cDates.Add("Last Date: $($modEntry.lastDate)") }
    if ($next.PSObject.Properties['dates'] -and $next.dates) {
      foreach ($ed in $next.dates) { if ("$ed" -notmatch '(?i)Start\s*Date:|Last\s*Date:') { $cDates.Add("$ed") } }
    }
    $next | Add-Member -NotePropertyName dates -NotePropertyValue ($cDates.ToArray()) -Force
  }
  return $next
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
        $rawFeeds = $null
        if ($force) {
          $rawFeeds = Get-LiveFeeds $true
        } else {
          $cached = $null
          $ageMins = 9999
          if (Test-Path $CachePath) {
            $ageMins = ((Get-Date) - (Get-Item $CachePath).LastWriteTime).TotalMinutes
            $cached = Read-JsonFile $CachePath $null
          }
          if ($cached -and $cached.items -and $cached.items.Count -gt 0 -and $null -ne $cached.expiredHidden -and $cached.schemaVer -ge 10) {
            Sync-DetailsCacheFromDisk
            if ($ageMins -ge 55) {
              $started = Start-BackgroundScrape
              $cached | Add-Member -NotePropertyName syncing -NotePropertyValue ([bool]($started -or (Test-ScrapeRunning))) -Force
            }
            $rawFeeds = $cached
          } else {
            $rawFeeds = Get-LiveFeeds $true
          }
        }
        $mod = Read-ModerationState
        $sess = Get-AdminSession $req (Read-JsonFile $AdminPath $null)
        $incPend = ($sess -and $req.QueryString["includePending"] -eq "1")
        $mapped = @($rawFeeds.items | ForEach-Object { Apply-ModerationToItem $_ $mod.posts $false })
        $visList = New-Object System.Collections.Generic.List[object]
        foreach ($mItem in $mapped) {
          if ($incPend -or $mItem.modStatus -ne 'rejected') { $visList.Add($mItem) }
        }
        $outObj = [PSCustomObject]@{}
        foreach ($p in $rawFeeds.PSObject.Properties) { $outObj | Add-Member -NotePropertyName $p.Name -NotePropertyValue $p.Value -Force }
        $outObj | Add-Member -NotePropertyName requireApproval -NotePropertyValue $false -Force
        $outObj | Add-Member -NotePropertyName pendingCount -NotePropertyValue 0 -Force
        $outObj | Add-Member -NotePropertyName correctedCount -NotePropertyValue 0 -Force
        $outObj | Add-Member -NotePropertyName approvedScrapedCount -NotePropertyValue $visList.Count -Force
        $outObj | Add-Member -NotePropertyName items -NotePropertyValue ($visList.ToArray()) -Force
        $outObj | Add-Member -NotePropertyName count -NotePropertyValue $visList.Count -Force
        Send-Json $ctx $outObj
      }
      elseif ($path -eq "/api/details" -and $method -eq "GET") {
        $id = $req.QueryString["id"]
        $u = $req.QueryString["url"]
        $mod = Read-ModerationState
        $modEntry = if ($id -and $mod.posts.PSObject.Properties[$id]) { $mod.posts.$id } else { $null }
        if ($id) {
          Sync-DetailsCacheFromDisk
          if ($script:DetailsById.ContainsKey($id)) {
            Send-Json $ctx (Overlay-ModerationDetails $script:DetailsById[$id] $modEntry)
            continue
          }
        }
        if (-not $u) { Send-Json $ctx @{ ok = $false; error = "Missing url" } 400 }
        else { Send-Json $ctx (Overlay-ModerationDetails (Get-PostDetails $u) $modEntry) }
      }
      elseif ($path -eq "/api/moderation" -and $method -eq "GET") {
        $sess = Get-AdminSession $req (Read-JsonFile $AdminPath $null)
        if (-not $sess) { Send-Json $ctx @{ ok = $false; error = "Admin login required." } 401 } else {
          Sync-DetailsCacheFromDisk
          $mod = Read-ModerationState
          $fObj = Read-JsonFile $PubFeedsPath (Read-JsonFile $CachePath @{ items = @() })
          $cArr = @(Read-JsonFile $CustomPath @() | Where-Object { -not $_.adminOnly })
          $scraped = @($fObj.items | ForEach-Object { $x = Apply-ModerationToItem $_ $mod.posts $false; $x | Add-Member -NotePropertyName _isScraped -NotePropertyValue $true -Force; $x })
          $customs = @($cArr | ForEach-Object { $x = Apply-ModerationToItem $_ $mod.posts $true; $x | Add-Member -NotePropertyName _isCustom -NotePropertyValue $true -Force; $x })
          $all = @($scraped) + @($customs)
          $counts = @{
            pending   = (@($all | Where-Object { $_.modStatus -eq 'pending' })).Count
            corrected = (@($all | Where-Object { $_.modStatus -eq 'corrected' })).Count
            approved  = (@($all | Where-Object { $_.modStatus -eq 'approved' })).Count
            rejected  = (@($all | Where-Object { $_.modStatus -eq 'rejected' })).Count
            total     = $all.Count
          }
          $detMapOut = @{}
          foreach ($k in $script:DetailsById.Keys) { $detMapOut[$k] = $script:DetailsById[$k] }
          Send-Json $ctx @{ ok = $true; requireApproval = $mod.requireApproval; counts = $counts; items = $all; detailsMap = $detMapOut; overrides = $mod.posts }
        }
      }
      elseif ($path -eq "/api/moderation" -and $method -eq "POST") {
        $sess = Get-AdminSession $req (Read-JsonFile $AdminPath $null)
        if (-not $sess) { Send-Json $ctx @{ ok = $false; error = "Admin login required." } 401 } else {
          $body = (Read-Body $req) | ConvertFrom-Json
          $mod = Read-ModerationState
          if ($body.action -eq "setPolicy") {
            $mod.requireApproval = [bool]$body.requireApproval
            Write-ModerationState $mod
            Send-Json $ctx @{ ok = $true; requireApproval = $mod.requireApproval }
          } elseif ($body.action -eq "bulkStatus" -and $body.ids) {
            $stVal = if ($body.status -in @('approved','pending','corrected','rejected')) { "$($body.status)" } else { "approved" }
            $nowIso = (Get-Date).ToString("o")
            $cnt = 0
            foreach ($idVal in $body.ids) {
              if (-not $idVal) { continue }
              $idStr = "$idVal"
              $prev = if ($mod.posts.PSObject.Properties[$idStr]) { $mod.posts.$idStr } else { [PSCustomObject]@{} }
              $entry = [PSCustomObject]@{}
              foreach ($p in $prev.PSObject.Properties) { $entry | Add-Member -NotePropertyName $p.Name -NotePropertyValue $p.Value -Force }
              $entry | Add-Member -NotePropertyName status -NotePropertyValue $stVal -Force
              $entry | Add-Member -NotePropertyName updatedAt -NotePropertyValue $nowIso -Force
              if ($stVal -eq 'approved') { $entry | Add-Member -NotePropertyName approvedAt -NotePropertyValue $nowIso -Force }
              if ($stVal -eq 'corrected') { $entry | Add-Member -NotePropertyName correctedAt -NotePropertyValue $nowIso -Force }
              if ($body.tags -and @($body.tags).Count -gt 0) {
                $tList = New-Object System.Collections.Generic.List[string]
                foreach ($tv in @($body.tags)) { if ("$tv".Trim()) { $tList.Add("$tv".Trim()) } }
                $entry | Add-Member -NotePropertyName tags -NotePropertyValue ($tList.ToArray()) -Force
              }
              $mod.posts | Add-Member -NotePropertyName $idStr -NotePropertyValue $entry -Force
              $cnt++
            }
            Write-ModerationState $mod
            Send-Json $ctx @{ ok = $true; updated = $cnt }
          } elseif ($body.action -eq "savePost" -and $body.id -and $body.data) {
            $idStr = "$($body.id)"
            $d = $body.data
            $stVal = if ($d.status -in @('approved','pending','corrected','rejected')) { "$($d.status)" } else { "approved" }
            $nowIso = (Get-Date).ToString("o")
            $prev = if ($mod.posts.PSObject.Properties[$idStr]) { $mod.posts.$idStr } else { [PSCustomObject]@{} }
            $entry = [PSCustomObject]@{}
            foreach ($p in $prev.PSObject.Properties) { $entry | Add-Member -NotePropertyName $p.Name -NotePropertyValue $p.Value -Force }
            foreach ($p in $d.PSObject.Properties) { $entry | Add-Member -NotePropertyName $p.Name -NotePropertyValue $p.Value -Force }
            $entry | Add-Member -NotePropertyName status -NotePropertyValue $stVal -Force
            $tList = New-Object System.Collections.Generic.List[string]
            if ($d.tags) { foreach ($tv in @($d.tags)) { if ("$tv".Trim()) { $tList.Add("$tv".Trim()) } } }
            $entry | Add-Member -NotePropertyName tags -NotePropertyValue ($tList.ToArray()) -Force
            if ($d.slug) { $entry | Add-Member -NotePropertyName slug -NotePropertyValue (Get-PostSlug $d.slug $idStr) -Force }
            elseif ($d.title) { $entry | Add-Member -NotePropertyName slug -NotePropertyValue (Get-PostSlug $d.title $idStr) -Force }
            $entry | Add-Member -NotePropertyName updatedAt -NotePropertyValue $nowIso -Force
            if ($stVal -eq 'approved') { $entry | Add-Member -NotePropertyName approvedAt -NotePropertyValue $nowIso -Force }
            if ($stVal -eq 'corrected') { $entry | Add-Member -NotePropertyName correctedAt -NotePropertyValue $nowIso -Force }
            $mod.posts | Add-Member -NotePropertyName $idStr -NotePropertyValue $entry -Force
            Write-ModerationState $mod
            Send-Json $ctx @{ ok = $true; id = $idStr; entry = $entry }
          } else {
            Send-Json $ctx @{ ok = $false; error = "Invalid moderation action." } 400
          }
        }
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
      elseif ($path -eq "/api/analytics/ping" -and $method -eq "POST") {
        $body = @{}
        try { $rawB = Read-Body $req; if ($rawB) { $body = $rawB | ConvertFrom-Json } } catch {}
        $vid = if ($body.vid) { "$($body.vid)".Substring(0, [Math]::Min(40, "$($body.vid)".Length)) } else { "anon-" + [Guid]::NewGuid().ToString("N").Substring(0,8) }
        $dev = if ("$($body.dev)" -eq "mobile") { "mobile" } else { "desktop" }
        $nowDt = (Get-Date)
        $nowMs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
        $dayK = $nowDt.ToString("yyyy-MM-dd")
        $monK = $nowDt.ToString("yyyy-MM")
        $yrK  = $nowDt.ToString("yyyy")
        $st = Read-JsonFile $AnalyticsPath $null
        if (-not $st) {
          $st = [PSCustomObject]@{ daily = [PSCustomObject]@{}; monthly = [PSCustomObject]@{}; yearly = [PSCustomObject]@{}; devices = [PSCustomObject]@{ mobile = 0; desktop = 0 }; dayVids = [PSCustomObject]@{}; live = [PSCustomObject]@{} }
        }
        $liveNext = [PSCustomObject]@{}
        foreach ($p in $st.live.PSObject.Properties) {
          if (($nowMs - [long]$p.Value.ts) -le 120000 -and $p.Name -ne $vid) {
            $liveNext | Add-Member -NotePropertyName $p.Name -NotePropertyValue $p.Value -Force
          }
        }
        $liveNext | Add-Member -NotePropertyName $vid -NotePropertyValue ([PSCustomObject]@{ ts = $nowMs; dev = $dev }) -Force
        $st.live = $liveNext
        $vList = @()
        if ($st.dayVids.PSObject.Properties[$dayK]) { $vList = @($st.dayVids.$dayK) }
        if ($vList -notcontains $vid) {
          $vNext = @($vList) + @($vid)
          if ($vNext.Count -gt 5000) { $vNext = @($vNext | Select-Object -Last 5000) }
          $st.dayVids | Add-Member -NotePropertyName $dayK -NotePropertyValue $vNext -Force
          $dCnt = $(if ($st.daily.PSObject.Properties[$dayK]) { [int]$st.daily.$dayK } else { 0 }) + 1
          $mCnt = $(if ($st.monthly.PSObject.Properties[$monK]) { [int]$st.monthly.$monK } else { 0 }) + 1
          $yCnt = $(if ($st.yearly.PSObject.Properties[$yrK]) { [int]$st.yearly.$yrK } else { 0 }) + 1
          $devCnt = $(if ($st.devices.PSObject.Properties[$dev]) { [int]$st.devices.$dev } else { 0 }) + 1
          $st.daily | Add-Member -NotePropertyName $dayK -NotePropertyValue $dCnt -Force
          $st.monthly | Add-Member -NotePropertyName $monK -NotePropertyValue $mCnt -Force
          $st.yearly | Add-Member -NotePropertyName $yrK -NotePropertyValue $yCnt -Force
          $st.devices | Add-Member -NotePropertyName $dev -NotePropertyValue $devCnt -Force
        }
        $dvNext = [PSCustomObject]@{}
        $cutD = $nowDt.AddDays(-3).ToString("yyyy-MM-dd")
        foreach ($p in $st.dayVids.PSObject.Properties) { if ($p.Name -ge $cutD) { $dvNext | Add-Member -NotePropertyName $p.Name -NotePropertyValue $p.Value -Force } }
        $st.dayVids = $dvNext
        Write-JsonFile $AnalyticsPath $st
        Send-Json $ctx @{ ok = $true }
      }
      elseif ($path -eq "/api/analytics" -and $method -eq "GET") {
        $sess = Get-AdminSession $req (Read-JsonFile $AdminPath $null)
        if (-not $sess) { Send-Json $ctx @{ ok = $false; error = "Admin login required." } 401 } else {
          $nowDt = (Get-Date)
          $nowMs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
          $dayK = $nowDt.ToString("yyyy-MM-dd")
          $monK = $nowDt.ToString("yyyy-MM")
          $yrK  = $nowDt.ToString("yyyy")
          $st = Read-JsonFile $AnalyticsPath $null
          if (-not $st) { $st = [PSCustomObject]@{ daily = [PSCustomObject]@{}; monthly = [PSCustomObject]@{}; yearly = [PSCustomObject]@{}; devices = [PSCustomObject]@{ mobile = 0; desktop = 0 }; live = [PSCustomObject]@{} } }
          $liveCount = 0
          foreach ($p in $st.live.PSObject.Properties) { if (($nowMs - [long]$p.Value.ts) -le 120000) { $liveCount++ } }
          $dailySeries = New-Object System.Collections.Generic.List[object]
          $sum30 = 0; $activeDays = 0
          for ($d = 29; $d -ge 0; $d--) {
            $k = $nowDt.AddDays(-$d).ToString("yyyy-MM-dd")
            $lbl = $nowDt.AddDays(-$d).ToString("dd MMM")
            $val = if ($st.daily.PSObject.Properties[$k]) { [int]$st.daily.$k } else { 0 }
            $dailySeries.Add([PSCustomObject]@{ key = $k; label = $lbl; count = $val })
            $sum30 += $val
            if ($val -gt 0) { $activeDays++ }
          }
          $monthlySeries = New-Object System.Collections.Generic.List[object]
          for ($m = 11; $m -ge 0; $m--) {
            $dtM = $nowDt.AddMonths(-$m)
            $k = $dtM.ToString("yyyy-MM")
            $val = if ($st.monthly.PSObject.Properties[$k]) { [int]$st.monthly.$k } else { 0 }
            $monthlySeries.Add([PSCustomObject]@{ key = $k; label = $dtM.ToString("MMM yy"); count = $val })
          }
          $yearlySeries = @($st.yearly.PSObject.Properties | Sort-Object Name | ForEach-Object { [PSCustomObject]@{ key = $_.Name; label = $_.Name; count = [int]$_.Value } })
          $todayCnt = if ($st.daily.PSObject.Properties[$dayK]) { [int]$st.daily.$dayK } else { 0 }
          $monthCnt = if ($st.monthly.PSObject.Properties[$monK]) { [int]$st.monthly.$monK } else { 0 }
          $yearCnt  = if ($st.yearly.PSObject.Properties[$yrK]) { [int]$st.yearly.$yrK } else { 0 }
          $dailyAvg = if ($activeDays -gt 0) { [Math]::Round($sum30 / $activeDays, 1) } else { 0 }
          Send-Json $ctx @{
            ok = $true
            liveVisitors = $liveCount
            todayVisitors = $todayCnt
            dailyAvg = $dailyAvg
            monthlyVisitors = $monthCnt
            yearlyVisitors = $yearCnt
            activeDays = $activeDays
            devices = $st.devices
            last30Days = $dailySeries.ToArray()
            last12Months = $monthlySeries.ToArray()
            yearlySeries = @($yearlySeries)
          }
        }
      }
      elseif ($path -eq "/api/custom" -and $method -eq "GET") {
        $sess = Get-AdminSession $req (Read-JsonFile $AdminPath $null)
        $mod = Read-ModerationState
        $items = @(Read-JsonFile $CustomPath @() | ForEach-Object { Apply-ModerationToItem $_ $mod.posts $true })
        if (-not $sess) {
          $cfg = Read-JsonFile $ConfigPath @{}
          $hs = @('resume_tools', 'bg_remover', 'doc_scanner')
          if ($cfg -and $null -ne $cfg.hiddenSections) { $hs = @($cfg.hiddenSections) }
          $aiLocked = ($hs -contains 'resume_tools') -or ($hs -contains 'doc_scanner')
          $items = @($items | Where-Object {
            (-not [bool]$_.adminOnly) -and ($_.modStatus -eq 'approved') -and ($hs -notcontains $_.category) -and (-not ($hs -contains 'doc_scanner' -and $_.url -eq './doc-scanner.html')) -and (-not ($aiLocked -and "$($_.url)" -match '(?i)#ai-photo-maker|resume\.html|biodata\.html|photo-sheet\.html|doc-scanner\.html'))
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
            $newId = "cust-" + [Guid]::NewGuid().ToString("N").Substring(0, 8)
            $newItem = [PSCustomObject]@{
              id          = $newId
              slug        = (Get-PostSlug $title $newId)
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
      elseif ($path -eq "/sitemap.xml") {
        $mod = Read-ModerationState
        $siteOrigin = "https://sargamcafe.pages.dev"
        $todayIso = (Get-Date).ToString("yyyy-MM-dd")
        $uNodes = New-Object System.Collections.Generic.List[string]
        $uNodes.Add("  <url><loc>$siteOrigin/</loc><lastmod>$todayIso</lastmod><changefreq>hourly</changefreq><priority>1.0</priority></url>")
        $uNodes.Add("  <url><loc>$siteOrigin/about-us</loc><lastmod>$todayIso</lastmod><changefreq>monthly</changefreq><priority>0.5</priority></url>")
        $uNodes.Add("  <url><loc>$siteOrigin/contact-us</loc><lastmod>$todayIso</lastmod><changefreq>monthly</changefreq><priority>0.5</priority></url>")
        $uNodes.Add("  <url><loc>$siteOrigin/privacy-policy</loc><lastmod>$todayIso</lastmod><changefreq>monthly</changefreq><priority>0.5</priority></url>")
        $uNodes.Add("  <url><loc>$siteOrigin/disclaimer</loc><lastmod>$todayIso</lastmod><changefreq>monthly</changefreq><priority>0.5</priority></url>")
        $cList = @(Read-JsonFile $CustomPath @() | ForEach-Object { Apply-ModerationToItem $_ $mod.posts $true })
        foreach ($ci in @($cList | Where-Object { (-not $_.adminOnly) -and ((-not $mod.requireApproval) -or ($_.modStatus -eq 'approved')) -and $_.slug })) {
          $lm = if ($ci.sortTs) { [DateTimeOffset]::FromUnixTimeMilliseconds([long]$ci.sortTs).ToLocalTime().ToString("yyyy-MM-dd") } else { $todayIso }
          $uNodes.Add("  <url><loc>$siteOrigin/post/$($ci.slug)</loc><lastmod>$lm</lastmod><changefreq>daily</changefreq><priority>0.8</priority></url>")
        }
        $cacheObj = Read-JsonFile $CachePath $null
        if ($cacheObj -and $cacheObj.items) {
          $fList = @($cacheObj.items | ForEach-Object { Apply-ModerationToItem $_ $mod.posts $false })
          foreach ($it in @($fList | Where-Object { ((-not $mod.requireApproval) -or ($_.modStatus -eq 'approved')) -and $_.slug })) {
            $lm = if ($it.sortTs) { [DateTimeOffset]::FromUnixTimeMilliseconds([long]$it.sortTs).ToLocalTime().ToString("yyyy-MM-dd") } else { $todayIso }
            $uNodes.Add("  <url><loc>$siteOrigin/post/$($it.slug)</loc><lastmod>$lm</lastmod><changefreq>daily</changefreq><priority>0.8</priority></url>")
          }
        }
        $smXml = "<?xml version=`"1.0`" encoding=`"UTF-8`"?>`n<urlset xmlns=`"http://www.sitemaps.org/schemas/sitemap/0.9`">`n" + ($uNodes -join "`n") + "`n</urlset>`n"
        Send-Response $ctx 200 "application/xml; charset=utf-8" ([System.Text.Encoding]::UTF8.GetBytes($smXml)) "no-store"
      }
      elseif ($path -eq "/robots.txt") {
        $rbFile = Join-Path $PublicDir "robots.txt"
        if (Test-Path $rbFile) {
          $bytes = [System.IO.File]::ReadAllBytes($rbFile)
          Send-Response $ctx 200 "text/plain; charset=utf-8" $bytes "public, max-age=3600"
        } else {
          Send-Response $ctx 200 "text/plain; charset=utf-8" ([System.Text.Encoding]::UTF8.GetBytes("User-agent: *`nAllow: /`nDisallow: /admin`nDisallow: /api/`nSitemap: https://sargamcafe.pages.dev/sitemap.xml`n"))
        }
      }
      elseif ($path -in @('/admin', '/about-us', '/contact-us', '/privacy-policy', '/disclaimer')) {
        $pageName = $path.TrimStart('/') + ".html"
        $filePath = Join-Path $PublicDir $pageName
        if (Test-Path $filePath) {
          $bytes = [System.IO.File]::ReadAllBytes($filePath)
          Send-Response $ctx 200 "text/html; charset=utf-8" $bytes "no-store"
        } else {
          Send-Response $ctx 404 "text/plain" ([System.Text.Encoding]::UTF8.GetBytes("404 Page Not Found"))
        }
      }
      elseif ($path -match '^/post/([^/]+)/?$') {
        $reqSlug = $Matches[1].Trim().ToLowerInvariant()
        $mod = Read-ModerationState
        $feedsObj = Read-JsonFile $PubFeedsPath (Read-JsonFile $CachePath @{ items = @() })
        $custList = @(Read-JsonFile $CustomPath @() | Where-Object { -not $_.adminOnly } | ForEach-Object { Apply-ModerationToItem $_ $mod.posts $true })
        $scrapedList = @($feedsObj.items | ForEach-Object { Apply-ModerationToItem $_ $mod.posts $false })
        $allPosts = @($custList + $scrapedList | Where-Object { if ($mod.requireApproval) { $_.modStatus -eq 'approved' } else { $_.modStatus -ne 'rejected' } })
        $matched = $allPosts | Where-Object {
          $s1 = if ($_.slug) { "$($_.slug)".ToLowerInvariant() } else { Get-PostSlug $_.title $_.id }
          $s1 -eq $reqSlug -or "$($_.id)".ToLowerInvariant() -eq $reqSlug
        } | Select-Object -First 1
        if (-not $matched) {
          Send-Response $ctx 404 "text/html; charset=utf-8" ([System.Text.Encoding]::UTF8.GetBytes("<!DOCTYPE html><html><head><title>Post Not Found — Sargam Digital Cafe</title><link rel='stylesheet' href='/styles.css'/></head><body style='padding:40px;text-align:center'><h1>Post Not Found or Pending Approval</h1><p style='margin:12px 0'>This post is either pending admin verification or archived. Check the latest verified official updates on the homepage.</p><a class='btn btn-primary' href='/'>Go to Homepage</a></body></html>"))
        } else {
          Sync-DetailsCacheFromDisk
          $rawDet = if ($script:DetailsById.ContainsKey($matched.id)) { $script:DetailsById[$matched.id] } else { $null }
          $modEntry = if ($mod.posts.PSObject.Properties["$($matched.id)"]) { $mod.posts."$($matched.id)" } else { $null }
          $detObj = Overlay-ModerationDetails $rawDet $modEntry
          $cfgObj = Read-JsonFile $ConfigPath @{ cafeName = "Sargam Digital Cafe" }
          $relPosts = @($allPosts | Where-Object { $_.id -ne $matched.id -and $_.category -eq $matched.category } | Select-Object -First 5)
          $htmlOut = Render-LocalPostHtml $matched $detObj $cfgObj $relPosts
          Send-Response $ctx 200 "text/html; charset=utf-8" ([System.Text.Encoding]::UTF8.GetBytes($htmlOut)) "no-store"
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
