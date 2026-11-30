// Agent API for Claude / automation. Authenticated by an agent key (see migration 015), not a user JWT.
// ro keys: read places, exhibitions, events, drafts and reports.
// rw keys: also update places and create / edit DRAFT posts.
// There is deliberately no operation to publish, send newsletters or delete anything.
import { createClient } from 'npm:@supabase/supabase-js@2.118.0';

type Json = Record<string, unknown>;
const url = Deno.env.get('SUPABASE_URL')!;
const serviceKey = (Object.values(JSON.parse(Deno.env.get('SUPABASE_SECRET_KEYS') || '{}'))[0] as string) || Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!;
const db = createClient(url, serviceKey, { auth: { persistSession: false } });

const reply = (body: unknown, status = 200) => new Response(JSON.stringify(body, null, 1), { status, headers: { 'Content-Type': 'application/json; charset=utf-8' } });
const fail = (status: number, error: string, detail?: unknown) => reply({ error, ...(detail ? { detail } : {}) }, status);

// ---------- dates (Budapest) ----------
const today = () => new Intl.DateTimeFormat('en-CA', { timeZone: 'Europe/Budapest' }).format(new Date());
const isIso = (v: unknown) => typeof v === 'string' && /^\d{4}-\d{2}-\d{2}$/.test(v);
const days = (iso: string) => isIso(iso) ? Math.round((Date.parse(iso + 'T00:00:00Z') - Date.parse(today() + 'T00:00:00Z')) / 864e5) : null;
const MONTHS: Record<string, number> = {};
['january','february','march','april','may','june','july','august','september','october','november','december'].forEach((n, i) => { MONTHS[n] = i + 1; MONTHS[n.slice(0, 3)] = i + 1; });
MONTHS.sept = 9;
['január','február','március','április','május','június','július','augusztus','szeptember','október','november','december'].forEach((n, i) => MONTHS[n] = i + 1);
// Same rules as Studio (platform.js ptParseRange) for free-text programme dates.
function parseRange(text: string): { start: string; end: string } {
  const raw = String(text || '');
  const iso = (x: { y?: number; m?: number; d?: number }) => x.y && x.m && x.d ? `${x.y}-${String(x.m).padStart(2, '0')}-${String(x.d).padStart(2, '0')}` : '';
  const num = raw.match(/(\d{4})\.\s*(\d{1,2})\.\s*(\d{1,2})\.?\s*[–—-]\s*(?:(\d{4})\.\s*)?(\d{1,2})\.\s*(\d{1,2})/);
  if (num) return { start: iso({ y: +num[1], m: +num[2], d: +num[3] }), end: iso({ y: +(num[4] || num[1]), m: +num[5], d: +num[6] }) };
  const anyYear = (raw.match(/\b(20\d{2})\b/g) || []).pop();
  const first = raw.split(/;|\.\s+(?=[A-ZÁÉÍÓÖŐÚÜŰ][a-záéíóöőúüű])/)[0].toLowerCase().replace(/,/g, ' ').replace(/(\p{L})-(\p{L})/gu, '$1 $2');
  const sides = first.split(/\s*[–—-]\s*/);
  if (sides.length < 2) return { start: '', end: '' };
  const read = (s: string) => { const r: { y?: number; m?: number; d?: number } = {};
    for (const w of s.replace(/\./g, ' ').split(/\s+/).filter(Boolean)) {
      if (/^\d{4}$/.test(w)) r.y ??= +w; else if (/^\d{1,2}$/.test(w)) r.d ??= +w;
      else { const k = Object.keys(MONTHS).find(n => w === n || (w.length >= 3 && n.startsWith(w))); if (k) r.m ??= MONTHS[k]; }
    } return r; };
  const a = read(sides[0]), b = read(sides.slice(1).join(' '));
  if (!b.m) b.m = a.m; if (!a.m) a.m = b.m; if (!b.y) b.y = a.y || (anyYear ? +anyYear : undefined);
  if (!a.y) a.y = b.y && (a.m! > b.m! ? b.y - 1 : b.y);
  return { start: iso(a), end: iso(b) };
}
function state(e: { start?: string; end?: string } | null) {
  if (!e) return 'missing';
  const s = days(e.start || ''), d = days(e.end || '');
  if (d !== null && d < 0) return 'ended';
  if (s !== null && s > 0) return 'upcoming';
  if (d !== null && d <= 2) return 'last_chance';
  if (d !== null && d <= 7) return 'ending_soon';
  return 'running';
}

// ---------- data ----------
const LANGS = ['hu', 'en', 'ru'];
const section = (p: Json) => { const s = (p.design as Json)?.section; return ['exhibitions', 'events', 'notes', 'newsletter'].includes(s as string) ? s as string : 'journal'; };
const POST_COLS = 'id,title,summary,body,language,status,translations,design,source,links,images,created_at,published_at,deleted_at';
function postItem(x: Json) {
  const ex = ((x.design as Json)?.exhibition || {}) as Json;
  const translations = Object.keys((x.translations || {}) as Json);
  return { kind: 'post', post_id: x.id, section: section(x), title: x.title, start: (ex.startDate as string) || '', end: (ex.endDate as string) || '',
    status: x.status, language: x.language, translations, missing_languages: LANGS.filter(l => l !== x.language && !translations.includes(l)), source: x.source || '' };
}
async function loadAll() {
  const [{ data: places, error: pe }, { data: posts, error: se }] = await Promise.all([
    db.from('places').select('*').eq('active', true).order('name'),
    db.from('posts').select(POST_COLS).is('deleted_at', null).limit(5000),
  ]);
  if (pe || se) throw new Error('Database unavailable');
  return { places: places as Json[], posts: posts as Json[] };
}
function placeView(p: Json, posts: Json[]) {
  const name = String(p.name).toLowerCase();
  const mine = (sec: string) => posts.filter(x => section(x) === sec && (((x.design as Json)?.placeId === p.id) || (!(x.design as Json)?.placeId && String(((x.design as Json)?.exhibition as Json)?.venue || '').toLowerCase().includes(name)))).map(postItem);
  const exPosts = mine('exhibitions');
  const taken = new Set(exPosts.map(e => String(e.title).trim().toLowerCase()));
  const program = (p.program || {}) as Json;
  const programmes = [program, ...((program.other_programs as Json[]) || [])].filter(v => v?.title && !taken.has(String(v.title).trim().toLowerCase()))
    .map(v => ({ kind: 'programme', status: 'not_published', title: v.title, ...(v.start || v.end ? { start: String(v.start || ''), end: String(v.end || '') } : parseRange(String(v.dates || ''))), dates: v.dates || '', artist: v.artist || '', curator: v.curator || '', description: v.description || '', url: v.url || '' }));
  const exhibitions = [...exPosts, ...programmes].map(e => ({ ...e, state: state(e) }));
  const by = (k: 'start' | 'end', dir = 1) => (a: Json, b: Json) => String(a[k] || '9999').localeCompare(String(b[k] || '9999')) * dir;
  const current = (exhibitions.filter(e => ['running', 'last_chance', 'ending_soon'].includes(e.state)).sort(by('end'))[0])
    || (exhibitions.filter(e => e.state === 'upcoming').sort(by('start'))[0]) || (exhibitions.filter(e => e.end).sort(by('end', -1))[0]) || exhibitions[0] || null;
  const events = mine('events').map(e => ({ ...e, state: state(e) }));
  return { id: p.id, name: p.name, city: p.city, type: p.type, ticket: p.ticket, website: p.website, social_url: p.social_url, map_url: p.map_url,
    state: state(current), current, exhibitions, events };
}

// ---------- validation ----------
const httpUrl = (v: unknown) => typeof v === 'string' && /^https?:\/\/[^\s@]+\.[^\s@]+$/i.test(v);
const str = (v: unknown, max: number) => typeof v === 'string' && v.length <= max;
const PLACE_FIELDS = ['name', 'type', 'city', 'website', 'social_url', 'map_url', 'ticket'] as const;
function cleanPlacePatch(body: Json): Json | string {
  const out: Json = {};
  for (const k of PLACE_FIELDS) if (k in body) {
    const v = typeof body[k] === 'string' ? (body[k] as string).trim() : body[k];
    if (typeof v !== 'string') return `${k} must be text`;
    if (k === 'name' && (v.length < 1 || v.length > 160)) return 'name must be 1–160 characters';
    if (['website', 'social_url', 'map_url'].includes(k) && v && !httpUrl(v)) return `${k} must be a full http(s) link without @`;
    if (!str(v, 1000)) return `${k} is too long`;
    out[k] = v;
  }
  if ('program' in body) {
    const pr = body.program as Json;
    if (!pr || typeof pr !== 'object' || Array.isArray(pr)) return 'program must be an object';
    const keep = ['title', 'description', 'artist', 'curator', 'dates', 'url', 'notes', 'event_title', 'event_description', 'event_type', 'event_url'];
    const clean: Json = {};
    for (const k of keep) { if (k in pr) { if (!str(pr[k], 20000)) return `program.${k} must be text`; clean[k] = String(pr[k]).trim(); } }
    for (const k of ['start', 'end']) if (k in pr) { if (pr[k] && !isIso(pr[k])) return `program.${k} must be YYYY-MM-DD`; clean[k] = pr[k] || ''; }
    if (clean.start && clean.end && String(clean.end) < String(clean.start)) return 'program.end is before program.start';
    if (pr.url && !httpUrl(pr.url)) return 'program.url must be a full http(s) link';
    if ('other_programs' in pr) clean.other_programs = pr.other_programs;
    out.program = clean;
  }
  return Object.keys(out).length ? out : 'Nothing to update';
}
function cleanDraft(body: Json, partial: boolean): Json | string {
  const out: Json = {};
  const need = (k: string) => !partial || k in body;
  if (need('title')) { if (!str(body.title, 180) || !(body.title as string).trim()) return 'title: 1–180 characters'; out.title = (body.title as string).trim(); }
  if (need('summary')) { if (!str(body.summary, 500) || !(body.summary as string).trim()) return 'summary: 1–500 characters'; out.summary = (body.summary as string).trim(); }
  if (need('body')) { if (!str(body.body, 20000) || !(body.body as string).trim()) return 'body: 1–20000 characters'; out.body = (body.body as string).trim(); }
  if (need('language')) { if (!LANGS.includes(body.language as string)) return 'language: hu, en or ru'; out.language = body.language; }
  if ('source' in body) { if (body.source && !httpUrl(body.source)) return 'source must be a full http(s) link'; out.source = body.source || ''; }
  if ('links' in body) { const l = body.links as Json[]; if (!Array.isArray(l) || l.some(x => !x || !httpUrl(x.url) || !str(x.label ?? '', 200))) return 'links: [{label, url}] with http(s) urls'; out.links = l.map(x => ({ label: String(x.label || ''), url: x.url })); }
  if ('images' in body) { const im = body.images as unknown[]; if (!Array.isArray(im) || im.length > 12 || im.some(u => typeof u !== 'string' || !/^https:\/\//.test(u))) return 'images: up to 12 https urls'; out.images = im; }
  if ('translations' in body) {
    const tr = body.translations as Json; if (!tr || typeof tr !== 'object' || Array.isArray(tr)) return 'translations must be an object';
    const clean: Json = {};
    for (const [l, v] of Object.entries(tr)) { const t = v as Json;
      if (!LANGS.includes(l)) return `translations.${l}: unknown language`;
      if (!str(t?.title, 180) || !str(t?.summary, 500) || !str(t?.body, 20000) || !t.title || !t.summary || !t.body) return `translations.${l} needs title, summary and body`;
      clean[l] = { title: String(t.title).trim(), summary: String(t.summary).trim(), body: String(t.body).trim() }; }
    out.translations = clean;
  }
  return out;
}
function exhibitionDesign(body: Json, base: Json): Json | string {
  const x = { ...((base.exhibition || {}) as Json), ...((body.exhibition || {}) as Json) };
  for (const k of ['startDate', 'endDate']) if (x[k] && !isIso(x[k])) return `exhibition.${k} must be YYYY-MM-DD`;
  if (x.startDate && x.endDate && String(x.endDate) < String(x.startDate)) return 'exhibition.endDate is before startDate';
  if (x.mapUrl && !httpUrl(x.mapUrl)) return 'exhibition.mapUrl must be a full http(s) link';
  return { venue: String(x.venue || ''), category: String(x.category || ''), startDate: x.startDate || '', endDate: x.endDate || '', mapUrl: x.mapUrl || '', free: x.free === true, first: x.first === true, demo: false };
}

// Mirrors public.sync_place_sources for the website / social links of a place
// (that SQL function needs an admin session, which an agent key does not have).
async function syncSources(p: Json) {
  await db.from('monitor_sources').update({ enabled: false, retired: true }).eq('place_id', p.id);
  const urls = [...new Set([p.website, p.social_url, ...(!p.website && !p.social_url && p.reference_url ? [p.reference_url] : []), ...((p.additional_urls as string[]) || [])].filter(Boolean) as string[])];
  for (const u of urls) {
    if (!/^https?:\/\//.test(u) || u.includes('@')) continue;
    const row = { name: String(p.name).slice(0, 160), url: u, kind: /(facebook|instagram)\.com/.test(u) ? 'manual' : /exindex\.hu\/.*\/venue\//.test(u) ? 'exindex' : 'webpage',
      category: /museum/i.test(String(p.type) + p.name) ? 'museum' : 'gallery', city: p.city || 'Budapest', enabled: p.active !== false, place_id: p.id, retired: false };
    const { data: existing } = await db.from('monitor_sources').select('id').eq('place_id', p.id).eq('url', u).limit(1).maybeSingle();
    if (existing) await db.from('monitor_sources').update(row).eq('id', existing.id);
    else await db.from('monitor_sources').insert({ id: 'place-source-' + (await sha256(String(p.id) + u)).slice(0, 32), ...row });
  }
}

const sha256 = async (s: string) => Array.from(new Uint8Array(await crypto.subtle.digest('SHA-256', new TextEncoder().encode(s)))).map(b => b.toString(16).padStart(2, '0')).join('');

Deno.serve(async req => {
  const u = new URL(req.url);
  const parts = u.pathname.split('/').filter(Boolean);
  const at = parts.indexOf('agent');
  const [resource, id, sub] = parts.slice(at + 1);
  const key = req.headers.get('x-agent-key') || (req.headers.get('authorization') || '').replace(/^Bearer\s+/i, '');
  if (!/^ak_(ro|rw)_[0-9a-f]{64}$/.test(key)) return fail(401, 'Missing or malformed agent key (x-agent-key header)');
  const { data: k } = await db.from('agent_keys').select('id,name,scope,owner_id,revoked_at').eq('key_hash', await sha256(key)).maybeSingle();
  if (!k || k.revoked_at) return fail(401, 'Unknown or revoked agent key');
  db.from('agent_keys').update({ last_used_at: new Date().toISOString() }).eq('id', k.id).then(() => {});
  const audit = (action: string, target: string, detail: Json = {}) => db.from('agent_audit').insert({ key_id: k.id, action, target, detail });
  const write = req.method !== 'GET';
  if (write && k.scope !== 'rw') return fail(403, 'This is a read-only key');
  let body: Json = {};
  if (write) { try { body = await req.json(); } catch { return fail(400, 'Body must be JSON'); } }

  try {
    // ----- read -----
    if (req.method === 'GET' && (!resource || resource === 'me')) return reply({ key: k.name, scope: k.scope, today: today(), operations: k.scope === 'rw' ? 'read, update places, create/edit drafts' : 'read' });
    if (req.method === 'GET' && resource === 'places' && !id) {
      const { places, posts } = await loadAll();
      const q = (u.searchParams.get('q') || '').toLowerCase(), city = u.searchParams.get('city'), filter = u.searchParams.get('filter');
      let rows = places.map(p => placeView(p, posts));
      if (q) rows = rows.filter(r => [r.name, r.city, ...r.exhibitions.map(e => e.title), ...r.events.map(e => e.title)].join(' ').toLowerCase().includes(q));
      if (city) rows = rows.filter(r => r.city === city);
      const f: Record<string, (r: ReturnType<typeof placeView>) => boolean> = {
        ending_soon: r => ['last_chance', 'ending_soon'].includes(r.state), last_chance: r => r.state === 'last_chance',
        needs_info: r => ['missing', 'ended'].includes(r.state), has_exhibition: r => ['running', 'last_chance', 'ending_soon', 'upcoming'].includes(r.state),
        not_published: r => !!r.current && r.current.status !== 'published', free: r => /^(free|ingyenes)/i.test(String(r.ticket || '')),
        missing_translations: r => [...r.exhibitions, ...r.events].some(e => e.kind === 'post' && e.state !== 'ended' && (e as ReturnType<typeof postItem>).missing_languages.length > 0),
        has_events: r => r.events.length > 0,
      };
      if (filter) { if (!f[filter]) return fail(400, `Unknown filter. Use: ${Object.keys(f).join(', ')}`); rows = rows.filter(f[filter]); }
      return reply({ today: today(), count: rows.length, places: rows.map(r => ({ id: r.id, name: r.name, city: r.city, type: r.type, ticket: r.ticket, state: r.state, current: r.current, events: r.events.length })) });
    }
    if (req.method === 'GET' && resource === 'places' && id) {
      const { data: p } = await db.from('places').select('*').eq('id', id).maybeSingle();
      if (!p) return fail(404, 'Place not found');
      const { posts } = await loadAll();
      return reply({ today: today(), place: { ...placeView(p, posts), active: p.active, program: p.program } });
    }
    if (req.method === 'GET' && resource === 'drafts') {
      const sec = u.searchParams.get('section');
      const { data, error } = await db.from('posts').select(POST_COLS).eq('status', 'draft').is('deleted_at', null).order('created_at', { ascending: false }).limit(500);
      if (error) throw error;
      return reply({ drafts: (data as Json[]).filter(x => !sec || section(x) === sec).map(x => ({ ...postItem(x), place_id: (x.design as Json)?.placeId || null, created_at: x.created_at })) });
    }
    if (req.method === 'GET' && resource === 'posts' && id) {
      const { data } = await db.from('posts').select(POST_COLS).eq('id', id).is('deleted_at', null).maybeSingle();
      return data ? reply({ post: data }) : fail(404, 'Post not found');
    }
    if (req.method === 'GET' && resource === 'reports' && id === 'missing-translations') {
      const { posts } = await loadAll();
      const rows = posts.filter(x => ['exhibitions', 'events', 'journal'].includes(section(x))).map(x => ({ ...postItem(x), state: state(postItem(x)) }))
        .filter(e => e.state !== 'ended' && e.missing_languages.length);
      return reply({ count: rows.length, posts: rows });
    }

    // ----- write (rw only) -----
    if (req.method === 'PATCH' && resource === 'places' && id) {
      const patch = cleanPlacePatch(body); if (typeof patch === 'string') return fail(400, patch);
      const { data: before } = await db.from('places').select('*').eq('id', id).eq('active', true).maybeSingle();
      if (!before) return fail(404, 'Place not found');
      if (patch.program) (patch.program as Json).dismissed = ((before.program || {}) as Json).dismissed || [];
      const { data: after, error } = await db.from('places').update(patch).eq('id', id).select('*').single();
      if (error) return fail(400, 'Update rejected', error.message);
      if ('website' in patch || 'social_url' in patch || 'name' in patch) await syncSources(after);
      await audit('update_place', id, { fields: Object.keys(patch) });
      return reply({ place: after });
    }
    if (req.method === 'POST' && resource === 'drafts') {
      const sec = body.section;
      if (sec !== 'exhibitions' && sec !== 'events') return fail(400, 'section must be exhibitions or events');
      const { data: p } = await db.from('places').select('id,name,map_url').eq('id', String(body.place_id || '')).eq('active', true).maybeSingle();
      if (!p) return fail(400, 'place_id must be an active place');
      const fields = cleanDraft(body, false); if (typeof fields === 'string') return fail(400, fields);
      const ex = exhibitionDesign(body, { exhibition: { venue: p.name, mapUrl: p.map_url || '' } }); if (typeof ex === 'string') return fail(400, ex);
      const row = { ...fields, status: 'draft', author_id: k.owner_id, design: { section: sec, placeId: p.id, exhibition: ex } };
      const { data, error } = await db.from('posts').insert(row).select('id,title,status,design').single();
      if (error) return fail(400, 'Draft rejected', error.message);
      await audit('create_draft', data.id, { section: sec, place_id: p.id, title: data.title });
      return reply({ draft: data, note: 'Saved as a draft. Publish it in Studio.' }, 201);
    }
    if (req.method === 'PATCH' && resource === 'drafts' && id) {
      const { data: cur } = await db.from('posts').select('id,status,deleted_at,design,translations').eq('id', id).maybeSingle();
      if (!cur || cur.deleted_at) return fail(404, 'Draft not found');
      if (cur.status !== 'draft') return fail(409, 'Only drafts can be edited by agents. Edit published posts in Studio.');
      const fields = cleanDraft(body, true); if (typeof fields === 'string') return fail(400, fields);
      if (fields.translations) fields.translations = { ...(cur.translations || {}), ...(fields.translations as Json) };
      if (body.exhibition) { const ex = exhibitionDesign(body, cur.design || {}); if (typeof ex === 'string') return fail(400, ex); fields.design = { ...(cur.design || {}), exhibition: ex }; }
      if (!Object.keys(fields).length) return fail(400, 'Nothing to update');
      const { data, error } = await db.from('posts').update(fields).eq('id', id).eq('status', 'draft').select('id,title,status').single();
      if (error) return fail(400, 'Update rejected', error.message);
      await audit('update_draft', id, { fields: Object.keys(fields) });
      return reply({ draft: data });
    }
    return fail(404, 'Unknown operation', { read: ['GET /me', 'GET /places?filter=&q=&city=', 'GET /places/:id', 'GET /drafts?section=', 'GET /posts/:id', 'GET /reports/missing-translations'], write_rw_only: ['PATCH /places/:id', 'POST /drafts', 'PATCH /drafts/:id'] });
  } catch (e) {
    console.error('agent', e);
    return fail(500, 'Server error');
  }
});
