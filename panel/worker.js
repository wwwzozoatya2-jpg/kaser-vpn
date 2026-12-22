/* ============================================================
   Kaser VPN — لوحة التحكم (Cloudflare Worker + KV)

   الموديل:
   - التطبيق يولّد معرّف جهاز عشوائي طويل + توكن سرّي على الجهاز.
   - التطبيق يسجّل نفسه عند /register (الجهاز يبقى "في الانتظار").
   - الأدمن يوافق على الجهاز من صفحة /admin ويديه اسم.
   - التطبيق يجيب الكونفيجات من /sub?id=...&token=...
     * جهاز مش متفعّل أو توكن غلط = مفيش كونفيجات خالص.
   - الكونفيجات العامة بتظهر لكل الأجهزة المتفعّلة.
   - كونفيجات إضافية لجهاز معيّن: اختيارية.

   Bindings:  KV namespace باسم KASER_KV
   Secret:    ADMIN_KEY (بيدخله المالك بنفسه في Cloudflare)
   مفيش أي أسرار جوه الملف ده.

   Hardening:
   - مقارنات التوكن/المفاتيح constant-time (بعد SHA-256).
   - rate limit على /register و /sub لكل IP.
   - lockout بتأخير متصاعد على محاولات ADMIN_KEY الغلط.
   - مفيش أي logging للكونفيجات أو التوكنات.
   - رد واحد عام للجهاز غير المسجّل/التوكن الغلط (مفيش تسريب حالة).
   ============================================================ */

const PANEL_NAME = 'Kaser VPN';
const SUB_HEADERS = {
  'content-type': 'text/plain; charset=utf-8',
  'cache-control': 'no-store',
  'profile-title': 'Kaser VPN',
  'profile-update-interval': '6'
};

// rate limits (ناعمة، مبنية على KV — دقة تقريبية)
const RL_REGISTER = { limit: 10, windowSec: 600 };   // 10 محاولات / 10 دقائق لكل IP
const RL_SUB = { limit: 60, windowSec: 600 };        // 60 طلب / 10 دقائق لكل IP
const RL_VERSION = { limit: 180, windowSec: 600 };   // خفيف: فحص رقم النسخة كل شوية
const RL_USAGE = { limit: 120, windowSec: 600 };
const ADMIN_MAX_WRONG = 5;                            // بعدها lockout متصاعد

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    const path = url.pathname;

    if (path === '/') {
      return new Response(PANEL_NAME, { headers: { 'content-type': 'text/plain; charset=utf-8' } });
    }
    if (path === '/admin' && request.method === 'GET') {
      return new Response(ADMIN_HTML, {
        headers: { 'content-type': 'text/html; charset=utf-8', 'cache-control': 'no-store' }
      });
    }
    if (path === '/register' && request.method === 'POST') {
      return handleRegister(request, env);
    }
    if (path === '/sub' && request.method === 'GET') {
      return handleSub(request, env, url);
    }
    if (path === '/v' && request.method === 'GET') {
      return handleVersion(request, env, url);
    }
    if (path === '/usage' && request.method === 'POST') {
      return handleUsage(request, env);
    }
    if (path.startsWith('/api/')) {
      return handleApi(request, env, path);
    }
    return new Response('not found', { status: 404 });
  }
};

/* ---------------- أدوات ---------------- */

function json(obj, status = 200) {
  return new Response(JSON.stringify(obj), {
    status,
    headers: { 'content-type': 'application/json; charset=utf-8', 'cache-control': 'no-store' }
  });
}

async function sha256hex(text) {
  const buf = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(text));
  return [...new Uint8Array(buf)].map(b => b.toString(16).padStart(2, '0')).join('');
}

// مقارنة constant-time: بنقارن هاشات متساوية الطول بايت بايت
async function safeEqual(a, b) {
  const ha = await sha256hex(String(a));
  const hb = await sha256hex(String(b));
  let diff = 0;
  for (let i = 0; i < ha.length; i++) diff |= ha.charCodeAt(i) ^ hb.charCodeAt(i);
  return diff === 0;
}

function clientIp(request) {
  return request.headers.get('CF-Connecting-IP') || 'unknown';
}

// عدّاد بسيط بنافذة زمنية على KV
async function rateLimited(env, route, ip, limit, windowSec) {
  const now = Date.now();
  const key = `rl:${route}:${ip}`;
  const cur = (await env.KASER_KV.get(key, 'json')) || { n: 0, reset: now + windowSec * 1000 };
  if (now > cur.reset) { cur.n = 0; cur.reset = now + windowSec * 1000; }
  cur.n++;
  await env.KASER_KV.put(key, JSON.stringify(cur), { expirationTtl: windowSec * 2 });
  return cur.n > limit;
}

/* ---------------- إشعار الأدمن عند تسجيل جهاز (اختياري) ---------------- */

// لو الأدمن ضاف سرّ NTFY_TOPIC في إعدادات الوركر (نفس مكان ADMIN_KEY)، يوصله إشعار
// على تطبيق ntfy بكل جهاز جديد بيسجّل أو بيعيد التثبيت. الاسم سرّ عند الأدمن لوحده —
// مفيش أي توكن جوه الكود ده.
async function notifyAdmin(env, title, id) {
  try {
    const topic = env.NTFY_TOPIC || '';
    if (!/^[A-Za-z0-9_-]{8,128}$/.test(topic)) return;
    const body = title + ':\n' + id + '\n\nافتح لوحة التحكم ووافق عليه.';
    await fetch('https://ntfy.sh/' + topic, {
      method: 'POST',
      headers: { 'Title': 'Kaser VPN', 'Tags': 'bell' },
      body,
    });
  } catch (_) { /* الإشعار مش أساسي — فشله ما يوقّفش التسجيل */ }
}

/* ---------------- تسجيل الأجهزة ---------------- */

async function handleRegister(request, env) {
  const ip = clientIp(request);
  if (await rateLimited(env, 'reg', ip, RL_REGISTER.limit, RL_REGISTER.windowSec)) {
    return json({ ok: false }, 429);
  }
  let body;
  try { body = await request.json(); } catch { return json({ ok: false }, 400); }
  const id = String(body.id || '');
  const token = String(body.token || '');
  // id: 24 حرف hex (96 بيت) — token: 48 حرف hex
  if (!/^[a-f0-9]{24}$/.test(id) || !/^[a-f0-9]{48}$/.test(token)) {
    return json({ ok: false }, 400);
  }
  const key = `dev:${id}`;
  const existing = await env.KASER_KV.get(key, 'json');
  if (existing) {
    const sameToken = await safeEqual(existing.token, token);
    if (sameToken) {
      // نفس الجهاز بيسجّل تاني — مفيش تغيير
      return json({ ok: true, approved: !!existing.enabled });
    }
    // توكن مختلف لنفس الـ id: نرفض من غير تعديل KV عشان محدش يوقّف جهاز متفعّل أو يمسح اسمه
    return json({ ok: false }, 403);
  }
  const dev = { token, name: '', enabled: false, createdAt: new Date().toISOString(), configs: [] };
  await env.KASER_KV.put(key, JSON.stringify(dev));
  await notifyAdmin(env, 'جهاز جديد بيسجّل', id);
  return json({ ok: true, approved: false });
}

/* ---------------- الاشتراك ---------------- */

async function handleSub(request, env, url) {
  const ip = clientIp(request);
  if (await rateLimited(env, 'sub', ip, RL_SUB.limit, RL_SUB.windowSec)) {
    return new Response('busy', { status: 429 });
  }
  const id = String(url.searchParams.get('id') || '');
  const token = String(url.searchParams.get('token') || '');
  const denied = () => new Response('جهازك مش متفعّل لسه. ابعت المعرّف للمسؤول.', { status: 403 });

  if (!/^[a-f0-9]{24}$/.test(id) || !/^[a-f0-9]{48}$/.test(token)) return denied();
  const dev = await env.KASER_KV.get(`dev:${id}`, 'json');
  if (!dev || !dev.enabled) return denied();
  if (!(await safeEqual(dev.token, token))) return denied();

  const global = (await env.KASER_KV.get('cfg:global', 'json')) || [];
  const extra = Array.isArray(dev.configs) ? dev.configs : [];
  const lines = [...global, ...extra].map(l => String(l).trim()).filter(Boolean);
  return new Response(lines.join('\n') + '\n', { headers: SUB_HEADERS });
}

// رقم نسخة الكونفيجات: بيزيد مع أي تعديل، والتطبيق بيسأل عنه كل شوية
async function configVersion(env) {
  return parseInt(await env.KASER_KV.get('cfg:version') || '1', 10);
}

async function bumpVersion(env) {
  await env.KASER_KV.put('cfg:version', String((await configVersion(env)) + 1));
}

async function handleVersion(request, env, url) {
  const ip = clientIp(request);
  if (await rateLimited(env, 'ver', ip, RL_VERSION.limit, RL_VERSION.windowSec)) {
    return json({ ok: false }, 429);
  }
  const id = String(url.searchParams.get('id') || '');
  const token = String(url.searchParams.get('token') || '');
  if (!/^[a-f0-9]{24}$/.test(id) || !/^[a-f0-9]{48}$/.test(token)) return json({ ok: false }, 403);
  const dev = await env.KASER_KV.get(`dev:${id}`, 'json');
  if (!dev || !dev.enabled || !(await safeEqual(dev.token, token))) return json({ ok: false }, 403);
  const groups = (await env.KASER_KV.get('cfg:groups', 'json')) || {};
  return json({ ok: true, v: await configVersion(env), groups });
}

async function handleUsage(request, env) {
  const ip = clientIp(request);
  if (await rateLimited(env, 'usage', ip, RL_USAGE.limit, RL_USAGE.windowSec)) {
    return json({ ok: false }, 429);
  }
  let body;
  try { body = await request.json(); } catch { return json({ ok: false }, 400); }
  if (!body || typeof body !== 'object') return json({ ok: false }, 400);
  const id = String(body.id || '');
  const token = String(body.token || '');
  if (!/^[a-f0-9]{24}$/.test(id) || !/^[a-f0-9]{48}$/.test(token)) return json({ ok: false }, 403);
  const key = `dev:${id}`;
  const dev = await env.KASER_KV.get(key, 'json');
  if (!dev || !dev.enabled || !(await safeEqual(dev.token, token))) return json({ ok: false }, 403);

  const sessionId = typeof body.sessionId === 'string' ? body.sessionId.trim() : '';
  if (!sessionId) return json({ ok: false }, 400);
  const config = typeof body.config === 'string' ? body.config.trim() : '';
  const upTotal = typeof body.upTotal === 'number' && Number.isFinite(body.upTotal) && body.upTotal >= 0 ? body.upTotal : 0;
  const downTotal = typeof body.downTotal === 'number' && Number.isFinite(body.downTotal) && body.downTotal >= 0 ? body.downTotal : 0;
  const isFinal = body.final === true;

  const sameSession = dev.lastSession && dev.lastSession.id === sessionId;
  const deltaUp = sameSession ? Math.max(0, upTotal - (dev.lastSession.up || 0)) : upTotal;
  const deltaDown = sameSession ? Math.max(0, downTotal - (dev.lastSession.down || 0)) : downTotal;
  dev.usage = {
    up: (dev.usage?.up || 0) + deltaUp,
    down: (dev.usage?.down || 0) + deltaDown
  };
  dev.lastSession = {
    id: sessionId,
    up: upTotal,
    down: downTotal,
    config: config || dev.lastSession?.config || '',
    active: !isFinal,
    at: new Date().toISOString()
  };
  dev.lastSeenAt = dev.lastSession.at;
  await env.KASER_KV.put(key, JSON.stringify(dev));
  return json({ ok: true });
}

/* ---------------- API الأدمن ---------------- */

async function adminLocked(env, ip) {
  const lock = await env.KASER_KV.get(`admlock:${ip}`, 'json');
  return !!(lock && lock.until && Date.now() < lock.until);
}

async function adminAuthOk(request, env) {
  const ip = clientIp(request);
  if (await adminLocked(env, ip)) return { ok: false, status: 429 };
  const presented = request.headers.get('X-Admin-Key') || '';
  const real = env.ADMIN_KEY || '';
  if (!presented || !real) return { ok: false, status: 401 };
  if (await safeEqual(presented, real)) {
    await env.KASER_KV.delete(`admw:${ip}`);
    return { ok: true };
  }
  // محاولة غلط: عدّاد + lockout متصاعد (30 ثانية × 2^المحاولات الزيادة، بحد أقصى ساعة)
  const w = ((await env.KASER_KV.get(`admw:${ip}`, 'json')) || { n: 0 });
  w.n++;
  await env.KASER_KV.put(`admw:${ip}`, JSON.stringify(w), { expirationTtl: 86400 });
  if (w.n >= ADMIN_MAX_WRONG) {
    const secs = Math.min(30 * Math.pow(2, w.n - ADMIN_MAX_WRONG), 3600);
    await env.KASER_KV.put(`admlock:${ip}`, JSON.stringify({ until: Date.now() + secs * 1000 }), { expirationTtl: secs + 60 });
  }
  return { ok: false, status: 401 };
}

async function listDevices(env) {
  const out = [];
  let cursor;
  do {
    const page = await env.KASER_KV.list({ prefix: 'dev:', cursor });
    for (const k of page.keys) {
      const dev = await env.KASER_KV.get(k.name, 'json');
      if (dev) out.push({ id: k.name.slice(4), ...dev, token: undefined });
    }
    cursor = page.list_complete ? undefined : page.cursor;
  } while (cursor);
  // الأجهزة اللي في الانتظار الأول، وبعدين بالاسم
  out.sort((a, b) => (a.enabled - b.enabled) || String(a.name).localeCompare(String(b.name)));
  return out;
}

function splitConfigs(text) {
  return String(text || '')
    .split('\n')
    .map(l => l.trim())
    .filter(l => l && !l.startsWith('#'));
}

async function handleApi(request, env, path) {
  const auth = await adminAuthOk(request, env);
  if (!auth.ok) return json({ ok: false }, auth.status);

  if (path === '/api/state' && request.method === 'GET') {
    const global = (await env.KASER_KV.get('cfg:global', 'json')) || [];
    const groups = (await env.KASER_KV.get('cfg:groups', 'json')) || {};
    return json({ ok: true, global, groups, devices: await listDevices(env) });
  }

  if (path === '/api/global' && request.method === 'POST') {
    let body; try { body = await request.json(); } catch { return json({ ok: false }, 400); }
    await env.KASER_KV.put('cfg:global', JSON.stringify(splitConfigs(body.configs)));
    await bumpVersion(env);
    return json({ ok: true });
  }

  if (path === '/api/groups' && request.method === 'POST') {
    let body; try { body = await request.json(); } catch { return json({ ok: false }, 400); }
    const out = {};
    const src = body && typeof body.groups === 'object' && body.groups ? body.groups : {};
    for (const k of Object.keys(src).slice(0, 500)) {
      const name = String(k).trim().slice(0, 200);
      const group = String(src[k] || '').trim().slice(0, 60);
      if (name && group) out[name] = group;
    }
    await env.KASER_KV.put('cfg:groups', JSON.stringify(out));
    return json({ ok: true });
  }

  if (path === '/api/device/approve' && request.method === 'POST') {
    let body; try { body = await request.json(); } catch { return json({ ok: false }, 400); }
    const key = `dev:${String(body.id || '')}`;
    const dev = await env.KASER_KV.get(key, 'json');
    if (!dev) return json({ ok: false, error: 'not_found' }, 404);
    dev.enabled = true;
    dev.name = String(body.name || '').trim().slice(0, 60);
    dev.approvedAt = new Date().toISOString();
    await env.KASER_KV.put(key, JSON.stringify(dev));
    return json({ ok: true });
  }

  if ((path === '/api/device/disable' || path === '/api/device/enable') && request.method === 'POST') {
    let body; try { body = await request.json(); } catch { return json({ ok: false }, 400); }
    const key = `dev:${String(body.id || '')}`;
    const dev = await env.KASER_KV.get(key, 'json');
    if (!dev) return json({ ok: false, error: 'not_found' }, 404);
    dev.enabled = path.endsWith('enable');
    await env.KASER_KV.put(key, JSON.stringify(dev));
    return json({ ok: true });
  }

  if (path === '/api/device/configs' && request.method === 'POST') {
    let body; try { body = await request.json(); } catch { return json({ ok: false }, 400); }
    const key = `dev:${String(body.id || '')}`;
    const dev = await env.KASER_KV.get(key, 'json');
    if (!dev) return json({ ok: false, error: 'not_found' }, 404);
    dev.configs = splitConfigs(body.configs);
    await env.KASER_KV.put(key, JSON.stringify(dev));
    await bumpVersion(env);
    return json({ ok: true });
  }

  if (path === '/api/device/delete' && request.method === 'POST') {
    let body; try { body = await request.json(); } catch { return json({ ok: false }, 400); }
    await env.KASER_KV.delete(`dev:${String(body.id || '')}`);
    return json({ ok: true });
  }

  return json({ ok: false }, 404);
}

/* ---------------- صفحة الأدمن ---------------- */

const ADMIN_HTML = `<!DOCTYPE html>
<html lang="ar" dir="rtl">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Kaser VPN — لوحة التحكم</title>
<style>
  :root { --green:#1ED760; --bg:#0D1117; --card:#161B22; --line:#2A3139; --txt:#E8EAED; --dim:#9AA4B0; --red:#FF5C5C; }
  * { box-sizing: border-box; }
  body { margin:0; background:var(--bg); color:var(--txt); font-family:'Segoe UI',Tahoma,sans-serif; }
  .wrap { max-width:640px; margin:0 auto; padding:20px 14px 60px; }
  h1 { color:var(--green); font-size:22px; margin:14px 0 4px; }
  h2 { font-size:17px; margin:26px 0 10px; color:var(--green); }
  .sub { color:var(--dim); font-size:13px; margin-bottom:16px; }
  .card { background:var(--card); border:1px solid var(--line); border-radius:14px; padding:14px; margin-bottom:12px; }
  textarea, input[type=text], input[type=password] {
    width:100%; background:#0D1117; color:var(--txt); border:1px solid var(--line);
    border-radius:10px; padding:10px; font-size:14px; font-family:inherit;
  }
  textarea { min-height:110px; direction:ltr; text-align:left; font-family:monospace; font-size:12px; }
  button {
    background:var(--green); color:#052e12; border:0; border-radius:10px;
    padding:10px 18px; font-size:14px; font-weight:700; cursor:pointer; font-family:inherit;
  }
  button.ghost { background:transparent; color:var(--green); border:1px solid var(--green); }
  button.danger { background:transparent; color:var(--red); border:1px solid var(--red); }
  button:disabled { opacity:.5; }
  .row { display:flex; gap:8px; align-items:center; flex-wrap:wrap; }
  .dev { border:1px solid var(--line); border-radius:12px; padding:12px; margin-bottom:10px; }
  .dev .id { direction:ltr; text-align:left; font-family:monospace; font-size:11px; color:var(--dim); word-break:break-all; }
  .badge { font-size:11px; border-radius:20px; padding:2px 10px; }
  .b-wait { background:#3a2f0b; color:#f0c94a; }
  .b-on { background:#0f3d20; color:var(--green); }
  .b-off { background:#3d1414; color:var(--red); }
  .msg { font-size:13px; margin:8px 0; min-height:18px; }
  .ok { color:var(--green); } .err { color:var(--red); }
  .hidden { display:none; }
  details { margin-top:8px; } summary { cursor:pointer; color:var(--dim); font-size:13px; }
</style>
</head>
<body>
<div class="wrap">
  <h1>Kaser VPN</h1>
  <div class="sub">لوحة تحكم الأجهزة والكونفيجات</div>

  <div id="login" class="card">
    <div style="margin-bottom:8px">كلمة سر اللوحة</div>
    <input type="password" id="key" placeholder="ADMIN_KEY">
    <div class="msg err" id="loginMsg"></div>
    <button onclick="saveKey()">دخول</button>
  </div>

  <div id="app" class="hidden">
    <h2>الأجهزة</h2>
    <div id="devices"></div>

    <h2>الكونفيجات العامة</h2>
    <div class="sub">بتظهر لكل الأجهزة المتفعّلة — سطر لكل كونفيج</div>
    <div class="card">
      <textarea id="global" placeholder="vless://...&#10;vmess://..."></textarea>
      <div class="msg" id="globalMsg"></div>
      <button onclick="saveGlobal()">حفظ</button>
    </div>

    <h2>المجموعات</h2>
    <div class="sub">اكتب اسم المجموعة قدام كل كونفيج (مثال: راوتر اتصالات). بتظهر كتابات في التطبيق على كل الأجهزة.</div>
    <div class="card">
      <datalist id="gl"></datalist>
      <div id="groupsBox"></div>
      <div class="msg" id="groupsMsg"></div>
      <button onclick="saveGroups()">حفظ المجموعات</button>
    </div>
  </div>
</div>
<script>
let KEY = localStorage.getItem('kaser_admin_key') || '';
if (KEY) { document.getElementById('key').value = KEY; loadState(); }

function saveKey() {
  KEY = document.getElementById('key').value.trim();
  if (!KEY) return;
  localStorage.setItem('kaser_admin_key', KEY);
  loadState();
}

async function api(path, method, body) {
  const r = await fetch(path, {
    method: method || 'GET',
    headers: { 'X-Admin-Key': KEY, 'content-type': 'application/json' },
    body: body ? JSON.stringify(body) : undefined
  });
  if (r.status === 401) {
    localStorage.removeItem('kaser_admin_key');
    document.getElementById('loginMsg').textContent = 'كلمة السر غلط';
    document.getElementById('login').classList.remove('hidden');
    document.getElementById('app').classList.add('hidden');
    throw new Error('unauthorized');
  }
  if (r.status === 429) {
    document.getElementById('loginMsg').textContent = 'محاولات كتير غلط — استنى شوية وجرب تاني';
    throw new Error('locked');
  }
  return r.json();
}

async function loadState() {
  try {
    const s = await api('/api/state');
    document.getElementById('login').classList.add('hidden');
    document.getElementById('app').classList.remove('hidden');
    document.getElementById('global').value = (s.global || []).join('\\n');
    renderDevices(s.devices || []);
    renderGroups(s.global || [], s.groups || {});
  } catch (e) { /* الرسالة ظهرت */ }
}

function esc(s) { return String(s).replace(/[&<>"]/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;'}[c])); }

function fmtBytes(b) {
  const n = Number(b) || 0;
  if (n < 1024) return n + ' B';
  const u = ['KB', 'MB', 'GB', 'TB'];
  let v = n / 1024, i = 0;
  while (v >= 1024 && i < u.length - 1) { v /= 1024; i++; }
  return (v >= 100 ? Math.round(v) : v.toFixed(1)) + ' ' + u[i];
}

function renderDevices(devs) {
  const el = document.getElementById('devices');
  if (!devs.length) { el.innerHTML = '<div class="card sub">مفيش أجهزة لسه. أول ما حد يفتح التطبيق، المعرّف بتاعه هيظهر هنا.</div>'; return; }
  el.innerHTML = devs.map(d => {
    const badge = d.enabled ? '<span class="badge b-on">متفعّل</span>'
      : (d.name || d.approvedAt ? '<span class="badge b-off">موقوف</span>' : '<span class="badge b-wait">في الانتظار</span>');
    const lastSeenMs = d.lastSeenAt ? Date.parse(d.lastSeenAt) : 0;
    const online = !!(d.lastSession && d.lastSession.active && lastSeenMs && (Date.now() - lastSeenMs) <= 20 * 60 * 1000);
    const status = online
      ? '<span style="color:var(--green)">● متصل الآن</span>'
      : (lastSeenMs ? '<span style="color:var(--dim)">○ غير متصل</span>' : '');
    const cfg = d.lastSession && d.lastSession.config ? ' · ' + esc(d.lastSession.config) : '';
    const down = (d.usage && d.usage.down) || 0;
    const up = (d.usage && d.usage.up) || 0;
    const lines = [];
    if (status) lines.push(status + cfg);
    else if (d.lastSession && d.lastSession.config) lines.push(esc(d.lastSession.config));
    if (d.usage || d.lastSession) lines.push('↓ ' + fmtBytes(down) + ' · ↑ ' + fmtBytes(up));
    const meta = lines.length ? '<div class="sub" style="margin:6px 0 0;font-size:12px">' + lines.join('<br>') + '</div>' : '';
    const approve = d.enabled ? '' :
      '<div class="row" style="margin-top:8px"><input type="text" id="nm-' + d.id + '" placeholder="اسم صاحب الجهاز (مثال: ماما)">' +
      '<button onclick="approve(\\'' + d.id + '\\')">تفعيل</button></div>';
    const manage = d.enabled ?
      '<div class="row" style="margin-top:8px">' +
      '<button class="ghost" onclick="toggleDev(\\'' + d.id + '\\', false)">إيقاف مؤقت</button>' +
      '<button class="danger" onclick="delDev(\\'' + d.id + '\\')">حذف</button></div>'
      : (d.name || d.approvedAt ? '<div class="row" style="margin-top:8px">' +
      '<button class="ghost" onclick="toggleDev(\\'' + d.id + '\\', true)">تشغيل تاني</button>' +
      '<button class="danger" onclick="delDev(\\'' + d.id + '\\')">حذف</button></div>' : '');
    const extra = '<details><summary>كونفيجات إضافية للجهاز ده بس (اختياري)</summary>' +
      '<textarea id="cf-' + d.id + '" placeholder="سطر لكل كونفيج">' + esc((d.configs || []).join('\\n')) + '</textarea>' +
      '<div class="row" style="margin-top:6px"><button class="ghost" onclick="saveDevConfigs(\\'' + d.id + '\\')">حفظ الإضافية</button></div></details>';
    return '<div class="dev"><div class="row" style="justify-content:space-between"><b>' + esc(d.name || 'بدون اسم') + '</b>' + badge + '</div>' +
      '<div class="id">' + d.id + '</div>' + meta + approve + manage + extra + '</div>';
  }).join('');
}

async function approve(id) {
  const name = document.getElementById('nm-' + id).value.trim();
  if (!name) { alert('اكتب اسم صاحب الجهاز الأول'); return; }
  await api('/api/device/approve', 'POST', { id, name });
  loadState();
}
async function toggleDev(id, on) { await api(on ? '/api/device/enable' : '/api/device/disable', 'POST', { id }); loadState(); }
async function delDev(id) { if (confirm('متأكد إنك عايز تحذف الجهاز ده؟')) { await api('/api/device/delete', 'POST', { id }); loadState(); } }
async function saveDevConfigs(id) { await api('/api/device/configs', 'POST', { id, configs: document.getElementById('cf-' + id).value }); loadState(); }
function cfgName(l) {
  const h = l.lastIndexOf('#');
  if (h < 0 || h === l.length - 1) return l;
  try { return decodeURIComponent(l.slice(h + 1)).trim(); } catch (e) { return l.slice(h + 1).trim(); }
}
function renderGroups(global, groups) {
  const names = [...new Set((global || []).map(cfgName))];
  const known = [...new Set(Object.values(groups || {}))];
  document.getElementById('gl').innerHTML = known.map(g => '<option value="' + esc(g) + '">').join('');
  document.getElementById('groupsBox').innerHTML = names.map(n =>
    '<div class="row" style="margin-bottom:6px"><div style="flex:1;min-width:140px">' + esc(n) + '</div>' +
    '<input type="text" list="gl" data-n="' + esc(n) + '" value="' + esc((groups || {})[n] || '') + '" placeholder="المجموعة" style="flex:1;min-width:120px"></div>'
  ).join('') || '<div class="sub">احفظ الكونفيجات الأول</div>';
}
async function saveGroups() {
  const g = {};
  document.querySelectorAll('#groupsBox input[data-n]').forEach(i => { const v = i.value.trim(); if (v) g[i.dataset.n] = v; });
  await api('/api/groups', 'POST', { groups: g });
  const m = document.getElementById('groupsMsg');
  m.textContent = 'اتحفظت ✓'; m.className = 'msg ok';
  setTimeout(() => { m.textContent = ''; }, 2000);
}
async function saveGlobal() {
  await api('/api/global', 'POST', { configs: document.getElementById('global').value });
  const m = document.getElementById('globalMsg');
  m.textContent = 'اتحفظت ✓'; m.className = 'msg ok';
  setTimeout(() => { m.textContent = ''; }, 2000);
  loadState();
}
</script>
</body>
</html>`;
