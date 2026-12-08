function makePostSlug(title, id = '') {
  let s = String(title || '').replace(/^(?:BPSC\s*Official|BSSC\s*Official|BPSSC\s*Official|BTSC\s*Official)\s*:\s*/i, '');
  s = s.replace(/\|\s*Last\s*Date.*$/i, '').replace(/\[[^\]]+\]/g, ' ').replace(/&/g, ' and ').toLowerCase();
  s = s.replace(/[^a-z0-9]+/g, '-').replace(/^-+|-+$/g, '');
  if (s.length > 72) {
    const cut = s.slice(0, 72);
    s = s[72] && s[72] !== '-' && cut.includes('-') ? cut.slice(0, cut.lastIndexOf('-')) : cut;
    s = s.replace(/^-+|-+$/g, '');
  }
  if (s.length < 6) {
    const tail = String(id || 'update').toLowerCase().replace(/[^a-z0-9]+/g, '-').replace(/^-+|-+$/g, '');
    s = tail ? `post-${tail}` : 'sargam-update';
  }
  return s;
}

function esc(s) {
  return String(s || '')
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;');
}

function buildFallbackShortInfo(item) {
  const cleanTitle = String(item.title || '').replace(/\|\s*Last\s*Date.*$/i, '').trim();
  const dom = item.officialDomain || 'the official portal';
  const catPhrase = {
    admit_cards: 'admit card, exam date, and exam city slip schedule',
    answer_keys: 'provisional/final answer key PDF and objection schedule',
    results: 'official result, merit list, and scorecard details',
    admission: 'online admission application, counselling dates, and seat allotment',
    scholarships: 'scholarship registration, income eligibility, and DBT payment schedule',
    schemes: 'government welfare scheme benefits, eligibility rules, and registration steps',
    offline_forms: 'offline application form download, postal submission, and document verification',
    govt_portals: 'verified citizen service portal features, login instructions, and direct services',
    universities: 'university exam form, notice schedule, and student portal updates',
  }[item.category] || 'online application schedule, eligibility criteria, and recruitment notification';
  const parts = [`The concerned authority has released an official notification for ${cleanTitle} on ${dom} covering ${catPhrase}.`];
  if (item.advtNo) parts.push(`Candidates can refer to Advertisement / Notice No. ${item.advtNo} for complete official terms.`);
  if (item.seats) parts.push(`This notice covers ${item.seats} as per the official circular.`);
  if (item.category === 'admit_cards') parts.push('Applicants should download their official admit card, verify exam center and shift timing carefully, and carry a valid original Photo ID to the exam center.');
  else if (item.category === 'answer_keys') parts.push('Candidates should check official answers against their question booklet set and submit any online objections before the closing deadline.');
  else if (item.category === 'results') parts.push('Candidates can verify their roll number in the official result PDF or scorecard and keep a printout for counselling and document verification.');
  else if (item.lastDate) parts.push(`Eligible candidates should verify documents and submit applications before ${item.lastDate}.`);
  else parts.push('Candidates should read the full official notification carefully and prepare scanned documents in advance.');
  return parts.join(' ');
}

function buildFallbackHowToApply(item, dom) {
  const host = dom || 'the official portal';
  const advt = item.advtNo ? ` (Advt / Notice No. ${item.advtNo})` : '';
  if (item.category === 'admit_cards') {
    return [
      `Visit the official portal (${host}) using the verified link above${advt}.`,
      "Click the 'Download Admit Card / Hall Ticket / Exam City' link.",
      'Enter Registration Number / Roll Number, Date of Birth (DOB), and security captcha.',
      'Check Exam Date, Shift Timing, City, and Photograph printed carefully.',
      'Print A4 copy of the Admit Card along with one valid original Photo ID.',
    ];
  }
  if (item.category === 'answer_keys') {
    return [
      `Open the official portal (${host}) or click Download Answer Key PDF above.`,
      'Log in with Registration ID / Roll Number and Password (if login required) or view PDF directly.',
      'Match Question Booklet Set / Shift answers against the official provisional or final key.',
      'Submit online objections (if applicable) before the closing deadline with authentic references.',
    ];
  }
  if (item.category === 'results') {
    return [
      `Open the official portal (${host}) from the link box above${advt}.`,
      'Click on the official Result / Merit List / Scorecard PDF link.',
      'Search your Roll Number in the PDF or log in to download your Scorecard.',
      'Save and print the Scorecard / Allotment Letter for document verification.',
    ];
  }
  return [
    `Open the verified official portal (${host}) and read the full Official Notification PDF${advt}.`,
    'Check eligibility qualification, age limit, category seats, and fee details carefully.',
    'Prepare clean scans of Photo, Signature, Aadhaar / Photo ID, and required certificates.',
    'Complete Registration and Candidate Login, fill all details accurately, and upload documents.',
    'Pay the application fee online (if applicable), submit finally before deadline, and print the Confirmation Receipt.',
  ];
}

async function readStaticJson(env, origin, path, fallback) {
  try {
    const res = await env.ASSETS.fetch(new URL(path, origin));
    if (res && res.ok) return await res.json();
  } catch {}
  return fallback;
}

const CAT_LABELS = {
  forms: 'Online Form',
  offline_forms: 'Offline Form',
  admit_cards: 'Admit Card',
  answer_keys: 'Answer Key',
  results: 'Result',
  admission: 'Admission',
  universities: 'University',
  scholarships: 'Scholarship',
  schemes: 'Govt Scheme',
  govt_portals: 'Govt Portal',
};

export async function onRequestGet({ params, request, env }) {
  const url = new URL(request.url);
  const origin = url.origin;
  const slugSegs = Array.isArray(params.slug) ? params.slug : (params.slug ? [params.slug] : []);
  const reqSlug = decodeURIComponent(slugSegs[0] || '').trim().toLowerCase();

  if (!reqSlug) {
    return Response.redirect(`${origin}/`, 302);
  }

  const [feeds, detailsCache, rawStaticCustom, staticCfg, staticMod] = await Promise.all([
    readStaticJson(env, origin, '/data/feeds.json', { items: [] }),
    readStaticJson(env, origin, '/data/details_cache.json', {}),
    readStaticJson(env, origin, '/data/custom_items.json', []),
    readStaticJson(env, origin, '/data/config.json', { cafeName: 'Sargam Digital Cafe' }),
    readStaticJson(env, origin, '/data/approvals.json', { requireApproval: true, posts: {} }),
  ]);

  let cfg = staticCfg;
  let customItems = Array.isArray(rawStaticCustom) ? rawStaticCustom : (rawStaticCustom.items || []);
  let modState = { requireApproval: staticMod.requireApproval !== false, posts: staticMod.posts || {} };
  if (env.SDC_DATA) {
    try {
      const [kvCfg, logoMeta, kvCustom, deletedIds, kvMod] = await Promise.all([
        env.SDC_DATA.get('config', 'json'),
        env.SDC_DATA.get('logo_meta', 'json'),
        env.SDC_DATA.get('custom_items', 'json'),
        env.SDC_DATA.get('deleted_custom_ids', 'json'),
        env.SDC_DATA.get('post_moderation_v1', 'json'),
      ]);
      if (kvCfg) cfg = { ...staticCfg, ...kvCfg };
      if (logoMeta && logoMeta.v) cfg.logoUrl = `/api/logo?v=${logoMeta.v}`;
      if (kvMod) {
        modState = {
          requireApproval: kvMod.requireApproval !== undefined ? Boolean(kvMod.requireApproval) : modState.requireApproval,
          posts: { ...modState.posts, ...(kvMod.posts || {}) },
        };
      }
      const delSet = new Set(deletedIds || []);
      if (Array.isArray(kvCustom)) {
        const kvMap = new Map(kvCustom.map(x => [x.id, x]));
        const staticIds = new Set(customItems.map(x => x.id));
        const extraKv = kvCustom.filter(k => k && k.id && !staticIds.has(k.id) && !delSet.has(k.id));
        const mergedStatic = customItems.filter(s => s && s.id && !delSet.has(s.id)).map(s => {
          const ko = kvMap.get(s.id);
          return ko ? { ...s, pinned: ko.pinned !== undefined ? ko.pinned : s.pinned, adminOnly: ko.adminOnly !== undefined ? ko.adminOnly : s.adminOnly } : s;
        });
        customItems = [...extraKv, ...mergedStatic];
      } else {
        customItems = customItems.filter(s => s && s.id && !delSet.has(s.id));
      }
    } catch {}
  }

  const applyMod = (it, isCustom) => {
    const me = modState.posts[it.id];
    const st = (me && me.status) ? me.status : (isCustom ? 'approved' : 'pending');
    const out = { ...it, modStatus: st };
    if (me) {
      const clearableUrls = new Set(['officialUrl', 'applyUrl', 'loginUrl', 'paymentUrl', 'notifUrl', 'examCityUrl', 'answerKeyUrl', 'objectionUrl']);
      for (const k of ['title', 'slug', 'category', 'advtNo', 'officialDomain', 'officialUrl', 'applyUrl', 'loginUrl', 'paymentUrl', 'notifUrl', 'examCityUrl', 'answerKeyUrl', 'objectionUrl', 'startDate', 'lastDate', 'fee', 'eligibility', 'ageLimit', 'summary', 'verificationNote', 'badge']) {
        if (me[k] !== undefined && me[k] !== null) {
          const sv = String(me[k]).trim();
          if (sv !== '' || clearableUrls.has(k)) out[k] = sv;
        }
      }
      if (me.totalPost) out.seats = me.totalPost;
      if (me.applyUrl !== undefined) {
        out.url = String(me.applyUrl).trim() || (Array.isArray(me.extraLinks) && me.extraLinks[0] && me.extraLinks[0].url) || (Array.isArray(me.actions) && me.actions[0] && me.actions[0].url) || out.officialUrl || '';
      }
      if (Array.isArray(me.tags)) out.tags = me.tags;
      if (Array.isArray(me.extraLinks)) {
        out.extraLinks = me.extraLinks.filter(l => l && l.url && String(l.url).trim()).map(l => ({ label: String(l.label || 'Official Link').trim(), url: String(l.url).trim() }));
      }
      if (Array.isArray(me.actions)) {
        out.actions = me.actions.filter(l => l && l.url && String(l.url).trim()).map(l => ({ label: String(l.label || 'Official Link').trim(), url: String(l.url).trim() }));
      }
    }
    return out;
  };

  const allPosts = [
    ...customItems.filter(x => x && !x.adminOnly).map(x => applyMod(x, true)),
    ...(feeds.items || []).map(x => applyMod(x, false)),
  ].filter(it => modState.requireApproval ? it.modStatus === 'approved' : it.modStatus !== 'rejected');

  const item = allPosts.find(it => {
    const s = (it.slug || makePostSlug(it.title, it.id)).toLowerCase();
    return s === reqSlug || String(it.id || '').toLowerCase() === reqSlug;
  });

  if (!item) {
    return new Response(
      `<!DOCTYPE html><html lang="en"><head><meta charset="UTF-8"/><meta name="viewport" content="width=device-width,initial-scale=1.0"/><title>Post Not Found — Sargam Digital Cafe</title><link rel="stylesheet" href="/styles.css"/></head><body style="padding:40px 16px;text-align:center"><main class="container"><div class="legal-card"><h1>Post Not Found or Pending Approval</h1><p style="margin:12px 0;color:var(--text-muted)">This post is either pending admin verification or archived. Browse verified official notifications on the homepage.</p><a class="btn btn-primary" href="/">← Return to Homepage</a></div></main></body></html>`,
      { status: 404, headers: { 'Content-Type': 'text/html; charset=utf-8', 'Cache-Control': 'no-store' } }
    );
  }

  const me = modState.posts[item.id] || null;
  const rawDet = detailsCache[item.id] || null;
  const det = me ? {
    ...(rawDet || {}),
    ...(me.shortInfo ? { shortInfo: me.shortInfo } : {}),
    ...(me.totalPost ? { totalPost: me.totalPost } : {}),
    ...(me.advtNo ? { advtNo: me.advtNo } : {}),
    ...(me.officialUrl !== undefined ? { officialUrl: me.officialUrl } : {}),
    ...(me.applyUrl !== undefined ? { applyUrl: me.applyUrl } : {}),
    ...(me.loginUrl !== undefined ? { loginUrl: me.loginUrl } : {}),
    ...(me.paymentUrl !== undefined ? { paymentUrl: me.paymentUrl } : {}),
    ...(me.notifUrl !== undefined ? { notificationUrl: me.notifUrl } : {}),
    ...(me.examCityUrl !== undefined ? { examCityUrl: me.examCityUrl } : {}),
    ...(me.answerKeyUrl !== undefined ? { answerKeyUrl: me.answerKeyUrl } : {}),
    ...(me.objectionUrl !== undefined ? { objectionUrl: me.objectionUrl } : {}),
    ...(Array.isArray(me.extraLinks) ? { extraLinks: me.extraLinks } : {}),
    ...(Array.isArray(me.actions) ? { actions: me.actions } : {}),
    ...(Array.isArray(me.howToApply) && me.howToApply.length ? { howToApply: me.howToApply } : {}),
    ...(Array.isArray(me.documentsRequired) && me.documentsRequired.length ? { documentsRequired: me.documentsRequired } : {}),
    ...(Array.isArray(me.documentsOptional) ? { documentsOptional: me.documentsOptional } : {}),
  } : rawDet;
  const slug = item.slug || makePostSlug(item.title, item.id);
  const title = item.title;
  const cafeName = cfg.cafeName || 'Sargam Digital Cafe';
  const catLbl = CAT_LABELS[item.category] || 'Latest Update';
  const rawShort = (det && det.shortInfo) || item.summary || '';
  const shortInfo = rawShort.length >= 45 ? rawShort : buildFallbackShortInfo(item);
  const metaDesc = shortInfo.length > 158
    ? `${shortInfo.slice(0, 158).replace(/\s+\S*$/, '').replace(/[,;:\s]+$/, '')}.`
    : shortInfo;
  const canonical = `${origin}/post/${slug}`;

  const applyHref = item.answerKeyUrl || item.applyUrl || item.admitCardUrl || item.resultUrl || (det && (det.answerKeyUrl || det.applyUrl)) || item.url;
  const officialHref = (det && det.officialUrl) || item.officialUrl || applyHref;
  const notifHref = (det && det.notificationUrl) || item.notifUrl || '';
  const loginHref = (det && det.loginUrl) || item.loginUrl || '';
  const payHref = (det && det.paymentUrl) || item.paymentUrl || '';
  const cityHref = (det && det.examCityUrl) || item.examCityUrl || '';
  const objHref = (det && det.objectionUrl) || item.objectionUrl || '';
  const advt = (det && det.advtNo) || item.advtNo || '';
  let dom = item.officialDomain || '';
  if (!dom) {
    try { dom = new URL(officialHref).hostname.replace(/^www\./, ''); } catch {}
  }

  const dates = (det && Array.isArray(det.dates) && det.dates.length)
    ? det.dates
    : [item.startDate ? `Application Begin: ${item.startDate}` : '', item.lastDate ? `Last Date: ${item.lastDate}` : ''].filter(Boolean);
  const fees = (det && Array.isArray(det.fees) && det.fees.length) ? det.fees : (item.fee ? [item.fee] : []);
  const age = (det && Array.isArray(det.ageLimit)) ? det.ageLimit : [];
  const elig = (det && Array.isArray(det.eligibility) && det.eligibility.length) ? det.eligibility : (item.eligibility ? [item.eligibility] : []);
  const totalPost = (det && det.totalPost) || item.seats || '';
  const tables = (det && Array.isArray(det.vacancyTables)) ? det.vacancyTables : [];
  const howSteps = (det && Array.isArray(det.howToApply) && det.howToApply.length) ? det.howToApply : buildFallbackHowToApply(item, dom);
  const reqDocs = (det && Array.isArray(det.documentsRequired) && det.documentsRequired.length)
    ? det.documentsRequired
    : (item.docs ? item.docs.split(',').map(x => x.trim()).filter(Boolean) : ['Passport Size Color Photo & Signature', 'Aadhaar Card / Valid Photo ID Proof', '10th / 12th / Required Academic Marksheets']);
  const optDocs = (det && Array.isArray(det.documentsOptional)) ? det.documentsOptional : [];
  const budgetRows = Array.isArray(item.budgetRows) ? item.budgetRows : [];
  const related = allPosts.filter(x => x && x.id !== item.id && x.category === item.category).slice(0, 5);

  const logoSrc = cfg.logoUrl ? cfg.logoUrl : (cfg.logoFile ? `/logo/${cfg.logoFile}` : '');
  const logoHtml = logoSrc ? `<img src="${esc(logoSrc)}" alt="${esc(cafeName)} Logo" width="52" height="52" />` : '<span>SC</span>';

  const ldJson = JSON.stringify({
    '@context': 'https://schema.org',
    '@type': (item.category === 'forms' || item.category === 'offline_forms') ? 'JobPosting' : 'Article',
    title,
    headline: title,
    description: metaDesc,
    datePosted: item.sortTs ? new Date(Number(item.sortTs)).toISOString().slice(0, 10) : new Date().toISOString().slice(0, 10),
    url: canonical,
    publisher: { '@type': 'Organization', name: cafeName, url: `${origin}/` },
  });

  const waLines = [`*${title}*`, ''];
  if (officialHref) waLines.push(`Official Website: ${officialHref}`);
  if (applyHref) waLines.push(`Direct Link: ${applyHref}`);
  if (item.lastDate) waLines.push(`Last Date: ${item.lastDate}`);
  waLines.push('', '*Required Documents:*', ...reqDocs.slice(0, 5).map(d => `- ${d}`), '', `Full Guide: ${canonical}`, `-- ${cafeName}`);
  const waText = waLines.join('\n');

  const tablesHtml = tables.map(tbl => `
    <section class="det-box">
      <h3>${esc(tbl.title || 'Vacancy & Seat Details')}</h3>
      <div class="det-table-wrap tbl-wrap"><table class="det-table">
        <thead><tr>${(tbl.headers || []).map(h => `<th>${esc(h)}</th>`).join('')}</tr></thead>
        <tbody>${(tbl.rows || []).map(r => `<tr>${r.map(c => `<td>${esc(c)}</td>`).join('')}</tr>`).join('')}</tbody>
      </table></div>
    </section>`).join('');

  const budgetHtml = budgetRows.length ? `
    <section class="det-box">
      <h3>${esc(item.budgetHeading || 'Allocation / Outlay Breakdown')}</h3>
      <div class="budget-list">
        ${budgetRows.map(b => `<div class="budget-row"><div><strong>${esc(b.sector || '')}</strong><div class="budget-note">${esc(b.note || '')}</div></div><span class="budget-amt">${esc(b.amount || '')}</span></div>`).join('')}
      </div>
    </section>` : '';

  const html = `<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="UTF-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1.0" />
  <title>${esc(title)} — ${esc(cafeName)}</title>
  <meta name="description" content="${esc(metaDesc)}" />
  <link rel="canonical" href="${esc(canonical)}" />
  <meta property="og:type" content="article" />
  <meta property="og:title" content="${esc(title)}" />
  <meta property="og:description" content="${esc(metaDesc)}" />
  <meta property="og:url" content="${esc(canonical)}" />
  <!-- Google AdSense Verification Script Slot: Paste your <script async src="https://pagead2.googlesyndication.com/pagead/js/adsbygoogle.js?client=ca-pub-XXXX" crossorigin="anonymous"></script> here -->
  <link rel="stylesheet" href="/styles.css" />
  <script type="application/ld+json">${ldJson}</script>
</head>
<body>
  <header class="top-header">
    <div class="brand-wrap">
      <a href="/" class="logo-box" aria-label="Home">${logoHtml}</a>
      <div class="brand-text">
        <a href="/" class="brand-link"><span class="brand-name-span">${esc(cafeName)}</span></a>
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
      <a href="/">Home</a> <span>/</span> <span>${esc(catLbl)}</span> <span>/</span> <span aria-current="page">${esc(title.slice(0, 65))}</span>
    </nav>

    <article class="post-article">
      <div class="post-meta-strip">
        <span class="cat-badge cat-${esc(item.category)}">${esc(catLbl)}</span>
        ${advt ? `<span class="advt-badge">Advt / Notice: ${esc(advt)}</span>` : ''}
        ${item.lastDate ? `<span class="cd-pill cd-last">Last Date: <b>${esc(item.lastDate)}</b></span>` : ''}
        ${dom ? `<span class="verified-bar">Official Portal: <code>${esc(dom)}</code></span>` : ''}
      </div>

      <h1 class="post-h1">${esc(title)}</h1>

      <div class="det-official-banner">
        <div>
          <div style="font-size:12.5px;font-weight:700;color:var(--green)">${esc((det && det.verificationNote) || item.verificationNote || 'Verified Official Notification & Direct Portal Links')}</div>
          <div style="font-size:12px;color:var(--text-muted)">Official Domain: <b>${esc(dom || 'Official Portal')}</b>${item.pubDate ? ` • Updated: ${esc(item.pubDate)}` : ''}</div>
        </div>
        <div class="det-official-btns">
          <a class="btn btn-primary" href="${esc(applyHref)}" target="_blank" rel="noopener">Direct Official Link ↗</a>
          ${objHref && objHref !== applyHref ? `<a class="btn btn-outline" href="${esc(objHref)}" target="_blank" rel="noopener">Raise Objection ↗</a>` : ''}
          ${cityHref && cityHref !== applyHref ? `<a class="btn btn-outline" href="${esc(cityHref)}" target="_blank" rel="noopener">Exam City ↗</a>` : ''}
          ${loginHref && loginHref !== applyHref ? `<a class="btn btn-outline" href="${esc(loginHref)}" target="_blank" rel="noopener">Candidate Login ↗</a>` : ''}
          ${payHref && payHref !== applyHref ? `<a class="btn btn-outline" href="${esc(payHref)}" target="_blank" rel="noopener">Fee Payment ↗</a>` : ''}
          ${notifHref && notifHref !== officialHref ? `<a class="btn btn-outline" href="${esc(notifHref)}" target="_blank" rel="noopener">Official Notice PDF ↗</a>` : ''}
          ${officialHref && officialHref !== applyHref ? `<a class="btn btn-success" href="${esc(officialHref)}" target="_blank" rel="noopener">Official Website ↗</a>` : ''}
          ${((det && Array.isArray(det.extraLinks)) ? det.extraLinks : (Array.isArray(item.extraLinks) ? item.extraLinks : [])).filter(l => l && l.url).map(l => `<a class="btn btn-outline" href="${esc(l.url)}" target="_blank" rel="noopener">${esc(l.label || 'Open Link')} ↗</a>`).join('')}
        </div>
      </div>

      <!-- AdSense In-Article Unit Slot 1: Insert <ins class="adsbygoogle"> block here after approval -->
      <div class="ad-slot-anchor" data-ad-slot="post-top" aria-hidden="true"></div>

      <section class="det-box">
        <h2>Short Information &amp; Overview</h2>
        <p class="det-short-para">${esc(shortInfo)}</p>
      </section>

      <div class="det-grid">
        ${dates.length ? `<div class="det-box"><h3>Important Dates</h3><ul>${dates.map(d => `<li>${esc(d)}</li>`).join('')}</ul></div>` : ''}
        ${fees.length ? `<div class="det-box"><h3>Application Fee</h3><ul>${fees.map(f => `<li>${esc(f)}</li>`).join('')}</ul></div>` : ''}
        ${(age.length || totalPost) ? `<div class="det-box"><h3>Age Limit &amp; Total Post</h3><ul>${totalPost ? `<li><b>Total Post / Vacancy:</b> ${esc(totalPost)}</li>` : ''}${age.map(a => `<li>${esc(a)}</li>`).join('')}</ul></div>` : ''}
        ${elig.length ? `<div class="det-box"><h3>Eligibility / Qualification</h3><ul>${elig.map(e => `<li>${esc(e)}</li>`).join('')}</ul></div>` : ''}
      </div>

      ${tablesHtml}
      ${budgetHtml}

      <section class="det-box how-to-apply-box">
        <h2>How to Apply / Download (Step-by-Step)</h2>
        <ol class="how-steps-list">${howSteps.map(st => `<li>${esc(st)}</li>`).join('')}</ol>
      </section>

      <section class="det-box doc-check-wrap" id="detDocChecklistBox">
        <div class="doc-check-head">
          <h2>Interactive Documents Checklist (Click Ready Items)</h2>
          <span class="doc-ready-pill" id="docReadyCounter">0 / ${reqDocs.length + optDocs.length} Ready</span>
        </div>
        <div class="doc-group-title req">Required / Compulsory Documents (${reqDocs.length})</div>
        <div class="doc-checklist">
          ${reqDocs.map(d => `<label class="doc-check-item"><input type="checkbox" value="${esc(d)}" /><span>${esc(d)}</span></label>`).join('')}
        </div>
        ${optDocs.length ? `
          <div class="doc-group-title opt">Optional / Category-Wise Documents (Kyu Chahiye?)</div>
          <div class="doc-checklist">
            ${optDocs.map(o => {
              const nm = typeof o === 'string' ? o : (o.name || '');
              const rs = typeof o === 'object' && o.reason ? o.reason : 'Only required if claiming reservation or special category benefit.';
              return `<label class="doc-check-item optional"><div class="doc-check-main"><input type="checkbox" value="${esc(nm)}" /><span>${esc(nm)}</span></div><div class="doc-reason"><b>Kyu chahiye:</b> ${esc(rs)}</div></label>`;
            }).join('')}
          </div>` : ''}
      </section>

      <!-- AdSense In-Article Unit Slot 2 -->
      <div class="ad-slot-anchor" data-ad-slot="post-mid" aria-hidden="true"></div>

      ${(() => {
        const rawAct = (det && det.actions !== undefined) ? det.actions : (item.actions || []);
        const actList = (Array.isArray(rawAct) ? rawAct : (rawAct && rawAct.url ? [rawAct] : [])).filter(a => a && a.url);
        return actList.length ? `
          <section class="det-box">
            <h2>🔗 All Verified Official Portal Links</h2>
            <div class="det-actions">${actList.map(a => `<a class="btn btn-primary" href="${esc(a.url)}" target="_blank" rel="noopener">${esc(a.label || 'Open Link')} ↗</a>`).join('')}</div>
          </section>` : '';
      })()}

      <section class="wa-share-box">
        <div class="wa-head">
          <h2>WhatsApp Group Post (Editable)</h2>
          <div style="display:flex;gap:6px;flex-wrap:wrap">
            <button type="button" class="btn btn-wa" id="btnPostWaCopy">Copy WhatsApp Message</button>
            <a class="btn btn-outline" id="btnPostWaOpen" href="https://wa.me/?text=${encodeURIComponent(waText)}" target="_blank" rel="noopener">Share on WhatsApp</a>
          </div>
        </div>
        <textarea class="wa-textarea" id="postWaTextarea" spellcheck="false">${esc(waText)}</textarea>
      </section>

      ${related.length ? `
        <section class="det-box related-posts-box">
          <h2>Related Verified Official Updates</h2>
          <ul class="related-links-list">
            ${related.map(r => {
              const rSlug = r.slug || makePostSlug(r.title, r.id);
              return `<li><a href="/post/${esc(rSlug)}">${esc(r.title)}</a></li>`;
            }).join('')}
          </ul>
        </section>` : ''}
    </article>
  </main>

  <footer class="site-footer">
    <div class="footer-inner">
      <div class="footer-brand">
        <strong>${esc(cafeName)}</strong>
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
      var key = ${JSON.stringify(item.id)};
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
</html>`;

  return new Response(html, {
    status: 200,
    headers: { 'Content-Type': 'text/html; charset=utf-8', 'Cache-Control': 'public, max-age=120' },
  });
}
