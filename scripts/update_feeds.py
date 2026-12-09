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
import urllib.error
import urllib.parse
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
    norm = re.sub(r"\s+", " ", str(text)).strip()
    patterns = [
        r"(?:Last|Walk-in)\s*Date[^0-9A-Za-z]{0,12}([0-9]{1,2}[/\-\.][0-9]{1,2}[/\-\.][0-9]{2,4})",
        r"(?:Last|Walk-in)\s*Date[^0-9A-Za-z]{0,12}([0-9]{1,2}[\s\-][A-Za-z]{3,9}[\s\-][0-9]{2,4})",
    ]
    if not strict_only:
        patterns += [
            r"\b([0-9]{1,2}[/\-\.][0-9]{1,2}[/\-\.]20[0-9]{2})\b",
            r"\b(20[0-9]{2}-[0-9]{1,2}-[0-9]{1,2})\b",
            r"\b([0-9]{1,2}\s+[A-Za-z]{3,9}\s+20[0-9]{2})\b",
            r"\b([0-9]{1,2}-[A-Za-z]{3,9}-20[0-9]{2})\b",
        ]
    fmts = [
        "%d/%m/%Y", "%d-%m-%Y", "%d.%m.%Y",
        "%d/%m/%y", "%d-%m-%y", "%Y-%m-%d",
        "%d-%b-%Y", "%d %b %Y", "%d-%b-%y",
        "%d %B %Y", "%d-%B-%Y",
    ]
    found_dates: list[datetime.date] = []
    for pat in patterns:
        for m in re.finditer(pat, norm, re.I):
            raw = re.sub(r"\s+", " ", m.group(1).strip())
            # Also try normalized spacing around slash if OCR/scraper left space like "09 /12/2026"
            for fmt in fmts:
                try:
                    found_dates.append(datetime.datetime.strptime(raw, fmt).date())
                    break
                except ValueError:
                    pass
    if found_dates:
        return max(found_dates)
    # Handle "09 /12/2026" spaced slashes when strict_only is False
    if not strict_only:
        compact = re.sub(r"\s*([/\-\.])\s*", r"\1", norm)
        if compact != norm:
            return parse_last_date(compact, strict_only=False)
    return None


def classify_title(title: str, default_cat: str = "forms") -> str:
    t = title.lower()
    if re.search(r"apply\s*offline|\boffline\b.*form|\bwalk-?in\b|\boffline\b", t):
        return "offline_forms"
    if re.search(r"scholarship|protsahan|fellowship|\bnsp\b|\bpms\b|post[\s-]*matric|pre[\s-]*matric|medhasoft|nmms|student\s*credit\s*card", t):
        return "scholarships"
    if re.search(r"admit\s*card|hall\s*ticket|call\s*letter|exam\s*city|city\s*slip|pet/pst|interview\s*letter|dummy\s*admit", t):
        return "admit_cards"
    if re.search(r"exam\s*date|re-?exam\s*date", t) and not re.search(r"apply\s*(?:online|start)|recruitment|vacanc|bharti|online\s*form|exam\s*pattern\s*&\s*exam\s*date", t):
        return "admit_cards"
    if re.search(r"answer\s*key|provisional\s*key|final\s*key|response\s*sheet|objection\s*tracker|raise\s*objection|omr\s*sheet|question\s*paper.*key", t):
        return "answer_keys"
    if re.search(r"\bresult\b|merit\s*list|cut\s*off|score\s*card|marksheet|allotment\s*result", t):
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
    r"(?:sarkariresult|sarkariresulttools|sarkariresultvacancy|sarkariexam|rojgarresult|riktiresult|resultbharat|fastjobsearchers|"
    r"biharhelp|biharjobportal|freejobalert|slate\.freejobalert|indgovtjobs|sarkarijobfind|sarkariyojana|"
    r"sarkariupdate|mysarkarinaukri|fresherslive|freshersnow|jobriya|naukriguru|"
    r"dshelpingforever|indiaexaminfo|jagranjosh|timesofindia|hindustantimes|"
    r"livehindustan|ndtv|aajtak|abplive|zeenews|news18|amarujala|bhaskar|"
    r"prabhatkhabar|patrika|careers360|shiksha|collegedunia|embibe|byjus|testbook|"
    r"adda247|oliveboard|buddy4study|unstop|indeed|prepp\.in|getmyuni|aglasem|careerpower|bankersadda|studyiq|gradeup|"
    r"facebook|twitter|telegram|whatsapp|youtube|youtu\.be|"
    r"instagram|linkedin|pinterest|threads\.(?:net|com)|snapchat|reddit\.com|quora\.com|arattai|"
    r"play\.google|apps\.apple|itunes\.apple|news\.google|drive\.google|docs\.google|"
    r"linktr\.ee|tinyurl\.com|blogspot|wordpress|medium\.com|schema\.org|fonts\.|googleapis|addtoany|"
    r"gravatar|cloudflare|jsdelivr|wikipedia\.org|"
    r"(?:^|\.)(?:t\.co|x\.com|fb\.com|t\.me|wa\.me|w3\.org|goo\.gl|bit\.ly|ow\.ly|cutt\.ly)$)",
    re.I,
)


def detect_bihar_university(title: str) -> str:
    t = title or ""
    rules = [
        (r"\bmagadh\b|magadh\s*univ", "Magadh University"),
        (r"patliputra|\bppu\b", "Patliputra University"),
        (r"patna\s*univ|\bpup\.ac", "Patna University"),
        (r"\blnmu\b|lalit\s*narayan|mithila\s*univ", "LNMU Darbhanga"),
        (r"\bbrabu\b|babasaheb.*bhimrao.*bihar|bhimrao.*ambedkar.*bihar", "BRABU Muzaffarpur"),
        (r"\bvksu\b|veer\s*kunwar\s*singh", "VKSU Ara"),
        (r"\btmbu\b|tilka\s*manjhi", "TMBU Bhagalpur"),
        (r"\bbnmu\b|bhupendra\s*narayan", "BNMU Madhepura"),
        (r"\bjpu\b|jai\s*prakash\s*univ", "JP University Chapra"),
        (r"purnea\s*univ|purneau", "Purnea University"),
        (r"munger\s*univ", "Munger University"),
        (r"aryabhatta\s*knowledge|\baku\s*patna\b|\baku\s*bihar\b", "AKU Patna"),
        (r"bihar\s*animal\s*sciences|\bbasu\s*patna\b", "BASU Patna"),
        (r"chanakya\s*national\s*law|\bcnlu\b", "CNLU Patna"),
        (r"bihar\s*engineering\s*univ|\bbeu\s*(?:patna|bihar)\b", "BEU Patna"),
        (r"nalanda\s*open\s*univ|\bnou\s*(?:patna|bihar)\b", "Nalanda Open University"),
        (r"kameshwar\s*singh|\bksdsu\b|darbhanga\s*sanskrit", "KSDSU Darbhanga"),
        (r"central\s*univ(?:ersity)?\s*of\s*south\s*bihar|\bcusb\b", "CUSB Gaya"),
        (r"mahatma\s*gandhi\s*central\s*univ|\bmgcub\b", "MGCUB Motihari"),
    ]
    for pat, label in rules:
        if re.search(pat, t, re.I):
            return label
    return ""

OFFICIAL_GOV_TLD_RE = re.compile(r"\.(?:gov|nic|ac|edu|res|ernet|bank|mil)\.in$", re.I)
KNOWN_OFFICIAL_HOST_RE = re.compile(
    r"(?:ibps|sbi\.bank|sbi\.co\.in|rbi\.org|bhel|ongc|iocl|ntpc|sail|nhpc|gail|"
    r"licindia|digialm|cbrt|onlinebssc|apply-csbc|biharboard|bseb|ofssbihar|"
    r"rrbcdg|rrbapply|rrbonlinereg|rrc|icar|aiims|drdo|isro|ecourts|upanganwadi|"
    r"nbe|natboard|samarth\.edu|protean|utiitsl|uidai|nsdl|registernow|applypost|"
    r"sletregistration|bsebdeled|buhs\.ac\.in|buhsparadiploma\.in|buhsjet\.net\.in|csbc|bpssc|bssc|upsc|ssc|nta)",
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
    u = re.sub(r"^(https?://[^/?#]+?)\.(?=[/?#]|$)", r"\1", u)
    return u


def extract_host(url: str) -> str:
    m = re.match(r"^https?://([^/:?#]+)", url or "", re.I)
    return m.group(1).rstrip(".").lower() if m else ""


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
    if cat == "answer_keys":
        if re.search(r"answer\s*key|response\s*sheet|objection|omr|question\s*paper|provisional\s*key", combo, re.I):
            score += 75
        elif re.search(r"notification|notice|pdf", combo, re.I):
            score += 22
        elif re.search(r"official\s*website", combo, re.I):
            score += 15
        if re.search(r"apply\s*online|registration|new\s*reg|fill\s*form|admit\s*card|hall\s*ticket", combo, re.I):
            score -= 70
    elif cat == "results":
        if re.search(r"check\s*result|download\s*result|score\s*card|merit\s*list|cut\s*off|final\s*select", combo, re.I):
            score += 75
        elif re.search(r"\bresult\b", combo, re.I):
            score += 55
        elif re.search(r"notification|notice|pdf", combo, re.I):
            score += 20
        elif re.search(r"official\s*website", combo, re.I):
            score += 15
        if re.search(r"apply\s*online|registration|new\s*reg|fill\s*form|admit\s*card|hall\s*ticket", combo, re.I):
            score -= 70
    elif cat == "admit_cards":
        if re.search(r"admit\s*card|exam\s*city|hall\s*ticket|call\s*letter|dummy|admitlogin", combo, re.I):
            score += 75
        elif re.search(r"exam\s*(?:date|notice|schedule)|mains?\s*exam|pre\s*exam|time\s*table|schedule", combo, re.I):
            score += 65
        elif re.search(r"notification|notice|pdf", combo, re.I):
            score += 22
        elif re.search(r"official\s*website", combo, re.I):
            score += 15
        if re.search(r"apply\s*online|registration|new\s*reg|check\s*result|score\s*card|an?wer[_\s-]*key|response[_\s-]*sheet", combo, re.I):
            score -= 70
    else:
        if re.search(r"apply\s*online|online\s*form|registration|otr|applicant\s*login|login|apply\s*for", combo, re.I):
            score += 65
        elif re.search(r"notification|advertisement|notice|prospectus|brochure", combo, re.I):
            score += 25
        elif re.search(r"official\s*website", combo, re.I):
            score += 15
    # Slight boost for deep/specific official URL vs bare root homepage
    path_part = re.sub(r"^https?://[^/]+", "", url).strip("/")
    if len(path_part) > 2:
        score += 8
    return score


def pick_purpose_and_notif_urls(clean_actions: list[dict], cat: str) -> tuple[str, str]:
    if not clean_actions:
        return "", ""

    def match_act(rx: str, exclude_rx: str = "") -> str:
        for a in clean_actions:
            txt = f"{a.get('label', '')} {a.get('url', '')}"
            if exclude_rx and re.search(exclude_rx, txt, re.I):
                continue
            if re.search(rx, txt, re.I):
                return a["url"]
        return ""

    if cat == "admit_cards":
        direct = (
            match_act(r"admit\s*card|hall\s*ticket|exam\s*city|call\s*letter|dummy|admitlogin", r"apply\s*online|registration")
            or match_act(r"exam\s*(?:date|notice|schedule)|mains?\s*exam|time\s*table|notice", r"apply\s*online|registration|advt")
            or match_act(r"\.pdf(\?|$)", r"apply\s*online|registration")
            or next((a["url"] for a in clean_actions if not re.search(r"apply\s*online|registration", f"{a['label']} {a['url']}", re.I)), clean_actions[0]["url"])
        )
        notif = (
            match_act(r"(?:exam|admit|schedule|date).*\.pdf|exam\s*notice|download\s*.*notice", r"apply\s*online|registration")
            or match_act(r"notification|advertisement|notice|\.pdf(\?|$)", r"apply\s*online|registration")
        )
    elif cat == "results":
        direct = (
            match_act(r"check\s*result|download\s*result|score\s*card|merit\s*list|answer\s*key|cut\s*off|final\s*select|\bresult\b", r"apply\s*online|registration|admit\s*card")
            or match_act(r"\.pdf(\?|$)", r"apply\s*online|registration|admit\s*card")
            or next((a["url"] for a in clean_actions if not re.search(r"apply\s*online|registration|admit\s*card", f"{a['label']} {a['url']}", re.I)), clean_actions[0]["url"])
        )
        notif = (
            match_act(r"(?:result|cutoff|merit|key|select).*\.pdf|result\s*notice|download\s*.*notice", r"apply\s*online|registration")
            or match_act(r"notification|advertisement|notice|\.pdf(\?|$)", r"apply\s*online|registration")
        )
    else:
        direct = (
            match_act(r"apply\s*online|online\s*form|registration|otr|applicant|form|login", r"official\s*website")
            or clean_actions[0]["url"]
        )
        notif = match_act(r"notification|advertisement|notice|prospectus|brochure|\.pdf(\?|$)", r"apply\s*online|registration|login")

    return direct, notif


PARENT_OFFICIAL_MAP = (
    (re.compile(r"bpsconline\.bihar\.gov\.in", re.I), "https://bpsc.bihar.gov.in/"),
    (re.compile(r"onlinebssc\.com|bsscsteno\.cbrt\.co\.in|bsscfield\.cbrt\.co\.in|bssc.*\.cbrt\.co\.in", re.I), "https://bssc.bihar.gov.in/"),
    (re.compile(r"apply-csbc\.com", re.I), "https://csbc.bihar.gov.in/"),
    (re.compile(r"apply-bpssc\.com", re.I), "https://bpssc.bihar.gov.in/"),
    (re.compile(r"ibpsreg\.ibps\.in|ibpsonline\.ibps\.in", re.I), "https://www.ibps.in/"),
    (re.compile(r"upsconline\.nic\.in", re.I), "https://upsc.gov.in/"),
    (re.compile(r"exams\.nta\.nic\.in", re.I), "https://www.nta.ac.in/"),
    (re.compile(r"deledregistration\.cbrt|bsebdeled\.com|biharboardonline", re.I), "https://biharboardonline.com/"),
    (re.compile(r"sletregistration\.cbrt", re.I), "https://biharslet.com/"),
    (re.compile(r"pmsonline\.bihar\.gov\.in|scstpmsonline\.bihar\.gov\.in", re.I), "https://pmsonline.bihar.gov.in/"),
    (re.compile(r"medhasoft\.bihar\.gov\.in", re.I), "https://medhasoft.bihar.gov.in/"),
    (re.compile(r"udyami\.bihar\.gov\.in", re.I), "https://udyami.bihar.gov.in/"),
    (re.compile(r"7nishchay-yuvaupmission\.bihar\.gov\.in", re.I), "https://www.7nishchay-yuvaupmission.bihar.gov.in/"),
    (re.compile(r"dbtagriculture\.bihar\.gov\.in", re.I), "https://dbtagriculture.bihar.gov.in/"),
    (re.compile(r"elabharthi\.bihar\.gov\.in", re.I), "https://elabharthi.bihar.gov.in/"),
    (re.compile(r"scholarships\.gov\.in", re.I), "https://scholarships.gov.in/"),
    (re.compile(r"pmkisan\.gov\.in", re.I), "https://pmkisan.gov.in/"),
    (re.compile(r"pmsuryaghar\.gov\.in", re.I), "https://pmsuryaghar.gov.in/"),
    (re.compile(r"pmvishwakarma\.gov\.in", re.I), "https://pmvishwakarma.gov.in/"),
)


def derive_official_site(apply_u: str, actions: list[dict] | None = None, explicit_official: str = "", title: str = "") -> str:
    if explicit_official and is_official_url(explicit_official):
        return explicit_official
    acts = actions or []
    candidate_urls = [clean_official_url(apply_u)] + [clean_official_url(a.get("url", "")) for a in acts]
    for rx, parent in PARENT_OFFICIAL_MAP:
        if any(cu and rx.search(cu) for cu in candidate_urls):
            return parent
    # Prefer action explicitly labeled Official Website / Home Page / Commission / Board site
    best_site = ""
    best_s = -1
    non_bank_title = bool(re.search(r"\b(bpsc|bssc|csbc|bpssc|bseb|deled|ssc|upsc|rrb|nta|police|bihar)\b", title or "", re.I))
    sch_title = bool(re.search(r"scholarship|nsp|pms|medhasoft|yojana|scheme|protsahan|kanya\s*utthan|udyami|kisan|awas", title or "", re.I)) and not re.search(r"aadhaar|uidai|digilocker", title or "", re.I)
    for a in acts:
        u = clean_official_url(a.get("url", ""))
        lbl = a.get("label", "")
        if not u or not is_official_url(u):
            continue
        h = extract_host(u)
        if non_bank_title and re.search(r"\.bank\.in$", h, re.I):
            continue
        if sch_title and re.search(r"uidai\.gov\.in|digilocker\.gov\.in", h, re.I):
            continue
        s = 0
        if re.search(r"official\s*(?:website|site|portal|home)|home\s*page", lbl, re.I):
            s += 70
        if OFFICIAL_GOV_TLD_RE.search(h):
            s += 50
        elif KNOWN_OFFICIAL_HOST_RE.search(h):
            s += 25
        path_p = re.sub(r"^https?://[^/]+", "", u).strip("/")
        if len(path_p) <= 2 and not re.search(r"digialm|ibpsreg|s3waas", h, re.I):
            s += 25
        if re.search(r"\.pdf(\?|$)|login|registration|apply|/register\b", u, re.I):
            s -= 20
        if s > best_s:
            best_s = s
            best_site = u
    if best_site and best_s >= 60:
        return best_site
    for a in acts:
        u = clean_official_url(a.get("url", ""))
        h = extract_host(u)
        if OFFICIAL_GOV_TLD_RE.search(h) and not re.search(r"s3waas|cdn|digialm", h, re.I):
            return f"https://{h}/"
    h0 = extract_host(apply_u)
    if h0 and OFFICIAL_GOV_TLD_RE.search(h0) and not re.search(r"s3waas|cdn", h0, re.I):
        return f"https://{h0}/"
    return best_site or apply_u


def extract_advt_no(text: str, url: str = "") -> str:
    url_path = urllib.parse.unquote((url or "").split("?")[0])
    txt = text or ""
    candidates = (
        (txt, r"\b(?:Advt?\.?\s*No\.?|Advertisement\s*No\.?|Notification\s*No\.?|PR\s*No\.?|CEN\s*(?:No\.?\s*)?(?=[:\-–.\s]*0?\d))\s*[:\-–.]?\s*([A-Za-z0-9][A-Za-z0-9/\-\.]{0,14}\d[A-Za-z0-9/\-\.]{0,6})"),
        (txt, r"(?:विज्ञापन\s*(?:सं\.?|संख्या)|ज्ञापांक(?:\s*(?:सं\.?|संख्या))?)\s*[:\-–.]?\s*([A-Za-z0-9/\-\.]{1,18}\d[A-Za-z0-9/\-\.]{0,8})"),
        (f"{txt} {url_path}", r"\b(CEN[\s\-]*0?\d/20\d{2})\b"),
        (url_path, r"/Advertisement/\d+_(\d{2}_2[4-9])_"),
        (url_path, r"/Advt/Notice-(\d{2}-\d{4})"),
        (f"{txt} {url_path}", r"\b(\d{1,3}/202\d|\d{2}/2[4-7])\b"),
        (txt, r"\b(?:Memo\s*No\.?|Letter\s*No\.?)\s*[:\-–.]?\s*([A-Za-z0-9/\-\.]{1,14}\d[A-Za-z0-9/\-\.]{0,6})"),
    )
    for idx, (src, pat) in enumerate(candidates):
        m = re.search(pat, src, re.I)
        if m:
            val = re.sub(r"[_\-]+", "/" if idx in (3, 4) else "-", re.sub(r"\s+", " ", m.group(1))).strip(" .-:/")
            if idx == 5 and not re.search(r"advt|notice|bpsc|bssc|csbc|steno|field|trainer|aedo|ज्ञापांक|विज्ञापन", txt, re.I):
                continue
            if re.search(r"project|prelim|pressnote|integrated|apprentice", val, re.I):
                continue
            if re.match(r"^\d{4}/\d{2}/\d{2}$", val):
                continue
            if len(val) >= 3 and re.search(r"\d", val) and not re.match(r"^202\d$", val):
                if re.search(r"ज्ञापांक", m.group(0), re.I) and not val.lower().startswith("ज्ञापांक"):
                    return f"ज्ञापांक-{val}"[:28]
                return val[:28]
    return ""


def extract_role_links(clean_actions: list[dict], cat: str, title: str = "") -> dict[str, str]:
    acts = clean_actions or []

    def pick(rx: str, ex_rx: str = "") -> str:
        for a in acts:
            u = clean_official_url(a.get("url", ""))
            lbl = a.get("label", "")
            u_path = re.sub(r"^https?://[^/]+", "", u)
            txt = f"{lbl} {u_path}"
            if not u or not is_official_url(u):
                continue
            if ex_rx and re.search(ex_rx, txt, re.I):
                continue
            if re.search(rx, txt, re.I):
                return u
        return ""

    ex_bad_for_admit = r"apply\s*online|new\s*registration|registration\.php|fill\s*form|/register\b"
    ex_bad_for_result = r"apply\s*online|new\s*registration|registration\.php|admit\s*card|/register\b"

    login_u = pick(r"candidate\s*login|applicant\s*login|sign\s*in|\blogin\b|user\s*login|/login\b", r"\.pdf(\?|$)")
    payment_u = pick(r"pay\s*(?:exam\s*)?fee|fee\s*payment|make\s*payment|payment\s*receipt|re-?payment|online\s*fee", r"\.pdf(\?|$)")
    exam_city_u = pick(r"exam\s*city|city\s*intimation|advance\s*city|city\s*slip", f"{ex_bad_for_admit}|\\.pdf(\\?|$)")

    answer_key_u = ""
    objection_u = ""
    if cat == "admit_cards" or re.search(r"admit\s*card|hall\s*ticket|exam\s*date|exam\s*city", title, re.I):
        admit_u = (
            pick(r"admit\s*card|hall\s*ticket|call\s*letter|dummy|admitlogin", f"{ex_bad_for_admit}|\\.pdf(\\?|$)")
            or pick(r"admit\s*card|hall\s*ticket|call\s*letter|dummy|admitlogin", ex_bad_for_admit)
            or pick(r"exam\s*(?:date|notice|schedule)|mains?\s*exam|time\s*table", ex_bad_for_admit)
            or exam_city_u
        )
        notif_u = (
            pick(r"(?:exam|admit|schedule|date|postpone).*\.pdf|exam\s*notice|download\s*.*notice", ex_bad_for_admit)
            or pick(r"notification|advertisement|notice|\.pdf(\?|$)", ex_bad_for_admit)
        )
        apply_u = ""
        result_u = ""
        primary_u = admit_u or exam_city_u or notif_u or login_u or (acts[0]["url"] if acts else "")
    elif cat == "answer_keys" or re.search(r"answer\s*key|response\s*sheet|provisional\s*key|objection\s*tracker", title, re.I):
        answer_key_u = (
            pick(r"answer\s*key|response\s*sheet|provisional\s*key|final\s*key|omr|question\s*paper", r"apply\s*online|new\s*registration|/register\b|\.pdf(\?|$)")
            or pick(r"answer\s*key|response\s*sheet|provisional\s*key|final\s*key|\.pdf(\?|$)", ex_bad_for_result)
        )
        objection_u = pick(r"objection|raise\s*objection|challenge|representation", r"\.pdf(\?|$)")
        notif_u = (
            pick(r"(?:answer|key|objection|notice).*\.pdf|key\s*notice|press\s*note", ex_bad_for_result)
            or pick(r"notification|advertisement|notice|\.pdf(\?|$)", ex_bad_for_result)
        )
        apply_u = ""
        admit_u = ""
        result_u = ""
        primary_u = answer_key_u or objection_u or notif_u or login_u or (acts[0]["url"] if acts else "")
    elif cat == "results" or re.search(r"\bresult\b|score\s*card|merit\s*list|cut\s*off", title, re.I):
        result_u = (
            pick(r"check\s*result|download\s*result|score\s*card|merit\s*list|answer\s*key|cut\s*off|final\s*select|\bresult\b|rank\s*card", f"{ex_bad_for_result}|\\.pdf(\\?|$)")
            or pick(r"check\s*result|download\s*result|score\s*card|merit\s*list|answer\s*key|cut\s*off|final\s*select|\bresult\b|rank\s*card", ex_bad_for_result)
            or pick(r"\.pdf(\?|$)", ex_bad_for_result)
        )
        notif_u = (
            pick(r"(?:result|cutoff|merit|key|select).*\.pdf|result\s*notice|press\s*note", ex_bad_for_result)
            or pick(r"notification|advertisement|notice|\.pdf(\?|$)", ex_bad_for_result)
        )
        apply_u = ""
        admit_u = ""
        primary_u = result_u or notif_u or login_u or (acts[0]["url"] if acts else "")
    else:
        apply_u = (
            pick(r"apply\s*online|online\s*(?:form|application)|new\s*registration|/register\b|otr|counselling|applicant.*form", r"official\s*website|login\.php|/login\b|\.pdf(\?|$)")
            or pick(r"apply|registration|form|counselling|/register\b", r"official\s*website|/login\b|\.pdf(\?|$)")
            or pick(r"apply|registration|form|counselling", r"official\s*website|\.pdf(\?|$)")
        )
        notif_u = (
            pick(r"notification|advertisement|advt|prospectus|brochure|information\s*bulletin|\.pdf(\?|$)", r"apply\s*online|new\s*registration|/register\b|login")
            or pick(r"\.pdf(\?|$)", r"/register\b|/login\b")
        )
        admit_u = ""
        result_u = ""
        primary_u = apply_u or login_u or notif_u or (acts[0]["url"] if acts else "")

    official_u = derive_official_site(primary_u or (acts[0]["url"] if acts else ""), acts, title=title)
    if not apply_u and cat in ("forms", "admission", "scholarships", "schemes", "offline_forms", "bihar_special"):
        apply_u = primary_u if (primary_u and not re.search(r"\.pdf(\?|$)", primary_u, re.I)) else official_u
    return {
        "primaryUrl": primary_u or official_u,
        "applyUrl": apply_u,
        "admitCardUrl": admit_u,
        "examCityUrl": exam_city_u,
        "answerKeyUrl": answer_key_u,
        "objectionUrl": objection_u,
        "resultUrl": result_u,
        "loginUrl": login_u if login_u != primary_u else "",
        "paymentUrl": payment_u,
        "notifUrl": notif_u,
        "officialUrl": official_u,
    }


def inspect_portal_page(portal_url: str, item_title: str, item_cat: str) -> dict:
    """1-hop scan on verified official portal: detects dead/wrong-session pages & extracts Login/PDF/Apply links."""
    res = {"ok": True, "session_mismatch": False, "empty_stub": False, "extra_actions": [], "advt_no": ""}
    u = clean_official_url(portal_url)
    if not u or re.search(r"\.(pdf|docx?|xlsx?|jpg|jpeg|png)(\?|$)", u, re.I):
        return res
    h_txt = fetch_text(u, timeout=6)
    if not h_txt:
        return res
    m_t = re.search(r"<title[^>]*>([\s\S]*?)</title>", h_txt, re.I)
    page_title = clean_text(m_t.group(1)) if m_t else ""
    body_sample = clean_text(h_txt[:15000])
    combined = f"{page_title} {body_sample[:3000]}"

    # Reject empty SPA stubs or wrong session portals (e.g. 2026-28 shown for 2027-29 form)
    if len(h_txt.strip()) < 650 and not re.search(r"<form|<input|apply|login|register", h_txt, re.I):
        res["empty_stub"] = True
        res["ok"] = False
        return res
    if re.search(r"2027[\s\-–]+29|\b2027\b", item_title, re.I):
        if re.search(r"2026[\s\-–]+28|2025[\s\-–]+27", combined, re.I) and not re.search(r"2027", combined, re.I):
            res["session_mismatch"] = True
            res["ok"] = False
            return res

    res["advt_no"] = extract_advt_no(combined, u)

    # Extract official direct links from the portal landing page itself (Sign in, Register, Advt PDF, Pay Fee)
    seen_p = set()
    for href_raw, a_raw in re.findall(r'<a[^>]+href=["\']([^"\'#]+)["\'][^>]*>([\s\S]*?)</a>', h_txt[:40000], re.I):
        href_abs = urllib.parse.urljoin(u, htmllib.unescape(href_raw.strip()))
        href_abs = clean_official_url(href_abs)
        if not href_abs or href_abs in seen_p or not is_official_url(href_abs):
            continue
        lbl = clean_text(a_raw)
        if not lbl or len(lbl) < 3:
            if re.search(r"\.pdf(\?|$)", href_abs, re.I):
                lbl = "Official Notification PDF"
            elif re.search(r"/login", href_abs, re.I):
                lbl = "Candidate Login"
            elif re.search(r"/register|apply", href_abs, re.I):
                lbl = "Apply / Registration"
            else:
                continue
        if re.search(r"apply|register|sign\s*in|login|admit|result|fee|pay|notification|advt|download|prospectus|brochure|exam\s*city|\.pdf(\?|$)", f"{lbl} {href_abs}", re.I):
            seen_p.add(href_abs)
            if re.search(r"\.pdf(\?|$)", href_abs, re.I) and lbl.lower() in ("download", "click here", "view"):
                lbl = "Official Notification PDF"
            elif lbl.lower() in ("sign in", "signin"):
                lbl = "Candidate Login"
            res["extra_actions"].append({"label": lbl[:60], "url": href_abs, "_score": score_official_link(href_abs, lbl, item_cat) + 15})
    return res


def normalize_advt_key(advt: str) -> str:
    a = re.sub(r"[\s\-_]+", "/", (advt or "").strip().lower())
    a = re.sub(r"/20(\d{2})$", r"/\1", a)
    return a


def core_exam_tokens(title: str) -> tuple[str, list[str], str]:
    t = re.sub(r"^(?:BPSC\s*Official|BSSC\s*Official|CSBC\s*Bihar\s*Police)\s*:\s*", "", title or "", flags=re.I)
    t = re.sub(r"[:(\[\|].*$", "", t)
    t = re.sub(r"\b\d{2}-\d{2}-202\d\b", " ", t)
    t = re.sub(r"\b(202\d)[\s\-–]+(?:20)?2\d\b", r"\1", t)
    stage = "form"
    full_t = title or ""
    if re.search(r"admit\s*card|hall\s*ticket|exam\s*date|exam\s*city|dummy", full_t, re.I):
        stage = "admit"
    elif re.search(r"answer\s*key|response\s*sheet|provisional\s*key|objection", full_t, re.I):
        stage = "anskey"
    elif re.search(r"\bresult\b|score\s*card|merit\s*list|cut\s*off", full_t, re.I):
        stage = "result"
    elif re.search(r"\badmission\b|entrance|counselling|deled", full_t, re.I):
        stage = "adm"
    org_m = re.search(r"\b(bpsc|bssc|csbc|bpssc|btsc|ssc|upsc|rrb|ibps|sbi|nta|rpsc|upsssc|uppsc|hssc)\b", full_t, re.I) or re.search(r"\b(bseb|bihar)\b", full_t, re.I)
    org = org_m.group(1).lower() if org_m else ""
    if org == "bseb":
        org = "bihar"
    stop = {"online", "form", "recruitment", "vacancy", "notification", "out", "apply", "start", "check", "download", "link", "eligible", "eligibility", "salary", "date", "last", "important", "regarding", "post", "posts", "various", "exam", "examination", "pdf", "new", "update", "official", "india", "the", "for", "and", "of", "in", "to", "adv", "advt", "no", "admission", "admissions", "entrance", "joint", "notice", "click", "here", "integrated", "combined", "preliminary", "competitive", "session"}
    t_norm = re.sub(r"\bd\.?\s*el\.?\s*ed\b", "deled", t.lower())
    t_norm = re.sub(r"\bb\.?\s*ed\b", "bed", t_norm)
    t_norm = re.sub(r"\bbseb\b", "bihar", t_norm)
    tokens = list(dict.fromkeys(w for w in re.findall(r"[a-z0-9]+", t_norm) if w not in stop and len(w) > 1))
    return org, tokens, stage


def canonical_exam_key(title: str, cat: str, advt_no: str = "") -> str:
    org, tokens, stage_t = core_exam_tokens(title)
    stage = stage_t
    if cat == "admit_cards":
        stage = "admit"
    elif cat == "answer_keys":
        stage = "anskey"
    elif cat == "results":
        stage = "result"
    elif cat == "admission":
        stage = "adm"
    na = normalize_advt_key(advt_no)
    if na and len(na) >= 4 and org:
        return f"advt:{org}:{na}:{stage}"
    return f"tok:{stage}:{'_'.join(tokens[:5])}"


def verify_url_live(url: str) -> bool:
    u = clean_official_url(url)
    if not u or not is_official_url(u):
        return False
    h = extract_host(u)
    if OFFICIAL_GOV_TLD_RE.search(h) or KNOWN_OFFICIAL_HOST_RE.search(h):
        # Quick HEAD/GET check to filter real 404/410 dead links while allowing WAF 403/405
        for method in ("HEAD", "GET"):
            try:
                req = urllib.request.Request(u, headers={**HEADERS, **({"Range": "bytes=0-256"} if method == "GET" else {})}, method=method)
                with urllib.request.urlopen(req, timeout=5, context=SSL_CTX) as resp:
                    return resp.status < 400
            except urllib.error.HTTPError as he:
                if he.code in (401, 403, 405, 406, 429):
                    return True
                if he.code in (404, 410):
                    return False
                return method == "HEAD"
            except Exception:
                # Some Indian NIC servers drop headless TLS HEAD even when live in browser
                return True if OFFICIAL_GOV_TLD_RE.search(h) else False
    return True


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
        # Fallback: extract date portion even if time has invalid AM/PM like "30 October 2026 | 22:50 PM"
        dt_fb = parse_last_date(s_clean, strict_only=False)
        if dt_fb:
            dt = datetime.datetime.combine(dt_fb, datetime.time(18, 0), tzinfo=IST) - datetime.timedelta(minutes=min(rank_idx, 60) * 5)
            return min(now_ms + 86400000, int(dt.timestamp() * 1000))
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
            if cat in ("scholarships", "schemes") and days_left >= -60:
                is_expired = False
            else:
                is_expired = True
        elif days_left <= 5:
            closing_soon = True

    sort_ts = parse_pub_ts(pub_date, rank_idx, undated_step_hours)
    exact_pub = bool(pub_date and not re.match(r"^(?:Active\s*Portal|Portal|Recent)$", str(pub_date).strip(), re.I))
    now_ms = int(NOW_IST.timestamp() * 1000)
    computed_new = bool(is_new) and exact_pub and (sort_ts > 0) and ((now_ms - sort_ts) <= 3 * 86400 * 1000)
    is_bihar = bool(
        cat == "bihar_special"
        or re.search(r"FastJob\s*Bihar|BiharHelp|Bihar", str(source or ""), re.I)
        or re.search(r"\bbihar\b|\bbpsc\b|\bbssc\b|\bcsbc\b|\bbpssc\b|\bbtsc\b|\bbeltron\b|\bofss\b|\bbceceb\b|\bmedhasoft\b|\bpmsonline\b|\budyami\b|\bmnssby\b|\belabharthi\b|\bkarpoori\b|\bjeevika\b|\bbseb\b|\.bihar\.gov\.in|\.bih\.nic\.in", f"{title} {url}", re.I)
    )
    clean_source = univ if univ else "Official Portal"
    clean_url = clean_official_url(url) or url
    host_dom = extract_host(clean_url)
    v_level = "govt" if OFFICIAL_GOV_TLD_RE.search(host_dom) else "official"
    clean_summary = re.sub(r"\s+", " ", re.sub(r"\b(?:biharhelp\.in|biharhelp|freejobalert\.com|freejobalert|sarkariresult\.com|sarkariresult|fastjobsearchers|indgovtjobs)\b", "", re.sub(r"The\s+post\s+.*?appeared\s+first\s+on.*$", "", summary or "", flags=re.I), flags=re.I)).strip()
    um = extract_univ_meta(title, u_hint) if cat == "universities" else None
    return {
        "id": item_id,
        "title": title,
        "category": cat,
        "url": clean_url,
        "applyUrl": clean_url,
        "officialUrl": derive_official_site(clean_url),
        "notifUrl": clean_url if re.search(r"\.pdf(\?|$)", clean_url, re.I) else "",
        "officialDomain": host_dom,
        "verified": True,
        "verifiedLevel": v_level,
        "source": clean_source,
        "isBihar": is_bihar,
        "univ": univ,
        "summary": clean_summary,
        "lastDate": final_date,
        "daysLeft": days_left,
        "closingSoon": closing_soon,
        "isExpired": is_expired,
        "pubDate": pub_date,
        "exactPub": exact_pub,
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
    endpoints = [
        (f"https://biharhelp.in/wp-json/wp/v2/posts?per_page={limit}&_fields=id,date,link,title,excerpt", "forms"),
        ("https://biharhelp.in/wp-json/wp/v2/posts?categories=10&per_page=12&_fields=id,date,link,title,excerpt", "scholarships"),
        ("https://biharhelp.in/wp-json/wp/v2/posts?categories=5674&per_page=15&_fields=id,date,link,title,excerpt", "schemes"),
    ]
    items = []
    seen_ids = set()
    for ep_url, def_cat in endpoints:
        raw = fetch_text(ep_url)
        if not raw:
            continue
        try:
            posts = json.loads(raw)
            for p in posts:
                pid = p.get("id")
                if not pid or pid in seen_ids:
                    continue
                title = clean_text(p.get("title", {}).get("rendered", ""))
                link = (p.get("link") or "").strip()
                if not title or not link or re.search(r"demanding\s*skills|best\s*laptop|smartphone|recharge\s*plan|share\s*price|gold\s*rate|petrol", title, re.I):
                    continue
                seen_ids.add(pid)
                desc = clean_text(p.get("excerpt", {}).get("rendered", ""))
                if len(desc) > 190:
                    desc = desc[:187] + "..."
                pub = ""
                raw_iso = p.get("date") or ""
                try:
                    pub = datetime.datetime.fromisoformat(raw_iso[:19]).strftime("%d %b %Y, %I:%M %p")
                except Exception:
                    pass
                it_obj = make_feed_item(f"bh-{pid}", title, classify_title(title, def_cat), link, "BiharHelp", "", pub, len(items) < 6, "", desc)
                if raw_iso:
                    it_obj["sortTs"] = parse_pub_ts(raw_iso)
                items.append(it_obj)
        except Exception:
            pass
    return items


def parse_freejobalert(limit: int = 55) -> list[dict]:
    items = []
    seen_u = set()

    # 1. HTML structured recruitment / admit / result / Bihar tables (much deeper than RSS)
    fja_pages = [
        ("https://www.freejobalert.com/bihar-government-jobs/", "forms"),
        ("https://www.freejobalert.com/latest-notifications/", "forms"),
        ("https://www.freejobalert.com/admit-card/", "admit_cards"),
        ("https://www.freejobalert.com/exam-results/", "results"),
    ]
    for pg_url, def_cat in fja_pages:
        html = fetch_text(pg_url, timeout=12)
        if not html:
            continue
        for row_m in re.finditer(r"<tr[^>]*class=[\"'][^\"']*lattr[^\"']*[\"'][^>]*>([\s\S]*?)</tr>", html, re.I):
            row = row_m.group(1)
            link_m = re.search(r'<a[^>]+href="(https://www\.freejobalert\.com/[^"]+)"[^>]*>([\s\S]*?)</a>', row, re.I)
            if not link_m:
                continue
            href = link_m.group(1).strip()
            if href in seen_u or re.search(r"/feed/?$|\.(?:png|jpg|pdf)$", href, re.I):
                continue
            org_m = re.search(r'class=["\'][^"\']*latcr[^"\']*["\'][^>]*>([\s\S]*?)</td>', row, re.I)
            post_m = re.search(r'class=["\'][^"\']*latceb[^"\']*["\'][^>]*>([\s\S]*?)</td>', row, re.I)
            ld_m = re.search(r'class=["\'][^"\']*latclb[^"\']*["\'][^>]*>([\s\S]*?)</td>', row, re.I)
            dt_m = re.search(r'class=["\'][^"\']*latcpb[^"\']*["\'][^>]*>([\s\S]*?)</td>', row, re.I)
            org = clean_text(org_m.group(1)) if org_m else ""
            post = clean_text(post_m.group(1)) if post_m else ""
            a_txt = clean_text(link_m.group(2))
            if org and post:
                title = f"{org} {post}" if org.lower() not in post.lower() else post
            elif not re.match(r"^(?:Get\s*Details|Click\s*Here|Apply)$", a_txt, re.I):
                title = a_txt
            else:
                title = post or org
            title = re.sub(r"\s+", " ", title).strip(" -|:")
            if len(title) < 10:
                continue
            if re.search(r"\b202[0-4]\b", title) and not re.search(r"\b202[5-7]\b", title):
                continue
            seen_u.add(href)
            ld_txt = clean_text(ld_m.group(1)) if ld_m else ""
            pub_txt = clean_text(dt_m.group(1)) if dt_m else ""
            idx = len(items)
            items.append(make_feed_item(
                "fja-" + stable_hash(href),
                title[:160],
                classify_title(title, def_cat),
                href,
                "FreeJobAlert",
                f"Last Date: {ld_txt}" if ld_txt else "",
                pub_txt,
                idx < 8,
                rank_idx=idx,
                undated_step_hours=4.0,
            ))
            if len(items) >= limit:
                return items

    # 2. RSS Feed supplement
    xml_str = fetch_text("https://www.freejobalert.com/feed/")
    if xml_str:
        try:
            root = ET.fromstring(xml_str)
            for idx, it in enumerate(root.findall("./channel/item")):
                title = clean_text(it.findtext("title", ""))
                link = (it.findtext("link", "") or "").strip()
                if not title or not link or link in seen_u:
                    continue
                seen_u.add(link)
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
                if len(items) >= limit + 15:
                    break
        except Exception:
            pass
    return items


def parse_sarkari_cm(limit: int = 75) -> list[dict]:
    """Fetch authentic job/admit/result updates from sarkariresult.com.cm (WP-JSON + category pages)."""
    items = []
    seen = set()

    # 1. WordPress JSON API (dated, structured posts)
    raw = fetch_text("https://sarkariresult.com.cm/wp-json/wp/v2/posts?per_page=40&_fields=id,date,link,title,excerpt", timeout=12)
    if raw:
        try:
            for p in json.loads(raw):
                title = clean_text(p.get("title", {}).get("rendered", ""))
                link = (p.get("link") or "").strip()
                if not title or len(title) < 10 or not link or link in seen:
                    continue
                if re.search(r"walkthrough|app\s*download|android\s*app|syllabus\s*only", title, re.I):
                    continue
                if re.search(r"syllabus|question\s*paper", title, re.I):
                    continue
                seen.add(link)
                desc = clean_text(p.get("excerpt", {}).get("rendered", ""))[:180]
                raw_iso = p.get("date") or ""
                pub = ""
                try:
                    pub = datetime.datetime.fromisoformat(raw_iso[:19]).strftime("%d %b %Y, %I:%M %p")
                except Exception:
                    pass
                obj = make_feed_item("srcm-" + stable_hash(link), title[:160], classify_title(title, "forms"), link, "SarkariResult CM", "", pub, len(items) < 8, "", desc)
                if raw_iso:
                    obj["sortTs"] = parse_pub_ts(raw_iso)
                items.append(obj)
                if len(items) >= limit:
                    return items
        except Exception:
            pass

    # 2. Category HTML listings (/latest-jobs/, /admit-card/, /result/, /answer-key/, /admission/)
    skip_cm = re.compile(r"/(?:latest-jobs|admit-card|result|answer-key|admission|syllabus|privacy-policy|disclaimer|contact-us|about-us)/?$|\.(?:png|jpg|webp|css|js)$", re.I)
    for pg_url, def_cat, cap in [
        ("https://sarkariresult.com.cm/latest-jobs/", "forms", 25),
        ("https://sarkariresult.com.cm/admit-card/", "admit_cards", 15),
        ("https://sarkariresult.com.cm/result/", "results", 15),
        ("https://sarkariresult.com.cm/answer-key/", "answer_keys", 10),
        ("https://sarkariresult.com.cm/admission/", "admission", 10),
    ]:
        html = fetch_text(pg_url, timeout=12)
        if not html:
            continue
        added_here = 0
        for link, raw_t in re.findall(r'<a[^>]+href="(https?://sarkariresult\.com\.cm/[^"]+)"[^>]*>([\s\S]*?)</a>', html, re.I):
            link = link.strip()
            if skip_cm.search(link) or link in seen or "/wp-" in link or "/category/" in link or "/tag/" in link:
                continue
            t = clean_text(raw_t)
            if len(t) < 12 or re.search(r"^(?:Home|Next|Prev|Read\s*More|Latest\s*Jobs|Admit\s*Card|Result)$", t, re.I):
                continue
            seen.add(link)
            idx = len(items)
            items.append(make_feed_item("srcm-" + stable_hash(link), t[:160], classify_title(t, def_cat), link, "SarkariResult CM", "", "", idx < 6, rank_idx=idx, undated_step_hours=5.0))
            added_here += 1
            if added_here >= cap or len(items) >= limit:
                break
        if len(items) >= limit:
            break
    return items


def parse_biharjobportal(limit: int = 50) -> list[dict]:
    """Fetch Bihar vacancies, results, merit lists, scholarships & university notices from biharjobportal.com."""
    items = []
    seen = set()

    raw = fetch_text("https://www.biharjobportal.com/wp-json/wp/v2/posts?per_page=45&_fields=id,date,link,title,excerpt", timeout=12)
    if raw:
        try:
            for p in json.loads(raw):
                title = clean_text(p.get("title", {}).get("rendered", ""))
                link = (p.get("link") or "").strip()
                if not title or len(title) < 10 or not link or link in seen:
                    continue
                if re.search(r"walkthrough|app\s*download|android\s*app|syllabus\s*only", title, re.I):
                    continue
                if re.search(r"recharge|share\s*price|gold\s*rate|laptop\s*yojana\s*fake|best\s*phone", title, re.I):
                    continue
                seen.add(link)
                desc = clean_text(p.get("excerpt", {}).get("rendered", ""))[:180]
                raw_iso = p.get("date") or ""
                pub = ""
                try:
                    pub = datetime.datetime.fromisoformat(raw_iso[:19]).strftime("%d %b %Y, %I:%M %p")
                except Exception:
                    pass
                obj = make_feed_item("bjp-" + stable_hash(link), title[:160], classify_title(title, "forms"), link, "BiharJobPortal", "", pub, len(items) < 8, "", desc)
                obj["isBihar"] = True
                if raw_iso:
                    obj["sortTs"] = parse_pub_ts(raw_iso)
                items.append(obj)
                if len(items) >= limit:
                    return items
        except Exception:
            pass

    html = fetch_text("https://www.biharjobportal.com/", timeout=12)
    if html:
        for link, raw_t in re.findall(r'<a[^>]+href="(https?://(?:www\.)?biharjobportal\.com/[^"]+)"[^>]*>([\s\S]*?)</a>', html, re.I):
            link = link.strip()
            if link in seen or re.search(r"/category/|/tag/|/wp-|contact|privacy|disclaimer|about-us|/?$", link, re.I):
                continue
            t = clean_text(raw_t)
            if len(t) < 14:
                continue
            seen.add(link)
            idx = len(items)
            obj = make_feed_item("bjp-" + stable_hash(link), t[:160], classify_title(t, "forms"), link, "BiharJobPortal", "", "", idx < 6, rank_idx=idx, undated_step_hours=5.0)
            obj["isBihar"] = True
            items.append(obj)
            if len(items) >= limit:
                break
    return items


def parse_rojgarresult(limit: int = 40) -> list[dict]:
    """Fetch Central & State jobs, admit cards, results from rojgarresult.com."""
    items = []
    seen = set()
    raw = fetch_text("https://www.rojgarresult.com/wp-json/wp/v2/posts?per_page=35&_fields=id,date,link,title,excerpt", timeout=12)
    if raw:
        try:
            for p in json.loads(raw):
                title = clean_text(p.get("title", {}).get("rendered", ""))
                link = (p.get("link") or "").strip()
                if not title or len(title) < 10 or not link or link in seen:
                    continue
                if re.search(r"walkthrough|app\s*download|android\s*app|syllabus\s*only", title, re.I):
                    continue
                seen.add(link)
                desc = clean_text(p.get("excerpt", {}).get("rendered", ""))[:180]
                raw_iso = p.get("date") or ""
                pub = ""
                try:
                    pub = datetime.datetime.fromisoformat(raw_iso[:19]).strftime("%d %b %Y, %I:%M %p")
                except Exception:
                    pass
                obj = make_feed_item("rr-" + stable_hash(link), title[:160], classify_title(title, "forms"), link, "RojgarResult", "", pub, len(items) < 6, "", desc)
                if raw_iso:
                    obj["sortTs"] = parse_pub_ts(raw_iso)
                items.append(obj)
                if len(items) >= limit:
                    return items
        except Exception:
            pass
    html = fetch_text("https://www.rojgarresult.com/", timeout=12)
    if html:
        for link, raw_t in re.findall(r'<li[^>]*>\s*<a[^>]+href="(https?://(?:www\.)?rojgarresult\.com/[^"]+)"[^>]*>([\s\S]*?)</a>', html, re.I):
            link = link.strip()
            if link in seen or re.search(r"/(?:latest-jobs|admit-card|result|answer-key|syllabus|contact|privacy)/?$", link, re.I):
                continue
            t = clean_text(raw_t)
            if len(t) < 12 or re.search(r"walkthrough|app\s*download|android\s*app", t, re.I):
                continue
            seen.add(link)
            idx = len(items)
            items.append(make_feed_item("rr-" + stable_hash(link), t[:160], classify_title(t, "forms"), link, "RojgarResult", "", "", idx < 5, rank_idx=idx, undated_step_hours=5.0))
            if len(items) >= limit:
                break
    return items


def parse_resultbharat(limit: int = 35) -> list[dict]:
    """Fetch All-India & State job/admit/result postings from resultbharat.com."""
    items = []
    seen = set()
    html = fetch_text("https://www.resultbharat.com/", timeout=12)
    if not html:
        return items
    for link, raw_t in re.findall(r'<a[^>]+href="(https?://(?:www\.)?resultbharat\.com/[^"]+\.html)"[^>]*>([\s\S]*?)</a>', html, re.I):
        link = link.strip()
        if link in seen or re.search(r"index\.html|privacy|contact|about|disclaimer", link, re.I):
            continue
        t = clean_text(raw_t)
        if len(t) < 12 or re.search(r"202[0-4]\b", t) and not re.search(r"202[5-7]\b", t):
            continue
        seen.add(link)
        idx = len(items)
        items.append(make_feed_item("rb-" + stable_hash(link), t[:160], classify_title(t, "forms"), link, "ResultBharat", "", "", idx < 5, rank_idx=idx, undated_step_hours=6.0))
        if len(items) >= limit:
            break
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


def parse_direct_official_govt() -> list[dict]:
    """Direct Tier-1 official government notice boards (BPSC, BSSC, CSBC) without aggregator hop."""
    items: list[dict] = []

    # 1. BPSC Official (https://bpsc.bihar.gov.in/)
    bpsc_h = fetch_text("https://bpsc.bihar.gov.in/", timeout=12)
    if bpsc_h:
        seen_bpsc = set()
        for idx, (href, raw_t) in enumerate(re.findall(r'<a[^>]+href="([^"]*Notices[^"]*\.pdf)"[^>]*>([\s\S]*?)</a>', bpsc_h, re.I)):
            txt = clean_text(raw_t)
            if len(txt) < 10:
                continue
            if not href.startswith("http"):
                href = "https://bpsc.bihar.gov.in/" + href.lstrip("/")
            if href in seen_bpsc:
                continue
            seen_bpsc.add(href)
            pub_str = ""
            m_dt = re.search(r"BPSC-(202\d)(\d{2})(\d{2})", href)
            if m_dt:
                pub_str = f"{m_dt.group(3)}-{m_dt.group(2)}-{m_dt.group(1)}"
            cat = classify_title(txt, "forms")
            apply_u = "https://bpsconline.bihar.gov.in/" if re.search(r"apply|online\s*application|registration|otr", txt, re.I) else href
            it = make_feed_item("bpsc-" + stable_hash(href), f"BPSC Official: {txt}", cat, apply_u, "BPSC Bihar", "", pub_str, len(seen_bpsc) <= 5, "", "Official BPSC Bihar commission notice verified directly from bpsc.bihar.gov.in.", "", idx, 8.0)
            it["officialUrl"] = "https://bpsc.bihar.gov.in/"
            it["applyUrl"] = apply_u
            it["notifUrl"] = href
            it["officialDomain"] = "bpsc.bihar.gov.in"
            it["verifiedLevel"] = "govt"
            items.append(it)
            if len(seen_bpsc) >= 12:
                break

    # 2. BSSC Official (https://bssc.bihar.gov.in/NoticeBoard.htm)
    bssc_h = fetch_text("https://bssc.bihar.gov.in/NoticeBoard.htm", timeout=12)
    if bssc_h:
        seen_bssc = set()
        for idx, tr in enumerate(re.findall(r"<tr[^>]*>([\s\S]*?)</tr>", bssc_h, re.I)):
            m_a = re.search(r'<a[^>]+href="([^"]+)"[^>]*>([\s\S]*?)</a>', tr, re.I)
            if not m_a:
                continue
            href = m_a.group(1).strip()
            tr_txt = clean_text(tr)
            if len(tr_txt) < 12:
                continue
            if not href.startswith("http"):
                href = "https://bssc.bihar.gov.in/" + href.lstrip("/")
            if not is_official_url(href) or href in seen_bssc:
                continue
            seen_bssc.add(href)
            m_d = re.search(r"\b(\d{2}-\d{2}-202\d)\b", tr_txt)
            pub_str = m_d.group(1) if m_d else ""
            cat = classify_title(tr_txt, "forms")
            it = make_feed_item("bssc-of-" + stable_hash(href), f"BSSC Official: {tr_txt[:150]}", cat, href, "BSSC Bihar", "", pub_str, len(seen_bssc) <= 5, "", "Official BSSC Bihar notice verified directly from bssc.bihar.gov.in.", "", idx, 8.0)
            it["officialUrl"] = "https://bssc.bihar.gov.in/"
            it["applyUrl"] = href
            it["notifUrl"] = href if href.lower().endswith(".pdf") else ""
            it["officialDomain"] = "bssc.bihar.gov.in"
            it["verifiedLevel"] = "govt"
            items.append(it)
            if len(seen_bssc) >= 12:
                break

    # 3. CSBC Official (https://csbc.bihar.gov.in/)
    csbc_h = fetch_text("https://csbc.bihar.gov.in/", timeout=12)
    if csbc_h:
        seen_csbc = set()
        for idx, (href, raw_t) in enumerate(re.findall(r'<a[^>]+href="([^"]*Advt/[^"]*\.pdf)"[^>]*>([\s\S]*?)</a>', csbc_h, re.I)):
            txt = clean_text(raw_t)
            if len(txt) < 12:
                continue
            if not href.startswith("http"):
                href = "https://csbc.bihar.gov.in/" + href.lstrip("/")
            if href in seen_csbc:
                continue
            seen_csbc.add(href)
            m_d = re.search(r"(\d{2}-\d{2}-202\d)", href)
            pub_str = m_d.group(1) if m_d else ""
            cat = classify_title(txt, "forms")
            it = make_feed_item("csbc-" + stable_hash(href), f"CSBC Bihar Police: {txt[:150]}", cat, href, "CSBC Bihar Police", "", pub_str, len(seen_csbc) <= 4, "", "Official Bihar Police CSBC notice verified directly from csbc.bihar.gov.in.", "", idx, 10.0)
            it["officialUrl"] = "https://csbc.bihar.gov.in/"
            it["applyUrl"] = href
            it["notifUrl"] = href
            it["officialDomain"] = "csbc.bihar.gov.in"
            it["verifiedLevel"] = "govt"
            items.append(it)
            if len(seen_csbc) >= 8:
                break

    # 4. BPSSC Official (https://bpssc.bihar.gov.in/)
    bpssc_h = fetch_text("https://bpssc.bihar.gov.in/", timeout=12)
    if bpssc_h:
        seen_bpssc = set()
        for idx, (href, raw_t) in enumerate(re.findall(r'<a[^>]+href="([^"]*Notices[^"]*\.pdf)"[^>]*>([\s\S]*?)</a>', bpssc_h, re.I)):
            txt = clean_text(raw_t)
            if len(txt) < 12:
                continue
            if not href.startswith("http"):
                href = "https://bpssc.bihar.gov.in/" + href.lstrip("/")
            if href in seen_bpssc:
                continue
            seen_bpssc.add(href)
            cat = classify_title(txt, "forms")
            apply_u = "https://apply-bpssc.com/" if re.search(r"apply|online\s*application|registration", txt, re.I) else href
            it = make_feed_item("bpssc-" + stable_hash(href), f"BPSSC Official: {txt[:150]}", cat, apply_u, "BPSSC Bihar", "", "", len(seen_bpssc) <= 4, "", "Official Bihar Police SI / Sub-Ordinate Services notice verified directly from bpssc.bihar.gov.in.", "", idx, 10.0)
            it["officialUrl"] = "https://bpssc.bihar.gov.in/"
            it["applyUrl"] = apply_u
            it["notifUrl"] = href
            it["officialDomain"] = "bpssc.bihar.gov.in"
            it["verifiedLevel"] = "govt"
            items.append(it)
            if len(seen_bpssc) >= 8:
                break

    # 5. BTSC Official (https://btsc.bihar.gov.in/)
    btsc_h = fetch_text("https://btsc.bihar.gov.in/", timeout=12)
    if btsc_h:
        seen_btsc = set()
        for idx, (href, raw_t) in enumerate(re.findall(r'<a[^>]+href="(/node/\d+|[^"]*\.pdf)"[^>]*>([\s\S]*?)</a>', btsc_h, re.I)):
            txt = clean_text(raw_t)
            if len(txt) < 12:
                continue
            if not href.startswith("http"):
                href = "https://btsc.bihar.gov.in/" + href.lstrip("/")
            if href in seen_btsc:
                continue
            seen_btsc.add(href)
            cat = classify_title(txt, "forms")
            it = make_feed_item("btsc-" + stable_hash(href), f"BTSC Official: {txt[:150]}", cat, href, "BTSC Bihar", "", "", len(seen_btsc) <= 5, "", "Official Bihar Technical Service Commission (BTSC) notice verified directly from btsc.bihar.gov.in.", "", idx, 10.0)
            it["officialUrl"] = "https://btsc.bihar.gov.in/"
            it["applyUrl"] = href
            it["notifUrl"] = href if href.lower().endswith(".pdf") else ""
            it["officialDomain"] = "btsc.bihar.gov.in"
            it["verifiedLevel"] = "govt"
            items.append(it)
            if len(seen_btsc) >= 8:
                break

    # 6. BCECEB Official (https://bceceboard.bihar.gov.in/NoticeBoard.php)
    bce_h = fetch_text("https://bceceboard.bihar.gov.in/NoticeBoard.php", timeout=12)
    if bce_h:
        seen_bce = set()
        for idx, (href, raw_t) in enumerate(re.findall(r'<a[^>]+href="([^"]*\.pdf[^"]*)"[^>]*>([\s\S]*?)</a>', bce_h, re.I)):
            txt = clean_text(raw_t)
            if len(txt) < 12 or re.search(r"202[0-4]\b", txt) and not re.search(r"202[5-7]\b", txt):
                continue
            full_u = urllib.parse.urljoin("https://bceceboard.bihar.gov.in/", href.strip())
            if full_u in seen_bce or not is_official_url(full_u):
                continue
            seen_bce.add(full_u)
            m_d = re.search(r"Dated\s*([0-9]{2}\.[0-9]{2}\.202\d)", txt, re.I)
            pub_str = m_d.group(1).replace(".", "-") if m_d else ""
            cat = classify_title(txt, "admission")
            it = make_feed_item("bceceb-" + stable_hash(full_u), f"BCECEB Official: {txt[:150]}", cat, full_u, "BCECEB Bihar", "", pub_str, len(seen_bce) <= 4, "", "Official BCECEB Bihar notice verified directly from bceceboard.bihar.gov.in.", "", idx, 10.0)
            it["officialUrl"] = "https://bceceboard.bihar.gov.in/"
            it["applyUrl"] = full_u
            it["notifUrl"] = full_u
            it["officialDomain"] = "bceceboard.bihar.gov.in"
            it["verifiedLevel"] = "govt"
            items.append(it)
            if len(seen_bce) >= 10:
                break

    # 7. State Health Society Bihar (https://shs.bihar.gov.in/)
    shs_h = fetch_text("https://shs.bihar.gov.in/", timeout=12)
    if shs_h:
        seen_shs = set()
        for idx, (href, raw_t) in enumerate(re.findall(r'<a[^>]+href="([^"]*notice_board[^"]*\.pdf[^"]*)"[^>]*>([\s\S]*?)</a>', shs_h, re.I)):
            txt = clean_text(raw_t)
            if len(txt) < 12:
                continue
            full_u = urllib.parse.urljoin("https://shs.bihar.gov.in/", href.strip())
            if full_u in seen_shs:
                continue
            seen_shs.add(full_u)
            m_d = re.search(r"DATED\s*([0-9]{2}\.[0-9]{2}\.202\d)", txt, re.I)
            pub_str = m_d.group(1).replace(".", "-") if m_d else ""
            cat = classify_title(txt, "forms")
            it = make_feed_item("shs-" + stable_hash(full_u), f"SHS Bihar Official: {txt[:150]}", cat, full_u, "SHS Bihar", "", pub_str, len(seen_shs) <= 4, "", "Official State Health Society Bihar notice verified directly from shs.bihar.gov.in.", "", idx, 10.0)
            it["officialUrl"] = "https://shs.bihar.gov.in/"
            it["applyUrl"] = full_u
            it["notifUrl"] = full_u
            it["officialDomain"] = "shs.bihar.gov.in"
            it["verifiedLevel"] = "govt"
            items.append(it)
            if len(seen_shs) >= 8:
                break

    # 8. RRB Official Indian Railways CEN Notice Portal
    rrb_h = fetch_text("https://rrb.indianrailways.gov.in/chandigarh", timeout=12)
    if rrb_h:
        seen_rrb = set()
        for idx, (href, raw_t) in enumerate(re.findall(r'<a[^>]+href="([^"]*(?:uploads|CEN|pdf|getdata)[^"]*)"[^>]*>([\s\S]*?)</a>', rrb_h, re.I)):
            txt = clean_text(raw_t)
            if len(txt) < 12 or re.search(r"^(?:Indicative Notice|Exam Schedule|Document Verification|E-Call Letters)$", txt, re.I):
                continue
            full_u = urllib.parse.urljoin("https://rrb.indianrailways.gov.in/", href.strip())
            if full_u in seen_rrb or not is_official_url(full_u):
                continue
            seen_rrb.add(full_u)
            it = make_feed_item("rrb-" + stable_hash(full_u), f"RRB Railway Official: {txt[:150]}", classify_title(txt, "forms"), full_u, "RRB Indian Railways", "", "", len(seen_rrb) <= 3, "", "Official Railway Recruitment Board notice from rrb.indianrailways.gov.in.", "", idx, 12.0)
            it["officialUrl"] = "https://rrb.indianrailways.gov.in/chandigarh"
            it["applyUrl"] = "https://www.rrbapply.gov.in/"
            it["notifUrl"] = full_u if full_u.lower().endswith(".pdf") else ""
            it["officialDomain"] = "rrb.indianrailways.gov.in"
            it["verifiedLevel"] = "govt"
            items.append(it)
            if len(seen_rrb) >= 6:
                break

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

    # 4-12. Direct HTML PDF/Notice Scrapers for ALL Reachable Bihar Universities
    direct_univ_sites = [
        {
            "key": "brabu",
            "univ": "BRABU Muzaffarpur",
            "prefix": "BRABU",
            "page": "https://brabu.ac.in/",
            "base": "https://brabu.ac.in/",
            "href_re": r'(?:uploads/homeevent|Img/|result\.braburesults\.com)',
            "skip_re": r'Act\s*1976|Glance|PSO|2021|2022',
            "summary": "Babasaheb Bhimrao Ambedkar Bihar University (BRABU) Muzaffarpur official notice / result portal.",
            "timeout": 12,
        },
        {
            "key": "vksu",
            "univ": "VKSU Ara",
            "prefix": "VKSU Ara",
            "page": "https://vksu.ac.in/",
            "base": "https://vksu.ac.in/",
            "href_re": r'(?:admin\.vksu\.ac\.in/uploads|vksuexams\.com|\.pdf)',
            "skip_re": r'NIRF|NAAC|AQAR|SSR|Ordinance',
            "summary": "Veer Kunwar Singh University (VKSU) Ara official notification / student exam portal.",
            "timeout": 12,
        },
        {
            "key": "purneau",
            "univ": "Purnea University",
            "prefix": "Purnea Univ",
            "page": "https://www.purneau.ac.in/",
            "base": "https://purneau.ac.in/",
            "href_re": r'(?:public/files/.*\.pdf|pages/(?:exam|admission|pg-exam|ug-exam))',
            "skip_re": r'NIRF|NAAC|Holiday|Tender',
            "summary": "Purnea University Bihar official examination, form & admission portal.",
            "timeout": 12,
        },
        {
            "key": "munger",
            "univ": "Munger University",
            "prefix": "Munger Univ",
            "page": "https://www.mungeruniversity.ac.in/",
            "base": "https://mungeruniversity.ac.in/",
            "href_re": r'images/document/.*\.pdf',
            "skip_re": r'Syllabus|Act|Holiday|Tender|Rules',
            "summary": "Munger University Bihar official examination / admission / scrutiny notice PDF.",
            "timeout": 20,
        },
        {
            "key": "aku",
            "univ": "AKU Patna",
            "prefix": "AKU Patna",
            "page": "https://akubihar.ac.in/EN/Default.aspx",
            "base": "https://akubihar.ac.in/",
            "href_re": r'(?:assets/docs/|News_Events/Docs/).*\.pdf',
            "skip_re": r'Holiday|Tender|Minutes',
            "summary": "Aryabhatta Knowledge University (AKU) Patna official academic / exam / PhD notice.",
            "timeout": 12,
        },
        {
            "key": "basu",
            "univ": "BASU Patna",
            "prefix": "BASU Patna",
            "page": "https://basu.org.in/",
            "base": "https://basu.org.in/",
            "href_re": r'wp-content/uploads/202[5-7]/.*\.pdf',
            "skip_re": r'202[0-3]|Tender|Newsletter',
            "summary": "Bihar Animal Sciences University (BASU) Patna official notice / prospectus.",
            "timeout": 12,
        },
        {
            "key": "cusb",
            "univ": "CUSB Gaya",
            "prefix": "CUSB Gaya",
            "page": "https://www.cusb.ac.in/",
            "base": "https://www.cusb.ac.in/",
            "href_re": r'(?:images/202[5-7]/.*\.pdf|view=article&(?:amp;)?id=\d+:(?:admission|recruitment|exam|result))',
            "skip_re": r'Tender|Holiday',
            "summary": "Central University of South Bihar (CUSB) Gaya admission, PhD & recruitment update.",
            "timeout": 12,
        },
        {
            "key": "mgcub",
            "univ": "MGCUB Motihari",
            "prefix": "MGCUB",
            "page": "https://mgcub.ac.in/",
            "base": "https://mgcub.ac.in/",
            "href_re": r'storage/content_files/.*\.pdf',
            "skip_re": r'Newsletter|Tender|Annual\s*Report',
            "summary": "Mahatma Gandhi Central University (MGCUB) Motihari official admission & faculty notice.",
            "timeout": 12,
        },
        {
            "key": "cnlu",
            "univ": "CNLU Patna",
            "prefix": "CNLU Patna",
            "page": "https://cnlu.ac.in/",
            "base": "https://cnlu.ac.in/",
            "href_re": r'wp-content/uploads/202[5-7]/.*\.pdf',
            "skip_re": r'Tender|Holiday',
            "summary": "Chanakya National Law University (CNLU) Patna examination & result notice.",
            "timeout": 12,
        },
    ]

    for cfg in direct_univ_sites:
        uh = fetch_text(cfg["page"], timeout=cfg["timeout"])
        if not uh:
            continue
        seen_u = set()
        href_pat = re.compile(cfg["href_re"], re.I)
        skip_pat = re.compile(cfg["skip_re"], re.I)
        for href, raw_t in re.findall(r'<a[^>]+href="([^"]{1,350})"[^>]{0,200}>((?:(?!</a>)[\s\S]){1,350}?)</a>', uh, re.I):
            raw_href = href.strip()
            if not href_pat.search(raw_href):
                continue
            txt = clean_text(raw_t)
            if len(txt) < 10 or skip_pat.search(txt):
                continue
            full_u = urllib.parse.urljoin(cfg["base"], raw_href).replace(" ", "%20")
            if full_u in seen_u:
                continue
            seen_u.add(full_u)
            m_dt = re.search(r"(\d{1,2}[-/.]\d{1,2}[-/.]202\d)", txt)
            pub_str = m_dt.group(1).replace("/", "-").replace(".", "-") if m_dt else ""
            idx_u = len(seen_u)
            items.append(make_feed_item(
                f"{cfg['key']}-" + stable_hash(full_u),
                f"{cfg['prefix']}: {txt[:140]}",
                "universities",
                full_u,
                cfg["univ"],
                "",
                pub_str,
                idx_u <= 2,
                cfg["univ"],
                cfg["summary"],
                "",
                idx_u,
                16.0,
            ))
            if len(seen_u) >= 6:
                break

    # 13-19. Official Portals for WAF/JS Bihar Universities (paired with aggregator auto-routing)
    curated_univ_portals = [
        ("lnmu", "LNMU Darbhanga: Official Portal, Result, Admit Card & Exam Form Notice Board", "https://www.lnmu.ac.in/", "LNMU Darbhanga", "Lalit Narayan Mithila University (LNMU) Darbhanga UG/PG Admission, Admit Card & Result Portal."),
        ("tmbu", "TMBU Bhagalpur: Official Examination, Result & Admission Notification Portal", "https://tmbuniv.ac.in/", "TMBU Bhagalpur", "Tilka Manjhi Bhagalpur University (TMBU) Bhagalpur UG/PG Admission, Exam Form & Result Portal."),
        ("bnmu", "BNMU Madhepura: UMIS Student Portal, Result, Admit Card & Exam Notice Board", "https://bnmu.ac.in/", "BNMU Madhepura", "Bhupendra Narayan Mandal University (BNMU) Madhepura UMIS Admission, Exam & Result Portal."),
        ("jpu", "JP University Chapra: Official Examination, Result & UG/PG Admission Portal", "https://jpv.ac.in/", "JP University Chapra", "Jai Prakash University (JPU) Chapra UG/PG Registration, Exam Form & Result Portal."),
        ("nou", "Nalanda Open University (NOU): Admission, Exam Schedule & Result Portal", "https://nou.ac.in/", "Nalanda Open University", "Nalanda Open University (NOU) Patna Distance UG/PG/Certificate Admission & Result Portal."),
        ("beu", "Bihar Engineering University (BEU): B.Tech / M.Tech Exam Notice & Result Portal", "https://beu-bih.ac.in/", "BEU Patna", "Bihar Engineering University (BEU) Patna Engineering Semester Exam Notice & Result Portal."),
        ("ksdsu", "KSDSU Darbhanga: Sanskrit University Examination & Admission Notice Portal", "https://ksdsu.edu.in/", "KSDSU Darbhanga", "Kameshwar Singh Darbhanga Sanskrit University (KSDSU) Official Portal & Notifications."),
    ]
    for cid, ctitle, curl, cuniv, csum in curated_univ_portals:
        items.append(make_feed_item(
            f"{cid}-portal",
            ctitle,
            "universities",
            curl,
            cuniv,
            "",
            "Active Portal",
            False,
            cuniv,
            csum,
            "UG & PG",
        ))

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


def make_post_slug(title: str, item_id: str = "", used: set[str] | None = None) -> str:
    s = re.sub(r"^(?:BPSC\s*Official|BSSC\s*Official|BPSSC\s*Official|BTSC\s*Official)\s*:\s*", "", str(title or ""), flags=re.I)
    s = re.sub(r"\|\s*Last\s*Date.*$", "", s, flags=re.I)
    s = re.sub(r"\[[^\]]+\]", " ", s)
    s = s.replace("&", " and ").lower()
    s = re.sub(r"[^a-z0-9]+", "-", s).strip("-")
    if len(s) > 72:
        cut = s[:72]
        if "-" in cut and s[72:73] not in ("", "-"):
            cut = cut.rsplit("-", 1)[0]
        s = cut.strip("-")
    if len(s) < 6:
        tail = re.sub(r"[^a-z0-9]+", "-", str(item_id or "update").lower()).strip("-")
        s = f"post-{tail}" if tail else "sargam-update"
    if used is not None:
        base = s
        n = 2
        while s in used:
            s = f"{base}-{n}"
            n += 1
        used.add(s)
    return s


def clean_short_info(raw: str, title: str = "", cat: str = "forms", official_domain: str = "", last_date: str = "", total_post: str = "", advt_no: str = "") -> str:
    txt = re.sub(r"\s+", " ", str(raw or "")).strip()
    txt = re.sub(r"^(?:Short\s*Information|Post\s*(?:Name|Brief)\s*:?)\s*[:\-–]*\s*", "", txt, flags=re.I).strip()
    txt = re.sub(r"(?:WWW\.SARKARIRESULT\.[A-Z]+|Sarkari\s*Result(?:\.com)?|BiharHelp\.in|FreeJobAlert\.com|FastJobSearchers\.com)", "", txt, flags=re.I).strip()
    txt = re.sub(r"\s{2,}", " ", txt).strip(" ,;:-")
    # Remove trailing ellipsis or cut-off tail if source itself ended mid-word
    if txt.endswith("...") or txt.endswith("…"):
        without_ell = txt.rstrip(".… ").strip()
        last_sent = max(without_ell.rfind("."), without_ell.rfind("।"))
        if last_sent >= 80:
            txt = without_ell[: last_sent + 1].strip()
        else:
            words = without_ell.rsplit(" ", 1)[0].strip(" ,;:-")
            txt = (words + ".") if len(words) > 40 else ""
    if len(txt) > 680:
        cand = txt[:680]
        end_p = max(cand.rfind(". "), cand.rfind("। "))
        if end_p >= 220:
            txt = cand[: end_p + 1].strip()
        else:
            txt = cand.rsplit(" ", 1)[0].strip(" ,;:-") + "."
    if len(txt) >= 55:
        if txt[-1] not in ".!?।":
            txt += "."
        return txt

    # Build a complete, helpful paragraph when scraped Short Information is absent or thin
    clean_tit = re.sub(r"\|\s*Last\s*Date.*$", "", str(title or ""), flags=re.I).strip()
    dom_str = official_domain or "the official portal"
    cat_phrase = {
        "admit_cards": "admit card, exam date, and exam city slip schedule",
        "answer_keys": "provisional/final answer key PDF and objection schedule",
        "results": "official result, merit list, and scorecard details",
        "admission": "online admission application, counselling dates, and seat allotment",
        "scholarships": "scholarship registration, income eligibility, and DBT payment schedule",
        "schemes": "government welfare scheme benefits, eligibility rules, and registration steps",
        "offline_forms": "offline application form download, postal submission, and document verification",
        "govt_portals": "verified citizen service portal features, login instructions, and direct services",
        "universities": "university exam form, notice schedule, and student portal updates",
    }.get(cat, "online application schedule, eligibility criteria, and recruitment notification")
    parts = [f"The concerned authority has released an official notification for {clean_tit} on {dom_str} covering {cat_phrase}."]
    if advt_no:
        parts.append(f"Candidates can refer to Advertisement / Notice No. {advt_no} for complete official terms.")
    if total_post:
        parts.append(f"This update covers {total_post} notified positions / seats as per the official notice.")
    if cat in ("admit_cards", "answer_keys", "results"):
        if cat == "admit_cards":
            parts.append("Applicants are advised to download their official admit card, check exam city and shift timing carefully, and carry an original valid Photo ID to the exam center.")
        elif cat == "answer_keys":
            parts.append("Candidates should verify their responses against the official provisional or final answer key PDF and submit any objections before the closing deadline.")
        else:
            parts.append("Candidates can check their roll number in the official result PDF or scorecard and keep a printout for document verification and counselling.")
    elif last_date:
        parts.append(f"Eligible applicants should review all document requirements and complete the process before {last_date}.")
    else:
        parts.append("Applicants are advised to read the official notification carefully and prepare scanned documents in advance before submitting online.")
    return " ".join(parts)


def normalize_doc_line(raw: str) -> list[str]:
    txt = re.sub(r"\s+", " ", str(raw or "")).strip()
    if not txt or len(txt) < 3:
        return []
    # Scrub common broken scraped boilerplate prefixes/fragments
    txt = re.sub(r"^(?:Kindly\s*)?(?:Check\s*(?:and|&)?\s*(?:Collect|College)|Ready\s*(?:and\s*)?Scan|Collect|College)\s*(?:the\s*)?(?:All\s*)?(?:Documents?|Form)?\s*(?:Related\s*to\s*(?:Recruitment|Application)\s*Form)?\s*[\-–—:]*\s*", "", txt, flags=re.I).strip()
    txt = re.sub(r"^(?:Kindly\s*Check\s*(?:and|&)?\s*(?:Collect|College)\s*(?:the)?\s*[\-–—:]*\s*)", "", txt, flags=re.I).strip()
    txt = re.sub(r"^(?:Before\s*Apply\s*Online\s*Must\s*Check\s*(?:All\s*)?Columns\s*Carefully)\s*[\-–—:]*\s*", "", txt, flags=re.I).strip()
    txt = re.sub(r",?\s*\b(?:Etc\.?|All\s*Document|Basic\s*Details)\b\.?", "", txt, flags=re.I).strip(" ,.-–:")
    if not txt or re.match(r"^(?:Document|Documents|Required\s*Documents?|College\s*the\s*All\s*Document|Check\s*All|Kindly\s*Check)$", txt, re.I):
        return []
    if re.search(r"Sarkari\s*Result|Read\s*(?:the\s*)?(?:Full\s*)?Notification|Before\s*(?:Apply|Submit)|Check\s*Your\s*Details\s*Before|Take\s*A\s*Print\s*Out\s*Of\s*Final", txt, re.I):
        return []

    # Expand comma-separated lists like "Photo, Sign, ID Proof" into crisp readable bullets
    if "," in txt and len(txt) <= 130 and txt.count(",") >= 1 and not re.search(r"\(", txt):
        chunks = [c.strip(" .,-–:") for c in txt.split(",")]
        map_lbl = {
            "photo": "Passport Size Recent Color Photograph",
            "photograph": "Passport Size Recent Color Photograph",
            "sign": "Scanned Candidate Signature (White Paper, Black/Blue Ink)",
            "signature": "Scanned Candidate Signature (White Paper, Black/Blue Ink)",
            "id proof": "Valid Government Photo ID Proof (Aadhaar / PAN / Voter ID)",
            "eligibility": "Required Educational Qualification Marksheets & Certificates",
            "address details": "Permanent & Correspondence Address Proof (Niwas / Aadhaar)",
            "hand writing": "Scanned Handwritten Declaration (If Prescribed)",
            "thumb": "Left/Right Thumb Impression Scan (If Applicable)",
        }
        out = []
        for ch in chunks:
            if len(ch) < 3:
                continue
            low = ch.lower()
            mapped = map_lbl.get(low)
            if not mapped:
                mapped = ch[:1].upper() + ch[1:]
            out.append(mapped)
        return out

    # Normalize casing & punctuation for single line
    txt = txt[0].upper() + txt[1:] if len(txt) > 1 else txt.upper()
    return [txt] if len(txt) >= 4 else []


def build_how_to_apply(title: str, cat: str = "forms", official_domain: str = "", advt_no: str = "", has_login: bool = False, has_pay: bool = False) -> list[str]:
    dom = official_domain or "the official portal"
    advt_txt = f" (Advt / Notice No. {advt_no})" if advt_no else ""
    if cat == "admit_cards":
        return [
            f"Visit the official portal ({dom}) using the verified link above{advt_txt}.",
            "Click on the 'Download Admit Card / Hall Ticket / Exam City' link on the dashboard.",
            "Enter your Registration Number / Roll Number, Date of Birth (DOB), and security captcha.",
            "Verify your Exam Date, Shift Timing, Exam City, and Candidate Photo printed on the admit card.",
            "Download the PDF and take a clear A4 printout along with one original Aadhaar/Photo ID for the exam center.",
        ]
    if cat == "answer_keys":
        return [
            f"Open the official website ({dom}) or click the 'Download Answer Key PDF' button above.",
            "Log in with your Registration ID / Roll Number and Password (if candidate login is required) or open the direct PDF notice.",
            "Match your Question Booklet Set / Shift code carefully against the official provisional or final Answer Key.",
            "If you find any discrepancy, use the 'Raise Objection' link before the closing deadline with valid textbook references.",
        ]
    if cat == "results":
        return [
            f"Go to the official result portal ({dom}) from the verified link panel above{advt_txt}.",
            "Select the relevant Result / Merit List / Scorecard PDF link for your exam.",
            "Check your Roll Number / Name in the merit PDF or log in using Application ID and Date of Birth for your Scorecard.",
            "Download and print the Scorecard / Allotment Letter for document verification and counselling rounds.",
        ]
    if cat in ("scholarships", "schemes"):
        return [
            f"Visit the official government portal ({dom}) and confirm your eligibility criteria for {title[:80]}.",
            "Keep Aadhaar Card, active Mobile Number, Bank Passbook (NPCI Aadhaar-seeded), Income, Caste, and Residence certificates ready.",
            "Complete New Registration (OTP verification) and log in to enter bank, personal, and academic details accurately.",
            "Upload clean PDF/JPG scans of required documents and verify all entries before final lock.",
            "Download the Final Submitted Acknowledgement Receipt and track application / DBT payment status regularly on the portal.",
        ]
    steps = [
        f"Open the verified official portal ({dom}) and carefully read the complete Official Notification PDF{advt_txt}.",
        "Check age limit, educational qualification, category-wise seat distribution, and document requirements before starting.",
        "Keep scanned passport-size photograph, signature, Aadhaar/Photo ID, and relevant marksheets ready in the prescribed file size.",
        "Complete New Registration and Candidate Login, fill all personal and academic columns accurately, and upload required documents.",
    ]
    if has_pay or cat in ("forms", "admission"):
        steps.append("Pay the prescribed application fee online via UPI, Debit/Credit Card, or Net Banking (if applicable to your category).")
    steps.append("Preview the complete form, submit finally before the last date, and print/save the Final Confirmation Page PDF.")
    return steps


def split_docs_required_optional(raw_docs: list[str], title: str = "", cat: str = "forms") -> tuple[list[str], list[dict]]:
    opt_rx = re.compile(r"caste|category|sc/st|\bobc\b|\bncl\b|non-?creamy|\bews\b|income|domicile|niwas|residence|divyang|\bpwd\b|udid|ex-?serviceman|experience|\bnoc\b|\bncc\b|sports|marriage|affidavit|depend|applicable|if\s*any|optional", re.I)
    req, opt = [], []
    seen_req, seen_opt = set(), set()

    def infer_reason(txt: str) -> str:
        t = txt.lower()
        if "ews" in t:
            return "Sirf General-EWS 10% reservation aur fee chhoot claim karne par chahiye."
        if "ncl" in t or "non-creamy" in t:
            return "BC/OBC Non-Creamy Layer reservation aur age relaxation ke liye zaruri."
        if "caste" in t or "sc/st" in t or "obc" in t or "category" in t:
            return "Sirf Reserved Category (BC/EBC/SC/ST) quota, fee chhoot ya PMS scholarship ke liye."
        if "domicile" in t or "niwas" in t or "residence" in t or "address" in t:
            return "Bihar / State niwasi reservation, female quota ya scholarship eligibility ke liye."
        if "income" in t:
            return "Scholarship income limit prove karne, EWS ya OBC-NCL certificate ke liye."
        if "pwd" in t or "divyang" in t or "udid" in t or "disab" in t:
            return "Sirf 40%+ Divyang reservation ya extra time/scribe lene par zaruri."
        if "noc" in t or "experience" in t or "serviceman" in t or "ncc" in t:
            return "Sirf tab chahiye jab post me experience manga ho, ya aap govt employee/Ex-Serviceman hon."
        return "Sirf laagu hone (reservation / special category / scholarship) par chahiye — sabhi ke liye compulsory nahi."

    for d in (raw_docs or []):
        for c in normalize_doc_line(d):
            if opt_rx.search(c):
                key = c.lower()
                if key not in seen_opt:
                    seen_opt.add(key)
                    opt.append({"name": c, "reason": infer_reason(c)})
            else:
                key = c.lower()
                if key not in seen_req:
                    seen_req.add(key)
                    req.append(c)

    if cat in ("admit_cards", "results", "answer_keys"):
        defaults_req = [
            "Registration Number / Application ID / Roll Number",
            "Date of Birth / Candidate Login Password",
            "Original Valid Photo ID Proof (Aadhaar Card / PAN / Voter ID)",
        ]
        if cat == "admit_cards":
            defaults_req.append("Printed Admit Card + 2 Recent Color Photos (Exam Center)")
        defaults_opt = [
            {"name": "Scribe / PwD Medical Certificate (Exam Day)", "reason": "Sirf unhi Divyang abhyarthiyon ke liye jinhone extra time ya scribe opt kiya hai."},
        ]
    else:
        defaults_req = [
            "Passport Size Recent Color Photo & Hindi/English Signature",
            "Aadhaar Card / Valid Govt Photo ID Proof",
            "10th / 12th / Required Academic Marksheet & Certificate",
            "Active Personal Mobile Number & Email ID (OTP Verification)",
        ]
        if cat in ("scholarships", "schemes"):
            defaults_req.append("Aadhaar-Seeded (NPCI Link) Bank Passbook")
        defaults_opt = [
            {"name": "Caste / EWS / OBC-NCL Certificate (RTPS)", "reason": "Sirf Reserved Category (BC/EBC/SC/ST/EWS) quota ya kam application fee lene par chahiye."},
            {"name": "Bihar Niwas / Domicile Certificate", "reason": "State reservation, female relaxation ya Bihar scholarship/yojana claim karne par zaruri."},
            {"name": "Income Certificate (आय प्रमाण पत्र)", "reason": "Scholarship income criteria ya OBC-NCL / EWS banana ho tabhi zaruri."},
            {"name": "PwD / Experience / NOC Certificate", "reason": "Sirf Divyang reservation, maange gaye experience ya pehle se govt service NOC ke liye."},
        ]

    for dr in defaults_req:
        if len(req) >= 5:
            break
        first_kw = dr.split()[0].lower()
        if "printed admit card" in dr.lower() and any("photo" in x.lower() for x in req):
            dr = "Printed Copy of Official Admit Card / Hall Ticket"
            first_kw = "printed"
        if not any(first_kw in x.lower() for x in req):
            req.append(dr)
    for do in defaults_opt:
        if len(opt) >= 5:
            break
        first_kw = do["name"].split()[0].lower()
        if not any(first_kw in x["name"].lower() for x in opt):
            opt.append(do)
    return req[:7], opt[:6]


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
            if len(cell_texts) >= 2 and not re.search(r"How\s*to\s*Fill|Important\s*Links|Sarkari\s*Result|Interested\s*Candidates|Some\s*Useful|Important\s*Dates|Application\s*Fee|Download\s*(?:Pre|Mains|Admit|Result|Notice|PDF)|Click\s*Here|Apply\s*Online|Check\s*Result|Official\s*Website", joined_head, re.I):
                if len(cell_texts[0]) >= 2:
                    active_tbl["rows"].append(cell_texts)
                ec = active_tbl.get("_elig_col", -1)
                if ec >= 0 and ec < len(cell_texts) and len(cell_texts[ec]) >= 4:
                    add_unique(eligibility, f"{cell_texts[0]}: {cell_texts[ec]}")
                elif len(active_tbl["headers"]) == 3 and len(cell_texts) >= 3 and len(cell_texts[2]) >= 8 and not re.search(r"Marks|Total|Age|Seat|Vacanc|Post", active_tbl["headers"][2], re.I) and re.search(r"Pass|Class|Graduate|Degree|Diploma|10th|12th|B\.|M\.|ITI|BSc|BA|BCom", cell_texts[2], re.I):
                    add_unique(eligibility, f"{cell_texts[0]} ({cell_texts[1]} Post): {cell_texts[2]}")
            else:
                if active_tbl["rows"]:
                    vacancy_tables.append(active_tbl)
                active_tbl = None

        if len(cells) == 2 and re.search(r"Short\s*Information", cell_texts[0], re.I) and not short_info and len(cell_texts[1]) > 20:
            short_info = clean_short_info(cell_texts[1])
            continue

        if len(cells) == 2 and 3 <= len(cell_texts[0]) <= 60 and 1 <= len(cell_texts[1]) <= 900 and "<li" not in cells[0].lower():
            k, v = cell_texts[0], cell_texts[1]
            if k.strip(" :").lower() == v.strip(" :").lower():
                continue
            kv = f"{k}: {v}"
            if re.search(r"Short\s*Information", k, re.I) and not short_info and len(v) > 20:
                short_info = clean_short_info(v)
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
                    short_info = clean_short_info(joined)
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
                        for clean_doc in normalize_doc_line(ln):
                            add_unique(documents, clean_doc)
    if active_tbl and active_tbl["rows"]:
        vacancy_tables.append(active_tbl)

    for tbl in vacancy_tables:
        tbl.pop("_elig_col", None)

    for tag, h_raw, ul_raw in re.findall(r"<h([2-4])[^>]*>([\s\S]{3,160}?)</h\1>[\s\S]{0,450}?<ul[^>]*>([\s\S]{5,3500}?)</ul>", html, re.I):
        sec = clean_text(h_raw)
        if re.search(r"related|recent|popular|trending|category|quick\s*link|menu|footer|sidebar|navigation", sec, re.I):
            continue
        for li_raw in re.findall(r"<li[^>]*>([\s\S]{3,400}?)</li>", ul_raw, re.I):
            txt = clean_text(li_raw)
            if not (5 <= len(txt) <= 240):
                continue
            if re.search(r"Admission\s*Updates|Exam\s*Syllabus|Government\s*Schemes|Question\s*Papers|Career\s*Guidance", txt, re.I):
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
        if re.search(r"admit|exam-city|hall-ticket|result|answer", target_url + " " + short_info, re.I) or item_cat in ("admit_cards", "results", "answer_keys"):
            for d in ["Registration Number / Roll Number & Date of Birth / Password", "Original Valid Photo ID Proof (Aadhaar / PAN / Voter ID)", "2 Passport Size Color Photographs (Exam Day)"]:
                add_unique(documents, d)
        else:
            for d in ["Passport Size Recent Color Photo & Signature", "Aadhaar Card / Valid Photo ID Proof", "10th / 12th / Graduation Marksheet & Certificate", "Active Mobile Number & Email ID"]:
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
    clean_actions = [{"label": a["label"], "url": a["url"]} for a in actions[:10]]
    roles = extract_role_links(clean_actions, item_cat)
    page_advt = extract_advt_no(f"{short_info} {total_post}", f"{roles['notifUrl']} {roles['primaryUrl']}")

    docs_req, docs_opt = split_docs_required_optional(documents[:10], short_info, item_cat)
    return {
        "ok": True,
        "url": roles["primaryUrl"],
        "officialUrl": roles["officialUrl"],
        "applyUrl": roles["applyUrl"],
        "admitCardUrl": roles["admitCardUrl"],
        "examCityUrl": roles["examCityUrl"],
        "answerKeyUrl": roles.get("answerKeyUrl", ""),
        "objectionUrl": roles.get("objectionUrl", ""),
        "resultUrl": roles["resultUrl"],
        "loginUrl": roles["loginUrl"],
        "paymentUrl": roles["paymentUrl"],
        "advtNo": page_advt,
        "shortInfo": short_info,
        "totalPost": total_post,
        "dates": dates[:10],
        "fees": fees[:10],
        "ageLimit": age_limit[:6],
        "eligibility": eligibility[:10],
        "vacancyTables": [t for t in vacancy_tables if t["rows"]][:3],
        "documents": documents[:8],
        "documentsRequired": docs_req,
        "documentsOptional": docs_opt,
        "highlights": highlights[:12],
        "actions": clean_actions[:8],
        "notificationUrl": roles["notifUrl"] or notif_url,
    }


def main():
    all_items: list[dict] = []
    tasks = [
        lambda: parse_direct_official_govt(),
        lambda: parse_bihar_universities(),
        lambda: parse_sarkari_page("https://www.sarkariresult.com/latestjob/", "forms", 90),
        lambda: parse_sarkari_page("https://www.sarkariresult.com/admitcard/", "admit_cards", 50),
        lambda: parse_sarkari_page("https://www.sarkariresult.com/admission/", "admission", 35),
        lambda: parse_sarkari_page("https://www.sarkariresult.com/answerkey/", "answer_keys", 35),
        lambda: parse_sarkari_page("https://www.sarkariresult.com/result/", "results", 35),
        lambda: parse_sarkari_cm(75),
        lambda: parse_biharjobportal(50),
        lambda: parse_freejobalert(55),
        lambda: parse_rojgarresult(40),
        lambda: parse_resultbharat(35),
        lambda: parse_fastjobsearchers(45),
        lambda: parse_biharhelp(24),
        lambda: parse_indgovtjobs(12),
    ]
    with concurrent.futures.ThreadPoolExecutor(max_workers=10) as ex:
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
        and not is_official_url(it["url"])
    ]

    raw_details = {}
    with concurrent.futures.ThreadPoolExecutor(max_workers=16) as ex:
        futs = {ex.submit(get_post_details, u, cat): (u, cat) for (u, cat) in to_resolve}
        for fut in concurrent.futures.as_completed(futs):
            u, _cat = futs[fut]
            try:
                res = fut.result()
                if res:
                    raw_details[u] = res
            except Exception:
                pass
    missed_resolve = [(u, cat) for (u, cat) in to_resolve if u not in raw_details and (cat in ("scholarships", "schemes") or "biharhelp" in u)]
    if missed_resolve:
        with concurrent.futures.ThreadPoolExecutor(max_workers=4) as ex:
            futs2 = {ex.submit(get_post_details, u, cat): u for (u, cat) in missed_resolve}
            for fut in concurrent.futures.as_completed(futs2):
                u = futs2[fut]
                try:
                    res = fut.result()
                    if res:
                        raw_details[u] = res
                except Exception:
                    pass

    # Cross-source merge + 1-hop official portal deep check & session validation
    # First attach detail metadata and pool actions for canonical duplicates across sources
    grouped: dict[str, dict] = {}
    dropped_non_official = 0
    for it in candidates:
        listing_url = it["url"]
        det = raw_details.get(listing_url)
        act_urls = " ".join(a.get("url", "") for a in (det.get("actions") or [])) if det else ""
        advt = extract_advt_no(it["title"], f"{listing_url} {act_urls}") or (det.get("advtNo", "") if det else "")
        if it["category"] != "universities" and not is_official_url(listing_url):
            if not det or not det.get("actions"):
                dropped_non_official += 1
                continue
        elif not is_official_url(listing_url):
            dropped_non_official += 1
            continue

        ckey = it["id"] if (it["category"] == "universities" or str(it.get("id", "")).startswith("buhs-")) else canonical_exam_key(it["title"], it["category"], advt)
        if ckey not in grouped:
            grouped[ckey] = {"items": [it], "dets": [det] if det else [], "advt": advt}
        else:
            grouped[ckey]["items"].append(it)
            if det:
                grouped[ckey]["dets"].append(det)
            if not grouped[ckey]["advt"] and advt:
                grouped[ckey]["advt"] = advt

    # Secondary cross-source dedup pass: merge same-stage groups sharing a non-root portal URL or high core-token overlap
    def grp_sig(grp: dict) -> tuple[str, str, set[str], set[str], set[str], set[str]]:
        it0 = grp["items"][0]
        org, toks, st_t = core_exam_tokens(it0["title"])
        stage = "admit" if it0["category"] == "admit_cards" else "result" if it0["category"] == "results" else "adm" if it0["category"] == "admission" else st_t
        yrs = {w for w in toks if re.match(r"^202\d$", w)}
        core = {w for w in toks if not re.match(r"^202\d$", w) and w not in {"bihar"}}
        if not core:
            core = {w for w in toks if not re.match(r"^202\d$", w)}
        urls = set()
        for x in grp["items"]:
            xu = clean_official_url(x.get("url", ""))
            if len(re.sub(r"^https?://[^/]+", "", xu).strip("/")) > 2:
                urls.add(xu.rstrip("/").lower())
        for d in grp["dets"]:
            for a in (d.get("actions") or []):
                au = clean_official_url(a.get("url", ""))
                if len(re.sub(r"^https?://[^/]+", "", au).strip("/")) > 2:
                    urls.add(au.rstrip("/").lower())
        return stage, org, yrs, core, urls, ({normalize_advt_key(grp["advt"])} if grp.get("advt") else set())

    merged_keys = list(grouped.keys())
    sigs = {k: grp_sig(grouped[k]) for k in merged_keys}
    absorbed = set()
    for i, ka in enumerate(merged_keys):
        if ka in absorbed or grouped[ka]["items"][0]["category"] == "universities":
            continue
        st_a, org_a, yrs_a, core_a, urls_a, advt_a = sigs[ka]
        for kb in merged_keys[i + 1:]:
            if kb in absorbed or grouped[kb]["items"][0]["category"] == "universities":
                continue
            st_b, org_b, yrs_b, core_b, urls_b, advt_b = sigs[kb]
            shared_url = bool(urls_a & urls_b)
            if st_a != st_b:
                continue
            if not shared_url and (str(grouped[ka]["items"][0].get("id", "")).startswith("buhs-") or str(grouped[kb]["items"][0].get("id", "")).startswith("buhs-")):
                continue
            if not shared_url:
                if org_a and org_b and org_a != org_b:
                    continue
                if advt_a and advt_b and advt_a != advt_b:
                    continue
                if st_a == "adm" and yrs_a and yrs_b and yrs_a != yrs_b:
                    continue
            ord_a = {w for w in core_a if re.match(r"^\d+(?:st|nd|rd|th)$", w)}
            ord_b = {w for w in core_b if re.match(r"^\d+(?:st|nd|rd|th)$", w)}
            if not shared_url and ord_a and ord_b and ord_a != ord_b:
                continue
            union = core_a | core_b
            inter = core_a & core_b
            overlap = (len(inter) / len(union)) if union else 0.0
            tok_match = (len(inter) >= 2 and (overlap >= 0.65 or core_a <= core_b or core_b <= core_a)) or (org_a == org_b and bool(org_a) and len(inter) >= 1 and (core_a <= core_b or core_b <= core_a))
            if shared_url or tok_match:
                is_b_govt = any(x.get("verifiedLevel") == "govt" for x in grouped[kb]["items"])
                is_a_govt = any(x.get("verifiedLevel") == "govt" for x in grouped[ka]["items"])
                grouped[ka]["items"].extend(grouped[kb]["items"])
                grouped[ka]["dets"].extend(grouped[kb]["dets"])
                if (not grouped[ka]["advt"] or (is_b_govt and not is_a_govt)) and grouped[kb]["advt"]:
                    grouped[ka]["advt"] = grouped[kb]["advt"]
                absorbed.add(kb)
                sigs[ka] = grp_sig(grouped[ka])
                st_a, org_a, yrs_a, core_a, urls_a, advt_a = sigs[ka]
    for kb in absorbed:
        grouped.pop(kb, None)

    # Collect unique non-PDF primary portal URLs for 1-hop verification (catches session mismatch & pulls PDFs/Login links)
    portal_check_targets = []
    seen_pt = set()
    for ckey, grp in grouped.items():
        base_it = grp["items"][0]
        if base_it["category"] == "universities":
            continue
        for det in grp["dets"]:
            for a in (det.get("actions") or [])[:3]:
                u = clean_official_url(a.get("url", ""))
                if u and u not in seen_pt and not re.search(r"\.(pdf|docx?|jpg|png)(\?|$)", u, re.I):
                    seen_pt.add(u)
                    portal_check_targets.append((u, base_it["title"], base_it["category"]))
        if is_official_url(base_it["url"]) and base_it["url"] not in seen_pt and not re.search(r"\.(pdf|docx?|jpg|png)(\?|$)", base_it["url"], re.I):
            seen_pt.add(base_it["url"])
            portal_check_targets.append((base_it["url"], base_it["title"], base_it["category"]))

    portal_info_map = {}
    with concurrent.futures.ThreadPoolExecutor(max_workers=20) as ex:
        pfuts = {ex.submit(inspect_portal_page, u, tit, cat): u for (u, tit, cat) in portal_check_targets[:450]}
        for pf in concurrent.futures.as_completed(pfuts):
            u = pfuts[pf]
            try:
                portal_info_map[u] = pf.result()
            except Exception:
                pass

    active = []
    details_map = {}
    for ckey, grp in grouped.items():
        # Pick best representative item (prefer Direct Govt -> highest sortTs -> BiharHelp/SarkariResult with richer lastDate)
        grp_items = grp["items"]
        grp_items.sort(key=lambda x: (1 if x.get("verifiedLevel") == "govt" else 0, 1 if x.get("lastDate") else 0, x.get("sortTs", 0)), reverse=True)
        it = grp_items[0]

        if it["category"] == "universities":
            it["advtNo"] = grp["advt"]
            if not it.get("officialUrl"):
                it["officialUrl"] = derive_official_site(it["url"])
            it["officialDomain"] = extract_host(it["officialUrl"]) or extract_host(it["url"])
            it["verified"] = True
            it["verifiedLevel"] = "govt" if OFFICIAL_GOV_TLD_RE.search(it["officialDomain"]) else "official"
            active.append(it)
            continue

        # Pool ALL verified official actions from every duplicate source & 1-hop official portal links
        pooled_acts = []
        seen_act_u = set()
        merged_det = {"ok": True, "shortInfo": "", "totalPost": "", "dates": [], "fees": [], "ageLimit": [], "eligibility": [], "vacancyTables": [], "documents": [], "highlights": [], "actions": []}

        # Keep direct official item link first if present
        if is_official_url(it["url"]):
            seen_act_u.add(it["url"])
            pooled_acts.append({"label": it.get("title", "Official Notice")[:100], "url": it["url"], "_score": score_official_link(it["url"], it["title"], it["category"]) + 20})
            if it.get("notifUrl") and is_official_url(it["notifUrl"]) and it["notifUrl"] not in seen_act_u:
                seen_act_u.add(it["notifUrl"])
                pooled_acts.append({"label": "Official Notification PDF", "url": it["notifUrl"], "_score": score_official_link(it["notifUrl"], "Notification PDF", it["category"]) + 15})

        for det in grp["dets"]:
            if not merged_det["shortInfo"] and det.get("shortInfo"):
                merged_det["shortInfo"] = det["shortInfo"]
            if not merged_det["totalPost"] and det.get("totalPost"):
                merged_det["totalPost"] = det["totalPost"]
            for fkey in ("dates", "fees", "ageLimit", "eligibility", "documents", "highlights"):
                for v in (det.get(fkey) or []):
                    if v not in merged_det[fkey]:
                        merged_det[fkey].append(v)
            if not merged_det["vacancyTables"] and det.get("vacancyTables"):
                merged_det["vacancyTables"] = det["vacancyTables"]
            for a in (det.get("actions") or []):
                au = clean_official_url(a.get("url", ""))
                if not au or not is_official_url(au):
                    continue
                pinfo = portal_info_map.get(au)
                if pinfo and not pinfo.get("ok", True):
                    # Disqualify stale 2026-28 session or dead 450-byte stub portals!
                    continue
                if au not in seen_act_u:
                    seen_act_u.add(au)
                    pooled_acts.append({"label": a.get("label", "Official Link"), "url": au, "_score": score_official_link(au, a.get("label", ""), it["category"])})
                if pinfo:
                    if not grp["advt"] and pinfo.get("advt_no"):
                        grp["advt"] = pinfo["advt_no"]
                    for ea in (pinfo.get("extra_actions") or []):
                        eau = ea["url"]
                        if eau not in seen_act_u and is_official_url(eau):
                            seen_act_u.add(eau)
                            pooled_acts.append(ea)

        pooled_acts.sort(key=lambda a: a.get("_score", 0), reverse=True)
        clean_pooled = [{"label": a["label"], "url": a["url"]} for a in pooled_acts[:10]]
        if not clean_pooled:
            dropped_non_official += 1
            continue

        roles = extract_role_links(clean_pooled, it["category"], it["title"])
        primary_u = roles["primaryUrl"]
        if not primary_u or not is_official_url(primary_u):
            dropped_non_official += 1
            continue

        it["url"] = primary_u
        it["applyUrl"] = roles["applyUrl"]
        it["admitCardUrl"] = roles["admitCardUrl"]
        it["examCityUrl"] = roles["examCityUrl"]
        it["answerKeyUrl"] = roles.get("answerKeyUrl", "")
        it["objectionUrl"] = roles.get("objectionUrl", "")
        it["resultUrl"] = roles["resultUrl"]
        it["loginUrl"] = roles["loginUrl"]
        it["paymentUrl"] = roles["paymentUrl"]
        it["notifUrl"] = roles["notifUrl"]
        it["officialUrl"] = roles["officialUrl"]
        it["officialDomain"] = extract_host(roles["officialUrl"]) or extract_host(primary_u)
        it["advtNo"] = grp["advt"]
        it["verified"] = True
        it["verifiedLevel"] = "govt" if (OFFICIAL_GOV_TLD_RE.search(extract_host(primary_u)) or OFFICIAL_GOV_TLD_RE.search(it["officialDomain"])) else "official"
        it["sourceCount"] = len({re.sub(r"-.*", "", x.get("id", "")) for x in grp_items} | {extract_host(x.get("url", "")) for x in grp_items if x.get("url")})
        it["verificationNote"] = (
            "🏛️ Direct Govt Verified" + (f" • Cross-Matched ({it['sourceCount']} Sites)" if it["sourceCount"] >= 2 else "")
            if it["verifiedLevel"] == "govt"
            else (f"🛡️ Cross-Matched ({it['sourceCount']} Sites)" if it["sourceCount"] >= 2 else "🛡️ Verified Official Portal")
        )
        if any(x.get("isBihar") for x in grp_items) or re.search(r"\.bihar\.gov\.in|\.bih\.nic\.in|onlinebssc|biharboard|ofssbihar|sletregistration|deledregistration", f"{primary_u} {roles['officialUrl']}", re.I):
            it["isBihar"] = True
        # Merge newest publish date & earliest non-empty lastDate across pooled items
        exact_grp = [x for x in grp_items if x.get("exactPub") and x.get("sortTs", 0) > 0]
        if exact_grp:
            best_ex = max(exact_grp, key=lambda x: x.get("sortTs", 0))
            it["sortTs"] = best_ex["sortTs"]
            it["pubDate"] = best_ex.get("pubDate") or datetime.datetime.fromtimestamp(best_ex["sortTs"] / 1000, IST).strftime("%d %b %Y, %I:%M %p")
            it["exactPub"] = True
        else:
            max_ts = max(x.get("sortTs", 0) for x in grp_items)
            if max_ts > it.get("sortTs", 0):
                it["sortTs"] = max_ts
            it["pubDate"] = ""
            it["exactPub"] = False
        if not it.get("lastDate"):
            with_ld = next((x for x in grp_items if x.get("lastDate")), None)
            if with_ld:
                it["lastDate"] = with_ld["lastDate"]
                it["daysLeft"] = with_ld["daysLeft"]
                it["closingSoon"] = with_ld["closingSoon"]
        if it.get("category") in ("admit_cards", "results", "answer_keys") and re.search(r"\(Closed\)", it.get("lastDate", ""), re.I):
            it["lastDate"] = ""
            it["daysLeft"] = None
            it["closingSoon"] = False

        merged_det["url"] = primary_u
        merged_det["officialUrl"] = roles["officialUrl"]
        merged_det["applyUrl"] = primary_u
        merged_det["answerKeyUrl"] = roles.get("answerKeyUrl", "")
        merged_det["objectionUrl"] = roles.get("objectionUrl", "")
        merged_det["loginUrl"] = roles["loginUrl"]
        merged_det["paymentUrl"] = roles["paymentUrl"]
        merged_det["examCityUrl"] = roles["examCityUrl"]
        merged_det["notificationUrl"] = roles["notifUrl"]
        merged_det["advtNo"] = grp["advt"]
        merged_det["actions"] = clean_pooled[:8]
        merged_det["dates"] = merged_det["dates"][:10]
        merged_det["fees"] = merged_det["fees"][:10]
        merged_det["ageLimit"] = merged_det["ageLimit"][:6]
        merged_det["eligibility"] = merged_det["eligibility"][:10]
        raw_docs = []
        for rd in merged_det["documents"][:12]:
            for nd in normalize_doc_line(rd):
                add_unique(raw_docs, nd)
        req_docs, opt_docs = split_docs_required_optional(raw_docs, it["title"], it["category"])
        merged_det["shortInfo"] = clean_short_info(
            merged_det.get("shortInfo", ""),
            title=it["title"],
            cat=it["category"],
            official_domain=it.get("officialDomain", ""),
            last_date=it.get("lastDate", ""),
            total_post=merged_det.get("totalPost", ""),
            advt_no=grp["advt"],
        )
        merged_det["howToApply"] = build_how_to_apply(
            it["title"],
            it["category"],
            it.get("officialDomain", ""),
            advt_no=grp["advt"],
            has_login=bool(roles.get("loginUrl")),
            has_pay=bool(roles.get("paymentUrl")),
        )
        merged_det["documents"] = raw_docs[:8]
        merged_det["documentsRequired"] = req_docs
        merged_det["documentsOptional"] = opt_docs
        merged_det["sourceCount"] = it.get("sourceCount", 1)
        merged_det["verificationNote"] = it.get("verificationNote", "")
        merged_det["highlights"] = merged_det["highlights"][:12]

        max_detail_dt = None
        max_exam_dt = None
        max_admit_dt = None
        max_apply_last_dt = None
        has_result_or_key_already = False
        is_open_cat = it["category"] in ("forms", "offline_forms", "admission", "scholarships", "schemes")
        if it["category"] in ("admit_cards", "results", "answer_keys"):
            it["startDate"] = ""
        now_ms_cur = int(NOW_IST.timestamp() * 1000)
        for d_ln in merged_det["dates"]:
            if re.search(r"Post\s*Date|Update", d_ln, re.I):
                ts_det = parse_pub_ts(d_ln)
                if 0 < ts_det <= now_ms_cur + 3600 * 1000:
                    dt_pub_d = datetime.datetime.fromtimestamp(ts_det / 1000, IST).date()
                    if max_detail_dt is None or dt_pub_d > max_detail_dt:
                        max_detail_dt = dt_pub_d
                    if not it.get("exactPub") or ts_det > it.get("sortTs", 0):
                        it["sortTs"] = ts_det
                        it["pubDate"] = datetime.datetime.fromtimestamp(ts_det / 1000, IST).strftime("%d %b %Y, %I:%M %p")
                        it["exactPub"] = True
            sd_pat = r"Admit\s*Card\s*Available|Exam\s*City|Result\s*(?:Declared|Available)" if not is_open_cat else r"Application\s*Begin|Start\s*Date|Apply\s*Start|Re-?Open|Opening\s*Date"
            if not it.get("startDate") and re.search(sd_pat, d_ln, re.I):
                sd_v = re.sub(r"^[^:]{2,35}:\s*", "", d_ln).strip()
                if 4 <= len(sd_v) <= 45 and re.search(r"\d", sd_v):
                    it["startDate"] = sd_v
            d_val_txt = re.sub(r"^[^:]{2,45}:\s*", "", d_ln).strip()
            ev_dt = parse_last_date(d_val_txt, False)
            if ev_dt and not re.search(r"Post\s*Date|Update", d_ln, re.I) and (max_detail_dt is None or ev_dt > max_detail_dt):
                max_detail_dt = ev_dt

            if ev_dt and re.search(r"Last\s*Date|Apply\s*Last", d_ln, re.I) and not re.search(r"Fee|Correction|Age|Admit|Exam", d_ln, re.I):
                if max_apply_last_dt is None or ev_dt > max_apply_last_dt:
                    max_apply_last_dt = ev_dt

            if it["category"] == "admit_cards":
                if re.search(r"(?:Result|Score\s*Card|Answer\s*Key).*[:\s]+[0-9]{1,2}[/\-\.]", d_ln, re.I) and ev_dt and ev_dt < TODAY:
                    has_result_or_key_already = True
                if re.search(r"Exam\s*Date|Date\s*of\s*Exam|Mains?\s*Exam|Re-?Exam|Interview\s*Date|Walk-?in\s*Date|Exam\s*Start|PET\s*/?\s*PST(?:\s*Exam)?\s*(?:Date|Start)|Tier[-\s]*I+\s*Exam", d_ln, re.I) and not re.search(r"Application|Apply|Result|Answer|Admit|City", d_ln, re.I):
                    if ev_dt and (max_exam_dt is None or ev_dt > max_exam_dt):
                        max_exam_dt = ev_dt
                elif re.search(r"Admit\s*Card|Exam\s*City|Call\s*Letter|Hall\s*Ticket", d_ln, re.I):
                    if ev_dt and (max_admit_dt is None or ev_dt > max_admit_dt):
                        max_admit_dt = ev_dt

            is_ak_obj = it["category"] == "answer_keys" and re.search(r"Objection|Challenge|Last\s*Date", d_ln, re.I) and not re.search(r"Application|Apply", d_ln, re.I)
            is_form_dl = is_open_cat and re.search(r"Last\s*Date|Apply\s*Last|Extended\s*(?:Last|Date)|Walk-?in\s*Date|(?:Dummy.*)?Download\s*Date", d_ln, re.I) and not re.search(r"Fee\s*Payment|Correction|Age\s*Calc", d_ln, re.I)
            if is_form_dl or is_ak_obj:
                if ev_dt:
                    dl_d = (ev_dt - TODAY).days
                    it["lastDate"] = ev_dt.strftime("%d %b %Y") + (" (Closed)" if dl_d < 0 else "")
                    it["daysLeft"] = dl_d
                    it["closingSoon"] = (0 <= dl_d <= 5)

        if it["category"] == "admit_cards":
            if max_exam_dt:
                dl_ex = (max_exam_dt - TODAY).days
                it["lastDate"] = ("Exam: " + max_exam_dt.strftime("%d %b %Y")) + (" (Closed)" if dl_ex < 0 else "")
                it["daysLeft"] = dl_ex
                it["closingSoon"] = (0 <= dl_ex <= 5)
            elif max_admit_dt:
                it["startDate"] = it.get("startDate") or ("Admit Card: " + max_admit_dt.strftime("%d %b %Y"))

        # Strict post-detail expiry check across ALL categories (0-day grace on past Last/Exam dates)
        cat_now = it.get("category", "forms")
        if cat_now in ("forms", "offline_forms", "admission", "scholarships", "schemes"):
            if it.get("daysLeft") is not None and it["daysLeft"] < 0:
                expired_hidden += 1
                continue
            if cat_now in ("forms", "offline_forms", "admission") and it.get("daysLeft") is None and max_detail_dt and (max_detail_dt - TODAY).days < -28:
                expired_hidden += 1
                continue
        elif cat_now == "answer_keys":
            if it.get("daysLeft") is not None and it["daysLeft"] < 0:
                expired_hidden += 1
                continue
            if it.get("daysLeft") is None and max_detail_dt and (max_detail_dt - TODAY).days < -10:
                expired_hidden += 1
                continue
        elif cat_now == "admit_cards":
            if has_result_or_key_already:
                expired_hidden += 1
                continue
            if max_exam_dt and (max_exam_dt - TODAY).days < 0:
                expired_hidden += 1
                continue
            if not max_exam_dt and max_admit_dt and (max_admit_dt - TODAY).days < -15:
                expired_hidden += 1
                continue
            if not max_exam_dt and not max_admit_dt and max_detail_dt and (max_detail_dt - TODAY).days < -15:
                expired_hidden += 1
                continue
            if not max_exam_dt and max_apply_last_dt and (TODAY - max_apply_last_dt).days > 75 and (not max_admit_dt or (TODAY - max_admit_dt).days > 15):
                expired_hidden += 1
                continue
        elif cat_now == "results":
            if max_detail_dt and (max_detail_dt - TODAY).days < -35:
                expired_hidden += 1
                continue

        # Never let old notices masquerade at the top with TODAY's fallback sortTs
        ref_dt = max_exam_dt or max_detail_dt
        if ref_dt and ref_dt < TODAY and (TODAY - ref_dt).days > 2:
            real_ms = int(datetime.datetime.combine(ref_dt, datetime.time(12, 0), tzinfo=IST).timestamp() * 1000)
            if real_ms < it.get("sortTs", 0):
                it["sortTs"] = real_ms
                it["pubDate"] = ref_dt.strftime("%d %b %Y")
                it["exactPub"] = True
        it.pop("exactPub", None)

        if it["category"] in ("scholarships", "schemes") and not it.get("amount"):
            amt_src = f"{it.get('title', '')} {merged_det.get('shortInfo', '')}"
            m_amt = re.search(r"((?:Up\s*to\s*)?(?:₹|Rs\.?\s*)[\d,\.]+\s*(?:Lakh|Crore|K)?(?:\s*(?:Per\s*Year|Per\s*Month|/yr|/month|Subsidy|Scholarship|Anudan|Stipend|Aid))?)", amt_src, re.I)
            if m_amt:
                it["amount"] = m_amt.group(1).strip()
        it["isNew"] = ((int(NOW_IST.timestamp() * 1000) - it.get("sortTs", 0)) <= 4 * 86400 * 1000) and not (it.get("daysLeft") is not None and it["daysLeft"] < 0)

        qual = ""
        if merged_det["eligibility"]:
            qual = merged_det["eligibility"][0]
        elif merged_det["vacancyTables"]:
            for tbl in merged_det["vacancyTables"]:
                ec = next((i for i, h in enumerate(tbl.get("headers", [])) if re.search(r"Eligibility|Qualification|Education|Degree", h, re.I)), -1)
                if ec >= 0 and tbl.get("rows"):
                    qual = tbl["rows"][0][ec] if ec < len(tbl["rows"][0]) else ""
                    if qual:
                        break
        if qual:
            qual = re.sub(r"^[^:]{2,35}:\s*", "", qual).strip()
            it["qualification"] = (qual[:68] + "...") if len(qual) > 70 else qual

        # Auto-route aggregator Bihar University updates into isolated Universities section
        u_match = detect_bihar_university(it.get("title", ""))
        if u_match:
            it["category"] = "universities"
            it["univ"] = u_match
            it["source"] = u_match
            it["isBihar"] = True
            um = extract_univ_meta(it.get("title", ""), "")
            it["uPurpose"] = um["purpose"]
            it["uCourse"] = um["course"]
            it["uSem"] = um["sem"]
            it["uSession"] = um["session"]

        details_map[it["id"]] = merged_det
        active.append(it)

    # Preserve recent Scholarship/Scheme/Bihar items from existing public feeds if a remote cloud runner couldn't reach all Indian portals
    old_feeds_path = PUB_DATA_DIR / "feeds.json"
    old_det_path = PUB_DATA_DIR / "details_cache.json"
    if old_feeds_path.exists():
        try:
            old_f = json.loads(old_feeds_path.read_text(encoding="utf-8"))
            old_det = json.loads(old_det_path.read_text(encoding="utf-8")) if old_det_path.exists() else {}
            cur_ids = {x.get("id") for x in active}
            cur_keys = {canonical_exam_key(x.get("title", ""), x.get("category", ""), x.get("advtNo", "")) for x in active}
            now_ms = int(NOW_IST.timestamp() * 1000)
            cloud_partial = len(active) < 140
            for ox in (old_f.get("items") or []):
                oid = ox.get("id")
                ocat = ox.get("category", "")
                if not oid or oid in cur_ids or str(oid).startswith("buhs-"):
                    continue
                if ox.get("daysLeft") is not None and ox["daysLeft"] < 0 and ocat in ("forms", "offline_forms", "admission", "scholarships", "schemes"):
                    continue
                if ocat in ("scholarships", "schemes") or (ox.get("isBihar") and (now_ms - ox.get("sortTs", 0)) <= 14 * 86400 * 1000) or (cloud_partial and (now_ms - ox.get("sortTs", 0)) <= 14 * 86400 * 1000):
                    okey = canonical_exam_key(ox.get("title", ""), ocat, ox.get("advtNo", ""))
                    if okey not in cur_keys:
                        cur_ids.add(oid)
                        cur_keys.add(okey)
                        active.append(ox)
                        if oid in old_det and oid not in details_map:
                            details_map[oid] = old_det[oid]
        except Exception:
            pass

    active.sort(key=lambda x: x.get("sortTs", 0), reverse=True)
    used_slugs: set[str] = set()
    for it in active:
        it["slug"] = make_post_slug(it.get("title", ""), it.get("id", ""), used_slugs)
        if it["id"] in details_map:
            details_map[it["id"]]["slug"] = it["slug"]
            det_it = details_map[it["id"]]
            det_it["shortInfo"] = clean_short_info(
                det_it.get("shortInfo", ""),
                title=it.get("title", ""),
                cat=it.get("category", "forms"),
                official_domain=it.get("officialDomain", ""),
                last_date=it.get("lastDate", ""),
                total_post=det_it.get("totalPost", ""),
                advt_no=it.get("advtNo", ""),
            )
            if not det_it.get("howToApply"):
                det_it["howToApply"] = build_how_to_apply(
                    it.get("title", ""),
                    it.get("category", "forms"),
                    it.get("officialDomain", ""),
                    advt_no=it.get("advtNo", ""),
                    has_login=bool(it.get("loginUrl")),
                    has_pay=bool(it.get("paymentUrl")),
                )

    (PUB_DATA_DIR / "details_cache.json").write_text(json.dumps(details_map, ensure_ascii=False), encoding="utf-8")

    feeds_payload = {
        "schemaVer": 10,
        "fetchedAt": NOW_IST.strftime("%d %b %Y, %I:%M:%S %p") + " IST",
        "fetchedIso": NOW_IST.isoformat(),
        "count": len(active),
        "expiredHidden": expired_hidden,
        "droppedNonOfficial": dropped_non_official,
        "items": active,
    }
    (PUB_DATA_DIR / "feeds.json").write_text(json.dumps(feeds_payload, ensure_ascii=False), encoding="utf-8")

    # Sync custom_items.json with slugs & config.json (+ logo if uploaded locally) into public/data/
    custom_for_sitemap = []
    if (DATA_DIR / "custom_items.json").exists():
        c_list = json.loads((DATA_DIR / "custom_items.json").read_text(encoding="utf-8"))
        for ci in c_list:
            ci["slug"] = make_post_slug(ci.get("title", ""), ci.get("id", ""), used_slugs)
            if not ci.get("adminOnly"):
                custom_for_sitemap.append(ci)
        (DATA_DIR / "custom_items.json").write_text(json.dumps(c_list, ensure_ascii=False, indent=2), encoding="utf-8")
        (PUB_DATA_DIR / "custom_items.json").write_text(json.dumps(c_list, ensure_ascii=False, indent=2), encoding="utf-8")

    # Generate SEO sitemap.xml
    site_origin = "https://sargamcafe.pages.dev"
    today_iso = NOW_IST.strftime("%Y-%m-%d")
    url_nodes = [
        f"  <url><loc>{site_origin}/</loc><lastmod>{today_iso}</lastmod><changefreq>hourly</changefreq><priority>1.0</priority></url>",
        f"  <url><loc>{site_origin}/about-us</loc><lastmod>{today_iso}</lastmod><changefreq>monthly</changefreq><priority>0.5</priority></url>",
        f"  <url><loc>{site_origin}/contact-us</loc><lastmod>{today_iso}</lastmod><changefreq>monthly</changefreq><priority>0.5</priority></url>",
        f"  <url><loc>{site_origin}/privacy-policy</loc><lastmod>{today_iso}</lastmod><changefreq>monthly</changefreq><priority>0.5</priority></url>",
        f"  <url><loc>{site_origin}/disclaimer</loc><lastmod>{today_iso}</lastmod><changefreq>monthly</changefreq><priority>0.5</priority></url>",
    ]
    for post_it in custom_for_sitemap + active:
        pslug = post_it.get("slug") or make_post_slug(post_it.get("title", ""), post_it.get("id", ""))
        ts_val = post_it.get("sortTs") or 0
        lm = datetime.datetime.fromtimestamp(ts_val / 1000, IST).strftime("%Y-%m-%d") if ts_val else today_iso
        url_nodes.append(f"  <url><loc>{site_origin}/post/{pslug}</loc><lastmod>{lm}</lastmod><changefreq>daily</changefreq><priority>0.8</priority></url>")
    sitemap_xml = '<?xml version="1.0" encoding="UTF-8"?>\n<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">\n' + "\n".join(url_nodes) + "\n</urlset>\n"
    (PUB_DIR / "sitemap.xml").write_text(sitemap_xml, encoding="utf-8")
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
