#!/usr/bin/env bash
# ============================================================================
#  nation_cast — installation du relais de partage d'écran sur le VPS
#  (MediaMTX + petit service Node + route Caddy https). Relançable sans risque :
#  le jeton existant est conservé, les fichiers sont simplement mis à jour.
#
#  Lancer :  curl -fsSL https://razm0kette.github.io/nation-tv/install_cast.sh | sudo bash
# ============================================================================
set -euo pipefail

MTX_VERSION="v1.23.0"
SCRIPT_VERSION="1.0.2"
DIR="/opt/nation-cast"
PORT="8791"
CADDYFILE="/etc/caddy/Caddyfile"

say()  { printf '\033[1;36m[nation-cast]\033[0m %s\n' "$*"; }
fail() { printf '\033[1;31m[nation-cast] ERREUR :\033[0m %s\n' "$*" >&2; exit 1; }

write_files() {
  local d="$1"
  mkdir -p "$d"
  cat > "$d/cast.js" <<'NC_EOF_CAST_JS'
// nation_cast — service relais (VPS). Sert la page de partage d'écran (/cast), la page télé (/tv),
// enregistre les sessions demandées par le serveur FiveM et autorise MediaMTX (publication / lecture).
'use strict';
const http = require('http');
const fs = require('fs');
const path = require('path');

const PORT = parseInt(process.env.PORT || '8791', 10);
const TOKEN = process.env.TOKEN || '';
const MTX_API = process.env.MTX_API || 'http://127.0.0.1:9997';
const MAX_SESSIONS = parseInt(process.env.MAX_SESSIONS || '20', 10);
const DIR = __dirname;

if (!TOKEN || TOKEN.length < 16) { console.error('TOKEN manquant ou trop court'); process.exit(1); }

const sessions = new Map(); // path -> { key, exp, label, created }
const PATH_RE = /^[a-f0-9]{16,64}$/;

function page(name) { return fs.readFileSync(path.join(DIR, name)); }
function send(res, code, body, type) {
  const buf = Buffer.isBuffer(body) ? body : Buffer.from(typeof body === 'string' ? body : JSON.stringify(body));
  res.writeHead(code, {
    'Content-Type': type || 'application/json; charset=utf-8',
    'Content-Length': buf.length,
    'Cache-Control': 'no-store',
    'X-Content-Type-Options': 'nosniff',
  });
  res.end(buf);
}
function readBody(req, limit) {
  return new Promise((resolve, reject) => {
    let size = 0; const chunks = [];
    req.on('data', (c) => { size += c.length; if (size > (limit || 16384)) { reject(new Error('trop gros')); req.destroy(); } else chunks.push(c); });
    req.on('end', () => resolve(Buffer.concat(chunks).toString('utf8')));
    req.on('error', reject);
  });
}
function authed(req) {
  const h = req.headers['authorization'] || '';
  const t = h.startsWith('Bearer ') ? h.slice(7) : (req.headers['x-token'] || '');
  if (t.length !== TOKEN.length) return false;
  let diff = 0;
  for (let i = 0; i < t.length; i++) diff |= t.charCodeAt(i) ^ TOKEN.charCodeAt(i);
  return diff === 0;
}
function purge() {
  const now = Date.now();
  for (const [p, s] of sessions) if (s.exp < now) { sessions.delete(p); kick(p).catch(() => {}); }
}
setInterval(purge, 30000).unref();

async function mtx(method, url) {
  const r = await fetch(MTX_API + url, { method, signal: AbortSignal.timeout(4000) });
  if (!r.ok) throw new Error('mediamtx ' + r.status);
  const txt = await r.text();
  return txt ? JSON.parse(txt) : {};
}
async function kick(p) {
  const list = await mtx('GET', '/v3/webrtcsessions/list?itemsPerPage=1000');
  for (const it of (list.items || [])) {
    if (it.path === 'live/' + p) await mtx('POST', '/v3/webrtcsessions/kick/' + it.id).catch(() => {});
  }
}
async function status() {
  let items = [];
  try { items = (await mtx('GET', '/v3/paths/list?itemsPerPage=1000')).items || []; } catch (e) { return { ok: false, error: 'relais injoignable', sessions: [] }; }
  const byName = new Map(items.map((i) => [i.name, i]));
  const out = [];
  for (const [p, s] of sessions) {
    const it = byName.get('live/' + p);
    out.push({ path: p, live: !!(it && it.ready), viewers: it && it.readers ? it.readers.length : 0, age: Math.floor((Date.now() - s.created) / 1000) });
  }
  return { ok: true, sessions: out };
}

const server = http.createServer(async (req, res) => {
  try {
    const u = new URL(req.url, 'http://x');
    const viaProxy = !!req.headers['x-forwarded-for'];

    if (req.method === 'GET' && (u.pathname === '/' || u.pathname === '/cast')) return send(res, 200, page('cast.html'), 'text/html; charset=utf-8');
    if (req.method === 'GET' && u.pathname === '/tv') return send(res, 200, page('tv.html'), 'text/html; charset=utf-8');
    if (req.method === 'GET' && u.pathname === '/favicon.ico') { res.writeHead(204); return res.end(); }
    if (req.method === 'GET' && u.pathname === '/health') return send(res, 200, { ok: true });

    // ---- appelé par MediaMTX (local uniquement) pour autoriser chaque action
    if (req.method === 'POST' && u.pathname === '/mtx/auth') {
      if (viaProxy) return send(res, 403, { error: 'interdit' });
      const b = JSON.parse(await readBody(req) || '{}');
      if (b.action === 'api' || b.action === 'metrics') return send(res, 200, { ok: true });
      const m = /^live\/([a-f0-9]{16,64})$/.exec(b.path || '');
      const s = m && sessions.get(m[1]);
      if (!s || s.exp < Date.now()) return send(res, 401, { error: 'session inconnue' });
      if (b.action === 'read') return send(res, 200, { ok: true });
      if (b.action === 'publish') {
        const k = new URLSearchParams(b.query || '').get('k') || '';
        if (k && k === s.key) return send(res, 200, { ok: true });
      }
      return send(res, 401, { error: 'refusé' });
    }

    // ---- API réservée au serveur FiveM (jeton)
    if (u.pathname.startsWith('/api/')) {
      if (!authed(req)) return send(res, 401, { error: 'jeton invalide' });
      if (req.method === 'GET' && u.pathname === '/api/status') return send(res, 200, await status());
      if (req.method === 'POST' && u.pathname === '/api/session') {
        const b = JSON.parse(await readBody(req) || '{}');
        if (!PATH_RE.test(b.path || '') || !PATH_RE.test(b.key || '')) return send(res, 400, { error: 'path/key invalides' });
        purge();
        if (!sessions.has(b.path) && sessions.size >= MAX_SESSIONS) return send(res, 429, { error: 'trop de casts' });
        const ttl = Math.min(Math.max(parseInt(b.ttl, 10) || 7200, 60), 43200);
        sessions.set(b.path, { key: b.key, exp: Date.now() + ttl * 1000, label: String(b.label || '').slice(0, 60), created: Date.now() });
        return send(res, 200, { ok: true });
      }
      if (req.method === 'POST' && u.pathname === '/api/end') {
        const b = JSON.parse(await readBody(req) || '{}');
        if (b.path === '*') { const all = [...sessions.keys()]; sessions.clear(); for (const p of all) await kick(p).catch(() => {}); return send(res, 200, { ok: true, ended: all.length }); }
        if (!PATH_RE.test(b.path || '')) return send(res, 400, { error: 'path invalide' });
        sessions.delete(b.path);
        await kick(b.path).catch(() => {});
        return send(res, 200, { ok: true });
      }
    }
    send(res, 404, { error: 'introuvable' });
  } catch (e) {
    send(res, 500, { error: 'erreur' });
  }
});
server.listen(PORT, '127.0.0.1', () => console.log('nation-cast en écoute sur 127.0.0.1:' + PORT));
NC_EOF_CAST_JS
  cat > "$d/cast.html" <<'NC_EOF_CAST_HTML'
<!DOCTYPE html>
<html lang="fr">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="referrer" content="no-referrer">
<title>Nation Cast — partage d'écran</title>
<style>
  :root { --bronze:#BE935B; --bronze2:#8c6a3c; --teal:#284034; --dark:#0d1512; --panel:#14211c; --turq:#2F9AA6; --txt:#ece4d4; --mut:#9aa69f; --red:#c8503f; }
  * { box-sizing:border-box; }
  body { margin:0; min-height:100vh; background:radial-gradient(1200px 700px at 50% -10%, #1d3329 0%, var(--dark) 60%); color:var(--txt); font-family:"Segoe UI",system-ui,sans-serif; display:flex; align-items:center; justify-content:center; padding:24px; }
  .card { width:min(880px,100%); background:linear-gradient(180deg,#17261f,#101a16); border:1px solid var(--bronze2); border-radius:14px; box-shadow:0 20px 60px #000a, inset 0 0 0 1px #ffffff08; padding:26px 28px; }
  h1 { margin:0; font-family:Georgia,"Times New Roman",serif; letter-spacing:.14em; font-size:24px; color:var(--bronze); }
  .sub { color:var(--mut); margin:6px 0 18px; font-size:14px; }
  .sub b { color:var(--txt); }
  .preview { position:relative; aspect-ratio:16/9; background:#000; border-radius:10px; border:1px solid #ffffff14; overflow:hidden; }
  video { width:100%; height:100%; object-fit:contain; display:block; }
  .badge { position:absolute; top:12px; left:12px; padding:5px 11px; border-radius:999px; font-size:12px; font-weight:700; letter-spacing:.08em; background:#000a; border:1px solid #ffffff2a; color:var(--mut); }
  .badge.live { background:var(--red); border-color:#fff3; color:#fff; }
  .empty { position:absolute; inset:0; display:flex; align-items:center; justify-content:center; color:var(--mut); font-size:15px; text-align:center; padding:20px; }
  .row { display:flex; gap:12px; align-items:center; flex-wrap:wrap; margin-top:16px; }
  button { font:inherit; font-weight:700; border-radius:9px; padding:12px 20px; cursor:pointer; border:1px solid var(--bronze); background:linear-gradient(180deg,#cfa46a,#a37a45); color:#1a140a; }
  button:hover { filter:brightness(1.08); }
  button.ghost { background:transparent; color:var(--txt); border-color:#ffffff30; }
  button.stop { background:linear-gradient(180deg,#d05d4b,#a33f31); border-color:#e08070; color:#fff; }
  button:disabled { opacity:.45; cursor:not-allowed; }
  select { font:inherit; background:#0c1411; color:var(--txt); border:1px solid #ffffff30; border-radius:9px; padding:11px 12px; }
  .stat { margin-left:auto; color:var(--mut); font-size:13px; font-variant-numeric:tabular-nums; }
  .msg { margin-top:14px; min-height:20px; font-size:14px; color:var(--turq); }
  .msg.err { color:#ff8d7c; }
  ul { margin:18px 0 0; padding-left:18px; color:var(--mut); font-size:13px; line-height:1.6; }
  ul b { color:var(--txt); }
</style>
</head>
<body>
<div class="card">
  <h1>NATION CAST</h1>
  <div class="sub" id="sub">Partage ton écran sur la télé en jeu.</div>
  <div class="preview">
    <video id="v" autoplay muted playsinline></video>
    <div class="empty" id="empty">Clique sur « Partager mon écran », puis choisis un onglet, une fenêtre ou l'écran entier.</div>
    <div class="badge" id="badge">HORS LIGNE</div>
  </div>
  <div class="row">
    <button id="go">Partager mon écran</button>
    <button id="stop" class="stop" hidden>Arrêter le cast</button>
    <select id="q" title="Qualité">
      <option value="540">Fluide (540p) — recommandé</option>
      <option value="720">Net (720p) — bon PC + bonne connexion</option>
      <option value="480">Léger (480p) — petit PC ou petite connexion</option>
    </select>
    <div class="stat" id="stat"></div>
  </div>
  <div class="msg" id="msg"></div>
  <ul>
    <li><b>Pour le son</b> : partage un <b>onglet</b> (coche « Partager l'audio de l'onglet ») ou l'écran entier avec « Partager l'audio du système ».</li>
    <li>Évite de partager le son de l'écran entier pendant que le jeu tourne : tout le monde entendrait aussi ton jeu et ton vocal.</li>
    <li>Garde cette page ouverte pendant le cast. Tu peux la réduire.</li>
    <li>Tout ce que tu partages est visible par les joueurs autour de la télé : pas d'infos personnelles à l'écran.</li>
  </ul>
</div>
<script>
(function () {
  const H = new URLSearchParams(location.hash.slice(1));
  const P = H.get('p') || '', K = H.get('k') || '', LABEL = H.get('n') || '', TEST = H.get('test') === '1';
  const $ = (id) => document.getElementById(id);
  const video = $('v'), msg = $('msg'), badge = $('badge'), stat = $('stat');
  const QUAL = { 720: { w: 1280, h: 720, fps: 30, kbps: 2500 }, 540: { w: 960, h: 540, fps: 30, kbps: 1700 }, 480: { w: 854, h: 480, fps: 24, kbps: 1000 } };
  let pc = null, stream = null, resource = null, statTimer = null, lastBytes = 0, lastTs = 0, stopping = false, hasSound = false, lastFrames = -1, frozenSince = 0, limitCount = 0;

  function say(t, err) { msg.textContent = t || ''; msg.className = 'msg' + (err ? ' err' : ''); }
  function setLive(on, txt) { badge.className = 'badge' + (on ? ' live' : ''); badge.textContent = txt || (on ? '● EN DIRECT' : 'HORS LIGNE'); }
  if (LABEL) $('sub').innerHTML = 'Partage ton écran sur : <b></b>', $('sub').querySelector('b').textContent = LABEL;

  if (!/^[a-f0-9]{16,64}$/.test(P) || !/^[a-f0-9]{16,64}$/.test(K)) {
    say("Lien invalide ou incomplet. Refais /cast en jeu pour obtenir un nouveau lien.", true);
    $('go').disabled = true;
    return;
  }
  if (!TEST && !(navigator.mediaDevices && navigator.mediaDevices.getDisplayMedia)) {
    say("Ce navigateur ne sait pas partager l'écran. Ouvre ce lien dans Chrome, Edge ou Firefox sur PC.", true);
    $('go').disabled = true;
    return;
  }

  function testStaticStream() {
    const c = document.createElement('canvas'); c.width = 1100; c.height = 700;
    const g = c.getContext('2d'); g.fillStyle = '#284034'; g.fillRect(0, 0, 1100, 700); g.fillStyle = '#BE935B'; g.font = '80px serif'; g.fillText('FENETRE FIXE', 100, 360);
    const s = c.captureStream();
    setTimeout(() => { g.fillRect(0, 0, 1, 1); }, 300);
    return s;
  }
  // Piste audio muette : une fenêtre d'application n'a pas de son, et sans aucun paquet audio
  // le relais et la télé peuvent croire que le partage n'a pas démarré.
  let silentCtx = null;
  function silentTrack() {
    try {
      silentCtx = new (window.AudioContext || window.webkitAudioContext)();
      const o = silentCtx.createOscillator(), g = silentCtx.createGain(), d = silentCtx.createMediaStreamDestination();
      g.gain.value = 0; o.connect(g); g.connect(d); o.start();
      return d.stream.getAudioTracks()[0];
    } catch (e) { return null; }
  }
  // Gardien d'image : une fenêtre qui ne bouge pas n'envoie AUCUNE image, donc une télé qui se connecte
  // après coup resterait vide. On renvoie la dernière image 5 fois par seconde tant que rien ne change.
  let keeper = null;
  function keepAlive(track) {
    if (!('MediaStreamTrackProcessor' in window) || !('MediaStreamTrackGenerator' in window) || !('VideoFrame' in window)) return null;
    try {
      const reader = new MediaStreamTrackProcessor({ track }).readable.getReader();
      const gen = new MediaStreamTrackGenerator({ kind: 'video' });
      const writer = gen.writable.getWriter();
      const k = { track: gen, closed: false, last: null, lastAt: 0, timer: null };
      const now = () => Math.round(performance.now() * 1000);
      let writing = Promise.resolve();
      const push = (frame) => { writing = writing.then(() => writer.write(frame)).catch(() => { try { frame.close(); } catch (e) {} }); };
      (async () => {
        while (!k.closed) {
          let r;
          try { r = await reader.read(); } catch (e) { break; }
          if (r.done) break;
          const f = r.value;
          try {
            if (k.last) k.last.close();
            k.last = f.clone(); k.lastAt = performance.now();
            push(new VideoFrame(f, { timestamp: now() }));
          } catch (e) {}
          try { f.close(); } catch (e) {}
        }
      })();
      k.timer = setInterval(() => {
        if (k.closed) return;
        // la source a pu donner sa seule image avant qu'on écoute : on la reprend dans l'aperçu
        if (!k.last && video.videoWidth > 0) { try { k.last = new VideoFrame(video, { timestamp: now() }); } catch (e) {} }
        if (!k.last || performance.now() - k.lastAt < 180) return;
        try { push(new VideoFrame(k.last, { timestamp: now() })); } catch (e) {}
      }, 200);
      k.dispose = () => {
        k.closed = true; clearInterval(k.timer);
        try { reader.cancel(); } catch (e) {}
        try { writer.close(); } catch (e) {}
        try { if (k.last) k.last.close(); } catch (e) {}
        try { gen.stop(); } catch (e) {}
      };
      return k;
    } catch (e) { return null; }
  }
  function firstFrame(ms) {
    return new Promise((resolve) => {
      const t0 = Date.now();
      (function check() {
        if (video.videoWidth > 0) return resolve(true);
        if (Date.now() - t0 > ms || !stream) return resolve(false);
        setTimeout(check, 150);
      })();
    });
  }
  function testStream() {
    const c = document.createElement('canvas'); c.width = 1280; c.height = 720;
    const g = c.getContext('2d'); let n = 0;
    setInterval(() => { g.fillStyle = '#284034'; g.fillRect(0, 0, 1280, 720); g.fillStyle = '#BE935B'; g.font = '80px serif'; g.fillText('TEST ' + (n++), 100 + (n % 300), 360); }, 33);
    const s = c.captureStream(30);
    const ac = new AudioContext(), o = ac.createOscillator(), d = ac.createMediaStreamDestination();
    o.connect(d); o.start(); s.addTrack(d.stream.getAudioTracks()[0]);
    return s;
  }

  function waitIce(p, ms) {
    return new Promise((resolve) => {
      if (p.iceGatheringState === 'complete') return resolve();
      const t = setTimeout(resolve, ms);
      p.addEventListener('icegatheringstatechange', () => { if (p.iceGatheringState === 'complete') { clearTimeout(t); resolve(); } });
    });
  }

  function preferVP8(tr) {
    // Le navigateur de FiveM ne décode pas le H.264 : on force VP8.
    try {
      const caps = RTCRtpSender.getCapabilities('video').codecs;
      const vp8 = caps.filter((c) => c.mimeType.toLowerCase() === 'video/vp8');
      const extra = caps.filter((c) => /\/(rtx|red|ulpfec)$/i.test(c.mimeType));
      if (vp8.length && tr.setCodecPreferences) tr.setCodecPreferences(vp8.concat(extra));
    } catch (e) {}
  }

  async function publish() {
    const q = QUAL[$('q').value] || QUAL[540];
    pc = new RTCPeerConnection();
    const vt = keeper ? keeper.track : stream.getVideoTracks()[0];
    const out = new MediaStream();
    const realAudio = stream.getAudioTracks()[0];
    hasSound = !!realAudio;
    const at = realAudio || silentTrack();
    const vtr = pc.addTransceiver(vt, { direction: 'sendonly', streams: [out] });
    preferVP8(vtr);
    if (at) pc.addTransceiver(at, { direction: 'sendonly', streams: [out] });
    lastFrames = -1; frozenSince = 0;
    try {
      const prm = vtr.sender.getParameters();
      if (!prm.encodings || !prm.encodings.length) prm.encodings = [{}];
      prm.encodings[0].maxBitrate = q.kbps * 1000;
      prm.encodings[0].maxFramerate = q.fps;
      prm.degradationPreference = 'maintain-framerate';   // on garde la fluidité, quitte à baisser un peu la netteté
      await vtr.sender.setParameters(prm);
    } catch (e) {}

    pc.addEventListener('connectionstatechange', () => {
      const s = pc && pc.connectionState;
      if (s === 'connected') { setLive(true); say(hasSound ? 'En direct sur la télé, avec le son.' : "En direct sur la télé, sans son (une fenêtre d'application n'a pas de son : partage un onglet pour l'avoir)."); }
      else if (s === 'failed' || s === 'disconnected') { if (!stopping) { setLive(false, 'RECONNEXION…'); retry(); } }
    });

    await pc.setLocalDescription(await pc.createOffer());
    await waitIce(pc, 2000);
    const r = await fetch('/live/' + P + '/whip?k=' + K, { method: 'POST', credentials: 'omit', headers: { 'Content-Type': 'application/sdp' }, body: pc.localDescription.sdp });
    if (r.status === 401 || r.status === 404) throw new Error('expired');
    if (!r.ok) throw new Error('relais ' + r.status);
    const loc = r.headers.get('Location');
    resource = loc ? new URL(loc, location.origin + '/live/' + P + '/whip').href : null;
    // démarrage direct à un bon débit (sinon l'image met 20 s à devenir nette)
    let answer = await r.text();
    try {
      const m = /a=rtpmap:(\d+) VP8\/90000\r?\n/.exec(answer);
      if (m && !new RegExp('a=fmtp:' + m[1] + ' ').test(answer)) {
        answer = answer.replace(m[0], m[0] + 'a=fmtp:' + m[1] + ' x-google-start-bitrate=' + Math.round(q.kbps * 0.6) + ';x-google-min-bitrate=250\r\n');
      }
    } catch (e) {}
    await pc.setRemoteDescription({ type: 'answer', sdp: answer });

    clearInterval(statTimer); lastBytes = 0; lastTs = 0;
    statTimer = setInterval(async () => {
      if (!pc) return;
      try {
        const st = await pc.getStats();
        let line = '', proto = '', rtt = null, limit = '', fps = 30;
        st.forEach((s) => {
          if (s.type === 'outbound-rtp' && s.kind === 'video') {
            if (lastTs) { const kb = ((s.bytesSent - lastBytes) * 8) / (s.timestamp - lastTs); line = (s.frameWidth || '?') + '×' + (s.frameHeight || '?') + ' · ' + Math.round(s.framesPerSecond || 0) + ' i/s · ' + Math.round(kb) + ' kb/s'; }
            lastBytes = s.bytesSent; lastTs = s.timestamp;
            limit = s.qualityLimitationReason || '';
            fps = s.framesPerSecond || 0;
            if (typeof s.framesEncoded === 'number') {
              if (s.framesEncoded === lastFrames) { if (!frozenSince) frozenSince = Date.now(); } else frozenSince = 0;
              lastFrames = s.framesEncoded;
            }
          }
          if (s.type === 'candidate-pair' && s.nominated && s.state === 'succeeded') {
            const lc = st.get(s.localCandidateId);
            if (lc) proto = (lc.protocol || '').toUpperCase();
            if (typeof s.currentRoundTripTime === 'number') rtt = Math.round(s.currentRoundTripTime * 1000);
          }
        });
        if (line) stat.textContent = line + (proto ? ' · ' + proto : '') + (rtt != null ? ' · ' + rtt + ' ms' : '');
        if (pc && pc.connectionState === 'connected') {
          const vt2 = stream && stream.getVideoTracks()[0];
          // on n'alerte que si ça dure, que l'image bouge vraiment et qu'elle saccade
          const moving = !keeper || (performance.now() - keeper.lastAt < 1000);
          if (limit && limit !== 'none' && moving && fps < 20) limitCount++; else limitCount = 0;
          if (limitCount < 5) limit = '';
          if (vt2 && vt2.muted) say("Aucune image envoyée : la fenêtre partagée est réduite dans la barre des tâches. Rouvre-la (elle peut rester derrière le jeu, mais pas réduite).", true);
          else if (proto === 'TCP') say("Connexion en mode secours (TCP) : image saccadée et en retard. Le port 8189 UDP du VPS est bloqué.", true);
          else if (limit === 'cpu') say("Ton PC est à fond (jeu + partage) : passe en « Léger » ou partage un onglet plutôt que l'écran entier.", true);
          else if (limit === 'bandwidth') say("Ta connexion en envoi limite la qualité : passe en « Léger » si l'image saccade.", true);
          else if (msg.className.includes('err')) say(hasSound ? 'En direct sur la télé, avec le son.' : 'En direct sur la télé, sans son.');
        }
      } catch (e) {}
    }, 2000);
  }

  let retryTimer = null, tries = 0;
  function retry() {
    clearTimeout(retryTimer);
    if (stopping || !stream) return;
    if (++tries > 6) { stop("Connexion au relais perdue. Relance le partage."); return; }
    retryTimer = setTimeout(async () => {
      closePc();
      try { await publish(); tries = 0; } catch (e) { if (e.message === 'expired') stop("Ce cast est terminé. Refais /cast en jeu."); else retry(); }
    }, 2500);
  }

  function closePc() {
    clearInterval(statTimer);
    if (resource) { try { fetch(resource, { method: 'DELETE', credentials: 'omit', keepalive: true }).catch(() => {}); } catch (e) {} resource = null; }
    if (pc) { try { pc.close(); } catch (e) {} pc = null; }
    if (silentCtx) { try { silentCtx.close(); } catch (e) {} silentCtx = null; }
  }

  function stop(text, err) {
    stopping = true; clearTimeout(retryTimer);
    closePc();
    if (keeper) { keeper.dispose(); keeper = null; }
    if (stream) { stream.getTracks().forEach((t) => t.stop()); stream = null; }
    video.srcObject = null;
    $('empty').hidden = false; $('stop').hidden = true; $('go').hidden = false; $('q').disabled = false;
    stat.textContent = ''; setLive(false);
    say(text || 'Partage arrêté. La télé en jeu se coupe dans quelques secondes.', err !== false && !!text);
  }

  $('go').addEventListener('click', async () => {
    const q = QUAL[$('q').value] || QUAL[540];
    stopping = false; tries = 0; say('');
    try {
      stream = TEST ? (H.get('static') === '1' ? testStaticStream() : testStream()) : await navigator.mediaDevices.getDisplayMedia({
        video: { width: { max: q.w }, height: { max: q.h }, frameRate: { ideal: q.fps, max: q.fps } },
        audio: { echoCancellation: false, noiseSuppression: false, autoGainControl: false },
      });
    } catch (e) { say("Partage annulé. Clique à nouveau pour choisir quoi partager."); return; }
    video.srcObject = stream;
    keeper = keepAlive(stream.getVideoTracks()[0]);
    $('empty').hidden = true; $('go').hidden = true; $('stop').hidden = false; $('q').disabled = true;
    setLive(false, 'CONNEXION…');
    stream.getVideoTracks()[0].addEventListener('ended', () => stop());
    // on attend la première image avant d'envoyer (fenêtre réduite = aucune image)
    if (!(await firstFrame(4000))) {
      say("Aucune image pour l'instant : la fenêtre choisie est peut-être réduite. Ouvre-la, le cast démarre dès qu'elle s'affiche ici.", true);
      if (!(await firstFrame(120000))) { if (stream) stop("Aucune image reçue de cette fenêtre. Choisis-en une autre.", true); return; }
      say('');
    }
    if (!stream || stopping) return;
    try { await publish(); }
    catch (e) { if (e.message === 'expired') stop("Ce cast est terminé ou le lien a expiré. Refais /cast en jeu."); else { say('Connexion au relais difficile, nouvel essai…', true); retry(); } }
  });
  $('stop').addEventListener('click', () => stop());
  window.addEventListener('pagehide', () => closePc());
})();
</script>
</body>
</html>
NC_EOF_CAST_HTML
  cat > "$d/tv.html" <<'NC_EOF_TV_HTML'
<!DOCTYPE html>
<html lang="fr">
<head>
<meta charset="utf-8">
<title>Nation Cast — télé</title>
<style>
  html, body { margin:0; width:100%; height:100%; background:#000; overflow:hidden; }
  video { position:absolute; inset:0; width:100%; height:100%; object-fit:contain; background:#000; }
  #wait { position:absolute; inset:0; display:flex; flex-direction:column; align-items:center; justify-content:center; gap:3vh;
          background:radial-gradient(90vw 70vh at 50% 40%, #1f3a2e 0%, #0b1310 75%); color:#ece4d4; font-family:Georgia,"Times New Roman",serif; text-align:center; }
  #wait h1 { margin:0; font-size:11vh; letter-spacing:.16em; color:#BE935B; text-shadow:0 .5vh 2vh #000; }
  #wait p { margin:0; font-size:5vh; font-family:"Segoe UI",system-ui,sans-serif; color:#c9d2cc; }
  #who { color:#2F9AA6; font-size:4.4vh; font-family:"Segoe UI",system-ui,sans-serif; }
  .dots::after { content:''; animation:d 1.5s infinite steps(4); }
  @keyframes d { 0%{content:''} 25%{content:'.'} 50%{content:'..'} 75%{content:'...'} }
  .ring { width:14vh; height:14vh; border-radius:50%; border:1.2vh solid #BE935B55; border-top-color:#BE935B; animation:r 1.1s linear infinite; }
  @keyframes r { to { transform:rotate(360deg); } }
</style>
</head>
<body>
<video id="v" autoplay playsinline></video>
<div id="wait">
  <h1>NATION CAST</h1>
  <div class="ring"></div>
  <p><span id="txt">En attente du partage d'écran</span><span class="dots"></span></p>
  <div id="who"></div>
</div>
<script>
(function () {
  const H = new URLSearchParams(location.hash.slice(1));
  const P = H.get('p') || '';
  const BASE = H.get('b') || '';          // vide = même adresse que la page
  let volume = Math.min(Math.max(parseFloat(H.get('v') || '0'), 0), 1);
  const video = document.getElementById('v'), wait = document.getElementById('wait'), txt = document.getElementById('txt');
  if (H.get('n')) document.getElementById('who').textContent = H.get('n');
  let pc = null, resource = null, timer = null, closed = false, watchdog = null;
  let live = null;   // null = le jeu ne nous a encore rien dit ; true/false = état du partage envoyé par le jeu

  function applyVolume() {
    video.volume = volume;
    if (volume > 0 && video.muted) { video.muted = false; video.play().catch(() => { video.muted = true; }); }
  }
  window.addEventListener('message', (e) => {
    let m = e.data;
    if (typeof m === 'string') { try { m = JSON.parse(m); } catch (err) { return; } }
    if (!m) return;
    if (m.type === 'volume') { volume = Math.min(Math.max(Number(m.value) || 0, 0), 1); applyVolume(); }
    else if (m.type === 'live') {
      const v = !!m.value;
      if (v === live) return;
      live = v;
      if (!live) { cleanup(); txt.textContent = "En attente du partage d'écran"; again(2500); }
      else if (!pc || pc.connectionState !== 'connected') again(100);
    }
    else if (m.type === 'stop') { closed = true; cleanup(); }
  });

  function waitIce(p, ms) {
    return new Promise((resolve) => {
      if (p.iceGatheringState === 'complete') return resolve();
      const t = setTimeout(resolve, ms);
      p.addEventListener('icegatheringstatechange', () => { if (p.iceGatheringState === 'complete') { clearTimeout(t); resolve(); } });
    });
  }
  function cleanup() {
    clearInterval(watchdog);
    if (resource) { try { fetch(resource, { method: 'DELETE', credentials: 'omit', keepalive: true }).catch(() => {}); } catch (e) {} resource = null; }
    if (pc) { try { pc.close(); } catch (e) {} pc = null; }
    video.srcObject = null;
    wait.style.display = 'flex';
  }
  function again(ms) { clearTimeout(timer); if (!closed) timer = setTimeout(connect, ms); }

  async function connect() {
    cleanup();
    if (closed) return;
    if (!/^[a-f0-9]{16,64}$/.test(P)) { txt.textContent = 'Lien de cast invalide'; return; }
    const me = new RTCPeerConnection();
    pc = me;
    const ms = new MediaStream();
    me.addTransceiver('video', { direction: 'recvonly' });
    me.addTransceiver('audio', { direction: 'recvonly' });
    me.addEventListener('track', (e) => {
      // le moins de retard possible : pas de tampon d'avance
      try { e.receiver.playoutDelayHint = 0; } catch (err) {}
      try { e.receiver.jitterBufferTarget = 0; } catch (err) {}
      ms.addTrack(e.track);
      if (video.srcObject !== ms) video.srcObject = ms;
      video.volume = volume;
      video.play().catch(() => { video.muted = true; video.play().catch(() => {}); });
    });
    const shown = () => { if (pc === me && video.videoWidth > 0) wait.style.display = 'none'; };
    video.onplaying = shown; video.onloadeddata = shown; video.onresize = shown;
    me.addEventListener('connectionstatechange', () => {
      if (pc !== me) return;
      const s = me.connectionState;
      if (s === 'failed' || s === 'closed' || s === 'disconnected') again(1500);
    });
    try {
      await me.setLocalDescription(await me.createOffer());
      await waitIce(me, 1500);
      const r = await fetch(BASE + '/live/' + P + '/whep', { method: 'POST', credentials: 'omit', headers: { 'Content-Type': 'application/sdp' }, body: me.localDescription.sdp });
      if (pc !== me) return;
      if (!r.ok) { again(r.status === 401 ? 6000 : 2500); return; }   // 404 = personne ne partage encore
      const loc = r.headers.get('Location');
      resource = loc ? new URL(loc, (BASE || location.origin) + '/live/' + P + '/whep').href : null;
      await me.setRemoteDescription({ type: 'answer', sdp: await r.text() });
      txt.textContent = "Connexion au partage";
      // Avant la première image : on redemande une image de temps en temps.
      // Ensuite : une image FIXE est normale (fenêtre qui ne bouge pas), on ne coupe que si plus AUCUN
      // paquet n'arrive (le caster envoie toujours au moins une piste audio, même muette).
      let started = Date.now(), lastPk = -1, idle = 0;
      watchdog = setInterval(async () => {
        if (pc !== me) return;
        if (wait.style.display !== 'none') {
          if (me.connectionState === 'connected') txt.textContent = "Connecté, en attente d'image";
          if (Date.now() - started > 20000) again(200);
          return;
        }
        if (live !== null) return;   // le jeu nous prévient lui-même quand le partage s'arrête
        try {
          let pk = 0;
          (await me.getStats()).forEach((s) => { if (s.type === 'inbound-rtp') pk += s.packetsReceived || 0; });
          if (pk === lastPk) { if (++idle >= 6) again(200); } else { idle = 0; lastPk = pk; }
        } catch (e) {}
      }, 2000);
    } catch (e) { if (pc === me) again(3000); }
  }
  connect();
})();
</script>
</body>
</html>
NC_EOF_TV_HTML
  cat > "$d/mediamtx.yml" <<'NC_EOF_MEDIAMTX_YML'
# nation_cast — relais WebRTC (MediaMTX). Généré par install_cast.sh
logLevel: info
logDestinations: [stdout]

authMethod: http
authHTTPAddress: http://127.0.0.1:__PORT__/mtx/auth

api: true
apiAddress: 127.0.0.1:9997

rtsp: false
rtmp: false
hls: false
srt: false
moq: false

webrtc: true
webrtcAddress: 127.0.0.1:8889
webrtcAllowOrigins: ["*"]
webrtcTrustedProxies: ["127.0.0.1"]
webrtcLocalUDPAddress: :8189
webrtcLocalTCPAddress: :8189
webrtcIPsFromInterfaces: false
webrtcAdditionalHosts: ["__PUBLIC_IP__"]
# on laisse le temps à l'image d'arriver (fenêtre immobile) avant de démarrer le flux
webrtcTrackGatherTimeout: 10s

paths:
  "~^live/[a-f0-9]{16,64}$":
    overridePublisher: true
NC_EOF_MEDIAMTX_YML
}

# mode test : extrait seulement les fichiers dans un dossier
if [ -n "${NATION_CAST_EXTRACT:-}" ]; then write_files "$NATION_CAST_EXTRACT"; exit 0; fi

[ "$(id -u)" = "0" ] || fail "lance la commande avec sudo."

case "$(uname -m)" in
  x86_64)  ARCH="amd64" ;;
  aarch64) ARCH="arm64" ;;
  *) fail "processeur non géré : $(uname -m)" ;;
esac

IP="${PUBLIC_IP:-}"
if [ -z "$IP" ]; then IP="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}')"; fi
case "$IP" in ""|10.*|192.168.*|172.1[6-9].*|172.2[0-9].*|172.3[0-1].*|127.*) IP="$(curl -4 -fsS --max-time 8 https://ifconfig.me 2>/dev/null || true)" ;; esac
echo "$IP" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' || fail "adresse IP publique introuvable. Relance avec : PUBLIC_IP=ton.ip.du.vps"
HOST="cast.${IP//./-}.nip.io"
say "install_cast.sh version $SCRIPT_VERSION"
say "IP publique : $IP  →  adresse du relais : https://$HOST"

# ---- Node.js (18 ou plus)
NODE_OK=0
if command -v node >/dev/null 2>&1; then
  [ "$(node -p 'parseInt(process.versions.node)')" -ge 18 ] && NODE_OK=1
fi
if [ "$NODE_OK" = "0" ]; then
  say "installation de Node.js…"
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq && apt-get install -y -qq nodejs >/dev/null
  [ "$(node -p 'parseInt(process.versions.node)')" -ge 18 ] || fail "Node.js trop ancien (il faut la version 18 ou plus)."
fi
NODE_BIN="$(command -v node)"
command -v curl >/dev/null 2>&1 || { apt-get update -qq && apt-get install -y -qq curl >/dev/null; }

# ---- fichiers
say "copie des fichiers dans $DIR…"
write_files "$DIR"
sed -i "s/__PORT__/$PORT/; s/__PUBLIC_IP__/$IP/" "$DIR/mediamtx.yml"

# ---- MediaMTX
if [ ! -x "$DIR/mediamtx" ] || [ "$(cat "$DIR/.mtx_version" 2>/dev/null || true)" != "$MTX_VERSION" ]; then
  say "téléchargement de MediaMTX $MTX_VERSION…"
  TMP="$(mktemp -d)"
  curl -fsSL -o "$TMP/m.tgz" "https://github.com/bluenviron/mediamtx/releases/download/${MTX_VERSION}/mediamtx_${MTX_VERSION}_linux_${ARCH}.tar.gz" || fail "téléchargement de MediaMTX impossible."
  tar -xzf "$TMP/m.tgz" -C "$TMP" mediamtx
  systemctl stop nation-cast-relay 2>/dev/null || true
  install -m 0755 "$TMP/mediamtx" "$DIR/mediamtx"
  echo "$MTX_VERSION" > "$DIR/.mtx_version"
  rm -rf "$TMP"
fi

# ---- jeton (conservé si déjà créé)
if [ -f "$DIR/.env" ] && grep -q '^TOKEN=' "$DIR/.env"; then
  TOKEN="$(grep '^TOKEN=' "$DIR/.env" | head -n1 | cut -d= -f2-)"
else
  TOKEN="$(head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n')"
fi
printf 'TOKEN=%s\nPORT=%s\nMTX_API=http://127.0.0.1:9997\n' "$TOKEN" "$PORT" > "$DIR/.env"

id nationcast >/dev/null 2>&1 || useradd --system --no-create-home --shell /usr/sbin/nologin nationcast
chown -R nationcast:nationcast "$DIR"
chmod 600 "$DIR/.env"

# ---- services
cat > /etc/systemd/system/nation-cast.service <<UNIT
[Unit]
Description=Nation Cast - service (sessions + pages)
After=network-online.target
Wants=network-online.target

[Service]
User=nationcast
WorkingDirectory=$DIR
EnvironmentFile=$DIR/.env
ExecStart=$NODE_BIN $DIR/cast.js
Restart=always
RestartSec=3
NoNewPrivileges=true
ProtectSystem=full
ProtectHome=true
PrivateTmp=true

[Install]
WantedBy=multi-user.target
UNIT

cat > /etc/systemd/system/nation-cast-relay.service <<UNIT
[Unit]
Description=Nation Cast - relais video (MediaMTX)
After=network-online.target nation-cast.service
Wants=network-online.target

[Service]
User=nationcast
WorkingDirectory=$DIR
ExecStart=$DIR/mediamtx $DIR/mediamtx.yml
Restart=always
RestartSec=3
LimitNOFILE=65536
NoNewPrivileges=true
ProtectSystem=full
ProtectHome=true
PrivateTmp=true

[Install]
WantedBy=multi-user.target
UNIT

systemctl daemon-reload
systemctl enable -q nation-cast nation-cast-relay
systemctl restart nation-cast
sleep 1
systemctl restart nation-cast-relay

# ---- pare-feu (seulement si ufw est actif)
if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
  ufw allow 8189/udp >/dev/null && ufw allow 8189/tcp >/dev/null
  say "pare-feu : port 8189 (UDP + TCP) ouvert."
fi

# ---- Caddy (https)
[ -f "$CADDYFILE" ] || fail "Caddy introuvable ($CADDYFILE). Le résolveur de nation_media doit être installé d'abord sur ce VPS."
if ! grep -q "$HOST" "$CADDYFILE"; then
  cp "$CADDYFILE" "$CADDYFILE.avant-nation-cast"
  cat >> "$CADDYFILE" <<CADDY

# --- nation_cast (ajouté par install_cast.sh)
$HOST {
	@rtc path_regexp rtc ^/live/[a-f0-9]+/(whip|whep)(/.*)?\$
	handle @rtc {
		reverse_proxy 127.0.0.1:8889 {
			header_down -WWW-Authenticate
		}
	}
	handle {
		reverse_proxy 127.0.0.1:$PORT
	}
}
CADDY
  if caddy validate --config "$CADDYFILE" --adapter caddyfile >/dev/null 2>&1; then
    systemctl reload caddy || systemctl restart caddy
    say "Caddy : route https ajoutée."
  else
    cp "$CADDYFILE.avant-nation-cast" "$CADDYFILE"
    fail "la configuration Caddy a été refusée, l'ancienne a été remise. Envoie-moi le contenu de $CADDYFILE."
  fi
else
  say "Caddy : route déjà en place."
fi

# ---- vérifications
sleep 2
curl -fsS --max-time 5 "http://127.0.0.1:$PORT/health" >/dev/null || fail "le service ne répond pas : sudo journalctl -u nation-cast -n 30"
systemctl is-active -q nation-cast-relay || fail "le relais vidéo ne démarre pas : sudo journalctl -u nation-cast-relay -n 30"
say "attente du certificat https (jusqu'à 1 minute)…"
HTTPS_OK=0
for _ in $(seq 1 20); do
  if curl -fsS --max-time 5 "https://$HOST/health" >/dev/null 2>&1; then HTTPS_OK=1; break; fi
  sleep 3
done

echo
echo "=============================================================="
if [ "$HTTPS_OK" = "1" ]; then echo "  RELAIS PRET ET JOIGNABLE EN HTTPS"; else echo "  Relais installé, mais https pas encore joignable (réessaie dans 2 min :"; echo "  curl https://$HOST/health)"; fi
echo "  Colle ce bloc dans nation_cast/server/config_relay.lua :"
echo
echo "Config.Relay = {"
echo "    url   = 'https://$HOST',"
echo "    token = '$TOKEN',"
echo "}"
echo "=============================================================="
