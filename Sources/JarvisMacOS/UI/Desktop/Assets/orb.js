'use strict';
// Canvas orbs for the Jarvis window: Tide plus the five accent-tinted styles.
const Orb = (() => {
  const cfg = { animate: true, level: 0, visible: !document.hidden };
  const reduceMotion = matchMedia('(prefers-reduced-motion: reduce)');
  const list = [];
  const api = { accent: [148, 233, 225], instances: list, cfg };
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

  // Tide is drawn once and scaled; CSS animates it while listening.
  let tideArt;
  function tideImage() {
    if (tideArt) return tideArt;
    const canvas = document.createElement('canvas'); canvas.width = canvas.height = 860;
    const w = canvas.width, c = canvas.getContext('2d'), tau = 2 * Math.PI, { sin, cos } = Math;
    c.setTransform(w / 400, 0, 0, w / 400, w * .46, w * .5);
    const halo = (x, y, r, color, f) => {
      const g = c.createRadialGradient(x, y, 0, x, y, r);
      g.addColorStop(0, color); g.addColorStop(.6, f); g.addColorStop(1, 'transparent');
      c.fillStyle = g; c.fillRect(x - r, y - r, r * 2, r * 2);
    };
    halo(-30, -22, 166, '#32dfd62e', '#3198a316');
    halo(26, 36, 160, '#6194ff29', '#386ee717');
    c.globalCompositeOperation = 'lighter';
    c.rotate(-.69); c.lineJoin = 'round';
    const tone = c.createLinearGradient(-36, -103, 55, 113);
    [[0, '#21d9ad'], [.24, '#91ffef'], [.46, '#32eedd'], [.66, '#2473ed'], [.89, '#647cff'], [1, '#91abff']].forEach(([at, col]) => tone.addColorStop(at, col));
    c.strokeStyle = tone;
    const loop = (u, n) => {
      c.beginPath();
      for (let i = 0; i <= n; i++) {
        const a = i * tau / n, b = u * tau, wave = 2 * a + b;
        const r = 82 + 39 * cos(b + .7 * sin(3 * a)) + 5 * sin(wave) + 3 * sin(3 * a - b);
        const x = r * cos(a) + 14 * sin(b + 2 * a), y = r * sin(a) + 25 * sin(2 * a - b);
        i ? c.lineTo(x, y) : c.moveTo(x, y);
      }
      c.closePath(); c.stroke();
    };
    for (let j = 0; j < 3; j++) {
      const N = [90, 320, 90][j];
      c.lineWidth = [9, 1.15, .48][j];
      for (let i = 0; i < N; i++) { const u = i / N; c.globalAlpha = [.021, .097, .70][j] * (.53 + .47 * cos(u * tau * 4)); loop(u, 240); }
    }
    return tideArt = canvas;
  }
  function draw(o, t) {
    const { ctx, canvas } = o;
    canvas.classList.toggle('tide-orb', o.style === 'tide');
    if (o.style === 'tide') { ctx.clearRect(0, 0, canvas.width, canvas.height); ctx.drawImage(tideImage(), 0, 0, canvas.width, canvas.height); o.drawn = 'tide'; return; }
    o.drawn = ''; const W = canvas.width, H = canvas.height, cx = W / 2, cy = H / 2;
    const A = api.accent; const lvl = o.listening ? cfg.level : 0;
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
  api.setStyle = (o, style) => { if (o.style !== style) { o.style = style; draw(o, 3.1); } };
  api.redrawStatic = () => { if (!cfg.animate || reduceMotion.matches) list.forEach(o => draw(o, 3.1)); else list.forEach(o => { if (!o.canvas.offsetParent) draw(o, 3.1); }); };
  // Frames are requested only when one is due: 30 fps at rest, 60 while
  // listening or thinking. A per-refresh requestAnimationFrame loop keeps
  // WebKit rendering at the display rate (up to 120 Hz) even when nothing
  // changes; with no orb on screen the loop drops to a cheap 400 ms check.
  const t0 = performance.now();
  let timer = 0;
  const schedule = ms => { if (!timer) timer = setTimeout(() => { timer = 0; requestAnimationFrame(tick); }, ms); };
  const tick = now => {
    const still = !cfg.animate || reduceMotion.matches;
    const shown = cfg.visible && !document.hidden ? list.filter(o => o.canvas.offsetParent) : [];
    const moving = shown.filter(o => o.style !== 'tide' && (!still || o.listening || o.state !== 'idle'));
    const t = (now - t0) / 1000;
    for (const o of moving) draw(o, still ? 3.1 + Math.sin(t) * .02 : t * (o.state === 'thinking' ? 2.2 : 1) + 3.1);
    const active = moving.some(o => o.listening || o.state !== 'idle');
    schedule(moving.length ? (active ? 1000 / 60 : 1000 / 30) : 400);
  };
  api.wake = () => { clearTimeout(timer); timer = 0; requestAnimationFrame(tick); };
  schedule(0);
  return api;
})();
