(() => {
  'use strict';
  const root = document.documentElement;
  const $ = (s, el = document) => el.querySelector(s), $$ = (s, el = document) => [...el.querySelectorAll(s)];
  const clamp = v => Math.min(1, Math.max(0, v));
  const part = (p, a, b) => clamp((p - a) / (b - a));
  const ease = t => t * t * t * (t * (t * 6 - 15) + 10);

  const copy = $('.copy');
  if (navigator.clipboard) {
    copy.hidden = false;
    copy.addEventListener('click', async () => {
      try { await navigator.clipboard.writeText($('pre code').textContent); copy.textContent = 'Copied'; }
      catch { getSelection().selectAllChildren($('pre code')); copy.textContent = 'Press ⌘C'; }
      setTimeout(() => { copy.textContent = 'Copy'; }, 2000);
    });
  }

  // Without motion, or on a very short window, the page stays complete and still.
  const calm = matchMedia('(prefers-reduced-motion: reduce)'), room = matchMedia('(min-height: 560px)');
  const moves = () => !calm.matches && room.matches, started = moves();
  for (const query of [calm, room]) query.addEventListener('change', () => setTimeout(() => { if (moves() !== started) location.reload(); }, 800));
  if (!started) return;
  root.classList.add('motion');

  // Jarvis's pointer moves the way it does in the app: a slight arc, slow at both ends.
  const along = (a, b, t) => {
    const e = ease(t), u = 1 - e, dx = b.x - a.x, dy = b.y - a.y, bend = Math.min(.12, 40 / Math.max(Math.hypot(dx, dy), 1));
    const mx = (a.x + b.x) / 2 - dy * bend, my = (a.y + b.y) / 2 + dx * bend;
    return { x: u * u * a.x + 2 * u * e * mx + e * e * b.x, y: u * u * a.y + 2 * u * e * my + e * e * b.y };
  };
  const at = p => `translate(${p.x}px, ${p.y}px)`;
  const press = pointer => {
    $('svg', pointer).animate([{ transform: 'scale(.72)' }, { transform: 'none' }], { duration: 350, easing: 'cubic-bezier(.3, 1.6, .5, 1)' });
    $('.ring', pointer).animate([{ transform: 'scale(.2)', opacity: 1 }, { transform: 'scale(1.35)', opacity: 0 }], { duration: 450, easing: 'ease-out' });
  };
  // Position inside `box`, ignoring any transform on the element itself.
  const spot = (el, box, fx = .5, fy = .5) => {
    let x = 0, y = 0;
    for (let e = el; e && e !== box; e = e.offsetParent) { x += e.offsetLeft + (e === el ? 0 : e.clientLeft); y += e.offsetTop + (e === el ? 0 : e.clientTop); }
    return { x: x + el.offsetWidth * fx, y: y + el.offsetHeight * fy, w: el.offsetWidth, h: el.offsetHeight };
  };

  // Hero: the blue plate slides into register, then the plates part a little on scroll.
  const plates = $('.plates'), voice = $('.voice'), gap = $('.plates .gap'), blue = $('.plates .blue');
  plates.classList.add('start');
  const landed = { t: 0 };
  const began = performance.now();
  const hero = y => {
    const k = 1 - ease(clamp((performance.now() - began - 350) / 1000));
    gap.style.transform = `translateY(${y * .1}px)`;
    blue.style.transform = `translate(${9 + k * 110 + y * .05}px, ${-7 + k * 70 - y * .07}px)`;
    voice.style.transform = `translateX(${-y * .06}px) scaleX(1.06)`;
    landed.t = k;
  };

  // Dictation: sound, then words, then only the words that were meant.
  const say = $('[data-scene="dictation"]'), sayStage = $('.stage', say), words = $$('.w', say), typed = $$('.typed span', say);
  const states = $$('.states p', say), carets = $$('.caret', say);
  for (const w of words) {
    const [cols, rows, d] = VOICE[w.dataset.v];
    w.innerHTML = `<span class="ink-text">${w.textContent}</span><svg class="print" viewBox="0 0 ${cols * 6 + 3} ${rows * 4.8}" preserveAspectRatio="none" aria-hidden="true"><path d="${d}"/></svg>` + (w.dataset.to ? '' : '<i class="strike"></i>');
    w.text = $('.ink-text', w); w.text.style.display = 'inline-block'; w.print = $('.print', w); w.strike = $('.strike', w);
  }
  const measure = () => {
    for (const w of words) {
      if (!w.dataset.to) continue;
      const a = spot(w, sayStage, 0, .5), b = spot(typed[w.dataset.to], sayStage, 0, .5);
      const second = w.dataset.v === 'am' ? b.w * .48 : 0;
      w.go = { x: b.x + second - a.x, y: b.y - a.y, s: Math.min(1, b.h / a.h) };
    }
  };
  const dictation = p => {
    words.forEach((w, i) => {
      const heard = part(p, .03 + i * .017, .1 + i * .017), read = part(p, .13 + i * .017, .19 + i * .017);
      w.print.style.opacity = heard * (1 - read); w.text.style.opacity = read;
      if (w.go) {
        // Line up in sentence order first, then drop into the note.
        const t = part(p, .6 + i * .003, .8 + i * .003), across = ease(clamp(t / .6)), down = ease(part(t, .4, .95));
        w.style.transform = `translate(${w.go.x * across}px, ${w.go.y * down}px) scale(${1 + (w.go.s - 1) * across})`;
        w.style.opacity = 1 - part(t, .84, .96);
      } else {
        w.strike.style.transform = `scaleX(${part(p, .46 + i * .004, .52 + i * .004)})`;
        w.style.opacity = 1 - part(p, .54, .61);
      }
    });
    typed.forEach((el, i) => {
      const last = words.findLastIndex(w => +w.dataset.to === i);
      el.style.opacity = part(part(p, .6 + last * .003, .8 + last * .003), .84, .96);
    });
    const now = p < .45 ? 0 : p < .84 ? 1 : 2;
    states.forEach((s, i) => s.classList.toggle('on', i === now));
    carets[0].style.opacity = p < .7 ? 1 : 0; carets[1].style.opacity = p < .84 ? 0 : 1;
  };

  // Commands: each line does what it says when it comes into view.
  const acts = $('.acts'), rows = $$('.act', acts);
  const hand = document.createElement('li');
  hand.className = 'pointer jarvis'; hand.setAttribute('aria-hidden', 'true');
  hand.innerHTML = '<i class="ring"></i><svg><use href="#jarvis-pointer"/></svg>';
  acts.append(hand);
  let handAt = { x: 0, y: 0 }, turn = 0;
  const glide = async (to, ms) => {
    const from = handAt, d = Math.hypot(to.x - from.x, to.y - from.y);
    handAt = to;
    const steps = Array.from({ length: 25 }, (_, i) => ({ transform: at(along(from, to, i / 24)) }));
    const move = hand.animate(steps, { duration: ms || Math.min(850, 320 + d / 2.2), fill: 'forwards' });
    try { await move.finished; move.commitStyles(); move.cancel(); } catch { /* replaced */ }
  };
  const rest = () => {
    const w = $('.window'), b = spot($('.bar', w), acts, .5, .5), room = acts.clientWidth - w.offsetWidth - 1;
    acts.style.setProperty('--away', `${room}px`);
    return { away: room, bar: b };
  };
  const perform = async (row, on) => {
    const mine = ++turn;
    if (row.classList.contains('act-drag')) {
      const { away, bar } = rest(), start = { x: bar.x + away, y: bar.y };
      if (!on) { row.classList.remove('done'); return glide(start, 800); }
      await glide(start, 420);
      if (mine !== turn) { row.classList.add('done'); return; }
      press(hand); row.classList.add('done');
      const from = start; handAt = { x: bar.x, y: bar.y };
      hand.animate([{ transform: at(from) }, { transform: at(handAt) }], { duration: 800, easing: 'cubic-bezier(.45, .05, .2, 1)' });
      hand.style.transform = at(handAt);
    } else if (row.classList.contains('act-numbers')) {
      row.classList.toggle('counted', on);
      if (!on) return row.classList.remove('done');
      await glide(spot($$('.targets > span', row)[1], acts, .72, .62));
      if (mine === turn) press(hand);
      row.classList.add('done');
    } else row.classList.toggle('done', on);
  };
  const commands = () => {
    for (const row of rows) {
      const top = row.getBoundingClientRect().top, on = top < innerHeight * (row.on ? .72 : .52);
      if (on !== !!row.on) { row.on = on; perform(row, on); }
    }
  };

  // Assistant: a whole job, while the visitor's yellow pointer keeps its own business.
  const job = $('[data-scene="assistant"]'), screen = $('.screen', job), lines = $$('.status span', job);
  const mine = $('.pointer.you', job), its = $('.pointer.jarvis', job), draft = $('.draft-text', job);
  draft.innerHTML = [...draft.textContent].map(c => c === ' ' ? ' ' : `<span>${c}</span>`).join('');
  const letters = $$('span', draft);
  let stops = [], home, step = -1;
  const measureJob = () => {
    const box = { x: screen.clientWidth, y: screen.clientHeight };
    stops = [{ x: box.x * .58, y: box.y * .86 }, spot($('.sam', job), screen, .8, .6), spot($('.reply', job), screen, .7, .6), spot($('.send', job), screen, .6, .6)];
    const pane = $('.yours', job); home = { w: pane.offsetWidth, h: pane.offsetHeight };
  };
  const assistant = p => {
    const legs = [[.1, .22], [.3, .42], [.7, .8]];
    let pos = stops[0];
    legs.forEach(([a, b], i) => { if (p > a) pos = along(stops[i], stops[i + 1], part(p, a, b)); });
    its.style.transform = at(pos);
    const t = part(p, .05, .95);
    mine.style.transform = at({ x: home.w * (.45 + .28 * Math.sin(t * 5)), y: home.h * (.3 + .32 * t) });
    const now = p < .1 ? 0 : p < .26 ? 1 : p < .46 ? 2 : p < .8 ? 3 : 4;
    lines.forEach((l, i) => l.classList.toggle('on', i === now));
    const reached = p < .22 ? 0 : p < .42 ? 1 : p < .8 ? 2 : 4;
    if (reached !== step) {
      if (reached > step && step >= 0) press(its);
      step = reached;
      for (const i of [1, 2, 4]) screen.classList.toggle('s' + i, reached >= i);
    }
    const shown = Math.round(part(p, .47, .68) * letters.length);
    letters.forEach((l, i) => l.classList.toggle('on', i < shown));
  };

  // One loop, asleep unless something is still catching up with the scroll.
  const scenes = [[say, dictation, 0], [job, assistant, 0]];
  let frame = 0;
  const goal = el => { const r = el.getBoundingClientRect(); const lead = innerHeight * .5; return clamp((lead - r.top) / (r.height - innerHeight + lead)); };
  const tick = () => {
    frame = 0;
    let more = false;
    if (scrollY < innerHeight * 1.2) { hero(scrollY); more = landed.t > 0; }
    for (const s of scenes) {
      const g = goal(s[0]), next = Math.abs(g - s[2]) < .0008 ? g : s[2] + (g - s[2]) * .2;
      if (next !== s[2]) { s[2] = next; s[1](next); more = more || next !== g; }
    }
    commands();
    if (more) wake();
  };
  const wake = () => { frame = frame || requestAnimationFrame(tick); };
  const layout = () => {
    measure(); measureJob();
    const { away, bar } = rest();
    if (!rows[0].on) { handAt = { x: bar.x + away, y: bar.y + 90 }; }
    else handAt = rows[2].on ? spot($$('.targets > span')[1], acts, .72, .62) : { x: bar.x, y: bar.y };
    hand.style.transform = at(handAt);
    for (const s of scenes) { s[2] = goal(s[0]); s[1](s[2]); }
    wake();
  };
  addEventListener('scroll', wake, { passive: true });
  // Phones resize the page a little whenever the address bar hides.
  let size = [innerWidth, innerHeight];
  addEventListener('resize', () => {
    if (innerWidth === size[0] && Math.abs(innerHeight - size[1]) < 130) return;
    size = [innerWidth, innerHeight]; layout();
  });
  layout();
  document.fonts.ready.then(layout);
})();
