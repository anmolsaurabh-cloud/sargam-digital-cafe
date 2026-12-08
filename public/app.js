const state = {
  isStatic: false,
  hasApi: false,
  serverMode: 'static',
  hasStore: false,
  isAdmin: false,
  adminUser: '',
  authInitialized: true,
  feeds: [],
  custom: [],
  config: {},
  category: 'all',
  univFilter: 'all',
  univPurpose: 'all',
  biharFilter: 'all',
  portalFilter: 'all',
  qualFilter: 'all',
  freshFilter: 'active',
  tagFilter: 'all',
  sortBy: 'bihar_latest',
  lang: localStorage.getItem('sdc_lang') || 'en',
  simpleMode: localStorage.getItem('sdc_simple') === '1' || new URLSearchParams(location.search).get('simple') === '1',
  anRange: 'daily',
  analyticsData: null,
  onlySaved: false,
  viewMode: localStorage.getItem('sdc_view') || 'grid',
  bookmarks: new Set(JSON.parse(localStorage.getItem('sdc_bookmarks') || '[]')),
  docChecks: JSON.parse(localStorage.getItem('sdc_doc_checks') || '{}'),
  query: '',
  expiredHidden: 0,
  seenIds: new Set(JSON.parse(localStorage.getItem('sdc_seen_ids') || '[]')),
  unreadItems: []
};

const CAT_LABELS = {
  bihar_special: 'Special Bihar',
  jaruri_services: 'Jaruri Service',
  universities: 'Bihar University',
  forms: 'Form / Vacancy',
  admit_cards: 'Admit Card',
  answer_keys: 'Answer Key',
  admission: 'Admission',
  scholarships: 'Scholarship',
  offline_forms: 'Offline Form',
  schemes: 'Govt Scheme',
  govt_portals: 'Portal / Budget & PLI',
  results: 'Result / Key',
  resume_tools: 'Resume & Photo',
  bg_remover: 'HD BG Remover'
};

function esc(str) {
  return String(str || '').replace(/[&<>"']/g, c => ({
    '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;'
  }[c]));
}

function showToast(msg) {
  const wrap = document.getElementById('toastContainer');
  const el = document.createElement('div');
  el.className = 'toast';
  el.textContent = msg;
  wrap.appendChild(el);
  setTimeout(() => el.remove(), 3800);
}

function updateClock() {
  document.getElementById('liveClock').textContent = new Date().toLocaleTimeString('en-IN', {
    hour: '2-digit', minute: '2-digit', second: '2-digit'
  });
}

async function fetchJson(url, opts = {}) {
  const res = await fetch(url, { credentials: 'same-origin', cache: 'no-store', ...opts });
  const data = await res.json().catch(() => ({}));
  if (!res.ok) throw new Error(data.error || `HTTP ${res.status}`);
  return data;
}

function applyTheme(theme) {
  const isDark = theme === 'dark';
  document.body.classList.toggle('dark', isDark);
  document.getElementById('btnThemeToggle').textContent = isDark ? '☀️' : '🌙';
  localStorage.setItem('sdc_theme', theme);
}
applyTheme(localStorage.getItem('sdc_theme') || 'light');
document.getElementById('btnThemeToggle').addEventListener('click', () => {
  applyTheme(document.body.classList.contains('dark') ? 'light' : 'dark');
});

function applyConfig(cfg) {
  state.config = cfg || {};
  document.getElementById('cafeNameTitle').textContent = cfg.cafeName || 'Sargam Digital Cafe';
  document.title = `${cfg.cafeName || 'Sargam Digital Cafe'} — Portal`;
  document.getElementById('cafeTagline').textContent = cfg.tagline || 'Online Forms • Bihar RTPS & EPDS 2.0 • Magadh / PPU / Patna Univ • Scholarships • Schemes';
  document.getElementById('cafeContactDisplay').textContent = cfg.phone ? `📞 ${cfg.phone}` : '';

  const logoImg = document.getElementById('cafeLogoImg');
  const logoFb = document.getElementById('cafeLogoFallback');
  const modalImg = document.getElementById('modalLogoImg');
  const modalPh = document.getElementById('modalLogoPlaceholder');

  const logoSrc = cfg.logoUrl
    ? `${cfg.logoUrl}`
    : (cfg.logoFile ? `${state.serverMode === 'local' ? '/logo' : './logo'}/${cfg.logoFile}?t=${Date.now()}` : '');

  if (logoSrc) {
    logoImg.src = logoSrc;
    logoImg.classList.remove('hidden');
    logoFb.classList.add('hidden');
    modalImg.src = logoSrc;
    modalImg.classList.remove('hidden');
    modalPh.classList.add('hidden');
  } else {
    logoImg.classList.add('hidden');
    logoFb.classList.remove('hidden');
    modalImg.classList.add('hidden');
    modalPh.classList.remove('hidden');
  }
}

const SECTION_TOGGLES = [
  { id: 'closing_soon', label: '⏰ Closing in 5 Days' },
  { id: 'bihar_special', label: '🗺️ Special Bihar' },
  { id: 'jaruri_services', label: '⚡ Jaruri Services' },
  { id: 'universities', label: '🏫 Bihar Universities' },
  { id: 'forms', label: '📋 Forms & Jobs' },
  { id: 'admission', label: '🎓 Admission' },
  { id: 'admit_cards', label: '🎫 Admit Cards' },
  { id: 'answer_keys', label: '🔑 Answer Keys' },
  { id: 'scholarships', label: '🎓 Scholarships' },
  { id: 'offline_forms', label: '📝 Offline Forms' },
  { id: 'schemes', label: '🏛️ Govt Schemes' },
  { id: 'govt_portals', label: '🏢 Govt Portals & Budget/PLI' },
  { id: 'results', label: '📊 Results' },
  { id: 'resume_tools', label: '📄 Resume, Biodata & AI Photo' },
  { id: 'bg_remover', label: '✂️ HD BG Remover' },
  { id: 'pinned', label: '★ Pinned Tab' },
  { id: 'doc_scanner', label: '📑 Doc & ID Scanner' }
];

const DEFAULT_LOCKED_AI = ['resume_tools', 'bg_remover', 'doc_scanner'];

function getHiddenSet() {
  if (Array.isArray(state.config.hiddenSections)) {
    return new Set(state.config.hiddenSections);
  }
  return new Set(DEFAULT_LOCKED_AI);
}

function isItemHiddenForVisitor(it, hidden) {
  if (it.adminOnly) return true;
  if (hidden.has(it.category)) return true;
  if (hidden.has('doc_scanner') && it.url === './doc-scanner.html') return true;
  if ((hidden.has('resume_tools') || hidden.has('doc_scanner')) && /(?:#ai-photo-maker|resume\.html|biodata\.html|photo-sheet\.html|doc-scanner\.html)/i.test(String(it.url || ''))) {
    return true;
  }
  return false;
}

function getItemSortTs(it) {
  if (typeof it.sortTs === 'number' && it.sortTs > 0) return it.sortTs;
  if (it.createdAt) {
    const t = Date.parse(it.createdAt);
    if (!Number.isNaN(t)) return t;
  }
  const pd = String(it.pubDate || '').trim();
  if (pd && !/^(Active\s*Portal|Portal|Recent)$/i.test(pd)) {
    const cleaned = pd.replace(/^(\d{2})-(\d{2})-(20\d{2})$/, '$3-$2-$1').replace(/(\d{2})-([A-Za-z]{3})-(\d{2})$/, '$1 $2 20$3');
    const t = Date.parse(cleaned);
    if (!Number.isNaN(t)) return t;
  }
  return 0;
}

function getAllItems() {
  const hidden = getHiddenSet();
  const customAll = state.custom.map(x => ({ ...x, isCustom: true }));
  const liveAll = state.feeds.map(x => ({ ...x, isCustom: false }));
  const THIRD_PARTY_PORTAL_RE = /(?:sarkariresult|sarkariexam|rojgarresult|riktiresult|resultbharat|fastjobsearchers|biharhelp|freejobalert|indgovtjobs|indiaexaminfo|sarkarijobfind|mysarkarinaukri)/i;
  const custom = state.isAdmin ? customAll : customAll.filter(x => !isItemHiddenForVisitor(x, hidden));
  const liveClean = liveAll.filter(x => !THIRD_PARTY_PORTAL_RE.test(String(x.url || '')));
  const live = state.isAdmin ? liveClean : liveClean.filter(x => !isItemHiddenForVisitor(x, hidden));

  const datedCustom = custom.filter(x => getItemSortTs(x) > 0);
  const staticCustom = custom.filter(x => getItemSortTs(x) === 0);
  const pinnedStatic = staticCustom.filter(x => x.pinned);
  const otherStatic = staticCustom.filter(x => !x.pinned);

  const livePlusDated = [...datedCustom, ...live].sort((a, b) => getItemSortTs(b) - getItemSortTs(a));

  const staticTopTabs = new Set(['pinned', 'jaruri_services', 'resume_tools', 'bg_remover', 'offline_forms']);
  if (staticTopTabs.has(state.category)) {
    return [...pinnedStatic, ...livePlusDated, ...otherStatic];
  }
  // Strict Latest-First priority: newest live/dated posts at very top, oldest -> static portals at bottom
  return [...livePlusDated, ...pinnedStatic, ...otherStatic];
}

function animateStatNum(id, target) {
  const el = document.getElementById(id);
  if (!el) return;
  const start = Number(el.dataset.val || 0);
  if (start === target) { el.textContent = target; return; }
  el.dataset.val = target;
  const t0 = performance.now();
  const dur = 280;
  function step(now) {
    const p = Math.min(1, (now - t0) / dur);
    el.textContent = Math.round(start + (target - start) * (1 - Math.pow(1 - p, 3)));
    if (p < 1) requestAnimationFrame(step);
  }
  requestAnimationFrame(step);
}

function isBiharItem(it) {
  if (!it) return false;
  if (it.isBihar) return true;
  if (it.category === 'bihar_special') return true;
  if (it.portalType === 'bihar_portal') return true;
  if (it.isBihar === false) return false;
  if (it.category === 'universities') return false;
  const hay = `${it.title || ''} ${it.url || ''} ${it.summary || ''}`;
  return /\bbihar\b|\bbpsc\b|\bbssc\b|\bcsbc\b|\bbpssc\b|\bbtsc\b|\bbeltron\b|\bofss\b|\bbceceb\b|\bmedhasoft\b|\bpmsonline\b|\brtps\b|\bepds\b|\bsmartpds\b|\bbhumi\b|\budyami\b|\belabharthi\b|\bnbpdcl\b|\bsbpdcl\b|\bpatna\b|\bdlrs\b|\b7nishchay\b|\.bihar\.gov\.in|\.bih\.nic\.in|onlinebssc|biharboard|mnssby|jeevika|karpoori/i.test(hay);
}

function getBiharSubType(it) {
  if (it.biharType) return it.biharType;
  if (it.category === 'scholarships' || /medhasoft|pms|protsahan|kanya\s*utthan|scholarship|credit\s*card/i.test(it.title || '')) return 'scholarships';
  if (it.category === 'schemes' || /udyami|7nishchay|nishchay|yojana|pension|labharthi|agriculture|kisan|jeevika|karpoori/i.test(it.title || '')) return 'schemes';
  if (it.category === 'jaruri_services' || it.category === 'offline_forms' || /rtps|epds|ration|bhumi|bijli|nbpdcl|sbpdcl|serviceonline|biharone/i.test(`${it.title} ${it.url}`)) return 'services';
  return 'vacancy';
}

function updateCounts(all) {
  const feedVisible = all.filter(x => x.category !== 'govt_portals');
  const cClosing = feedVisible.filter(x => x.closingSoon).length;
  const cBihar = feedVisible.filter(isBiharItem).length;
  const cUniv = all.filter(x => x.category === 'universities').length;
  const cForms = all.filter(x => x.category === 'forms').length;
  const cTools = all.filter(x => x.category === 'resume_tools').length;

  document.getElementById('countAll').textContent = feedVisible.length;
  document.getElementById('countClosing').textContent = cClosing;
  const bEl = document.getElementById('countBihar');
  if (bEl) bEl.textContent = cBihar;
  document.getElementById('countJaruri').textContent = all.filter(x => x.category === 'jaruri_services').length;
  document.getElementById('countUniv').textContent = cUniv;
  document.getElementById('countForms').textContent = cForms;
  document.getElementById('countAdmission').textContent = all.filter(x => x.category === 'admission').length;
  document.getElementById('countAdmit').textContent = all.filter(x => x.category === 'admit_cards').length;
  const akEl = document.getElementById('countAnswerKeys');
  if (akEl) akEl.textContent = all.filter(x => x.category === 'answer_keys').length;
  document.getElementById('countScholarships').textContent = all.filter(x => x.category === 'scholarships' || (x.category === 'bihar_special' && x.biharType === 'scholarships')).length;
  document.getElementById('countOffline').textContent = all.filter(x => x.category === 'offline_forms').length;
  document.getElementById('countSchemes').textContent = all.filter(x => x.category === 'schemes' || (x.category === 'bihar_special' && x.biharType === 'schemes')).length;
  const pEl = document.getElementById('countPortals');
  if (pEl) pEl.textContent = all.filter(x => x.category === 'govt_portals').length;
  document.getElementById('countResults').textContent = all.filter(x => x.category === 'results').length;
  document.getElementById('countResumeTools').textContent = cTools;
  document.getElementById('countBgRemover').textContent = all.filter(x => x.category === 'bg_remover').length;
  document.getElementById('countPinned').textContent = feedVisible.filter(x => x.pinned).length;

  animateStatNum('statClosing', cClosing);
  animateStatNum('statUniv', cUniv);
  animateStatNum('statForms', cForms);
  animateStatNum('statTools', cTools);

  const hidden = getHiddenSet();
  document.querySelectorAll('#heroStats [data-hero-cat]').forEach(card => {
    const cat = card.dataset.heroCat;
    card.classList.toggle('hidden', !state.isAdmin && hidden.has(cat));
  });
}

function renderTicker() {
  const hidden = getHiddenSet();
  const visibleFeeds = (state.isAdmin ? state.feeds : state.feeds.filter(x => !isItemHiddenForVisitor(x, hidden))).filter(x => x.category !== 'govt_portals');
  const urgent = visibleFeeds.filter(x => x.closingSoon).slice(0, 5);
  const recent = visibleFeeds.slice(0, 10);
  const top = [...urgent, ...recent].slice(0, 14);
  const note = state.config.tickerNote ? `<span>📢 ${esc(state.config.tickerNote)}</span>` : '';
  const links = top.map(it => `<a href="${esc(it.url)}" target="_blank" rel="noopener">${it.closingSoon ? '⏰' : '•'} ${esc(it.title)}</a>`).join(' ');
  document.getElementById('tickerContent').innerHTML = `${note} ${links || 'Sargam Digital Cafe Ready!'}`;
}

function renderNotifications() {
  const hidden = getHiddenSet();
  const badge = document.getElementById('notifCount');
  const list = document.getElementById('notifList');
  const rawUnread = state.isAdmin ? state.unreadItems : state.unreadItems.filter(x => !isItemHiddenForVisitor(x, hidden));
  const rawFeeds = state.isAdmin ? state.feeds : state.feeds.filter(x => !isItemHiddenForVisitor(x, hidden));
  const items = rawUnread.length ? rawUnread : rawFeeds.slice(0, 12);

  if (rawUnread.length > 0) {
    badge.textContent = rawUnread.length;
    badge.classList.remove('hidden');
  } else {
    badge.classList.add('hidden');
  }

  list.innerHTML = items.slice(0, 15).map((it, idx) => `
    <div class="notif-item" data-notif-idx="${idx}">
      <strong>${esc(it.title)}</strong>
      <small>${esc(CAT_LABELS[it.category] || 'Update')}${it.pubDate ? ` • ${esc(it.pubDate)}` : ''}</small>
    </div>
  `).join('') || '<div class="notif-item">No new alerts right now.</div>';

  list.querySelectorAll('[data-notif-idx]').forEach(el => {
    el.addEventListener('click', () => {
      const it = items[Number(el.dataset.notifIdx)];
      document.getElementById('notifDropdown').classList.add('hidden');
      if (it) openItemDetails(it);
    });
  });
}

let renderedList = [];
const detailCache = new Map();
let staticDetailsPromise = null;
let staticDetailsMap = null;
let lastFetchedIso = '';
let lastFeedCheckAt = 0;
let lastAutoForceAt = 0;
let syncingFollowupTimer = null;

async function getStaticDetailsMap(forceBust = false) {
  if (forceBust) {
    staticDetailsPromise = null;
    staticDetailsMap = null;
  }
  if (!staticDetailsPromise) {
    staticDetailsPromise = fetchJson(`./data/details_cache.json?t=${Date.now()}`)
      .then(m => { staticDetailsMap = m || {}; return staticDetailsMap; })
      .catch(() => { staticDetailsMap = {}; return staticDetailsMap; });
  }
  return staticDetailsPromise;
}

function getCardQualification(it) {
  if (it.qualification) return it.qualification;
  if (it.eligibility) return it.eligibility;
  const det = detailCache.get(it.id) || detailCache.get(it.url) || (staticDetailsMap && (staticDetailsMap[it.id] || staticDetailsMap[it.url]));
  if (det) {
    let raw = '';
    if (Array.isArray(det.eligibility) && det.eligibility.length) raw = det.eligibility[0];
    else if (Array.isArray(det.vacancyTables)) {
      for (const tbl of det.vacancyTables) {
        const ec = (tbl.headers || []).findIndex(h => /Eligibility|Qualification|Education|Degree/i.test(h));
        if (ec >= 0 && tbl.rows && tbl.rows[0] && tbl.rows[0][ec]) {
          raw = tbl.rows[0][ec];
          break;
        }
      }
    }
    if (raw) {
      raw = raw.replace(/^[^:]{2,35}:\s*/, '').trim();
      return raw.length > 74 ? `${raw.slice(0, 71)}...` : raw;
    }
  }
  const t = String(it.title || '');
  if (/\b10\+2\b|Inter\s*Level|Intermediate|\b12th\b/i.test(t)) return '10+2 (12th Pass)';
  if (/\b10th\b|Matric/i.test(t)) return '10th Pass (Matric)';
  if (/\bITI\b/i.test(t)) return '10th + ITI Trade';
  if (/Diploma|Polytechnic/i.test(t)) return 'Diploma / Engineering';
  if (/B\.?Ed\b/i.test(t)) return 'Graduation + B.Ed / D.El.Ed';
  if (/Graduate|Degree|CGL|PCS|UPSC/i.test(t)) return 'Bachelor Degree (Graduate)';
  return '';
}

async function getItemDetailsData(item) {
  if (detailCache.has(item.id)) return detailCache.get(item.id);
  if (detailCache.has(item.url)) return detailCache.get(item.url);
  if (item.isCustom) return null;
  if (!state.hasApi) {
    const map = await getStaticDetailsMap();
    const det = map[item.id] || map[item.url] || {
      ok: true,
      url: item.url,
      shortInfo: item.summary || 'Direct official portal link available below.',
      totalPost: item.seats || '',
      dates: item.lastDate ? [`Last Date / Notice: ${item.lastDate}`] : [],
      fees: item.fee ? [item.fee] : [],
      ageLimit: item.ageLimit ? [item.ageLimit] : [],
      eligibility: item.eligibility ? [item.eligibility] : [],
      vacancyTables: [],
      documents: item.docs ? item.docs.split(',').map(x => x.trim()).filter(Boolean) : [],
      highlights: [],
      actions: [{ label: 'Open Official Page', url: item.url }],
      applyUrl: item.url
    };
    detailCache.set(item.id, det);
    return det;
  }
  const det = await fetchJson(`/api/details?id=${encodeURIComponent(item.id || '')}&url=${encodeURIComponent(item.url)}`);
  detailCache.set(item.id, det);
  return det;
}

async function copyText(text) {
  try {
    await navigator.clipboard.writeText(text);
    return true;
  } catch {
    const ta = document.createElement('textarea');
    ta.value = text;
    ta.style.position = 'fixed';
    ta.style.opacity = '0';
    document.body.appendChild(ta);
    ta.select();
    const ok = document.execCommand('copy');
    ta.remove();
    return ok;
  }
}

function buildWhatsAppPost(item, det) {
  const cfg = state.config || {};
  const cafe = cfg.cafeName || 'Sargam Digital Cafe';
  const catName = CAT_LABELS[item.category] || 'Update';
  const lines = [];

  if (item.closingSoon) {
    lines.push(`⏰ *LAST DATE ALERT (${formatDaysLeft(item.daysLeft)})* ⏰`);
  }
  lines.push(`📢 *${catName.toUpperCase()} : ${item.title}*`);
  lines.push('');

  if (item.summary) {
    lines.push(`ℹ️ ${item.summary}`);
    lines.push('');
  } else if (det && det.shortInfo) {
    lines.push(`ℹ️ ${det.shortInfo}`);
    lines.push('');
  }

  if (item.category === 'universities' && (item.uPurpose || item.uCourse || item.uSem || item.uSession)) {
    lines.push(`🏫 *University Details:*`);
    if (item.uPurpose) lines.push(`• *Work / Type:* ${item.uPurpose}`);
    if (item.uCourse) lines.push(`• *Course:* ${item.uCourse}`);
    if (item.uSem) lines.push(`• *Semester / Part:* ${item.uSem}`);
    if (item.uSession) lines.push(`• *Session:* ${item.uSession}`);
    lines.push('');
  }

  // Dates
  const dateLines = [];
  if (det && det.dates && det.dates.length) {
    det.dates.slice(0, 5).forEach(d => dateLines.push(`• ${d}`));
  } else if (item.lastDate) {
    dateLines.push(`• *Last Date:* ${item.lastDate}`);
  }
  if (dateLines.length) {
    lines.push(`📅 *Important Dates (Start / Last Date):*`);
    lines.push(...dateLines);
    lines.push('');
  }

  // Fees
  const feeLines = [];
  if (det && det.fees && det.fees.length) {
    det.fees.slice(0, 6).forEach(f => feeLines.push(`• ${f}`));
  } else if (item.fee) {
    feeLines.push(`• ${item.fee}`);
  }
  if (feeLines.length) {
    lines.push(`💰 *Application Fee (Category-Wise):*`);
    lines.push(...feeLines);
    lines.push('');
  }

  // Seats / Vacancy Tables
  if (det && det.totalPost) {
    lines.push(`💺 *Total Vacancies:* *${det.totalPost}*`);
  } else if (item.seats) {
    lines.push(`💺 *Seats / Vacancy:* ${item.seats}`);
  }
  if (det && det.vacancyTables && det.vacancyTables.length) {
    det.vacancyTables.forEach(tbl => {
      if (tbl.rows && tbl.rows.length) {
        lines.push(`📊 *${tbl.title}:*`);
        tbl.rows.slice(0, 6).forEach(row => {
          const pairs = tbl.headers.map((h, i) => `${h}: ${row[i] || '-'}`).join(' | ');
          lines.push(`• ${pairs}`);
        });
      }
    });
    lines.push('');
  } else if (det && det.totalPost) {
    lines.push('');
  }

  // Eligibility & Age Limit
  const eligLines = [];
  if (det && det.eligibility && det.eligibility.length) {
    det.eligibility.slice(0, 4).forEach(e => eligLines.push(`• ${e}`));
  } else if (item.eligibility) {
    eligLines.push(`• ${item.eligibility}`);
  }
  if (det && det.ageLimit && det.ageLimit.length) {
    det.ageLimit.slice(0, 3).forEach(a => eligLines.push(`• Age: ${a}`));
  } else if (item.ageLimit) {
    eligLines.push(`• Age: ${item.ageLimit}`);
  }
  if (eligLines.length) {
    lines.push(`🎓 *Eligibility / Kon Apply Kar Sakta Hai:*`);
    lines.push(...eligLines);
    lines.push('');
  }

  // Documents Required
  const docLines = [];
  if (det && det.documents && det.documents.length) {
    det.documents.slice(0, 6).forEach(d => docLines.push(`• ${d}`));
  } else if (item.docs) {
    item.docs.split(',').map(x => x.trim()).filter(Boolean).forEach(d => docLines.push(`• ${d}`));
  }
  if (docLines.length) {
    lines.push(`📄 *Zaruri Documents (Kagazat):*`);
    lines.push(...docLines);
    lines.push('');
  }

  const applyLink = item.applyUrl || (det && det.applyUrl) || item.url;
  const officialSiteLink = item.officialUrl || (det && det.officialUrl) || '';
  lines.push(`🔗 *Direct Apply / Portal Link:*`);
  lines.push(applyLink);
  if (officialSiteLink && officialSiteLink !== applyLink) {
    lines.push(`🏛️ *Official Website:*`);
    lines.push(officialSiteLink);
  }
  lines.push('');
  lines.push(`━━━━━━━━━━━━━━━━━━━━`);
  lines.push(`🏪 *${cafe}*`);
  if (cfg.address) lines.push(`📍 ${cfg.address}`);
  if (cfg.phone) lines.push(`📞 *Contact / WhatsApp:* ${cfg.phone}`);
  lines.push(`✅ _Online Form, Admit Card, Scholarship & Bihar RTPS ke liye sampark karein!_`);

  return lines.join('\n');
}

function formatDaysLeft(days) {
  if (days === null || days === undefined) return '';
  if (days === 0) return 'Last Day Today!';
  if (days === 1) return '1 Day Left';
  return `${days} Days Left`;
}

function getOfficialDomainLabel(it) {
  if (it.officialDomain) return it.officialDomain;
  const u = it.officialUrl || it.url || '';
  const m = String(u).match(/^https?:\/\/([^/:?#]+)/i);
  return m ? m[1].toLowerCase() : '';
}

const CAT_LABELS_HI = {
  bihar_special: 'स्पेशल बिहार',
  jaruri_services: 'जरूरी सेवाएं',
  universities: 'बिहार विश्वविद्यालय',
  forms: 'ऑनलाइन फॉर्म / भर्ती',
  admit_cards: 'एडमिट कार्ड',
  answer_keys: 'उत्तर कुंजी (Answer Key)',
  admission: 'एडमिशन (प्रवेश)',
  scholarships: 'छात्रवृत्ति (Scholarship)',
  offline_forms: 'ऑफलाइन फॉर्म',
  schemes: 'सरकारी योजना',
  govt_portals: 'सरकारी पोर्टल / बजट / PLI',
  results: 'रिजल्ट / मेरिट लिस्ट',
  resume_tools: 'रिज्यूमे व फोटो',
  bg_remover: 'बैकग्राउंड रिमूवर'
};

function getCatLabel(cat) {
  if (state.lang === 'hi' && CAT_LABELS_HI[cat]) return CAT_LABELS_HI[cat];
  return CAT_LABELS[cat] || cat;
}

const TAG_LABELS = {
  upcoming_form: '📢 Upcoming Form',
  jobs: '💼 Jobs',
  admit_card: '🎫 Admit Card',
  exam_date: '📅 Exam Date',
  result: '🏆 Result',
  answer_key: '🔑 Answer Key',
  result_news: '📰 Result News',
  admission: '🎓 Admission',
  scholarship: '💸 Scholarship',
  govt_scheme: '🏛️ Govt Scheme',
  bihar_special: '📍 Bihar Special',
  offline_form: '📄 Offline Form'
};

function normTags(v) {
  if (Array.isArray(v)) return v;
  if (typeof v === 'string' && v.trim()) return [v.trim()];
  return [];
}

function getTagLabel(tag) {
  return TAG_LABELS[tag] || tag;
}

const I18N_TABS = {
  en: {
    all: 'All', closing_soon: '⏰ Closing in 5 Days', bihar_special: '🗺️ Special Bihar',
    jaruri_services: '⚡ Jaruri Services', universities: '🏫 Bihar Universities', forms: '📋 Forms & Jobs',
    admission: '🎓 Admission', admit_cards: '🎫 Admit Cards', answer_keys: '🔑 Answer Keys',
    scholarships: '🎓 Scholarships', offline_forms: '📝 Offline Forms', schemes: '🏛️ Govt Schemes',
    govt_portals: '🏢 Govt Portals & Budget/PLI', results: '📊 Results', pinned: '★ Pinned'
  },
  hi: {
    all: 'सभी (All)', closing_soon: '⏰ 5 दिन में अंतिम तिथि', bihar_special: '🗺️ स्पेशल बिहार',
    jaruri_services: '⚡ जरूरी सेवाएं', universities: '🏫 बिहार विश्वविद्यालय', forms: '📋 फॉर्म व नौकरियां',
    admission: '🎓 एडमिशन (प्रवेश)', admit_cards: '🎫 एडमिट कार्ड', answer_keys: '🔑 उत्तर कुंजी',
    scholarships: '🎓 छात्रवृत्ति', offline_forms: '📝 ऑफलाइन फॉर्म', schemes: '🏛️ सरकारी योजनाएं',
    govt_portals: '🏢 सरकारी पोर्टल व बजट/PLI', results: '📊 रिजल्ट', pinned: '★ पिन किए गए'
  }
};

function trUi(en, hi) {
  return state.lang === 'hi' ? hi : en;
}

function applySimpleMode() {
  document.body.classList.toggle('simple-mode', Boolean(state.simpleMode));
  const btn = document.getElementById('btnSimpleMode');
  if (btn) {
    btn.classList.toggle('active', Boolean(state.simpleMode));
    btn.textContent = state.simpleMode
      ? trUi('✨ Rich Mode', '✨ रिच मोड')
      : trUi('⚡ Simple', '⚡ सिंपल मोड');
  }
}

function applyLanguageUI() {
  const isHi = state.lang === 'hi';
  document.documentElement.lang = isHi ? 'hi' : 'en';
  const langBtn = document.getElementById('btnLangToggle');
  if (langBtn) {
    langBtn.classList.toggle('active', isHi);
    langBtn.textContent = isHi ? '🌐 English' : '🌐 हिंदी';
  }
  const tabMap = I18N_TABS[isHi ? 'hi' : 'en'];
  document.querySelectorAll('#tabsRow .tab[data-cat]').forEach(btn => {
    const c = btn.dataset.cat;
    const cntEl = btn.querySelector('.tab-cnt');
    if (tabMap[c] && cntEl) {
      btn.innerHTML = `${esc(tabMap[c])} `;
      btn.appendChild(cntEl);
    }
  });
  const sInp = document.getElementById('searchInput');
  if (sInp) {
    sInp.placeholder = isHi
      ? 'खोजें: बिहार DElEd, BPSC, छात्रवृत्ति, उत्तर कुंजी, RTPS, योजना, पोर्टल... (Ctrl+K)'
      : 'Search Magadh, PPU, Patna Univ, RTPS, EPDS 2.0, Answer Key, Scholarship... (Ctrl+K)';
  }
  const refBtn = document.getElementById('btnRefresh');
  if (refBtn) {
    const ico = refBtn.querySelector('#refreshIcon');
    refBtn.textContent = '';
    if (ico) refBtn.appendChild(ico);
    refBtn.append(document.createTextNode(isHi ? ' रीफ्रेश' : ' Refresh'));
  }
  const sortSel = document.getElementById('sortSelect');
  if (sortSel && sortSel.options.length >= 3) {
    sortSel.options[0].textContent = isHi ? '🇮🇳 बिहार सबसे पहले (ताज़ा)' : '🇮🇳 Bihar First (Latest)';
    sortSel.options[1].textContent = isHi ? '🆕 पूरे भारत में ताज़ा' : '🆕 Latest All-India';
    sortSel.options[2].textContent = isHi ? '⏰ सबसे कम समय शेष' : '⏰ Closing Soonest';
  }
  const updEl = document.querySelector('#btnNotifBell span:first-child');
  if (updEl) updEl.textContent = isHi ? 'अपडेट्स' : 'Updates';
  const metaEl = document.getElementById('metaInfo');
  if (metaEl) {
    metaEl.textContent = isHi
      ? 'पूरी जानकारी, जरूरी/वैकल्पिक दस्तावेज़ और आधिकारिक लिंक के लिए कार्ड खोलें • हर 1 घंटे में ऑटो-सिंक'
      : 'Click any card to read details, compulsory/optional documents & official links • Auto-sync every 1 hour';
  }
  applySimpleMode();
  syncAdminUI();
}

function getActionCtaLabel(it) {
  const applyU = it.applyUrl || it.url || '';
  if (applyU === '#ai-photo-maker' || /^\.\//.test(applyU)) return trUi('Open Tool ↗', 'टूल खोलें ↗');
  if (it.category === 'admit_cards' || /admit|hall-?ticket|exam\s*date|exam\s*city/i.test(it.title || '')) {
    return /\.pdf(\?|$)/i.test(applyU) ? trUi('Exam Notice ↗', 'परीक्षा सूचना ↗') : trUi('Admit Card ↗', 'एडमिट कार्ड ↗');
  }
  if (it.category === 'answer_keys' || /answer\s*key|response\s*sheet|provisional\s*key|objection/i.test(it.title || '')) {
    return /\.pdf(\?|$)/i.test(applyU) ? trUi('Answer Key PDF ↗', 'उत्तर कुंजी PDF ↗') : trUi('Answer Key ↗', 'उत्तर कुंजी ↗');
  }
  if (it.category === 'results' || /result|merit|score|cut\s*off/i.test(it.title || '')) {
    return /\.pdf(\?|$)/i.test(applyU) ? trUi('Result PDF ↗', 'रिजल्ट PDF ↗') : trUi('Check Result ↗', 'रिजल्ट देखें ↗');
  }
  if (/\.pdf(\?|$)/i.test(applyU)) return trUi('Notice PDF ↗', 'सूचना PDF ↗');
  if (it.category === 'offline_forms') return trUi('Offline Form ↗', 'ऑफलाइन फॉर्म ↗');
  if (it.category === 'govt_portals') return trUi('Open Portal / Details ↗', 'पोर्टल खोलें ↗');
  if (['forms', 'admission', 'scholarships', 'schemes'].includes(it.category)) return trUi('Apply Online ↗', 'ऑनलाइन आवेदन ↗');
  return trUi('Official Link ↗', 'आधिकारिक लिंक ↗');
}

function matchesQualFilter(it) {
  if (state.qualFilter === 'all') return true;
  const qText = `${getCardQualification(it)} ${it.title || ''} ${it.eligibility || ''}`.toLowerCase();
  if (state.qualFilter === '10th') return /\b10th\b|matric/i.test(qText);
  if (state.qualFilter === '12th') return /\b12th\b|10\+2|inter\b|intermediate/i.test(qText);
  if (state.qualFilter === 'grad') return /graduat|bachelor|\bb\.?a\b|\bb\.?sc\b|\bb\.?com\b|degree|upsc|bpsc|cgl|b\.?ed/i.test(qText);
  if (state.qualFilter === 'iti') return /\biti\b|diploma|polytechnic|b\.?tech|engineering|trade/i.test(qText);
  return true;
}

function buildCardActionPills(it) {
  const btns = [];
  const seenU = new Set();
  const addPill = (cls, label, href, title) => {
    if (!href || seenU.has(href)) return;
    seenU.add(href);
    btns.push(`<a class="mini-btn ${cls}" href="${esc(href)}" target="_blank" rel="noopener" title="${esc(title)}" data-direct="1">${esc(label)}</a>`);
  };

  if (it.category === 'admit_cards') {
    const admitU = it.admitCardUrl || it.applyUrl || it.url;
    addPill('btn-apply', /\.pdf(\?|$)/i.test(admitU) ? trUi('📅 Exam Notice ↗', '📅 परीक्षा सूचना ↗') : trUi('🎫 Admit Card ↗', '🎫 एडमिट कार्ड ↗'), admitU, 'Download Admit Card / Exam Notice');
    if (it.examCityUrl) addPill('btn-city', trUi('📍 Exam City ↗', '📍 परीक्षा शहर ↗'), it.examCityUrl, 'Check Exam City Intimation');
    if (it.loginUrl) addPill('btn-login', trUi('🔐 Login ↗', '🔐 लॉगिन ↗'), it.loginUrl, 'Candidate Login');
    if (it.notifUrl) addPill('btn-notif', trUi('📄 Notice PDF ↗', '📄 सूचना PDF ↗'), it.notifUrl, 'Official Exam Notification PDF');
    if (it.officialUrl) addPill('btn-official', trUi('🏛️ Official Site ↗', '🏛️ आधिकारिक साइट ↗'), it.officialUrl, 'Official Website');
  } else if (it.category === 'answer_keys') {
    const akU = it.answerKeyUrl || it.applyUrl || it.url;
    addPill('btn-apply', /\.pdf(\?|$)/i.test(akU) ? trUi('🔑 Answer Key PDF ↗', '🔑 उत्तर कुंजी PDF ↗') : trUi('🔑 Answer Key ↗', '🔑 उत्तर कुंजी ↗'), akU, 'Download Answer Key / Response Sheet');
    if (it.objectionUrl) addPill('btn-pay', trUi('📝 Raise Objection ↗', '📝 आपत्ति दर्ज करें ↗'), it.objectionUrl, 'Raise Objection');
    if (it.loginUrl) addPill('btn-login', trUi('🔐 Login ↗', '🔐 लॉगिन ↗'), it.loginUrl, 'Candidate Login');
    if (it.notifUrl) addPill('btn-notif', trUi('📄 Notice PDF ↗', '📄 सूचना PDF ↗'), it.notifUrl, 'Answer Key Notice PDF');
    if (it.officialUrl) addPill('btn-official', trUi('🏛️ Official Site ↗', '🏛️ आधिकारिक साइट ↗'), it.officialUrl, 'Official Website');
  } else if (it.category === 'results') {
    const resU = it.resultUrl || it.applyUrl || it.url;
    addPill('btn-apply', getActionCtaLabel(it), resU, 'Check Result / Merit List');
    if (it.loginUrl) addPill('btn-login', trUi('🔐 Login ↗', '🔐 लॉगिन ↗'), it.loginUrl, 'Candidate Login');
    if (it.notifUrl) addPill('btn-notif', trUi('📄 Result PDF ↗', '📄 रिजल्ट PDF ↗'), it.notifUrl, 'Official Result Notice PDF');
    if (it.officialUrl) addPill('btn-official', trUi('🏛️ Official Site ↗', '🏛️ आधिकारिक साइट ↗'), it.officialUrl, 'Official Website');
  } else {
    const applyU = it.applyUrl || it.url;
    addPill('btn-apply', getActionCtaLabel(it), applyU, 'Direct Apply / Form Link');
    if (it.loginUrl) addPill('btn-login', trUi('🔐 Login ↗', '🔐 लॉगिन ↗'), it.loginUrl, 'Candidate Login');
    if (it.paymentUrl) addPill('btn-pay', trUi('💳 Pay Fee ↗', '💳 शुल्क जमा ↗'), it.paymentUrl, 'Exam / Application Fee Payment');
    if (it.notifUrl) addPill('btn-notif', trUi('📄 Notice PDF ↗', '📄 सूचना PDF ↗'), it.notifUrl, 'Official Notification PDF');
    if (it.officialUrl) addPill('btn-official', trUi('🏛️ Official Site ↗', '🏛️ आधिकारिक साइट ↗'), it.officialUrl, 'Official Website');
  }
  const exLinks = Array.isArray(it.extraLinks) ? it.extraLinks : (it.extraLinks && it.extraLinks.url ? [it.extraLinks] : []);
  exLinks.forEach(lk => {
    if (lk && lk.url) addPill('btn-official', `${lk.label || 'Open Link'} ↗`, lk.url, lk.label || 'Additional Official Link');
  });
  return btns.join('');
}

function isItemExpired(it) {
  if (!it || it.category === 'govt_portals' || it.category === 'schemes' || it.category === 'scholarships') {
    // Scholarships/schemes only count as expired when an explicit numeric daysLeft < 0 exists
    return Boolean(it && it.daysLeft !== null && it.daysLeft !== undefined && Number(it.daysLeft) < 0);
  }
  if (it.daysLeft !== null && it.daysLeft !== undefined && Number(it.daysLeft) < 0) return true;
  if (/\(Closed\)/i.test(String(it.lastDate || ''))) return true;
  return false;
}

function matchesFreshFilter(it) {
  const closed = isItemExpired(it);
  if (state.freshFilter === 'active') return !closed;
  if (state.freshFilter === 'new') {
    if (closed) return false;
    const ts = getItemSortTs(it);
    const ageDays = ts > 0 ? (Date.now() - ts) / 86400000 : 999;
    return Boolean(it.isNew) || ageDays <= 7;
  }
  return true;
}

function renderCards() {
  const all = getAllItems();
  updateCounts(all);

  document.getElementById('univFilterRow').classList.toggle('hidden', state.category !== 'universities');
  const bihRow = document.getElementById('biharFilterRow');
  if (bihRow) bihRow.classList.toggle('hidden', state.category !== 'bihar_special');
  const porRow = document.getElementById('portalFilterRow');
  if (porRow) porRow.classList.toggle('hidden', state.category !== 'govt_portals');

  const savedCntEl = document.getElementById('savedCount');
  if (savedCntEl) savedCntEl.textContent = all.filter(it => state.bookmarks.has(it.id)).length;

  const q = state.query.trim().toLowerCase();
  renderedList = all.filter(it => {
    if (state.onlySaved && !state.bookmarks.has(it.id)) return false;
    if (state.category === 'all' && it.category === 'govt_portals') return false;
    if (state.category === 'pinned' && (!it.pinned || it.category === 'govt_portals')) return false;
    else if (state.category === 'closing_soon' && (!it.closingSoon || it.category === 'govt_portals')) return false;
    else if (state.category === 'bihar_special') {
      if (it.category === 'govt_portals' || !isBiharItem(it)) return false;
      if (state.biharFilter !== 'all' && getBiharSubType(it) !== state.biharFilter) return false;
    }
    else if (state.category === 'scholarships') {
      if (it.category !== 'scholarships' && !(it.category === 'bihar_special' && it.biharType === 'scholarships')) return false;
    }
    else if (state.category === 'schemes') {
      if (it.category !== 'schemes' && !(it.category === 'bihar_special' && it.biharType === 'schemes')) return false;
    }
    else if (state.category === 'govt_portals') {
      if (it.category !== 'govt_portals') return false;
      if (state.portalFilter !== 'all' && it.portalType !== state.portalFilter) return false;
    }
    else if (state.category !== 'all' && state.category !== 'pinned' && state.category !== 'closing_soon' && it.category !== state.category) return false;

    if (state.category === 'universities' && state.univFilter !== 'all') {
      if ((it.univ || it.source) !== state.univFilter) return false;
    }
    if (state.category === 'universities' && state.univPurpose !== 'all') {
      const pHay = `${it.uPurpose || ''} ${it.title || ''}`.toLowerCase();
      if (!pHay.includes(state.univPurpose.toLowerCase())) return false;
    }
    if (!matchesQualFilter(it)) return false;
    if (!matchesFreshFilter(it)) return false;
    if (state.tagFilter !== 'all') {
      const itags = normTags(it.tags);
      if (!itags.includes(state.tagFilter)) return false;
    }

    if (q) {
      const hay = `${it.title} ${it.advtNo || ''} ${it.amount || ''} ${it.startDate || ''} ${it.summary || ''} ${it.docs || ''} ${it.univ || ''} ${it.badge || ''} ${it.uPurpose || ''} ${it.uCourse || ''} ${it.uSem || ''} ${it.uSession || ''} ${CAT_LABELS[it.category] || ''}`.toLowerCase();
      if (!hay.includes(q)) return false;
    }
    return true;
  });

  if (state.category === 'closing_soon' || state.sortBy === 'closing') {
    renderedList.sort((a, b) => {
      const ea = isItemExpired(a) ? 1 : 0;
      const eb = isItemExpired(b) ? 1 : 0;
      if (ea !== eb) return ea - eb;
      return (a.daysLeft ?? 999) - (b.daysLeft ?? 999) || (isBiharItem(b) ? 1 : 0) - (isBiharItem(a) ? 1 : 0) || getItemSortTs(b) - getItemSortTs(a);
    });
  } else if (state.sortBy === 'bihar_latest' || !['pinned', 'jaruri_services', 'resume_tools', 'bg_remover', 'offline_forms'].includes(state.category)) {
    renderedList.sort((a, b) => {
      const ea = isItemExpired(a) ? 1 : 0;
      const eb = isItemExpired(b) ? 1 : 0;
      if (ea !== eb) return ea - eb;
      if (state.sortBy !== 'latest') {
        const bb = isBiharItem(b) ? 1 : 0;
        const ba = isBiharItem(a) ? 1 : 0;
        if (bb !== ba) return bb - ba;
      }
      const tb = getItemSortTs(b);
      const ta = getItemSortTs(a);
      if (tb !== ta) return tb - ta;
      return (b.pinned ? 1 : 0) - (a.pinned ? 1 : 0);
    });
  }

  const vBadge = document.getElementById('verifiedCounterChip');
  if (vBadge) {
    vBadge.textContent = trUi(`🛡️ ${renderedList.length} Verified Official Posts`, `🛡️ ${renderedList.length} सत्यापित आधिकारिक पोस्ट`);
  }

  const grid = document.getElementById('cardsGrid');
  grid.classList.toggle('list-view', state.viewMode === 'list');
  if (renderedList.length === 0) {
    grid.innerHTML = `<div class="empty-state">Is filter me koi matching item nahi mila. Search / Filter clear karein${state.isAdmin ? ' ya "+ Add Link" se add karein' : ''}.</div>`;
    return;
  }

  grid.innerHTML = renderedList.map((it, idx) => {
    const qual = getCardQualification(it);
    const isSaved = state.bookmarks.has(it.id);
    const advtTxt = it.advtNo || '';
    const notifDateTxt = it.pubDate && !/^(Active\s*Portal|Portal|Recent)$/i.test(it.pubDate) ? it.pubDate : '';
    const startTxt = it.startDate || '';
    const lastTxt = it.lastDate || it.dateWindow || '';
    const amountTxt = String(it.amount || '').replace(/,\s*$/, '');
    const actionPillsHtml = buildCardActionPills(it);

    return `
    <article class="item-card" data-idx="${idx}" data-cat="${esc(it.category)}" style="--stagger:${Math.min(idx, 12)}">
      <div>
        <div class="card-top">
          <div class="badge-row">
            <span class="cat-badge cat-${esc(it.category)}">${esc(getCatLabel(it.category))}</span>
            ${isBiharItem(it) ? '<span class="new-tag" style="background:rgba(249,115,22,.14);color:#c2410c;border-color:rgba(249,115,22,.35)">BIHAR</span>' : ''}
            ${it.closingSoon ? `<span class="urgent-tag">${esc(formatDaysLeft(it.daysLeft))}</span>` : ''}
            ${it.isNew && !it.closingSoon ? '<span class="new-tag">NEW</span>' : ''}
            ${advtTxt ? `<span class="advt-badge" title="Advertisement / Gyapank Number">📋 ${trUi('Advt', 'विज्ञापन')}: ${esc(advtTxt)}</span>` : ''}
          </div>
          <button type="button" class="mini-btn btn-bm ${isSaved ? 'saved' : ''}" data-bm="${esc(it.id)}" title="${isSaved ? 'Remove from Saved' : 'Bookmark / Save Form'}">${isSaved ? '🔖' : '☆'}</button>
        </div>
        <h3 class="card-title"><a class="card-title-link" href="${esc(getPostUrlClient(it))}">${esc(it.title)}</a></h3>
        ${(startTxt || notifDateTxt || lastTxt || amountTxt) ? `
          <div class="card-dates-row">
            ${startTxt ? `<span class="cd-pill cd-start">🟢 ${trUi('Start', 'शुरू')}: <b>${esc(startTxt)}</b></span>` : ''}
            ${(!startTxt && notifDateTxt) ? `<span class="cd-pill cd-notif">📅 ${trUi('Notice', 'सूचना')}: <b>${esc(notifDateTxt)}</b></span>` : ''}
            ${lastTxt ? `<span class="cd-pill cd-last">⏳ ${trUi('Last Date', 'अंतिम तिथि')}: <b>${esc(lastTxt)}</b></span>` : ''}
            ${amountTxt ? `<span class="cd-pill cd-amount">💰 <b>${esc(amountTxt)}</b></span>` : ''}
          </div>
        ` : ''}
        ${it.verificationNote ? `<div class="source-match-pill">${esc(it.verificationNote)}</div>` : ''}
        ${qual && (!it.isCustom || ['bihar_special', 'scholarships', 'schemes', 'govt_portals'].includes(it.category)) ? `<div class="qual-pill">🎓 <span><b>${it.category === 'govt_portals' ? 'Ministry / Scope' : 'Eligibility'}:</b> ${esc(qual)}</span></div>` : ''}
        ${it.category === 'universities' && (it.uPurpose || it.uCourse || it.uSem || it.uSession) ? `
          <div class="univ-meta-chips">
            ${it.uPurpose ? `<span class="um-chip um-purpose">📌 ${esc(it.uPurpose)}</span>` : ''}
            ${it.uCourse ? `<span class="um-chip um-course">🎓 ${esc(it.uCourse)}</span>` : ''}
            ${it.uSem ? `<span class="um-chip um-sem">📚 ${esc(it.uSem)}</span>` : ''}
            ${it.uSession ? `<span class="um-chip um-session">🗓️ ${esc(it.uSession)}</span>` : ''}
          </div>
        ` : ''}
        <div class="card-quick-links">${actionPillsHtml}</div>
        ${normTags(it.tags).length ? `<div class="card-tags-row">${normTags(it.tags).map(t => `<button type="button" class="post-tag-badge" data-filter-tag="${esc(t)}" title="Filter by ${esc(getTagLabel(t))}">${esc(getTagLabel(t))}</button>`).join('')}</div>` : ''}
        ${it.summary ? `<p class="card-summary">${esc(it.summary)}</p>` : ''}
      </div>

      <div class="card-footer">
        <div>
          <span>${esc(it.badge || 'Details ke liye card kholein')}</span>
        </div>
        <div class="card-btns">
          ${it.isCustom && state.isAdmin ? `
            <button class="mini-btn ${it.adminOnly ? 'admin-only-on' : ''}" data-admonly="${esc(it.id)}" title="${it.adminOnly ? 'Sirf Admin me hai (Click to show Normal users)' : 'Normal + Admin dono me hai (Click for Admin Only)'}">${it.adminOnly ? '🔒' : '👁️'}</button>
            <button class="mini-btn ${it.pinned ? 'pinned' : ''}" data-pin="${esc(it.id)}" title="Pin / Unpin">★</button>
            <button class="mini-btn del" data-del="${esc(it.id)}" title="Delete">🗑</button>
          ` : ''}
          <a class="mini-btn open-page-link" href="${esc(getPostUrlClient(it))}" title="${trUi('Open Full SEO Detail Page', 'पूरा विवरण पेज खोलें')}">Open Page ↗</a>
          <button class="mini-btn wa" data-wa="${idx}" title="Copy WhatsApp Post">📲 WhatsApp</button>
        </div>
      </div>
    </article>`;
  }).join('');
}

function renderWhatsAppBox(waText) {
  const waHref = `https://wa.me/?text=${encodeURIComponent(waText)}`;
  return `
    <div class="wa-box">
      <div class="wa-head">
        <h4>📲 WhatsApp Group Post (Ready to Share)</h4>
        <div class="det-actions" style="margin:0">
          <button class="btn btn-wa" id="btnCopyWaPost">📋 Copy Post</button>
          <a class="btn btn-success" id="btnOpenWaWeb" href="${esc(waHref)}" target="_blank" rel="noopener">💬 Send WhatsApp</a>
        </div>
      </div>
      <textarea class="wa-textarea" id="waPostText">${esc(waText)}</textarea>
    </div>
  `;
}

function wireWhatsAppBox(body) {
  const ta = body.querySelector('#waPostText');
  const copyBtn = body.querySelector('#btnCopyWaPost');
  const sendBtn = body.querySelector('#btnOpenWaWeb');
  if (!ta) return;
  ta.addEventListener('input', () => {
    if (sendBtn) sendBtn.href = `https://wa.me/?text=${encodeURIComponent(ta.value)}`;
  });
  if (copyBtn) {
    copyBtn.addEventListener('click', async () => {
      const ok = await copyText(ta.value);
      showToast(ok ? '✅ WhatsApp Post copy ho gaya! Group me paste karein.' : 'Copy failed — text select karke Ctrl+C karein.');
    });
  }
}

function splitDocsClientSide(docsArr, item) {
  const optRx = /caste|category|sc\/st|\bobc\b|\bncl\b|non-?creamy|\bews\b|income|domicile|niwas|residence|divyang|\bpwd\b|udid|ex-?serviceman|experience|\bnoc\b|\bncc\b|sports|marriage|affidavit|depend|applicable|optional/i;
  const req = [], opt = [];
  (docsArr || []).forEach(d => {
    const c = String(d || '').trim();
    if (!c) return;
    if (optRx.test(c)) {
      const low = c.toLowerCase();
      let reason = trUi('Sirf laagu hone (reservation / special category / scholarship) par chahiye — sabhi ke liye compulsory nahi.', 'केवल लागू होने (आरक्षण / विशेष श्रेणी / छात्रवृत्ति) पर आवश्यक — सभी के लिए अनिवार्य नहीं।');
      if (low.includes('ews')) reason = trUi('Sirf General-EWS 10% reservation aur fee chhoot ke liye.', 'केवल जनरल-EWS 10% आरक्षण और शुल्क छूट के लिए।');
      else if (low.includes('ncl') || low.includes('non-creamy')) reason = trUi('BC/OBC Non-Creamy Layer quota aur age chhoot ke liye.', 'BC/OBC नॉन-क्रीमी लेयर आरक्षण और आयु छूट के लिए।');
      else if (low.includes('caste') || low.includes('sc/st') || low.includes('obc')) reason = trUi('Sirf Reserved Category (BC/EBC/SC/ST) quota ya scholarship ke liye.', 'केवल आरक्षित वर्ग (BC/EBC/SC/ST) आरक्षण या छात्रवृत्ति के लिए।');
      else if (low.includes('niwas') || low.includes('domicile') || low.includes('residence')) reason = trUi('Bihar / State quota ya state yojana/scholarship ke liye.', 'बिहार / राज्य निवासी कोटा या राज्य योजना के लिए।');
      else if (low.includes('income')) reason = trUi('Scholarship income limit ya EWS/NCL banwane ke liye.', 'छात्रवृत्ति आय सीमा या EWS/NCL बनवाने के लिए।');
      opt.push({ name: c, reason });
    } else {
      req.push(c);
    }
  });
  return { req, opt };
}

function getPostSlugClient(item) {
  if (item && item.slug) return item.slug;
  let s = String((item && item.title) || '').replace(/^(?:BPSC\s*Official|BSSC\s*Official|BPSSC\s*Official|BTSC\s*Official)\s*:\s*/i, '');
  s = s.replace(/\|\s*Last\s*Date.*$/i, '').replace(/\[[^\]]+\]/g, ' ').replace(/&/g, ' and ').toLowerCase();
  s = s.replace(/[^a-z0-9]+/g, '-').replace(/^-+|-+$/g, '');
  if (s.length > 72) {
    const cut = s.slice(0, 72);
    s = s[72] && s[72] !== '-' && cut.includes('-') ? cut.slice(0, cut.lastIndexOf('-')) : cut;
    s = s.replace(/^-+|-+$/g, '');
  }
  if (s.length < 6) {
    const tail = String((item && item.id) || 'update').toLowerCase().replace(/[^a-z0-9]+/g, '-').replace(/^-+|-+$/g, '');
    s = tail ? `post-${tail}` : 'sargam-update';
  }
  return s;
}

function getPostUrlClient(item) {
  const slug = encodeURIComponent(getPostSlugClient(item));
  if (typeof window !== 'undefined' && window.location.hostname.endsWith('github.io')) {
    return `https://sargamcafe.pages.dev/post/${slug}`;
  }
  return `/post/${slug}`;
}

function cleanShortInfoClient(raw, item) {
  let txt = String(raw || '').replace(/\s+/g, ' ').trim();
  txt = txt.replace(/^(?:Short\s*Information|Post\s*(?:Name|Brief)\s*:?)\s*[\-–:]*\s*/i, '').trim();
  if (txt.endsWith('...') || txt.endsWith('…')) {
    const wo = txt.replace(/[.…\s]+$/, '');
    const idx = Math.max(wo.lastIndexOf('.'), wo.lastIndexOf('।'));
    if (idx >= 60) txt = wo.slice(0, idx + 1);
    else txt = wo.includes(' ') ? `${wo.slice(0, wo.lastIndexOf(' ')).replace(/[,;:\-]+$/, '')}.` : '';
  }
  if (txt.length >= 45) return txt;
  const cleanTitle = String((item && item.title) || '').replace(/\|\s*Last\s*Date.*$/i, '').trim();
  const dom = (item && item.officialDomain) || 'the official portal';
  return `The concerned department has published ${cleanTitle} on ${dom}. Applicants can verify the advertisement number, important dates, required documents, and step-by-step instructions below before visiting the official website.`;
}

function buildHowToApplySection(item, det) {
  const steps = (det && Array.isArray(det.howToApply) && det.howToApply.length)
    ? det.howToApply
    : (item.category === 'admit_cards'
      ? [
          `Open the verified official portal (${item.officialDomain || 'Official Portal'}) from the action links above.`,
          'Click on the Download Admit Card / Exam City link.',
          'Enter your Registration Number / Roll Number, Date of Birth, and Captcha.',
          'Verify Exam Date, Shift, Center, and print an A4 copy along with your original Aadhaar / Photo ID.',
        ]
      : item.category === 'results'
        ? [
            `Visit the official website (${item.officialDomain || 'Official Portal'}) via the link banner above.`,
            'Select the Result / Merit List / Scorecard download link.',
            'Search your Roll Number in the PDF or log in with Registration ID & DOB.',
            'Print or save your Scorecard PDF for counselling and document verification.',
          ]
        : item.category === 'answer_keys'
          ? [
              `Open the official portal (${item.officialDomain || 'Official Portal'}) and download the Answer Key PDF.`,
              'Log in with Registration Number and Password if a candidate response sheet is required.',
              'Match your question paper booklet series carefully against the official key.',
              'Submit online objections before the deadline if any answer requires challenge.',
            ]
          : [
              `Open the verified official portal (${item.officialDomain || 'Official Portal'}) and read the full Notification PDF carefully.`,
              'Check eligibility qualification, age limit, category seats, and fee rules before applying.',
              'Prepare clean scans of Passport Photo, Signature, Aadhaar / Photo ID, and required certificates.',
              'Complete Registration and Candidate Login, fill all details accurately, and upload scanned documents.',
              'Pay the application fee online (if applicable), submit finally, and save the Final Confirmation PDF.',
            ]);
  return `
    <div class="det-box how-to-apply-box">
      <h4>📝 ${trUi('How to Apply / Download (Step-by-Step)', 'आवेदन / डाउनलोड कैसे करें (चरण-दर-चरण)')}</h4>
      <ol class="how-steps-list">${steps.map(s => `<li>${esc(s)}</li>`).join('')}</ol>
    </div>`;
}

function cleanDocStrClient(raw) {
  let s = String(raw || '').replace(/\s+/g, ' ').trim();
  s = s.replace(/^(?:Kindly\s*)?(?:Check\s*(?:and|&)?\s*(?:Collect|College)|Ready\s*(?:and\s*)?Scan|Collect|College)\s*(?:the\s*)?(?:All\s*)?(?:Documents?|Form)?\s*(?:Related\s*to\s*(?:Recruitment|Application)\s*Form)?\s*[\-–—:]*\s*/i, '').trim();
  s = s.replace(/^(?:Kindly\s*Check\s*(?:and|&)?\s*(?:Collect|College)\s*(?:the)?\s*[\-–—:]*\s*)/i, '').trim();
  s = s.replace(/,?\s*\b(?:Etc\.?|All\s*Document|Basic\s*Details)\b\.?/gi, '').replace(/^[\s,.\-–:]+|[\s,.\-–:]+$/g, '');
  if (!s || /^(?:Document|Documents|Required\s*Documents?|College\s*the\s*All\s*Document|Check\s*All|Kindly\s*Check)$/i.test(s)) return '';
  if (/Sarkari\s*Result|Read\s*(?:the\s*)?(?:Full\s*)?Notification|Before\s*(?:Apply|Submit)|Check\s*Your\s*Details\s*Before/i.test(s)) return '';
  return s.charAt(0).toUpperCase() + s.slice(1);
}

function buildInteractiveDocChecklist(itemId, docsArr, docsReq = null, docsOpt = null, itemObj = null) {
  let reqList = Array.isArray(docsReq) && docsReq.length ? docsReq.map(cleanDocStrClient).filter(Boolean) : [];
  let optList = Array.isArray(docsOpt) && docsOpt.length ? docsOpt.map(o => typeof o === 'string' ? cleanDocStrClient(o) : ({ ...o, name: cleanDocStrClient(o.name) })).filter(o => (typeof o === 'string' ? o : o.name)) : [];
  if (!reqList.length && !optList.length) {
    if (!docsArr || !docsArr.length) return '';
    const sp = splitDocsClientSide(docsArr.map(cleanDocStrClient).filter(Boolean), itemObj);
    reqList = sp.req;
    optList = sp.opt;
  }
  const saved = Array.isArray(state.docChecks[itemId]) ? state.docChecks[itemId] : [];
  const checkedSet = new Set(saved);
  const totalCount = reqList.length + optList.length;
  if (!totalCount) return '';
  const allVals = [...reqList, ...optList.map(o => o.name)];
  const doneCount = allVals.filter(d => checkedSet.has(d)).length;
  return `
    <div class="det-box" id="detDocChecklistBox" data-item-id="${esc(itemId)}">
      <div style="display:flex;align-items:center;justify-content:space-between;gap:8px;flex-wrap:wrap">
        <h4 style="margin:0">📄 ${trUi('Documents Checklist (Required Pehle, Optional Neeche Reason ke Saath)', 'दस्तावेज़ सूची (अनिवार्य पहले, वैकल्पिक कारण सहित नीचे)')}</h4>
        <span class="doc-progress-pill" id="docReadyCounter">${doneCount} / ${totalCount} ${trUi('Ready', 'तैयार')} ${doneCount === totalCount ? '✅' : ''}</span>
      </div>
      ${reqList.length ? `
        <div class="doc-group-title req">✅ ${trUi(`Required / Compulsory Documents (${reqList.length} — Sabko Chahiye)`, `अनिवार्य दस्तावेज़ (${reqList.length} — सभी के लिए जरूरी)`)}</div>
        <div class="doc-checklist">
          ${reqList.map(d => {
            const isCh = checkedSet.has(d);
            return `<label class="doc-check-item ${isCh ? 'checked' : ''}"><input type="checkbox" value="${esc(d)}" ${isCh ? 'checked' : ''} /><span>${esc(d)}</span></label>`;
          }).join('')}
        </div>
      ` : ''}
      ${optList.length ? `
        <div class="doc-group-title opt">🟡 ${trUi(`Optional / Case-Wise Documents (${optList.length} — Kyu Chahiye?)`, `वैकल्पिक दस्तावेज़ (${optList.length} — क्यों चाहिए?)`)}</div>
        <div class="doc-checklist">
          ${optList.map(o => {
            const name = typeof o === 'string' ? o : (o.name || '');
            const reason = typeof o === 'object' && o.reason ? o.reason : trUi('Sirf reservation / special category claim karne par zaruri.', 'केवल आरक्षण या विशेष श्रेणी लाभ के लिए आवश्यक।');
            const isCh = checkedSet.has(name);
            return `<label class="doc-check-item optional ${isCh ? 'checked' : ''}"><div class="doc-check-main"><input type="checkbox" value="${esc(name)}" ${isCh ? 'checked' : ''} /><span>${esc(name)}</span></div><div class="doc-reason">ℹ️ <b>${trUi('Kyu chahiye', 'क्यों चाहिए')}:</b> ${esc(reason)}</div></label>`;
          }).join('')}
        </div>
      ` : ''}
    </div>`;
}

function wireInteractiveDocChecklist(body, itemId) {
  const box = body.querySelector('#detDocChecklistBox');
  if (!box) return;
  const counter = box.querySelector('#docReadyCounter');
  const cbs = [...box.querySelectorAll('input[type="checkbox"]')];
  cbs.forEach(cb => {
    cb.addEventListener('change', () => {
      cb.closest('.doc-check-item').classList.toggle('checked', cb.checked);
      const checkedVals = cbs.filter(x => x.checked).map(x => x.value);
      state.docChecks[itemId] = checkedVals;
      localStorage.setItem('sdc_doc_checks', JSON.stringify(state.docChecks));
      if (counter) {
        counter.textContent = `${checkedVals.length} / ${cbs.length} Ready ${checkedVals.length === cbs.length ? '✅' : ''}`;
      }
    });
  });
}

function buildOfficialLinksBanner(item, det) {
  const applyHref = item.answerKeyUrl || item.applyUrl || item.admitCardUrl || item.resultUrl || (det && (det.answerKeyUrl || det.applyUrl)) || item.url;
  const objHref = (det && det.objectionUrl) || item.objectionUrl || '';
  const officialHref = (det && det.officialUrl) || item.officialUrl || '';
  const notifHref = (det && det.notificationUrl) || item.notifUrl || '';
  const loginHref = (det && det.loginUrl) || item.loginUrl || '';
  const payHref = (det && det.paymentUrl) || item.paymentUrl || '';
  const cityHref = (det && det.examCityUrl) || item.examCityUrl || '';
  const rawExtra = (det && det.extraLinks) || item.extraLinks;
  const extraLinks = Array.isArray(rawExtra) ? rawExtra : (rawExtra && rawExtra.url ? [rawExtra] : []);
  const shownBannerUrls = new Set([applyHref, objHref, cityHref, loginHref, payHref, notifHref, officialHref].filter(Boolean));
  const extraBtnsHtml = extraLinks
    .filter(l => l && l.url && !shownBannerUrls.has(l.url))
    .map(l => {
      shownBannerUrls.add(l.url);
      return `<a class="btn btn-outline" href="${esc(l.url)}" target="_blank" rel="noopener">🔗 ${esc(l.label || 'Open Link')} ↗</a>`;
    })
    .join('');
  const advt = (det && det.advtNo) || item.advtNo || '';
  const vNote = (det && det.verificationNote) || item.verificationNote || '';
  const dom = getOfficialDomainLabel(item) || (officialHref.match(/^https?:\/\/([^/:?#]+)/i)?.[1] || '');
  return `
    <div class="det-official-banner">
      <div>
        <div style="font-size:12px;font-weight:700;color:var(--green)">${esc(vNote || '🛡️ Verified Official Portal')}${advt ? ` • 📋 Advt / ज्ञापांक: ${esc(advt)}` : ''}</div>
        <div style="font-size:11.5px;color:var(--text-muted);margin-top:2px">${dom ? `Official Site: <b>${esc(dom)}</b>` : 'Direct Official Portal'}${item.pubDate ? ` • Notice Date: ${esc(item.pubDate)}` : ''}</div>
      </div>
      <div class="det-official-btns">
        ${applyHref ? `<a class="btn btn-primary" href="${esc(applyHref)}" target="_blank" rel="noopener">🚀 ${esc(getActionCtaLabel(item))}</a>` : ''}
        ${objHref && objHref !== applyHref ? `<a class="btn btn-outline" href="${esc(objHref)}" target="_blank" rel="noopener">📝 ${trUi('Raise Objection ↗', 'आपत्ति दर्ज ↗')}</a>` : ''}
        ${cityHref && cityHref !== applyHref ? `<a class="btn btn-outline" href="${esc(cityHref)}" target="_blank" rel="noopener">📍 ${trUi('Exam City ↗', 'परीक्षा शहर ↗')}</a>` : ''}
        ${loginHref && loginHref !== applyHref ? `<a class="btn btn-outline" href="${esc(loginHref)}" target="_blank" rel="noopener">🔐 ${trUi('Login ↗', 'लॉगिन ↗')}</a>` : ''}
        ${payHref && payHref !== applyHref ? `<a class="btn btn-outline" href="${esc(payHref)}" target="_blank" rel="noopener">💳 ${trUi('Pay Fee ↗', 'शुल्क जमा ↗')}</a>` : ''}
        ${notifHref && notifHref !== officialHref ? `<a class="btn btn-outline" href="${esc(notifHref)}" target="_blank" rel="noopener">📄 ${trUi('Notice PDF ↗', 'सूचना PDF ↗')}</a>` : ''}
        ${officialHref && officialHref !== applyHref ? `<a class="btn btn-success" href="${esc(officialHref)}" target="_blank" rel="noopener">🏛️ ${trUi('Official Website ↗', 'आधिकारिक साइट ↗')}</a>` : ''}
        ${extraBtnsHtml}
        <a class="btn btn-outline" href="${esc(getPostUrlClient(item))}">🔗 ${trUi('Open Full Page ↗', 'पूरा पेज ↗')}</a>
        ${applyHref ? `<button type="button" class="btn" id="btnCopyDirectUrl" data-copy-url="${esc(applyHref)}">📋 ${trUi('Copy Link', 'लिंक कॉपी')}</button>` : ''}
      </div>
    </div>`;
}

function wireCopyDirectUrl(body) {
  const btn = body.querySelector('#btnCopyDirectUrl');
  if (!btn) return;
  btn.addEventListener('click', async () => {
    const ok = await copyText(btn.dataset.copyUrl);
    showToast(ok ? '✅ Direct Official Link copy ho gaya!' : 'Copy failed.');
  });
}

async function openItemDetails(item) {
  const badge = document.getElementById('detBadge');
  badge.className = `cat-badge cat-${item.category}`;
  badge.textContent = CAT_LABELS[item.category] || item.category;
  document.getElementById('detTitle').textContent = item.title;
  document.getElementById('detSourceLink').href = item.applyUrl || item.url;

  const body = document.getElementById('detBody');
  openModal('modalDetails');

  if (item.isCustom) {
    const waText = buildWhatsAppPost(item, null);
    const customDocs = item.docs ? item.docs.split(',').map(x => x.trim()).filter(Boolean) : [];
    const customActs = (Array.isArray(item.actions) ? item.actions : (item.actions && item.actions.url ? [item.actions] : [])).filter(a => a && a.url);
    const customActionsHtml = customActs.length
      ? `<div class="det-box"><h4>🔗 All Verified Official Portal Links</h4><div class="det-actions">${customActs.map(a => `<a class="btn btn-primary" href="${esc(a.url)}" target="_blank" rel="noopener">${esc(a.label || 'Open Link')} ↗</a>`).join('')}</div></div>`
      : '';
    const budgetHtml = (Array.isArray(item.budgetRows) && item.budgetRows.length) ? `
      <div class="det-box">
        <h4>📊 ${esc(item.budgetHeading || 'Kahan Kitna Kharch / Outlay Breakdown (Official Budget Data)')}</h4>
        <div class="budget-list">
          ${item.budgetRows.map(b => `
            <div class="budget-row">
              <div class="budget-row-top">
                <span>${esc(b.sector)}</span>
                <span class="budget-val">${esc(b.amount)}${b.share ? ` (${esc(b.share)})` : ''}</span>
              </div>
              <div class="budget-bar-track"><div class="budget-bar-fill" style="width:${Math.min(100, Math.max(4, Number(b.pct) || 10))}%"></div></div>
              ${b.note ? `<small style="color:var(--text-muted);font-size:11.5px">${esc(b.note)}</small>` : ''}
            </div>
          `).join('')}
        </div>
      </div>` : '';
    body.innerHTML = `
      ${buildOfficialLinksBanner(item, item)}
      <div class="det-grid">
        ${(item.startDate || item.lastDate || item.dateWindow) ? `<div class="det-box"><h4>📅 Application Dates (Kab Se Kab Tak)</h4>${item.startDate ? `<p>🟢 Start Date: <b>${esc(item.startDate)}</b></p>` : ''}${(item.lastDate || item.dateWindow) ? `<p>⏳ Last Date / Window: <b style="color:#dc2626">${esc(item.lastDate || item.dateWindow)}</b> ${item.closingSoon ? `(${esc(formatDaysLeft(item.daysLeft))})` : ''}</p>` : ''}</div>` : ''}
        ${(item.amount || item.fee) ? `<div class="det-box"><h4>💰 Benefit / Outlay / Fee</h4>${item.amount ? `<p>🎁 Benefit / Budget: <b style="color:var(--primary)">${esc(item.amount)}</b></p>` : ''}${item.fee ? `<p>Fee: ${esc(item.fee)}</p>` : ''}</div>` : ''}
      </div>
      ${item.summary ? `<div class="det-box"><h4>ℹ️ Poori Jankari / Purpose</h4><p>${esc(item.summary)}</p></div>` : ''}
      ${budgetHtml}
      <div class="det-grid">
        ${item.eligibility ? `<div class="det-box"><h4>🎓 Kon Apply Kar Sakta Hai (Eligibility)</h4><p>${esc(item.eligibility)}</p></div>` : ''}
        ${item.ageLimit ? `<div class="det-box"><h4>🎂 Age / Tenure</h4><p>${esc(item.ageLimit)}</p></div>` : ''}
      </div>
      ${buildHowToApplySection(item, null)}
      ${buildInteractiveDocChecklist(item.id, customDocs, item.documentsRequired, item.documentsOptional, item)}
      ${customActionsHtml}
      ${renderWhatsAppBox(waText)}
    `;
    wireInteractiveDocChecklist(body, item.id);
    wireCopyDirectUrl(body);
    wireWhatsAppBox(body);
    return;
  }

  body.innerHTML = `<div class="det-loading">📅 Start/Last Date • 💰 Category Fee • 💺 Category Seats • 📄 Documents load ho rahe hain...</div>`;
  try {
    const det = await getItemDetailsData(item);
    document.getElementById('detSourceLink').href = det.applyUrl || item.applyUrl || item.url;
    const datesArr = (det.dates && det.dates.length) ? det.dates : (item.lastDate ? [`Last Date: ${item.lastDate}`] : []);
    const feesArr = det.fees || [];
    const tables = det.vacancyTables || [];
    let eligArr = det.eligibility || [];
    if (!eligArr.length && tables.length) {
      tables.forEach(tbl => {
        const ec = (tbl.headers || []).findIndex(h => /Eligibility|Qualification|Education|Degree/i.test(h));
        if (ec >= 0) {
          (tbl.rows || []).forEach(r => {
            if (r[ec]) eligArr.push(`${r[0] || 'Post'}: ${r[ec]}`);
          });
        }
      });
    }
    const ageArr = det.ageLimit || [];
    const docsArr = det.documents || [];

    const datesHtml = datesArr.length
      ? `<div class="det-box"><h4>📅 Important Dates (Start / Last Date)</h4><ul class="det-bullets">${datesArr.map(d => `<li>${esc(d)}</li>`).join('')}</ul></div>`
      : '';
    const feesHtml = feesArr.length
      ? `<div class="det-box"><h4>💰 Category-Wise Application Fee</h4><ul class="det-bullets">${feesArr.map(f => `<li>${esc(f)}</li>`).join('')}</ul></div>`
      : '';
    const eligHtml = (eligArr.length || ageArr.length)
      ? `<div class="det-box det-qual"><h4>🎓 Education Qualification &amp; Age Limit (Kon Apply Kar Sakta Hai)</h4><ul class="det-bullets">${eligArr.map(e => `<li>${esc(e)}</li>`).join('')}${ageArr.map(a => `<li><b>Age:</b> ${esc(a)}</li>`).join('')}</ul></div>`
      : `<div class="det-box det-qual"><h4>🎓 Education Qualification</h4><p>${esc(getCardQualification(item) || 'Official Notification PDF me poori qualification details dekhein.')}</p></div>`;
    const tablesHtml = tables.map(t => `
      <div class="det-box">
        <h4>💺 ${esc(t.title || 'Vacancy & Seat Details')} ${det.totalPost ? `(${esc(det.totalPost)})` : ''}</h4>
        <div class="det-table-wrap">
          <table class="det-table">
            <thead><tr>${t.headers.map(h => `<th>${esc(h)}</th>`).join('')}</tr></thead>
            <tbody>${t.rows.map(r => `<tr>${r.map(c => `<td>${esc(c)}</td>`).join('')}</tr>`).join('')}</tbody>
          </table>
        </div>
      </div>
    `).join('');
    const docsHtml = buildInteractiveDocChecklist(item.id, docsArr, det.documentsRequired, det.documentsOptional, item);
    const detActArr = (Array.isArray(det.actions) ? det.actions : (det.actions && det.actions.url ? [det.actions] : [])).filter(a => a && a.url);
    const actionsHtml = detActArr.length
      ? `<div class="det-box"><h4>🔗 All Verified Official Portal Links</h4><div class="det-actions">${detActArr.map(a => `<a class="btn btn-primary" href="${esc(a.url)}" target="_blank" rel="noopener">${esc(a.label || 'Open Link')} ↗</a>`).join('')}</div></div>`
      : '';
    const extraHtml = (!datesArr.length && !feesArr.length && !tables.length && det.highlights && det.highlights.length)
      ? `<div class="det-box"><h4>📌 Important Points</h4><ul class="det-bullets">${det.highlights.map(h => `<li>${esc(h)}</li>`).join('')}</ul></div>`
      : '';

    const waText = buildWhatsAppPost(item, det);
    const shortInfoClean = cleanShortInfoClient(det.shortInfo, item);
    body.innerHTML = `
      ${buildOfficialLinksBanner(item, det)}
      <div class="det-box"><h4>ℹ️ Short Information ${det.totalPost ? `• Total: ${esc(det.totalPost)}` : ''}</h4><p class="det-short-para">${esc(shortInfoClean)}</p></div>
      ${eligHtml}
      ${(datesHtml || feesHtml) ? `<div class="det-grid">${datesHtml}${feesHtml}</div>` : ''}
      ${tablesHtml}
      ${buildHowToApplySection(item, det)}
      ${docsHtml}
      ${extraHtml}
      ${actionsHtml}
      ${renderWhatsAppBox(waText)}
    `;
    wireInteractiveDocChecklist(body, item.id);
    wireCopyDirectUrl(body);
    wireWhatsAppBox(body);
  } catch {
    const waText = buildWhatsAppPost(item, null);
    body.innerHTML = `
      ${buildOfficialLinksBanner(item, null)}
      <div class="det-box"><p>Live details page slow respond kar rahi hai — aap upar <b>Official Website / Direct Apply</b> ya neeche ready WhatsApp post use kar sakte hain.</p></div>
      ${renderWhatsAppBox(waText)}
    `;
    wireCopyDirectUrl(body);
    wireWhatsAppBox(body);
  }
}

function triggerDesktopAlerts(newOnes) {
  if (!newOnes.length) return;
  showToast(`🔔 ${newOnes.length} naye updates aaye hain!`);
  if ('Notification' in window && Notification.permission === 'granted') {
    const first = newOnes[0];
    const n = new Notification(`${state.config.cafeName || 'Sargam Digital Cafe'} — New Alert`, {
      body: `${first.title}${newOnes.length > 1 ? ` (+${newOnes.length - 1} more)` : ''}`
    });
    n.onclick = () => window.focus();
  }
}

function syncAdminUI() {
  const isAdm = Boolean(state.isAdmin);
  const hidden = getHiddenSet();
  document.getElementById('btnAddItem')?.classList.toggle('hidden', !isAdm);
  document.getElementById('btnCafeSettings')?.classList.toggle('hidden', !isAdm);
  document.getElementById('btnAdminLogout')?.classList.toggle('hidden', !isAdm);
  document.getElementById('logoEditPill')?.classList.toggle('hidden', !isAdm);
  const logoTrig = document.getElementById('logoTrigger');
  if (logoTrig) {
    logoTrig.classList.toggle('is-admin', isAdm);
    logoTrig.title = isAdm ? 'Click to upload Cafe Logo' : (state.config.cafeName || 'Sargam Digital Cafe');
  }

  const hideDoc = !isAdm && hidden.has('doc_scanner');
  const hideAiStudio = !isAdm && hidden.has('resume_tools');

  const docBtn = document.getElementById('docScannerLink');
  if (docBtn) {
    docBtn.classList.toggle('hidden', hideDoc);
    docBtn.classList.toggle('tab-admin-hidden', isAdm && hidden.has('doc_scanner'));
  }

  const heroScanBtn = document.getElementById('heroScannerBtn');
  if (heroScanBtn) heroScanBtn.classList.toggle('hidden', hideDoc);
  const heroAiBtn = document.getElementById('heroAiPhotoBtn');
  if (heroAiBtn) heroAiBtn.classList.toggle('hidden', hideAiStudio);
  const heroResBtn = document.getElementById('heroResumeBtn');
  if (heroResBtn) heroResBtn.classList.toggle('hidden', hideAiStudio);
  const heroBioBtn = document.getElementById('heroBiodataBtn');
  if (heroBioBtn) heroBioBtn.classList.toggle('hidden', hideAiStudio);

  const heroDock = document.getElementById('heroStudioDock');
  if (heroDock) {
    const anyStudioBtnVisible = !hideDoc || !hideAiStudio;
    heroDock.classList.toggle('hidden', !anyStudioBtnVisible);
  }
  const anBox = document.getElementById('adminAnalyticsBox');
  if (anBox) anBox.classList.toggle('hidden', !isAdm);

  const hTitle = document.getElementById('heroTitle');
  const hSub = document.getElementById('heroSub');
  if (hTitle && hSub) {
    if (!hideAiStudio || !hideDoc) {
      hTitle.textContent = trUi('Sarkari Forms, Universities & Digital Studio — Ek Jagah', 'सरकारी फॉर्म, विश्वविद्यालय व डिजिटल स्टूडियो — एक जगह');
      hSub.textContent = trUi('Har post par Verified Official Website + Direct Apply Link — aur Admin Studio Tools.', 'हर पोस्ट पर सत्यापित आधिकारिक वेबसाइट + डायरेक्ट लिंक और एडमिन स्टूडियो टूल्स।');
    } else {
      hTitle.textContent = trUi('Verified Sarkari Forms, Bihar Portals & Direct Apply Links', 'सत्यापित सरकारी फॉर्म, बिहार पोर्टल व डायरेक्ट आवेदन लिंक');
      hSub.textContent = trUi('Har post par Official Website + Direct Link, Qualification, Last Date aur Category Documents — 100% verified portals.', 'हर पोस्ट पर आधिकारिक वेबसाइट, योग्यता, अंतिम तिथि और जरूरी/वैकल्पिक दस्तावेज़ — 100% सत्यापित पोर्टल।');
    }
  }

  const heroStatTools = document.getElementById('heroStatTools');
  if (heroStatTools) heroStatTools.classList.toggle('hidden', hideAiStudio);

  const qPass = document.getElementById('qchipPassport');
  if (qPass) qPass.classList.toggle('hidden', hideAiStudio);
  const qRes = document.getElementById('qchipResume');
  if (qRes) qRes.classList.toggle('hidden', hideAiStudio);

  document.querySelectorAll('#mobileBottomNav [data-mb-cat]').forEach(btn => {
    const cat = btn.dataset.mbCat;
    btn.classList.toggle('hidden', !isAdm && hidden.has(cat));
  });

  document.querySelectorAll('.tab[data-cat]').forEach(btn => {
    const cat = btn.dataset.cat;
    if (cat === 'all') return;
    const isHidden = hidden.has(cat);
    btn.classList.toggle('hidden', !isAdm && isHidden);
    btn.classList.toggle('tab-admin-hidden', isAdm && isHidden);
  });

  if (!isAdm && state.category !== 'all' && hidden.has(state.category)) {
    state.category = 'all';
    document.querySelectorAll('.tab[data-cat]').forEach(b => b.classList.toggle('active', b.dataset.cat === 'all'));
  }

  const authBtn = document.getElementById('btnAdminAuth');
  if (authBtn) {
    if (isAdm) {
      authBtn.textContent = `🔓 ${state.adminUser || 'Admin'}`;
      authBtn.classList.add('btn-admin-on');
      authBtn.title = 'Open Admin Panel';
    } else {
      authBtn.textContent = '🔒 Admin';
      authBtn.classList.remove('btn-admin-on');
      authBtn.title = 'Admin Login';
    }
  }
}

async function refreshCustomItems() {
  if (!state.hasApi) return;
  try {
    const cust = await fetchJson('./api/custom');
    state.custom = cust.items || [];
  } catch {}
}

async function loadFeeds(force = false) {
  const icon = document.getElementById('refreshIcon');
  icon.classList.add('spinning');
  lastFeedCheckAt = Date.now();
  try {
    const url = state.hasApi
      ? `./api/feeds${force ? '?refresh=1' : `?_=${Date.now()}`}`
      : `./data/feeds.json?t=${Date.now()}`;
    const data = await fetchJson(url);
    let incoming = Array.isArray(data.items) ? data.items : (data.items ? [data.items] : []);
    if (!state.hasApi) {
      try {
        const mod = await fetchJson(`./data/approvals.json?t=${Date.now()}`);
        const reqApp = mod && typeof mod.requireApproval === 'boolean' ? mod.requireApproval : false;
        const postsMap = (mod && mod.posts) || {};
        incoming = incoming.map(it => {
          const ov = postsMap[it.id] || {};
          const merged = { ...it, ...ov };
          if (!Array.isArray(merged.tags) || merged.tags.length === 0) merged.tags = [];
          merged.modStatus = ov.status || (reqApp ? 'pending' : 'approved');
          return merged;
        }).filter(it => !reqApp || it.modStatus === 'approved');
      } catch {}
    }
    const iso = String(data.fetchedIso || data.fetchedAt || '');
    const feedUpdated = Boolean(iso && lastFetchedIso && iso !== lastFetchedIso);
    if (iso) lastFetchedIso = iso;

    const brandNew = incoming.filter(item => !state.seenIds.has(item.id));
    if (state.seenIds.size > 0 && brandNew.length > 0) {
      state.unreadItems = [...brandNew, ...state.unreadItems].slice(0, 25);
      triggerDesktopAlerts(brandNew);
    } else if (state.seenIds.size === 0) {
      incoming.forEach(i => state.seenIds.add(i.id));
      localStorage.setItem('sdc_seen_ids', JSON.stringify([...state.seenIds].slice(-350)));
    }

    state.feeds = incoming;
    state.expiredHidden = data.expiredHidden || 0;
    document.getElementById('syncChip').textContent = state.serverMode === 'local'
      ? `Live (1h Sync) • ${data.fetchedAt || 'Synced'}${data.syncing ? ' (Updating...)' : ''}`
      : `Cloud 24x7 (1h Sync) • ${data.fetchedAt || 'Synced'}`;
    document.getElementById('metaInfo').textContent = `Verified Official Posts Only • ${state.expiredHidden} expired posts auto-hidden • Auto-sync every 1 hour`;
    renderTicker();
    renderNotifications();
    renderCards();
    if (!staticDetailsMap || feedUpdated || force) {
      if (feedUpdated || force) detailCache.clear();
      getStaticDetailsMap(feedUpdated || force).then(() => renderCards());
    }
    if (data.syncing && state.serverMode === 'local') {
      if (syncingFollowupTimer) clearTimeout(syncingFollowupTimer);
      syncingFollowupTimer = setTimeout(() => loadFeeds(false), 20000);
    } else if (!force && state.serverMode === 'local' && data.fetchedIso) {
      const parsedMs = Date.parse(data.fetchedIso);
      if (!Number.isNaN(parsedMs) && (Date.now() - parsedMs) > 65 * 60 * 1000 && (Date.now() - lastAutoForceAt) > 10 * 60 * 1000) {
        lastAutoForceAt = Date.now();
        setTimeout(() => loadFeeds(true), 250);
      }
    }
    if (force) showToast(state.serverMode === 'local' ? 'Sabhi forms, universities & schemes update ho gayi!' : 'Cloud feed reload ho gaya! (Har 1 ghante auto-update hota hai)');
  } catch {
    document.getElementById('syncChip').textContent = 'Offline Mode';
  } finally {
    icon.classList.remove('spinning');
  }
}

function renderSkeletons() {
  const grid = document.getElementById('cardsGrid');
  if (!grid || grid.children.length > 0) return;
  grid.innerHTML = Array.from({ length: 6 }, () => '<div class="skel-card"></div>').join('');
}

async function loadAll() {
  renderSkeletons();
  try {
    const auth = await fetchJson('./api/auth/status');
    state.hasApi = true;
    state.serverMode = auth.mode || 'local';
    state.isStatic = state.serverMode !== 'local';
    state.hasStore = Boolean(auth.hasStore);
    state.authInitialized = Boolean(auth.initialized);
    state.isAdmin = Boolean(auth.authenticated);
    state.adminUser = auth.userId || '';

    const [cfg, cust] = await Promise.all([
      fetchJson('./api/config'),
      fetchJson('./api/custom')
    ]);
    applyConfig(cfg);
    state.custom = cust.items || [];
    syncAdminUI();
    renderCards();
  } catch {
    state.hasApi = false;
    state.serverMode = 'static';
    state.isStatic = true;
    state.isAdmin = false;
    state.adminUser = '';
    try {
      const [cfgRes, custRes] = await Promise.all([
        fetchJson('./data/config.json').catch(() => ({})),
        fetchJson('./data/custom_items.json').catch(() => [])
      ]);
      applyConfig(cfgRes || {});
      state.custom = Array.isArray(custRes) ? custRes : (custRes.items || []);
      syncAdminUI();
      renderCards();
    } catch (e) { console.error(e); }
  }
  await loadFeeds(false);
}

function selectCategory(cat, smoothScroll = false) {
  state.category = cat;
  document.querySelectorAll('.tab[data-cat]').forEach(b => {
    const active = b.dataset.cat === state.category;
    b.classList.toggle('active', active);
    if (active && b.scrollIntoView) b.scrollIntoView({ behavior: 'smooth', inline: 'center', block: 'nearest' });
  });
  document.querySelectorAll('#mobileBottomNav [data-mb-cat]').forEach(b => {
    b.classList.toggle('active', b.dataset.mbCat === state.category);
  });
  renderCards();
  if (smoothScroll) {
    document.querySelector('.nav-bar')?.scrollIntoView({ behavior: 'smooth', block: 'start' });
  }
}

// Tabs, Hero KPI Stats, Quick Search Chips, Mobile Dock & University sub-filter
document.querySelectorAll('.tab[data-cat]').forEach(btn => {
  btn.addEventListener('click', () => selectCategory(btn.dataset.cat, false));
});

document.querySelectorAll('#heroStats [data-hero-cat]').forEach(card => {
  card.addEventListener('click', () => selectCategory(card.dataset.heroCat, true));
});

document.querySelectorAll('#mobileBottomNav [data-mb-cat]').forEach(btn => {
  btn.addEventListener('click', () => selectCategory(btn.dataset.mbCat, true));
});
const mbSearchBtn = document.querySelector('#mobileBottomNav [data-mb-action="search"]');
if (mbSearchBtn) {
  mbSearchBtn.addEventListener('click', () => {
    const inp = document.getElementById('searchInput');
    inp.scrollIntoView({ behavior: 'smooth', block: 'center' });
    setTimeout(() => inp.focus(), 200);
  });
}

document.querySelectorAll('#quickChips [data-q]').forEach(chip => {
  chip.addEventListener('click', () => {
    const qVal = chip.dataset.q;
    const inp = document.getElementById('searchInput');
    const clearEl = document.getElementById('btnClearSearch');
    const next = state.query.toLowerCase() === qVal.toLowerCase() ? '' : qVal;
    inp.value = next;
    state.query = next;
    clearEl.classList.toggle('hidden', !next);
    document.querySelectorAll('#quickChips [data-q]').forEach(c => c.classList.toggle('active', next && c.dataset.q.toLowerCase() === next.toLowerCase()));
    if (next && state.category !== 'all') selectCategory('all', false);
    else renderCards();
  });
});

const heroAiPhotoBtn = document.getElementById('heroAiPhotoBtn');
if (heroAiPhotoBtn) heroAiPhotoBtn.addEventListener('click', () => openAiPhotoMakerModal());

// Interactive Qualification, Freshness (New vs Old), Bookmark, Sort & List/Grid View Controls
document.querySelectorAll('#qualFilterChips [data-qual]').forEach(btn => {
  btn.addEventListener('click', () => {
    state.qualFilter = btn.dataset.qual;
    document.querySelectorAll('#qualFilterChips [data-qual]').forEach(b => b.classList.toggle('active', b.dataset.qual === state.qualFilter));
    renderCards();
  });
});

document.querySelectorAll('#freshnessChips [data-fresh]').forEach(btn => {
  btn.addEventListener('click', () => {
    state.freshFilter = btn.dataset.fresh;
    document.querySelectorAll('#freshnessChips [data-fresh]').forEach(b => b.classList.toggle('active', b.dataset.fresh === state.freshFilter));
    renderCards();
  });
});

document.querySelectorAll('#tagFilterRow [data-tag]').forEach(btn => {
  btn.addEventListener('click', () => {
    state.tagFilter = btn.dataset.tag;
    document.querySelectorAll('#tagFilterRow [data-tag]').forEach(b => b.classList.toggle('active', b.dataset.tag === state.tagFilter));
    renderCards();
  });
});

document.getElementById('cardsGrid').addEventListener('click', (e) => {
  const tagBtn = e.target.closest('[data-filter-tag]');
  if (!tagBtn) return;
  e.preventDefault();
  e.stopImmediatePropagation();
  const tid = tagBtn.dataset.filterTag;
  state.tagFilter = (state.tagFilter === tid) ? 'all' : tid;
  document.querySelectorAll('#tagFilterRow [data-tag]').forEach(b => b.classList.toggle('active', b.dataset.tag === state.tagFilter));
  renderCards();
});

const btnFilterSaved = document.getElementById('btnFilterSaved');
if (btnFilterSaved) {
  btnFilterSaved.addEventListener('click', () => {
    state.onlySaved = !state.onlySaved;
    btnFilterSaved.classList.toggle('active', state.onlySaved);
    renderCards();
  });
}

const sortSelect = document.getElementById('sortSelect');
if (sortSelect) {
  sortSelect.addEventListener('change', () => {
    state.sortBy = sortSelect.value;
    renderCards();
  });
}

const btnToggleView = document.getElementById('btnToggleView');
if (btnToggleView) {
  btnToggleView.textContent = state.viewMode === 'list' ? '⊞ Grid View' : '☰ List View';
  btnToggleView.classList.toggle('active', state.viewMode === 'list');
  btnToggleView.addEventListener('click', () => {
    state.viewMode = state.viewMode === 'list' ? 'grid' : 'list';
    localStorage.setItem('sdc_view', state.viewMode);
    btnToggleView.textContent = state.viewMode === 'list' ? '⊞ Grid View' : '☰ List View';
    btnToggleView.classList.toggle('active', state.viewMode === 'list');
    renderCards();
  });
}

const adminBtnAiPhoto = document.getElementById('adminBtnAiPhoto');
if (adminBtnAiPhoto) {
  adminBtnAiPhoto.addEventListener('click', () => {
    closeModal('modalSettings');
    openAiPhotoMakerModal();
  });
}
const adminBtnBgRemover = document.getElementById('adminBtnBgRemover');
if (adminBtnBgRemover) {
  adminBtnBgRemover.addEventListener('click', () => {
    closeModal('modalSettings');
    selectCategory('bg_remover', true);
  });
}

const scrollTopBtn = document.getElementById('btnScrollTop');
const scrollProgBar = document.getElementById('scrollProgressBar');
window.addEventListener('scroll', () => {
  const y = window.scrollY;
  if (scrollTopBtn) scrollTopBtn.classList.toggle('hidden', y < 340);
  if (scrollProgBar) {
    const h = document.documentElement.scrollHeight - window.innerHeight;
    scrollProgBar.style.width = h > 0 ? `${Math.min(100, (y / h) * 100)}%` : '0%';
  }
}, { passive: true });
if (scrollTopBtn) scrollTopBtn.addEventListener('click', () => window.scrollTo({ top: 0, behavior: 'smooth' }));

document.querySelectorAll('.subpill[data-univ]').forEach(btn => {
  btn.addEventListener('click', () => {
    state.univFilter = btn.dataset.univ;
    document.querySelectorAll('.subpill[data-univ]').forEach(b => b.classList.toggle('active', b.dataset.univ === state.univFilter));
    renderCards();
  });
});

document.querySelectorAll('.subpill[data-upurp]').forEach(btn => {
  btn.addEventListener('click', () => {
    state.univPurpose = btn.dataset.upurp;
    document.querySelectorAll('.subpill[data-upurp]').forEach(b => b.classList.toggle('active', b.dataset.upurp === state.univPurpose));
    renderCards();
  });
});

document.querySelectorAll('.subpill[data-btype]').forEach(btn => {
  btn.addEventListener('click', () => {
    state.biharFilter = btn.dataset.btype;
    document.querySelectorAll('.subpill[data-btype]').forEach(b => b.classList.toggle('active', b.dataset.btype === state.biharFilter));
    renderCards();
  });
});

document.querySelectorAll('.subpill[data-ptype]').forEach(btn => {
  btn.addEventListener('click', () => {
    state.portalFilter = btn.dataset.ptype;
    document.querySelectorAll('.subpill[data-ptype]').forEach(b => b.classList.toggle('active', b.dataset.ptype === state.portalFilter));
    renderCards();
  });
});

// Search
const searchInput = document.getElementById('searchInput');
const btnClear = document.getElementById('btnClearSearch');
searchInput.addEventListener('input', () => {
  state.query = searchInput.value;
  btnClear.classList.toggle('hidden', !state.query);
  document.querySelectorAll('#quickChips [data-q]').forEach(c => c.classList.toggle('active', state.query && c.dataset.q.toLowerCase() === state.query.trim().toLowerCase()));
  renderCards();
});
btnClear.addEventListener('click', () => {
  searchInput.value = '';
  state.query = '';
  btnClear.classList.add('hidden');
  document.querySelectorAll('#quickChips [data-q]').forEach(c => c.classList.remove('active'));
  renderCards();
});
window.addEventListener('keydown', e => {
  if ((e.ctrlKey || e.metaKey) && e.key.toLowerCase() === 'k') {
    e.preventDefault();
    searchInput.focus();
  }
  if (e.key === 'Escape') {
    document.getElementById('notifDropdown')?.classList.add('hidden');
    ['modalDetails', 'modalAiPhoto', 'modalSettings', 'modalAddItem', 'modalAdminLogin', 'modalResetPassword'].forEach(closeModal);
  }
});

document.getElementById('btnRefresh').addEventListener('click', () => loadFeeds(true));

const notifDd = document.getElementById('notifDropdown');
const btnNotifBell = document.getElementById('btnNotifBell');
btnNotifBell.addEventListener('click', e => {
  e.stopPropagation();
  notifDd.classList.toggle('hidden');
});
notifDd.addEventListener('click', e => e.stopPropagation());
document.addEventListener('click', e => {
  if (!notifDd.classList.contains('hidden') && !notifDd.contains(e.target) && !btnNotifBell.contains(e.target)) {
    notifDd.classList.add('hidden');
  }
});
document.getElementById('btnMarkRead').addEventListener('click', () => {
  state.feeds.forEach(i => state.seenIds.add(i.id));
  localStorage.setItem('sdc_seen_ids', JSON.stringify([...state.seenIds].slice(-350)));
  state.unreadItems = [];
  renderNotifications();
});

document.getElementById('btnDesktopNotify').addEventListener('click', async () => {
  if (!('Notification' in window)) return showToast('Notifications not supported.');
  const perm = await Notification.requestPermission();
  if (perm === 'granted') {
    document.getElementById('notifyBtnText').textContent = 'Alerts ON';
    showToast('Desktop notifications enabled!');
  } else {
    showToast('Browser permission blocked.');
  }
});
if ('Notification' in window && Notification.permission === 'granted') {
  document.getElementById('notifyBtnText').textContent = 'Alerts ON';
}

function openModal(id) { document.getElementById(id).classList.remove('hidden'); }
function closeModal(id) { document.getElementById(id).classList.add('hidden'); }
document.querySelectorAll('[data-close]').forEach(btn => btn.addEventListener('click', () => closeModal(btn.dataset.close)));
document.querySelectorAll('.modal-backdrop').forEach(bd => bd.addEventListener('click', e => { if (e.target === bd) closeModal(bd.id); }));

function showAdminAuthPane(mode = 'login') {
  const loginForm = document.getElementById('formAdminLogin');
  const forgotForm = document.getElementById('formForgotReset');
  const isForgot = mode === 'forgot';
  loginForm.classList.toggle('hidden', isForgot);
  forgotForm.classList.toggle('hidden', !isForgot);

  if (isForgot) {
    document.getElementById('adminModalTitle').textContent = '📧 Reset Password via Email';
    document.getElementById('adminModalSub').textContent = 'Registered Admin email par 15-min valid Reset Link bhejein.';
    document.getElementById('forgotError').classList.add('hidden');
    document.getElementById('forgotSuccess').classList.add('hidden');
    setTimeout(() => document.getElementById('resetEmailInput').focus(), 50);
  } else {
    const isSetup = (state.serverMode === 'local' && !state.authInitialized);
    document.getElementById('adminModalTitle').textContent = isSetup ? '🔐 First-Time Admin Setup' : '🔒 Admin Login';
    document.getElementById('adminModalSub').textContent = isSetup
      ? 'Apna pehla Admin User ID aur Password banayein (sirf aap hi edit kar payenge).'
      : 'Logo, Cafe Name aur Links sirf Admin change kar sakta hai.';
    document.getElementById('adminSetupEmailGroup').classList.toggle('hidden', !isSetup);
    document.getElementById('btnShowForgotPane').classList.toggle('hidden', isSetup);
    document.getElementById('btnAdminSubmit').textContent = isSetup ? 'Save & Unlock Admin' : 'Unlock Admin Panel';
  }
}

function openAdminModal() {
  if (!state.hasApi) {
    showToast('Static hosting par backend API nahi hai — https://sargamcafe.pages.dev/ ya localhost use karein.');
    return;
  }
  const errEl = document.getElementById('adminLoginError');
  errEl.classList.add('hidden');
  errEl.textContent = '';
  document.getElementById('adminPasswordInput').value = '';
  showAdminAuthPane('login');
  openModal('modalAdminLogin');
  setTimeout(() => document.getElementById('adminUserIdInput').focus(), 50);
}

document.getElementById('btnShowForgotPane').addEventListener('click', () => showAdminAuthPane('forgot'));
document.getElementById('btnBackToLogin').addEventListener('click', () => showAdminAuthPane('login'));

document.getElementById('formForgotReset').addEventListener('submit', async e => {
  e.preventDefault();
  const errEl = document.getElementById('forgotError');
  const okEl = document.getElementById('forgotSuccess');
  const btn = document.getElementById('btnSendResetLink');
  errEl.classList.add('hidden');
  okEl.classList.add('hidden');
  const email = document.getElementById('resetEmailInput').value.trim();
  const origTxt = btn.textContent;
  btn.textContent = '⏳ Sending...';
  btn.disabled = true;
  try {
    const res = await fetchJson('./api/auth/request-reset', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ email })
    });
    okEl.textContent = `✅ ${res.message || 'Reset link email par bhej diya gaya hai!'}`;
    okEl.classList.remove('hidden');
  } catch (err) {
    errEl.textContent = err.message || 'Email send failed.';
    errEl.classList.remove('hidden');
  } finally {
    btn.textContent = origTxt;
    btn.disabled = false;
  }
});

let pendingResetToken = '';
function checkUrlResetToken() {
  const params = new URLSearchParams(window.location.search);
  const tok = params.get('reset_token');
  if (!tok) return;
  pendingResetToken = tok;
  params.delete('reset_token');
  const cleanUrl = window.location.pathname + (params.toString() ? `?${params.toString()}` : '') + window.location.hash;
  window.history.replaceState({}, '', cleanUrl);
  document.getElementById('completeResetErr').classList.add('hidden');
  document.getElementById('resetNewPass').value = '';
  document.getElementById('resetConfirmPass').value = '';
  openModal('modalResetPassword');
}

document.getElementById('formCompleteReset').addEventListener('submit', async e => {
  e.preventDefault();
  const errEl = document.getElementById('completeResetErr');
  errEl.classList.add('hidden');
  const newUserId = document.getElementById('resetNewUserId').value.trim();
  const newPassword = document.getElementById('resetNewPass').value;
  const confirmPassword = document.getElementById('resetConfirmPass').value;
  if (newPassword !== confirmPassword) {
    errEl.textContent = 'Dono password same nahi hain.';
    errEl.classList.remove('hidden');
    return;
  }
  try {
    const res = await fetchJson('./api/auth/reset-password', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ token: pendingResetToken, newUserId, newPassword })
    });
    if (res.ok) {
      pendingResetToken = '';
      state.isAdmin = true;
      state.authInitialized = true;
      state.adminUser = res.userId || newUserId;
      await refreshCustomItems();
      syncAdminUI();
      renderTicker();
      renderNotifications();
      renderCards();
      closeModal('modalResetPassword');
      showToast('✅ Naya User ID & Password save ho gaya — Admin unlocked!');
    }
  } catch (err) {
    errEl.textContent = err.message || 'Reset failed.';
    errEl.classList.remove('hidden');
  }
});

document.getElementById('btnToggleAdminPass')?.addEventListener('click', () => {
  const inp = document.getElementById('adminPasswordInput');
  if (inp) inp.type = inp.type === 'password' ? 'text' : 'password';
});

document.getElementById('btnAdminAuth')?.addEventListener('click', () => {
  if (state.isAdmin) openCafeSettings();
  else openAdminModal();
});

document.getElementById('btnAdminLogout')?.addEventListener('click', async () => {
  try {
    await fetchJson('./api/auth/logout', { method: 'POST' });
  } catch {}
  state.isAdmin = false;
  state.adminUser = '';
  await refreshCustomItems();
  syncAdminUI();
  renderTicker();
  renderNotifications();
  renderCards();
  closeModal('modalSettings');
  closeModal('modalAddItem');
  showToast('🔒 Admin logged out — Customer Mode active!');
});

document.getElementById('formAdminLogin').addEventListener('submit', async e => {
  e.preventDefault();
  const errEl = document.getElementById('adminLoginError');
  errEl.classList.add('hidden');
  const userId = document.getElementById('adminUserIdInput').value.trim();
  const password = document.getElementById('adminPasswordInput').value;
  const isSetup = (state.serverMode === 'local' && !state.authInitialized);
  const endpoint = isSetup ? './api/auth/setup' : './api/auth/login';
  const payload = isSetup
    ? { userId, password, adminEmail: document.getElementById('adminSetupEmail').value.trim() }
    : { userId, password };
  try {
    const res = await fetchJson(endpoint, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify(payload)
    });
    if (res.ok) {
      state.isAdmin = true;
      state.authInitialized = true;
      state.adminUser = res.userId || userId;
      await refreshCustomItems();
      syncAdminUI();
      renderTicker();
      renderNotifications();
      renderCards();
      closeModal('modalAdminLogin');
      showToast(`🔓 Welcome ${state.adminUser}! Admin controls unlock ho gaye.`);
    }
  } catch (err) {
    errEl.textContent = err.message || 'Login failed.';
    errEl.classList.remove('hidden');
  }
});

function renderSectionToggleGrid() {
  const hidden = getHiddenSet();
  const grid = document.getElementById('secToggleGrid');
  if (!grid) return;
  grid.innerHTML = SECTION_TOGGLES.map(s => `
    <label class="sec-toggle-item">
      <input type="checkbox" data-sec-toggle="${esc(s.id)}" ${hidden.has(s.id) ? '' : 'checked'} />
      <span>${esc(s.label)}</span>
    </label>
  `).join('');
}

document.getElementById('btnAllSectionsOn').addEventListener('click', () => {
  document.querySelectorAll('#secToggleGrid input[data-sec-toggle]').forEach(cb => { cb.checked = true; });
});
const btnLockAiOnly = document.getElementById('btnLockAiOnly');
if (btnLockAiOnly) {
  btnLockAiOnly.addEventListener('click', () => {
    document.querySelectorAll('#secToggleGrid input[data-sec-toggle]').forEach(cb => {
      if (['resume_tools', 'bg_remover', 'doc_scanner'].includes(cb.dataset.secToggle)) {
        cb.checked = false;
      }
    });
    showToast('🔒 AI sections uncheck ho gaye — "Save" dabakar lock karein!');
  });
}

function renderAnalyticsChart(data) {
  const wrap = document.getElementById('analyticsChartWrap');
  if (!wrap || !data) return;
  const series = state.anRange === 'monthly'
    ? (data.last12Months || [])
    : state.anRange === 'yearly'
      ? (data.yearlySeries || [])
      : (data.last30Days || []);
  if (!series.length) {
    wrap.innerHTML = '<div class="hint" style="padding:18px;text-align:center">Abhi visitor history jama ho rahi hai...</div>';
    return;
  }
  const W = 620, H = 175, padL = 34, padR = 12, padT = 16, padB = 26;
  const chartW = W - padL - padR;
  const chartH = H - padT - padB;
  const maxVal = Math.max(4, ...series.map(s => Number(s.count || 0)));
  const stepX = chartW / Math.max(1, series.length);
  const barW = Math.max(5, Math.min(28, stepX * 0.58));

  const pts = series.map((s, i) => {
    const cx = padL + i * stepX + stepX / 2;
    const v = Number(s.count || 0);
    const cy = padT + chartH - (v / maxVal) * chartH;
    return { x: cx, y: cy, v, label: s.label, key: s.key };
  });
  const lineD = pts.map((p, i) => `${i === 0 ? 'M' : 'L'}${p.x.toFixed(1)},${p.y.toFixed(1)}`).join(' ');
  const areaD = `${lineD} L${pts[pts.length - 1].x.toFixed(1)},${(padT + chartH).toFixed(1)} L${pts[0].x.toFixed(1)},${(padT + chartH).toFixed(1)} Z`;

  const gridYs = [0, 0.5, 1].map(f => {
    const gy = padT + chartH * (1 - f);
    const gVal = Math.round(maxVal * f);
    return `<line x1="${padL}" y1="${gy.toFixed(1)}" x2="${W - padR}" y2="${gy.toFixed(1)}" stroke="currentColor" stroke-opacity="0.1" /><text x="${padL - 5}" y="${(gy + 3).toFixed(1)}" font-size="9.5" text-anchor="end" fill="currentColor" opacity="0.55">${gVal}</text>`;
  }).join('');

  const barsSvg = pts.map((p, idx) => {
    const bh = Math.max(2, padT + chartH - p.y);
    const bx = p.x - barW / 2;
    const showLbl = series.length <= 12 || idx % 5 === 0 || idx === series.length - 1;
    return `<g class="an-bar-g">
      <rect x="${bx.toFixed(1)}" y="${p.y.toFixed(1)}" width="${barW.toFixed(1)}" height="${bh.toFixed(1)}" rx="3" fill="var(--primary)" fill-opacity="0.28"><title>${esc(p.label)}: ${p.v} visitors</title></rect>
      <circle cx="${p.x.toFixed(1)}" cy="${p.y.toFixed(1)}" r="${p.v > 0 ? 3.2 : 1.8}" fill="var(--primary)"><title>${esc(p.label)}: ${p.v} visitors</title></circle>
      ${showLbl ? `<text x="${p.x.toFixed(1)}" y="${H - 6}" font-size="9.5" text-anchor="middle" fill="currentColor" opacity="0.65">${esc(p.label)}</text>` : ''}
    </g>`;
  }).join('');

  wrap.innerHTML = `
    <svg class="an-svg" viewBox="0 0 ${W} ${H}" preserveAspectRatio="none" role="img" aria-label="Visitor Trend Chart">
      <defs>
        <linearGradient id="anAreaGrad" x1="0" y1="0" x2="0" y2="1">
          <stop offset="0%" stop-color="#2563eb" stop-opacity="0.25" />
          <stop offset="100%" stop-color="#2563eb" stop-opacity="0.01" />
        </linearGradient>
      </defs>
      ${gridYs}
      <path d="${areaD}" fill="url(#anAreaGrad)" />
      <path d="${lineD}" fill="none" stroke="var(--primary)" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round" />
      ${barsSvg}
    </svg>`;
}

async function loadAnalyticsDashboard() {
  if (!state.isAdmin || !state.hasApi) return;
  try {
    const res = await fetchJson('./api/analytics');
    if (!res || !res.ok) return;
    state.analyticsData = res;
    document.getElementById('anLive').textContent = res.liveVisitors ?? 0;
    document.getElementById('anToday').textContent = res.todayVisitors ?? 0;
    document.getElementById('anDailyAvg').textContent = res.dailyAvg ?? 0;
    document.getElementById('anMonthly').textContent = res.monthlyVisitors ?? 0;
    document.getElementById('anYearly').textContent = res.yearlyVisitors ?? 0;
    const dev = res.devices || { mobile: 0, desktop: 0 };
    const sp = document.getElementById('anDevicesSplit');
    if (sp) sp.textContent = `📱 Mobile: ${dev.mobile || 0} • 💻 Desktop: ${dev.desktop || 0} (${res.activeDays || 0} active days)`;
    renderAnalyticsChart(res);
  } catch {}
}

function sendVisitorPing() {
  if (!state.hasApi) return;
  try {
    let vid = sessionStorage.getItem('sdc_vid');
    if (!vid) {
      vid = `v_${Math.random().toString(36).slice(2, 10)}${Date.now().toString(36).slice(-4)}`;
      sessionStorage.setItem('sdc_vid', vid);
    }
    const dev = window.innerWidth <= 768 ? 'mobile' : 'desktop';
    fetch('./api/analytics/ping', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ vid, dev }),
      keepalive: true
    }).catch(() => {});
  } catch {}
}

function openCafeSettings() {
  if (!state.isAdmin) return openAdminModal();
  document.getElementById('inputCafeName').value = state.config.cafeName || 'Sargam Digital Cafe';
  document.getElementById('inputTagline').value = state.config.tagline || '';
  document.getElementById('inputPhone').value = state.config.phone || '';
  document.getElementById('inputAddress').value = state.config.address || '';
  document.getElementById('inputTickerNote').value = state.config.tickerNote || '';
  renderSectionToggleGrid();
  document.getElementById('newAdminUserId').value = state.adminUser || '';
  document.getElementById('curAdminPass').value = '';
  document.getElementById('newAdminPass').value = '';
  openModal('modalSettings');
  loadAnalyticsDashboard();
}
document.querySelectorAll('#anRangeBtns [data-an-range]').forEach(btn => {
  btn.addEventListener('click', () => {
    state.anRange = btn.dataset.anRange;
    document.querySelectorAll('#anRangeBtns [data-an-range]').forEach(b => b.classList.toggle('active', b.dataset.anRange === state.anRange));
    if (state.analyticsData) renderAnalyticsChart(state.analyticsData);
    else loadAnalyticsDashboard();
  });
});
document.getElementById('btnRefreshAnalytics')?.addEventListener('click', loadAnalyticsDashboard);
document.getElementById('btnLangToggle')?.addEventListener('click', () => {
  state.lang = state.lang === 'hi' ? 'en' : 'hi';
  localStorage.setItem('sdc_lang', state.lang);
  applyLanguageUI();
  renderCards();
});
document.getElementById('btnSimpleMode')?.addEventListener('click', () => {
  state.simpleMode = !state.simpleMode;
  localStorage.setItem('sdc_simple', state.simpleMode ? '1' : '0');
  applySimpleMode();
  showToast(state.simpleMode ? '⚡ Simple Fast Mode ON!' : '✨ Rich Mode ON!');
});
document.getElementById('btnCafeSettings').addEventListener('click', openCafeSettings);
document.getElementById('logoTrigger').addEventListener('click', () => {
  if (state.isAdmin) openCafeSettings();
});

document.getElementById('logoFileInput').addEventListener('change', e => {
  if (!state.isAdmin) return openAdminModal();
  const file = e.target.files[0];
  if (!file) return;
  const reader = new FileReader();
  reader.onload = async () => {
    try {
      const res = await fetchJson('./api/logo', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ filename: file.name, dataUrl: reader.result })
      });
      if (res.ok) {
        if (state.serverMode === 'local') {
          state.config.logoFile = res.logoUrl.split('/').pop().split('?')[0];
          delete state.config.logoUrl;
        } else {
          state.config.logoUrl = res.logoUrl;
        }
        applyConfig(state.config);
        showToast('Logo uploaded & saved globally!');
      }
    } catch (err) {
      showToast(err.message || 'Logo upload failed!');
    }
  };
  reader.readAsDataURL(file);
});

document.getElementById('btnSaveSettings').addEventListener('click', async () => {
  if (!state.isAdmin) return openAdminModal();
  const hiddenSections = [];
  document.querySelectorAll('#secToggleGrid input[data-sec-toggle]').forEach(cb => {
    if (!cb.checked) hiddenSections.push(cb.dataset.secToggle);
  });
  const nextCfg = {
    cafeName: document.getElementById('inputCafeName').value,
    tagline: document.getElementById('inputTagline').value,
    phone: document.getElementById('inputPhone').value,
    address: document.getElementById('inputAddress').value,
    tickerNote: document.getElementById('inputTickerNote').value,
    hiddenSections
  };
  try {
    const res = await fetchJson('./api/config', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify(nextCfg)
    });
    if (res.ok) {
      applyConfig(res.config);
      syncAdminUI();
      renderTicker();
      renderNotifications();
      renderCards();
      closeModal('modalSettings');
      showToast('Settings & Section Visibility saved globally!');
    }
  } catch (err) {
    showToast(err.message || 'Settings save failed!');
  }
});

document.getElementById('btnChangePassword').addEventListener('click', async () => {
  if (!state.isAdmin) return openAdminModal();
  const currentPassword = document.getElementById('curAdminPass').value;
  const newUserId = document.getElementById('newAdminUserId').value.trim();
  const newPassword = document.getElementById('newAdminPass').value;
  if (!currentPassword || !newPassword) return showToast('Purana aur Naya password dono daalein.');
  try {
    const res = await fetchJson('./api/auth/change-password', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ currentPassword, newUserId, newPassword })
    });
    if (res.ok) {
      state.adminUser = res.userId || newUserId;
      syncAdminUI();
      document.getElementById('curAdminPass').value = '';
      document.getElementById('newAdminPass').value = '';
      showToast('✅ Admin User ID / Password update ho gaya!');
    }
  } catch (err) {
    showToast(err.message || 'Password update failed!');
  }
});

document.getElementById('btnAddItem').addEventListener('click', () => {
  if (!state.isAdmin) return openAdminModal();
  openModal('modalAddItem');
});
document.getElementById('btnSaveItem').addEventListener('click', async () => {
  if (!state.isAdmin) return openAdminModal();
  const payload = {
    title: document.getElementById('itemTitle').value,
    url: document.getElementById('itemUrl').value,
    category: document.getElementById('itemCategory').value,
    badge: document.getElementById('itemBadge').value,
    summary: document.getElementById('itemSummary').value,
    fee: document.getElementById('itemFee').value,
    eligibility: document.getElementById('itemEligibility').value,
    docs: document.getElementById('itemDocs').value,
    pinned: document.getElementById('itemPinned').checked,
    adminOnly: document.getElementById('itemAdminOnly').checked
  };
  if (!payload.title || !payload.url) return showToast('Title aur URL dono daalein.');
  try {
    const res = await fetchJson('./api/custom', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify(payload)
    });
    if (res.ok) {
      state.custom = res.items;
      ['itemTitle','itemUrl','itemBadge','itemSummary','itemFee','itemEligibility','itemDocs'].forEach(id => document.getElementById(id).value = '');
      document.getElementById('itemAdminOnly').checked = false;
      closeModal('modalAddItem');
      renderCards();
      showToast('Link saved globally!');
    }
  } catch (err) {
    showToast(err.message || 'Save failed!');
  }
});

function buildAiPassportPrompt() {
  const bg = document.getElementById('aiBgSelect').value;
  const dress = document.getElementById('aiDressSelect').value;
  return `Transform this uploaded photo into a clean, high-resolution, print-ready official Indian Government Form / Passport-size photograph (3:4 / 3.5x4.5 cm portrait framing).

STRICT RULES (DO NOT VIOLATE):
1. ZERO FACE ALTERATION: Preserve the exact facial identity, exact eye shape, nose, lips, jawline, eyebrows, beard/hairline, natural skin tone, and any moles/marks 100% faithfully from the original image. No face swap, no plastic smoothing, no artificial beauty filter.
2. POSE & FRAMING: Front-facing straight head and level shoulders, eyes looking directly at camera, centered passport crop showing full head, hair, and upper chest with proper margin above the hair.
3. BACKGROUND: Replace background cleanly with a ${bg}, ensuring razor-sharp hair edges with no halo or color spill.
4. ATTIRE: Dress the subject in ${dress}.
5. STUDIO BRIGHTNESS & PRINT QUALITY: Apply balanced soft 3-point photography studio lighting, natural bright skin clarity (well-lit, clean contrast, zero harsh shadows on face or neck), DSLR 85mm crisp sharpness, suitable for direct high-DPI glossy photo paper printing and official Govt portals.`;
}

function openAiPhotoMakerModal() {
  if (!state.isAdmin && getHiddenSet().has('resume_tools')) {
    showToast('🔒 AI Photo Maker sirf Admin Panel me available hai.');
    return openAdminModal();
  }
  document.getElementById('aiPromptPreview').value = buildAiPassportPrompt();
  openModal('modalAiPhoto');
}

['aiBgSelect', 'aiDressSelect'].forEach(id => {
  const el = document.getElementById(id);
  if (el) el.addEventListener('change', () => {
    document.getElementById('aiPromptPreview').value = buildAiPassportPrompt();
  });
});

document.getElementById('btnOnlyCopyAiPrompt').addEventListener('click', async () => {
  const txt = document.getElementById('aiPromptPreview').value;
  await copyText(txt);
  showToast('✅ High-Quality Passport Prompt copied!');
});

document.getElementById('btnOpenChatGpt').addEventListener('click', async () => {
  const txt = document.getElementById('aiPromptPreview').value;
  await copyText(txt);
  showToast('✅ Prompt copied! ChatGPT me photo upload karke Ctrl+V paste karein.');
  window.open('https://chatgpt.com/', '_blank', 'noopener');
});

document.getElementById('btnOpenGemini').addEventListener('click', async () => {
  const txt = document.getElementById('aiPromptPreview').value;
  await copyText(txt);
  showToast('✅ Prompt copied! Gemini me photo upload karke Ctrl+V paste karein.');
  window.open('https://gemini.google.com/app', '_blank', 'noopener');
});

document.getElementById('cardsGrid').addEventListener('click', async e => {
  if (e.target.closest('a.open-page-link, a.card-title-link')) {
    return;
  }
  const directEl = e.target.closest('[data-direct]');
  if (directEl) {
    if (directEl.getAttribute('href') === '#ai-photo-maker') {
      e.preventDefault();
      openAiPhotoMakerModal();
    }
    return;
  }
  const bmBtn = e.target.closest('[data-bm]');
  if (bmBtn) {
    e.stopPropagation();
    const id = bmBtn.dataset.bm;
    if (state.bookmarks.has(id)) {
      state.bookmarks.delete(id);
      showToast('Bookmark hataya gaya.');
    } else {
      state.bookmarks.add(id);
      showToast('🔖 Form Saved shortlist me add ho gaya!');
    }
    localStorage.setItem('sdc_bookmarks', JSON.stringify([...state.bookmarks]));
    renderCards();
    return;
  }
  const waBtn = e.target.closest('[data-wa]');
  if (waBtn) {
    e.stopPropagation();
    const item = renderedList[Number(waBtn.dataset.wa)];
    if (!item) return;
    const origLabel = waBtn.textContent;
    waBtn.textContent = '⏳...';
    try {
      const det = await getItemDetailsData(item);
      const waText = buildWhatsAppPost(item, det);
      const ok = await copyText(waText);
      if (ok) showToast('✅ WhatsApp Post copy ho gaya! Group me paste karein.');
      else openItemDetails(item);
    } catch {
      const waText = buildWhatsAppPost(item, null);
      await copyText(waText);
      showToast('✅ Basic WhatsApp Post copied!');
    } finally {
      waBtn.textContent = origLabel;
    }
    return;
  }
  const admOnlyBtn = e.target.closest('[data-admonly]');
  const pinBtn = e.target.closest('[data-pin]');
  const delBtn = e.target.closest('[data-del]');
  if (admOnlyBtn) {
    e.stopPropagation();
    if (!state.isAdmin) return openAdminModal();
    const id = admOnlyBtn.dataset.admonly;
    try {
      const res = await fetchJson('./api/custom', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ action: 'toggleAdminOnly', id })
      });
      if (res.ok) {
        state.custom = res.items;
        renderCards();
        const toggled = res.items.find(x => x.id === id);
        showToast(toggled && toggled.adminOnly ? '🔒 Link sirf Admin Panel me rakha gaya!' : '👁️ Link ab Normal users ko bhi dikhega!');
      }
    } catch (err) { showToast(err.message || 'Update failed!'); }
    return;
  }
  if (pinBtn) {
    e.stopPropagation();
    if (!state.isAdmin) return openAdminModal();
    const id = pinBtn.dataset.pin;
    try {
      const res = await fetchJson('./api/custom', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ action: 'togglePin', id })
      });
      if (res.ok) { state.custom = res.items; renderCards(); }
    } catch (err) { showToast(err.message || 'Pin failed!'); }
    return;
  }
  if (delBtn) {
    e.stopPropagation();
    if (!state.isAdmin) return openAdminModal();
    const id = delBtn.dataset.del;
    try {
      const res = await fetchJson(`./api/custom?id=${encodeURIComponent(id)}`, { method: 'DELETE' });
      if (res.ok) { state.custom = res.items; renderCards(); showToast('Removed.'); }
    } catch (err) { showToast(err.message || 'Delete failed!'); }
    return;
  }
  const card = e.target.closest('.item-card[data-idx]');
  if (card) {
    const item = renderedList[Number(card.dataset.idx)];
    if (item && item.url === '#ai-photo-maker') {
      openAiPhotoMakerModal();
      return;
    }
    if (item) openItemDetails(item);
  }
});

applyLanguageUI();
updateClock();
setInterval(updateClock, 1000);
loadAll().then(() => {
  checkUrlResetToken();
  setTimeout(sendVisitorPing, 1100);
});
setInterval(() => { if (!document.hidden) sendVisitorPing(); }, 45 * 1000);
setInterval(() => loadFeeds(false), 5 * 60 * 1000);
document.addEventListener('visibilitychange', () => {
  if (!document.hidden && (Date.now() - lastFeedCheckAt) > 5 * 60 * 1000) {
    loadFeeds(false);
  }
});

// Discrete admin shortcut & cached-SPA escape:
if (/\/admin\/?$/i.test(window.location.pathname) || new URLSearchParams(window.location.search).get('admin') === '1' || window.location.hash === '#admin') {
  window.location.replace(window.location.hostname.endsWith('github.io') ? 'https://sargamcafe.pages.dev/admin' : '/admin?fresh=' + Date.now());
}
window.addEventListener('keydown', e => {
  if (e.ctrlKey && e.shiftKey && e.key.toLowerCase() === 'a') {
    e.preventDefault();
    window.location.href = window.location.hostname.endsWith('github.io') ? 'https://sargamcafe.pages.dev/admin' : '/admin?fresh=' + Date.now();
  }
});
