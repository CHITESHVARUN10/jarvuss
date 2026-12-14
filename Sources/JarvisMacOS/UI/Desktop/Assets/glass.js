(() => {
'use strict';
const $ = (s, r = document) => r.querySelector(s);
const $$ = (s, r = document) => [...r.querySelectorAll(s)];
const esc = v => String(v).replace(/[&<>"']/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' })[c]);
const icon = (n, cls = 'i') => `<svg class="${cls}"><use href="#i-${n}"/></svg>`;
const reduceMotion = matchMedia('(prefers-reduced-motion: reduce)');
let visible = !document.hidden;
/* ------------------------------------------------------------------ data */
const ACCENTS = {
  cobalt: ['Cobalt', '#8ca5ff'], violet: ['Violet', '#a58bff'], mint: ['Mint', '#3ecf8e'],
  coral: ['Coral', '#f27983'], amber: ['Amber', '#e5a93b'], silver: ['Silver', '#c8ccd6']
};
const ORBS = {
  liquid: ['Liquid', 'Polished, fluid chrome'],
  halo: ['Halo', 'A dark core with orbital rings'],
  aurora: ['Aurora', 'Soft layers of moving light'],
  lattice: ['Lattice', 'A precise particle structure'],
  prism: ['Prism', 'Faceted, reflective geometry']
};
const hexRgb = h => [1, 3, 5].map(i => parseInt(h.slice(i, i + 2), 16));

const S = {
  view: 'assistant',
  accent: 'cobalt',
  orb: 'liquid',
  animate: true,
  scale: 1,
  glass: 78,
  contrast: 100,
  listening: false, level: 0, mode: 'command', scope: ''
};

/* ------------------------------------------------------------------ appearance */
function applyLook() {
  const [, hex] = ACCENTS[S.accent];
  const rgb = hexRgb(hex);
  const r = document.documentElement.style;
  r.setProperty('--accent', hex);
  r.setProperty('--accent-rgb', rgb.join(', '));
  r.setProperty('--glass', S.glass / 100);
  r.setProperty('--contrast', S.contrast / 100);
  r.setProperty('--scale', S.scale);
  Orb.accent = rgb;
  $$('.accent-opt').forEach(b => b.setAttribute('aria-checked', b.dataset.a === S.accent));
  $$('.orb-opt').forEach(b => b.setAttribute('aria-checked', b.dataset.o === S.orb));
  $$('#sizeSeg button').forEach(b => b.setAttribute('aria-pressed', +b.dataset.s === S.scale));
  $('#orbName').textContent = ORBS[S.orb][0];
  $('#orbDesc').textContent = ORBS[S.orb][1];
  $('#glassSlider').value = S.glass; $('#glassVal').textContent = S.glass + '%';
  $('#contrastSlider').value = S.contrast; $('#contrastVal').textContent = S.contrast + '%';
  $('#animateOrb').checked = S.animate;
  Orb.main.style = S.orb; Orb.preview.style = S.orb;
  $$('input[type=range]').forEach(fillRange);
  Orb.redrawStatic(); Orb.wake();
}
function fillRange(el) {
  const p = (el.value - el.min) / (el.max - el.min) * 100;
  el.style.setProperty('--val', p + '%');
}

/* ------------------------------------------------------------------ ORB RENDERER (canvas 2D, all five styles) */
const Orb = (() => {
  const list = [];
  const api = { accent: [140, 165, 255], instances: list };
  const mix = (a, b, t) => a.map((v, i) => Math.round(v + (b[i] - v) * t));
  const rgba = (c, a) => `rgba(${c[0]},${c[1]},${c[2]},${a})`;
  const shift = (c, deg) => { // rotate hue
    let [r, g, b] = c.map(v => v / 255); const mx = Math.max(r, g, b), mn = Math.min(r, g, b); let h = 0, s, l = (mx + mn) / 2;
    if (mx === mn) { s = 0; } else { const d = mx - mn; s = l > .5 ? d / (2 - mx - mn) : d / (mx + mn); h = mx === r ? (g - b) / d + (g < b ? 6 : 0) : mx === g ? (b - r) / d + 2 : (r - g) / d + 4; h /= 6; }
    h = (h + deg / 360 + 1) % 1; s = Math.max(s, .45);
    const f = (p, q, t) => { t = (t + 1) % 1; return t < 1 / 6 ? p + (q - p) * 6 * t : t < .5 ? q : t < 2 / 3 ? p + (q - p) * (2 / 3 - t) * 6 : p; };
    const q = l < .5 ? l * (1 + s) : l + s - l * s, p = 2 * l - q;
    return [f(p, q, h + 1 / 3), f(p, q, h), f(p, q, h - 1 / 3)].map(v => Math.round(v * 255));
  };

  // geometry
  const fib = (() => { const n = 170, pts = []; const g = Math.PI * (3 - Math.sqrt(5));
    for (let i = 0; i < n; i++) { const y = 1 - (i / (n - 1)) * 2, r = Math.sqrt(1 - y * y), th = g * i; pts.push([Math.cos(th) * r, y, Math.sin(th) * r]); }
    const edges = new Set();
    pts.forEach((p, i) => { pts.map((q, j) => [j, (p[0] - q[0]) ** 2 + (p[1] - q[1]) ** 2 + (p[2] - q[2]) ** 2]).filter(x => x[0] !== i).sort((a, b) => a[1] - b[1]).slice(0, 4).forEach(([j]) => edges.add(i < j ? i + '-' + j : j + '-' + i)); });
    return { pts, edges: [...edges].map(e => e.split('-').map(Number)) };
  })();
  const ico = (() => { const t = (1 + Math.sqrt(5)) / 2;
    let v = [[-1, t, 0], [1, t, 0], [-1, -t, 0], [1, -t, 0], [0, -1, t], [0, 1, t], [0, -1, -t], [0, 1, -t], [t, 0, -1], [t, 0, 1], [-t, 0, -1], [-t, 0, 1]];
    let f = [[0, 11, 5], [0, 5, 1], [0, 1, 7], [0, 7, 10], [0, 10, 11], [1, 5, 9], [5, 11, 4], [11, 10, 2], [10, 7, 6], [7, 1, 8], [3, 9, 4], [3, 4, 2], [3, 2, 6], [3, 6, 8], [3, 8, 9], [4, 9, 5], [2, 4, 11], [6, 2, 10], [8, 6, 7], [9, 8, 1]];
    const norm = p => { const l = Math.hypot(...p); return p.map(x => x / l); };
    v = v.map(norm);
    // one subdivision for a gem-like cut
    const cache = {}; const mid = (a, b) => { const k = a < b ? a + '_' + b : b + '_' + a; if (cache[k] != null) return cache[k]; v.push(norm(v[a].map((x, i) => (x + v[b][i]) / 2))); return cache[k] = v.length - 1; };
    const nf = []; f.forEach(([a, b, c]) => { const ab = mid(a, b), bc = mid(b, c), ca = mid(c, a); nf.push([a, ab, ca], [b, bc, ab], [c, ca, bc], [ab, bc, ca]); });
    return { v, f: nf };
  })();
  const rot = (p, ax, ay) => { let [x, y, z] = p; let c = Math.cos(ay), s = Math.sin(ay); [x, z] = [x * c + z * s, -x * s + z * c]; c = Math.cos(ax); s = Math.sin(ax); [y, z] = [y * c - z * s, y * s + z * c]; return [x, y, z]; };

  function draw(o, t) {
    const { ctx, canvas } = o; const W = canvas.width, H = canvas.height, cx = W / 2, cy = H / 2;
    const A = api.accent; const lvl = o.listening ? S.level : 0;
    const pulse = 1 + lvl * .07 + (o.state === 'thinking' ? Math.sin(t * 6) * .015 : 0);
    const R = W * .36 * pulse;
    ctx.clearRect(0, 0, W, H);
    // aura
    const ag = ctx.createRadialGradient(cx, cy, R * .7, cx, cy, R * 1.38);
    ag.addColorStop(0, rgba(A, .22 + lvl * .35)); ag.addColorStop(1, rgba(A, 0));
    ctx.fillStyle = ag; ctx.beginPath(); ctx.arc(cx, cy, R * 1.38, 0, 7); ctx.fill();
    STYLES[o.style](ctx, cx, cy, R, t, A, lvl);
  }

  const STYLES = {
    liquid(ctx, cx, cy, R, t, A) {
      ctx.save(); ctx.beginPath(); ctx.arc(cx, cy, R, 0, 7); ctx.clip();
      const base = ctx.createRadialGradient(cx - R * .3, cy - R * .4, R * .05, cx, cy, R * 1.05);
      base.addColorStop(0, rgba(mix(A, [255, 255, 255], .75), 1)); base.addColorStop(.28, rgba(A, 1));
      base.addColorStop(.62, rgba(mix(A, [0, 0, 0], .62), 1)); base.addColorStop(1, 'rgb(3,4,9)');
      ctx.fillStyle = base; ctx.fillRect(cx - R, cy - R, R * 2, R * 2);
      ctx.globalCompositeOperation = 'lighter';
      for (let i = 0; i < 4; i++) { // flowing reflections
        const a = t * (.35 + i * .07) + i * 1.7;
        const x = cx + Math.cos(a) * R * .48, y = cy + Math.sin(a * 1.3) * R * .42;
        const g = ctx.createRadialGradient(x, y, 0, x, y, R * (.55 - i * .06));
        g.addColorStop(0, rgba(i % 2 ? mix(A, [255, 255, 255], .5) : shift(A, 30), .32)); g.addColorStop(1, rgba(A, 0));
        ctx.fillStyle = g; ctx.fillRect(cx - R, cy - R, R * 2, R * 2);
      }
      ctx.globalCompositeOperation = 'source-over';
      // horizon band of chrome
      ctx.save(); ctx.translate(cx, cy); ctx.rotate(Math.sin(t * .4) * .25 - .2);
      const band = ctx.createLinearGradient(0, -R * .2, 0, R * .25);
      band.addColorStop(0, 'rgba(255,255,255,0)'); band.addColorStop(.5, 'rgba(255,255,255,.16)'); band.addColorStop(1, 'rgba(255,255,255,0)');
      ctx.fillStyle = band; ctx.beginPath(); ctx.ellipse(0, R * .05, R * 1.1, R * .22, 0, 0, 7); ctx.fill(); ctx.restore();
      // spec + edge
      const sp = ctx.createRadialGradient(cx - R * .38, cy - R * .48, 0, cx - R * .38, cy - R * .48, R * .32);
      sp.addColorStop(0, 'rgba(255,255,255,.95)'); sp.addColorStop(1, 'rgba(255,255,255,0)');
      ctx.fillStyle = sp; ctx.beginPath(); ctx.ellipse(cx - R * .38, cy - R * .48, R * .3, R * .18, -.6, 0, 7); ctx.fill();
      const rim = ctx.createRadialGradient(cx, cy, R * .78, cx, cy, R);
      rim.addColorStop(0, 'rgba(0,0,0,0)'); rim.addColorStop(1, 'rgba(0,0,0,.55)');
      ctx.fillStyle = rim; ctx.fillRect(cx - R, cy - R, R * 2, R * 2);
      const bounce = ctx.createRadialGradient(cx + R * .2, cy + R * .95, 0, cx + R * .2, cy + R * .95, R * .6);
      bounce.addColorStop(0, rgba(mix(A, [255, 255, 255], .4), .55)); bounce.addColorStop(1, rgba(A, 0));
      ctx.fillStyle = bounce; ctx.fillRect(cx - R, cy - R, R * 2, R * 2);
      ctx.restore();
    },
    halo(ctx, cx, cy, R, t, A, lvl) {
      const rings = [0, 1, 2].map(i => ({ rx: R * (1.18 + i * .12), tilt: .32 + .18 * Math.sin(t * .3 + i * 2), rot: t * (.12 + i * .05) * (i % 2 ? -1 : 1) + i * .9, w: i ? 1.2 : 2, a: i ? .4 : .85 }));
      const ring = (r, front) => { ctx.save(); ctx.translate(cx, cy); ctx.rotate(r.rot); ctx.beginPath(); ctx.ellipse(0, 0, r.rx, r.rx * r.tilt, 0, front ? 0 : Math.PI, front ? Math.PI : Math.PI * 2);
        ctx.strokeStyle = rgba(mix(A, [255, 255, 255], .55), r.a * (front ? 1 : .35)); ctx.lineWidth = r.w * (ctx.canvas.width / 180); ctx.stroke(); ctx.restore(); };
      rings.forEach(r => ring(r, false));
      const core = ctx.createRadialGradient(cx - R * .25, cy - R * .3, R * .05, cx, cy, R * .82);
      core.addColorStop(0, 'rgb(46,50,64)'); core.addColorStop(.55, 'rgb(12,14,20)'); core.addColorStop(1, 'rgb(2,3,6)');
      ctx.fillStyle = core; ctx.beginPath(); ctx.arc(cx, cy, R * .8, 0, 7); ctx.fill();
      const edge = ctx.createRadialGradient(cx, cy, R * .62, cx, cy, R * .82);
      edge.addColorStop(0, rgba(A, 0)); edge.addColorStop(1, rgba(A, .55 + lvl * .4));
      ctx.fillStyle = edge; ctx.beginPath(); ctx.arc(cx, cy, R * .8, 0, 7); ctx.fill();
      rings.forEach(r => ring(r, true));
      const r0 = rings[0], a = t * .9, px = Math.cos(a) * r0.rx, py = Math.sin(a) * r0.rx * r0.tilt;
      ctx.save(); ctx.translate(cx, cy); ctx.rotate(r0.rot);
      if (Math.sin(a) > 0) { const g = ctx.createRadialGradient(px, py, 0, px, py, R * .1); g.addColorStop(0, 'rgba(255,255,255,1)'); g.addColorStop(1, rgba(A, 0)); ctx.fillStyle = g; ctx.beginPath(); ctx.arc(px, py, R * .1, 0, 7); ctx.fill(); }
      ctx.restore();
    },
    aurora(ctx, cx, cy, R, t, A) {
      ctx.save(); ctx.beginPath(); ctx.arc(cx, cy, R, 0, 7); ctx.clip();
      ctx.fillStyle = rgba(mix(A, [0, 0, 0], .88), 1); ctx.fillRect(cx - R, cy - R, R * 2, R * 2);
      ctx.globalCompositeOperation = 'lighter';
      const cols = [A, shift(A, 40), shift(A, -50), mix(A, [255, 255, 255], .5), shift(A, 120)];
      cols.forEach((c, i) => { const a = t * (.22 + i * .05) + i * 1.25;
        const x = cx + Math.cos(a) * R * .45, y = cy + Math.sin(a * .8 + i) * R * .45, rr = R * (.75 - i * .06);
        const g = ctx.createRadialGradient(x, y, 0, x, y, rr); g.addColorStop(0, rgba(c, .5)); g.addColorStop(1, rgba(c, 0));
        ctx.fillStyle = g; ctx.fillRect(cx - R, cy - R, R * 2, R * 2); });
      ctx.globalCompositeOperation = 'source-over';
      for (let i = 0; i < 3; i++) { // ribbons
        ctx.beginPath(); for (let k = 0; k <= 40; k++) { const x = cx - R + (k / 40) * 2 * R; const y = cy + Math.sin(k * .25 + t * (.6 + i * .2) + i * 2) * R * .22 + (i - 1) * R * .3; k ? ctx.lineTo(x, y) : ctx.moveTo(x, y); }
        ctx.strokeStyle = rgba(mix(A, [255, 255, 255], .6), .18); ctx.lineWidth = R * .05; ctx.stroke(); }
      const sh = ctx.createRadialGradient(cx - R * .3, cy - R * .35, R * .1, cx, cy, R);
      sh.addColorStop(0, 'rgba(255,255,255,.18)'); sh.addColorStop(.6, 'rgba(0,0,0,0)'); sh.addColorStop(1, 'rgba(0,0,0,.6)');
      ctx.fillStyle = sh; ctx.fillRect(cx - R, cy - R, R * 2, R * 2);
      ctx.restore();
    },
    lattice(ctx, cx, cy, R, t, A) {
      const ay = t * .25, ax = .35 + Math.sin(t * .2) * .15;
      const P = fib.pts.map(p => rot(p, ax, ay)).map(([x, y, z]) => { const k = 1 / (1.9 - z * .35); return [cx + x * R * k * 1.6, cy + y * R * k * 1.6, z]; });
      const W = ctx.canvas.width / 180;
      // Batched by depth band: a handful of strokes and fills per frame
      // instead of one per edge (~400) and one per point (~170).
      const BANDS = 4, band = z => Math.min(BANDS - 1, Math.max(0, Math.floor(z * BANDS)));
      const edge = mix(A, [255, 255, 255], .5);
      const drawEdges = front => {
        const paths = front ? Array.from({ length: BANDS }, () => new Path2D()) : [new Path2D()];
        for (const [a, b] of fib.edges) {
          const z = (P[a][2] + P[b][2]) / 2; if ((z >= 0) !== front) continue;
          const path = paths[front ? band(z) : 0]; path.moveTo(P[a][0], P[a][1]); path.lineTo(P[b][0], P[b][1]);
        }
        ctx.lineWidth = W * .8;
        paths.forEach((path, i) => { ctx.strokeStyle = rgba(edge, front ? .14 + (i + .5) / BANDS * .3 : .07); ctx.stroke(path); });
      };
      drawEdges(false);
      const back = new Path2D();
      for (const p of P) if (p[2] < 0) { back.moveTo(p[0] + W * 1.1, p[1]); back.arc(p[0], p[1], W * 1.1, 0, 7); }
      ctx.fillStyle = rgba(A, .25); ctx.fill(back);
      const core = ctx.createRadialGradient(cx, cy, 0, cx, cy, R * .82); core.addColorStop(0, rgba(mix(A, [0, 0, 0], .7), .9)); core.addColorStop(1, 'rgba(3,5,10,.6)');
      ctx.fillStyle = core; ctx.beginPath(); ctx.arc(cx, cy, R * .8, 0, 7); ctx.fill();
      drawEdges(true);
      const dots = Array.from({ length: BANDS }, () => new Path2D());
      for (const p of P) if (p[2] >= 0) { const r = W * (1.2 + p[2] * 1.3); const d = dots[band(p[2])]; d.moveTo(p[0] + r, p[1]); d.arc(p[0], p[1], r, 0, 7); }
      dots.forEach((d, i) => { const z = (i + .5) / BANDS; ctx.fillStyle = rgba(mix(A, [255, 255, 255], .6 * z), .55 + z * .45); ctx.fill(d); });
    },
    prism(ctx, cx, cy, R, t, A) {
      const ay = t * .3, ax = .4 + Math.sin(t * .25) * .2;
      const V = ico.v.map(p => rot(p, ax, ay));
      const L = (() => { const l = [-.45, -.6, .66]; const n = Math.hypot(...l); return l.map(x => x / n); })();
      const faces = ico.f.map(f => { const [a, b, c] = f.map(i => V[i]);
        const u = b.map((x, i) => x - a[i]), v = c.map((x, i) => x - a[i]);
        let n = [u[1] * v[2] - u[2] * v[1], u[2] * v[0] - u[0] * v[2], u[0] * v[1] - u[1] * v[0]]; const nl = Math.hypot(...n); n = n.map(x => x / nl);
        return { f, n, z: (a[2] + b[2] + c[2]) / 3 }; }).filter(F => F.n[2] > 0).sort((p, q) => p.z - q.z);
      faces.forEach(F => { const d = Math.max(0, F.n[0] * L[0] + F.n[1] * L[1] + F.n[2] * L[2]);
        const spec = Math.pow(d, 14); const tone = .18 + d * .78;
        let c = mix([4, 5, 10], A, tone); c = mix(c, [255, 255, 255], spec * .85 + (F.n[0] > .3 ? .08 : 0));
        ctx.fillStyle = rgba(c, 1); ctx.strokeStyle = rgba(mix(A, [255, 255, 255], .7), .18 + spec * .5); ctx.lineWidth = ctx.canvas.width / 360;
        ctx.beginPath(); F.f.forEach((i, k) => { const p = V[i]; const x = cx + p[0] * R * 1.02, y = cy + p[1] * R * 1.02; k ? ctx.lineTo(x, y) : ctx.moveTo(x, y); }); ctx.closePath(); ctx.fill(); ctx.stroke(); });
    }
  };

  api.add = (canvas, style, opts = {}) => { const o = { canvas, ctx: canvas.getContext('2d'), style, state: 'idle', listening: false, ...opts }; list.push(o); draw(o, 3.1); return o; };
  api.redrawStatic = () => { if (!S.animate || reduceMotion.matches) list.forEach(o => draw(o, 3.1)); else list.forEach(o => { if (!o.canvas.offsetParent) draw(o, 3.1); }); };
  // Frames are requested only when one is due: 30 fps at rest, 60 while
  // listening or thinking. A per-refresh requestAnimationFrame loop keeps
  // WebKit rendering at the display rate (up to 120 Hz) even when nothing
  // changes; with no orb on screen the loop drops to a cheap 400 ms check.
  const t0 = performance.now();
  let timer = 0;
  const schedule = ms => { if (!timer) timer = setTimeout(() => { timer = 0; requestAnimationFrame(tick); }, ms); };
  const tick = now => {
    const still = !S.animate || reduceMotion.matches;
    const shown = visible && !document.hidden ? list.filter(o => o.canvas.offsetParent) : [];
    const moving = shown.filter(o => !still || o.listening || o.state !== 'idle');
    const t = (now - t0) / 1000;
    for (const o of moving) draw(o, still ? 3.1 + Math.sin(t) * .02 : t * (o.state === 'thinking' ? 2.2 : 1) + 3.1);
    const active = moving.some(o => o.listening || o.state !== 'idle');
    schedule(moving.length ? (active ? 1000 / 60 : 1000 / 30) : 400);
  };
  api.wake = () => { clearTimeout(timer); timer = 0; requestAnimationFrame(tick); };
  schedule(0);
  return api;
})();

Orb.main = Orb.add($('#orbMain'), S.orb);
Orb.preview = Orb.add($('#orbPreview'), S.orb);

const titles = {assistant:'Assistant', voice:'Voice & Speech', routines:'Routines', activity:'Activity', appearance:'Appearance', settings:'Settings'};
const names = {whisper:'Whisper Turbo', apple:'Apple Speech', moonshine:'Moonshine v2 Medium', speedasr:'SpeedASR v1', fluid:'Fluid Speech Pro'};
const text = (selector, value) => { const node = $(selector); if (node.textContent !== String(value)) node.textContent = value; };
let state, settingsTab = 'general', voiceTab = 'recognition';
let toastTimer;
function toast(message) {
  text('#toast span', message); $('#toast').classList.add('show');
  clearTimeout(toastTimer); toastTimer = setTimeout(() => $('#toast').classList.remove('show'), 2200);
}
async function act(action, payload = {}) {
  try { return await native(action, payload); }
  catch (error) { toast(error.message || String(error)); }
}
const pref = (key, value) => act('setting', {key, value});
function press(segment, attribute, value) {
  $$('button', segment).forEach(button => button.setAttribute('aria-pressed', button.dataset[attribute] === String(value)));
}
function segment(selector, attribute, change) {
  const root = $(selector);
  root.addEventListener('click', e => {
    const button = e.target.closest('button');
    if (!button || !root.contains(button)) return;
    const value = button.dataset[attribute]; press(root, attribute, value); change(value);
  });
}
function navigate(section, tab, notify = true) {
  if (!Object.hasOwn(titles, section)) return;
  const entering = S.view !== section;
  S.view = section;
  if (section === 'settings') {
    const next = ['general','setup','about'].includes(tab) ? tab : settingsTab;
    if (entering || settingsTab !== next) closeSub();
    settingsTab = next;
    press($('#settingsSeg'), 'tab', next);
    ['general','setup','about'].forEach(k => $('#set-' + k).classList.toggle('hidden', k !== next));
  }
  if (section === 'voice') {
    voiceTab = ['recognition','dictation'].includes(tab) ? tab : voiceTab;
    press($('#voiceSeg'), 'tab', voiceTab);
    ['recognition','dictation'].forEach(k => $('#voice-' + k).classList.toggle('hidden', k !== voiceTab));
  }
  $$('.view').forEach(view => view.classList.toggle('active', view.id === 'view-' + section));
  $$('.nav button').forEach(button => button.dataset.view === section ? button.setAttribute('aria-current','page') : button.removeAttribute('aria-current'));
  text('#viewTitle', titles[section]);
  if (section === 'activity' && entering) renderActivity();
  if (notify) act('navigate', {section, tab: section === 'voice' ? voiceTab : section === 'settings' ? settingsTab : ''});
  Orb.redrawStatic(); Orb.wake();
}
$$('.nav button, [data-go]').forEach(button => button.onclick = () => navigate(button.dataset.view || button.dataset.go));
segment('#voiceSeg', 'tab', tab => navigate('voice', tab));
segment('#settingsSeg', 'tab', tab => navigate('settings', tab));
for (const [id, className] of [['tglSidebar','no-sidebar'], ['tglInspector','no-inspector']]) {
  document.getElementById(id).onclick = event => event.currentTarget.setAttribute('aria-pressed', !$('#win').classList.toggle(className));
}
$$('[data-window]').forEach(button => button.onclick = () => act('window', {operation:button.dataset.window}));
$$('[data-native]').forEach(button => button.onclick = () => act(button.dataset.native));

const meter = $('#meter');
meter.innerHTML = '<i></i>'.repeat(28);
const meterBars = [...meter.children];
function renderMeter(level) {
  S.level = level;
  const active = Math.round(Math.max(0, Math.min(1, level)) * meterBars.length);
  meterBars.forEach((bar, index) => {
    bar.classList.toggle('on', index < active);
    bar.style.height = index < active ? (6 + (index * 7 % 10)) + 'px' : '4px';
  });
}
function renderAssistant(a) {
  S.listening = a.live;
  Orb.main.listening = a.live;
  Orb.main.state = a.working ? 'thinking' : 'idle';
  Orb.wake();
  $('#liveToggle').checked = a.live;
  $('#orbBtn').setAttribute('aria-pressed', a.live);
  $('#orbBtn').setAttribute('aria-label', a.live ? 'Stop live listening' : 'Start live listening');
  $('#presence').classList.toggle('listening', a.live);
  $('#micDot').classList.toggle('live', a.mic);
  text('#micText', a.live ? (a.handsFree ? 'Listening for “Jarvis”' : 'Listening') : a.mic ? 'Microphone on' : 'Microphone off');
  $('#engLiveWrap').classList.toggle('hidden', !a.live);
  text('#engLive', names[a.liveEngine] ?? a.liveEngine);
  const standby = !a.live && !a.mic && !a.working && a.title === 'Ready for a command';
  text('#presTitle', standby ? 'Ready when you are' : a.title);
  text('#presSub', standby && !a.error ? 'Run a command, find a file, or dictate at your cursor. Tap the orb to listen hands-free.' : a.subtitle);
  $('#handsFree').value = a.handsFree ? 'on' : 'off';
  $('#handsFree').disabled = !a.live || (!a.canUseVoiceMode && !a.handsFree);
  if (!a.mic) renderMeter(0);
  Orb.redrawStatic();
}
$('#orbBtn').onclick = () => act('live', {enabled:!S.listening});
$('#liveToggle').onchange = event => act('live', {enabled:event.target.checked});
$('#handsFree').onchange = event => act('handsFree', {enabled:event.target.value === 'on'});
$('#volSlider').oninput = event => { fillRange(event.target); text('#volVal', event.target.value + '%'); };
$('#volSlider').onchange = event => act('volume', {level:Number(event.target.value)});
function renderVolume(volume) {
  const slider = $('#volSlider');
  slider.disabled = !volume.writable;
  if (document.activeElement !== slider) {
    slider.value = volume.level ?? 0; fillRange(slider);
    text('#volVal', volume.level === null ? '—' : volume.level + '%');
  }
}

const stream = $('#stream');
const input = $('#cmdInput');
const now = () => new Date().toLocaleTimeString([], {hour:'numeric', minute:'2-digit'});
const pendingTurns = new Map();
function addTurn(command, source) {
  $('#view-assistant').classList.add('has-stream');
  const turn = document.createElement('div'); turn.className = 'turn';
  turn.innerHTML = `<div class="said"><div class="said-bubble">${esc(command)}</div><small>${esc(source)}, ${now()}</small></div>
    <div class="reply"><span class="reply-mark"></span><div class="reply-body"><div class="steps"><div class="step"><span class="st"><span class="spinner"></span></span>Understanding…</div></div></div></div>`;
  stream.append(turn);
  while (stream.children.length > 50) {
    pendingTurns.delete(stream.firstElementChild.dataset.requestId);
    stream.firstElementChild.remove();
  }
  stream.scrollTop = stream.scrollHeight;
  return turn;
}
function commandResult(result) {
  const turn = pendingTurns.get(result.id) ?? addTurn(result.command, 'Command');
  pendingTurns.delete(result.id);
  const body = $('.reply-body', turn);
  const success = result.outcome === 'success';
  const badge = success ? 'Handled' : result.outcome === 'cancelled' ? 'Cancelled' : 'Needs attention';
  body.innerHTML = `<div class="reply-text">${esc(result.message)}</div>
    ${result.steps.length ? `<div class="steps">${result.steps.map(step => `<div class="step ${success ? 'done' : 'fail'}"><span class="st">${icon(success ? 'check' : 'x')}</span>${esc(step)}</div>`).join('')}</div>` : ''}
    <div class="reply-meta"><span class="badge ${success ? 'accent' : 'bad'}">${badge}</span><span class="tab">${Number(result.ms)} ms total</span>
      <span class="reply-actions">${result.steps.some(step => step.startsWith('File search:')) ? '<button class="btn sm quiet" data-files>Show results</button>' : ''}<button class="btn sm quiet" data-correct>${icon('edit')}Correct</button></span></div>
    <form class="correct-box hidden"><input class="field" placeholder="What should Jarvis have done?" maxlength="4096" required aria-label="Correction"><button class="btn sm primary">Save correction</button></form>`;
  const form = $('.correct-box', body);
  $('[data-correct]', body).onclick = () => { if (!form.classList.toggle('hidden')) $('input',form).focus(); };
  $('[data-files]', body)?.addEventListener('click', () => openSpot());
  form.onsubmit = async event => {
    event.preventDefault();
    const intended = $('input',form).value.trim();
    if (intended && await act('correction', {requestID:result.id ?? '', heard:result.command, intended})) {
      form.classList.add('hidden'); toast('Correction saved on this Mac');
    }
  };
  stream.scrollTop = stream.scrollHeight;
}
async function runCommand(command, source = 'Typed') {
  const clean = command.trim();
  if (!clean) return;
  const id = crypto.randomUUID().toUpperCase();
  const el = addTurn(clean, source);
  el.dataset.requestId = id;
  pendingTurns.set(id, el);
  const status = await act('command', {text:clean, id});
  if (status === 'recovery') {
    commandResult({id, command:clean, outcome:'success', message:'Display recovery started.', steps:[], ms:0});
  } else if (status !== 'queued') {
    pendingTurns.delete(id);
    el.remove(); if (!stream.children.length) $('#view-assistant').classList.remove('has-stream');
  } else {
    setTimeout(() => {
      if (pendingTurns.has(id) && el.isConnected) $('.reply-body',el).textContent = 'Waiting for a command result…';
    }, 60000);
  }
}
async function formatTypedDictation(value) {
  const turn = addTurn(value.trim(), 'Dictation');
  const result = await act('formatText', {text:value.trim()});
  const body = $('.reply-body', turn);
  if (typeof result !== 'string') {
    turn.remove(); if (!stream.children.length) $('#view-assistant').classList.remove('has-stream');
    return;
  }
  body.innerHTML = '<div class="reply-text"></div><div class="reply-meta"><span class="badge accent">Formatted</span><span class="reply-actions"><button class="btn sm quiet">Copy</button></span></div>';
  $('.reply-text', body).textContent = result;
  $('button', body).onclick = () => copyText(result);
}
input.oninput = () => { $('#sendBtn').disabled = !input.value.trim(); };
$('#composer').onsubmit = event => {
  event.preventDefault();
  if (!input.value.trim()) return;
  if (S.mode === 'dictation') formatTypedDictation(input.value);
  else runCommand(input.value);
  input.value = ''; input.oninput();
};
segment('#modeSeg', 'mode', mode => {
  S.mode = mode;
  input.placeholder = mode === 'dictation' ? 'Type text to format as a dictation' : 'Type a command or ask Jarvis';
  $('#recordBtn').setAttribute('aria-label', mode === 'dictation' ? 'Record dictation' : 'Record a command');
  $('#recordBtn').title = mode === 'dictation' ? 'Record dictation (⌘⇧D)' : 'Record a voice command (⌘⇧A)';
  input.focus();
});
$$('[data-run]').forEach(button => button.onclick = () => runCommand(button.dataset.run, 'Suggestion'));
$$('[data-fill]').forEach(button => button.onclick = () => { input.value = button.dataset.fill; input.oninput(); input.focus(); });
$('#newSession').onclick = async () => {
  await act('newSession'); pendingTurns.clear(); stream.replaceChildren();
  $('#view-assistant').classList.remove('has-stream'); input.value = ''; input.oninput(); input.focus();
};
$('#recordBtn').onclick = () => act('record', {mode:S.mode});
$('#tryDictation').onclick = () => act('record', {mode:'dictation'});

function renderRecent(recent) {
  const list = $('#recent');
  list.innerHTML = recent.length ? recent.slice(0, 6).map(command =>
    `<button data-r="${esc(command)}">${icon('bolt')}<span>${esc(command)}</span><em>Run</em></button>`).join('') : '<div class="empty-note">Commands you run appear here.</div>';
  list.querySelectorAll('button').forEach(button => button.onclick = () => { navigate('assistant'); runCommand(button.dataset.r, 'Recent'); });
}
function renderFolders(folders) {
  const list = $('#folders');
  const options = [{name:'All locations', path:''}, ...folders];
  if (!options.some(folder => folder.path === S.scope)) S.scope = '';
  list.innerHTML = options.map(({name,path,custom}) =>
    `<button class="folder" role="radio" aria-checked="${path === S.scope}" data-f="${esc(path)}">${icon('folder')}<span>${esc(name)}${custom ? `<small>${esc(path)}</small>` : ''}</span>${icon('check','i chk')}</button>`).join('');
  list.querySelectorAll('button').forEach(button => button.onclick = () => {
    S.scope = button.dataset.f;
    list.querySelectorAll('button').forEach(option => option.setAttribute('aria-checked', option === button));
  });
}

let answerTimer;
function answer({title, text:value, meta, duration}) {
  text('#answerLabel', title); text('#answerVal', value); text('#answerMeta', meta ?? '');
  $('#answer').classList.add('show'); clearTimeout(answerTimer);
  answerTimer = setTimeout(() => $('#answer').classList.remove('show'), Number(duration) || 6000);
}
$('#answerClose').onclick = () => $('#answer').classList.remove('show');
const DICT_SAMPLE = {
  formatted: 'Let’s move the design review to Thursday at 10 AM. Please send the updated prototype before the meeting so everyone has time to look at the layout and native controls.',
  original: 'lets move the design review to thursday at ten am please send the updated prototype before the meeting so everyone has time to look at the layout and native controls'
};
let showOriginalPreview = false;
function renderPreview() {
  const phase = $('#pvPhase').value;
  const root = $('#hudPreview');
  const mode = $('#pvMode').value;
  root.classList.toggle('hud-result', phase === 'result' && mode === 'dictation');
  root.innerHTML = glassHUD({mode, phase, original:showOriginalPreview, hasOriginal:true,
    commandMeta:'212 ms',
    message:mode === 'command' ? 'Opened jarvis_code in Visual Studio Code.' : DICT_SAMPLE[showOriginalPreview ? 'original' : 'formatted']});
  for (const [i, bar] of Array.from(root.querySelectorAll('.wave i')).entries()) {
    bar.style.height = (3 + Math.sin(i / 55 * Math.PI) * (4 + (i * 13 % 15))) + 'px';
  }
}
for (const id of ['#pvMode','#pvPhase']) $(id).onchange = () => { showOriginalPreview = false; renderPreview(); };
$('#hudPreview').onclick = event => {
  const operation = event.target.closest('[data-hud]')?.dataset.hud;
  if (operation === 'finish') { $('#pvPhase').value = 'processing'; renderPreview(); }
  if (operation === 'orig') { showOriginalPreview = !showOriginalPreview; renderPreview(); }
  if (operation === 'copy') copyText(DICT_SAMPLE[showOriginalPreview ? 'original' : 'formatted']);
};
async function copyText(value) {
  if (value && await act('copy', {text:value})) toast('Copied to clipboard');
}
let dictation = {formatted:'', original:''}, dictView = 'formatted';
function renderDictation() {
  const originalButton = $('#dictSeg [data-v="original"]');
  originalButton.disabled = !dictation.original;
  if (originalButton.disabled) dictView = 'formatted';
  press($('#dictSeg'), 'v', dictView);
  const value = dictation[dictView];
  text('#dictText', value || 'Your last dictation will appear here.');
  $('#dictText').classList.toggle('orig', dictView === 'original');
  text('#dictWords', value ? value.trim().split(/\s+/).length + ' words' : '');
  $('#copyDict').disabled = !value;
}
segment('#dictSeg', 'v', mode => { dictView = mode; renderDictation(); });
$('#copyDict').onclick = () => copyText(dictation[dictView]);

const voicePrint = Orb.add($('#voiceprint'), 'lattice');
function renderVoice(voice) {
  const active = voice.phase === 'active' || voice.phase === 'preparing';
  voicePrint.listening = voice.phase === 'active';
  Orb.wake();
  for (const [id, label] of [['#profileBadge',voice.ready ? 'Profile ready' : 'No profile yet'], ['#inspProfile',voice.ready ? 'Ready' : 'Not set']]) {
    text(id, label); $(id).classList.toggle('ok', voice.ready);
  }
  $('#enrollFlow').classList.toggle('hidden', !active);
  $('#enrollStart').classList.toggle('hidden', active || voice.ready);
  $('#enrollStart').disabled = voice.resetting;
  text('#enrollStart', voice.phase === 'paused' ? 'Resume enrollment' : 'Start enrollment');
  $('#enrollRetrain').disabled = active || !voice.ready || voice.resetting;
  $('#enrollClear').disabled = active || (!voice.ready && !voice.count) || voice.resetting;
  text('#enrollBlurb', voice.ready ? 'Jarvis recognises your voice. Retrain if your setup or microphone changes.' :
    `Read ${voice.phrases} short phrases, ${voice.repetitions === 3 ? 'three' : voice.repetitions} times each. It takes about four minutes and the profile never leaves this Mac.`);
  text('#enrollStep', `Phrase ${Math.min(voice.index + 1, voice.phrases)} of ${voice.phrases}`);
  text('#enrollPhrase', voice.phrase ? `“${voice.phrase}”` : '');
  text('#enrollHint', voice.notice || 'Read the phrase aloud.');
  const total = voice.phrases * voice.repetitions;
  $('#enrollBar').setAttribute('aria-valuemax', total);
  $('#enrollBar').setAttribute('aria-valuenow', voice.count);
  $('#enrollBar > div').style.width = (total ? Math.min(100, 100 * voice.count / total) : 0) + '%';
  $$('#enrollSamples i').forEach((sample, i) => sample.classList.toggle('on', i < voice.matches));
  $('#enrollRec').classList.toggle('hidden', !voice.awaiting);
  text('#enrollRec', 'Next phrase');
  $('#simSlider').disabled = !voice.ready;
  controlValue('simSlider', voice.threshold); updateThreshold();
}
for (const [selector, operation] of [['#enrollStart','start'],['#enrollPause','pause'],['#enrollRetrain','retrain'],['#enrollClear','clear']]) {
  $(selector).onclick = () => act('enrollment', {operation});
}
$('#enrollRec').onclick = () => act('nextPhrase');
function updateThreshold() {
  const slider = $('#simSlider'); text('#simVal', Number(slider.value).toFixed(2)); fillRange(slider);
}
$('#simSlider').oninput = updateThreshold;
$('#simSlider').onchange = event => pref('threshold', event.target.value);

function bindPreferences(root) {
  $$('[data-pref]', root).forEach(control => control.onchange = () => {
    const {pref:key} = control.dataset;
    if (!control.checkValidity() || (control.type === 'number' && control.value === '')) {
      if (state) control.value = state.preferences[key]; return;
    }
    const value = control.type === 'checkbox' ? control.checked : control.value;
    $$('[data-pref="' + key + '"]').forEach(peer => { if (peer !== control && peer.type === 'checkbox') peer.checked = value; });
    pref(key, value);
  });
}
function renderPreferences(preferences) {
  $$('[data-pref]').forEach(control => {
    const value = preferences[control.dataset.pref];
    if (value === undefined) return;
    if (control.type === 'checkbox') control.checked = value;
    else if (control !== document.activeElement) control.value = value;
  });
  for (const id of ['#engShortcut','#buildSpeech']) text(id, names[preferences.shortcutEngine] ?? preferences.shortcutEngine);
  text('#engIntent', preferences.rust ? 't5-small on Rust' : 'System routing');
}

function setAppearance(appearance) {
  const preset = Object.keys(ACCENTS).find(key => ACCENTS[key][1] === appearance.hex);
  Object.assign(S, {accent:preset ?? 'cobalt', orb:appearance.orb, animate:appearance.motion,
    scale:Number(appearance.scale), glass:Math.round(appearance.glass * 100), contrast:Math.round(appearance.contrast * 100)});
  applyLook();
}
async function changeAppearance(key, value) {
  const result = await act('appearance', {key, value:typeof value === 'boolean' ? value : String(value)});
  if (result) setAppearance(result);
}
$('#accents').innerHTML = Object.entries(ACCENTS).map(([key,[name,hex]]) =>
  `<button class="accent-opt" role="radio" data-a="${key}" style="--c:${hex}" aria-checked="false"><i></i>${name}</button>`).join('');
$$('.accent-opt').forEach(button => button.onclick = () => changeAppearance('accent', button.dataset.a));
$('#orbGrid').innerHTML = Object.entries(ORBS).map(([key,[name]]) =>
  `<button class="orb-opt" role="radio" data-o="${key}" aria-checked="false"><canvas width="144" height="144"></canvas>${name}</button>`).join('');
$$('.orb-opt').forEach(button => {
  Orb.add($('canvas',button), button.dataset.o);
  button.onclick = () => changeAppearance('orb', button.dataset.o);
});
segment('#sizeSeg', 's', scale => changeAppearance('scale', scale));
for (const [selector, key] of [['#glassSlider','glass'],['#contrastSlider','contrast']]) {
  $(selector).oninput = event => { S[key] = Number(event.target.value); applyLook(); };
  $(selector).onchange = event => changeAppearance(key, event.target.value);
}
$('#animateOrb').onchange = event => changeAppearance('motion', event.target.checked);
$('#resetLook').onclick = async () => {
  const result = await act('resetAppearance');
  if (result) { setAppearance(result); toast('Appearance reset'); }
};
const win = $('#win');
const sheetScrim = $('#sheetScrim');
const spotScrim = $('#spotScrim');
let sheetFocus, spotFocus;
function setModal(modal, open) {
  modal.classList.toggle('open', open); modal.inert = !open;
  win.inert = !sheetScrim.inert || !spotScrim.inert;
}
function sheet(title, body, foot, buttons) {
  sheetFocus = document.activeElement;
  text('#sheetTitle', title); $('#sheetBody').innerHTML = body;
  $('#sheetFoot').innerHTML = `<span>${esc(foot)}</span><span class="acts"></span>`;
  for (const [label, className, onClick] of buttons) {
    const button = document.createElement('button');
    button.type = 'button'; button.className = 'btn ' + className;
    button.textContent = label; button.onclick = onClick; $('#sheetFoot .acts').append(button);
  }
  setModal(sheetScrim, true);
  ($('#sheetBody input, #sheetBody select, #sheetBody button') || $('#sheetClose')).focus();
}
function closeSheet() { setModal(sheetScrim, false); sheetFocus?.focus(); }
$('#sheetClose').onclick = closeSheet;
sheetScrim.onmousedown = event => { if (event.target === sheetScrim) closeSheet(); };

let routines = [], actionTypes = [];
function actionType(id) { return actionTypes.find(type => type.type === id); }
function actionIcon(type) {
  if (type.includes('website')) return 'globe';
  if (type.includes('app')) return 'app';
  if (type.includes('folder')) return 'folder';
  if (type.includes('file')) return 'doc';
  if (type.startsWith('play_')) return 'music';
  return 'bolt';
}
function renderRoutines() {
  const list = $('#routineList');
  list.innerHTML = routines.length ? routines.map(r => `<article class="routine ${r.enabled ? '' : 'off'}" data-id="${esc(r.id)}">
    <div><h3>Say <q>${esc(r.trigger)}</q></h3><div class="sub">${r.actions.length} steps${r.offPhrase ? `, off phrase “${esc(r.offPhrase)}”` : ''}${r.actions.some(a => a.requires) ? ', stops if a required step fails' : ''}</div></div>
    <div class="routine-actions">
      <button class="btn sm quiet icon" data-r="run" ${r.enabled ? '' : 'disabled'} title="Run now" aria-label="Run ${esc(r.trigger)}">${icon('play')}</button>
      <button class="btn sm quiet icon" data-r="edit" title="Edit" aria-label="Edit ${esc(r.trigger)}">${icon('edit')}</button>
      <button class="btn sm quiet icon" data-r="delete" title="Delete" aria-label="Delete ${esc(r.trigger)}">${icon('trash')}</button>
      <label class="switch" style="margin-left:6px"><input type="checkbox" data-r="toggle" ${r.enabled ? 'checked' : ''} aria-label="Enable ${esc(r.trigger)}"><span></span></label>
    </div>
    <div class="chain">${r.actions.map((a,i) => `${i ? '<span class="link-line"></span>' : ''}<span class="node">${icon(actionIcon(a.type))}${esc(a.target || actionType(a.type)?.title || a.type)}</span>`).join('')}</div>
  </article>`).join('') : '<div class="group empty-state"><b>No routines yet</b>Create one to open apps, folders and music with a single phrase.</div>';
}
$('#routineList').onclick = event => {
  const button = event.target.closest('button[data-r]');
  if (!button) return;
  const routine = routines.find(r => r.id === button.closest('.routine').dataset.id);
  if (!routine) return;
  if (button.dataset.r === 'edit') openRoutine(routine);
  if (button.dataset.r === 'delete') act('deleteRoutine', {id:routine.id});
  if (button.dataset.r === 'run') { navigate('assistant'); act('runRoutine', {id:routine.id}); }
};
$('#routineList').onchange = event => {
  if (event.target.dataset.r === 'toggle') act('toggleRoutine', {id:event.target.closest('.routine').dataset.id, enabled:event.target.checked});
};
$('#newRoutine').onclick = () => openRoutine(null);
function openRoutine(routine) {
  const actions = routine ? routine.actions.map(action => ({...action})) : [{type:'command',target:'',requires:false}];
  sheet(routine ? 'Edit routine' : 'New routine', `
    <div class="fl"><label for="rtTrig">Trigger phrase</label><input class="field" id="rtTrig" maxlength="256" value="${esc(routine?.trigger ?? '')}" placeholder="Focus time"></div>
    <div class="fl"><label for="rtOff">Off phrase (optional)</label><input class="field" id="rtOff" maxlength="256" value="${esc(routine?.offPhrase ?? '')}" placeholder="End focus"></div>
    <div class="fl"><div style="display:flex;justify-content:space-between;align-items:center"><label>Actions, in order</label><button class="btn sm" id="rtAdd">${icon('plus')}Add action</button></div><div id="rtRows" style="display:flex;flex-direction:column;gap:8px"></div></div>
    <label class="check"><input type="checkbox" id="rtStrict" ${actions.length > 1 && actions.slice(1).every(a => a.requires) ? 'checked' : ''}>Stop if a step fails</label>`,
    'Routines run on this Mac.', [['Cancel','quiet',closeSheet], ['Save routine','primary',async () => {
      const saved = await act('saveRoutine', {id:routine?.id ?? '', trigger:$('#rtTrig').value.trim(), off:$('#rtOff').value.trim(), actions});
      if (saved === true) closeSheet();
    }]]);
  function drawRows() {
    $('#rtRows').innerHTML = actions.map((a,i) => {
      const type = actionType(a.type);
      return `<div class="act-row"><span class="act-n">${i + 1}</span><select class="select" aria-label="Action ${i + 1}">${actionTypes.filter(t => t.selectable || t.type === a.type).map(t =>
        `<option value="${esc(t.type)}" ${t.type === a.type ? 'selected' : ''}>${esc(t.title)}</option>`).join('')}</select>
        <input class="field" maxlength="4096" aria-label="Target ${i + 1}" placeholder="${esc(type?.placeholder ?? '')}" value="${esc(a.target)}" ${type?.requiresValue ? '' : 'disabled'}>
        <button class="btn sm icon quiet" aria-label="Remove action ${i + 1}" ${actions.length === 1 ? 'disabled' : ''}>${icon('x')}</button></div>`;
    }).join('');
    $$('#rtRows .act-row').forEach((row,i) => {
      $('select',row).onchange = ({target}) => { actions[i].type = target.value; actions[i].target = ''; drawRows(); $$('#rtRows select')[i].focus(); };
      $('input',row).oninput = ({target}) => { actions[i].target = target.value; };
      $('button',row).onclick = () => { actions.splice(i,1); drawRows(); };
    });
    $('#rtAdd').disabled = actions.length >= 100;
  }
  $('#rtStrict').onchange = ({target}) => actions.forEach((action,index) => { action.requires = index > 0 && target.checked; });
  $('#rtAdd').onclick = () => { actions.push({type:'command',target:'',requires:$('#rtStrict').checked}); drawRows(); };
  drawRows();
}

const spotInput = $('#spotInput');
let searchDraft = {}, searchResults = [], selected = 0, searchTimer, searchGeneration = 0;
function applyDraft(draft) {
  searchDraft = {...draft};
  spotInput.value = draft.query ?? '';
}
async function openSpot(draft) {
  if (!spotScrim.inert) {
    if (draft && draft.query !== spotInput.value.trim()) { clearTimeout(searchTimer); searchGeneration++; applyDraft(draft); }
    spotInput.focus(); return;
  }
  spotFocus = document.activeElement;
  applyDraft(draft ?? {scope:S.scope});
  setModal(spotScrim, true); spotInput.focus();
  renderSearch({files:[], status:'', selectedID:''});
  const generation = ++searchGeneration;
  const result = await act('searchState');
  if (spotScrim.inert || generation !== searchGeneration || !result) return;
  if (result.hasContext) applyDraft(result.draft);
  renderSearch(result);
}
function closeSpot(notify = true) {
  if (spotScrim.inert) return;
  clearTimeout(searchTimer); searchGeneration++;
  setModal(spotScrim, false); spotFocus?.focus();
  if (notify) act('closeSearch');
}
function previewFile() {
  const file = searchResults[selected];
  $$('#spotList [role="option"]').forEach((item,i) => item.setAttribute('aria-selected',i === selected));
  if (!file) { $('#spotPreview').replaceChildren(); return; }
  const glyph = file.directory ? 'folder' : file.name.endsWith('.app') ? 'app' : 'doc';
  $('#spotPreview').innerHTML = `<span class="big">${icon(glyph)}</span><b>${esc(file.name)}</b><dl>
    <dt>Kind</dt><dd>${file.directory ? 'Folder' : esc(file.size)}</dd><dt>Modified</dt><dd>${esc(file.date)}</dd>
    <dt>Where</dt><dd>${esc(file.folder)}</dd></dl><div style="display:flex;gap:6px;margin-top:auto">
    <button class="btn sm primary" data-file="open">Open</button><button class="btn sm" data-file="finder">Show in Finder</button></div>`;
}
function renderSearch(result) {
  if (spotScrim.inert || !result || (result.draft?.query && result.draft.query !== spotInput.value.trim())) return;
  searchResults = result.files;
  selected = Math.max(0, searchResults.findIndex(file => file.id === result.selectedID));
  const list = $('#spotList');
  if (!searchResults.length) {
    list.innerHTML = `<div class="spot-empty" role="status">${esc(result.status || (spotInput.value ? 'No matching files yet.' : 'Type a file or project name.'))}</div>`;
  } else {
    let group;
    list.innerHTML = searchResults.map((file,i) => {
      const heading = file.folder !== group ? `<div class="spot-group">${esc(file.folder)}</div>` : '';
      group = file.folder;
      const glyph = file.directory ? 'folder' : file.name.endsWith('.app') ? 'app' : 'doc';
      return heading + `<button class="spot-item" role="option" data-i="${i}"><span class="fi">${icon(glyph)}</span><div><b>${esc(file.name)}</b><small>${esc(file.path ?? file.folder)}</small></div></button>`;
    }).join('');
  }
  previewFile();
}
async function fileAction(operation, index = selected) {
  const file = searchResults[index];
  if (!file) return;
  const result = await act('fileAction', {operation, index:index + 1, id:file.id});
  if (result?.success && operation !== 'preview') closeSpot();
  if (result?.message) toast(result.message);
}
$('#spotList').onclick = event => {
  const button = event.target.closest('[data-i]');
  if (button) fileAction('open', Number(button.dataset.i));
};
$('#spotList').onpointerover = event => {
  const item = event.target.closest('[data-i]');
  if (item && Number(item.dataset.i) !== selected) { selected = Number(item.dataset.i); previewFile(); }
};
$('#spotPreview').onclick = event => {
  const button = event.target.closest('[data-file]');
  if (button) fileAction(button.dataset.file);
};
spotInput.oninput = () => {
  clearTimeout(searchTimer); searchGeneration++;
  const query = spotInput.value.trim();
  if (!query) {
    act('cancelSearch'); renderSearch({files:[],status:'',selectedID:''}); return;
  }
  searchTimer = setTimeout(() => act('search', {...searchDraft, query}), 210);
};
spotInput.onkeydown = event => {
  if (event.isComposing) return;
  if (['ArrowDown','ArrowUp'].includes(event.key) && searchResults.length) {
    event.preventDefault();
    selected = Math.min(searchResults.length - 1, Math.max(0, selected + (event.key === 'ArrowDown' ? 1 : -1)));
    previewFile(); $('.spot-item[aria-selected="true"]')?.scrollIntoView({block:'nearest'});
  }
  if (event.key === 'Enter' && searchResults[selected]) {
    event.preventDefault();
    fileAction(event.altKey ? 'preview' : event.metaKey ? 'finder' : 'open');
  }
};
spotScrim.onmousedown = event => { if (event.target === spotScrim) closeSpot(); };
for (const selector of ['#sideSearch','#tbSearch']) $(selector).onclick = () => openSpot();
const row = (title, description, control) => `<div class="row"><div class="row-text"><b>${esc(title)}</b>${description ? `<small>${esc(description)}</small>` : ''}</div>${control}</div>`;
const button = (label, action, payload = {}) => `<button class="btn sm" data-action="${action}" data-args="${esc(JSON.stringify(payload))}">${esc(label)}</button>`;
const toggle = (label, key) => `<label class="switch"><input type="checkbox" data-pref="${key}" aria-label="${esc(label)}"><span></span></label>`;
const group = (title, rows) => `<div class="group-title">${esc(title)}</div><div class="group">${rows.join('')}</div>`;
function bindActions(root) {
  $$('[data-action]',root).forEach(button => button.onclick = () => act(button.dataset.action, JSON.parse(button.dataset.args)));
  bindPreferences(root);
  if (state) renderPreferences(state.preferences);
}
function behaviorSheet() {
  if (!state) return;
  sheet('Assistant preferences', `<div class="group">
    ${row('Spoken replies','Read confirmations aloud.',toggle('Spoken replies','spoken'))}
    ${row('Hands-free mode','Listen for the wake word when Live listening is enabled.',toggle('Hands-free mode','handsFree'))}
    ${row('Follow-up window','Seconds to keep listening after each command.',
      '<div class="row-end"><input class="field num" type="number" min="1" max="10" data-pref="timeout" aria-label="Follow-up window"><span>sec</span></div>')}
    ${row('Assistant preferences','Manage session and assistant behavior.',button('More controls','settingsDetails',{group:'behavior'}))}
  </div>`,'These settings are stored on this Mac.', [['Done','primary',closeSheet]]);
  bindActions($('#sheetBody'));
}
$$('[data-sheet="behavior"]').forEach(button => button.onclick = behaviorSheet);

let subpage = '';
const subTitles = {display:'Display & sound',files:'Files & projects',services:'Local services',safeguards:'Advanced & safeguards'};
function openSub(page) {
  if (!Object.hasOwn(subTitles,page) || !state) return;
  if (S.view !== 'settings' || settingsTab !== 'general') navigate('settings','general',false);
  subpage = page;
  $('#generalMain').classList.add('hidden'); $('#generalSub').classList.remove('hidden'); $('#settingsHead').classList.add('hidden');
  renderSub(); $('#crumb').focus();
}
function closeSub() {
  subpage = ''; $('#generalMain').classList.remove('hidden'); $('#generalSub').classList.add('hidden'); $('#settingsHead').classList.remove('hidden');
}
function renderSub() {
  if (!subpage) return;
  const {folders, setup, volume} = state;
  const more = button('More controls','settingsDetails',{group:subpage});
  const content = {
    display: () => group('Displays',[
      row('Display controls','Control brightness, contrast and display mode.',more),
      row('Restore display visibility','Reset brightness and software dimming. Works any time with ⌘⇧R.',button('Restore','command',{text:'restore display visibility'}))
    ]) + group('Sound',[
      row('Output volume','Control the current system output.', `<div class="row-end"><span data-volume-label>${volume.level === null ? '—' : volume.level + '%'}</span><input type="range" min="0" max="100" value="${volume.level ?? 0}" ${volume.writable ? '' : 'disabled'} aria-label="Output volume" data-volume></div>`)
    ]),
    files: () => group('Project folders',[
      ...folders.filter(folder => folder.custom).map(folder => row(folder.name,folder.path,'')),
      row('Project roots and aliases','Choose where Jarvis looks for projects.',button('Add project root','chooseFolder',{kind:'project'})),
      row('Search locations','Choose folders for Spotlight file search.',button('Add search folder','chooseFolder',{kind:'search'})),
      row('Manage locations','Edit aliases and inspect indexed folders.',more)
    ]),
    services: () => group('Local services',[
      row('Ollama',setup.ollama,button('Details','setupDetails',{topic:'ollama'})),
      row('Backend helper',setup.helper,button('Details','setupDetails',{topic:'helper'}))
    ]) + group('PostgreSQL',[
      row('Event logging','Write command activity to your database.',toggle('Event logging','eventLog')),
      row('Connection',setup.postgres,button('Configure','setupDetails',{topic:'postgres'}))
    ]) + group('Spotify',[row('Spotify desktop app',setup.spotify,button('Details','setupDetails',{topic:'spotify'}))]),
    safeguards: () => group('Command safeguards',[
      row('Command safeguards','Manage command limits and review prompts.',more),
      row('Privileged commands','Actions requiring administrator access.','<span class="badge bad">Always blocked</span>')
    ]) + group('Diagnostics',[
      row('Dictation diagnostics','Development logs for raw input and timings.',toggle('Dictation diagnostics','dictationLog')),
      row('Diagnostics','Session logs and crash reports stay on this Mac.',button('Open logs','openLogs'))
    ])
  };
  const root = $('#subContent');
  const html = `<h2 style="font:600 1.5rem/1.2 var(--display);letter-spacing:-.018em;margin:0 0 4px">${esc(subTitles[subpage])}</h2>` + content[subpage]();
  if (root.dataset.content === html || (root.dataset.page === subpage && root.contains(document.activeElement))) return;
  root.dataset.content = html; root.dataset.page = subpage; root.innerHTML = html; bindActions(root);
  const slider = $('[data-volume]',root);
  if (slider) {
    fillRange(slider);
    slider.oninput = () => { fillRange(slider); text('[data-volume-label]', slider.value + '%'); };
    slider.onchange = () => act('volume',{level:Number(slider.value)});
  }
}
$$('[data-sub]').forEach(button => button.onclick = () => openSub(button.dataset.sub));
$('#crumb').onclick = () => { const key = subpage; closeSub(); $('[data-sub="' + key + '"]')?.focus(); };

const essentials = [
  ['microphone','Microphone','For dictation and voice commands.','mic'],
  ['accessibility','Accessibility','For inserting text at your cursor and controlling apps.','app'],
  ['whisper','Whisper speech model','On-device transcription.','wave'],
  ['intentModel','Intent command model','On-device command understanding.','cpu'],
  ['ollama','Ollama and AI model','For answers and multi-step planning.','server'],
  ['postgres','PostgreSQL','For activity history and insights.','db'],
  ['helper','Local helper','For voice authentication and native integrations.','key'],
  ['spotify','Spotify','For voice-controlled music.','music']
];
function renderModel(model) {
  text('#modelDesc', [model.installed ? `Version ${model.installed} is installed.` : 'No intent model installed.',
    model.latest && model.update ? `Version ${model.latest} is available.` : '', model.message].filter(Boolean).join(' '));
  text('#modelCheck', model.busy && !model.downloading ? 'Checking…' : 'Check for updates');
  $('#modelCheck').disabled = model.busy;
  $('#modelCheck').classList.toggle('hidden', model.downloading);
  $('#modelProg').classList.toggle('hidden', !model.downloading);
  $('#modelProg > div').style.width = model.progress + '%';
  $('#modelInstall').classList.toggle('hidden', !model.update && !!model.installed && !model.downloading);
  text('#modelInstall', model.downloading ? 'Cancel' : model.installed ? 'Install update' : 'Download model');
  $('#modelInstall').disabled = model.busy && !model.downloading;
}
function renderSetup(setup,model) {
  const statuses = {...setup,intentModel:model.installed ? 'Installed' : 'Set up'};
  const ready = new Set(['Ready','Installed','Available','Connected','Running','Healthy','Online']);
  const done = essentials.filter(([id]) => ready.has(statuses[id])).length;
  text('#ringVal', done + '/' + essentials.length);
  $('#ringArc').style.strokeDashoffset = 169.6 * (1 - done / essentials.length);
  text('#setupTitle', setup.essentials === 3 ? 'Jarvis is ready' : 'Almost ready');
  $('#setupList').innerHTML = essentials.map(([id,name,desc,glyph]) => {
    const status = statuses[id], ok = ready.has(status);
    return `<div class="row"><div class="row-lead"><span class="row-icon">${icon(glyph)}</span><div class="row-text"><b>${name}</b><small>${desc}</small></div></div>
      <div class="row-end"><span class="badge ${ok ? 'ok' : 'warn'}">${ok ? icon('check') : ''}${esc(status)}</span>${button(ok ? 'Details' : 'Set up','setupDetails',{topic:id})}</div></div>`;
  }).join('');
  $('#speechModels').innerHTML = setup.speechModels.map(m => `<div class="row" id="speech-model-${esc(m.id)}"><div class="row-text"><b>${esc(m.name)}</b><small>${esc(m.detail)}</small></div>
    <div class="row-end">${m.busy ? `<div class="progress model-progress"><div style="width:${Math.min(100,Math.max(0, parseFloat(m.status) || 0))}%"></div></div>` : ''}
    ${m.installed && !m.busy ? `<span class="badge ok">${icon('check')}Installed</span>` : `<span class="kv" role="status">${esc(m.status)}</span>`}
    ${m.busy ? button('Cancel','cancelSpeechModel',{id:m.id}) : !m.installed && m.available ? button('Download','installSpeechModel',{id:m.id}) : ''}</div></div>`).join('');
  for (const m of setup.speechModels) {
    for (const option of $$('#shortcutModel option, #liveModel option').filter(option => option.value === m.id)) {
      option.disabled = !m.installed; option.textContent = (names[m.id] ?? m.name) + (m.installed ? '' : ' (not installed)');
    }
  }
  bindActions($('#setupList')); bindActions($('#speechModels'));
}
$('#modelCheck').onclick = () => act('checkModel');
$('#modelInstall').onclick = () => act(state?.model.downloading ? 'cancelModel' : 'installModel');
$('#runnerToggle').onclick = () => {
  const hidden = $('#runner').classList.toggle('hidden');
  text('#runnerToggle', hidden ? 'Start test runner' : 'Close test runner');
  if (!hidden) $('#runnerInput').focus();
};
async function runTest() {
  const input = $('#runnerInput').value.trim();
  if (!input) return;
  $('#runnerGo').disabled = true; text('#runnerStatus','Evaluating…');
  try {
    const result = await native('testIntent',{text:input});
    text('#runnerStatus', `${result.outcome} · ${result.elapsedMs} ms`);
    text('#runnerOut', JSON.stringify(result,null,2));
  } catch (error) { text('#runnerStatus',error.message || String(error)); text('#runnerOut','{ }'); }
  finally { $('#runnerGo').disabled = false; }
}
$('#runnerGo').onclick = runTest;
$('#runnerInput').onkeydown = event => { if (event.key === 'Enter') runTest(); };

let range = 'week', activityGeneration = 0;
const statsFields = {sTime:'kpiTime',sSessions:'kpiSessions',sCommands:'kpiCommands',sSuccess:'kpiSuccess',
  sWords:'statWords',sCopies:'statCopies',sFailed:'statFailed',sPrompt:'statPromptTokens',sCompletion:'statCompletionTokens',sSaved:'statSaved'};
async function renderActivity() {
  const generation = ++activityGeneration;
  const result = await act('activity',{range});
  if (!result || generation !== activityGeneration || S.view !== 'activity') return;
  for (const [id,key] of Object.entries(statsFields)) text('#' + id, result.values[key]);
  const longRange = range === 'year' || range === 'lifetime', unit = longRange ? 'h' : 'm';
  text('#chartTitle', longRange ? 'Hours spoken per month' : 'Minutes spoken per day');
  text('#chartCaption', result.bars.length ? 'Time spoken' : 'No recorded usage');
  const divisor = longRange ? 3600 : 60;
  const max = Math.max(2, Math.ceil(Math.max(0,...result.bars.map(bar => bar.seconds / divisor)) / 2) * 2);
  const plot = $('#plot'), tip = $('#tip');
  $$('.gridline',plot).forEach(line => line.remove());
  $('#yAxis').innerHTML = [0,.5,1].map(p => `<span style="bottom:${p * 100}%">${p * max}${unit}</span>`).join('');
  for (const percent of [50,100]) {
    const line = document.createElement('div'); line.className = 'gridline';
    line.style.bottom = percent + '%'; plot.prepend(line);
  }
  $('#xAxis').innerHTML = result.bars.map(bar => `<span>${esc(bar.date)}</span>`).join('');
  $('#bars').replaceChildren(...result.bars.map(data => {
    const bar = document.createElement('div'); bar.className = 'bar'; bar.tabIndex = 0;
    bar.setAttribute('aria-label', data.date + ': ' + data.speak);
    const height = Math.max(0,Math.min(100,data.seconds / (divisor * max) * 100));
    bar.innerHTML = `<i style="height:${height}%"></i>`;
    bar.onfocus = bar.onmouseenter = () => {
      tip.innerHTML = `<b>${esc(data.speak)}</b><small>${esc(data.date)} · ${data.sess} sessions · ${data.words} words</small>`;
      tip.style.left = (bar.offsetLeft + bar.offsetWidth / 2) + 'px'; tip.style.top = (plot.offsetHeight * (1 - height / 100) - 8) + 'px';
      tip.style.opacity = 1; bar.classList.add('hl');
    };
    bar.onblur = bar.onmouseleave = () => { tip.style.opacity = 0; bar.classList.remove('hl'); };
    return bar;
  }));
}
segment('#rangeSeg','range',value => { range = value; renderActivity(); });

function updateDesktop(snapshot) {
  const previous = state; state = snapshot;
  const changed = key => !previous || JSON.stringify(snapshot[key]) !== JSON.stringify(previous[key]);
  if (changed('assistant')) renderAssistant(snapshot.assistant);
  if (changed('volume')) renderVolume(snapshot.volume);
  if (changed('voice')) renderVoice(snapshot.voice);
  if (changed('preferences')) renderPreferences(snapshot.preferences);
  if (changed('model')) renderModel(snapshot.model);
  if (changed('setup') || changed('model')) renderSetup(snapshot.setup,snapshot.model);
  if (changed('dictation')) { dictation = snapshot.dictation; renderDictation(); }
  if (changed('recent')) renderRecent(snapshot.recent);
  if (changed('folders')) renderFolders(snapshot.folders);
  if (changed('actionTypes')) actionTypes = snapshot.actionTypes;
  if (changed('routines') || changed('actionTypes')) { routines = snapshot.routines; renderRoutines(); }
  if (changed('build')) for (const [id, value] of Object.entries(snapshot.build)) text('#' + id, value);
  if (changed('history')) $('#logList').innerHTML = snapshot.history.length
    ? snapshot.history.map(entry => `<div class="row log-row"><div class="row-text"><b>${esc(entry)}</b></div></div>`).join('')
    : '<div class="row empty-note">No activity yet.</div>';
  const runner = $('[data-native="openRunner"]');
  if (runner.textContent !== (snapshot.testRunning ? 'Stop full runner' : 'Open full runner')) {
    runner.textContent = snapshot.testRunning ? 'Stop full runner' : 'Open full runner';
    runner.onclick = () => act(state?.testRunning ? 'stopRunner' : 'openRunner');
  }
  if (subpage) renderSub();
}
document.addEventListener('keydown', event => {
  if (event.isComposing) return;
  if (event.key === 'Escape' && !spotScrim.inert) { event.preventDefault(); closeSpot(); return; }
  if (event.key === 'Escape' && !sheetScrim.inert) { event.preventDefault(); closeSheet(); return; }
  if (!event.metaKey || event.shiftKey) return;
  const key = event.key.toLowerCase();
  if (event.altKey) {
    if (event.code === 'KeyK') {
      event.preventDefault();
      closeSpot(false); act('advancedSearch');
    }
    return;
  }
  if (key === 'k') { event.preventDefault(); openSpot(); }
  else if (key === 'o') { event.preventDefault(); pref('verifyAction', !state?.preferences.verifyAction); }
  else if (/^[1-6]$/.test(key)) { event.preventDefault(); navigate(Object.keys(titles)[Number(key) - 1]); }
});
window.jarvisUI = {
  state:updateDesktop, result:commandResult, appearance:setAppearance, meter:renderMeter, toast, answer,
  activityChanged:() => { if (S.view === 'activity') renderActivity(); },
  visibility:on => { visible = on; if (on) { Orb.redrawStatic(); Orb.wake(); } },
  navigate:({section,tab}) => navigate(section,tab,false), settingsGroup:openSub,
  openSearch:openSpot, search:renderSearch, closeSearch:() => closeSpot(false)
};
bindPreferences(document);
renderPreview(); applyLook();
native('ready').then(payload => {
  setAppearance(payload.appearance); updateDesktop(payload.state);
  navigate(payload.state.nav.section,payload.state.nav.tab,false);
  payload.results.forEach(commandResult);
}).catch(error => toast(error.message || String(error)));
})();
