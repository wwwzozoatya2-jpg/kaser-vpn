/* ============================================================
   Kaser VPN - لوحة تحكم الاشتراكات (Cloudflare Worker + KV)
   Bindings required: KV namespace named KASER_KV
   Secret required:   ADMIN_KEY (Workers > Settings > Variables and Secrets)
   No secrets live in this file.
   ============================================================ */

const PANEL_NAME = 'Kaser VPN';

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    const path = url.pathname;

    if (path === '/') {
      return new Response(PANEL_NAME, { headers: { 'content-type': 'text/plain; charset=utf-8' } });
    }
    if (path === '/admin') {
      return new Response(ADMIN_HTML, {
        headers: { 'content-type': 'text/html; charset=utf-8', 'cache-control': 'no-store' }
      });
    }
    if (path.startsWith('/api/')) {
      if (!(await keyOk(request, env))) return json({ error: 'unauthorized' }, 401);
      return handleApi(request, env, url, path);
    }
    const m = path.match(/^\/sub\/([a-f0-9]{24,64})$/);
    if (m) return handleSub(env, m[1]);
    return new Response('not found', { status: 404 });
  }
};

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

async function keyOk(request, env) {
  const presented = request.headers.get('X-Admin-Key') || '';
  const real = env.ADMIN_KEY || '';
  if (!presented || !real) return false;
  const a = await sha256hex(presented);
  const b = await sha256hex(real);
  return a === b;
}

function newToken() {
  const bytes = new Uint8Array(18);
  crypto.getRandomValues(bytes);
  return [...bytes].map(b => b.toString(16).padStart(2, '0')).join('');
}

async function readIndex(env) {
  return (await env.KASER_KV.get('users', 'json')) || [];
}

async function writeIndex(env, list) {
  await env.KASER_KV.put('users', JSON.stringify(list));
}

async function handleApi(request, env, url, path) {
  const origin = url.origin;

  if (path === '/api/users' && request.method === 'GET') {
    const list = await readIndex(env);
    return json({ users: list.map(u => ({ ...u, subUrl: origin + '/sub/' + u.token })) });
  }

  if (path === '/api/users' && request.method === 'POST') {
    let body;
    try { body = await request.json(); } catch { return json({ error: 'bad json' }, 400); }
    const name = String(body.name || '').trim().slice(0, 60);
    const configs = String(body.configs || '').trim();
    if (!name) return json({ error: 'name required' }, 400);
    if (!configs) return json({ error: 'configs required' }, 400);
    const token = newToken();
    const user = { token, name, enabled: true, created: new Date().toISOString() };
    await env.KASER_KV.put('u:' + token, JSON.stringify({ name, configs, enabled: true, created: user.created }));
    const list = await readIndex(env);
    list.push(user);
    await writeIndex(env, list);
    return json({ ok: true, user: { ...user, subUrl: origin + '/sub/' + token } });
  }

  const m = path.match(/^\/api\/users\/([a-f0-9]{24,64})$/);
  if (!m) return json({ error: 'not found' }, 404);
  const token = m[1];

  if (request.method === 'PUT') {
    const raw = await env.KASER_KV.get('u:' + token, 'json');
    if (!raw) return json({ error: 'not found' }, 404);
    let body;
    try { body = await request.json(); } catch { return json({ error: 'bad json' }, 400); }
    const updated = {
      name: body.name !== undefined ? String(body.name).trim().slice(0, 60) || raw.name : raw.name,
      configs: body.configs !== undefined ? String(body.configs).trim() : raw.configs,
      enabled: body.enabled !== undefined ? !!body.enabled : raw.enabled,
      created: raw.created
    };
    await env.KASER_KV.put('u:' + token, JSON.stringify(updated));
    const list = await readIndex(env);
    const i = list.findIndex(u => u.token === token);
    if (i >= 0) { list[i] = { ...list[i], name: updated.name, enabled: updated.enabled }; await writeIndex(env, list); }
    return json({ ok: true, user: { ...list[i], subUrl: origin + '/sub/' + token } });
  }

  if (request.method === 'DELETE') {
    await env.KASER_KV.delete('u:' + token);
    const list = (await readIndex(env)).filter(u => u.token !== token);
    await writeIndex(env, list);
    return json({ ok: true });
  }

  return json({ error: 'method not allowed' }, 405);
}

function base64utf8(text) {
  return btoa(String.fromCharCode(...new TextEncoder().encode(text)));
}

async function handleSub(env, token) {
  const user = await env.KASER_KV.get('u:' + token, 'json');
  if (!user || !user.enabled) return new Response('not found', { status: 404 });
  return new Response(base64utf8(user.configs), {
    headers: {
      'content-type': 'text/plain; charset=utf-8',
      'cache-control': 'no-store',
      'profile-title': 'base64:' + base64utf8(PANEL_NAME + ' - ' + user.name),
      'profile-update-interval': '6',
      'content-disposition': 'attachment; filename="kaser-vpn.txt"'
    }
  });
}

const ADMIN_HTML = String.raw`<!doctype html>
<html dir="rtl" lang="ar">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>لوحة تحكم كاسر VPN</title>
<link rel="preconnect" href="https://fonts.googleapis.com">
<link href="https://fonts.googleapis.com/css2?family=Tajawal:wght@400;500;700;800&display=swap" rel="stylesheet">
<style>
:root{--bg:#0a0d0b;--card:#12181260;--card2:#182017;--line:rgba(30,215,96,.18);--green:#1ed760;--green-soft:#8ff0b3;--text:#eef5f0;--muted:#93a79c;--red:#ff5a4d}
*{box-sizing:border-box;margin:0}
body{background:radial-gradient(1200px 600px at 80% -10%,#123a22 0%,var(--bg) 55%);color:var(--text);font-family:Tajawal,system-ui,sans-serif;min-height:100vh;padding:18px}
.wrap{max-width:560px;margin:0 auto}
h1{font-size:1.6rem;font-weight:800;text-align:center;margin:18px 0 4px;color:var(--green-soft)}
.sub{text-align:center;color:var(--muted);font-size:.92rem;margin-bottom:22px}
.card{background:var(--card2);border:1px solid var(--line);border-radius:18px;padding:18px;margin-bottom:14px}
label{display:block;font-size:.88rem;color:var(--muted);margin:10px 0 6px}
input,textarea{width:100%;background:#0c110d;border:1px solid var(--line);border-radius:12px;color:var(--text);padding:12px 14px;font-family:inherit;font-size:.95rem}
textarea{min-height:120px;direction:ltr;text-align:left;font-family:monospace;font-size:.82rem}
button{border:none;border-radius:12px;padding:12px 18px;font-family:inherit;font-size:.95rem;font-weight:700;cursor:pointer}
.primary{background:var(--green);color:#04120a;width:100%;margin-top:14px}
.ghost{background:transparent;border:1px solid var(--line);color:var(--green-soft);padding:8px 12px;font-size:.82rem}
.danger{background:transparent;border:1px solid rgba(255,90,77,.4);color:var(--red);padding:8px 12px;font-size:.82rem}
.row{display:flex;align-items:center;justify-content:space-between;gap:10px;padding:12px 0;border-bottom:1px solid var(--line-soft,rgba(255,255,255,.06))}
.row:last-child{border-bottom:none}
.uname{font-weight:700}
.uinfo{font-size:.78rem;color:var(--muted);margin-top:2px;direction:ltr;text-align:right;word-break:break-all}
.actions{display:flex;gap:6px;flex-shrink:0;flex-wrap:wrap;justify-content:flex-end}
.badge{font-size:.72rem;padding:3px 10px;border-radius:99px}
.on{background:rgba(30,215,96,.15);color:var(--green-soft)}
.off{background:rgba(255,90,77,.15);color:var(--red)}
.toast{position:fixed;bottom:24px;left:50%;transform:translateX(-50%);background:var(--green);color:#04120a;padding:12px 24px;border-radius:99px;font-weight:700;display:none;z-index:9}
.hidden{display:none}
.linkbox{direction:ltr;text-align:left;background:#0c110d;border:1px dashed var(--line);border-radius:10px;padding:8px 10px;font-size:.72rem;color:var(--muted);word-break:break-all;margin-top:8px;font-family:monospace}
</style>
</head>
<body>
<div class="wrap">
  <h1>كاسر VPN</h1>
  <p class="sub">لوحة تحكم العائلة — أضف الأشخاص وشارك كل واحد رابطه الخاص</p>

  <div class="card" id="loginCard">
    <label>كلمة سر اللوحة</label>
    <input type="password" id="keyInput" placeholder="••••••••" autocomplete="off">
    <button class="primary" onclick="login()">دخول</button>
  </div>

  <div id="panel" class="hidden">
    <div class="card">
      <label>اسم الشخص</label>
      <input type="text" id="nameInput" placeholder="مثال: ماما، أحمد، تليفون البيت">
      <label>الكونفيجات (كل سيرفر في سطر)</label>
      <textarea id="configsInput" placeholder="vless://...&#10;ss://...&#10;trojan://..."></textarea>
      <button class="primary" onclick="addUser()">➕ إضافة شخص</button>
    </div>
    <div class="card">
      <label style="margin-top:0">الأشخاص</label>
      <div id="usersList"><p class="sub">جارٍ التحميل…</p></div>
    </div>
  </div>
</div>
<div class="toast" id="toast"></div>
<script>
var KEY = localStorage.getItem('kaser_admin_key') || '';
function toast(t){ var e=document.getElementById('toast'); e.textContent=t; e.style.display='block'; setTimeout(function(){e.style.display='none'},2200); }
function api(path, method, body){
  return fetch(path, { method: method, headers: { 'X-Admin-Key': KEY, 'content-type': 'application/json' }, body: body ? JSON.stringify(body) : undefined })
    .then(function(r){ if(r.status===401){ logout(); throw new Error('كلمة السر غلط'); } return r.json(); });
}
function login(){
  KEY = document.getElementById('keyInput').value;
  localStorage.setItem('kaser_admin_key', KEY);
  api('/api/users','GET').then(showPanel).catch(function(e){ toast(e.message); });
}
function logout(){ KEY=''; localStorage.removeItem('kaser_admin_key'); document.getElementById('loginCard').classList.remove('hidden'); document.getElementById('panel').classList.add('hidden'); }
function showPanel(){
  document.getElementById('loginCard').classList.add('hidden');
  document.getElementById('panel').classList.remove('hidden');
  loadUsers();
}
function esc(s){ return String(s).replace(/[&<>"']/g, function(c){ return {'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]; }); }
function loadUsers(){
  api('/api/users','GET').then(function(d){
    var list = document.getElementById('usersList');
    if(!d.users.length){ list.innerHTML='<p class="sub">لا يوجد أشخاص بعد — أضف أول شخص من الأعلى</p>'; return; }
    list.innerHTML = d.users.map(function(u){
      return '<div class="row"><div><span class="uname">'+esc(u.name)+'</span> <span class="badge '+(u.enabled?'on':'off')+'">'+(u.enabled?'فعّال':'موقوف')+'</span>'+
        '<div class="linkbox">'+esc(u.subUrl)+'</div></div>'+
        '<div class="actions">'+
        '<button class="ghost" onclick="copyLink(\''+u.subUrl+'\')">📋 نسخ الرابط</button>'+
        '<button class="ghost" onclick="toggleUser(\''+u.token+'\','+(!u.enabled)+')">'+(u.enabled?'إيقاف':'تفعيل')+'</button>'+
        '<button class="danger" onclick="delUser(\''+u.token+'\',\''+esc(u.name)+'\')">حذف</button>'+
        '</div></div>';
    }).join('');
  }).catch(function(e){ toast(e.message); });
}
function addUser(){
  var name = document.getElementById('nameInput').value.trim();
  var configs = document.getElementById('configsInput').value.trim();
  if(!name || !configs){ toast('اكتب الاسم والكونفيجات'); return; }
  api('/api/users','POST',{name:name, configs:configs}).then(function(){
    document.getElementById('nameInput').value='';
    document.getElementById('configsInput').value='';
    toast('تمت الإضافة ✓'); loadUsers();
  }).catch(function(e){ toast(e.message); });
}
function toggleUser(token, enable){
  api('/api/users/'+token,'PUT',{enabled:enable}).then(function(){ toast(enable?'تم التفعيل':'تم الإيقاف'); loadUsers(); });
}
function delUser(token, name){
  if(!confirm('حذف '+name+'؟ سيتوقف رابطه فوراً.')) return;
  api('/api/users/'+token,'DELETE').then(function(){ toast('تم الحذف'); loadUsers(); });
}
function copyLink(link){
  if(navigator.clipboard){ navigator.clipboard.writeText(link).then(function(){ toast('تم نسخ الرابط ✓'); }); }
  else { var t=document.createElement('textarea'); t.value=link; document.body.appendChild(t); t.select(); document.execCommand('copy'); document.body.removeChild(t); toast('تم نسخ الرابط ✓'); }
}
if(KEY){ api('/api/users','GET').then(showPanel).catch(function(){}); }
</script>
</body>
</html>`;
