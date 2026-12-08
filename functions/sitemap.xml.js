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

function xmlEsc(str) {
  return String(str || '').replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/"/g, '&quot;');
}

async function readStaticJson(env, origin, path, fallback) {
  try {
    const res = await env.ASSETS.fetch(new URL(path, origin));
    if (res && res.ok) return await res.json();
  } catch {}
  return fallback;
}

export async function onRequestGet({ request, env }) {
  const url = new URL(request.url);
  const origin = url.origin;
  const feeds = await readStaticJson(env, origin, '/data/feeds.json', { items: [] });
  const rawStaticCustom = await readStaticJson(env, origin, '/data/custom_items.json', []);
  const staticList = Array.isArray(rawStaticCustom) ? rawStaticCustom : (rawStaticCustom.items || []);

  let customItems = staticList;
  const staticMod = await readStaticJson(env, origin, '/data/approvals.json', { requireApproval: true, posts: {} });
  let modState = { requireApproval: staticMod.requireApproval !== false, posts: staticMod.posts || {} };
  if (env.SDC_DATA) {
    try {
      const kvMod = await env.SDC_DATA.get('post_moderation_v1', 'json');
      if (kvMod) {
        modState = {
          requireApproval: kvMod.requireApproval !== undefined ? Boolean(kvMod.requireApproval) : modState.requireApproval,
          posts: { ...modState.posts, ...(kvMod.posts || {}) },
        };
      }
      const deletedIds = new Set((await env.SDC_DATA.get('deleted_custom_ids', 'json')) || []);
      const kvItems = await env.SDC_DATA.get('custom_items', 'json');
      if (Array.isArray(kvItems)) {
        const kvMap = new Map(kvItems.map(x => [x.id, x]));
        const staticIds = new Set(staticList.map(x => x.id));
        const extraKv = kvItems.filter(k => k && k.id && !staticIds.has(k.id) && !deletedIds.has(k.id));
        const mergedStatic = staticList.filter(s => s && s.id && !deletedIds.has(s.id)).map(s => {
          const ko = kvMap.get(s.id);
          return ko ? { ...s, pinned: ko.pinned !== undefined ? ko.pinned : s.pinned, adminOnly: ko.adminOnly !== undefined ? ko.adminOnly : s.adminOnly } : s;
        });
        customItems = [...extraKv, ...mergedStatic];
      } else {
        customItems = staticList.filter(s => s && s.id && !deletedIds.has(s.id));
      }
    } catch {}
  }

  const today = new Date().toISOString().slice(0, 10);
  const nodes = [
    `  <url><loc>${origin}/</loc><lastmod>${today}</lastmod><changefreq>hourly</changefreq><priority>1.0</priority></url>`,
    `  <url><loc>${origin}/about-us</loc><lastmod>${today}</lastmod><changefreq>monthly</changefreq><priority>0.5</priority></url>`,
    `  <url><loc>${origin}/contact-us</loc><lastmod>${today}</lastmod><changefreq>monthly</changefreq><priority>0.5</priority></url>`,
    `  <url><loc>${origin}/privacy-policy</loc><lastmod>${today}</lastmod><changefreq>monthly</changefreq><priority>0.5</priority></url>`,
    `  <url><loc>${origin}/disclaimer</loc><lastmod>${today}</lastmod><changefreq>monthly</changefreq><priority>0.5</priority></url>`,
  ];

  const seenSlugs = new Set();
  const visibleItems = [
    ...customItems.filter(x => x && !x.adminOnly).filter(x => {
      const me = modState.posts[x.id];
      const st = (me && me.status) ? me.status : 'approved';
      return modState.requireApproval ? st === 'approved' : st !== 'rejected';
    }),
    ...(feeds.items || []).filter(x => {
      const me = modState.posts[x.id];
      const st = (me && me.status) ? me.status : 'pending';
      return modState.requireApproval ? st === 'approved' : st !== 'rejected';
    }),
  ];
  for (const item of visibleItems) {
    if (!item || !item.title) continue;
    const me = modState.posts[item.id];
    const effTitle = (me && me.title) || item.title;
    let slug = (me && me.slug) || item.slug || makePostSlug(effTitle, item.id);
    if (seenSlugs.has(slug)) slug = `${slug}-${String(item.id || '').slice(-4) || nodes.length}`;
    seenSlugs.add(slug);
    const lm = item.sortTs ? new Date(Number(item.sortTs)).toISOString().slice(0, 10) : today;
    nodes.push(`  <url><loc>${xmlEsc(`${origin}/post/${slug}`)}</loc><lastmod>${lm}</lastmod><changefreq>daily</changefreq><priority>0.8</priority></url>`);
  }

  const xml = `<?xml version="1.0" encoding="UTF-8"?>\n<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">\n${nodes.join('\n')}\n</urlset>\n`;
  return new Response(xml, {
    status: 200,
    headers: {
      'Content-Type': 'application/xml; charset=utf-8',
      'Cache-Control': 'public, max-age=300',
    },
  });
}
