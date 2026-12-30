'use strict';
// Markup for the shortcut panel, shared by the real panel and Appearance's preview.
const TIDE_BARS = Array.from({length: 78}, (_, i) => {
  const x = i / 77;
  const envelope = [[.09, .04, .53], [.23, .05, .87], [.36, .04, .61], [.56, .065, 1], [.72, .046, .72], [.88, .035, .48]]
    .reduce((sum, [center, width, h]) => sum + h * Math.exp(-(((x - center) / width) ** 2)), 0);
  const level = 7 + envelope * (55 + 39 * Math.cos(1.87 * i) ** 2);
  return `<i style="--bar:hsl(${Math.round(166 + 66 * x)},78%,${(72 + 7 * Math.cos(i / 7)).toFixed(1)}%);--level:${level.toFixed(1)}%;--speed:${Math.round(430 + 193 * Math.sin(i * 2.1))}ms;--delay:-${i * 141}ms"></i>`;
}).join('');
const TIDE_STRANDS = (() => {
  const bands = ['#80ecdc', '#8fa6ff'].map((color, j) => '<g>' + Array.from({length: 11}, (_, i) => {
    const points = Array.from({length: 76}, (_, k) => {
      const t = k / 75, y = Math.sin(t * Math.PI) ** 1.6 * Math.sin(12 * t + i * .127 + 2.6 * j) * 17;
      return (t * 420).toFixed(1) + ',' + (22 + y).toFixed(1);
    });
    return `<polyline points="${points.join(' ')}" stroke="${color}" opacity=".48"/>`;
  }).join('') + '</g>');
  return '<svg aria-hidden="true" class="ribbon" viewBox="0 0 420 44" fill="none" preserveAspectRatio="none">' + bands.join('') + '</svg>';
})();

function tideHUD({mode, phase, elapsed = 8, limit = 5, starting = false, partial = '',
                  engine = 'Fluid Speech Pro', message = '', original = false, hasOriginal = false,
                  notice = '', permission = false, commandMeta = '', resultTitle = 'No text field to paste into'}) {
  const e = tideEscape, icon = tideIcon;
  const command = mode === 'command';
  const button = (action, label, primary = false, sym = '') =>
    `<button class="hud-btn${primary ? ' primary' : ''}" data-hud="${action}">${sym ? icon(sym) : ''}${label}</button>`;
  const close = `<button class="icon" data-hud="close" aria-label="Dismiss" title="Dismiss">${icon('close')}</button>`;
  if (phase === 'recording') {
    const clock = `${Math.floor(elapsed / 60)}:${String(elapsed % 60).padStart(2, '0')} / ${limit}:00`;
    return `<div class="hud-row"><span class="rec-dot"></span><h2>${command ? 'Listening for a command' : 'Dictating'}</h2><span class="readout" data-timer>${starting ? 'Starting…' : clock}</span></div>
      <div class="sound" aria-hidden="true">${TIDE_BARS}</div>${partial ? `<p class="partial">${e(partial)}</p>` : ''}
      <div class="foot"><span class="hud-note">${command ? icon('bolt') + 'Say what you want done' : icon('lock') + 'On this Mac'}</span>${button('cancel', 'Cancel')}<button class="hud-btn primary" data-hud="finish" ${starting ? 'disabled' : ''}>Finish <span class="key">${command ? '⇧⌘A' : '⇧⌘D'}</span></button></div>`;
  }
  if (phase === 'processing') {
    return `<div class="hud-row"><span class="busy"></span><h2>${command ? 'Working on it…' : 'Transcribing…'}</h2><span class="readout">${e(engine)}</span></div>${TIDE_STRANDS}`;
  }
  if (command) {
    return `<div class="hud-row">${icon('check')}<h2>Done</h2><span class="readout">${e(commandMeta)}</span>${close}</div>
      <p class="words">${e(message)}</p>`;
  }
  const words = message.trim() ? message.trim().split(/\s+/).length : 0;
  return `<div class="hud-row">${icon('doc')}<h2 class="title">${original ? 'Original transcript' : e(resultTitle)}</h2><span class="readout">${words} word${words === 1 ? '' : 's'}</span>${close}</div>
    <p class="words">${e(message)}</p><span class="hud-note" data-status>${e(notice || 'Copy the text to paste it where you need it.')}</span>
    <div class="foot">${permission ? button('permission', 'Review access') : ''}${hasOriginal ? button('orig', original ? 'View formatted' : 'View original') : ''}${button('copy', 'Copy text', true, 'copy')}</div>`;
}

// Quick answer artwork. The kind comes from Swift or, for system information, from the text.
function tideAnswerKind(kind, text) {
  if (kind === 'time' || kind === 'calendar') return kind;
  if (/battery|charg/i.test(text)) return 'battery';
  if (/wi[\s-]?fi|network|ssid/i.test(text)) return 'wifi';
  return kind || 'info';
}
function tideDial(kind, text = '', now = new Date()) {
  let art;
  if (kind === 'time') {
    const hand = (angle, size, stroke, width) => `<path d="M36 37V${36 - size}" transform="rotate(${angle} 36 36)" stroke="${stroke}" stroke-width="${width}" stroke-linecap="round"/>`;
    art = '<circle cx="36" cy="36" r="34" fill="#10141b" stroke="#939fae" stroke-width="1.3"/>' +
      Array.from({length: 60}, (_, i) => `<path d="M36 5v${i % 5 ? 2 : 5}" stroke="${i % 5 ? '#77818e' : '#fafcff'}" stroke-width="${i % 5 ? .8 : 1.6}" transform="rotate(${6 * i} 36 36)"/>`).join('') +
      hand(now.getHours() * 30 + now.getMinutes() * .5, 15, 'white', 3.7) + hand(now.getMinutes() * 6, 23, 'white', 2.6) + hand(now.getSeconds() * 6, 27, '#ff9e52', 1.3) +
      '<circle cx="36" cy="36" r="2.5" fill="#ff9e52"/>';
  } else if (kind === 'battery') {
    const level = Math.max(0, Math.min(100, Number((text.match(/(\d{1,3})\s*%/) || [])[1] ?? 100)));
    const color = level <= 20 ? '#ff8a7a' : '#70e5a2';
    art = `<circle cx="36" cy="36" r="31" stroke="${color}39" stroke-width="6"/><circle cx="36" cy="36" r="31" transform="rotate(-90 36 36)" stroke="${color}" stroke-linecap="round" stroke-width="6" pathLength="100" stroke-dasharray="${level} 100"/><rect x="19.5" y="27.5" width="31" height="17" rx="4" stroke="#8be5b4" stroke-width="2"/><path d="M54 33q4 3 0 6" fill="#8be5b4"/><rect x="22.5" y="30.5" width="${(21 * level / 100).toFixed(1)}" height="11" rx="1.8" fill="${color}"/>`;
  } else if (kind === 'wifi') {
    art = '<circle cx="36" cy="36" r="33" fill="#5599ff29" stroke="#8dbfff46"/><path d="M14 28Q36 9 58 28M21 36Q36 23 51 36M28 44Q36 37 44 44" stroke="#83c7ff" stroke-width="5.5" stroke-linecap="round"/><circle cx="36" cy="51" r="3.5" fill="#83c7ff"/>';
  } else if (kind === 'calendar') {
    art = `<rect x="6" y="9" width="60" height="56" rx="12" fill="#f4f6fa"/><path d="M6 21a12 12 0 0 1 12-12h36a12 12 0 0 1 12 12v5H6z" fill="#ff6b62"/><text x="36" y="22" fill="white" text-anchor="middle" font-family="system-ui" font-size="9" font-weight="700">${now.toLocaleDateString('en-US', {month: 'short'}).toUpperCase()}</text><text x="36" y="55" fill="#1b2230" text-anchor="middle" font-family="system-ui" font-size="26" font-weight="600">${now.getDate()}</text>`;
  } else {
    art = '<circle cx="36" cy="36" r="33" fill="rgba(var(--tint-rgb),.14)" stroke="rgba(var(--tint-rgb),.35)"/><path d="M36 33v17m0-26v.1" stroke="var(--tint)" stroke-width="5.5" stroke-linecap="round"/>';
  }
  return `<svg viewBox="0 0 72 72" fill="none" class="symbol" aria-hidden="true">${art}</svg>`;
}
const TIDE_ANSWER_TITLES = {time: 'Local time', calendar: 'Calendar', battery: 'Battery', wifi: 'Wi-Fi'};
function tideAnswer({title = 'Quick answer', text = '', meta = '', kind = ''}, closable = true, now = new Date()) {
  const resolved = tideAnswerKind(kind, text);
  const label = TIDE_ANSWER_TITLES[resolved] ?? (title === 'Quick Answer' ? 'Quick answer' : title);
  return `<div class="answer">${tideDial(resolved, text, now)}<div class="answer-copy"><h2>${tideEscape(label)}</h2><strong class="quick-answer-val">${tideEscape(text)}</strong>${meta ? `<small>${tideEscape(meta)}</small>` : ''}</div>${closable ? `<button class="icon" data-hud="close" aria-label="Dismiss" title="Dismiss">${tideIcon('close')}</button>` : ''}</div>`;
}
function tideConfirm({title = '', text = '', action = 'Continue', duration = 20000}) {
  return `<div class="confirm"><h2>${tideEscape(title)}</h2>${text ? `<p>${tideEscape(text)}</p>` : ''}
    <div class="foot"><span class="hud-note">Press Tab to allow, Esc to cancel</span><button class="hud-btn" data-hud="close">Cancel</button><button class="hud-btn primary" data-hud="approve">${tideEscape(action)}</button></div>
    <i class="countdown" style="animation-duration:${Number(duration) || 20000}ms"></i></div>`;
}
