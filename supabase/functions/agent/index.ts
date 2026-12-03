// Agent API for AI agents (any harness). Authenticated by an agent key (migration 015), not a user JWT.
// ro keys: read places, exhibitions, events, drafts, suggestions and reports.
// rw keys: also suggest changes to live places and posts (migration 016: a person approves them in Studio)
// and create / edit DRAFT posts. Keys an admin allowed to apply (can_apply) may approve a change when their
// user asks for it; that edits live content, but never publishes a post.
// There is deliberately no operation to publish, send newsletters or delete anything.
import { createClient } from 'npm:@supabase/supabase-js@2.118.0';
import { SKILL as SKILL_TEXT } from './skill.ts';

type Json = Record<string, unknown>;
const url = Deno.env.get('SUPABASE_URL')!;
const serviceKey = (Object.values(JSON.parse(Deno.env.get('SUPABASE_SECRET_KEYS') || '{}'))[0] as string) || Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!;
const db = createClient(url, serviceKey, { auth: { persistSession: false } });

const SITE = (Deno.env.get('SITE_URL') || 'https://artsyrat.eu/').replace(/\/?$/, '/');
const ORIGINS = [new URL(SITE).origin, 'http://localhost:4173', 'http://127.0.0.1:4173'];
const placeLink = (id: unknown) => `${SITE}#studio/places/${encodeURIComponent(String(id))}`;
// Studio → Review is the one inbox for suggestions, submissions and drafts; /ID opens that item there.
const CHANGES_LINK = `${SITE}#studio/review`;
const reviewLink = (id: unknown) => `${CHANGES_LINK}/${encodeURIComponent(String(id))}`;
const AGENTS_LINK = `${SITE}#studio/agents`;
// The skill names this deployment's own API and site, never a hard-coded server.
const SKILL = SKILL_TEXT.replaceAll('{{API}}', `${url}/functions/v1/agent`).replaceAll('{{SITE}}', SITE);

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
  const [{ data: places, error: pe }, { data: posts, error: se }, { data: tr }] = await Promise.all([
    db.from('places').select('*').eq('active', true).order('name'),
    db.from('posts').select(POST_COLS).is('deleted_at', null).limit(5000),
    db.from('translations').select('place_id,item_id,lang,field,value').eq('kind', 'program').limit(20000),
  ]);
  if (pe || se) throw new Error('Database unavailable');
  // Programme translations (migration 018): "placeId|programmeId" -> { en: { title, description }, ... }
  const translations = new Map<string, Json>();
  for (const t of (tr || []) as Json[]) {
    const key = `${t.place_id}|${t.item_id}`, all = translations.get(key) || {};
    all[t.lang as string] = { ...((all[t.lang as string] as Json) || {}), [t.field as string]: t.value };
    translations.set(key, all);
  }
  return { places: places as Json[], posts: posts as Json[], translations };
}
function placeView(p: Json, posts: Json[], translations = new Map<string, Json>()) {
  const name = String(p.name).toLowerCase();
  const mine = (sec: string) => posts.filter(x => section(x) === sec && (((x.design as Json)?.placeId === p.id) || (!(x.design as Json)?.placeId && String(((x.design as Json)?.exhibition as Json)?.venue || '').toLowerCase().includes(name)))).map(postItem);
  const exPosts = mine('exhibitions');
  const taken = new Set(exPosts.map(e => String(e.title).trim().toLowerCase()));
  const program = (p.program || {}) as Json;
  const programmes = [program, ...((program.other_programs as Json[]) || [])].filter(v => v?.title && !taken.has(String(v.title).trim().toLowerCase()))
    .map(v => ({ kind: 'programme', id: v.id || null, status: 'not_published', title: v.title, translations: translations.get(`${p.id}|${v.id}`) || {}, ...(v.start || v.end ? { start: String(v.start || ''), end: String(v.end || '') } : parseRange(String(v.dates || ''))), dates: v.dates || '', artist: v.artist || '', curator: v.curator || '', description: v.description || '', url: v.url || '' }));
  const exhibitions = [...exPosts, ...programmes].map(e => ({ ...e, state: state(e) }));
  const by = (k: 'start' | 'end', dir = 1) => (a: Json, b: Json) => String(a[k] || '9999').localeCompare(String(b[k] || '9999')) * dir;
  const current = (exhibitions.filter(e => ['running', 'last_chance', 'ending_soon'].includes(e.state)).sort(by('end'))[0])
    || (exhibitions.filter(e => e.state === 'upcoming').sort(by('start'))[0]) || (exhibitions.filter(e => e.end).sort(by('end', -1))[0]) || exhibitions[0] || null;
  const events = mine('events').map(e => ({ ...e, state: state(e) }));
  return { id: p.id, name: p.name, city: p.city, type: p.type, ticket: p.ticket, website: p.website, social_url: p.social_url, map_url: p.map_url,
    state: state(current), current, exhibitions, events, studio_url: placeLink(p.id) };
}

// ---------- validation ----------
const httpUrl = (v: unknown) => typeof v === 'string' && /^https?:\/\/[^\s@]+\.[^\s@]+$/i.test(v);
const str = (v: unknown, max: number) => typeof v === 'string' && v.length <= max;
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

// ---------- suggestions ----------
const CHANGE_COLS = '*,outdated_paths';
function changeView(c: Json, keyId: string) {
  return { id: c.id, target: { type: c.target_type, id: c.target_id, label: c.target_label }, place_id: c.place_id, status: c.status,
    outdated: c.outdated_paths || [], changes: c.changes, applied: c.applied_paths, note: c.note, sources: c.sources,
    author: c.author_label, by_this_key: c.agent_key_id === keyId, created_at: c.created_at,
    reviewed_at: c.reviewed_at, reviewer: c.reviewer_label || null, review_note: c.review_note || null, details_trimmed: c.trimmed,
    earlier_reviews: c.reviews || [], review_url: reviewLink(c.id) };
}
async function openCounts() {
  const { data, error } = await db.from('changes').select('place_id').eq('status', 'open').limit(5000);
  if (error) throw error;
  const n: Record<string, number> = {};
  for (const r of data as Json[]) if (r.place_id) n[r.place_id as string] = (n[r.place_id as string] || 0) + 1;
  return n;
}

// Signed-in Studio admin (Supabase session token), for GET /skill only.
async function isAdminToken(token: string) {
  const { data: { user } } = await db.auth.getUser(token);
  if (!user) return false;
  const { data } = await db.from('admins').select('user_id').eq('user_id', user.id).maybeSingle();
  return !!data;
}

const sha256 = async (s: string) => Array.from(new Uint8Array(await crypto.subtle.digest('SHA-256', new TextEncoder().encode(s)))).map(b => b.toString(16).padStart(2, '0')).join('');

Deno.serve(async req => {
  const origin = req.headers.get('origin') || '';
  const cors: Record<string, string> = ORIGINS.includes(origin) ? { 'Access-Control-Allow-Origin': origin, Vary: 'Origin' } : {};
  if (req.method === 'OPTIONS') return new Response(null, { status: 204, headers: { ...cors, 'Access-Control-Allow-Headers': 'authorization, apikey, content-type, x-agent-key, x-client-info', 'Access-Control-Allow-Methods': 'GET, POST, PATCH, OPTIONS', 'Access-Control-Max-Age': '600' } });
  const res = await handle(req);
  for (const [h, v] of Object.entries(cors)) res.headers.set(h, v);
  return res;
});

async function handle(req: Request): Promise<Response> {
  const u = new URL(req.url);
  const parts = u.pathname.split('/').filter(Boolean);
  const at = parts.indexOf('agent');
  const [resource, id, sub] = parts.slice(at + 1);
  const bearer = (req.headers.get('authorization') || '').replace(/^Bearer\s+/i, '');
  const key = req.headers.get('x-agent-key') || bearer;
  // The instructions are also served to signed-in Studio admins, for the "Copy instructions" button.
  if (req.method === 'GET' && resource === 'skill' && !/^ak_/.test(key) && bearer && await isAdminToken(bearer).catch(() => false))
    return new Response(SKILL, { headers: { 'Content-Type': 'text/markdown; charset=utf-8', 'Cache-Control': 'no-store' } });
  if (!/^ak_(ro|rw)_[0-9a-f]{64}$/.test(key)) return fail(401, 'Missing or malformed agent key (x-agent-key header)');
  const { data: k } = await db.from('agent_keys').select('id,name,scope,owner_id,revoked_at,can_apply,expires_at').eq('key_hash', await sha256(key)).maybeSingle();
  if (!k || k.revoked_at) return fail(401, `Unknown or revoked agent key. Ask the user for a new prompt from Studio → AI Agents: ${AGENTS_LINK}`);
  // Keys are pasted into conversations, so they always expire (migration 016, agent_key_life).
  const expires = new Date(k.expires_at), hoursLeft = (expires.getTime() - Date.now()) / 3600e3;
  if (hoursLeft <= 0) return fail(401, `KEY_EXPIRED: this key expired on ${expires.toISOString().slice(0, 10)}. Ask the user to press Renew in Studio → AI Agents and paste the new prompt: ${AGENTS_LINK}`);
  const expiry = { key_expires_at: k.expires_at, ...(hoursLeft < 24 ? { key_warning: `This key expires within a day. Tell the user to press Renew in Studio → AI Agents and paste the new prompt: ${AGENTS_LINK}` } : {}) };
  db.from('agent_keys').update({ last_used_at: new Date().toISOString() }).eq('id', k.id).then(() => {});
  const audit = (action: string, target: string, detail: Json = {}) => db.from('agent_audit').insert({ key_id: k.id, action, target, detail });
  // Approve (only when the user asked, and the key may apply) or withdraw a suggestion.
  const review = async (cid: string, approve: boolean, paths: string[] | null, note: unknown, status = 200) => {
    const { data: r, error } = await db.rpc('agent_review_change', { key_id: k.id, change_id: cid, approve, paths, note: typeof note === 'string' ? note : '' });
    if (error) {
      const blocked = /^NOT_ALLOWED: /.test(error.message);
      return fail(blocked ? 403 : 400, error.message.replace(/^NOT_ALLOWED: /, ''), blocked ? { change_id: cid, review_url: reviewLink(cid) } : undefined);
    }
    await audit(approve ? 'approve_change' : 'reject_change', cid, { result: r });
    const { data: c } = await db.from('changes').select(CHANGE_COLS).eq('id', cid).single();
    const result = r as Json;
    const msg = result.status === 'open' ? 'Nothing was applied: every field changed since it was suggested. Re-read and suggest again.'
      : result.status === 'rejected' ? 'Withdrawn.' : result.status === 'partial' ? 'Partly applied; the outdated fields were skipped.' : 'Applied. It is live now; it was not published as a new post.';
    return reply({ result, change: c ? changeView(c, k.id) : null, note: msg }, status);
  };
  const write = req.method !== 'GET';
  if (write && k.scope !== 'rw') return fail(403, 'This is a read-only key');
  let body: Json = {};
  if (write) { try { body = await req.json(); } catch { return fail(400, 'Body must be JSON'); } }

  try {
    // ----- read -----
    if (req.method === 'GET' && resource === 'skill') return new Response(SKILL, { headers: { 'Content-Type': 'text/markdown; charset=utf-8', 'Cache-Control': 'no-store' } });
    if (req.method === 'GET' && (!resource || resource === 'me')) return reply({ key: k.name, scope: k.scope, today: today(),
      operations: k.scope === 'rw' ? `read, suggest changes, create/edit drafts${k.can_apply ? ', apply changes when the user asks' : ''}` : 'read',
      can_apply: !!k.can_apply, ...expiry, studio: `${SITE}#studio`, review: CHANGES_LINK, agents: AGENTS_LINK });
    if (req.method === 'GET' && resource === 'places' && !id) {
      const [{ places, posts, translations }, open] = await Promise.all([loadAll(), openCounts()]);
      const q = (u.searchParams.get('q') || '').toLowerCase(), city = u.searchParams.get('city'), filter = u.searchParams.get('filter');
      let rows = places.map(p => ({ ...placeView(p, posts, translations), open_changes: open[p.id as string] || 0 }));
      if (q) rows = rows.filter(r => [r.name, r.city, ...r.exhibitions.map(e => e.title), ...r.events.map(e => e.title)].join(' ').toLowerCase().includes(q));
      if (city) rows = rows.filter(r => r.city === city);
      const f: Record<string, (r: (typeof rows)[number]) => boolean> = {
        ending_soon: r => ['last_chance', 'ending_soon'].includes(r.state), last_chance: r => r.state === 'last_chance',
        needs_info: r => ['missing', 'ended'].includes(r.state), has_exhibition: r => ['running', 'last_chance', 'ending_soon', 'upcoming'].includes(r.state),
        not_published: r => !!r.current && r.current.status !== 'published', free: r => /^(free|ingyenes)/i.test(String(r.ticket || '')),
        missing_translations: r => [...r.exhibitions, ...r.events].some(e => e.kind === 'post' && e.state !== 'ended' && (e as ReturnType<typeof postItem>).missing_languages.length > 0),
        has_events: r => r.events.length > 0, has_open_changes: r => r.open_changes > 0,
      };
      if (filter) { if (!f[filter]) return fail(400, `Unknown filter. Use: ${Object.keys(f).join(', ')}`); rows = rows.filter(f[filter]); }
      return reply({ today: today(), count: rows.length, places: rows.map(r => ({ id: r.id, name: r.name, city: r.city, type: r.type, ticket: r.ticket, state: r.state, current: r.current, events: r.events.length, open_changes: r.open_changes, studio_url: r.studio_url })) });
    }
    if (req.method === 'GET' && resource === 'places' && id) {
      const { data: p } = await db.from('places').select('*').eq('id', id).maybeSingle();
      if (!p) return fail(404, 'Place not found');
      const [{ posts, translations }, { data: open, error }] = await Promise.all([loadAll(), db.from('changes').select(CHANGE_COLS).eq('place_id', id).eq('status', 'open').order('created_at', { ascending: false })]);
      if (error) throw error;
      return reply({ today: today(), place: { ...placeView(p, posts, translations), active: p.active, program: p.program, open_changes: (open as Json[]).map(c => changeView(c, k.id)) } });
    }
    if (req.method === 'GET' && resource === 'drafts') {
      const sec = u.searchParams.get('section');
      const { data, error } = await db.from('posts').select(POST_COLS).eq('status', 'draft').is('deleted_at', null).order('created_at', { ascending: false }).limit(500);
      if (error) throw error;
      return reply({ drafts: (data as Json[]).filter(x => !sec || section(x) === sec).map(x => { const pid = (x.design as Json)?.placeId || null;
        return { ...postItem(x), place_id: pid, created_at: x.created_at, studio_url: pid ? placeLink(pid) : `${SITE}#studio` }; }) });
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
    if (req.method === 'GET' && resource === 'changes') {
      const status = u.searchParams.get('status') || (id ? 'all' : 'open'), place = u.searchParams.get('place'), mine = u.searchParams.get('mine') === 'true';
      if (!['open', 'applied', 'partial', 'rejected', 'reviewed', 'all'].includes(status)) return fail(400, 'status: open, applied, partial, rejected, reviewed or all');
      let q = db.from('changes').select(CHANGE_COLS).order('created_at', { ascending: false }).limit(200);
      if (status === 'reviewed') q = q.neq('status', 'open'); else if (status !== 'all') q = q.eq('status', status);
      if (place) q = q.eq('place_id', place);
      if (mine) q = q.eq('agent_key_id', k.id);
      if (id) q = q.eq('id', id);
      const { data, error } = await q;
      if (error) throw error;
      const rows = (data as Json[]).map(c => changeView(c, k.id));
      if (id) return rows[0] ? reply({ change: rows[0] }) : fail(404, 'Suggestion not found');
      return reply({ count: rows.length, changes: rows, review: CHANGES_LINK });
    }

    // ----- write (rw only) -----
    if (req.method === 'PATCH' && resource === 'places') return fail(410, 'Places are no longer edited directly. Send a suggestion with POST /changes; a person approves it in Studio.');
    if (req.method === 'POST' && resource === 'changes' && !id) {
      const t = (body.target || {}) as Json;
      if (!['place', 'post'].includes(t.type as string) || typeof t.id !== 'string' || !t.id) return fail(400, 'target must be {type: "place" | "post", id}');
      if (!Array.isArray(body.changes)) return fail(400, 'changes must be a list of {path, after}');
      if (body.note !== undefined && typeof body.note !== 'string') return fail(400, 'note must be text');
      const { data: cid, error } = await db.rpc('agent_suggest_change', { key_id: k.id, target_type: t.type, target_id: t.id, changes: body.changes, note: body.note || '', sources: body.sources || [] });
      if (error) { const dup = /^DUPLICATE: /.test(error.message); return fail(dup ? 409 : 400, error.message.replace(/^DUPLICATE: /, '')); }
      await audit('suggest_change', String(cid), { target: `${t.type}:${t.id}`, paths: (body.changes as Json[]).map(x => x?.path) });
      if (body.apply === true) return await review(String(cid), true, null, body.review_note, 201);
      const { data: c, error: re } = await db.from('changes').select(CHANGE_COLS).eq('id', cid).single();
      if (re) throw re;
      return reply({ change: changeView(c, k.id), note: 'Suggested. Nothing changes on the site until someone approves it in Studio.' }, 201);
    }
    if (req.method === 'POST' && resource === 'changes' && id && (sub === 'approve' || sub === 'reject')) {
      if (body.paths !== undefined && (!Array.isArray(body.paths) || body.paths.some(x => typeof x !== 'string'))) return fail(400, 'paths must be a list of paths');
      return await review(id, sub === 'approve', (body.paths as string[]) || null, body.note);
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
      return reply({ draft: data, review_url: reviewLink(data.id), studio_url: placeLink(p.id), note: 'Saved as a draft. A person publishes it in Studio → Review → Drafts to publish.' }, 201);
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
      return reply({ draft: data, review_url: reviewLink(id), studio_url: (cur.design as Json)?.placeId ? placeLink((cur.design as Json).placeId) : `${SITE}#studio` });
    }
    return fail(404, 'Unknown operation', { read: ['GET /skill', 'GET /me', 'GET /places?filter=&q=&city=', 'GET /places/:id', 'GET /changes?status=&place=&mine=', 'GET /changes/:id', 'GET /drafts?section=', 'GET /posts/:id', 'GET /reports/missing-translations'], write_rw_only: ['POST /changes', 'POST /changes/:id/approve', 'POST /changes/:id/reject', 'POST /drafts', 'PATCH /drafts/:id'] });
  } catch (e) {
    console.error('agent', e);
    return fail(500, 'Server error');
  }
}
