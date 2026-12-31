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

// عدّاد بسيط بنافذة زمنية في الرام (0 كتابات KV)
const rlMem = new Map();
function rateLimited(route, ip, limit, windowSec) {
  const now = Date.now();
  if (rlMem.size > 5000) {
    for (const [k, v] of rlMem) if (now > v.reset) rlMem.delete(k);
  }
  const key = `${route}:${ip}`;
  let cur = rlMem.get(key);
  if (!cur || now > cur.reset) cur = { n: 0, reset: now + windowSec * 1000 };
  cur.n++;
  rlMem.set(key, cur);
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
  if (rateLimited('reg', ip, RL_REGISTER.limit, RL_REGISTER.windowSec)) {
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
  if (rateLimited('sub', ip, RL_SUB.limit, RL_SUB.windowSec)) {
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
  const lines = [...global, ...extra].map(l => String(l).trim()).filter(Boolean).map(normalizeVmessLine);
  return new Response(lines.join('\n') + '\n', { headers: SUB_HEADERS });
}

// رقم نسخة الكونفيجات: بيزيد مع أي تعديل، والتطبيق بيسأل عنه كل شوية
const NOTICE_CACHE_TTL_MS = 60 * 1000;
let noticeCache = null;
let noticeCacheAt = 0;

async function getNotice(env, forceFresh = false) {
  const now = Date.now();
  if (!forceFresh && noticeCacheAt > 0 && (now - noticeCacheAt) < NOTICE_CACHE_TTL_MS) {
    return noticeCache;
  }
  const raw = await env.KASER_KV.get('cfg:notice', 'json');
  noticeCache = (raw && typeof raw === 'object') ? raw : null;
  noticeCacheAt = now;
  return noticeCache;
}

async function configVersion(env) {
  return parseInt(await env.KASER_KV.get('cfg:version') || '1', 10);
}

async function bumpVersion(env) {
  await env.KASER_KV.put('cfg:version', String((await configVersion(env)) + 1));
}

async function handleVersion(request, env, url) {
  const ip = clientIp(request);
  if (rateLimited('ver', ip, RL_VERSION.limit, RL_VERSION.windowSec)) {
    return json({ ok: false }, 429);
  }
  const id = String(url.searchParams.get('id') || '');
  const token = String(url.searchParams.get('token') || '');
  if (!/^[a-f0-9]{24}$/.test(id) || !/^[a-f0-9]{48}$/.test(token)) return json({ ok: false }, 403);
  const dev = await env.KASER_KV.get(`dev:${id}`, 'json');
  if (!dev || !dev.enabled || !(await safeEqual(dev.token, token))) return json({ ok: false }, 403);
  const groups = (await env.KASER_KV.get('cfg:groups', 'json')) || {};
  const notice = await getNotice(env);
  return json({ ok: true, v: await configVersion(env), groups, notice });
}

async function handleUsage(request, env) {
  const ip = clientIp(request);
  if (rateLimited('usage', ip, RL_USAGE.limit, RL_USAGE.windowSec)) {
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
  const lastMs = dev.lastSeenAt ? Date.parse(dev.lastSeenAt) : 0;
  const shouldPersist = isFinal || !sameSession || (Date.now() - lastMs) >= 30 * 60 * 1000 || (deltaUp + deltaDown) >= 20 * 1024 * 1024;
  dev.lastSession = {
    id: sessionId,
    up: upTotal,
    down: downTotal,
    config: config || dev.lastSession?.config || '',
    active: !isFinal,
    at: new Date().toISOString()
  };
  dev.lastSeenAt = dev.lastSession.at;
  if (shouldPersist) {
    await env.KASER_KV.put(key, JSON.stringify(dev));
  }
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

function normalizeVmessLine(line) {
  const s = String(line ?? '');
  if (!/^vmess:\/\//i.test(s)) return s;
  const rest = s.slice(8);
  const hashIdx = rest.indexOf('#');
  const body = (hashIdx >= 0 ? rest.slice(0, hashIdx) : rest).trim();
  const fragment = hashIdx >= 0 ? rest.slice(hashIdx) : '';
  if (!body) return 'vmess://' + rest;
  try {
    let b64 = body.replace(/\s+/g, '').replace(/-/g, '+').replace(/_/g, '/');
    const pad = b64.length % 4;
    if (pad) b64 += '='.repeat(4 - pad);
    const bin = atob(b64);
    const bytes = new Uint8Array(bin.length);
    for (let i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
    const obj = JSON.parse(new TextDecoder('utf-8').decode(bytes));
    if (!obj || typeof obj !== 'object' || Array.isArray(obj)) {
      return 'vmess://' + rest;
    }
    const keys = ['allowInsecure', 'allow_insecure', 'allowinsecure', 'skip-cert-verify', 'skipCertVerify', 'Insecure', 'insecure'];
    const isInsecure = keys.some(k => {
      const v = obj[k];
      return v === true || v === 1 || (typeof v === 'string' && /^(true|1)$/i.test(v.trim()));
    });
    if (!isInsecure) return 'vmess://' + rest;
    obj.allowinsecure = true;
    obj.insecure = true;
    const outBytes = new TextEncoder().encode(JSON.stringify(obj));
    let outBin = '';
    const chunk = 0x8000;
    for (let i = 0; i < outBytes.length; i += chunk) {
      outBin += String.fromCharCode(...outBytes.subarray(i, i + chunk));
    }
    return 'vmess://' + btoa(outBin) + fragment;
  } catch {
    return 'vmess://' + rest;
  }
}

function splitConfigs(text) {
  return String(text || '')
    .split('\n')
    .map(l => l.trim())
    .filter(l => l && !l.startsWith('#'))
    .map(normalizeVmessLine);
}

async function handleApi(request, env, path) {
  const auth = await adminAuthOk(request, env);
  if (!auth.ok) return json({ ok: false }, auth.status);

  if (path === '/api/state' && request.method === 'GET') {
    const global = (await env.KASER_KV.get('cfg:global', 'json')) || [];
    const groups = (await env.KASER_KV.get('cfg:groups', 'json')) || {};
    const notice = await getNotice(env, true);
    return json({ ok: true, global, groups, notice, devices: await listDevices(env) });
  }

  if (path === '/api/notice' && request.method === 'POST') {
    let body; try { body = await request.json(); } catch { return json({ ok: false }, 400); }
    let notice = null;
    if (!(body && body.clear === true)) {
      const title = String((body && body.title) || '').trim().slice(0, 80);
      const text = String((body && body.body) || '').trim().slice(0, 400);
      const rawUrl = String((body && body.url) || '').trim().slice(0, 300);
      const url = /^https:\/\/\S+$/i.test(rawUrl) ? rawUrl : '';
      if (!title && !text) return json({ ok: false, error: 'empty_notice' }, 400);
      notice = { id: Date.now(), title, body: text, url, at: new Date().toISOString() };
    }
    if (notice) {
      await env.KASER_KV.put('cfg:notice', JSON.stringify(notice));
    } else {
      await env.KASER_KV.delete('cfg:notice');
    }
    noticeCache = notice;
    noticeCacheAt = Date.now();
    return json({ ok: true, notice });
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
  :root {
    --green:#1ED760; --green-dim:rgba(30,215,96,.14); --green-ink:#052e12;
    --bg:#0B0F14; --card:#131922; --card2:#18202B; --input:#0D1219;
    --line:#25303D; --line2:#324152;
    --txt:#E8EAED; --dim:#94A3B8; --muted:#64748B;
    --red:#FF5C5C; --red-dim:rgba(255,92,92,.14);
    --amber:#F0C94A; --amber-dim:rgba(240,201,74,.14);
    --cyan:#38BDF8; --cyan-dim:rgba(56,189,248,.14);
    --purple:#C084FC; --purple-dim:rgba(192,132,252,.14);
    --radius:14px;
  }
  * { box-sizing: border-box; }
  html, body { margin:0; padding:0; max-width:100%; overflow-x:hidden; background:var(--bg); color:var(--txt); font-family:'Segoe UI',Tahoma,system-ui,-apple-system,sans-serif; -webkit-font-smoothing:antialiased; }
  .wrap { max-width:960px; width:100%; margin:0 auto; padding:16px 14px 104px; overflow-x:hidden; }
  .topbar { display:flex; align-items:center; justify-content:space-between; gap:12px; margin-bottom:14px; flex-wrap:wrap; }
  .brand { min-width:0; }
  .brand h1 { color:var(--green); font-size:22px; margin:0; line-height:1.25; }
  .brand .sub { color:var(--dim); font-size:13px; margin:2px 0 0; }
  .top-actions { display:flex; gap:8px; align-items:center; }
  .sub { color:var(--dim); font-size:13px; }
  .card { background:var(--card); border:1px solid var(--line); border-radius:var(--radius); padding:14px; margin-bottom:12px; max-width:100%; overflow:hidden; }
  .section-title { font-size:15px; font-weight:700; color:var(--txt); margin:0 0 4px; }
  .section-sub { font-size:12px; color:var(--dim); margin:0 0 12px; }

  textarea, input[type=text], input[type=password], input[type=search], input[type=number], select {
    width:100%; min-width:0; background:var(--input); color:var(--txt); border:1px solid var(--line);
    border-radius:10px; padding:9px 11px; font-size:14px; font-family:inherit; outline:none;
    transition: border-color .15s ease, box-shadow .15s ease;
  }
  textarea:focus, input[type=text]:focus, input[type=password]:focus, input[type=search]:focus, input[type=number]:focus, select:focus {
    border-color:var(--green); box-shadow:0 0 0 2px rgba(30,215,96,.15);
  }
  textarea { min-height:92px; direction:ltr; text-align:left; font-family:ui-monospace,SFMono-Regular,Consolas,monospace; font-size:12px; resize:vertical; line-height:1.5; }
  textarea.tall { min-height:200px; }

  button {
    background:var(--green); color:var(--green-ink); border:1px solid transparent; border-radius:10px;
    padding:9px 16px; font-size:13px; font-weight:700; cursor:pointer; font-family:inherit;
    display:inline-flex; align-items:center; justify-content:center; gap:6px; white-space:nowrap;
    transition: opacity .15s ease, background .15s ease, border-color .15s ease;
  }
  button:hover:not(:disabled) { opacity:.92; }
  button:disabled { opacity:.38; cursor:not-allowed; }
  button.ghost { background:transparent; color:var(--green); border-color:var(--green); }
  button.subtle { background:var(--card2); color:var(--txt); border-color:var(--line); }
  button.subtle:hover:not(:disabled) { border-color:var(--line2); }
  button.danger { background:transparent; color:var(--red); border-color:var(--red); }
  button.danger:hover:not(:disabled) { background:var(--red-dim); }
  button.sm { padding:6px 10px; font-size:12px; border-radius:8px; }
  button.icon-btn { padding:6px 8px; font-size:12px; border-radius:8px; min-width:32px; background:var(--card2); color:var(--txt); border:1px solid var(--line); }
  button.icon-btn:hover:not(:disabled) { border-color:var(--line2); background:#202b38; }
  button.icon-btn.danger-icon { color:var(--red); border-color:rgba(255,92,92,.35); background:transparent; }
  button.icon-btn.danger-icon:hover:not(:disabled) { background:var(--red-dim); border-color:var(--red); }

  /* Tabs */
  .tabs { display:flex; gap:8px; margin-bottom:14px; background:var(--card); border:1px solid var(--line); padding:6px; border-radius:14px; }
  .tab {
    flex:1; min-width:0; background:transparent; color:var(--dim); border:1px solid transparent;
    border-radius:10px; padding:10px 12px; font-size:14px; font-weight:700;
  }
  .tab:hover { color:var(--txt); background:rgba(255,255,255,.03); opacity:1; }
  .tab.active { background:var(--green-dim); color:var(--green); border-color:rgba(30,215,96,.35); }
  .tab-badge { font-size:11px; padding:2px 7px; border-radius:999px; background:var(--card2); color:var(--txt); border:1px solid var(--line); font-weight:700; }
  .tab.active .tab-badge { background:rgba(30,215,96,.2); color:var(--green); border-color:rgba(30,215,96,.35); }
  .tab-badge.pending { background:var(--amber-dim); color:var(--amber); border-color:rgba(240,201,74,.4); }

  /* Toolbars & Chips */
  .toolbar { display:flex; gap:10px; align-items:center; flex-wrap:wrap; margin-bottom:12px; }
  .search-box { flex:1 1 220px; min-width:0; }
  .chips { display:flex; gap:6px; flex-wrap:wrap; align-items:center; max-width:100%; }
  .chip {
    background:var(--card2); color:var(--dim); border:1px solid var(--line);
    border-radius:999px; padding:5px 11px; font-size:12px; font-weight:600; cursor:pointer;
    display:inline-flex; align-items:center; gap:5px; max-width:100%;
  }
  .chip:hover { color:var(--txt); border-color:var(--line2); opacity:1; }
  .chip.active { background:var(--green-dim); color:var(--green); border-color:rgba(30,215,96,.45); }
  .chip.warn.active { background:var(--amber-dim); color:var(--amber); border-color:rgba(240,201,74,.5); }
  .chip .cnt { font-size:11px; opacity:.85; }
  .chip-label { min-width:0; overflow:hidden; text-overflow:ellipsis; white-space:nowrap; }

  .row { display:flex; gap:8px; align-items:center; flex-wrap:wrap; min-width:0; }
  .bidi-ltr { direction:ltr; unicode-bidi:isolate; display:inline-block; }

  /* Devices */
  .dev-grid { display:grid; grid-template-columns:1fr; gap:10px; }
  @media (min-width: 760px) { .dev-grid { grid-template-columns:1fr 1fr; } }
  .dev { background:var(--card); border:1px solid var(--line); border-radius:var(--radius); padding:14px; min-width:0; overflow:hidden; display:flex; flex-direction:column; gap:8px; }
  .dev.is-online { border-color:rgba(30,215,96,.38); }
  .dev-head { display:flex; align-items:center; justify-content:space-between; gap:8px; min-width:0; }
  .dev-name { font-weight:700; font-size:15px; min-width:0; overflow:hidden; text-overflow:ellipsis; white-space:nowrap; }
  .dev .id { direction:ltr; text-align:left; font-family:ui-monospace,SFMono-Regular,Consolas,monospace; font-size:11px; color:var(--dim); word-break:break-all; background:var(--input); border:1px solid var(--line); border-radius:8px; padding:6px 8px; }
  .dev-meta { font-size:12px; color:var(--dim); display:flex; flex-direction:column; gap:4px; min-width:0; }
  .dev-meta-line { display:flex; align-items:center; gap:6px; flex-wrap:wrap; min-width:0; }
  .dev-cfg { color:var(--txt); min-width:0; max-width:100%; overflow:hidden; text-overflow:ellipsis; white-space:nowrap; }
  .usage-line { color:var(--cyan); font-size:12px; font-weight:600; }
  .badge { font-size:11px; font-weight:700; border-radius:999px; padding:2px 9px; white-space:nowrap; flex-shrink:0; }
  .b-wait { background:var(--amber-dim); color:var(--amber); border:1px solid rgba(240,201,74,.35); }
  .b-on { background:var(--green-dim); color:var(--green); border:1px solid rgba(30,215,96,.35); }
  .b-off { background:var(--red-dim); color:var(--red); border:1px solid rgba(255,92,92,.35); }

  /* Configs Quick Add */
  .add-grid { display:grid; grid-template-columns:1fr; gap:10px; }
  @media (min-width: 720px) { .add-grid { grid-template-columns: minmax(0, 1fr) 230px; align-items:start; } }
  .add-side { display:flex; flex-direction:column; gap:8px; min-width:0; }

  /* Config Cards */
  .cfg-list { display:flex; flex-direction:column; gap:8px; }
  .cfg-row {
    background:var(--card); border:1px solid var(--line); border-radius:12px;
    padding:10px 12px; display:grid; grid-template-columns: minmax(0, 1fr) 170px auto;
    gap:10px; align-items:center; min-width:0; max-width:100%; overflow:hidden;
  }
  .cfg-row:hover { border-color:var(--line2); }
  .cfg-main { display:flex; align-items:center; gap:9px; min-width:0; overflow:hidden; }
  .cfg-title-wrap { min-width:0; flex:1; overflow:hidden; }
  .cfg-title { font-size:14px; font-weight:600; color:var(--txt); min-width:0; overflow:hidden; text-overflow:ellipsis; white-space:nowrap; }
  .cfg-sub { font-size:11px; color:var(--muted); direction:ltr; text-align:right; min-width:0; overflow:hidden; text-overflow:ellipsis; white-space:nowrap; margin-top:2px; }
  .proto {
    font-size:10px; font-weight:800; letter-spacing:.4px; padding:3px 7px; border-radius:7px;
    flex-shrink:0; text-transform:uppercase; font-family:ui-monospace,SFMono-Regular,Consolas,monospace;
    border:1px solid transparent;
  }
  .p-vless { background:var(--cyan-dim); color:var(--cyan); border-color:rgba(56,189,248,.35); }
  .p-vmess { background:var(--purple-dim); color:var(--purple); border-color:rgba(192,132,252,.35); }
  .p-trojan { background:var(--amber-dim); color:var(--amber); border-color:rgba(240,201,74,.35); }
  .p-ss, .p-ssr { background:var(--green-dim); color:var(--green); border-color:rgba(30,215,96,.35); }
  .p-ssh { background:var(--red-dim); color:var(--red); border-color:rgba(255,92,92,.35); }
  .p-kaser-ssh { background:rgba(245,158,11,.15); color:#fbbf24; border-color:rgba(245,158,11,.35); }
  .p-other { background:var(--card2); color:var(--dim); border-color:var(--line2); }
  .cfg-group { min-width:0; }
  .cfg-group input { padding:7px 9px; font-size:13px; border-radius:8px; }
  .cfg-actions { display:flex; gap:5px; align-items:center; flex-wrap:nowrap; flex-shrink:0; }

  @media (max-width: 720px) {
    .cfg-row { grid-template-columns: 1fr; gap:8px; }
    .cfg-actions { justify-content:flex-start; flex-wrap:wrap; }
    .cfg-sub { text-align:right; }
  }

  /* Details / Bulk Raw Mode */
  details { margin-top:4px; }
  details.raw-box { background:var(--card); border:1px solid var(--line); border-radius:var(--radius); padding:10px 14px; margin-top:14px; }
  summary { cursor:pointer; color:var(--dim); font-size:13px; font-weight:600; user-select:none; }
  summary:hover { color:var(--txt); }
  details[open] summary { margin-bottom:10px; color:var(--txt); }

  /* Sticky Save Bar */
  .save-bar {
    position:fixed; bottom:0; right:0; left:0; z-index:40;
    background:rgba(11,15,20,.92); backdrop-filter:blur(10px);
    border-top:1px solid var(--line); padding:10px 14px;
  }
  .save-bar-inner { max-width:960px; margin:0 auto; display:flex; align-items:center; justify-content:space-between; gap:10px; flex-wrap:wrap; }
  .dirty-ind { font-size:13px; font-weight:600; color:var(--dim); display:inline-flex; align-items:center; gap:7px; }
  .dirty-ind.dirty { color:var(--amber); }
  .dirty-dot { width:8px; height:8px; border-radius:50%; background:var(--green); display:inline-block; }
  .dirty-ind.dirty .dirty-dot { background:var(--amber); box-shadow:0 0 8px rgba(240,201,74,.7); }

  /* Toast */
  .toast {
    position:fixed; bottom:74px; left:50%; transform:translateX(-50%) translateY(12px);
    z-index:80; background:#1c2633; color:var(--txt); border:1px solid var(--line2);
    border-radius:12px; padding:10px 16px; font-size:13px; font-weight:600;
    box-shadow:0 12px 32px rgba(0,0,0,.45); opacity:0; pointer-events:none;
    transition: opacity .2s ease, transform .2s ease; max-width:calc(100vw - 28px); text-align:center;
  }
  .toast.show { opacity:1; transform:translateX(-50%) translateY(0); }
  .toast.ok { border-color:rgba(30,215,96,.55); color:var(--green); }
  .toast.err { border-color:rgba(255,92,92,.6); color:var(--red); }

  /* Modal */
  .modal-bg {
    position:fixed; inset:0; z-index:70; background:rgba(0,0,0,.68); backdrop-filter:blur(3px);
    display:flex; align-items:center; justify-content:center; padding:14px;
  }
  .modal {
    width:100%; max-width:560px; max-height:calc(100vh - 28px); overflow-y:auto;
    background:var(--card); border:1px solid var(--line2); border-radius:16px; padding:18px;
    box-shadow:0 20px 50px rgba(0,0,0,.55);
  }
  .modal h3 { margin:0 0 12px; font-size:16px; color:var(--green); }
  .modal.wide { max-width:640px; }
  .ssh-grid { display:grid; grid-template-columns:1fr 1fr; gap:10px; }
  .ssh-grid-3 { display:grid; grid-template-columns:2fr 1fr; gap:10px; }
  .ssh-sec { margin:10px 0; padding:12px; border:1px solid var(--line); border-radius:12px; background:rgba(255,255,255,.02); }
  .ssh-sec-title { font-size:12px; font-weight:700; color:var(--amber); margin-bottom:8px; display:flex; align-items:center; justify-content:space-between; gap:8px; }
  .ssh-check { display:inline-flex; align-items:center; gap:8px; font-size:13px; color:var(--txt); cursor:pointer; user-select:none; }
  .ssh-check input[type=checkbox] { width:16px; height:16px; margin:0; accent-color:var(--green); }
  .ssh-btn { background:rgba(245,158,11,.15); color:#fbbf24; border:1px solid rgba(245,158,11,.4); }
  .ssh-btn:hover:not(:disabled) { background:rgba(245,158,11,.24); }
  .tok-chip { padding:3px 8px; border-radius:7px; font-size:11px; font-family:ui-monospace,Consolas,monospace; direction:ltr; background:var(--input); border:1px solid var(--line2); color:var(--cyan); cursor:pointer; }
  .tok-chip:hover { border-color:var(--cyan); background:var(--cyan-dim); }
  .ssh-pw-wrap { position:relative; display:flex; gap:6px; align-items:center; }
  .ssh-pw-wrap input { flex:1; min-width:0; }
  @media (max-width: 560px) {
    .ssh-grid, .ssh-grid-3 { grid-template-columns:1fr; }
  }
  .field { margin-bottom:12px; }
  .field label { display:block; font-size:12px; color:var(--dim); margin-bottom:5px; font-weight:600; }

  .msg { font-size:13px; margin:8px 0; min-height:18px; }
  .ok { color:var(--green); } .err { color:var(--red); }
  .empty { text-align:center; padding:26px 14px; color:var(--dim); font-size:13px; }
  .hidden { display:none !important; }
  .login-card { max-width:420px; margin:48px auto 0; }
  .approve-row { display:flex; gap:8px; align-items:center; }
  .approve-row input { flex:1; min-width:0; }
  .count-hint { font-size:12px; color:var(--dim); }
</style>
</head>
<body>
<div class="wrap">
  <div class="topbar">
    <div class="brand">
      <h1>Kaser VPN</h1>
      <div class="sub">لوحة تحكم الأجهزة والكونفيجات</div>
    </div>
    <div class="top-actions hidden" id="topActions">
      <button class="subtle sm" id="refreshBtn" onclick="refreshState()">↻ تحديث</button>
      <button class="subtle sm" onclick="logout()">خروج</button>
    </div>
  </div>

  <div id="login" class="card login-card">
    <div class="section-title">تسجيل الدخول</div>
    <div class="section-sub">أدخل كلمة سر اللوحة (ADMIN_KEY)</div>
    <input type="password" id="key" placeholder="ADMIN_KEY" onkeydown="if(event.key==='Enter')saveKey()">
    <div class="msg err" id="loginMsg"></div>
    <button onclick="saveKey()" style="width:100%">دخول</button>
  </div>

  <div id="app" class="hidden">
    <nav class="tabs" role="tablist">
      <button class="tab active" id="tabBtnDevices" onclick="switchTab('devices')" role="tab">
        <span>الأجهزة</span>
        <span class="tab-badge" id="tabDevBadge">0/0</span>
        <span class="tab-badge pending hidden" id="tabPendingBadge">0 انتظار</span>
      </button>
      <button class="tab" id="tabBtnConfigs" onclick="switchTab('configs')" role="tab">
        <span>الكونفيجات والمجموعات</span>
        <span class="tab-badge" id="tabCfgBadge">0</span>
      </button>
    </nav>

    <!-- Broadcast Notice Card -->
    <div class="card" id="noticeCard">
      <div class="section-title">إرسال إشعار للمستخدمين</div>
      <div class="section-sub">يصل الإشعار تلقائياً كإشعار نظام لكل الأجهزة المتفعّلة عند فحص التحديث (بدون Firebase).</div>
      <div style="margin-bottom:8px"><input type="text" id="noticeTitle" maxlength="80" placeholder="عنوان الإشعار"></div>
      <div style="margin-bottom:8px"><textarea id="noticeBody" maxlength="400" style="min-height:68px;direction:rtl;text-align:right;font-family:inherit;font-size:14px" placeholder="نص الرسالة"></textarea></div>
      <div style="margin-bottom:10px"><input type="text" id="noticeUrl" maxlength="300" style="direction:ltr;text-align:left" placeholder="رابط اختياري عند الضغط (https://...) — مثال: رابط تليجرام أو تحديث"></div>
      <div class="row">
        <button class="sm" id="sendNoticeBtn" onclick="sendNotice()">إرسال الإشعار</button>
        <button class="danger sm" id="clearNoticeBtn" onclick="clearNotice()">مسح الإشعار الحالي</button>
      </div>
      <div id="noticePreview" style="margin-top:10px;padding:10px 12px;border-radius:10px;background:var(--input);border:1px solid var(--line);font-size:12px;color:var(--dim)">لا يوجد إشعار نشط حالياً.</div>
    </div>

    <!-- Tab 1: Devices -->
    <section id="tabDevices">
      <div class="card" style="padding:12px">
        <div class="toolbar" style="margin-bottom:0">
          <div class="search-box">
            <input type="search" id="devSearch" placeholder="ابحث باسم الجهاز، المعرّف، أو الكونفيج..." oninput="onDevSearch(this.value)">
          </div>
          <div class="chips" id="devFilterChips"></div>
        </div>
      </div>
      <div id="devices"></div>
    </section>

    <!-- Tab 2: Unified Configs & Groups -->
    <section id="tabConfigs" class="hidden">
      <datalist id="gl"></datalist>

      <!-- Quick Add Box -->
      <div class="card">
        <div class="row" style="justify-content:space-between;align-items:flex-start;margin-bottom:4px">
          <div>
            <div class="section-title">إضافة كونفيجات سريعة</div>
            <div class="section-sub" style="margin-bottom:0">الصق رابطاً واحداً أو عدة روابط (سطر لكل رابط)، واختر مجموعة اختيارية ليتم تصنيفها فوراً.</div>
          </div>
          <button type="button" class="ssh-btn sm" onclick="openSshModal(-1)">+ إضافة سيرفر SSH</button>
        </div>
        <div class="add-grid" style="margin-top:10px">
          <textarea id="addLinks" placeholder="vless://...&#10;vmess://...&#10;trojan://..."></textarea>
          <div class="add-side">
            <input type="text" id="addGroup" list="gl" placeholder="المجموعة (اختياري)">
            <div class="chips" id="addGroupChips"></div>
            <button onclick="addConfigs()" style="width:100%">+ إضافة</button>
          </div>
        </div>
      </div>

      <!-- Filter & Search -->
      <div class="card" style="padding:12px">
        <div class="toolbar" style="margin-bottom:8px">
          <div class="search-box">
            <input type="search" id="cfgSearch" placeholder="ابحث باسم الكونفيج أو البروتوكول أو المجموعة..." oninput="onCfgSearch(this.value)">
          </div>
          <span class="count-hint" id="cfgShowingCount"></span>
        </div>
        <div class="chips" id="cfgGroupChips"></div>
      </div>

      <!-- Visual Config List -->
      <div id="cfgList" class="cfg-list"></div>

      <!-- Raw Bulk Mode -->
      <details class="raw-box" id="rawDetails" ontoggle="onRawToggle()">
        <summary>وضع النص الخام (تعديل جماعي)</summary>
        <div class="section-sub">كل سطر يمثّل كونفيج. عند التعديل هنا اضغط «تطبيق النص على القائمة» (أو سيتم تطبيقه تلقائياً عند الحفظ).</div>
        <textarea id="global" class="tall" placeholder="vless://...&#10;vmess://..." oninput="onRawInput()"></textarea>
        <div class="row" style="margin-top:8px;justify-content:space-between">
          <button class="ghost sm" onclick="applyRawToList()">تطبيق النص على القائمة</button>
          <button class="subtle sm" onclick="copyAllRaw()">نسخ الكل</button>
        </div>
      </details>
    </section>
  </div>
</div>

<!-- Sticky Save Bar (shown in Configs tab) -->
<div class="save-bar hidden" id="saveBar">
  <div class="save-bar-inner">
    <div class="dirty-ind" id="dirtyInd">
      <span class="dirty-dot"></span>
      <span id="dirtyText">كل التغييرات محفوظة</span>
    </div>
    <div class="row" style="flex-wrap:nowrap">
      <button class="subtle sm hidden" id="discardBtn" onclick="discardChanges()">تراجع</button>
      <button id="saveAllBtn" onclick="saveAll()">حفظ التغييرات</button>
    </div>
  </div>
</div>

<!-- Edit Config Modal -->
<div class="modal-bg hidden" id="editModal" onclick="if(event.target===this)closeEditModal()">
  <div class="modal">
    <h3>تعديل الكونفيج</h3>
    <div class="field">
      <label for="editName">الاسم الظاهر (يحدّث #fragment أو ps داخل vmess تلقائياً)</label>
      <input type="text" id="editName" placeholder="اسم الكونفيج">
    </div>
    <div class="field">
      <label for="editGroup">المجموعة</label>
      <input type="text" id="editGroup" list="gl" placeholder="بدون مجموعة">
    </div>
    <div class="field">
      <label for="editRaw">الرابط الخام (اختياري لتعديله بالكامل)</label>
      <textarea id="editRaw" style="min-height:110px"></textarea>
    </div>
    <div class="row" style="justify-content:flex-end;margin-top:12px">
      <button class="subtle sm" onclick="closeEditModal()">إلغاء</button>
      <button class="sm" onclick="saveEditModal()">تطبيق التعديل</button>
    </div>
  </div>
</div>

<!-- Add / Edit SSH Server Modal -->
<div class="modal-bg hidden" id="sshModal" onclick="if(event.target===this)closeSshModal()">
  <div class="modal wide">
    <h3 id="sshModalTitle" style="color:#fbbf24">إضافة سيرفر SSH</h3>
    <div class="ssh-grid">
      <div class="field"><label for="sshName">اسم السيرفر (Name)</label><input type="text" id="sshName" placeholder="مثال: ألمانيا SSH"></div>
      <div class="field">
        <label for="sshMode">وضع الاتصال (Mode)</label>
        <select id="sshMode" onchange="updateSshModeUI()">
          <option value="proxy_payload">proxy_payload — بروكسي + بايلود</option>
          <option value="proxy_tls_payload">proxy_tls_payload — بروكسي + بايلود + SNI</option>
          <option value="ssl">ssl — SSL / SNI</option>
          <option value="ssl_payload">ssl_payload — SSL + بايلود</option>
          <option value="direct">direct — مباشر</option>
          <option value="direct_payload" hidden>direct_payload — مباشر + بايلود</option>
        </select>
      </div>
    </div>
    <div class="field"><label for="sshGroup">المجموعة (اختياري)</label><input type="text" id="sshGroup" list="gl" placeholder="بدون مجموعة"></div>
    <div class="field" style="margin-top:-2px"><label class="ssh-check"><input type="checkbox" id="sshAllowCustom" checked><span>السماح بتخصيص الاتصال (Custom SSH)</span></label></div>
    <div class="field"><label for="sshHost">الهوست (Host) *</label><input type="text" id="sshHost" style="direction:ltr;text-align:left" placeholder="ssh.example.com" autocomplete="off"></div>
    <div class="ssh-grid">
      <div class="field"><label for="sshPort">البورت (Port) *</label><input type="number" id="sshPort" min="1" max="65535" value="22" style="direction:ltr;text-align:left"></div>
      <div class="field"><label for="sshSslPort">بورت SSL / TLS (ssl_port — اختياري)</label><input type="number" id="sshSslPort" min="1" max="65535" placeholder="444 أو 443" style="direction:ltr;text-align:left"></div>
    </div>
    <div class="ssh-grid">
      <div class="field"><label for="sshUser">اسم المستخدم (Username) *</label><input type="text" id="sshUser" style="direction:ltr;text-align:left" autocomplete="off"></div>
      <div class="field">
        <label for="sshPass">كلمة المرور (Password)</label>
        <div class="ssh-pw-wrap">
          <input type="password" id="sshPass" style="direction:ltr;text-align:left" autocomplete="new-password">
          <button type="button" class="icon-btn" id="sshPassToggle" onclick="toggleSshPass()">عرض</button>
        </div>
      </div>
    </div>
    <details id="sshPkDetails" class="ssh-sec" style="padding:9px 12px">
      <summary style="font-size:12px;color:var(--dim)">أو استخدام مفتاح خاص (Private Key) بدلاً من كلمة المرور</summary>
      <div class="field" style="margin-top:8px"><label for="sshPrivateKey">المفتاح الخاص (private_key)</label><textarea id="sshPrivateKey" style="min-height:84px" placeholder="-----BEGIN OPENSSH PRIVATE KEY-----"></textarea></div>
      <div class="field" style="margin-bottom:0"><label for="sshPkPass">كلمة مرور المفتاح (اختياري)</label><input type="password" id="sshPkPass" style="direction:ltr;text-align:left" autocomplete="new-password"></div>
    </details>
    <div id="sshProxySection" class="ssh-sec">
      <div class="ssh-sec-title"><span>إعدادات البروكسي (HTTP Proxy)</span><span id="sshProxyHint" style="color:var(--muted);font-weight:400;font-size:11px">اختياري — يمكن للمستخدم إدخاله من التطبيق</span></div>
      <div class="ssh-grid-3">
        <div class="field"><label for="sshProxyHost">هوست البروكسي (proxy_host)</label><input type="text" id="sshProxyHost" style="direction:ltr;text-align:left" placeholder="proxy.example.com" autocomplete="off"></div>
        <div class="field"><label for="sshProxyPort">بورت البروكسي (proxy_port)</label><input type="number" id="sshProxyPort" min="1" max="65535" placeholder="8080" style="direction:ltr;text-align:left"></div>
      </div>
      <div class="ssh-grid" style="margin-bottom:0">
        <div class="field" style="margin-bottom:0"><label for="sshProxyUser">مستخدم البروكسي (اختياري)</label><input type="text" id="sshProxyUser" style="direction:ltr;text-align:left" autocomplete="off"></div>
        <div class="field" style="margin-bottom:0"><label for="sshProxyPass">باسوورد البروكسي (اختياري)</label><input type="password" id="sshProxyPass" style="direction:ltr;text-align:left" autocomplete="new-password"></div>
      </div>
    </div>
    <div id="sshTlsSection" class="ssh-sec">
      <div class="ssh-sec-title"><span>إعدادات TLS / SNI</span></div>
      <div class="ssh-grid">
        <div class="field"><label for="sshSni">SNI Host (اختياري)</label><input type="text" id="sshSni" style="direction:ltr;text-align:left" placeholder="sni.example.com" autocomplete="off"></div>
        <div class="field"><label for="sshAlpn">ALPN (مفصول بفاصلة، اختياري)</label><input type="text" id="sshAlpn" style="direction:ltr;text-align:left" placeholder="http/1.1,h2" autocomplete="off"></div>
      </div>
      <label class="ssh-check"><input type="checkbox" id="sshAllowInsecure"><span>السماح بشهادة غير موثوقة (allow_insecure)</span></label>
    </div>
    <div id="sshPayloadSection" class="ssh-sec">
      <div class="ssh-sec-title"><span>البايلود (Payload)</span><span style="color:var(--muted);font-weight:400;font-size:11px">يدعم رموز NetMod / HTTP Injector</span></div>
      <div class="chips" style="margin-bottom:8px">
        <button type="button" class="tok-chip" onclick="insertSshToken('[crlf]')">[crlf]</button>
        <button type="button" class="tok-chip" onclick="insertSshToken('[host]')">[host]</button>
        <button type="button" class="tok-chip" onclick="insertSshToken('[split]')">[split]</button>
        <button type="button" class="tok-chip" onclick="insertSshToken('[host_port]')">[host_port]</button>
        <button type="button" class="tok-chip" onclick="insertSshToken('[protocol]')">[protocol]</button>
        <button type="button" class="tok-chip" onclick="insertSshToken('[delay_split]')">[delay_split]</button>
        <button type="button" class="tok-chip" onclick="insertSshToken('[ua]')">[ua]</button>
        <button type="button" class="tok-chip" onclick="insertSshToken('[port]')">[port]</button>
        <button type="button" class="tok-chip" onclick="insertSshToken('[lf]')">[lf]</button>
        <button type="button" class="tok-chip" onclick="insertSshToken('[cr]')">[cr]</button>
      </div>
      <textarea id="sshPayload" style="min-height:92px" placeholder="CONNECT [host_port] [protocol][crlf]Host: [host_port][crlf][crlf]"></textarea>
    </div>
    <div class="msg err" id="sshFormMsg" style="margin:6px 0 0"></div>
    <div class="row" style="justify-content:space-between;margin-top:12px">
      <span class="count-hint" id="sshModeHint">سيُحفظ بصيغة kaser-ssh:// داخل /sub</span>
      <div class="row" style="gap:8px">
        <button type="button" class="subtle sm" onclick="closeSshModal()">إلغاء</button>
        <button type="button" class="sm" id="sshSaveBtn" onclick="saveSshModal()">إضافة / حفظ السيرفر</button>
      </div>
    </div>
  </div>
</div>

<div class="toast" id="toast"></div>

<script>
let KEY = localStorage.getItem('kaser_admin_key') || '';
let activeTab = 'devices';
try { activeTab = sessionStorage.getItem('kaser_admin_tab') || 'devices'; } catch (_) {}

let stateDevices = [];
let stateConfigs = [];
let stateGroups = {};
let stateNotice = null;
let serverSnapshot = { configs: [], groups: {} };
let devFilter = 'all';
let devQuery = '';
let cfgGroupFilter = '__ALL__';
let cfgQuery = '';
let dirty = false;
let rawDirty = false;
let editingIdx = -1;
let sshEditingIdx = -1;
let toastTimer = null;

if (KEY) { document.getElementById('key').value = KEY; loadState(); }

window.addEventListener('beforeunload', function(e) {
  if (dirty) { e.preventDefault(); e.returnValue = ''; }
});

function showToast(text, kind) {
  const el = document.getElementById('toast');
  if (!el) return;
  el.textContent = text;
  el.className = 'toast show' + (kind ? ' ' + kind : '');
  if (toastTimer) clearTimeout(toastTimer);
  toastTimer = setTimeout(function() { el.classList.remove('show'); }, 2600);
}

function saveKey() {
  KEY = document.getElementById('key').value.trim();
  if (!KEY) return;
  localStorage.setItem('kaser_admin_key', KEY);
  document.getElementById('loginMsg').textContent = '';
  loadState();
}

function logout() {
  if (dirty && !confirm('يوجد تغييرات غير محفوظة. متأكد من الخروج؟')) return;
  localStorage.removeItem('kaser_admin_key');
  KEY = '';
  dirty = false;
  rawDirty = false;
  document.getElementById('key').value = '';
  document.getElementById('app').classList.add('hidden');
  document.getElementById('topActions').classList.add('hidden');
  document.getElementById('saveBar').classList.add('hidden');
  document.getElementById('login').classList.remove('hidden');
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
    document.getElementById('topActions').classList.add('hidden');
    document.getElementById('saveBar').classList.add('hidden');
    throw new Error('unauthorized');
  }
  if (r.status === 429) {
    document.getElementById('loginMsg').textContent = 'محاولات كتير غلط — استنى شوية وجرب تاني';
    showToast('محاولات كتير — استنى شوية وجرب تاني', 'err');
    throw new Error('locked');
  }
  const data = await r.json();
  if (!r.ok || (data && data.ok === false)) {
    throw new Error((data && data.error) || ('HTTP ' + r.status));
  }
  return data;
}

function switchTab(tab) {
  activeTab = tab === 'configs' ? 'configs' : 'devices';
  try { sessionStorage.setItem('kaser_admin_tab', activeTab); } catch (_) {}
  document.getElementById('tabBtnDevices').classList.toggle('active', activeTab === 'devices');
  document.getElementById('tabBtnConfigs').classList.toggle('active', activeTab === 'configs');
  document.getElementById('tabDevices').classList.toggle('hidden', activeTab !== 'devices');
  document.getElementById('tabConfigs').classList.toggle('hidden', activeTab !== 'configs');
  document.getElementById('saveBar').classList.toggle('hidden', activeTab !== 'configs');
}

function setDirty(flag) {
  dirty = !!flag;
  const ind = document.getElementById('dirtyInd');
  const txt = document.getElementById('dirtyText');
  const disc = document.getElementById('discardBtn');
  if (ind) ind.classList.toggle('dirty', dirty);
  if (txt) txt.textContent = dirty ? 'يوجد تغييرات غير محفوظة' : 'كل التغييرات محفوظة';
  if (disc) disc.classList.toggle('hidden', !dirty);
}

async function refreshState() {
  if (dirty && !confirm('يوجد تغييرات غير محفوظة. متأكد من التحديث وفقدانها؟')) return;
  await loadState();
  showToast('تم التحديث ✓', 'ok');
}

async function loadState() {
  try {
    const s = await api('/api/state');
    document.getElementById('login').classList.add('hidden');
    document.getElementById('app').classList.remove('hidden');
    document.getElementById('topActions').classList.remove('hidden');

    stateDevices = Array.isArray(s.devices) ? s.devices : [];
    stateNotice = s.notice || null;
    renderNotice();
    const rawGlobal = Array.isArray(s.global) ? s.global.map(l => String(l).trim()).filter(Boolean) : [];
    const rawGroups = (s.groups && typeof s.groups === 'object') ? s.groups : {};

    stateConfigs = rawGlobal.slice();
    stateGroups = {};
    for (const line of stateConfigs) {
      const meta = parseConfigMeta(line);
      const grp = rawGroups[meta.name] || rawGroups[line] || '';
      if (grp && String(grp).trim()) {
        stateGroups[meta.name] = String(grp).trim();
      }
    }
    serverSnapshot = { configs: stateConfigs.slice(), groups: Object.assign({}, stateGroups) };
    rawDirty = false;
    setDirty(false);
    syncRawTextarea();
    renderDevices();
    renderConfigsUI();
    switchTab(activeTab);
  } catch (e) { /* الرسالة ظهرت */ }
}

function renderNotice() {
  const el = document.getElementById('noticePreview');
  const clearBtn = document.getElementById('clearNoticeBtn');
  if (!el) return;
  if (!stateNotice || (!stateNotice.title && !stateNotice.body)) {
    el.innerHTML = 'لا يوجد إشعار نشط حالياً.';
    if (clearBtn) clearBtn.disabled = true;
    return;
  }
  if (clearBtn) clearBtn.disabled = false;
  const at = stateNotice.at ? new Date(stateNotice.at).toLocaleString('ar-EG') : '';
  el.innerHTML = '<div style="color:var(--green);font-weight:700;margin-bottom:4px">الإشعار النشط حالياً' + (at ? ' · <span style="color:var(--muted);font-weight:400">' + esc(at) + '</span>' : '') + '</div>' +
    (stateNotice.title ? '<div style="color:var(--txt);font-weight:700;font-size:13px">' + esc(stateNotice.title) + '</div>' : '') +
    (stateNotice.body ? '<div style="color:var(--dim);margin-top:2px;white-space:pre-wrap">' + esc(stateNotice.body) + '</div>' : '') +
    (stateNotice.url ? '<div class="bidi-ltr" style="color:var(--cyan);margin-top:4px;word-break:break-all">' + esc(stateNotice.url) + '</div>' : '');
}
async function sendNotice() {
  const title = document.getElementById('noticeTitle').value.trim();
  const body = document.getElementById('noticeBody').value.trim();
  const url = document.getElementById('noticeUrl').value.trim();
  if (!title && !body) { showToast('اكتب عنوان أو نص الإشعار الأول', 'err'); return; }
  if (url && !/^https:\\/\\/\\S+$/i.test(url)) { showToast('الرابط يجب أن يبدأ بـ https://', 'err'); return; }
  const btn = document.getElementById('sendNoticeBtn');
  btn.disabled = true;
  try {
    const res = await api('/api/notice', 'POST', { title: title, body: body, url: url });
    stateNotice = res.notice || null;
    document.getElementById('noticeTitle').value = '';
    document.getElementById('noticeBody').value = '';
    document.getElementById('noticeUrl').value = '';
    renderNotice();
    showToast('تم إرسال الإشعار ✓', 'ok');
  } catch (e) { showToast('فشل إرسال الإشعار', 'err'); }
  finally { btn.disabled = false; }
}
async function clearNotice() {
  if (!confirm('متأكد من مسح الإشعار الحالي؟')) return;
  try {
    await api('/api/notice', 'POST', { clear: true });
    stateNotice = null;
    renderNotice();
    showToast('تم مسح الإشعار ✓', 'ok');
  } catch (e) { showToast('فشل مسح الإشعار', 'err'); }
}

function esc(s) {
  return String(s == null ? '' : s).replace(/[&<>"]/g, function(c) {
    return ({ '&':'&amp;', '<':'&lt;', '>':'&gt;', '"':'&quot;' })[c];
  });
}

function fmtBytes(b) {
  const n = Number(b) || 0;
  if (n < 1024) return n + ' B';
  const u = ['KB', 'MB', 'GB', 'TB'];
  let v = n / 1024, i = 0;
  while (v >= 1024 && i < u.length - 1) { v /= 1024; i++; }
  return (v >= 100 ? Math.round(v) : v.toFixed(1)) + ' ' + u[i];
}

function isDevOnline(d) {
  const lastSeenMs = d.lastSeenAt ? Date.parse(d.lastSeenAt) : 0;
  return !!(d.lastSession && d.lastSession.active && lastSeenMs && (Date.now() - lastSeenMs) <= 20 * 60 * 1000);
}

function isDevPending(d) {
  return !d.enabled && !d.name && !d.approvedAt;
}

function onDevSearch(v) {
  devQuery = String(v || '').trim().toLowerCase();
  renderDevices();
}

function setDevFilter(f) {
  devFilter = f;
  renderDevices();
}

function renderDevices() {
  const devs = stateDevices || [];
  const onlineCnt = devs.filter(isDevOnline).length;
  const enabledCnt = devs.filter(d => !!d.enabled).length;
  const pendingCnt = devs.filter(isDevPending).length;

  const badge = document.getElementById('tabDevBadge');
  badge.textContent = onlineCnt + '/' + devs.length;
  badge.title = 'متصل الآن: ' + onlineCnt + ' · مفعّل: ' + enabledCnt + ' · الإجمالي: ' + devs.length;

  const pBadge = document.getElementById('tabPendingBadge');
  if (pendingCnt > 0) {
    pBadge.textContent = pendingCnt + ' انتظار';
    pBadge.classList.remove('hidden');
  } else {
    pBadge.classList.add('hidden');
  }

  const chips = [
    { id: 'all', label: 'الكل', count: devs.length, cls: '' },
    { id: 'online', label: 'متصل الآن', count: onlineCnt, cls: '' },
    { id: 'enabled', label: 'متفعّل', count: enabledCnt, cls: '' },
    { id: 'pending', label: 'في الانتظار', count: pendingCnt, cls: pendingCnt > 0 ? 'warn' : '' }
  ];
  document.getElementById('devFilterChips').innerHTML = chips.map(c =>
    '<button type="button" class="chip ' + c.cls + (devFilter === c.id ? ' active' : '') +
    '" onclick="setDevFilter(\\'' + c.id + '\\')">' +
    '<span>' + c.label + '</span><span class="cnt">(' + c.count + ')</span></button>'
  ).join('');

  const filtered = devs.filter(d => {
    if (devFilter === 'online' && !isDevOnline(d)) return false;
    if (devFilter === 'enabled' && !d.enabled) return false;
    if (devFilter === 'pending' && !isDevPending(d)) return false;
    if (devQuery) {
      const hay = [d.name || '', d.id || '', (d.lastSession && d.lastSession.config) || ''].join(' ').toLowerCase();
      if (!hay.includes(devQuery)) return false;
    }
    return true;
  });

  const el = document.getElementById('devices');
  if (!devs.length) {
    el.innerHTML = '<div class="card empty">مفيش أجهزة لسه. أول ما حد يفتح التطبيق، المعرّف بتاعه هيظهر هنا.</div>';
    return;
  }
  if (!filtered.length) {
    el.innerHTML = '<div class="card empty">لا توجد أجهزة مطابقة للبحث أو الفلتر الحالي.</div>';
    return;
  }

  el.innerHTML = '<div class="dev-grid">' + filtered.map(d => {
    const online = isDevOnline(d);
    const lastSeenMs = d.lastSeenAt ? Date.parse(d.lastSeenAt) : 0;
    const badgeHtml = d.enabled ? '<span class="badge b-on">متفعّل</span>'
      : (d.name || d.approvedAt ? '<span class="badge b-off">موقوف</span>' : '<span class="badge b-wait">في الانتظار</span>');
    const statusHtml = online
      ? '<span style="color:var(--green);font-weight:700">● متصل الآن</span>'
      : (lastSeenMs ? '<span style="color:var(--dim)">○ غير متصل</span>' : '');
    const cfgNameStr = d.lastSession && d.lastSession.config ? String(d.lastSession.config) : '';
    const cfgHtml = cfgNameStr
      ? '<span class="dev-cfg" title="' + esc(cfgNameStr) + '">· ' + esc(cfgNameStr) + '</span>'
      : '';
    const down = (d.usage && d.usage.down) || 0;
    const up = (d.usage && d.usage.up) || 0;
    const metaLines = [];
    if (statusHtml || cfgHtml) metaLines.push('<div class="dev-meta-line">' + statusHtml + cfgHtml + '</div>');
    if (d.usage || d.lastSession) {
      metaLines.push('<div class="usage-line"><span dir="ltr" style="unicode-bidi:isolate;display:inline-block">↓ ' + fmtBytes(down) + ' · ↑ ' + fmtBytes(up) + '</span></div>');
    }
    const metaHtml = metaLines.length ? '<div class="dev-meta">' + metaLines.join('') + '</div>' : '';
    const approve = d.enabled ? '' :
      '<div class="approve-row"><input type="text" id="nm-' + esc(d.id) + '" placeholder="اسم صاحب الجهاز (مثال: ماما)">' +
      '<button class="sm" onclick="approve(\\'' + esc(d.id) + '\\')">تفعيل</button></div>';
    const manage = d.enabled ?
      '<div class="row">' +
      '<button class="ghost sm" onclick="toggleDev(\\'' + esc(d.id) + '\\', false)">إيقاف مؤقت</button>' +
      '<button class="danger sm" onclick="delDev(\\'' + esc(d.id) + '\\')">حذف</button></div>'
      : (d.name || d.approvedAt ? '<div class="row">' +
      '<button class="ghost sm" onclick="toggleDev(\\'' + esc(d.id) + '\\', true)">تشغيل تاني</button>' +
      '<button class="danger sm" onclick="delDev(\\'' + esc(d.id) + '\\')">حذف</button></div>' : '');
    const extra = '<details><summary>كونفيجات إضافية للجهاز ده بس (اختياري)</summary>' +
      '<textarea id="cf-' + esc(d.id) + '" placeholder="سطر لكل كونفيج">' + esc((d.configs || []).join('\\n')) + '</textarea>' +
      '<div class="row" style="margin-top:6px"><button class="ghost sm" onclick="saveDevConfigs(\\'' + esc(d.id) + '\\')">حفظ الإضافية</button></div></details>';
    return '<div class="dev' + (online ? ' is-online' : '') + '">' +
      '<div class="dev-head"><div class="dev-name" title="' + esc(d.name || 'بدون اسم') + '">' + esc(d.name || 'بدون اسم') + '</div>' + badgeHtml + '</div>' +
      '<div class="id">' + esc(d.id) + '</div>' + metaHtml + approve + manage + extra + '</div>';
  }).join('') + '</div>';
}

async function approve(id) {
  const input = document.getElementById('nm-' + id);
  const name = input ? input.value.trim() : '';
  if (!name) { showToast('اكتب اسم صاحب الجهاز الأول', 'err'); return; }
  try {
    await api('/api/device/approve', 'POST', { id, name });
    showToast('تم تفعيل الجهاز ✓', 'ok');
    await loadState();
  } catch (e) { showToast('فشل تفعيل الجهاز', 'err'); }
}
async function toggleDev(id, on) {
  try {
    await api(on ? '/api/device/enable' : '/api/device/disable', 'POST', { id });
    showToast(on ? 'تم تشغيل الجهاز ✓' : 'تم إيقاف الجهاز مؤقتاً', 'ok');
    await loadState();
  } catch (e) { showToast('تعذر تحديث حالة الجهاز', 'err'); }
}
async function delDev(id) {
  if (!confirm('متأكد إنك عايز تحذف الجهاز ده؟')) return;
  try {
    await api('/api/device/delete', 'POST', { id });
    showToast('تم حذف الجهاز ✓', 'ok');
    await loadState();
  } catch (e) { showToast('تعذر حذف الجهاز', 'err'); }
}
async function saveDevConfigs(id) {
  try {
    await api('/api/device/configs', 'POST', { id, configs: document.getElementById('cf-' + id).value });
    showToast('تم حفظ الكونفيجات الإضافية ✓', 'ok');
    await loadState();
  } catch (e) { showToast('فشل حفظ الكونفيجات الإضافية', 'err'); }
}

/* ---------------- تحليل وتعديل أسماء الكونفيجات ---------------- */

function b64DecodeUtf8(input) {
  let b64 = String(input || '').trim().replace(/\\s+/g, '').replace(/-/g, '+').replace(/_/g, '/');
  if (!b64) return '';
  const pad = b64.length % 4;
  if (pad) b64 += '='.repeat(4 - pad);
  const bin = atob(b64);
  const bytes = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
  if (typeof TextDecoder !== 'undefined') {
    return new TextDecoder('utf-8').decode(bytes);
  }
  let pct = '';
  for (let i = 0; i < bytes.length; i++) pct += '%' + bytes[i].toString(16).padStart(2, '0');
  return decodeURIComponent(pct);
}

function b64EncodeUtf8(str) {
  let bytes;
  if (typeof TextEncoder !== 'undefined') {
    bytes = new TextEncoder().encode(String(str));
  } else {
    const utf8 = unescape(encodeURIComponent(String(str)));
    bytes = new Uint8Array(utf8.length);
    for (let i = 0; i < utf8.length; i++) bytes[i] = utf8.charCodeAt(i);
  }
  let bin = '';
  for (let i = 0; i < bytes.length; i++) bin += String.fromCharCode(bytes[i]);
  return btoa(bin);
}

function extractHostPort(uri) {
  try {
    const noHash = String(uri || '').split('#')[0];
    const schemeEnd = noHash.indexOf('://');
    const rest = schemeEnd >= 0 ? noHash.slice(schemeEnd + 3) : noHash;
    const beforeQ = rest.split(/[/?]/)[0];
    const at = beforeQ.lastIndexOf('@');
    const hp = at >= 0 ? beforeQ.slice(at + 1) : beforeQ;
    return hp.trim();
  } catch (e) {
    return '';
  }
}

function parseConfigMeta(line) {
  const raw = String(line || '').trim();
  const pm = raw.match(/^([a-zA-Z][a-zA-Z0-9+.-]*):\\/\\//);
  const protocol = pm ? pm[1].toUpperCase() : 'CONFIG';
  let name = '';
  let endpoint = '';
  let isVmess = false;

  if (protocol === 'KASER-SSH') {
    const body = raw.slice(12).split('#')[0].trim();
    try {
      const obj = body.startsWith('{') ? JSON.parse(body) : JSON.parse(b64DecodeUtf8(body));
      if (obj && typeof obj === 'object') {
        if (obj.host) endpoint = String(obj.host) + (obj.port ? ':' + String(obj.port) : '');
        if (obj.name && String(obj.name).trim()) name = String(obj.name).trim();
        else if (endpoint) name = endpoint;
        if (obj.mode) endpoint = (endpoint ? endpoint + ' · ' : '') + String(obj.mode);
      }
    } catch (e) {
      /* fallback below */
    }
    if (!name) name = endpoint || 'kaser-ssh';
  } else if (protocol === 'VMESS') {
    isVmess = true;
    const body = raw.slice(8).split('#')[0].trim();
    try {
      const obj = JSON.parse(b64DecodeUtf8(body));
      if (obj && typeof obj === 'object') {
        if (obj.add) endpoint = String(obj.add) + (obj.port ? ':' + String(obj.port) : '');
        if (obj.ps && String(obj.ps).trim()) name = String(obj.ps).trim();
        else if (endpoint) name = endpoint;
      }
    } catch (e) {
      /* fallback below */
    }
    if (!name) {
      const h = raw.lastIndexOf('#');
      if (h > 8 && h < raw.length - 1) {
        try { name = decodeURIComponent(raw.slice(h + 1)).trim(); } catch (e) { name = raw.slice(h + 1).trim(); }
      }
    }
    if (!name) name = endpoint || 'vmess';
  } else {
    endpoint = extractHostPort(raw);
    const h = raw.lastIndexOf('#');
    if (h >= 0 && h < raw.length - 1) {
      const frag = raw.slice(h + 1);
      try { name = decodeURIComponent(frag).trim(); } catch (e) { name = frag.trim(); }
    }
    if (!name) name = endpoint || raw;
  }

  return { protocol: protocol, name: name, endpoint: endpoint, raw: raw, isVmess: isVmess };
}

function updateConfigName(line, newName) {
  const raw = String(line || '').trim();
  const clean = String(newName || '').trim();
  if (/^kaser-ssh:\\/\\//i.test(raw)) {
    const hashIdx = raw.indexOf('#');
    const body = (hashIdx >= 0 ? raw.slice(12, hashIdx) : raw.slice(12)).trim();
    try {
      const obj = body.startsWith('{') ? JSON.parse(body) : JSON.parse(b64DecodeUtf8(body));
      if (obj && typeof obj === 'object') {
        obj.name = clean;
        return 'kaser-ssh://' + b64EncodeUtf8(JSON.stringify(obj)).replace(/\\+/g, '-').replace(/\\//g, '_').replace(/=+$/, '');
      }
    } catch (e) {
      /* fallback to fragment update */
    }
  }
  if (/^vmess:\\/\\//i.test(raw)) {
    const hashIdx = raw.indexOf('#');
    const body = (hashIdx >= 0 ? raw.slice(8, hashIdx) : raw.slice(8)).trim();
    try {
      const obj = JSON.parse(b64DecodeUtf8(body));
      if (obj && typeof obj === 'object') {
        obj.ps = clean;
        return 'vmess://' + b64EncodeUtf8(JSON.stringify(obj));
      }
    } catch (e) {
      /* fallback to fragment update */
    }
  }
  const h = raw.lastIndexOf('#');
  const base = h >= 0 ? raw.slice(0, h) : raw;
  return clean ? (base + '#' + encodeURIComponent(clean)) : base;
}

function protoClass(proto) {
  const p = String(proto || '').toUpperCase();
  if (p === 'VLESS') return 'p-vless';
  if (p === 'VMESS') return 'p-vmess';
  if (p === 'TROJAN') return 'p-trojan';
  if (p === 'SS' || p === 'SHADOWSOCKS') return 'p-ss';
  if (p === 'SSR') return 'p-ssr';
  if (p === 'SSH') return 'p-ssh';
  if (p === 'KASER-SSH') return 'p-kaser-ssh';
  return 'p-other';
}

function getKnownGroups() {
  const set = new Set();
  for (const line of stateConfigs) {
    const g = (stateGroups[parseConfigMeta(line).name] || '').trim();
    if (g) set.add(g);
  }
  return [...set].sort(function(a, b) { return a.localeCompare(b, 'ar'); });
}

function syncRawTextarea() {
  const ta = document.getElementById('global');
  if (ta) ta.value = stateConfigs.join('\\n');
  rawDirty = false;
}

function onRawToggle() {
  const det = document.getElementById('rawDetails');
  if (det && det.open && !rawDirty) syncRawTextarea();
}

function onRawInput() {
  rawDirty = true;
  setDirty(true);
}

function applyRawToList(silent) {
  const ta = document.getElementById('global');
  if (!ta) return;
  const oldGroups = Object.assign({}, stateGroups);
  const lines = ta.value.split('\\n').map(l => l.trim()).filter(l => l && !l.startsWith('#'));
  stateConfigs = lines;
  const nextGroups = {};
  for (const line of stateConfigs) {
    const m = parseConfigMeta(line);
    const g = oldGroups[m.name] || oldGroups[line] || '';
    if (g) nextGroups[m.name] = g;
  }
  stateGroups = nextGroups;
  rawDirty = false;
  setDirty(true);
  renderConfigsUI();
  if (!silent) showToast('تم تطبيق النص الخام (' + lines.length + ' كونفيج)', 'ok');
}

function onCfgSearch(v) {
  cfgQuery = String(v || '').trim().toLowerCase();
  renderConfigListOnly();
}

function setCfgGroupFilter(g) {
  cfgGroupFilter = g;
  renderConfigsUI();
}

function pickAddGroup(g) {
  const inp = document.getElementById('addGroup');
  if (!inp) return;
  inp.value = (inp.value.trim() === g) ? '' : g;
  renderGroupSuggestions();
}

function addConfigs() {
  if (rawDirty) applyRawToList(true);
  const ta = document.getElementById('addLinks');
  const grpInp = document.getElementById('addGroup');
  const grp = grpInp ? grpInp.value.trim().slice(0, 60) : '';
  const lines = String(ta.value || '').split('\\n').map(l => l.trim()).filter(l => l && !l.startsWith('#'));
  if (!lines.length) { showToast('الصق رابط كونفيج واحد على الأقل', 'err'); return; }
  const existing = new Set(stateConfigs);
  let added = 0, skipped = 0;
  for (const line of lines) {
    if (existing.has(line)) { skipped++; continue; }
    existing.add(line);
    stateConfigs.push(line);
    if (grp) {
      const m = parseConfigMeta(line);
      stateGroups[m.name] = grp;
    }
    added++;
  }
  if (added > 0) {
    ta.value = '';
    setDirty(true);
    syncRawTextarea();
    renderConfigsUI();
    showToast('تمت إضافة ' + added + (skipped ? ' (تم تخطي ' + skipped + ' مكرر)' : '') + ' — اضغط حفظ التغييرات', 'ok');
  } else {
    showToast('كل الروابط مضافة مسبقاً (' + skipped + ' مكرر)', 'err');
  }
}

function renderGroupSuggestions() {
  const known = getKnownGroups();
  document.getElementById('gl').innerHTML = known.map(g => '<option value="' + esc(g) + '">').join('');
  const addGrpVal = (document.getElementById('addGroup').value || '').trim();
  const addBox = document.getElementById('addGroupChips');
  addBox.innerHTML = known.map(g =>
    '<button type="button" class="chip' + (addGrpVal === g ? ' active' : '') +
    '" data-pick-group="' + esc(g) + '"><span class="chip-label">' + esc(g) + '</span></button>'
  ).join('');
  addBox.querySelectorAll('[data-pick-group]').forEach(btn => {
    btn.addEventListener('click', function() { pickAddGroup(btn.getAttribute('data-pick-group')); });
  });
}

function renderConfigsUI() {
  document.getElementById('tabCfgBadge').textContent = String(stateConfigs.length);
  renderGroupSuggestions();

  const counts = {};
  let ungrouped = 0;
  for (const line of stateConfigs) {
    const g = (stateGroups[parseConfigMeta(line).name] || '').trim();
    if (!g) ungrouped++;
    else counts[g] = (counts[g] || 0) + 1;
  }
  const known = Object.keys(counts).sort(function(a, b) { return a.localeCompare(b, 'ar'); });
  if (cfgGroupFilter !== '__ALL__' && cfgGroupFilter !== '__NONE__' && !counts[cfgGroupFilter]) {
    cfgGroupFilter = '__ALL__';
  }

  const chipParts = [
    { key: '__ALL__', label: 'الكل', cnt: stateConfigs.length },
    { key: '__NONE__', label: 'بدون مجموعة', cnt: ungrouped }
  ].concat(known.map(g => ({ key: g, label: g, cnt: counts[g] })));

  const filterEl = document.getElementById('cfgGroupChips');
  filterEl.innerHTML = chipParts.map(c =>
    '<button type="button" class="chip' + (cfgGroupFilter === c.key ? ' active' : '') +
    '" data-filter-group="' + esc(c.key) + '"><span class="chip-label">' + esc(c.label) +
    '</span><span class="cnt">(' + c.cnt + ')</span></button>'
  ).join('');
  filterEl.querySelectorAll('[data-filter-group]').forEach(btn => {
    btn.addEventListener('click', function() { setCfgGroupFilter(btn.getAttribute('data-filter-group')); });
  });

  renderConfigListOnly();
}

function renderConfigListOnly() {
  const listEl = document.getElementById('cfgList');
  const metas = stateConfigs.map((line, idx) => {
    const meta = parseConfigMeta(line);
    const group = (stateGroups[meta.name] || '').trim();
    return { idx: idx, line: line, meta: meta, group: group };
  });

  const filtered = metas.filter(item => {
    if (cfgGroupFilter === '__NONE__' && item.group) return false;
    if (cfgGroupFilter !== '__ALL__' && cfgGroupFilter !== '__NONE__' && item.group !== cfgGroupFilter) return false;
    if (cfgQuery) {
      const hay = (item.meta.name + ' ' + item.meta.protocol + ' ' + item.group + ' ' + item.meta.endpoint).toLowerCase();
      if (!hay.includes(cfgQuery)) return false;
    }
    return true;
  });

  const countEl = document.getElementById('cfgShowingCount');
  countEl.textContent = filtered.length === metas.length
    ? (metas.length + ' كونفيج')
    : ('عرض ' + filtered.length + ' من ' + metas.length);

  if (!metas.length) {
    listEl.innerHTML = '<div class="card empty">مفيش كونفيجات لسه. الصق روابطك في مربع «إضافة كونفيجات سريعة» فوق.</div>';
    return;
  }
  if (!filtered.length) {
    listEl.innerHTML = '<div class="card empty">لا توجد كونفيجات مطابقة للبحث أو المجموعة المختارة.</div>';
    return;
  }

  listEl.innerHTML = filtered.map(item => {
    const i = item.idx;
    const sub = item.meta.endpoint && item.meta.endpoint !== item.meta.name ? item.meta.endpoint : '';
    return '<div class="cfg-row" data-idx="' + i + '">' +
      '<div class="cfg-main">' +
        '<span class="proto ' + protoClass(item.meta.protocol) + '">' + esc(item.meta.protocol) + '</span>' +
        '<div class="cfg-title-wrap">' +
          '<div class="cfg-title" title="' + esc(item.meta.name) + '">' + esc(item.meta.name) + '</div>' +
          (sub ? '<div class="cfg-sub" title="' + esc(sub) + '">' + esc(sub) + '</div>' : '') +
        '</div>' +
      '</div>' +
      '<div class="cfg-group">' +
        '<input type="text" list="gl" value="' + esc(item.group) + '" placeholder="بدون مجموعة" data-grp-idx="' + i + '">' +
      '</div>' +
      '<div class="cfg-actions">' +
        '<button type="button" class="icon-btn" title="تعديل" data-act="edit" data-idx="' + i + '">تعديل</button>' +
        '<button type="button" class="icon-btn" title="نسخ الرابط" data-act="copy" data-idx="' + i + '">نسخ</button>' +
        '<button type="button" class="icon-btn" title="أعلى" data-act="up" data-idx="' + i + '"' + (i === 0 ? ' disabled' : '') + '>▲</button>' +
        '<button type="button" class="icon-btn" title="أسفل" data-act="down" data-idx="' + i + '"' + (i === stateConfigs.length - 1 ? ' disabled' : '') + '>▼</button>' +
        '<button type="button" class="icon-btn danger-icon" title="حذف" data-act="del" data-idx="' + i + '">حذف</button>' +
      '</div>' +
    '</div>';
  }).join('');

  listEl.querySelectorAll('input[data-grp-idx]').forEach(inp => {
    const idx = parseInt(inp.getAttribute('data-grp-idx'), 10);
    inp.addEventListener('input', function() {
      const name = parseConfigMeta(stateConfigs[idx]).name;
      const val = inp.value.trim().slice(0, 60);
      if (val) stateGroups[name] = val;
      else delete stateGroups[name];
      setDirty(true);
      renderGroupSuggestions();
    });
    inp.addEventListener('change', function() {
      renderConfigsUI();
    });
  });

  listEl.querySelectorAll('button[data-act]').forEach(btn => {
    btn.addEventListener('click', function() {
      const idx = parseInt(btn.getAttribute('data-idx'), 10);
      const act = btn.getAttribute('data-act');
      if (act === 'edit') {
        const line = stateConfigs[idx];
        if (parseConfigMeta(line).protocol === 'KASER-SSH' && decodeKaserSsh(line)) openSshModal(idx);
        else openEditModal(idx);
      }
      else if (act === 'copy') copyConfig(idx);
      else if (act === 'up') moveConfig(idx, -1);
      else if (act === 'down') moveConfig(idx, 1);
      else if (act === 'del') deleteConfig(idx);
    });
  });
}

function copyText(text, okMsg) {
  if (navigator.clipboard && navigator.clipboard.writeText) {
    navigator.clipboard.writeText(text).then(
      function() { showToast(okMsg, 'ok'); },
      function() { fallbackCopy(text, okMsg); }
    );
  } else {
    fallbackCopy(text, okMsg);
  }
}

function fallbackCopy(text, okMsg) {
  const ta = document.createElement('textarea');
  ta.value = text;
  ta.style.position = 'fixed';
  ta.style.opacity = '0';
  document.body.appendChild(ta);
  ta.select();
  try { document.execCommand('copy'); showToast(okMsg, 'ok'); } catch (_) { showToast('تعذر النسخ', 'err'); }
  document.body.removeChild(ta);
}

function copyConfig(idx) {
  const line = stateConfigs[idx];
  if (!line) return;
  copyText(line, 'تم نسخ الرابط ✓');
}

function copyAllRaw() {
  if (rawDirty) applyRawToList(true);
  copyText(stateConfigs.join('\\n'), 'تم نسخ كل الكونفيجات ✓');
}

function moveConfig(idx, dir) {
  const target = idx + dir;
  if (target < 0 || target >= stateConfigs.length) return;
  const tmp = stateConfigs[idx];
  stateConfigs[idx] = stateConfigs[target];
  stateConfigs[target] = tmp;
  setDirty(true);
  syncRawTextarea();
  renderConfigsUI();
}

function deleteConfig(idx) {
  const line = stateConfigs[idx];
  if (!line) return;
  const name = parseConfigMeta(line).name;
  stateConfigs.splice(idx, 1);
  const stillUsed = stateConfigs.some(l => parseConfigMeta(l).name === name);
  if (!stillUsed) delete stateGroups[name];
  setDirty(true);
  syncRawTextarea();
  renderConfigsUI();
  showToast('تم حذف الكونفيج (اضغط حفظ التغييرات للتأكيد)', '');
}

function decodeKaserSsh(line) {
  const raw = String(line || '').trim();
  if (!/^kaser-ssh:\\/\\//i.test(raw)) return null;
  const body = raw.slice(12).split('#')[0].trim();
  if (!body) return null;
  try {
    const obj = body.startsWith('{') ? JSON.parse(body) : JSON.parse(b64DecodeUtf8(body));
    return (obj && typeof obj === 'object' && !Array.isArray(obj)) ? obj : null;
  } catch (e) { return null; }
}

function encodeKaserSsh(obj) {
  const clean = {};
  const setStr = function(k, v) { const s = String(v == null ? '' : v); if (s.length > 0) clean[k] = s; };
  const setTrim = function(k, v) { const s = String(v == null ? '' : v).trim(); if (s.length > 0) clean[k] = s; };
  setTrim('name', obj.name);
  setTrim('host', obj.host);
  clean.port = parseInt(obj.port, 10) || 22;
  const sp = parseInt(obj.ssl_port, 10) || 0;
  if (sp > 0 && sp <= 65535) clean.ssl_port = sp;
  setStr('user', obj.user);
  if (obj.private_key && String(obj.private_key).trim()) {
    clean.private_key = String(obj.private_key);
    setStr('private_key_passphrase', obj.private_key_passphrase);
  } else {
    setStr('pass', obj.pass);
  }
  const mode = String(obj.mode || 'direct').trim().toLowerCase();
  clean.mode = mode;
  const rawAC = obj.allow_custom;
  clean.allow_custom = (rawAC === false || rawAC === 0 || (typeof rawAC === 'string' && /^(false|0|no)$/i.test(rawAC.trim()))) ? false : true;
  const isTls = mode === 'ssl' || mode === 'ssl_payload' || mode === 'proxy_tls_payload' || mode === 'tls_sni' || mode === 'tls_payload';
  if (mode === 'proxy_payload' || isTls) {
    const ph = String(obj.proxy_host || '').trim();
    const pp = parseInt(obj.proxy_port, 10) || 0;
    if (ph) {
      clean.proxy_host = ph;
      if (pp > 0) clean.proxy_port = pp;
      setStr('proxy_user', obj.proxy_user);
      setStr('proxy_pass', obj.proxy_pass);
    }
  }
  if (isTls) {
    setTrim('sni', obj.sni);
    if (Array.isArray(obj.alpn) && obj.alpn.length > 0) {
      const alpn = obj.alpn.map(function(x) { return String(x).trim(); }).filter(Boolean);
      if (alpn.length > 0) clean.alpn = alpn;
    }
    if (obj.allow_insecure === true) clean.allow_insecure = true;
  }
  if (mode === 'direct_payload' || mode === 'proxy_payload' || mode === 'ssl_payload' || mode === 'proxy_tls_payload' || mode === 'tls_payload') {
    setStr('payload', obj.payload);
  }
  const b64url = b64EncodeUtf8(JSON.stringify(clean)).replace(/\\+/g, '-').replace(/\\//g, '_').replace(/=+$/, '');
  return 'kaser-ssh://' + b64url;
}

function updateSshModeUI() {
  const mode = document.getElementById('sshMode').value;
  const showTls = mode === 'ssl' || mode === 'ssl_payload' || mode === 'proxy_tls_payload' || mode === 'tls_sni' || mode === 'tls_payload';
  const showProxy = mode === 'proxy_payload' || showTls;
  const showPayload = mode === 'proxy_payload' || mode === 'proxy_tls_payload' || mode === 'ssl_payload' || mode === 'tls_payload' || mode === 'direct_payload';
  document.getElementById('sshProxySection').classList.toggle('hidden', !showProxy);
  document.getElementById('sshTlsSection').classList.toggle('hidden', !showTls);
  document.getElementById('sshPayloadSection').classList.toggle('hidden', !showPayload);
  const ph = document.getElementById('sshProxyHint');
  if (ph) ph.textContent = 'اختياري — يمكن للمستخدم إدخاله من التطبيق';
}

function toggleSshPass() {
  const inp = document.getElementById('sshPass');
  const btn = document.getElementById('sshPassToggle');
  const show = inp.type === 'password';
  inp.type = show ? 'text' : 'password';
  btn.textContent = show ? 'إخفاء' : 'عرض';
}

function insertSshToken(tok) {
  const ta = document.getElementById('sshPayload');
  const s = ta.selectionStart != null ? ta.selectionStart : ta.value.length;
  const e = ta.selectionEnd != null ? ta.selectionEnd : ta.value.length;
  ta.value = ta.value.slice(0, s) + tok + ta.value.slice(e);
  ta.focus();
  ta.selectionStart = ta.selectionEnd = s + tok.length;
}

function openSshModal(idx) {
  sshEditingIdx = idx >= 0 ? idx : -1;
  document.getElementById('sshFormMsg').textContent = '';
  document.getElementById('sshPass').type = 'password';
  document.getElementById('sshPassToggle').textContent = 'عرض';
  const isEdit = sshEditingIdx >= 0;
  document.getElementById('sshModalTitle').textContent = isEdit ? 'تعديل سيرفر SSH' : 'إضافة سيرفر SSH';
  document.getElementById('sshSaveBtn').textContent = isEdit ? 'حفظ التعديلات' : 'إضافة / حفظ السيرفر';
  const obj = isEdit ? (decodeKaserSsh(stateConfigs[sshEditingIdx]) || {}) : {};
  const oldName = isEdit ? parseConfigMeta(stateConfigs[sshEditingIdx]).name : '';
  document.getElementById('sshName').value = obj.name || '';
  const rawMode = String(obj.mode || '').trim().toLowerCase();
  const modeMap = { tls_sni: 'ssl', tls_payload: 'ssl_payload', proxy_ssl_payload: 'proxy_tls_payload' };
  const mappedMode = modeMap[rawMode] || rawMode;
  const modeVal = ['direct','direct_payload','proxy_payload','proxy_tls_payload','ssl','ssl_payload'].includes(mappedMode) ? mappedMode : 'proxy_payload';
  const modeSel = document.getElementById('sshMode');
  const dpOpt = modeSel.querySelector('option[value="direct_payload"]');
  if (dpOpt) dpOpt.hidden = (modeVal !== 'direct_payload');
  modeSel.value = modeVal;
  const rawAllowCustom = obj.allow_custom !== undefined ? obj.allow_custom : obj.allowCustom;
  const allowCustomVal = (rawAllowCustom === false || rawAllowCustom === 0 || (typeof rawAllowCustom === 'string' && /^(false|0|no)$/i.test(rawAllowCustom.trim()))) ? false : true;
  document.getElementById('sshAllowCustom').checked = isEdit ? allowCustomVal : true;
  document.getElementById('sshGroup').value = isEdit ? (stateGroups[oldName] || '') : (document.getElementById('addGroup').value.trim() || '');
  document.getElementById('sshHost').value = obj.host || '';
  document.getElementById('sshPort').value = obj.port != null ? String(obj.port) : ((modeVal === 'ssl' || modeVal === 'ssl_payload') ? '443' : '22');
  const rawSslPort = obj.ssl_port !== undefined ? obj.ssl_port : obj.sslPort;
  document.getElementById('sshSslPort').value = (rawSslPort != null && rawSslPort !== '' && Number(rawSslPort) > 0) ? String(rawSslPort) : '';
  document.getElementById('sshUser').value = obj.user || '';
  document.getElementById('sshPass').value = obj.pass || obj.password || '';
  const pk = obj.private_key || obj.privateKey || '';
  document.getElementById('sshPrivateKey').value = pk;
  document.getElementById('sshPkPass').value = obj.private_key_passphrase || '';
  document.getElementById('sshPkDetails').open = !!String(pk).trim();
  document.getElementById('sshProxyHost').value = obj.proxy_host || obj.proxyHost || '';
  document.getElementById('sshProxyPort').value = (obj.proxy_port || obj.proxyPort) ? String(obj.proxy_port || obj.proxyPort) : '';
  document.getElementById('sshProxyUser').value = obj.proxy_user || obj.proxyUser || '';
  document.getElementById('sshProxyPass').value = obj.proxy_pass || obj.proxyPass || '';
  document.getElementById('sshSni').value = obj.sni || '';
  const alpnStr = Array.isArray(obj.alpn) ? obj.alpn.join(', ') : (obj.alpn ? String(obj.alpn) : '');
  document.getElementById('sshAlpn').value = alpnStr;
  document.getElementById('sshAllowInsecure').checked = !!(obj.allow_insecure || obj.allowInsecure || obj.insecure);
  document.getElementById('sshPayload').value = obj.payload || '';
  updateSshModeUI();
  document.getElementById('sshModal').classList.remove('hidden');
}

function closeSshModal() {
  sshEditingIdx = -1;
  document.getElementById('sshModal').classList.add('hidden');
}

async function saveSshModal() {
  if (rawDirty) applyRawToList(true);
  const msgEl = document.getElementById('sshFormMsg');
  msgEl.textContent = '';
  const name = document.getElementById('sshName').value.trim();
  const mode = document.getElementById('sshMode').value;
  const host = document.getElementById('sshHost').value.trim();
  const port = parseInt(document.getElementById('sshPort').value, 10);
  const sslPortRaw = document.getElementById('sshSslPort').value.trim();
  const sslPort = sslPortRaw ? Number(sslPortRaw) : 0;
  const user = document.getElementById('sshUser').value;
  const pass = document.getElementById('sshPass').value;
  const privateKey = document.getElementById('sshPrivateKey').value;
  const pkPass = document.getElementById('sshPkPass').value;
  const proxyHost = document.getElementById('sshProxyHost').value.trim();
  const proxyPortRaw = document.getElementById('sshProxyPort').value.trim();
  const proxyPort = proxyPortRaw ? parseInt(proxyPortRaw, 10) : 0;
  const proxyUser = document.getElementById('sshProxyUser').value;
  const proxyPass = document.getElementById('sshProxyPass').value;
  const sni = document.getElementById('sshSni').value.trim();
  const alpn = document.getElementById('sshAlpn').value.split(',').map(function(s) { return s.trim(); }).filter(Boolean);
  const allowInsecure = document.getElementById('sshAllowInsecure').checked;
  const allowCustom = document.getElementById('sshAllowCustom').checked;
  const payload = document.getElementById('sshPayload').value;
  const group = document.getElementById('sshGroup').value.trim().slice(0, 60);

  if (!host) { msgEl.textContent = 'أدخل الهوست (Host)'; return; }
  if (!Number.isInteger(port) || port < 1 || port > 65535) { msgEl.textContent = 'البورت يجب أن يكون بين 1 و 65535'; return; }
  if (sslPortRaw && (!Number.isInteger(sslPort) || sslPort < 1 || sslPort > 65535)) {
    msgEl.textContent = 'بورت SSL يجب أن يكون بين 1 و 65535'; return;
  }
  if (!user.trim()) { msgEl.textContent = 'أدخل اسم المستخدم (Username)'; return; }
  if (!pass && !privateKey.trim()) { msgEl.textContent = 'أدخل كلمة المرور أو المفتاح الخاص (Private Key)'; return; }
  if (proxyPortRaw && (!Number.isInteger(proxyPort) || proxyPort < 1 || proxyPort > 65535)) {
    msgEl.textContent = 'بورت البروكسي يجب أن يكون بين 1 و 65535'; return;
  }

  const line = encodeKaserSsh({
    name, host, port, ssl_port: sslPort, user, pass,
    private_key: privateKey,
    private_key_passphrase: pkPass,
    mode,
    allow_custom: allowCustom,
    proxy_host: proxyHost,
    proxy_port: proxyPort,
    proxy_user: proxyUser,
    proxy_pass: proxyPass,
    sni, alpn, allow_insecure: allowInsecure, payload
  });
  const finalMeta = parseConfigMeta(line);
  const targetIdx = sshEditingIdx;
  if (targetIdx >= 0 && targetIdx < stateConfigs.length) {
    const oldMeta = parseConfigMeta(stateConfigs[targetIdx]);
    stateConfigs[targetIdx] = line;
    if (oldMeta.name !== finalMeta.name) {
      const stillUsed = stateConfigs.some(function(l) { return parseConfigMeta(l).name === oldMeta.name; });
      if (!stillUsed) delete stateGroups[oldMeta.name];
    }
  } else {
    stateConfigs.push(line);
  }
  if (group) stateGroups[finalMeta.name] = group;
  else delete stateGroups[finalMeta.name];

  const btn = document.getElementById('sshSaveBtn');
  btn.disabled = true;
  try {
    setDirty(true);
    syncRawTextarea();
    renderConfigsUI();
    closeSshModal();
    await saveAll();
  } finally {
    btn.disabled = false;
  }
}

function openEditModal(idx) {
  const line = stateConfigs[idx];
  if (!line) return;
  editingIdx = idx;
  const meta = parseConfigMeta(line);
  document.getElementById('editName').value = meta.name;
  document.getElementById('editGroup').value = stateGroups[meta.name] || '';
  document.getElementById('editRaw').value = line;
  document.getElementById('editModal').classList.remove('hidden');
}

function closeEditModal() {
  editingIdx = -1;
  document.getElementById('editModal').classList.add('hidden');
}

function saveEditModal() {
  if (editingIdx < 0 || editingIdx >= stateConfigs.length) { closeEditModal(); return; }
  const origLine = stateConfigs[editingIdx];
  const origMeta = parseConfigMeta(origLine);
  const newName = document.getElementById('editName').value.trim();
  const newGroup = document.getElementById('editGroup').value.trim().slice(0, 60);
  let newRaw = document.getElementById('editRaw').value.trim();
  if (!newRaw) { showToast('الرابط لا يمكن أن يكون فارغاً', 'err'); return; }

  // إذا تم تعديل الاسم بدون تغيير الرابط يدوياً، نحدّث #fragment أو ps داخل vmess تلقائياً
  if (newRaw === origLine && newName !== origMeta.name) {
    newRaw = updateConfigName(origLine, newName);
  }
  const finalMeta = parseConfigMeta(newRaw);
  stateConfigs[editingIdx] = newRaw;

  if (origMeta.name !== finalMeta.name) {
    const stillUsed = stateConfigs.some(l => parseConfigMeta(l).name === origMeta.name);
    if (!stillUsed) delete stateGroups[origMeta.name];
  }
  if (newGroup) stateGroups[finalMeta.name] = newGroup;
  else delete stateGroups[finalMeta.name];

  closeEditModal();
  setDirty(true);
  syncRawTextarea();
  renderConfigsUI();
  showToast('تم تعديل الكونفيج (اضغط حفظ التغييرات)', 'ok');
}

function discardChanges() {
  if (!confirm('تراجع عن كل التغييرات غير المحفوظة؟')) return;
  stateConfigs = serverSnapshot.configs.slice();
  stateGroups = Object.assign({}, serverSnapshot.groups);
  rawDirty = false;
  setDirty(false);
  syncRawTextarea();
  renderConfigsUI();
  showToast('تم التراجع عن التغييرات', '');
}

async function saveAll() {
  if (rawDirty) applyRawToList(true);
  const btn = document.getElementById('saveAllBtn');
  btn.disabled = true;
  btn.textContent = 'جاري الحفظ...';
  try {
    const cleanGroups = {};
    for (const line of stateConfigs) {
      const name = parseConfigMeta(line).name;
      const g = (stateGroups[name] || '').trim().slice(0, 60);
      if (name && g) cleanGroups[name] = g;
    }
    await api('/api/global', 'POST', { configs: stateConfigs.join('\\n') });
    await api('/api/groups', 'POST', { groups: cleanGroups });
    serverSnapshot = { configs: stateConfigs.slice(), groups: Object.assign({}, cleanGroups) };
    stateGroups = cleanGroups;
    setDirty(false);
    syncRawTextarea();
    renderConfigsUI();
    showToast('تم حفظ الكونفيجات والمجموعات ✓', 'ok');
  } catch (e) {
    if (e.message !== 'unauthorized' && e.message !== 'locked') {
      showToast('فشل الحفظ: ' + e.message, 'err');
    }
  } finally {
    btn.disabled = false;
    btn.textContent = 'حفظ التغييرات';
  }
}

document.getElementById('addGroup').addEventListener('input', renderGroupSuggestions);
</script>
</body>
</html>`;
