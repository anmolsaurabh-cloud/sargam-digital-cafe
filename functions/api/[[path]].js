const COOKIE_NAME = 'sdc_admin';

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

function json(data, status = 200, extraHeaders = {}) {
  return new Response(JSON.stringify(data), {
    status,
    headers: {
      'Content-Type': 'application/json; charset=utf-8',
      'Cache-Control': 'no-store',
      ...extraHeaders,
    },
  });
}

function timingSafeEqual(a, b) {
  const sa = String(a || '');
  const sb = String(b || '');
  if (sa.length !== sb.length) return false;
  let diff = 0;
  for (let i = 0; i < sa.length; i++) diff |= sa.charCodeAt(i) ^ sb.charCodeAt(i);
  return diff === 0;
}

function toHex(buf) {
  return [...new Uint8Array(buf)].map(b => b.toString(16).padStart(2, '0')).join('');
}

function toB64Url(bytes) {
  let bin = '';
  for (let i = 0; i < bytes.length; i++) bin += String.fromCharCode(bytes[i]);
  return btoa(bin).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
}

function fromB64Url(str) {
  const pad = '='.repeat((4 - (str.length % 4)) % 4);
  const bin = atob(str.replace(/-/g, '+').replace(/_/g, '/') + pad);
  const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
  return out;
}

async function sha256Hex(text) {
  const buf = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(text));
  return toHex(buf);
}

async function hashPassword(password, salt) {
  let cur = `${salt}:${password}`;
  for (let i = 0; i < 2000; i++) {
    cur = await sha256Hex(cur);
  }
  return cur;
}

async function hmacSign(payloadStr, secret) {
  const key = await crypto.subtle.importKey(
    'raw',
    new TextEncoder().encode(secret),
    { name: 'HMAC', hash: 'SHA-256' },
    false,
    ['sign']
  );
  const sig = await crypto.subtle.sign('HMAC', key, new TextEncoder().encode(payloadStr));
  return toB64Url(new Uint8Array(sig));
}

function parseCookies(req) {
  const hdr = req.headers.get('Cookie') || '';
  const map = {};
  for (const part of hdr.split(';')) {
    const idx = part.indexOf('=');
    if (idx > 0) map[part.slice(0, idx).trim()] = part.slice(idx + 1).trim();
  }
  return map;
}

async function getAdminRecord(env) {
  if (env.SDC_DATA) {
    const kvCreds = await env.SDC_DATA.get('admin_creds', 'json');
    if (kvCreds && kvCreds.userId && kvCreds.hash && kvCreds.salt) {
      return { source: 'kv', ...kvCreds };
    }
  }
  if (env.ADMIN_USER && env.ADMIN_PASS) {
    return { source: 'env', userId: String(env.ADMIN_USER), plainPass: String(env.ADMIN_PASS) };
  }
  return null;
}

async function getSigningSecret(env, adminRec) {
  if (env.SESSION_SECRET) return String(env.SESSION_SECRET);
  if (env.SDC_DATA) {
    let sec = await env.SDC_DATA.get('session_secret');
    if (sec) return sec;
    if (adminRec) {
      const rnd = new Uint8Array(32);
      crypto.getRandomValues(rnd);
      sec = toHex(rnd);
      await env.SDC_DATA.put('session_secret', sec);
      return sec;
    }
  }
  if (adminRec && adminRec.plainPass) {
    return sha256Hex(`sdc-cf-sess:${adminRec.userId}:${adminRec.plainPass}`);
  }
  return '';
}

async function verifySession(req, env, adminRec) {
  if (!adminRec) return null;
  const secret = await getSigningSecret(env, adminRec);
  if (!secret) return null;
  const cookies = parseCookies(req);
  const raw = cookies[COOKIE_NAME] || '';
  const dot = raw.indexOf('.');
  if (dot <= 0) return null;
  const payloadB64 = raw.slice(0, dot);
  const sigB64 = raw.slice(dot + 1);
  try {
    const expectedSig = await hmacSign(payloadB64, secret);
    if (!timingSafeEqual(sigB64, expectedSig)) return null;
    const payload = JSON.parse(new TextDecoder().decode(fromB64Url(payloadB64)));
    if (!payload || !payload.exp || Date.now() > payload.exp) return null;
    if (!timingSafeEqual(payload.u, adminRec.userId)) return null;
    return { authenticated: true, userId: adminRec.userId };
  } catch {
    return null;
  }
}

async function makeSessionCookie(req, env, adminRec, userId, maxAge = 604800) {
  const secret = await getSigningSecret(env, adminRec);
  const payloadObj = { u: userId, exp: Date.now() + maxAge * 1000 };
  const payloadB64 = toB64Url(new TextEncoder().encode(JSON.stringify(payloadObj)));
  const sigB64 = await hmacSign(payloadB64, secret);
  const isHttps = new URL(req.url).protocol === 'https:';
  return `${COOKIE_NAME}=${payloadB64}.${sigB64}; Path=/; HttpOnly; SameSite=Lax; Max-Age=${maxAge}${isHttps ? '; Secure' : ''}`;
}

function clearSessionCookie(req) {
  const isHttps = new URL(req.url).protocol === 'https:';
  return `${COOKIE_NAME}=; Path=/; HttpOnly; SameSite=Lax; Max-Age=0${isHttps ? '; Secure' : ''}`;
}

async function checkPassword(adminRec, password) {
  if (!adminRec) return false;
  if (adminRec.source === 'kv') {
    const h = await hashPassword(password, adminRec.salt);
    return timingSafeEqual(h, adminRec.hash);
  }
  return timingSafeEqual(password, adminRec.plainPass);
}

async function readStaticJson(env, origin, assetPath, fallback) {
  try {
    const res = await env.ASSETS.fetch(new URL(assetPath, origin));
    if (res.ok) return await res.json();
  } catch {}
  return fallback;
}

async function sendResetEmail(env, toEmail, resetUrl) {
  const subject = 'Sargam Digital Cafe — Admin Password Reset Link';
  const text = `Sargam Digital Cafe Admin Password Reset\n\nApna naya Admin User ID aur Password set karne ke liye neeche diye link par click karein (15 minutes tak valid):\n\n${resetUrl}\n\nAgar aapne yeh request nahi ki hai, toh is email ko ignore karein.`;
  const html = `<div style="font-family:Segoe UI,Arial,sans-serif;max-width:520px;margin:0 auto;padding:20px;border:1px solid #e2e8f0;border-radius:12px">
    <h2 style="margin:0 0 12px;color:#1e293b">🔐 Admin Password Reset</h2>
    <p style="color:#475569;line-height:1.5">Sargam Digital Cafe Admin Panel ka naya User ID aur Password set karne ke liye neeche button par click karein (yeh link <b>15 minutes</b> me expire ho jayega):</p>
    <p style="margin:22px 0"><a href="${resetUrl}" style="display:inline-block;background:#2563eb;color:#fff;text-decoration:none;padding:12px 20px;border-radius:8px;font-weight:700">🔑 Reset Admin Password</a></p>
    <p style="font-size:12px;color:#64748b;word-break:break-all">Direct link: ${resetUrl}</p>
    <p style="font-size:12px;color:#94a3b8;margin-top:16px">Agar aapne yeh request nahi ki hai, toh is email ko ignore karein.</p>
  </div>`;

  if (env.RESET_MAILER_URL) {
    const resp = await fetch(String(env.RESET_MAILER_URL), {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({
        secret: env.RESET_MAILER_SECRET ? String(env.RESET_MAILER_SECRET) : '',
        to: toEmail,
        subject,
        text,
        html,
      }),
    });
    if (!resp.ok) throw new Error(`Mailer webhook HTTP ${resp.status}`);
    const bodyTxt = await resp.text();
    if (bodyTxt && /error|denied|403/i.test(bodyTxt)) throw new Error(`Mailer rejected: ${bodyTxt.slice(0, 120)}`);
    return;
  }

  if (env.RESEND_API_KEY) {
    const resp = await fetch('https://api.resend.com/emails', {
      method: 'POST',
      headers: {
        Authorization: `Bearer ${String(env.RESEND_API_KEY)}`,
        'Content-Type': 'application/json',
      },
      body: JSON.stringify({
        from: env.MAIL_FROM ? String(env.MAIL_FROM) : 'Sargam Digital Cafe <onboarding@resend.dev>',
        to: [toEmail],
        subject,
        html,
        text,
      }),
    });
    if (!resp.ok) {
      const errTxt = await resp.text().catch(() => '');
      throw new Error(`Resend HTTP ${resp.status}: ${errTxt.slice(0, 120)}`);
    }
    return;
  }

  throw new Error('Email mailer configured nahi hai');
}

export async function onRequest(context) {
  const { request, env } = context;
  const url = new URL(request.url);
  const path = url.pathname.toLowerCase();
  const method = request.method.toUpperCase();

  try {
    const adminRec = await getAdminRecord(env);
    const hasKv = Boolean(env.SDC_DATA);

    if (path === '/api/health') {
      return json({ ok: true, mode: 'cloudflare', version: 5, hasStore: hasKv, time: new Date().toISOString() });
    }

    if (path === '/api/auth/status' && method === 'GET') {
      const sess = await verifySession(request, env, adminRec);
      return json({
        ok: true,
        mode: 'cloudflare',
        hasStore: hasKv,
        initialized: Boolean(adminRec),
        authenticated: Boolean(sess),
        userId: sess ? sess.userId : '',
      });
    }

    if (path === '/api/auth/setup' && method === 'POST') {
      return json({
        ok: false,
        error: 'Cloudflare site par Admin ID & Password Cloudflare Pages -> Settings -> Environment variables (ADMIN_USER, ADMIN_PASS) me set hote hain.',
      }, 403);
    }

    if (path === '/api/auth/login' && method === 'POST') {
      if (!adminRec) {
        return json({
          ok: false,
          error: 'Cloudflare Environment Variables (ADMIN_USER / ADMIN_PASS) abhi set nahi kiye gaye hain.',
        }, 403);
      }
      const body = await request.json().catch(() => ({}));
      const userId = String(body.userId || '').trim();
      const password = String(body.password || '');
      const validUser = timingSafeEqual(userId, adminRec.userId);
      const validPass = await checkPassword(adminRec, password);
      if (!validUser || !validPass) {
        return json({ ok: false, error: 'Galat User ID ya Password.' }, 401);
      }
      const cookie = await makeSessionCookie(request, env, adminRec, adminRec.userId);
      return json({ ok: true, authenticated: true, userId: adminRec.userId }, 200, { 'Set-Cookie': cookie });
    }

    if (path === '/api/auth/logout' && method === 'POST') {
      return json({ ok: true, authenticated: false }, 200, { 'Set-Cookie': clearSessionCookie(request) });
    }

    if (path === '/api/auth/request-reset' && method === 'POST') {
      if (!hasKv) {
        return json({ ok: false, error: 'Cloudflare KV (SDC_DATA) connected nahi hai.' }, 503);
      }
      const kvCreds = await env.SDC_DATA.get('admin_creds', 'json');
      const targetEmail = String((kvCreds && kvCreds.email) || env.ADMIN_EMAIL || '').trim();
      const hasMailer = Boolean(env.RESET_MAILER_URL || env.RESEND_API_KEY);
      if (!targetEmail || !hasMailer) {
        return json({
          ok: false,
          error: 'Email reset abhi configured nahi hai (Cloudflare me ADMIN_EMAIL aur RESET_MAILER_URL ya RESEND_API_KEY set karein).',
        }, 503);
      }
      const body = await request.json().catch(() => ({}));
      const inputEmail = String(body.email || '').trim().toLowerCase();
      if (!inputEmail || !inputEmail.includes('@')) {
        return json({ ok: false, error: 'Sahi registered email daalein.' }, 400);
      }
      if (timingSafeEqual(inputEmail, targetEmail.toLowerCase())) {
        const rnd = new Uint8Array(32);
        crypto.getRandomValues(rnd);
        const rawToken = toHex(rnd);
        const tokenHash = await sha256Hex(rawToken);
        await env.SDC_DATA.put(
          'reset_token',
          JSON.stringify({ hash: tokenHash, exp: Date.now() + 15 * 60 * 1000 }),
          { expirationTtl: 900 }
        );
        const resetUrl = `${url.origin}/?reset_token=${encodeURIComponent(rawToken)}`;
        await sendResetEmail(env, targetEmail, resetUrl);
      }
      return json({
        ok: true,
        message: 'Agar yeh email registered Admin Email se match karta hai, toh reset link bhej diya gaya hai (Inbox / Spam check karein).',
      });
    }

    if (path === '/api/auth/reset-password' && method === 'POST') {
      if (!hasKv) {
        return json({ ok: false, error: 'Cloudflare KV (SDC_DATA) connected nahi hai.' }, 503);
      }
      const body = await request.json().catch(() => ({}));
      const rawToken = String(body.token || '').trim();
      const newUserId = String(body.newUserId || '').trim();
      const newPass = String(body.newPassword || '');
      if (rawToken.length < 32) return json({ ok: false, error: 'Invalid reset token.' }, 400);
      if (newUserId.length < 3 || newPass.length < 6) {
        return json({ ok: false, error: 'User ID kam se kam 3 aur Password 6 characters ka rakhein.' }, 400);
      }
      const saved = await env.SDC_DATA.get('reset_token', 'json');
      const tokenHash = await sha256Hex(rawToken);
      if (!saved || !saved.hash || Date.now() > Number(saved.exp || 0) || !timingSafeEqual(tokenHash, saved.hash)) {
        return json({ ok: false, error: 'Reset link galat ya expire ho chuka hai. Dobara request karein.' }, 400);
      }
      await env.SDC_DATA.delete('reset_token');

      const saltArr = new Uint8Array(16);
      crypto.getRandomValues(saltArr);
      const salt = toHex(saltArr);
      const hash = await hashPassword(newPass, salt);
      const existingKv = await env.SDC_DATA.get('admin_creds', 'json');
      const email = String((existingKv && existingKv.email) || env.ADMIN_EMAIL || '').trim();
      const nextRec = { source: 'kv', userId: newUserId, salt, hash, email, updatedAt: new Date().toISOString() };
      await env.SDC_DATA.put('admin_creds', JSON.stringify({ userId: newUserId, salt, hash, email, updatedAt: nextRec.updatedAt }));
      const cookie = await makeSessionCookie(request, env, nextRec, newUserId);
      return json({ ok: true, authenticated: true, userId: newUserId }, 200, { 'Set-Cookie': cookie });
    }

    if (path === '/api/auth/change-password' && method === 'POST') {
      const sess = await verifySession(request, env, adminRec);
      if (!sess) return json({ ok: false, error: 'Admin login required.' }, 401);
      if (!hasKv) {
        return json({ ok: false, error: 'Cloudflare KV (SDC_DATA) connected nahi hai — password Cloudflare Environment Variables se badlein.' }, 503);
      }
      const body = await request.json().catch(() => ({}));
      const curPass = String(body.currentPassword || '');
      const newUserId = String(body.newUserId || adminRec.userId).trim();
      const newPass = String(body.newPassword || '');
      if (!(await checkPassword(adminRec, curPass))) {
        return json({ ok: false, error: 'Purana password galat hai.' }, 401);
      }
      if (newUserId.length < 3 || newPass.length < 6) {
        return json({ ok: false, error: 'User ID kam se kam 3 aur Password 6 characters ka rakhein.' }, 400);
      }
      const saltArr = new Uint8Array(16);
      crypto.getRandomValues(saltArr);
      const salt = toHex(saltArr);
      const hash = await hashPassword(newPass, salt);
      const nextRec = { source: 'kv', userId: newUserId, salt, hash, updatedAt: new Date().toISOString() };
      await env.SDC_DATA.put('admin_creds', JSON.stringify({ userId: newUserId, salt, hash, updatedAt: nextRec.updatedAt }));
      const cookie = await makeSessionCookie(request, env, nextRec, newUserId);
      return json({ ok: true, userId: newUserId }, 200, { 'Set-Cookie': cookie });
    }

async function readModeration(env, origin, hasKv) {
  const base = await readStaticJson(env, origin, '/data/approvals.json', { requireApproval: true, posts: {} });
  const kv = hasKv ? await env.SDC_DATA.get('post_moderation_v1', 'json') : null;
  if (!kv) return { requireApproval: base.requireApproval !== false, posts: base.posts || {} };
  return {
    requireApproval: kv.requireApproval !== undefined ? Boolean(kv.requireApproval) : (base.requireApproval !== false),
    posts: { ...(base.posts || {}), ...(kv.posts || {}) },
  };
}

function defaultTagForCategory(cat) {
  const m = {
    admit_cards: ['admit_card'],
    answer_keys: ['answer_key'],
    results: ['result'],
    admission: ['admission'],
    scholarships: ['scholarship'],
    schemes: ['govt_scheme'],
    offline_forms: ['offline_form'],
    forms: ['jobs'],
    bihar_special: ['bihar_special'],
  };
  return m[cat] || [];
}

function applyModerationToItem(item, modEntry, isCustom = false) {
  const st = (modEntry && modEntry.status) ? modEntry.status : (isCustom ? 'approved' : 'pending');
  if (!modEntry) {
    return {
      ...item,
      modStatus: st,
      tags: Array.isArray(item.tags) && item.tags.length ? item.tags : defaultTagForCategory(item.category),
    };
  }
  const patched = { ...item };
  const copyKeys = [
    'title', 'slug', 'category', 'advtNo', 'officialDomain', 'officialUrl',
    'applyUrl', 'loginUrl', 'paymentUrl', 'notifUrl', 'examCityUrl',
    'answerKeyUrl', 'objectionUrl', 'startDate', 'lastDate', 'fee',
    'eligibility', 'ageLimit', 'summary', 'verificationNote', 'badge',
  ];
  const clearableUrlKeys = new Set([
    'officialUrl', 'applyUrl', 'loginUrl', 'paymentUrl', 'notifUrl',
    'examCityUrl', 'answerKeyUrl', 'objectionUrl',
  ]);
  for (const k of copyKeys) {
    if (modEntry[k] !== undefined && modEntry[k] !== null) {
      const sv = String(modEntry[k]).trim();
      if (sv !== '' || clearableUrlKeys.has(k)) patched[k] = sv;
    }
  }
  const normLinkList = (arr) => (Array.isArray(arr) ? arr : (arr && arr.url ? [arr] : []))
    .filter(l => l && l.url && String(l.url).trim())
    .map(l => ({ label: String(l.label || 'Official Link').trim(), url: String(l.url).trim() }));
  if (Array.isArray(modEntry.extraLinks)) patched.extraLinks = normLinkList(modEntry.extraLinks);
  if (Array.isArray(modEntry.actions)) patched.actions = normLinkList(modEntry.actions);
  if (modEntry.totalPost !== undefined && String(modEntry.totalPost).trim() !== '') patched.seats = modEntry.totalPost;
  if (modEntry.url !== undefined && String(modEntry.url).trim() !== '') patched.url = modEntry.url;
  else if (modEntry.applyUrl !== undefined) {
    const fallbackU = (patched.extraLinks && patched.extraLinks[0] && patched.extraLinks[0].url) || (patched.actions && patched.actions[0] && patched.actions[0].url) || patched.officialUrl || '';
    patched.url = String(modEntry.applyUrl).trim() || fallbackU;
  }
  if (modEntry.isBihar !== undefined) patched.isBihar = Boolean(modEntry.isBihar);
  if (modEntry.pinned !== undefined) patched.pinned = Boolean(modEntry.pinned);
  patched.tags = Array.isArray(modEntry.tags) ? modEntry.tags : (Array.isArray(item.tags) ? item.tags : defaultTagForCategory(patched.category));
  patched.modStatus = st;
  return patched;
}

function overlayModerationDetails(det, modEntry, fallbackUrl = '') {
  if (!modEntry) return det;
  const next = { ...(det || { ok: true, url: fallbackUrl, dates: [], fees: [], ageLimit: [], eligibility: [], vacancyTables: [], documents: [], highlights: [], actions: [] }) };
  if (modEntry.shortInfo) next.shortInfo = modEntry.shortInfo;
  if (modEntry.totalPost) next.totalPost = modEntry.totalPost;
  if (modEntry.advtNo) next.advtNo = modEntry.advtNo;
  if (modEntry.officialUrl !== undefined) next.officialUrl = String(modEntry.officialUrl || '').trim();
  if (modEntry.applyUrl !== undefined) {
    const au = String(modEntry.applyUrl || '').trim();
    next.applyUrl = au;
    if (au) next.url = au;
  }
  if (modEntry.loginUrl !== undefined) next.loginUrl = String(modEntry.loginUrl || '').trim();
  if (modEntry.paymentUrl !== undefined) next.paymentUrl = String(modEntry.paymentUrl || '').trim();
  if (modEntry.notifUrl !== undefined) next.notificationUrl = String(modEntry.notifUrl || '').trim();
  if (modEntry.examCityUrl !== undefined) next.examCityUrl = String(modEntry.examCityUrl || '').trim();
  if (modEntry.answerKeyUrl !== undefined) next.answerKeyUrl = String(modEntry.answerKeyUrl || '').trim();
  if (modEntry.objectionUrl !== undefined) next.objectionUrl = String(modEntry.objectionUrl || '').trim();
  if (Array.isArray(modEntry.extraLinks)) {
    next.extraLinks = modEntry.extraLinks
      .filter(l => l && l.url && String(l.url).trim())
      .map(l => ({ label: String(l.label || 'Official Link').trim(), url: String(l.url).trim() }));
  }
  if (Array.isArray(modEntry.actions)) {
    next.actions = modEntry.actions
      .filter(l => l && l.url && String(l.url).trim())
      .map(l => ({ label: String(l.label || 'Official Link').trim(), url: String(l.url).trim() }));
  }
  if (Array.isArray(modEntry.howToApply) && modEntry.howToApply.length) next.howToApply = modEntry.howToApply;
  if (Array.isArray(modEntry.documentsRequired) && modEntry.documentsRequired.length) next.documentsRequired = modEntry.documentsRequired;
  if (Array.isArray(modEntry.documentsOptional)) next.documentsOptional = modEntry.documentsOptional;
  if (modEntry.startDate || modEntry.lastDate) {
    const customDates = [];
    if (modEntry.startDate) customDates.push(`Start Date: ${modEntry.startDate}`);
    if (modEntry.lastDate) customDates.push(`Last Date: ${modEntry.lastDate}`);
    next.dates = [...customDates, ...(Array.isArray(next.dates) ? next.dates.filter(d => !/Start\s*Date:|Last\s*Date:/i.test(d)) : [])];
  }
  if (modEntry.fee) next.fees = [modEntry.fee];
  if (modEntry.eligibility) next.eligibility = [modEntry.eligibility];
  if (modEntry.ageLimit) next.ageLimit = [modEntry.ageLimit];
  return next;
}

    if (path === '/api/feeds' && method === 'GET') {
      const [feeds, mod] = await Promise.all([
        readStaticJson(env, url.origin, '/data/feeds.json', { items: [], count: 0, expiredHidden: 0 }),
        readModeration(env, url.origin, hasKv),
      ]);
      const sess = await verifySession(request, env, adminRec);
      const allRaw = Array.isArray(feeds.items) ? feeds.items : [];
      const mapped = allRaw.map(it => applyModerationToItem(it, mod.posts[it.id], false));
      const pendingCount = mapped.filter(it => it.modStatus === 'pending').length;
      const correctedCount = mapped.filter(it => it.modStatus === 'corrected').length;
      const visible = (sess && url.searchParams.get('includePending') === '1')
        ? mapped
        : mapped.filter(it => mod.requireApproval ? it.modStatus === 'approved' : it.modStatus !== 'rejected');
      return json({
        ...feeds,
        requireApproval: mod.requireApproval,
        pendingCount,
        correctedCount,
        approvedScrapedCount: mapped.filter(it => it.modStatus === 'approved').length,
        count: visible.length,
        items: visible,
      });
    }

    if (path === '/api/details' && method === 'GET') {
      const itemId = url.searchParams.get('id') || '';
      const targetUrl = url.searchParams.get('url') || '';
      if (!itemId && !targetUrl) return json({ ok: false, error: 'Missing url or id' }, 400);
      const [map, mod] = await Promise.all([
        readStaticJson(env, url.origin, '/data/details_cache.json', {}),
        readModeration(env, url.origin, hasKv),
      ]);
      const base = (itemId && map[itemId]) || (targetUrl && map[targetUrl]) || {
        ok: true,
        url: targetUrl,
        shortInfo: 'Direct official portal link available below.',
        dates: [],
        fees: [],
        ageLimit: [],
        eligibility: [],
        vacancyTables: [],
        documents: [],
        highlights: [],
        actions: targetUrl ? [{ label: 'Open Official Page', url: targetUrl }] : [],
        applyUrl: targetUrl,
      };
      const modEntry = itemId ? mod.posts[itemId] : null;
      return json(overlayModerationDetails(base, modEntry, targetUrl));
    }

    if (path === '/api/config' && method === 'GET') {
      let cfg = null;
      if (hasKv) cfg = await env.SDC_DATA.get('config', 'json');
      if (!cfg) cfg = await readStaticJson(env, url.origin, '/data/config.json', { cafeName: 'Sargam Digital Cafe', tagline: '', phone: '', address: '', tickerNote: '', logoFile: 'logo.jpg', hiddenSections: ['resume_tools', 'bg_remover', 'doc_scanner'] });
      if (!Array.isArray(cfg.hiddenSections)) {
        cfg = { ...cfg, hiddenSections: ['resume_tools', 'bg_remover', 'doc_scanner'] };
      }
      const logoMeta = hasKv ? await env.SDC_DATA.get('logo_meta', 'json') : null;
      if (logoMeta && logoMeta.v) cfg = { ...cfg, logoUrl: `./api/logo?v=${logoMeta.v}` };
      return json(cfg);
    }

    if (path === '/api/logo' && method === 'GET') {
      if (hasKv) {
        const meta = await env.SDC_DATA.get('logo_meta', 'json');
        const bytes = await env.SDC_DATA.get('logo_bytes', 'arrayBuffer');
        if (meta && bytes) {
          return new Response(bytes, {
            status: 200,
            headers: {
              'Content-Type': meta.contentType || 'image/jpeg',
              'Cache-Control': 'no-store',
            },
          });
        }
      }
      return env.ASSETS.fetch(new URL('/logo/logo.jpg', url.origin));
    }

    if (path === '/api/custom' && method === 'GET') {
      const sess = await verifySession(request, env, adminRec);
      const rawStatic = await readStaticJson(env, url.origin, '/data/custom_items.json', []);
      const staticItems = Array.isArray(rawStatic) ? rawStatic : (rawStatic.items || []);
      let items = staticItems;
      if (hasKv) {
        const kvItems = await env.SDC_DATA.get('custom_items', 'json');
        const deletedIds = new Set((await env.SDC_DATA.get('deleted_custom_ids', 'json')) || []);
        if (Array.isArray(kvItems)) {
          const kvMap = new Map(kvItems.map(x => [x.id, x]));
          const staticIds = new Set(staticItems.map(x => x.id));
          const extraKv = kvItems.filter(k => k && k.id && !staticIds.has(k.id) && !deletedIds.has(k.id));
          const mergedStatic = staticItems
            .filter(s => s && s.id && !deletedIds.has(s.id))
            .map(s => {
              const ko = kvMap.get(s.id);
              return ko ? { ...s, pinned: ko.pinned !== undefined ? ko.pinned : s.pinned, adminOnly: ko.adminOnly !== undefined ? ko.adminOnly : s.adminOnly } : s;
            });
          items = [...extraKv, ...mergedStatic];
        }
      }
      const mod = await readModeration(env, url.origin, hasKv);
      items = items.map(it => applyModerationToItem(it, mod.posts[it.id], true));
      if (!sess) {
        const cfg = (hasKv ? await env.SDC_DATA.get('config', 'json') : null) || await readStaticJson(env, url.origin, '/data/config.json', {});
        const hsList = Array.isArray(cfg.hiddenSections) ? cfg.hiddenSections : ['resume_tools', 'bg_remover', 'doc_scanner'];
        const hs = new Set(hsList);
        const aiLocked = hs.has('resume_tools') || hs.has('doc_scanner');
        items = items.filter(it => !it.adminOnly && it.modStatus === 'approved' && !hs.has(it.category) && !(hs.has('doc_scanner') && it.url === './doc-scanner.html') && !(aiLocked && /(?:#ai-photo-maker|resume\.html|biodata\.html|photo-sheet\.html|doc-scanner\.html)/i.test(String(it.url || ''))));
      }
      return json({ items });
    }

    if (path === '/api/analytics/ping' && method === 'POST') {
      const body = await request.json().catch(() => ({}));
      const vid = String(body.vid || `anon-${crypto.randomUUID().slice(0, 8)}`).slice(0, 40);
      const dev = body.dev === 'mobile' ? 'mobile' : 'desktop';
      if (!hasKv) return json({ ok: true, mode: 'no-kv' });
      const istMs = Date.now() + 5.5 * 3600 * 1000;
      const ist = new Date(istMs);
      const dayK = ist.toISOString().slice(0, 10);
      const monK = dayK.slice(0, 7);
      const yrK = dayK.slice(0, 4);
      const cutD = new Date(istMs - 3 * 86400000).toISOString().slice(0, 10);
      const nowMs = Date.now();
      const st = (await env.SDC_DATA.get('analytics_v1', 'json')) || { daily: {}, monthly: {}, yearly: {}, devices: { mobile: 0, desktop: 0 }, dayVids: {}, live: {} };
      const nextLive = {};
      for (const [k, v] of Object.entries(st.live || {})) {
        if (v && (nowMs - Number(v.ts || 0)) <= 120000 && k !== vid) nextLive[k] = v;
      }
      nextLive[vid] = { ts: nowMs, dev };
      st.live = nextLive;
      st.dayVids = st.dayVids || {};
      const dv = Array.isArray(st.dayVids[dayK]) ? st.dayVids[dayK] : [];
      if (!dv.includes(vid)) {
        st.dayVids[dayK] = [...dv.slice(-4999), vid];
        st.daily[dayK] = Number(st.daily[dayK] || 0) + 1;
        st.monthly[monK] = Number(st.monthly[monK] || 0) + 1;
        st.yearly[yrK] = Number(st.yearly[yrK] || 0) + 1;
        st.devices[dev] = Number((st.devices || {})[dev] || 0) + 1;
      }
      const nextDv = {};
      for (const [dk, arr] of Object.entries(st.dayVids)) {
        if (dk >= cutD) nextDv[dk] = arr;
      }
      st.dayVids = nextDv;
      await env.SDC_DATA.put('analytics_v1', JSON.stringify(st));
      return json({ ok: true });
    }

    if (path === '/api/analytics' && method === 'GET') {
      const sess = await verifySession(request, env, adminRec);
      if (!sess) return json({ ok: false, error: 'Admin login required.' }, 401);
      const st = (hasKv ? await env.SDC_DATA.get('analytics_v1', 'json') : null) || { daily: {}, monthly: {}, yearly: {}, devices: { mobile: 0, desktop: 0 }, live: {} };
      const nowMs = Date.now();
      const istMs = nowMs + 5.5 * 3600 * 1000;
      const ist = new Date(istMs);
      const dayK = ist.toISOString().slice(0, 10);
      const monK = dayK.slice(0, 7);
      const yrK = dayK.slice(0, 4);
      let liveCount = 0;
      for (const v of Object.values(st.live || {})) {
        if (v && (nowMs - Number(v.ts || 0)) <= 120000) liveCount++;
      }
      const months = ['Jan','Feb','Mar','Apr','May','Jun','Jul','Aug','Sep','Oct','Nov','Dec'];
      const last30Days = [];
      let sum30 = 0, activeDays = 0;
      for (let d = 29; d >= 0; d--) {
        const dt = new Date(istMs - d * 86400000);
        const k = dt.toISOString().slice(0, 10);
        const val = Number((st.daily || {})[k] || 0);
        last30Days.push({ key: k, label: `${String(dt.getUTCDate()).padStart(2, '0')} ${months[dt.getUTCMonth()]}`, count: val });
        sum30 += val;
        if (val > 0) activeDays++;
      }
      const last12Months = [];
      for (let m = 11; m >= 0; m--) {
        const dtm = new Date(Date.UTC(ist.getUTCFullYear(), ist.getUTCMonth() - m, 1));
        const k = `${dtm.getUTCFullYear()}-${String(dtm.getUTCMonth() + 1).padStart(2, '0')}`;
        const val = Number((st.monthly || {})[k] || 0);
        last12Months.push({ key: k, label: `${months[dtm.getUTCMonth()]} ${String(dtm.getUTCFullYear()).slice(2)}`, count: val });
      }
      const yearlySeries = Object.keys(st.yearly || {}).sort().map(k => ({ key: k, label: k, count: Number(st.yearly[k] || 0) }));
      return json({
        ok: true,
        liveVisitors: liveCount,
        todayVisitors: Number((st.daily || {})[dayK] || 0),
        dailyAvg: activeDays > 0 ? Math.round((sum30 / activeDays) * 10) / 10 : 0,
        monthlyVisitors: Number((st.monthly || {})[monK] || 0),
        yearlyVisitors: Number((st.yearly || {})[yrK] || 0),
        activeDays,
        devices: st.devices || { mobile: 0, desktop: 0 },
        last30Days,
        last12Months,
        yearlySeries,
      });
    }

    // All write routes below require authenticated Admin session
    if (path === '/api/config' && method === 'POST') {
      const sess = await verifySession(request, env, adminRec);
      if (!sess) return json({ ok: false, error: 'Admin login required.' }, 401);
      if (!hasKv) return json({ ok: false, error: 'Cloudflare KV (SDC_DATA) bind nahi hai — Cloudflare Pages Settings me KV add karein.' }, 503);

      const body = await request.json().catch(() => ({}));
      const base = (await env.SDC_DATA.get('config', 'json')) || await readStaticJson(env, url.origin, '/data/config.json', {});
      const cfg = {
        ...base,
        cafeName: body.cafeName !== undefined ? String(body.cafeName).trim() : (base.cafeName || 'Sargam Digital Cafe'),
        tagline: body.tagline !== undefined ? String(body.tagline).trim() : (base.tagline || ''),
        phone: body.phone !== undefined ? String(body.phone).trim() : (base.phone || ''),
        address: body.address !== undefined ? String(body.address).trim() : (base.address || ''),
        tickerNote: body.tickerNote !== undefined ? String(body.tickerNote).trim() : (base.tickerNote || ''),
        hiddenSections: Array.isArray(body.hiddenSections)
          ? body.hiddenSections.map(s => String(s).trim()).filter(Boolean)
          : (Array.isArray(base.hiddenSections) ? base.hiddenSections : []),
      };
      await env.SDC_DATA.put('config', JSON.stringify(cfg));
      const logoMeta = await env.SDC_DATA.get('logo_meta', 'json');
      if (logoMeta && logoMeta.v) cfg.logoUrl = `./api/logo?v=${logoMeta.v}`;
      return json({ ok: true, config: cfg });
    }

    if (path === '/api/logo' && method === 'POST') {
      const sess = await verifySession(request, env, adminRec);
      if (!sess) return json({ ok: false, error: 'Admin login required.' }, 401);
      if (!hasKv) return json({ ok: false, error: 'Cloudflare KV (SDC_DATA) bind nahi hai — Cloudflare Pages Settings me KV add karein.' }, 503);

      const body = await request.json().catch(() => ({}));
      const m = String(body.dataUrl || '').match(/^data:image\/(png|jpeg|jpg|webp|svg\+xml);base64,(.+)$/);
      if (!m) return json({ ok: false, error: 'Invalid image format. Use PNG, JPG, WEBP, or SVG.' }, 400);

      const mime = `image/${m[1] === 'jpg' ? 'jpeg' : m[1]}`;
      const bin = atob(m[2]);
      if (bin.length > 4 * 1024 * 1024) return json({ ok: false, error: 'Logo size 4 MB se kam rakhein.' }, 400);
      const bytes = new Uint8Array(bin.length);
      for (let i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);

      const v = Date.now();
      await env.SDC_DATA.put('logo_bytes', bytes.buffer);
      await env.SDC_DATA.put('logo_meta', JSON.stringify({ contentType: mime, v }));
      return json({ ok: true, logoUrl: `./api/logo?v=${v}` });
    }

    if (path === '/api/custom' && method === 'POST') {
      const sess = await verifySession(request, env, adminRec);
      if (!sess) return json({ ok: false, error: 'Admin login required.' }, 401);
      if (!hasKv) return json({ ok: false, error: 'Cloudflare KV (SDC_DATA) bind nahi hai — Cloudflare Pages Settings me KV add karein.' }, 503);

      const body = await request.json().catch(() => ({}));
      const rawStaticP = await readStaticJson(env, url.origin, '/data/custom_items.json', []);
      const staticListP = Array.isArray(rawStaticP) ? rawStaticP : (rawStaticP.items || []);
      const deletedIdsP = new Set((await env.SDC_DATA.get('deleted_custom_ids', 'json')) || []);
      let kvP = await env.SDC_DATA.get('custom_items', 'json');
      let items = staticListP;
      if (Array.isArray(kvP)) {
        const kvMapP = new Map(kvP.map(x => [x.id, x]));
        const staticIdsP = new Set(staticListP.map(x => x.id));
        const extraKvP = kvP.filter(k => k && k.id && !staticIdsP.has(k.id) && !deletedIdsP.has(k.id));
        const mergedStaticP = staticListP.filter(s => s && s.id && !deletedIdsP.has(s.id)).map(s => {
          const ko = kvMapP.get(s.id);
          return ko ? { ...s, pinned: ko.pinned !== undefined ? ko.pinned : s.pinned, adminOnly: ko.adminOnly !== undefined ? ko.adminOnly : s.adminOnly } : s;
        });
        items = [...extraKvP, ...mergedStaticP];
      }

      if (body.action === 'togglePin' && body.id) {
        items = items.map(it => (it.id === body.id ? { ...it, pinned: !it.pinned } : it));
        await env.SDC_DATA.put('custom_items', JSON.stringify(items));
        return json({ ok: true, items });
      }
      if (body.action === 'toggleAdminOnly' && body.id) {
        items = items.map(it => (it.id === body.id ? { ...it, adminOnly: !it.adminOnly } : it));
        await env.SDC_DATA.put('custom_items', JSON.stringify(items));
        return json({ ok: true, items });
      }

      const title = String(body.title || '').trim();
      let itemUrl = String(body.url || '').trim();
      if (!title || !itemUrl) return json({ ok: false, error: 'Title and URL are required.' }, 400);
      if (!/^(https?:\/\/|\.\/)/i.test(itemUrl)) itemUrl = `https://${itemUrl}`;

      const newItem = {
        id: `cust-${crypto.randomUUID().slice(0, 8)}`,
        slug: makePostSlug(title, ''),
        title,
        category: body.category ? String(body.category) : 'forms',
        url: itemUrl,
        badge: body.badge ? String(body.badge).trim() : 'Cafe Link',
        lastDate: '',
        daysLeft: null,
        closingSoon: false,
        summary: body.summary ? String(body.summary).trim() : '',
        fee: body.fee ? String(body.fee).trim() : '',
        eligibility: body.eligibility ? String(body.eligibility).trim() : '',
        seats: body.seats ? String(body.seats).trim() : '',
        docs: body.docs ? String(body.docs).trim() : '',
        pinned: Boolean(body.pinned),
        adminOnly: Boolean(body.adminOnly),
        sortTs: Date.now(),
        source: 'Sargam Cafe',
      };
      items = [newItem, ...items];
      await env.SDC_DATA.put('custom_items', JSON.stringify(items));
      return json({ ok: true, item: newItem, items });
    }

    if (path === '/api/custom' && method === 'DELETE') {
      const sess = await verifySession(request, env, adminRec);
      if (!sess) return json({ ok: false, error: 'Admin login required.' }, 401);
      if (!hasKv) return json({ ok: false, error: 'Cloudflare KV (SDC_DATA) bind nahi hai — Cloudflare Pages Settings me KV add karein.' }, 503);

      const delId = url.searchParams.get('id') || '';
      const deletedIdsD = new Set((await env.SDC_DATA.get('deleted_custom_ids', 'json')) || []);
      if (delId) {
        deletedIdsD.add(delId);
        await env.SDC_DATA.put('deleted_custom_ids', JSON.stringify([...deletedIdsD]));
      }
      const rawStaticD = await readStaticJson(env, url.origin, '/data/custom_items.json', []);
      const staticListD = Array.isArray(rawStaticD) ? rawStaticD : (rawStaticD.items || []);
      let kvD = await env.SDC_DATA.get('custom_items', 'json');
      let items = staticListD.filter(s => s && s.id && !deletedIdsD.has(s.id));
      if (Array.isArray(kvD)) {
        const kvMapD = new Map(kvD.map(x => [x.id, x]));
        const staticIdsD = new Set(staticListD.map(x => x.id));
        const extraKvD = kvD.filter(k => k && k.id && !staticIdsD.has(k.id) && !deletedIdsD.has(k.id));
        const mergedStaticD = items.map(s => {
          const ko = kvMapD.get(s.id);
          return ko ? { ...s, pinned: ko.pinned !== undefined ? ko.pinned : s.pinned, adminOnly: ko.adminOnly !== undefined ? ko.adminOnly : s.adminOnly } : s;
        });
        items = [...extraKvD, ...mergedStaticD];
      }
      items = items.filter(it => it.id !== delId);
      await env.SDC_DATA.put('custom_items', JSON.stringify(items));
      return json({ ok: true, items });
    }

    if (path === '/api/moderation' && method === 'GET') {
      const sess = await verifySession(request, env, adminRec);
      if (!sess) return json({ ok: false, error: 'Admin login required.' }, 401);
      const [feeds, detMap, rawStaticC, mod] = await Promise.all([
        readStaticJson(env, url.origin, '/data/feeds.json', { items: [] }),
        readStaticJson(env, url.origin, '/data/details_cache.json', {}),
        readStaticJson(env, url.origin, '/data/custom_items.json', []),
        readModeration(env, url.origin, hasKv),
      ]);
      const staticC = Array.isArray(rawStaticC) ? rawStaticC : (rawStaticC.items || []);
      let custList = staticC;
      if (hasKv) {
        const kvC = await env.SDC_DATA.get('custom_items', 'json');
        const delC = new Set((await env.SDC_DATA.get('deleted_custom_ids', 'json')) || []);
        if (Array.isArray(kvC)) {
          const kvM = new Map(kvC.map(x => [x.id, x]));
          const stIds = new Set(staticC.map(x => x.id));
          custList = [...kvC.filter(k => k && k.id && !stIds.has(k.id) && !delC.has(k.id)), ...staticC.filter(s => s && s.id && !delC.has(s.id)).map(s => kvM.get(s.id) ? { ...s, ...kvM.get(s.id) } : s)];
        }
      }
      const scrapedMerged = (feeds.items || []).map(it => {
        const merged = applyModerationToItem(it, mod.posts[it.id], false);
        merged._isScraped = true;
        return merged;
      });
      const customMerged = custList.filter(x => x && !x.adminOnly).map(it => {
        const merged = applyModerationToItem(it, mod.posts[it.id], true);
        merged._isCustom = true;
        return merged;
      });
      const all = [...scrapedMerged, ...customMerged];
      const counts = {
        pending: all.filter(x => x.modStatus === 'pending').length,
        corrected: all.filter(x => x.modStatus === 'corrected').length,
        approved: all.filter(x => x.modStatus === 'approved').length,
        rejected: all.filter(x => x.modStatus === 'rejected').length,
        total: all.length,
      };
      return json({ ok: true, requireApproval: mod.requireApproval, counts, items: all, detailsMap: detMap, overrides: mod.posts });
    }

    if (path === '/api/moderation' && method === 'POST') {
      const sess = await verifySession(request, env, adminRec);
      if (!sess) return json({ ok: false, error: 'Admin login required.' }, 401);
      if (!hasKv) return json({ ok: false, error: 'Cloudflare KV (SDC_DATA) bind nahi hai.' }, 503);
      const body = await request.json().catch(() => ({}));
      const mod = await readModeration(env, url.origin, hasKv);

      if (body.action === 'setPolicy') {
        mod.requireApproval = Boolean(body.requireApproval);
        await env.SDC_DATA.put('post_moderation_v1', JSON.stringify(mod));
        return json({ ok: true, requireApproval: mod.requireApproval });
      }
      if (body.action === 'bulkStatus' && Array.isArray(body.ids)) {
        const status = ['approved', 'pending', 'corrected', 'rejected'].includes(body.status) ? body.status : 'approved';
        const nowIso = new Date().toISOString();
        for (const id of body.ids) {
          if (!id) continue;
          const prev = mod.posts[id] || {};
          mod.posts[id] = {
            ...prev,
            status,
            tags: Array.isArray(body.tags) && body.tags.length ? body.tags : (prev.tags || []),
            updatedAt: nowIso,
            ...(status === 'approved' ? { approvedAt: nowIso } : {}),
            ...(status === 'corrected' ? { correctedAt: nowIso } : {}),
          };
        }
        await env.SDC_DATA.put('post_moderation_v1', JSON.stringify(mod));
        return json({ ok: true, updated: body.ids.length });
      }
      if (body.action === 'savePost' && body.id && body.data) {
        const id = String(body.id);
        const d = body.data;
        const status = ['approved', 'pending', 'corrected', 'rejected'].includes(d.status) ? d.status : 'approved';
        const nowIso = new Date().toISOString();
        mod.posts[id] = {
          ...(mod.posts[id] || {}),
          ...d,
          status,
          tags: Array.isArray(d.tags) ? d.tags : [],
          slug: d.slug ? makePostSlug(d.slug, id) : (d.title ? makePostSlug(d.title, id) : ''),
          updatedAt: nowIso,
          ...(status === 'approved' ? { approvedAt: nowIso } : {}),
          ...(status === 'corrected' ? { correctedAt: nowIso } : {}),
        };
        await env.SDC_DATA.put('post_moderation_v1', JSON.stringify(mod));
        return json({ ok: true, id, entry: mod.posts[id] });
      }
      return json({ ok: false, error: 'Invalid moderation action.' }, 400);
    }

    return json({ ok: false, error: 'Not found' }, 404);
  } catch (err) {
    return json({ ok: false, error: err && err.message ? err.message : 'Server error' }, 500);
  }
}
