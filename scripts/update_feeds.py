#!/usr/bin/env python3
"""Sargam Digital Cafe — 1-Hour Feed & Details Scraper (Pure Python Stdlib).
Generates static public/data/{feeds.json, details_cache.json, custom_items.json, config.json}
for 24x7 serverless hosting on GitHub Pages / Cloudflare Pages / Netlify.
"""
from __future__ import annotations

import concurrent.futures
import datetime
import html as htmllib
import json
import os
import re
import shutil
import ssl
import subprocess
import urllib.request
import xml.etree.ElementTree as ET
import zlib
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
DATA_DIR = ROOT / "data"
PUB_DIR = ROOT / "public"
PUB_DATA_DIR = PUB_DIR / "data"
PUB_DATA_DIR.mkdir(parents=True, exist_ok=True)

HEADERS = {
    "User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36",
    "Accept": "text/html,application/xhtml+xml,application/json,application/xml;q=0.9,*/*;q=0.8",
    "Accept-Language": "en-IN,en-US;q=0.9,en;q=0.8",
    "Accept-Encoding": "gzip, deflate",
    "Upgrade-Insecure-Requests": "1",
}

SSL_CTX = ssl.create_default_context()
SSL_CTX.check_hostname = False
SSL_CTX.verify_mode = ssl.CERT_NONE

IST = datetime.timezone(datetime.timedelta(hours=5, minutes=30))
NOW_IST = datetime.datetime.now(IST)
TODAY = NOW_IST.date()


def fetch_text(url: str, timeout: int = 10) -> str | None:
    try:
        req = urllib.request.Request(url, headers=HEADERS)
        with urllib.request.urlopen(req, timeout=timeout, context=SSL_CTX) as resp:
            raw = resp.read()
            enc = (resp.headers.get("Content-Encoding") or "").lower()
            if enc == "gzip":
                raw = zlib.decompress(raw, 16 + zlib.MAX_WBITS)
            elif enc == "deflate":
                raw = zlib.decompress(raw, -zlib.MAX_WBITS)
            txt = raw.decode("utf-8", errors="replace")
            if txt and len(txt) > 100:
                return txt
    except Exception:
        pass
    # Fallback to curl (avoids Python urllib TLS/HTTP2 blocks on CloudFront/WAF)
    curl_bin = shutil.which("curl") or shutil.which("curl.exe")
    if curl_bin:
        try:
            proc = subprocess.run(
                [
                    curl_bin, "-fsSL", "--compressed", "--max-time", str(timeout),
                    "-A", HEADERS["User-Agent"],
                    "-H", f"Accept-Language: {HEADERS['Accept-Language']}",
                    url,
                ],
                capture_output=True,
                timeout=timeout + 3,
            )
            if proc.returncode == 0 and proc.stdout:
                return proc.stdout.decode("utf-8", errors="replace")
        except Exception:
            pass
    return None


def clean_text(s: str) -> str:
    if not s:
        return ""
    return re.sub(r"\s+", " ", htmllib.unescape(re.sub(r"<[^>]+>", " ", s))).strip()


def html_to_lines(frag: str) -> list[str]:
    if not frag:
        return []
    prep = re.sub(r"<(?:li|tr|p|br|h[1-6]|div)[^>]*>", "\n", frag, flags=re.I)
    prep = htmllib.unescape(re.sub(r"<[^>]+>", " ", prep))
    lines = []
    for ln in prep.splitlines():
        c = re.sub(r"^[\s\*•\-–—|]+", "", re.sub(r"[ \t]+", " ", ln)).strip()
        if len(c) >= 3:
            lines.append(c)
    return lines


def parse_last_date(text: str, strict_only: bool = False) -> datetime.date | None:
    if not text:
        return None
    patterns = [
        r"Last\s*Date[^0-9A-Za-z]{0,8}([0-9]{1,2}[/\-][0-9]{1,2}[/\-][0-9]{2,4})",
        r"Last\s*Date[^0-9A-Za-z]{0,8}([0-9]{1,2}[\s\-][A-Za-z]{3,9}[\s\-][0-9]{2,4})",
    ]
    if not strict_only:
        patterns += [
            r"\b([0-9]{1,2}/[0-9]{1,2}/20[0-9]{2})\b",
            r"\b([0-9]{1,2}-[0-9]{1,2}-20[0-9]{2})\b",
        ]
    fmts = ["%d/%m/%Y", "%d-%m-%Y", "%d/%m/%y", "%d-%m-%y", "%d-%b-%Y", "%d %b %Y", "%d-%b-%y", "%d %B %Y"]
    for pat in patterns:
        m = re.search(pat, text, re.I)
        if m:
            raw = m.group(1).strip()
            for fmt in fmts:
                try:
                    return datetime.datetime.strptime(raw, fmt).date()
                except ValueError:
                    pass
    return None


def classify_title(title: str, default_cat: str = "forms") -> str:
    t = title.lower()
    if re.search(r"apply\s*offline|\boffline\b.*form|\bwalk-?in\b|\boffline\b", t):
        return "offline_forms"
    if re.search(r"scholarship|protsahan|fellowship|\bnsp\b|\bpms\b|post[\s-]*matric|pre[\s-]*matric|medhasoft|nmms|student\s*credit\s*card", t):
        return "scholarships"
    if re.search(r"admit\s*card|hall\s*ticket|call\s*letter|exam\s*date|exam\s*city|city\s*slip|pet/pst|interview\s*letter|dummy\s*admit", t):
        return "admit_cards"
    if re.search(r"\bresult\b|merit\s*list|answer\s*key|cut\s*off|score\s*card|marksheet|allotment\s*result", t):
        return "results"
    if re.search(r"\badmission\b|counselling|jeecup|deled|d\.el\.ed|b\.ed|cuet|neet|jee\s*main|cmat|polytechnic|ofss|iticat|spot\s*admission", t):
        return "admission"
    if re.search(r"yojana|scheme|\bpension\b|\bration\s*card\b|ayushman|\bpm\s*kisan\b|\bpm\s*awas\b|vishwakarma|eshram|e-shram|fasal\s*sahayata", t):
        return "schemes"
    return default_cat


def extract_univ_meta(title: str, hint: str = "") -> dict[str, str]:
    t = f"{title} {hint}"
    purpose = "Official Notice"
    if re.search(r"admit\s*card|hall\s*ticket", t, re.I):
        purpose = "Admit Card"
    elif re.search(r"exam(?:ination)?\s*form|fill.*exam|exam.*fill", t, re.I):
        purpose = "Exam Form"
    elif re.search(r"exam(?:ination)?\s*program|routine|schedule|date\s*sheet|time\s*table", t, re.I):
        purpose = "Exam Program"
    elif re.search(r"registration|reg\.?\s*(?:form|slip|card)|newregistration", t, re.I):
        purpose = "Registration"
    elif re.search(r"\bresult\b|marksheet|transcript|correction\s*slip|merit\s*list", t, re.I):
        purpose = "Result / Marksheet"
    elif re.search(r"admi[s]{1,2}i[so]n|spot|counselling|entrance", t, re.I):
        purpose = "Admission"
    elif re.search(r"degree|migration|provisional", t, re.I):
        purpose = "Degree / Migration"
    elif re.search(r"payment|receipt|fee", t, re.I):
        purpose = "Fee / Receipt"
    elif re.search(r"exam", t, re.I):
        purpose = "Exam Notice"

    course = "UG & PG"
    if re.search(r"b\.?\s*ed|m\.?\s*ed", t, re.I):
        course = "B.Ed / M.Ed"
    elif re.search(r"bba\s*llb|\bllb\b|law", t, re.I):
        course = "LLB / Law"
    elif re.search(r"ph\.?\s*d", t, re.I):
        course = "Ph.D"
    elif re.search(r"physiotherapy", t, re.I):
        course = "Physiotherapy"
    elif re.search(r"\bb\.?\s*com\b|bachelor\s*of\s*commerce", t, re.I):
        course = "UG (B.Com)"
    elif re.search(r"\bb\.?\s*sc\b|bachelor\s*of\s*science", t, re.I):
        course = "UG (B.Sc)"
    elif re.search(r"\bb\.?\s*a\b|bachelor\s*of\s*arts", t, re.I):
        course = "UG (B.A)"
    elif re.search(r"\bug\s*(?:&|/|and)\s*pg\b", t, re.I):
        course = "UG & PG"
    elif re.search(r"\bp\.?\s*g\.?\b|post\s*grad|\bm\.?\s*a\b|\bm\.?\s*sc\b|\bm\.?\s*com\b", t, re.I):
        course = "PG (MA/MSc/MCom)"
    elif re.search(r"\bu\.?\s*g\.?\b|under\s*grad|cbcs|4[\s-]*year", t, re.I):
        course = "UG (BA/BSc/BCom)"
    elif re.search(r"vocational|bba|bca|blis", t, re.I):
        course = "Vocational (BBA/BCA)"

    sem = "All / Check Notice"
    m_sem = re.search(r"sem(?:ester)?[\s\-]*(III\s*&\s*V|I{1,3}|IV|VI|V|[1-6])", t, re.I)
    m_part = re.search(r"part[\s\-]*(I{1,3}|[1-3])", t, re.I)
    m_ord = re.search(r"\b([1-6])(?:st|nd|rd|th)\s*(?:sem|semester|year)\b", t, re.I)
    if m_sem:
        sem = "Sem-" + m_sem.group(1).upper().replace(" ", "")
    elif m_part:
        sem = "Part-" + m_part.group(1).upper()
    elif m_ord:
        sem = "Sem / Yr " + m_ord.group(1)
    elif re.search(r"\b1st\b", t, re.I):
        sem = "1st Year / Sem-1"

    session = "2026 Current"
    m_sess = re.search(r"(20[2-3][0-9][\s\-–]+(?:20)?[2-3][0-9])", t)
    m_yr = re.search(r"(202[4-7])", t)
    if m_sess:
        session = re.sub(r"\s+", "", m_sess.group(1))
    elif m_yr:
        session = "Year " + m_yr.group(1)

    return {"purpose": purpose, "course": course, "sem": sem, "session": session}


def stable_hash(s: str) -> str:
    return str(abs(zlib.crc32(s.encode("utf-8"))))


BLOCKED_PORTAL_HOSTS_RE = re.compile(
    r"(?:sarkariresult|sarkariexam|rojgarresult|riktiresult|resultbharat|fastjobsearchers|"
    r"biharhelp|biharjobportal|freejobalert|indgovtjobs|sarkarijobfind|sarkariyojana|"
    r"sarkariupdate|mysarkarinaukri|fresherslive|freshersnow|jobriya|naukriguru|"
    r"dshelpingforever|indiaexaminfo|jagranjosh|timesofindia|hindustantimes|"
    r"livehindustan|ndtv|aajtak|abplive|zeenews|news18|amarujala|bhaskar|"
    r"prabhatkhabar|patrika|careers360|shiksha|collegedunia|embibe|byjus|testbook|"
    r"adda247|oliveboard|facebook|fb\.com|twitter|x\.com|t\.me|telegram|"
    r"whatsapp|wa\.me|youtube|youtu\.be|instagram|linkedin|pinterest|threads\.(?:net|com)|"
    r"snapchat|reddit\.com|quora\.com|arattai|"
    r"play\.google|apps\.apple|itunes\.apple|news\.google|drive\.google|docs\.google|"
    r"linktr\.ee|bit\.ly|tinyurl\.com|goo\.gl|ow\.ly|cutt\.ly|t\.co|blogspot|"
    r"wordpress|medium\.com|w3\.org|schema\.org|fonts\.|googleapis|addtoany|"
    r"gravatar|cloudflare|jsdelivr|wikipedia\.org)",
    re.I,
)

OFFICIAL_GOV_TLD_RE = re.compile(r"\.(?:gov|nic|ac|edu|res|ernet|bank|mil)\.in$", re.I)
KNOWN_OFFICIAL_HOST_RE = re.compile(
    r"(?:ibps|sbi\.bank|sbi\.co\.in|rbi\.org|bhel|ongc|iocl|ntpc|sail|nhpc|gail|"
    r"licindia|digialm|cbrt|onlinebssc|apply-csbc|biharboard|bseb|ofssbihar|"
    r"rrbcdg|rrbapply|rrbonlinereg|rrc|icar|aiims|drdo|isro|ecourts|upanganwadi|"
    r"nbe|natboard|samarth\.edu|protean|utiitsl|uidai|nsdl|registernow|applypost|"
    r"sletregistration|bsebdeled|csbc|bpssc|bssc|upsc|ssc|nta)",
    re.I,
)
SUSPECT_BLOG_HOST_RE = re.compile(
    r"(?:sarkari|rojgar|rikti|result|jobalert|fastjob|biharhelp|helping|freshers|"
    r"naukri|jobportal|jobfind|career|news|times|blog|pdfdownload|coaching|academy|"
    r"update|vacancy|guide|info)",
    re.I,
)
BAD_ASSET_EXT_RE = re.compile(r"\.(?:png|jpe?g|webp|gif|svg|ico|css|js|mp4|mp3)(\?|$)", re.I)
GENERIC_LINK_TXT_RE = re.compile(
    r"^(?:home|about|contact|privacy|policy|disclaimer|terms|skip|menu|search|"
    r"login|register|previous|next|share|tweet|comment|read\s*more|click\s*here)?$",
    re.I,
)


def clean_official_url(url: str) -> str:
    if not url:
        return ""
    u = htmllib.unescape(url.strip()).split("#")[0]
    u = re.sub(r"([?&])(?:utm_[^=&]+|fbclid|gclid)=[^&]*", r"\1", u, flags=re.I)
    u = re.sub(r"[?&]+$", "", u).replace("?&", "?")
    return u


def extract_host(url: str) -> str:
    m = re.match(r"^https?://([^/:?#]+)", url or "", re.I)
    return m.group(1).lower() if m else ""


def is_official_url(url: str) -> bool:
    u = clean_official_url(url)
    if not re.match(r"^https?://", u, re.I):
        return False
    if BAD_ASSET_EXT_RE.search(u):
        return False
    if re.search(r"(?:@|\b)(?:sarkariresult|fastjobsearchers|biharhelp|freejobalert|indgovtjobs|rojgarresult|riktiresult)", u, re.I):
        return False
    host = extract_host(u)
    if not host or "." not in host:
        return False
    if BLOCKED_PORTAL_HOSTS_RE.search(host):
        return False
    if OFFICIAL_GOV_TLD_RE.search(host) or KNOWN_OFFICIAL_HOST_RE.search(host):
        return True
    if SUSPECT_BLOG_HOST_RE.search(host):
        return False
    return True


def score_official_link(url: str, label: str, cat: str = "forms") -> int:
    host = extract_host(url)
    score = 0
    if OFFICIAL_GOV_TLD_RE.search(host):
        score += 55
    elif KNOWN_OFFICIAL_HOST_RE.search(host):
        score += 40
    else:
        score += 10
    if re.search(r"\.pdf(\?|$)", url, re.I):
        score += 15
    combo = f"{label} {url}"
    if cat == "results":
        if re.search(r"result|score\s*card|merit\s*list|answer\s*key|cut\s*off", combo, re.I):
            score += 45
        elif re.search(r"notification|notice|pdf", combo, re.I):
            score += 20
        elif re.search(r"official\s*website", combo, re.I):
            score += 15
    elif cat == "admit_cards":
        if re.search(r"admit\s*card|exam\s*city|hall\s*ticket|call\s*letter|exam\s*(?:date|notice|schedule)|dummy", combo, re.I):
            score += 45
        elif re.search(r"notification|notice|pdf", combo, re.I):
            score += 22
        elif re.search(r"official\s*website", combo, re.I):
            score += 15
    else:
        if re.search(r"apply\s*online|registration|otr|applicant|form|login", combo, re.I):
            score += 45
        elif re.search(r"notification|advertisement|notice|prospectus|brochure", combo, re.I):
            score += 25
        elif re.search(r"official\s*website", combo, re.I):
            score += 15
    # Slight boost for deep/specific official URL vs bare root homepage
    path_part = re.sub(r"^https?://[^/]+", "", url).strip("/")
    if len(path_part) > 2:
        score += 8
    return score


def parse_pub_ts(pub_str: str, rank_idx: int = 0, undated_step_hours: float = 4.0) -> int:
    now_ms = int(NOW_IST.timestamp() * 1000)
    s = re.sub(r"\s+", " ", (pub_str or "").replace("Post Date / Update", "").replace("::", "").replace("|", " ")).strip()
    if re.match(r"^(?:Active\s*Portal|Portal|Recent)$", s, re.I):
        return 0
    if s:
        # ISO timestamp e.g. 2026-12-03T11:03:00
        m_iso = re.match(r"^(20\d{2}-\d{2}-\d{2})(?:T(\d{2}:\d{2}(?::\d{2})?))?", s)
        if m_iso:
            try:
                if m_iso.group(2):
                    t_part = m_iso.group(2) if len(m_iso.group(2)) == 8 else m_iso.group(2) + ":00"
                    dt = datetime.datetime.fromisoformat(f"{m_iso.group(1)}T{t_part}").replace(tzinfo=IST)
                else:
                    dt = datetime.datetime.strptime(m_iso.group(1), "%Y-%m-%d").replace(hour=18, tzinfo=IST) - datetime.timedelta(minutes=min(rank_idx, 60) * 5)
                return min(now_ms + 86400000, int(dt.timestamp() * 1000))
            except Exception:
                pass
        # Common Indian / RSS date-times
        s_clean = re.sub(r"^[A-Za-z]{3},\s*", "", s)
        for fmt in (
            "%d %B %Y %I:%M %p", "%d %b %Y %I:%M %p",
            "%d %B %Y, %I:%M %p", "%d %b %Y, %I:%M %p",
            "%d %b %Y %H:%M", "%d %b %Y", "%d %B %Y",
            "%d-%b-%y", "%d-%b-%Y", "%d-%m-%Y", "%d/%m/%Y", "%Y-%m-%d",
        ):
            try:
                dt = datetime.datetime.strptime(s_clean, fmt)
                if "%I" not in fmt and "%H" not in fmt:
                    dt = dt.replace(hour=18) - datetime.timedelta(minutes=min(rank_idx, 60) * 5)
                dt = dt.replace(tzinfo=IST)
                return min(now_ms + 86400000, int(dt.timestamp() * 1000))
            except Exception:
                pass
    return now_ms - int(max(1, rank_idx) * undated_step_hours * 3600 * 1000)


def make_feed_item(item_id, title, cat, url, source, last_date_str, pub_date, is_new, univ="", summary="", u_hint="", rank_idx: int = 0, undated_step_hours: float = 4.0):
    strict_mode = cat in ("admit_cards", "results", "universities")
    dt = parse_last_date(f"{title} {last_date_str}", strict_mode)
    days_left = None
    closing_soon = False
    is_expired = False
    final_date = "" if (strict_mode and not re.search(r"Last\s*Date", last_date_str, re.I)) else last_date_str

    if dt:
        days_left = (dt - TODAY).days
        final_date = dt.strftime("%d %b %Y")
        if days_left < 0:
            is_expired = True
        elif days_left <= 5:
            closing_soon = True

    sort_ts = parse_pub_ts(pub_date, rank_idx, undated_step_hours)
    now_ms = int(NOW_IST.timestamp() * 1000)
    computed_new = bool(is_new) and (sort_ts > 0) and ((now_ms - sort_ts) <= 3 * 86400 * 1000)
    is_bihar = bool(
        cat == "bihar_special"
        or re.search(r"FastJob\s*Bihar|BiharHelp|Bihar", str(source or ""), re.I)
        or re.search(r"\bbihar\b|\bbpsc\b|\bbssc\b|\bcsbc\b|\bbpssc\b|\bbtsc\b|\bbeltron\b|\bofss\b|\bbceceb\b|\bmedhasoft\b|\bpmsonline\b|\bbseb\b|\.bihar\.gov\.in|\.bih\.nic\.in", f"{title} {url}", re.I)
    )
    clean_source = univ if univ else "Official Portal"
    clean_summary = re.sub(r"\s+", " ", re.sub(r"\b(?:biharhelp\.in|biharhelp|freejobalert\.com|freejobalert|sarkariresult\.com|sarkariresult|fastjobsearchers|indgovtjobs)\b", "", re.sub(r"The\s+post\s+.*?appeared\s+first\s+on.*$", "", summary or "", flags=re.I), flags=re.I)).strip()
    um = extract_univ_meta(title, u_hint) if cat == "universities" else None
    return {
        "id": item_id,
        "title": title,
        "category": cat,
        "url": clean_official_url(url) or url,
        "source": clean_source,
        "isBihar": is_bihar,
        "univ": univ,
        "summary": clean_summary,
        "lastDate": final_date,
        "daysLeft": days_left,
        "closingSoon": closing_soon,
        "isExpired": is_expired,
        "pubDate": pub_date,
        "sortTs": sort_ts,
        "isNew": computed_new,
        "uPurpose": um["purpose"] if um else "",
        "uCourse": um["course"] if um else "",
        "uSem": um["sem"] if um else "",
        "uSession": um["session"] if um else "",
    }


def parse_sarkari_page(url: str, default_cat: str, limit: int = 45) -> list[dict]:
    html = fetch_text(url)
    items = []
    if not html:
        return items
    skip_re = re.compile(r"terms-and-conditions|privacy-policy|contact-us|contactus|about-us|disclaimer|sitemap|/latestjob/?$|/admitcard/?$|/result/?$|/admission/?$|/syllabus/?$|/answerkey/?$|/important/?$|/up-scholarship/?$|android-app|youtube|twitter|facebook|instagram|telegram", re.I)
    matches = re.findall(r'<li[^>]*>\s*<a[^>]+href="(https?://(?:www\.)?sarkariresult\.com/[^"]+)"[^>]*>(.*?)</a>([^<]*)', html, re.I | re.S)
    if not matches:
        matches = re.findall(r'<a[^>]+href="(https?://(?:www\.)?sarkariresult\.com/20\d{2}/[^"]+)"[^>]*>(.*?)</a>([^<]*)', html, re.I | re.S)
    seen = set()
    for link, raw_t, extra_raw in matches:
        link = link.strip()
        if skip_re.search(link) or link in seen:
            continue
        raw_title = clean_text(raw_t)
        if len(raw_title) < 10:
            continue
        seen.add(link)
        extra = clean_text(extra_raw)
        cat = classify_title(raw_title, default_cat)
        idx = len(items)
        items.append(make_feed_item("sr-" + stable_hash(link), raw_title, cat, link, "SarkariResult", extra, "" if idx >= 6 else TODAY.strftime("%d %b %Y"), idx < 6, rank_idx=idx, undated_step_hours=4.0))
        if len(items) >= limit:
            break
    return items


def parse_fastjobsearchers(limit: int = 34) -> list[dict]:
    items = []
    seen = set()
    skip_re = re.compile(r"/(?:current-job|admit-card|results|syllabuses|admissions|contact-us|privacy-policy|disclaimer|syllabus|ap|assam|bihar|cg|delhi|jharkhand|haryana|hp|mp|odisha|rajasthan|tn|telangana|uk|up|wb)/?$", re.I)
    for url, tag in [("https://www.fastjobsearchers.com/bihar", "FastJob Bihar"), ("https://www.fastjobsearchers.com/", "FastJob")]:
        html = fetch_text(url)
        if not html:
            continue
        matches = re.findall(r'<li[^>]*>\s*<a[^>]+href="(https://www\.fastjobsearchers\.com/[^"]+)"[^>]*>(.*?)</a>([^<]*)', html, re.I | re.S)
        for link, raw_t, extra_raw in matches:
            link = link.strip()
            if skip_re.search(link) or link in seen:
                continue
            if not re.search(r"/(?:job|br|admitcard|admission|result|ssc|rrb|upsc)/", link) and not re.search(r"scholarship|vidhan|deled|chsl", link):
                continue
            raw_title = clean_text(raw_t)
            if len(raw_title) < 10 or re.search(r"syllabus|question\s*paper", raw_title, re.I):
                continue
            if re.search(r"\b202[0-4]\b", raw_title) and not re.search(r"\b202[5-7]\b", raw_title):
                continue
            seen.add(link)
            cat = classify_title(raw_title, "forms")
            idx = len(items)
            items.append(make_feed_item("fjs-" + stable_hash(link), raw_title, cat, link, tag, clean_text(extra_raw), "" if idx >= 6 else TODAY.strftime("%d %b %Y"), idx < 6, rank_idx=idx, undated_step_hours=4.0))
            if len(items) >= limit:
                return items
    return items


def parse_biharhelp(limit: int = 16) -> list[dict]:
    raw = fetch_text(f"https://biharhelp.in/wp-json/wp/v2/posts?per_page={limit}&_fields=id,date,link,title,excerpt")
    items = []
    if not raw:
        return items
    try:
        posts = json.loads(raw)
        for p in posts:
            title = clean_text(p.get("title", {}).get("rendered", ""))
            link = (p.get("link") or "").strip()
            if not title or not link or re.search(r"demanding\s*skills|best\s*laptop|smartphone|recharge\s*plan|share\s*price", title, re.I):
                continue
            desc = clean_text(p.get("excerpt", {}).get("rendered", ""))
            if len(desc) > 190:
                desc = desc[:187] + "..."
            pub = ""
            raw_iso = p.get("date") or ""
            try:
                pub = datetime.datetime.fromisoformat(raw_iso[:19]).strftime("%d %b %Y, %I:%M %p")
            except Exception:
                pass
            it_obj = make_feed_item(f"bh-{p.get('id')}", title, classify_title(title, "forms"), link, "BiharHelp", "", pub, len(items) < 6, "", desc)
            if raw_iso:
                it_obj["sortTs"] = parse_pub_ts(raw_iso)
            items.append(it_obj)
    except Exception:
        pass
    return items


def parse_freejobalert(limit: int = 20) -> list[dict]:
    xml_str = fetch_text("https://www.freejobalert.com/feed/")
    items = []
    if not xml_str:
        return items
    try:
        root = ET.fromstring(xml_str)
        for idx, it in enumerate(root.findall("./channel/item")):
            title = clean_text(it.findtext("title", ""))
            link = (it.findtext("link", "") or "").strip()
            if not title or not link:
                continue
            desc = clean_text(it.findtext("description", ""))
            ld_m = re.search(r"(Last\s*Date\s*:?\s*[0-9]{1,2}[/\-\s][0-9A-Za-z]{2,9}[/\-\s]20[0-9]{2})", desc, re.I)
            raw_pub = clean_text(it.findtext("pubDate", ""))
            pub = raw_pub[:16]
            ts_fja = 0
            try:
                dt_fja = datetime.datetime.strptime(re.sub(r"\s+\+\d{4}$", "", raw_pub.replace(" GMT", "")), "%a, %d %b %Y %H:%M:%S")
                dt_ist = (dt_fja + datetime.timedelta(hours=5, minutes=30)).replace(tzinfo=IST)
                pub = dt_ist.strftime("%d %b %Y, %I:%M %p")
                ts_fja = int(dt_ist.timestamp() * 1000)
            except Exception:
                pass
            obj = make_feed_item("fja-" + stable_hash(link), title, classify_title(title, "forms"), link, "FreeJobAlert", ld_m.group(1) if ld_m else "", pub, idx < 5, "", desc)
            if ts_fja:
                obj["sortTs"] = ts_fja
            items.append(obj)
            if len(items) >= limit:
                break
    except Exception:
        pass
    return items


def parse_indgovtjobs(limit: int = 12) -> list[dict]:
    raw = fetch_text(f"https://www.indgovtjobs.in/feeds/posts/default?alt=json&max-results={limit}")
    items = []
    if not raw:
        return items
    try:
        j = json.loads(raw)
        for entry in j.get("feed", {}).get("entry", []):
            title = (entry.get("title", {}).get("$t") or "").strip()
            alt = next((lk["href"] for lk in entry.get("link", []) if lk.get("rel") == "alternate"), "")
            if not title or not alt:
                continue
            raw_pub = entry.get("published", {}).get("$t") or ""
            pub = raw_pub[:10]
            try:
                pub = datetime.datetime.fromisoformat(raw_pub[:19]).strftime("%d %b %Y, %I:%M %p")
            except Exception:
                pass
            obj = make_feed_item("igj-" + stable_hash(alt), title, classify_title(title, "forms"), alt, "IndGovtJobs", "", pub, len(items) < 3)
            if raw_pub:
                obj["sortTs"] = parse_pub_ts(raw_pub)
            items.append(obj)
    except Exception:
        pass
    return items


def parse_bihar_universities() -> list[dict]:
    items = []

    # 1. Magadh University (NodeAPI + Sportal)
    for ep_url, tag in [
        ("https://magadhuniversity.ac.in/nodeapi/notice?type=Notice", "Notice"),
        ("https://magadhuniversity.ac.in/nodeapi/notice?type=Ug", "UG"),
        ("https://magadhuniversity.ac.in/nodeapi/notice?type=Pg", "PG"),
    ]:
        raw = fetch_text(ep_url)
        if raw:
            try:
                arr = json.loads(raw)
                if not isinstance(arr, list):
                    arr = [arr]
                for idx_mu, n in enumerate(arr[:5]):
                    link = n.get("pdf") or (n.get("url") if str(n.get("url", "")).startswith("http") else "https://magadhuniversity.ac.in/")
                    clean_t = clean_text(str(n.get("title", "")))
                    title = f"Magadh Univ ({tag}): {clean_t}"
                    dt_str = str(n.get("date") or "")
                    summary = f"Magadh University Bodh Gaya ({tag}) official PDF/Notice ({dt_str})."
                    items.append(make_feed_item(f"mu-{n.get('id')}-{tag}", title, "universities", link, "Magadh University", "", dt_str, n.get("status") == "new", "Magadh University", summary, tag, idx_mu, 6.0))
            except Exception:
                pass

    mu_sp = fetch_text("https://sportal.magadhuniversity.ac.in/")
    if mu_sp:
        seen_mu = set()
        for href, raw_t in re.findall(r'<a[^>]+href="([^"]+\.php)"[^>]*>([\s\S]*?)</a>', mu_sp, re.I):
            txt = clean_text(raw_t)
            if len(txt) < 6 or re.search(r"home|login|about|contact|faq", txt, re.I):
                continue
            if not href.startswith("http"):
                href = "https://sportal.magadhuniversity.ac.in/" + href.lstrip("/")
            if href in seen_mu:
                continue
            seen_mu.add(href)
            items.append(make_feed_item("musp-" + stable_hash(href), f"Magadh Univ Service: {txt}", "universities", href, "Magadh University", "", "Active Portal", False, "Magadh University", "Magadh University student certificate / registration / marksheet portal.", "UG & PG"))
            if len(seen_mu) >= 7:
                break

    # 2. Patliputra University (ppup.ac.in/notice-board + ppuponline.in)
    ppu_b = fetch_text("https://ppup.ac.in/notice-board")
    if ppu_b:
        seen_pb = set()
        for href, raw_t, dt in re.findall(r'<li[^>]*>[\s\S]*?<a[^>]+href="([^"]*details/\d+[^"]*)"[^>]*>?([\s\S]*?)</a>[\s\S]{0,160}?Updated\s*On\s*:\s*([0-9\-/]+)', ppu_b, re.I):
            txt = clean_text(raw_t)
            if len(txt) < 10 or href in seen_pb:
                continue
            if not href.startswith("http"):
                href = "https://ppup.ac.in/" + href.lstrip("/")
            seen_pb.add(href)
            items.append(make_feed_item("ppub-" + stable_hash(href), f"PPU Notice: {txt}", "universities", href, "Patliputra University", "", dt.strip(), len(seen_pb) <= 5, "Patliputra University", f"Patliputra University Patna official notice ({dt.strip()}).", "", len(seen_pb), 6.0))
            if len(seen_pb) >= 10:
                break

    ppu_o = fetch_text("https://ppuponline.in/")
    if ppu_o:
        seen_ppu = set()
        for href, raw_t in re.findall(r'<a[^>]+href="([^"]*(?:Examination|Admit|Result|examination|admit|result)[^"]*)"[^>]*>([\s\S]*?)</a>', ppu_o, re.I):
            txt = clean_text(raw_t)
            if len(txt) < 8 or href.startswith("#"):
                continue
            if not href.startswith("http"):
                href = "https://ppuponline.in/" + href.lstrip("/")
            if href in seen_ppu:
                continue
            seen_ppu.add(href)
            items.append(make_feed_item("ppu-" + stable_hash(href), f"PPU Link: {txt}", "universities", href, "Patliputra University", "", "Active Portal", len(seen_ppu) <= 3, "Patliputra University", "Patliputra University (PPU) Patna student exam / admit card / result link."))
            if len(seen_ppu) >= 6:
                break

    # 3. Patna University (pup.ac.in)
    for pu_url in ("https://pup.ac.in/ImpNotificationPortal.aspx", "https://pup.ac.in/"):
        pu_h = fetch_text(pu_url, timeout=14)
        if pu_h:
            seen_pu = set()
            for href, raw_t in re.findall(r'<a[^>]+href="([^"]*(?:UploadFile|ImpNotification|\.pdf)[^"]*)"[^>]*>([\s\S]*?)</a>', pu_h, re.I):
                txt = clean_text(raw_t)
                if len(txt) < 8 or re.search(r"Vision Document|Message from Hon|NIRF", txt, re.I):
                    continue
                if not href.startswith("http"):
                    href = "https://pup.ac.in/" + href.lstrip("/")
                if href in seen_pu:
                    continue
                seen_pu.add(href)
                items.append(make_feed_item("pup-" + stable_hash(href), f"Patna Univ: {txt}", "universities", href, "Patna University", "", "", len(seen_pu) <= 2, "Patna University", "Patna University (PU) official circular / notification PDF.", "", len(seen_pu), 48.0))
                if len(seen_pu) >= 6:
                    break
            if seen_pu:
                break

    return items


SPAM_LINKS_RE = re.compile(r"play\.google\.com|itunes\.apple\.com|t\.me/|whatsapp\.com|youtube\.com|youtu\.be|facebook\.com|instagram\.com|twitter\.com|sarkariresultportal\.com|^https?://(?:www\.)?sarkariresult\.com/?$|^https?://(?:www\.)?fastjobsearchers\.com/?$", re.I)
NOISE_LINE_RE = re.compile(r"^Sarkari\s*Result|^WWW\.|Android\s*App|Apple\s*IOS|Telegram|WhatsApp|Interested\s*Candidates|Pay\s*the\s*Exam\s*Fee\s*Through|adsbygoogle|window\.adsbygoogle|^Read\s*the\s*Notification|^Check\s*Your\s*Details", re.I)


def add_unique(lst: list[str], line: str) -> None:
    t = re.sub(r"\s+", " ", line).strip()
    t = re.sub(r"\s*(?:More\s+(?:Eligibility|Details)\s+)*Read\s+the\s+(?:Full\s+)?Notification\.?$", "", t, flags=re.I).strip()
    if len(t) < 3 or NOISE_LINE_RE.search(t):
        return
    if t not in lst:
        lst.append(t)


def get_post_details(target_url: str, item_cat: str = "forms") -> dict | None:
    if re.search(r"\.(pdf|jpg|jpeg|png)(\?|$)", target_url, re.I):
        return None
    html = fetch_text(target_url, timeout=9)
    if not html:
        return None

    dates, fees, age_limit, eligibility, documents, highlights = [], [], [], [], [], []
    actions, vacancy_tables = [], []
    short_info = ""
    total_post = ""
    apply_url = ""
    notif_url = ""
    seen_act = set()

    # Strip header/nav/footer/sidebar blocks before general anchor scanning
    body_html = re.sub(r"<(?:header|nav|footer|aside|script|style)[^>]*>[\s\S]*?</(?:header|nav|footer|aside|script|style)>", " ", html, flags=re.I)

    # Iterate individual <tr> blocks cleanly (avoids nested <table> regex cutoff)
    row_chunks = re.findall(r"<tr[^>]*>((?:(?!<tr\b)[\s\S])*?)</tr>", html, re.I)
    active_tbl = None
    for row_html in row_chunks:
        cells = re.findall(r"<t[dh][^>]*>([\s\S]*?)</t[dh]>", row_html, re.I)
        if not cells:
            continue
        row_clean = clean_text(row_html)
        anchors = re.findall(r'<a[^>]+href="(https?://[^"]+)"[^>]*>(.*?)</a>', row_html, re.I | re.S)

        if (
            anchors
            and len(cells) <= 2
            and len(row_clean) <= 130
            and re.search(r"Apply\s*Online|Download\s*Admit|Exam\s*City|Check\s*Result|Download\s*Notification|Official\s*Website|Download\s*Form|OTR|Registration|Login|Click\s*Here|Download\s*Exam|Notice|PDF", row_clean, re.I)
            and not re.search(r"Eligibility|Qualification|Passed|Degree|Graduate|Master|Short\s*Information|Age\s*Limit|Application\s*Fee", row_clean, re.I)
        ):
            added = False
            for href, a_raw in anchors:
                href = clean_official_url(href)
                if not is_official_url(href) or "sarkariresult.com/tools" in href:
                    continue
                at = clean_text(a_raw)
                lbl = at if (at and not re.match(r"^(?:Click\s*Here|Download\s*Now)(\s*To.*)?$", at, re.I)) else re.sub(r"(?:Click\s*Here|Download\s*Now)(\s*To)?", "", row_clean, flags=re.I).strip()
                lbl = (lbl or "Official Link")[:65]
                if not apply_url and re.search(r"Apply\s*Online|Exam\s*City|Admit\s*Card|Check\s*Result|Registration", f"{row_clean} {lbl}", re.I):
                    apply_url = href
                if not notif_url and re.search(r"Notification|Notice|\.pdf", f"{row_clean} {lbl} {href}", re.I):
                    notif_url = href
                if href not in seen_act:
                    seen_act.add(href)
                    actions.append({"label": lbl, "url": href, "_score": score_official_link(href, f"{lbl} {row_clean}", item_cat)})
                    added = True
            if added:
                continue

        m_tp = re.search(r"Vacancy\s*Details.*Total\s*:?\s*([0-9,]+\s*Post)", row_clean, re.I)
        if m_tp and not total_post:
            total_post = m_tp.group(1).strip()

        cell_texts = [clean_text(c) for c in cells]
        joined_head = " | ".join(cell_texts)
        is_likely_header = (
            len(cell_texts) >= 2
            and not any(len(ct) > 75 or "<li" in ch.lower() for ct, ch in zip(cell_texts, cells))
            and re.search(r"Post\s*Name|Category|\bUR\b|\bOBC\b|\bEBC\b|\bEWS\b|\bSC\b|\bST\b|Total\s*Post|Trade\s*Name|Eligibility|Qualification", joined_head, re.I)
            and not re.search(r"Important\s*Dates|Application\s*Fee|Short\s*Information|Age\s*Limit", joined_head, re.I)
        )
        if is_likely_header:
            if active_tbl and active_tbl["rows"]:
                vacancy_tables.append(active_tbl)
            elig_col = next((i for i, h in enumerate(cell_texts) if re.search(r"Eligibility|Qualification|Education|Degree|Required", h, re.I)), -1)
            active_tbl = {
                "title": "Category-Wise Seat / Vacancy Details" if re.search(r"\bUR\b|\bEWS\b|\bBC\b|\bSC\b|\bST\b", joined_head, re.I) else "Post-Wise Vacancy & Eligibility",
                "headers": cell_texts,
                "rows": [],
                "_elig_col": elig_col,
            }
            continue

        if active_tbl is not None:
            if len(cell_texts) >= 2 and not re.search(r"How\s*to\s*Fill|Important\s*Links|Sarkari\s*Result|Interested\s*Candidates|Some\s*Useful|Important\s*Dates|Application\s*Fee", joined_head, re.I):
                if len(cell_texts[0]) >= 2:
                    active_tbl["rows"].append(cell_texts)
                ec = active_tbl.get("_elig_col", -1)
                if ec >= 0 and ec < len(cell_texts) and len(cell_texts[ec]) >= 3:
                    add_unique(eligibility, f"{cell_texts[0]}: {cell_texts[ec]}")
                elif len(active_tbl["headers"]) == 3 and len(cell_texts) >= 3 and len(cell_texts[2]) >= 4:
                    add_unique(eligibility, f"{cell_texts[0]} ({cell_texts[1]} Post): {cell_texts[2]}")
            else:
                if active_tbl["rows"]:
                    vacancy_tables.append(active_tbl)
                active_tbl = None

        if len(cells) == 2 and re.search(r"Short\s*Information", cell_texts[0], re.I) and not short_info and len(cell_texts[1]) > 20:
            v = cell_texts[1]
            short_info = (v[:317] + "...") if len(v) > 320 else v
            continue

        if len(cells) == 2 and 3 <= len(cell_texts[0]) <= 60 and 1 <= len(cell_texts[1]) <= 600 and "<li" not in cells[0].lower():
            k, v = cell_texts[0], cell_texts[1]
            kv = f"{k}: {v}"
            if re.search(r"Short\s*Information", k, re.I) and not short_info and len(v) > 20:
                short_info = (v[:317] + "...") if len(v) > 320 else v
                continue
            if re.search(r"Total\s*Post|Vacanc", k, re.I) and not total_post:
                total_post = v
            if re.search(r"Date|Slip|Begin|Last|Exam|Schedule", k, re.I):
                add_unique(dates, kv)
            elif re.search(r"Fee|Payment|Charge", k, re.I):
                add_unique(fees, kv)
            elif re.search(r"Age", k, re.I):
                add_unique(age_limit, kv)
            elif re.search(r"Eligibility|Qualification|Education|Who\s*Can\s*Apply", k, re.I):
                add_unique(eligibility, kv)
            continue

        for c_html in cells:
            c_lines = html_to_lines(c_html)
            if not c_lines:
                continue
            first = c_lines[0]
            if re.match(r"Short\s*Information", first, re.I):
                joined = " ".join(c_lines[1:])
                if not short_info and len(joined) > 20:
                    short_info = joined[:317] + "..." if len(joined) > 320 else joined
            elif re.search(r"Important\s*Dates", first, re.I):
                for ln in c_lines[1:]:
                    if len(ln) <= 135 and re.search(r"\d{2,4}|Before\s*Exam|As\s*per\s*Schedule|Notified\s*Soon|Begin|Last\s*Date|Exam\s*Date|Admit\s*Card|Result", ln, re.I):
                        add_unique(dates, ln)
            elif re.search(r"Application\s*Fee|Exam\s*Fee", first, re.I):
                for ln in c_lines[1:]:
                    add_unique(fees, ln)
            elif re.search(r"Age\s*Limit", first, re.I):
                for ln in c_lines[1:]:
                    add_unique(age_limit, ln)
            elif re.search(r"Eligibility|Educational?\s*Qualif|Who\s*Can\s*Apply", first, re.I):
                for ln in c_lines[1:]:
                    if len(ln) >= 4:
                        add_unique(eligibility, ln)
            elif re.search(r"How\s*to\s*|Documents|Document\s*Required", first, re.I):
                for ln in c_lines[1:]:
                    if re.search(r"Document|Photo|Sign|Marksheet|Aadhaar|Certificate|ID\s*Proof|Thumb|Print", ln, re.I):
                        dc = re.sub(r"^Kindly\s*(?:Check|Ready|Scan)\s*(?:and\s*)?(?:Collect|Scan)?\s*(?:the\s*)?(?:All\s*)?(?:Document)?\s*(?:Related\s*to\s*Recruitment\s*Form)?\s*[–\-:]*\s*", "", ln, flags=re.I)
                        add_unique(documents, dc)
    if active_tbl and active_tbl["rows"]:
        vacancy_tables.append(active_tbl)

    for tbl in vacancy_tables:
        tbl.pop("_elig_col", None)

    for tag, h_raw, ul_raw in re.findall(r"<h([2-4])[^>]*>([\s\S]{3,160}?)</h\1>[\s\S]{0,450}?<ul[^>]*>([\s\S]{5,3500}?)</ul>", html, re.I):
        sec = clean_text(h_raw)
        for li_raw in re.findall(r"<li[^>]*>([\s\S]{3,400}?)</li>", ul_raw, re.I):
            txt = clean_text(li_raw)
            if not (5 <= len(txt) <= 240):
                continue
            if re.search(r"Important\s*Date|Date|Schedule|Exam", sec, re.I):
                add_unique(dates, txt)
            elif re.search(r"Fee", sec, re.I):
                add_unique(fees, txt)
            elif re.search(r"Age", sec, re.I):
                add_unique(age_limit, txt)
            elif re.search(r"Eligibil|Qualif|Who\s*Can\s*Apply|Post", sec, re.I):
                add_unique(eligibility, txt)
            elif re.search(r"Document|Kagazat", sec, re.I):
                add_unique(documents, txt)
            else:
                add_unique(highlights, txt)

    if len(documents) <= 1:
        if re.search(r"admit|exam-city|hall-ticket|result", target_url + " " + short_info, re.I):
            for d in ["Registration Number / Application ID & Date of Birth / Password", "Original Valid Photo ID Proof (Aadhaar / PAN / Voter ID)", "2 Passport Size Color Photographs"]:
                add_unique(documents, d)
        else:
            for d in ["Passport Size Recent Color Photo & Signature", "Aadhaar Card / Valid Photo ID Proof", "10th / 12th / Graduation Marksheet & Certificate", "Caste / NCL / EWS / Niwas Certificate (If Applicable)", "Active Mobile Number & Email ID"]:
                add_unique(documents, d)

    # Scan all content anchors (handles WordPress / Blogger posts like BiharHelp, FreeJobAlert, IndGovtJobs)
    for m_a in re.finditer(r'<a[^>]+href="(https?://[^"]+)"[^>]*>([\s\S]*?)</a>', body_html, re.I):
        href = clean_official_url(m_a.group(1))
        if href in seen_act or not is_official_url(href):
            continue
        at = clean_text(m_a.group(2))
        ctx_before = clean_text(body_html[max(0, m_a.start() - 100):m_a.start()])
        host = extract_host(href)
        has_gov_domain = bool(OFFICIAL_GOV_TLD_RE.search(host) or KNOWN_OFFICIAL_HOST_RE.search(host))
        combo_txt = f"{ctx_before[-60:]} {at}"
        if not has_gov_domain and not re.search(r"Apply|Official|Admit|Result|Notification|Exam|Registration|Login|Website|\.pdf(\?|$)", f"{combo_txt} {href}", re.I):
            continue
        if GENERIC_LINK_TXT_RE.match(at) and len(ctx_before) >= 4:
            # Extract trailing label phrase from surrounding line
            lbl_cand = re.split(r"[:|\-–—•]", ctx_before)[-1].strip()
            lbl = lbl_cand if 3 <= len(lbl_cand) <= 55 else (at or host)
        else:
            lbl = at or host
        if GENERIC_LINK_TXT_RE.match(lbl):
            lbl = "Official Notification PDF" if re.search(r"\.pdf(\?|$)", href, re.I) else f"Official Portal ({host})"
        lbl = lbl[:65]
        seen_act.add(href)
        actions.append({"label": lbl, "url": href, "_score": score_official_link(href, f"{lbl} {combo_txt}", item_cat)})

    actions.sort(key=lambda a: a.get("_score", 0), reverse=True)
    clean_actions = [{"label": a["label"], "url": a["url"]} for a in actions[:8]]
    best_official_url = clean_actions[0]["url"] if clean_actions else ""
    if not notif_url:
        notif_url = next((a["url"] for a in clean_actions if re.search(r"Notification|Notice|\.pdf", f"{a['label']} {a['url']}", re.I)), "")

    return {
        "ok": True,
        "url": best_official_url,
        "shortInfo": short_info,
        "totalPost": total_post,
        "dates": dates[:10],
        "fees": fees[:10],
        "ageLimit": age_limit[:6],
        "eligibility": eligibility[:10],
        "vacancyTables": [t for t in vacancy_tables if t["rows"]][:3],
        "documents": documents[:8],
        "highlights": highlights[:12],
        "actions": clean_actions,
        "applyUrl": best_official_url,
        "notificationUrl": notif_url,
    }


def main():
    all_items: list[dict] = []
    tasks = [
        lambda: parse_bihar_universities(),
        lambda: parse_sarkari_page("https://www.sarkariresult.com/latestjob/", "forms", 85),
        lambda: parse_sarkari_page("https://www.sarkariresult.com/admitcard/", "admit_cards", 45),
        lambda: parse_sarkari_page("https://www.sarkariresult.com/admission/", "admission", 30),
        lambda: parse_sarkari_page("https://www.sarkariresult.com/result/", "results", 24),
        lambda: parse_fastjobsearchers(34),
        lambda: parse_biharhelp(16),
        lambda: parse_freejobalert(18),
        lambda: parse_indgovtjobs(10),
    ]
    with concurrent.futures.ThreadPoolExecutor(max_workers=6) as ex:
        for res in ex.map(lambda fn: fn(), tasks):
            all_items.extend(res)

    candidates = []
    seen_listing = set()
    expired_hidden = 0
    for it in all_items:
        if it["isExpired"]:
            expired_hidden += 1
            continue
        if it["url"] not in seen_listing:
            seen_listing.add(it["url"])
            candidates.append(it)

    # Resolve official website URLs & full details for ALL non-university / aggregator items
    to_resolve = [
        (it["url"], it["category"])
        for it in candidates
        if not re.search(r"\.(pdf|jpg|jpeg|png)$", it["url"], re.I)
        and it["category"] != "universities"
    ]

    raw_details = {}
    with concurrent.futures.ThreadPoolExecutor(max_workers=18) as ex:
        futs = {ex.submit(get_post_details, u, cat): u for (u, cat) in to_resolve}
        for fut in concurrent.futures.as_completed(futs):
            u = futs[fut]
            try:
                res = fut.result()
                if res:
                    raw_details[u] = res
            except Exception:
                pass

    # Strictly keep ONLY items with verified official site URLs (drop third-party/aggregator links)
    active = []
    details_map = {}
    seen_key = set()
    dropped_non_official = 0
    for it in candidates:
        listing_url = it["url"]
        det = raw_details.get(listing_url)
        if it["category"] != "universities" and not is_official_url(listing_url):
            best_u = det.get("applyUrl", "") if det else ""
            if not best_u or not is_official_url(best_u):
                dropped_non_official += 1
                continue
            it["url"] = best_u
            if re.search(r"\.bihar\.gov\.in|\.bih\.nic\.in|onlinebssc|biharboard|ofssbihar|sletregistration", best_u, re.I):
                it["isBihar"] = True
        elif not is_official_url(listing_url):
            dropped_non_official += 1
            continue

        dedup_key = (it["title"].lower(), it["url"])
        if dedup_key in seen_key:
            continue
        seen_key.add(dedup_key)

        if det:
            det["url"] = it["url"]
            if det.get("dates"):
                for d_ln in det["dates"]:
                    if re.search(r"Post\s*Date|Update", d_ln, re.I):
                        ts_det = parse_pub_ts(d_ln)
                        if ts_det > 0:
                            it["sortTs"] = ts_det
                            it["pubDate"] = datetime.datetime.fromtimestamp(ts_det / 1000, IST).strftime("%d %b %Y, %I:%M %p")
                            it["isNew"] = (int(NOW_IST.timestamp() * 1000) - ts_det) <= 3 * 86400 * 1000
                        break
            qual = ""
            if det.get("eligibility"):
                qual = det["eligibility"][0]
            elif det.get("vacancyTables"):
                for tbl in det["vacancyTables"]:
                    ec = next((i for i, h in enumerate(tbl.get("headers", [])) if re.search(r"Eligibility|Qualification|Education|Degree", h, re.I)), -1)
                    if ec >= 0 and tbl.get("rows"):
                        qual = tbl["rows"][0][ec] if ec < len(tbl["rows"][0]) else ""
                        if qual:
                            break
            if qual:
                qual = re.sub(r"^[^:]{2,35}:\s*", "", qual).strip()
                it["qualification"] = (qual[:68] + "...") if len(qual) > 70 else qual

            details_map[it["id"]] = det
        active.append(it)

    (PUB_DATA_DIR / "details_cache.json").write_text(json.dumps(details_map, ensure_ascii=False), encoding="utf-8")

    active.sort(key=lambda x: x.get("sortTs", 0), reverse=True)
    feeds_payload = {
        "schemaVer": 7,
        "fetchedAt": NOW_IST.strftime("%d %b %Y, %I:%M:%S %p") + " IST",
        "fetchedIso": NOW_IST.isoformat(),
        "count": len(active),
        "expiredHidden": expired_hidden,
        "droppedNonOfficial": dropped_non_official,
        "items": active,
    }
    (PUB_DATA_DIR / "feeds.json").write_text(json.dumps(feeds_payload, ensure_ascii=False), encoding="utf-8")

    # Sync custom_items.json & config.json (+ logo if uploaded locally) into public/data/
    if (DATA_DIR / "custom_items.json").exists():
        shutil.copy2(DATA_DIR / "custom_items.json", PUB_DATA_DIR / "custom_items.json")
    cfg_src = DATA_DIR / "config.json"
    if cfg_src.exists():
        cfg = json.loads(cfg_src.read_text(encoding="utf-8"))
        lf = cfg.get("logoFile", "")
        if lf and (DATA_DIR / lf).exists():
            logo_dir = PUB_DIR / "logo"
            logo_dir.mkdir(parents=True, exist_ok=True)
            shutil.copy2(DATA_DIR / lf, logo_dir / lf)
        (PUB_DATA_DIR / "config.json").write_text(json.dumps(cfg, ensure_ascii=False), encoding="utf-8")

    print(f"Synced feeds={len(active)} expiredHidden={expired_hidden} droppedNonOfficial={dropped_non_official} detailsCached={len(details_map)}")


if __name__ == "__main__":
    main()
