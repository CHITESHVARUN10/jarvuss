// Shared by Appearance's preview and the real shortcut panel.
function glassHUD({mode, phase, elapsed = 8, limit = 5, starting = false, partial = '',
                   engine = 'Whisper Turbo', message = '', original = false, hasOriginal = false,
                   notice = '', permission = false, commandMeta = '', resultTitle = 'No text field to paste into'}) {
  const esc = value => String(value).replace(/[&<>"']/g, c => ({'&':'&amp;', '<':'&lt;', '>':'&gt;', '"':'&quot;', "'":'&#39;'})[c]);
  const icon = name => `<svg class="i"><use href="#i-${name}"/></svg>`;
  const command = mode === 'command';
  const clock = `${Math.floor(elapsed / 60)}:${String(elapsed % 60).padStart(2,'0')} of ${limit}:00`;
  if (phase === 'recording') return `<div class="hud-head"><span class="rec-dot"></span><span class="lbl">${command ? 'Listening for a command' : 'Dictating'}</span><span class="meta" data-timer>${starting ? 'Starting' : clock}</span></div>
    <div class="wave">${'<i></i>'.repeat(56)}</div>${partial ? `<p class="hud-partial">${esc(partial)}</p>` : ''}
    <div class="hud-foot"><span class="hint">${command ? icon('bolt') + 'Say what you want done' : icon('lock') + 'Audio stays on this Mac'}</span>
      <span class="acts"><button class="btn sm quiet" data-hud="cancel">Cancel</button><button class="btn sm primary" data-hud="finish" ${starting ? 'disabled' : ''}>Finish <span class="kbd" style="background:rgba(0,0,0,.15);color:inherit">${command ? '⌘⇧A' : '⌘⇧D'}</span></button></span></div>`;
  if (phase === 'processing') return `<div class="hud-head"><span class="lbl">${icon(command ? 'bolt' : 'text')}${command ? 'Working on it' : 'Polishing your text'}</span><span class="meta">${esc(engine)}</span></div>
    <div class="shimmer"></div><div class="shimmer" style="width:70%"></div>
    <div class="hud-foot"><span class="hint"><span class="spinner"></span>Transcribing on this Mac</span></div>`;
  if (command) return `<div class="hud-head"><span class="lbl">${icon('check')}Done</span><span class="meta">${esc(commandMeta)}</span></div>
    <p class="hud-text">${esc(message)}</p><div class="hud-foot"><span class="hint">“Open project jarvis code”</span>
    <span class="acts"><button class="btn sm quiet" data-hud="close">Dismiss</button></span></div>`;
  const words = message.trim() ? message.trim().split(/\s+/).length : 0;
  return `<div class="hud-head"><span class="lbl">${icon('copy')}<span class="ttl">${original ? 'Original transcript' : esc(resultTitle)}</span></span><span class="meta">${words} words</span><button class="btn sm icon quiet" data-hud="close" aria-label="Dismiss">${icon('x')}</button></div>
    <p class="hud-text">${esc(message)}</p>
    <div class="hud-foot"><span class="hint" data-status>${esc(notice || 'Copy it and paste where you need it.')}</span>
      ${permission ? '<button class="btn sm quiet" data-hud="permission">Review access</button>' : ''}
      <span class="acts">${hasOriginal ? `<button class="btn sm quiet" data-hud="orig">${original ? 'Show formatted' : 'View original'}</button>` : ''}
      <button class="btn sm primary" data-hud="copy">${icon('copy')}Copy text</button></span></div>`;
}
