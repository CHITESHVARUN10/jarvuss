(() => {
'use strict';
const $ = (s, r = document) => r.querySelector(s);
const $$ = (s, r = document) => [...r.querySelectorAll(s)];
const esc = tideEscape, icon = tideIcon;
const app = $('#app'), view = $('#view'), shade = $('#shade'), sheetEl = $('#sheet');
const reduceMotion = matchMedia('(prefers-reduced-motion: reduce)');
tideIcons();

/* ------------------------------------------------------------------ data */
// Keys are the stored AccentTheme values; names and colours are Tide's.
const ACCENTS = {
  mint: ['Sea glass', '#94e9e1'], cobalt: ['Sky', '#96bdff'], violet: ['Lilac', '#ceb1ff'],
  coral: ['Rose', '#f2aabb'], amber: ['Amber', '#f3c184'], silver: ['Silver', '#dbdfe8']
};
const ORBS = {
  tide: ['Tide', 'Woven strands of blue and sea glass'],
  liquid: ['Liquid', 'Polished, fluid chrome'],
  halo: ['Halo', 'A dark core with orbital rings'],
  aurora: ['Aurora', 'Soft layers of moving light'],
  lattice: ['Lattice', 'A precise particle structure'],
  prism: ['Prism', 'Faceted, reflective geometry']
};
const TITLES = {assistant: 'Assistant', voice: 'Voice & Speech', routines: 'Routines', activity: 'Activity', appearance: 'Appearance', settings: 'Settings'};
const NAMES = {apple: 'Apple Speech', parakeet: 'Parakeet v2'};
const hexRgb = h => [1, 3, 5].map(i => parseInt(h.slice(i, i + 2), 16));
const S = {view: 'assistant', accent: 'mint', orb: 'tide', animate: true, scale: 1, glass: 90, contrast: 100, listening: false, scope: ''};
let state, settingsTab = 'general', voiceTab = 'recognition', activityFilter = 'all', range = 'week';
let searchControls = {kinds: [], dates: []};
const text = (target, value) => { const node = typeof target === 'string' ? $(target) : target; if (node && node.textContent !== String(value)) node.textContent = value; };

/* ------------------------------------------------------------------ bridge */
let toastTimer;
function toast(message) {
  const node = $('#toast'); clearTimeout(toastTimer);
  node.textContent = message; node.hidden = false;
  toastTimer = setTimeout(() => { node.hidden = true; }, 2500);
}
async function act(action, payload = {}) {
  try { return await native(action, payload); }
  catch (error) { toast(error.message || String(error)); }
}
const pref = (key, value) => act('setting', {key, value});
async function copyText(value) {
  if (value && await act('copy', {text: value})) toast('Copied to clipboard');
}

/* ------------------------------------------------------------------ orbs */
Orb.main = Orb.add($('#orbMain'), S.orb);
Orb.guide = Orb.add($('#guideOrb'), S.orb);
Orb.preview = Orb.add($('#orbPreview'), S.orb);

/* ------------------------------------------------------------------ appearance */
function applyLook() {
  const [, hex] = ACCENTS[S.accent] ?? ACCENTS.mint;
  const rgb = hexRgb(hex);
  applyTideMaterial({hex, rgb: rgb.join(', '), glass: S.glass / 100, contrast: S.contrast / 100, scale: S.scale});
  Orb.accent = rgb; Orb.cfg.animate = S.animate;
  app.classList.toggle('motion', S.animate);
  $$('#accents button').forEach(b => {
    const on = b.dataset.a === S.accent;
    b.setAttribute('aria-checked', on); b.innerHTML = on ? icon('check') : '';
  });
  $$('#orbGrid button').forEach(b => b.setAttribute('aria-checked', b.dataset.o === S.orb));
  $('#sizeSelect').value = String(S.scale);
  text('#orbName', ORBS[S.orb][0]); text('#orbDesc', ORBS[S.orb][1]);
  $('#glassSlider').value = S.glass; text('#glassVal', S.glass + '%');
  $('#contrastSlider').value = S.contrast; text('#contrastVal', S.contrast + '%');
  $('#animateOrb').setAttribute('aria-checked', S.animate);
  Orb.setStyle(Orb.main, S.orb); Orb.setStyle(Orb.guide, S.orb); Orb.setStyle(Orb.preview, S.orb);
  Orb.redrawStatic(); Orb.wake();
}
function setAppearance(appearance) {
  const preset = Object.keys(ACCENTS).find(key => ACCENTS[key][1] === String(appearance.hex).toLowerCase());
  Object.assign(S, {accent: preset ?? 'mint', orb: ORBS[appearance.orb] ? appearance.orb : 'tide', animate: appearance.motion,
    scale: Number(appearance.scale), glass: Math.round(appearance.glass * 100), contrast: Math.round(appearance.contrast * 100)});
  applyLook();
}
async function changeAppearance(key, value) {
  const result = await act('appearance', {key, value: typeof value === 'boolean' ? value : String(value)});
  if (result) setAppearance(result);
}
$('#accents').innerHTML = Object.entries(ACCENTS).map(([key, [name, hex]]) =>
  `<button role="radio" data-a="${key}" aria-label="${name}" title="${name}" aria-checked="false" style="background:${hex}"></button>`).join('');
$('#accents').onclick = event => { const b = event.target.closest('[data-a]'); if (b) changeAppearance('accent', b.dataset.a); };
$('#orbGrid').innerHTML = Object.entries(ORBS).map(([key, [name]]) =>
  `<button role="radio" data-o="${key}" aria-checked="false"><canvas width="168" height="168" aria-hidden="true"></canvas>${name}</button>`).join('');
$$('#orbGrid button').forEach(button => {
  Orb.add($('canvas', button), button.dataset.o);
  button.onclick = () => changeAppearance('orb', button.dataset.o);
});
$('#sizeSelect').onchange = event => changeAppearance('scale', event.target.value);
for (const [selector, key] of [['#glassSlider', 'glass'], ['#contrastSlider', 'contrast']]) {
  $(selector).oninput = event => { S[key] = Number(event.target.value); applyLook(); };
  $(selector).onchange = event => changeAppearance(key, event.target.value);
}
$('#animateOrb').onclick = () => changeAppearance('motion', !S.animate);
$('#resetLook').onclick = async () => {
  const result = await act('resetAppearance');
  if (result) { setAppearance(result); toast('Appearance restored'); }
};

/* ------------------------------------------------------------------ window and navigation */
$$('[data-window]').forEach(button => button.onclick = () => act('window', {operation: button.dataset.window}));
$$('[data-native]').forEach(button => button.onclick = () => act(button.dataset.native));
function sidebar(open) {
  const narrow = app.clientWidth <= 670;
  app.classList.toggle('open', narrow && open);
  $('#scrim').hidden = !(narrow && open);
  $('main').inert = narrow && open;
  if (!narrow) app.classList.toggle('compact', !open);
}
function layout() {
  if (app.clientWidth > 670 && app.classList.contains('open')) sidebar(true);
  if (app.clientWidth <= 670) app.classList.remove('compact');
}
new ResizeObserver(layout).observe(app);

function navigate(section, tab, notify = true) {
  if (!Object.hasOwn(TITLES, section)) return;
  const entering = S.view !== section;
  S.view = section;
  if (section === 'settings') {
    const next = ['general', 'setup', 'about'].includes(tab) ? tab : settingsTab;
    if (entering || settingsTab !== next) closeSub();
    settingsTab = next;
    press($('#settingsSeg'), 'tab', next);
    for (const key of ['general', 'setup', 'about']) $('#set-' + key).hidden = key !== next;
  }
  if (section === 'voice') {
    voiceTab = ['recognition', 'dictation'].includes(tab) ? tab : voiceTab;
    press($('#voiceSeg'), 'tab', voiceTab);
    for (const key of ['recognition', 'dictation']) $('#voice-' + key).hidden = key !== voiceTab;
  }
  for (const node of $$('.view')) node.hidden = node.id !== 'view-' + section;
  $$('nav [data-view]').forEach(button => button.dataset.view === section ? button.setAttribute('aria-current', 'page') : button.removeAttribute('aria-current'));
  text('#viewTitle', TITLES[section]);
  if (entering) view.scrollTop = 0;
  if (app.classList.contains('open')) sidebar(false);
  if (section === 'activity' && entering) {
    if (activityFilter === 'stats') renderActivity(); else renderLog();
  }
  if (notify) act('navigate', {section, tab: section === 'voice' ? voiceTab : section === 'settings' ? settingsTab : ''});
  Orb.redrawStatic(); Orb.wake();
}
function press(segment, attribute, value) {
  $$('button', segment).forEach(button => button.setAttribute('aria-pressed', button.dataset[attribute] === String(value)));
}
function segment(selector, attribute, change) {
  const root = $(selector);
  root.addEventListener('click', event => {
    const button = event.target.closest('button');
    if (!button || !root.contains(button) || button.disabled) return;
    press(root, attribute, button.dataset[attribute]); change(button.dataset[attribute]);
  });
}
document.addEventListener('click', event => {
  const target = event.target.closest('[data-view]');
  if (target && !target.closest('#sheet')) navigate(target.dataset.view);
});
segment('#voiceSeg', 'tab', tab => navigate('voice', tab));
segment('#settingsSeg', 'tab', tab => navigate('settings', tab));

/* ------------------------------------------------------------------ assistant */
function renderMeter(level) {
  Orb.cfg.level = level;
  $('#orbBtn').style.setProperty('--level', S.listening ? Math.max(0, Math.min(1, level)).toFixed(3) : 0);
}
function renderAssistant(a) {
  S.listening = a.live || a.mode;
  Orb.main.listening = S.listening;
  Orb.main.state = a.working ? 'thinking' : 'idle';
  Orb.wake();
  $('#live').setAttribute('aria-checked', a.live);
  $('#mode').setAttribute('aria-checked', a.mode);
  app.classList.toggle('listening', S.listening);
  const standby = !S.listening && !a.mic && !a.working && a.title === 'Ready for a command';
  text('#presTitle', standby ? 'Ready when you are' : a.live && a.handsFree && !a.working ? 'Listening for “Jarvis”' : a.title);
  text('#presSub', standby && !a.error ? '' : a.subtitle);
  $('#engDot').className = 'dot' + (S.listening ? ' live' : a.mic ? ' live' : '');
  text('#engStatus', a.mode ? 'Assistant mode' : a.live ? 'Live · ' + (NAMES[a.liveEngine] ?? a.liveEngine) : a.mic ? 'Microphone on' : 'On device');
  if (!a.mic) renderMeter(0);
  if (currentDialog === 'controls') syncControls();
}
for (const [id, action] of [['#live', 'live'], ['#mode', 'assistantMode']]) $(id).onclick = event => act(action, {enabled: event.currentTarget.getAttribute('aria-checked') !== 'true'});

const input = $('#cmdInput'), stream = $('#stream');
function syncMic() {
  const send = input.value.trim().length > 0;
  $('#speak').innerHTML = icon(send ? 'up' : 'mic');
  $('#speak').setAttribute('aria-label', send ? 'Run command' : 'Run a voice command');
  $('#speak').title = $('#speak').getAttribute('aria-label');
}
input.oninput = syncMic;
$('#ask').onsubmit = event => {
  event.preventDefault();
  const value = input.value.trim();
  if (!value) { act('record', {mode: 'command'}); return; }
  runCommand(value);
  input.value = ''; syncMic();
};
// Recording keeps focus in the composer, so a dictation pastes into it.
for (const button of [$('#speak'), $('#orbBtn'), ...$$('[data-record]')]) button.addEventListener('mousedown', event => event.preventDefault());
$$('[data-record]').forEach(button => button.onclick = () => act('record', {mode: button.dataset.record}));
$('#orbBtn').onclick = () => act('record', {mode: 'command'});

const now = () => new Date().toLocaleTimeString([], {hour: 'numeric', minute: '2-digit'});
const pendingTurns = new Map();
function setSession(on) {
  $('#home').classList.toggle('session', on);
  $('#hero').hidden = on; $('#recentSection').hidden = on; stream.hidden = !on;
}
function addTurn(command, source) {
  setSession(true);
  const turn = document.createElement('div'); turn.className = 'turn'; turn.style.display = 'contents';
  turn.innerHTML = `<div class="me">${esc(command)}<small>${esc(source)} · ${now()}</small></div>
    <div class="reply"><div class="steps"><div class="step"><span class="busy"></span>Understanding…</div></div></div>`;
  stream.append(turn);
  while (stream.children.length > 50) {
    pendingTurns.delete(stream.firstElementChild.dataset.requestId);
    stream.firstElementChild.remove();
  }
  stream.scrollTop = stream.scrollHeight;
  return turn;
}
function dropTurn(turn) {
  turn.remove();
  if (!stream.children.length) setSession(false);
}
const STEP_STATES = {done: ['check', 'Done'], sent: ['minus', 'Sent, not checked'], failed: ['close', 'Failed'], skipped: ['minus', 'Not run'], unknown: ['minus', 'No separate result']};
const CAUSES = [['unknown', 'Not sure why'], ['transcription', 'Misheard me'], ['intent', 'Misunderstood me'], ['arguments', 'Wrong app or detail'], ['execution', 'The action failed']];
function elapsed(ms) {
  const value = Number(ms);
  return value < 1000 ? `${Math.round(value)} ms` : value < 60000 ? `${(value / 1000).toFixed(1)} s` : `${Math.floor(value / 60000)} min ${Math.round(value % 60000 / 1000)} s`;
}
// Each step carries its own outcome; the heading sums them up. A message
// that a step already shows is not repeated above the list.
function resultView(result) {
  const steps = result.steps, done = steps.filter(step => step.state === 'done' || step.state === 'sent').length;
  const [tone, glyph, badge] = result.outcome === 'success' ? steps.some(step => step.state === 'sent') ? ['sent', 'minus', 'Sent, not checked'] : ['done', 'check', 'Done']
    : result.outcome === 'cancelled' ? ['skipped', 'minus', 'Cancelled']
    : result.outcome === 'partialFailure' ? ['partly', 'info', 'Partly done'] : ['failed', 'close', 'Needs attention'];
  const listed = steps.length > 1;
  const shown = listed ? steps.map(step => step.message).filter(Boolean).join('\n') : '';
  return {
    tone, glyph, badge, time: elapsed(result.ms),
    count: listed && steps.every(step => step.state !== 'unknown') ? `${done} of ${steps.length} steps` : '',
    message: shown && shown === result.message ? '' : result.message || badge,
    steps: listed ? steps.map(step => step.state === 'done' || step.state === 'sent' ? {state: step.state, text: step.message || step.title, detail: ''}
      : {state: step.state, text: step.title, detail: step.message || (step.state === 'skipped' ? 'Not run' : '')}) : [],
    files: steps.some(step => step.title.startsWith('File search:') && ['done', 'sent'].includes(step.state))
  };
}
function commandResult(result) {
  guide.result(result);
  const turn = pendingTurns.get(result.id) ?? addTurn(result.command, 'Command');
  pendingTurns.delete(result.id);
  const body = $('.reply', turn);
  const view = resultView(result);
  body.className = 'reply ' + view.tone;
  body.innerHTML = `<div class="reply-head"><span class="mark ${view.tone}">${icon(view.glyph)}</span>${view.steps.length ? `<b>${esc(view.badge)}</b>` : `<div class="reply-text" aria-label="${esc(view.badge + ': ' + view.message)}">${esc(view.message)}</div>`}${view.count ? `<span class="count">${esc(view.count)}</span>` : ''}</div>
    ${view.steps.length && view.message ? `<div class="reply-text">${esc(view.message)}</div>` : ''}
    ${view.steps.length ? `<ol class="steps">${view.steps.map(step => `<li class="step ${step.state}"><span class="mark ${step.state}" role="img" aria-label="${STEP_STATES[step.state][1]}">${icon(STEP_STATES[step.state][0])}</span><div>${esc(step.text)}${step.detail ? `<small>${esc(step.detail)}</small>` : ''}</div></li>`).join('')}</ol>` : ''}
    <div class="reply-meta"><span>${view.time}</span>
      <span class="acts">${view.files ? `<button class="mini" data-files>${icon('search')}Show results</button>` : ''}${view.tone === 'done' || view.tone === 'sent' ? '' : `<button class="mini" data-again>${icon('undo')}Try again</button>`}<button class="mini" data-correct>${icon('edit')}Correct</button></span></div>
    <form class="correct" hidden><input class="field" name="intended" placeholder="What should Jarvis have done?" maxlength="4096" required aria-label="Correction">
      <select name="cause" aria-label="What went wrong">${CAUSES.map(([value, label]) => `<option value="${value}">${label}</option>`).join('')}</select><button class="cta">Save</button></form>`;
  const form = $('.correct', body);
  $('[data-correct]', body).onclick = () => { form.hidden = !form.hidden; if (!form.hidden) { $('input', form).focus({preventScroll: true}); form.scrollIntoView({block: 'nearest'}); } };
  $('[data-files]', body)?.addEventListener('click', () => openSpot());
  $('[data-again]', body)?.addEventListener('click', () => runCommand(result.command, 'Again'));
  form.onsubmit = async event => {
    event.preventDefault();
    const intended = $('input', form).value.trim();
    if (intended && await act('correction', {requestID: result.id ?? '', heard: result.command, intended, cause: $('select', form).value})) {
      form.hidden = true; toast('Correction saved on this Mac');
    }
  };
  stream.scrollTop = stream.scrollHeight;
}
async function runCommand(command, source = 'Typed') {
  const clean = command.trim();
  if (!clean) return;
  const id = crypto.randomUUID().toUpperCase();
  const turn = addTurn(clean, source);
  turn.dataset.requestId = id;
  pendingTurns.set(id, turn);
  const status = await act('command', {text: clean, id});
  if (status === 'recovery') {
    commandResult({id, command: clean, outcome: 'success', message: 'Display recovery started.', steps: [], ms: 0});
  } else if (status !== 'queued') {
    pendingTurns.delete(id); dropTurn(turn);
  } else {
    setTimeout(() => {
      if (pendingTurns.has(id) && turn.isConnected) text($('.reply', turn), 'Waiting for a command result…');
    }, 60000);
  }
}
$('#newSession').onclick = async () => {
  await act('newSession'); pendingTurns.clear(); stream.replaceChildren(); setSession(false);
  navigate('assistant'); input.value = ''; syncMic(); input.focus();
};

function tileFor(value) {
  const t = String(value).toLowerCase();
  if (/✗|fail|error|couldn|can.t/.test(t)) return ['pink', 'close'];
  if (/dictat|transcri/.test(t)) return ['violet', 'mic'];
  if (/play|music|spotify|song|playlist/.test(t)) return ['pink', 'music'];
  if (/open|folder|file|download|project|finder/.test(t)) return ['', 'folder'];
  if (/volume|bright|display|wi-?fi|battery|time/.test(t)) return ['teal', 'wave'];
  if (/✓|done|success/.test(t)) return ['green', 'check'];
  return ['orange', 'bolt'];
}
const tile = value => { const [color, glyph] = tileFor(value); return `<span class="tile ${color}">${icon(glyph)}</span>`; };
function renderRecent(recent) {
  $('#recent').innerHTML = recent.length ? recent.slice(0, 4).map(command =>
    `<button class="event" data-run="${esc(command)}">${tile(command)}<span class="title">${esc(command)}</span><span class="time">Run again</span>${icon('next', 'go')}</button>`).join('')
    : '<p class="empty">Commands you run appear here.</p>';
}
$('#recent').onclick = event => {
  const button = event.target.closest('[data-run]');
  if (button) runCommand(button.dataset.run, 'Recent');
};

let answerTimer;
function answer(values) {
  const node = $('#answer');
  node.innerHTML = tideAnswer(values);
  node.classList.add('show'); clearTimeout(answerTimer);
  answerTimer = setTimeout(() => node.classList.remove('show'), Number(values.duration) || 6000);
}
$('#answer').onclick = event => { if (event.target.closest('[data-hud="close"]')) $('#answer').classList.remove('show'); };

/* ------------------------------------------------------------------ dialogs */
let currentDialog = '', lastFocus;
function dialog(id, title, body, {pop = false, wide = false, opener = document.activeElement} = {}) {
  if (shade.hidden) lastFocus = opener;
  delete shade.dataset.kind;
  currentDialog = id; shade.hidden = false; shade.classList.toggle('pop', pop);
  sheetEl.classList.toggle('wide', wide);
  sheetEl.removeAttribute('aria-label'); sheetEl.setAttribute('aria-labelledby', 'sheetTitle');
  $('aside').inert = $('main').inert = true;
  sheetEl.innerHTML = `<div class="rowhead"><h2 id="sheetTitle">${esc(title)}</h2><button class="icon" data-close aria-label="Close">${icon('close')}</button></div>${body}`;
  tideIcons(sheetEl);
  if (state) renderPreferences(state.preferences);
  sheetEl.scrollTop = 0;
  ($('[autofocus]', sheetEl) || sheetEl).focus({preventScroll: true});
}
function closeSheet() {
  if (shade.hidden) return;
  if (shade.dataset.kind === 'files') { closeSpot(); return; }
  shade.hidden = true; sheetEl.replaceChildren(); currentDialog = '';
  $('aside').inert = $('main').inert = false;
  if (lastFocus?.isConnected) lastFocus.focus({preventScroll: true});
}
shade.addEventListener('mousedown', event => { if (event.target === shade) closeSheet(); });
sheetEl.addEventListener('click', event => { if (event.target.closest('[data-close]')) closeSheet(); });

const line = (title, help, control) => `<div class="line"><div>${esc(title)}${help ? `<small>${esc(help)}</small>` : ''}</div>${control}</div>`;
const section = (title, rows) => `<section class="section"><h3>${esc(title)}</h3><div class="group">${rows.join('')}</div></section>`;
const switchFor = (key, label) => `<button role="switch" data-pref="${key}" aria-label="${esc(label)}" aria-checked="false"><span class="toggle"></span></button>`;
const nativeButton = (label, action, payload = {}, style = 'plain', accessibleName = '') =>
  `<button class="${style}" data-action="${action}" data-args="${esc(JSON.stringify(payload))}"${accessibleName ? ` aria-label="${esc(accessibleName)}"` : ''}>${esc(label)}</button>`;
document.addEventListener('click', event => {
  const button = event.target.closest('[data-action]');
  if (button) act(button.dataset.action, JSON.parse(button.dataset.args));
});

function folderOptions(selected) {
  const options = [{name: 'All locations', path: ''}, ...(state?.folders ?? [])];
  return options.map(({name, path}) => `<option value="${esc(path)}" ${path === selected ? 'selected' : ''}>${esc(name)}</option>`).join('');
}
function controls() {
  dialog('controls', 'Quick controls', `
    ${line('Output volume', '', slider('volume', 'Output volume'))}
    ${line('Spoken replies', '', switchFor('spoken', 'Spoken replies'))}
    ${line('Hands-free', 'Listen for “Jarvis” while live listening is on.', `<select id="handsFree" aria-label="Hands-free mode"><option value="off">On demand</option><option value="on">Always on</option></select>`)}
    ${line('Workspace folder', '', `<select class="folder-select" aria-label="Workspace folder">${folderOptions(S.scope)}</select>`)}
    <div class="row-actions"><button class="plain" data-sheet="behavior">Assistant behavior</button></div>`, {pop: true, opener: $('#quickControls')});
  $('#handsFree').onchange = event => act('handsFree', {enabled: event.target.value === 'on'});
  syncControls();
}
function syncControls() {
  if (!state) return;
  const a = state.assistant, select = $('#handsFree');
  if (select) { select.value = a.handsFree ? 'on' : 'off'; select.disabled = !a.live; }
  renderVolume(state.volume);
}
$('#quickControls').onclick = controls;
function modelsMenu() {
  const current = state?.preferences.shortcutEngine;
  dialog('models', 'Shortcut speech', $$('#shortcutModel option').map(option =>
    `<button class="option" data-model="${esc(option.value)}" ${option.disabled ? 'disabled' : ''}><span class="grow">${esc(option.textContent)}</span>${option.value === current ? icon('check') : ''}</button>`).join('') +
    '<p class="note">Used for ⇧⌘A and ⇧⌘D. Change live listening separately in Voice &amp; Speech.</p>');
}
sheetEl.addEventListener('click', event => {
  const target = event.target.closest('[data-model]');
  if (target && !target.disabled) { pref('shortcutEngine', target.dataset.model); closeSheet(); }
});
document.addEventListener('click', event => {
  const target = event.target.closest('[data-act]');
  if (!target) return;
  if (target.dataset.act === 'sidebar') sidebar(getComputedStyle($('aside')).display === 'none');
  if (target.dataset.act === 'models') modelsMenu();
  if (target.dataset.act === 'find') openSpot();
});
function renderTrusted() {
  const row = $('#trustedPlaces');
  if (!row) return;
  const places = state.preferences?.trusted ?? [];
  row.innerHTML = places.length ? line('Always allowed', `Jarvis may click and draw anywhere in ${places.join(', ')}. Sending, deleting and paying still ask.`, nativeButton('Forget all', 'forgetPlaces')) : '';
}
function renderAppNotes() {
  const rows = $('#appNotes');
  if (!rows) return;
  const position = $$('button', rows).indexOf(document.activeElement);
  rows.innerHTML = [...state.appNotes].sort((a, b) => a.app.localeCompare(b.app)).map(note =>
    `<div class="line folder-row"><div style="overflow-wrap:anywhere">${esc(note.app)}<small>${esc(note.text)}</small></div>
      <button class="icon" data-action="removeAppNote" data-args="${esc(JSON.stringify(note))}" aria-label="Remove ${esc(note.app)} note" title="Remove note">${icon('close')}</button></div>`).join('');
  rows.hidden = !state.appNotes.length;
  if (position >= 0) {
    const buttons = $$('button', rows);
    (buttons[position] ?? buttons.at(-1) ?? $('#noteApp')).focus();
  }
}
function behaviorSheet(opener) {
  if (!state) return;
  dialog('behavior', 'Assistant behavior', `
    <div class="segment" id="behaviorTabs" role="tablist" aria-label="Assistant behavior">
      <button role="tab" id="assistantTab" aria-controls="assistantPanel" aria-selected="true" autofocus>Assistant</button>
      <button role="tab" id="voiceTab" aria-controls="voicePanel" aria-selected="false" tabindex="-1">Voice</button>
      <button role="tab" id="notesTab" aria-controls="notesPanel" aria-selected="false" tabindex="-1">App notes</button>
    </div>
    <div role="tabpanel" id="assistantPanel" aria-labelledby="assistantTab">
      <div id="agents"></div>
      <div class="group">
        ${line('Share the screen without asking', 'On: your AI provider gets a picture of the app in front with each request, so it can see what you see. Off: Jarvis asks once before it shares one.', switchFor('alwaysSee', 'Share the screen without asking'))}
        <div id="trustedPlaces"></div>
        ${line('Turn off when quiet', '', `<select data-pref="assistantWindow" aria-label="Turn off when quiet">${[1, 2, 5, 10, 30].map(m => `<option value="${m}">${m} minute${m > 1 ? 's' : ''}</option>`).join('')}</select>`)}
      </div>
    </div>
    <div role="tabpanel" id="voicePanel" aria-labelledby="voiceTab" hidden>
      <div class="group">
        ${line('Spoken replies', '', switchFor('spoken', 'Spoken replies'))}
        ${line('Hands-free mode', 'Say “Jarvis” to start a command.', switchFor('handsFree', 'Hands-free mode'))}
        ${line('Follow-up window', '', '<span class="unit"><input class="field num" type="number" min="1" max="600" data-pref="timeout" aria-label="Follow-up window in seconds">sec</span>')}
        ${line('Live control', 'Say “click Send” or “point to Search”.', switchFor('liveControl', 'Live control'))}
      </div>
      <p class="note">During the follow-up window, give another command without saying “Jarvis” again.</p>
    </div>
    <div role="tabpanel" id="notesPanel" aria-labelledby="notesTab" hidden>
      <p class="note">The assistant sees these notes when the app is in front or you name it. Add up to five per app.</p>
      <form id="addAppNote">
        <input class="field" id="noteApp" aria-label="App name" placeholder="App name" maxlength="64" required>
        <input class="field" id="noteText" aria-label="Note" placeholder="Keep replies short" maxlength="200" required>
        <button type="submit" class="plain">Add note</button>
      </form>
      <div class="group" id="appNotes"></div>
    </div>`, {opener});
  const tabs = $$('#behaviorTabs button');
  for (const tab of tabs) tab.onclick = () => {
    for (const item of tabs) {
      item.setAttribute('aria-selected', item === tab);
      item.tabIndex = item === tab ? 0 : -1;
      document.getElementById(item.getAttribute('aria-controls')).hidden = item !== tab;
    }
    tab.focus({preventScroll: true});
    sheetEl.scrollTop = 0;
  };
  renderAppNotes(); renderTrusted();
  $('#addAppNote').onsubmit = async event => {
    event.preventDefault();
    const app = $('#noteApp'), note = $('#noteText');
    if (await act('addAppNote', {app: app.value, text: note.value})) { note.value = ''; note.focus(); }
  };
  renderAgents(state.agents);
  act('agentModels');
}
document.addEventListener('click', event => {
  const opener = event.target.closest('[data-sheet="behavior"]');
  if (opener) behaviorSheet(opener);
});

/* ------------------------------------------------------------------ preferences */
document.addEventListener('click', event => {
  const control = event.target.closest('button[role="switch"][data-pref]');
  if (!control || control.disabled) return;
  const key = control.dataset.pref, value = control.getAttribute('aria-checked') !== 'true';
  $$(`[data-pref="${key}"][role="switch"]`).forEach(peer => peer.setAttribute('aria-checked', value));
  pref(key, value);
});
document.addEventListener('change', event => {
  const control = event.target;
  if (control.classList.contains('folder-select')) {
    S.scope = control.value;
    $$('.folder-select').forEach(peer => { if (peer !== control) peer.value = S.scope; });
    return;
  }
  if (!control.matches('select[data-pref], input[data-pref]')) return;
  const key = control.dataset.pref;
  if (!control.checkValidity() || (control.type === 'number' && control.value === '')) {
    if (state) control.value = state.preferences[key]; return;
  }
  $$(`[data-pref="${key}"]`).forEach(peer => { if (peer !== control && peer.tagName === control.tagName) peer.value = control.value; });
  pref(key, control.value);
});
const EFFORTS = {none: 'None', minimal: 'Minimal', low: 'Low', medium: 'Medium', high: 'High', xhigh: 'Extra high', max: 'Maximum'};
function renderAgents(agents) {
  const list = $('#agents');
  if (!list || !agents) return;
  const option = (value, name, chosen) => `<option value="${esc(value)}"${value === chosen ? ' selected' : ''}>${esc(name)}</option>`;
  const chosen = agents.find(a => a.chosen);
  const entry = chosen?.installed ? chosen : agents.find(a => a.installed);
  const cards = agents.map(agent => {
    const status = !agent.installed ? 'Not installed' : agent.problem || agent.signedIn === false ? 'Needs attention' : '';
    return `<button role="radio" data-agent="${esc(agent.id)}" aria-checked="${agent === chosen}" tabindex="${agent === entry ? 0 : -1}"
      ${agent.installed ? '' : 'disabled'} ${agent.problem ? `title="${esc(agent.problem)}"` : ''}>
      <span>${esc(agent.name)}${status ? `<small>${status}</small>` : ''}</span>${agent === chosen ? icon('check') : ''}
    </button>`;
  }).join('');
  const html = `<div class="agent-grid" role="radiogroup" aria-label="Assistant">${cards}</div>` + (chosen ? `
    <div class="line agent-options">
      <label>Model<select data-agent="${esc(chosen.id)}" data-pick="model" ${chosen.models.length ? '' : 'disabled'}>
        ${option('', chosen.loading && !chosen.models.length ? 'Loading…' : 'Default model', chosen.model)}
        ${chosen.models.map(m => option(m.id, m.name, chosen.model)).join('')}
      </select></label>
      <label>Reasoning<select data-agent="${esc(chosen.id)}" data-pick="effort" ${chosen.efforts.length ? '' : 'disabled'}>
        ${chosen.efforts.length ? chosen.efforts.map(level => option(level, EFFORTS[level] ?? level, chosen.effort)).join('') : '<option>Default</option>'}
      </select></label>
    </div>
    <p class="note">Your words and button names in the front app go to ${esc(chosen.recipient)}. It asks before sending text or pictures.</p>` : '');
  if (list.dataset.html === html) return;
  const focused = list.contains(document.activeElement) ? document.activeElement.dataset : null;
  list.innerHTML = html; list.dataset.html = html;
  if (focused) {
    const replacement = $$('[data-agent]:enabled', list).find(el =>
      el.dataset.agent === focused.agent && el.dataset.pick === focused.pick);
    (replacement ?? $('[tabindex="0"]', list) ?? $('#assistantTab')).focus({preventScroll: true});
  }
}
sheetEl.addEventListener('keydown', event => {
  const item = event.target.closest('#behaviorTabs button, .agent-grid button');
  if (!item || event.altKey || event.metaKey || event.ctrlKey) return;
  const items = $$('button:enabled', item.parentElement);
  const index = items.indexOf(item);
  let next;
  switch (event.key) {
    case 'Home': next = 0; break;
    case 'End': next = items.length - 1; break;
    case 'ArrowLeft': case 'ArrowUp': next = index - 1; break;
    case 'ArrowRight': case 'ArrowDown': next = index + 1; break;
    default: return;
  }
  event.preventDefault();
  const target = items[(next + items.length) % items.length];
  target.focus();
  if (target !== item) target.click();
});
document.addEventListener('click', event => {
  const row = event.target.closest('button[data-agent]');
  if (row && !row.disabled) act('agent', {id: row.dataset.agent, use: true});
});
document.addEventListener('change', event => {
  const {agent, pick} = event.target.dataset ?? {};
  if (agent && pick) act('agent', {id: agent, [pick]: event.target.value});
});
function renderPreferences(preferences) {
  $$('[data-pref]').forEach(control => {
    const value = preferences[control.dataset.pref];
    if (value === undefined) return;
    if (control.getAttribute('role') === 'switch') control.setAttribute('aria-checked', value === true);
    else if (control !== document.activeElement) control.value = value;
  });
  for (const id of ['#engShortcut', '#buildSpeech']) text(id, NAMES[preferences.shortcutEngine] ?? preferences.shortcutEngine);
  text('#engIntent', preferences.rust ? 'T5 Small on Rust' : 'System routing');
}
let draggedRange;
document.addEventListener('pointerdown', event => { draggedRange = event.target.matches?.('input[type="range"]') ? event.target : undefined; });
for (const type of ['pointerup', 'pointercancel']) document.addEventListener(type, () => { draggedRange = undefined; });
function showLevel(slider, level, enabled = true) {
  slider.disabled = !enabled;
  if (slider === draggedRange || document.activeElement === slider) return;
  slider.value = level ?? 0;
  text(slider.parentElement.querySelector('[data-level-label]'), level === null || level === undefined ? '—' : level + '%');
}
function renderVolume(volume) {
  $$('[data-level="volume"]').forEach(slider => showLevel(slider, volume.level, volume.writable));
  $$('[data-fill="output"]').forEach(node => text(node, volume.output || 'No output device'));
  $$('[data-fill="volumeDetail"]').forEach(node => text(node, volume.writable ? 'Controls the current output.' : volume.detail || 'macOS cannot set the volume of this output.'));
  $$('[data-mute]').forEach(control => { control.setAttribute('aria-checked', volume.muted); control.disabled = !volume.canMute; });
}
function renderDisplay(display) {
  for (const key of ['brightness', 'contrast']) $$(`[data-level="${key}"]`).forEach(slider => showLevel(slider, display[key]));
  $$('[data-fill="profile"]').forEach(node => text(node, display.profile));
  $$('[data-fill="recovery"]').forEach(node => text(node, (display.status || 'Resets brightness and software dimming.') +
    (display.shortcut ? ' Works any time with ⇧⌘R.' : ' The ⇧⌘R shortcut is used by another app.')));
  $$('[data-action="restoreDisplay"]').forEach(button => { button.disabled = display.restoring; });
}
const slider = (key, label) => `<span class="range"><input type="range" min="0" max="100" data-level="${key}" aria-label="${esc(label)}"><span data-level-label>—</span></span>`;
document.addEventListener('input', event => {
  if (event.target.matches('[data-level]')) text(event.target.parentElement.querySelector('[data-level-label]'), event.target.value + '%');
});
document.addEventListener('change', event => {
  if (event.target.matches('[data-level]')) act(event.target.dataset.level, {level: Number(event.target.value)});
});
document.addEventListener('click', event => {
  const control = event.target.closest('[data-mute]');
  if (control && !control.disabled) act('mute', {muted: control.getAttribute('aria-checked') !== 'true'});
});
function renderFolders() {
  const options = [{path: ''}, ...state.folders];
  if (!options.some(folder => folder.path === S.scope)) S.scope = '';
  $$('.folder-select').forEach(select => { if (select !== document.activeElement) select.innerHTML = folderOptions(S.scope); });
}

/* ------------------------------------------------------------------ voice */
let dictation = {formatted: '', original: ''}, showOriginal = false;
function renderDictation() {
  if (!dictation.original) showOriginal = false;
  const value = showOriginal ? dictation.original : dictation.formatted;
  $('#dictToggle').hidden = !dictation.original;
  text('#dictToggle', showOriginal ? 'View formatted' : 'View original');
  text('#dictText', value || 'Your last dictation will appear here.');
  $('#dictText').classList.toggle('original', showOriginal);
  const words = value ? value.trim().split(/\s+/).length : 0;
  text('#dictWords', words ? `${words} word${words === 1 ? '' : 's'}${showOriginal ? ' · original' : ''}` : 'No dictation yet');
  $('#copyDict').disabled = !value;
}
$('#dictToggle').onclick = () => { showOriginal = !showOriginal; renderDictation(); };
$('#copyDict').onclick = () => copyText(showOriginal ? dictation.original : dictation.formatted);
$('#formatForm').onsubmit = async event => {
  event.preventDefault();
  const value = $('#formatInput').value.trim();
  if (!value) return;
  const result = await act('formatText', {text: value});
  if (typeof result !== 'string') return;
  text('#formatOut', result); $('#formatOut').hidden = false;
};

/* ------------------------------------------------------------------ routines */
let routines = [], actionTypes = [];
const actionType = id => actionTypes.find(type => type.type === id);
function actionIcon(type) {
  if (type.includes('website')) return 'globe';
  if (type.includes('app')) return 'app';
  if (type.includes('folder')) return 'folder';
  if (type.includes('file')) return 'doc';
  if (type.startsWith('play_')) return 'music';
  return 'bolt';
}
function renderRoutines() {
  $('#routineList').innerHTML = routines.length ? routines.map(r => {
    const steps = r.actions.map(a => a.target || actionType(a.type)?.title || a.type).join('  →  ');
    return `<div class="routine ${r.enabled ? '' : 'off'}" data-id="${esc(r.id)}">
      <button class="open" data-r="edit"><span class="tile orange">${icon(actionIcon(r.actions[0]?.type ?? ''))}</span><div>${esc(r.trigger)}<small>${esc(steps)}${r.offPhrase ? ` · off: “${esc(r.offPhrase)}”` : ''}</small></div></button>
      <button class="icon" data-r="run" ${r.enabled ? '' : 'disabled'} aria-label="Run ${esc(r.trigger)}" title="Run now">${icon('play')}</button>
      <button role="switch" data-r="toggle" aria-checked="${r.enabled}" aria-label="Enable ${esc(r.trigger)}"><span class="toggle"></span></button>
    </div>`;
  }).join('') : '<p class="empty" style="border:0">No routines yet. Create one to open apps, folders and music with a single phrase.</p>';
}
$('#routineList').onclick = event => {
  const button = event.target.closest('[data-r]');
  if (!button) return;
  const routine = routines.find(r => r.id === button.closest('.routine').dataset.id);
  if (!routine) return;
  if (button.dataset.r === 'edit') openRoutine(routine);
  if (button.dataset.r === 'run') { navigate('assistant'); act('runRoutine', {id: routine.id}); }
  if (button.dataset.r === 'toggle') act('toggleRoutine', {id: routine.id, enabled: !routine.enabled});
};
$('#newRoutine').onclick = () => openRoutine(null);
function openRoutine(routine) {
  const actions = routine ? routine.actions.map(action => ({...action})) : [{type: 'command', target: '', requires: false}];
  dialog('routine', routine ? 'Edit routine' : 'New routine', `
    <label>When I say<input autofocus class="field" id="rtTrig" maxlength="256" value="${esc(routine?.trigger ?? '')}" placeholder="Focus time"></label>
    <label>Off phrase (optional)<input class="field" id="rtOff" maxlength="256" value="${esc(routine?.offPhrase ?? '')}" placeholder="End focus"></label>
    <div class="rowhead" style="margin:14px 0 0"><span style="color:var(--dim)">Steps, in order</span><button class="plain" id="rtAdd">${icon('plus')}Add step</button></div>
    <div class="steps-editor" id="rtRows"></div>
    <label class="check"><input type="checkbox" id="rtStrict" ${actions.length > 1 && actions.slice(1).every(a => a.requires) ? 'checked' : ''}>Stop if a step fails</label>
    <div class="row-actions">${routine ? `<button class="plain danger" id="rtDelete">${icon('trash')}Delete</button><button class="plain" id="rtRun">${icon('play')}Run</button>` : ''}<span class="grow"></span><button class="plain" data-close>Cancel</button><button class="cta" id="rtSave">Save</button></div>`, {wide: true});
  function drawRows() {
    $('#rtRows').innerHTML = actions.map((a, i) => {
      const type = actionType(a.type);
      return `<div class="step-row"><span class="n">${i + 1}</span><select aria-label="Step ${i + 1}">${actionTypes.filter(t => t.selectable || t.type === a.type).map(t =>
        `<option value="${esc(t.type)}" ${t.type === a.type ? 'selected' : ''}>${esc(t.title)}</option>`).join('')}</select>
        <input class="field" maxlength="4096" aria-label="Target ${i + 1}" placeholder="${esc(type?.placeholder ?? '')}" value="${esc(a.target)}" ${type?.requiresValue ? '' : 'disabled'}>
        <button class="icon" aria-label="Remove step ${i + 1}" ${actions.length === 1 ? 'disabled' : ''}>${icon('close')}</button></div>`;
    }).join('');
    $$('#rtRows .step-row').forEach((row, i) => {
      $('select', row).onchange = ({target}) => { actions[i].type = target.value; actions[i].target = ''; drawRows(); $$('#rtRows select')[i].focus(); };
      $('input', row).oninput = ({target}) => { actions[i].target = target.value; };
      $('button', row).onclick = () => { actions.splice(i, 1); drawRows(); };
    });
    $('#rtAdd').disabled = actions.length >= 100;
  }
  $('#rtStrict').onchange = ({target}) => actions.forEach((action, index) => { action.requires = index > 0 && target.checked; });
  $('#rtAdd').onclick = () => { actions.push({type: 'command', target: '', requires: $('#rtStrict').checked}); drawRows(); };
  $('#rtSave').onclick = async () => {
    const saved = await act('saveRoutine', {id: routine?.id ?? '', trigger: $('#rtTrig').value.trim(), off: $('#rtOff').value.trim(), actions});
    if (saved === true) closeSheet();
  };
  if (routine) {
    $('#rtDelete').onclick = async () => {
      if (await act('deleteRoutine', {id: routine.id}) !== true) return;
      await new Promise(resolve => setTimeout(resolve, 150));
      if (!routines.some(r => r.id === routine.id)) closeSheet();
    };
    $('#rtRun').onclick = () => { closeSheet(); navigate('assistant'); act('runRoutine', {id: routine.id}); };
  }
  drawRows();
}

/* ------------------------------------------------------------------ activity */
segment('#activitySeg', 'f', filter => {
  activityFilter = filter;
  $('#activityLog').hidden = filter === 'stats';
  $('#activityStats').hidden = filter !== 'stats';
  if (filter === 'stats') renderActivity(); else renderLog();
});
segment('#rangeSeg', 'range', value => { range = value; renderActivity(); });
const LOG_ICONS = {heard: 'wave', done: 'check', failed: 'close', ignored: 'minus', info: 'info'};
const logSearch = $('#logSearch'), logList = $('#logList');
logSearch.oninput = renderLog;

function logEvent(original) {
  const stamp = original.match(/^\[(\d{4}-\d\d-\d\dT[^\]]+)\]\s*/);
  const date = stamp && new Date(stamp[1]);
  const valid = date && !isNaN(date);
  const body = valid ? original.slice(stamp[0].length) : original;
  const tags = body.match(/^(?:\[[^\]]+\]\s*)+/)?.[0] || '';
  const message = body.slice(tags.length).trim().replace(/ +\u2014 +/g, ', ');
  const event = {original, date: valid ? date : null, body, kind: 'info', title: message || body};
  const request = message.match(/^(FINAL|Received|Ignored|Enqueued \(\w+\)|HIGH priority queued|started|finished|Planning): '([\s\S]+)'/);
  if (request) {
    const [, verb, words] = request;
    event.request = words;
    event.title = '“' + words + '”';
    if (verb === 'Ignored') return {...event, kind: 'ignored', detail: 'Ignored because it didn’t sound like a command.', closed: true};
    if (verb === 'finished') return {...event, kind: 'done', detail: 'Finished', closed: true};
    if (verb === 'started' || verb === 'Planning') return {...event, running: true, step: verb === 'Planning', detail: 'Started'};
    if (/queued/i.test(verb)) return {...event, queued: true, detail: 'Queued'};
    return {...event, kind: 'heard', detail: tags.includes('[Typed]') ? 'Typed command' : 'Heard'};
  }
  const result = message.match(/^(✓|✗|Finished after \d+ ms:|Stopped after \d+ ms:)\s*([\s\S]+)/);
  if (result) {
    event.kind = /^(✓|Finished)/.test(result[1]) ? 'done' : 'failed';
    event.title = result[2].replace(/^✓\s*/, '').replace(/ \(\d+ ms\)$/, '');
    event.step = tags.startsWith('[Assistant]') && event.title.startsWith('@');
    event.result = !event.step && (!tags || tags.startsWith('[Assistant]') || tags.startsWith('[Automation]'));
    if (event.step) event.title = event.kind === 'done' ? 'Completed a step' : 'A step failed';
  } else if (/\[ERROR\]/i.test(tags) || /\b(failed|error|refused|blocked|watchdog)\b/i.test(message)) event.kind = 'failed';
  else if (/\b(ignored|skipped|dropped|suppressed)\b/i.test(message)) event.kind = 'ignored';
  else if (tags.startsWith('[Assistant]')) {
    event.step = /^(→|First step after|Read the screen:|Nothing visibly changed)/.test(message);
    if (message === 'Paused.') event.title = 'Assistant paused.';
    if (message.startsWith('Mode ')) event.title = 'Assistant mode ' + message.slice(5);
    if (message.startsWith('→')) event.title = 'Sent to the assistant';
    if (message.startsWith('First step after')) event.title = 'Started the first step';
  } else if (/^▶/.test(message) || tags.startsWith('[Plan]')) event.step = true;
  return event;
}

// The bridge sends the newest lines first. Join only consecutive stages of the
// same request, and attach unlabelled steps only inside an active execution.
function logGroups(history) {
  const groups = [];
  for (const line of history.slice().reverse().map(logEvent)) {
    const last = groups.at(-1);
    const same = line.request && last?.request === line.request;
    const next = same && (line.closed || line.step || (line.running && !last.running) ||
      (line.queued && !last.queued && !last.running));
    const step = !line.request && last?.running && (line.step || line.result);
    if (!(next || step) || last.closed) {
      groups.push({...line, lines: [line]});
      continue;
    }
    last.lines.push(line);
    last.running ||= line.running;
    last.queued ||= line.queued;
    last.closed = line.closed;
    if (last.kind === 'failed' || (last.kind === 'done' && line.closed)) continue;
    if (!line.step || line.request) {
      last.kind = line.kind;
      last.detail = line.detail || line.title;
    }
  }
  return groups.reverse();
}

function renderLog() {
  if (!state) return;
  const now = new Date(), yesterday = new Date(now);
  yesterday.setDate(now.getDate() - 1);
  const clock = new Intl.DateTimeFormat('en-GB', {timeStyle: 'medium', hourCycle: 'h23'});
  const calendar = new Intl.DateTimeFormat('en-GB', {dateStyle: 'medium'});
  const zone = new Intl.DateTimeFormat('en-IN', {timeZoneName: 'short'});
  const zoneName = date => zone.formatToParts(date).find(part => part.type === 'timeZoneName').value;
  const full = date => date ? calendar.format(date) + ', ' + clock.format(date) + ' ' + zoneName(date) : '';
  const query = logSearch.value.trim().toLowerCase();
  const entries = logGroups(state.history).filter(item => {
    const raw = item.lines.map(line => line.original).join('\n');
    if (activityFilter !== 'all' && (activityFilter === 'dictation') !== /dictat/i.test(raw)) return false;
    return !query || [raw, item.title, item.detail, full(item.date)].join(' ').toLowerCase().includes(query);
  });
  const recent = state.logCount > state.history.length ? 'Latest ' + state.history.length + ' of ' : '';
  const count = query ? entries.length + (entries.length === 1 ? ' match' : ' matches') :
    recent + state.logCount + (state.logCount === 1 ? ' entry' : ' entries') + ' this session';
  text('#logCount', count + ' · ' + zoneName(now));
  const expanded = new Set($$('details[open]', logList).map(row => row.dataset.key));
  const focused = document.activeElement.closest('.log-entry');
  const target = document.activeElement.matches('button') ? 'button' : 'summary';
  let day;
  logList.innerHTML = entries.map(({date, kind, title, detail, lines}, index) => {
    const key = date?.toDateString() || 'Undated';
    const label = key === now.toDateString() ? 'Today' : key === yesterday.toDateString() ? 'Yesterday' :
      date?.toLocaleDateString('en-GB', {dateStyle: 'long'}) || 'Undated';
    const heading = day === key ? '' : `<h3>${esc(label)}</h3>`;
    day = key;
    const id = (date?.getTime() ?? '') + ':' + lines[0].body;
    const stamp = esc(full(date));
    return `${heading}<details class="log-entry" data-key="${esc(id)}" ${expanded.has(id) ? 'open' : ''}>
      <summary title="${stamp}">
        <span role="img" aria-label="${kind}" class="log-icon ${kind}">${icon(LOG_ICONS[kind])}</span>
        <span class="log-text"><span>${esc(title)}</span>${detail ? `<small>${esc(detail)}</small>` : ''}</span>
        <span class="log-time"><time aria-label="${stamp}">${date ? clock.format(date) : ''}</time>${icon('next')}</span>
      </summary>
      <div class="log-details">${lines.map(line => `<p><time>${esc(full(line.date))}</time>${esc(line.body)}</p>`).join('')}
        <button class="link" data-log-copy="${index}">${icon('copy')}Copy original ${lines.length === 1 ? 'line' : 'lines'}</button>
      </div></details>`;
  }).join('') || `<p class="empty">${query ? 'No matching activity.' : activityFilter === 'dictation' ? 'No dictation yet.' : activityFilter === 'commands' ? 'No commands yet.' : 'No activity yet.'}</p>`;
  if (focused) {
    const row = $$('.log-entry', logList).find(node => node.dataset.key === focused.dataset.key);
    if (row) $(target, row).focus({preventScroll: true});
  }
  logList.onclick = event => {
    const button = event.target.closest('[data-log-copy]');
    if (button) copyText(entries[button.dataset.logCopy].lines.map(line => line.original).join('\n'));
  };
}
let activityGeneration = 0;
async function renderActivity() {
  const generation = ++activityGeneration, target = $('#usage');
  const result = await act('activity', {range});
  if (!result || generation !== activityGeneration || S.view !== 'activity' || activityFilter !== 'stats') return;
  const {values: v, bars} = result, monthly = range === 'year' || range === 'lifetime';
  const metric = (label, key) => `<div><dt>${label}</dt><dd>${esc(v[key])}</dd></div>`;
  const unit = monthly ? 3600 : 60, suffix = monthly ? 'h' : 'm';
  const peak = Math.max(2, Math.ceil(Math.max(0, ...bars.map(b => b.seconds)) / unit / 2) * 2);
  const ticks = [peak, peak / 2, 0].map(x => `<span>${x}${suffix}</span>`).join('');
  const columns = bars.map(b => {
    const label = monthly ? new Date(b.date + '-01T12:00:00').toLocaleString('en-GB', {month: 'short'}) : b.date.split('-').reverse().join('/');
    const info = `${monthly ? b.date : label} · ${b.speak} · ${b.sess} sessions · ${b.words} words`;
    return `<button class="bar" aria-label="${esc(info)}" title="${esc(info)}"><i style="height:${Math.min(100, 100 * b.seconds / (unit * peak))}%"></i><span>${esc(label)}</span></button>`;
  }).join('');
  target.innerHTML = `<div class="group chart">
      <dl class="summary">${metric('Time spoken', 'kpiTime')}${metric('Sessions', 'kpiSessions')}${metric('Commands', 'kpiCommands')}${metric('Success rate', 'kpiSuccess')}</dl>
      ${bars.length ? `<div class="graph" role="group" aria-label="Time spoken per ${monthly ? 'month' : 'day'}"><div class="ticks">${ticks}</div><div class="bars">${columns}</div></div>` : '<p class="note">No usage recorded for this period.</p>'}
      <div class="bar-info">${monthly ? 'Hours spoken per month' : 'Minutes spoken per day'}</div>
    </div>
    <dl class="group counts">
      ${metric('Words dictated (est.)', 'statWords')}${metric('Time saved', 'statSaved')}${metric('Copies', 'statCopies')}${metric('Failed commands', 'statFailed')}
    </dl><p class="note">Time saved compares speaking with typing at 40 words per minute.</p>`;
  const detail = $('.bar-info', target), caption = detail.textContent;
  $$('.bar', target).forEach(bar => {
    bar.onfocus = bar.onmouseenter = bar.onclick = () => { detail.textContent = bar.title; };
    bar.onblur = bar.onmouseleave = () => { detail.textContent = caption; };
  });
}

/* ------------------------------------------------------------------ panel preview */
const SAMPLE = {
  formatted: 'Let’s move the design review to Thursday at 10 AM. Please send the updated prototype before the meeting.',
  original: 'lets move the design review to thursday at ten am please send the updated prototype before the meeting'
};
let previewOriginal = false;
function panelPreview() {
  const box = markup => `<div class="float"><div class="voicebox">${markup}</div></div>`;
  const result = () => box(tideHUD({mode: 'dictation', phase: 'result', original: previewOriginal, hasOriginal: true,
    message: SAMPLE[previewOriginal ? 'original' : 'formatted'], engine: NAMES[state?.preferences.shortcutEngine] ?? 'Parakeet v2'}));
  const engine = NAMES[state?.preferences.shortcutEngine] ?? 'Parakeet v2';
  dialog('panels', 'Shortcut panels', `<div class="gallery" id="gallery">
    <h3>Dictation · ⇧⌘D</h3>${box(tideHUD({mode: 'dictation', phase: 'recording', engine}))}${box(tideHUD({mode: 'dictation', phase: 'processing', engine}))}<div data-slot="result">${result()}</div>
    <p class="note" style="text-align:center">When pasting succeeds, the panel closes by itself.</p>
    <h3>Voice command · ⇧⌘A</h3>${box(tideHUD({mode: 'command', phase: 'recording', engine}))}${box(tideHUD({mode: 'command', phase: 'result', message: 'Opened jarvis_code in Visual Studio Code.', commandMeta: '212 ms'}))}
    <h3>Quick answers</h3><div class="answers">${[{kind: 'time', text: new Date().toLocaleTimeString([], {hour: 'numeric', minute: '2-digit'}), meta: 'Local system clock'},
      {kind: 'info', text: 'Battery 82%', meta: 'On battery power'}, {kind: 'info', text: 'Wi-Fi: Studio 5G', meta: 'Connected'}]
      .map(values => `<div class="float">${tideAnswer(values, false)}</div>`).join('')}</div>
  </div>`, {wide: true});
  $('#gallery').onclick = event => {
    const action = event.target.closest('[data-hud]')?.dataset.hud;
    if (action === 'orig') { previewOriginal = !previewOriginal; $('[data-slot="result"]').innerHTML = result(); }
    if (action === 'copy') copyText(SAMPLE[previewOriginal ? 'original' : 'formatted']);
  };
}
$('#previewPanels').onclick = () => { previewOriginal = false; panelPreview(); };

/* ------------------------------------------------------------------ settings */
let subpage = '';
const SUB_TITLES = {display: 'Display & sound', files: 'Files & projects', services: 'History & services', safeguards: 'Command safeguards'};
function openSub(page) {
  if (!Object.hasOwn(SUB_TITLES, page) || !state) return;
  if (S.view !== 'settings' || settingsTab !== 'general') navigate('settings', 'general', false);
  subpage = page; view.scrollTop = 0;
  $('#generalMain').hidden = true; $('#generalSub').hidden = false; $('#settingsSeg').hidden = true;
  renderSub(); $('#crumb').focus();
  if (page === 'display') act('displayOpened');
}
function closeSub() {
  subpage = ''; $('#generalMain').hidden = false; $('#generalSub').hidden = true; $('#settingsSeg').hidden = false;
}
function renderSub() {
  if (!subpage) return;
  const {folders, setup} = state;
  const content = {
    display: () => section('Display', [
      line('Brightness', '', slider('brightness', 'Brightness')),
      line('Contrast', 'For external displays that support it.', slider('contrast', 'Contrast')),
      line('Display mode', '', '<span class="value" data-fill="profile"></span>'),
      `<div class="line"><div>Restore display visibility<small data-fill="recovery"></small></div>${nativeButton('Restore', 'restoreDisplay')}</div>`
    ]) + section('Sound', [
      line('Output', '', '<span class="value" data-fill="output"></span>'),
      `<div class="line"><div>Output volume<small data-fill="volumeDetail"></small></div>${slider('volume', 'Output volume')}</div>`,
      line('Mute', '', '<button role="switch" data-mute aria-label="Mute" aria-checked="false"><span class="toggle"></span></button>'),
      line('Sound settings', 'Choose another output in System Settings.', nativeButton('Open', 'soundSettings'))
    ]),
    files: () => folderSection('Project folders', 'root', 'Each folder inside is a project you can open by name.', 'Add project folder', 'project')
      + folderSection('Named projects', 'alias', 'The name is what you say to open the project.', 'Add project', 'alias')
      + folderSection('Search locations', 'search', 'Extra folders for file search.', 'Add search folder', 'search'),
    services: () => section('Local services', [
      line('Local helper', setup.helper, setupButton('helper'))
    ]) + section('History', [
      line('Save what Jarvis hears', 'Keeps spoken requests and their results on this Mac, in your history and the logs. Usage totals are always kept.', switchFor('eventLog', 'Save what Jarvis hears'))
    ]) + section('Spotify', [line('Spotify desktop app', setup.spotify, setupButton('spotify'))]),
    safeguards: () => section('Command safeguards', [
      line('Destructive actions', 'Jarvis never deletes files or erases disks.', '<span class="pill bad">Always blocked</span>'),
      line('Privileged commands', 'Actions that need administrator access.', '<span class="pill bad">Always blocked</span>'),
      line('Package installs', 'Jarvis shows the source and installs nothing.', '<span class="pill warn">Preview only</span>')
    ]) + section('Memory', [
      line('Memory limit', 'Jarvis quits if it uses more than this.', `<select data-pref="memoryLimit" aria-label="Memory limit"><option value="0">Off</option>${[2, 4, 6, 8].map(gb => `<option value="${gb}">${gb} GB</option>`).join('')}</select>`)
    ]) + section('Diagnostics', [
      line('Dictation diagnostics', 'Development logs for raw input and timings.', switchFor('dictationLog', 'Dictation diagnostics')),
      line('Diagnostics', 'Session logs and crash reports stay on this Mac.', nativeButton('Open logs', 'openLogs'))
    ])
  };
  const root = $('#subContent');
  const html = `<h2 class="subhead">${esc(SUB_TITLES[subpage])}</h2>` + content[subpage]();
  const focused = root.contains(document.activeElement) ? document.activeElement : null;
  if (root.dataset.content === html || (root.dataset.page === subpage && focused?.matches('input, select'))) return;
  const position = focused ? $$('button', root).indexOf(focused) : -1;
  root.dataset.content = html; root.dataset.page = subpage; root.innerHTML = html;
  if (position >= 0) $$('button', root)[position]?.focus({preventScroll: true});
  renderPreferences(state.preferences); renderVolume(state.volume); renderDisplay(state.display);
}
function folderSection(title, kind, help, label, choose) {
  const rows = state.folders.filter(folder => folder.kind === kind).map(folder =>
    `<div class="line folder-row"><div><input class="field" data-rename="${esc(folder.id)}" value="${esc(folder.name)}" maxlength="128" aria-label="Name of ${esc(folder.path)}"><small>${esc(folder.path)}</small></div>
      <button class="icon" data-action="removeFolder" data-args="${esc(JSON.stringify({id: folder.id}))}" aria-label="Remove ${esc(folder.name)} from Jarvis" title="Remove from Jarvis">${icon('close')}</button></div>`);
  return section(title, [...rows, line(rows.length ? 'Add another' : 'None yet', help, nativeButton(label, 'chooseFolder', {kind: choose}))]);
}
document.addEventListener('change', event => {
  const input = event.target;
  if (!input.matches('[data-rename]')) return;
  const folder = state.folders.find(item => item.id === input.dataset.rename), name = input.value.trim();
  if (!folder || !name) { input.value = folder?.name ?? ''; return; }
  act('renameFolder', {id: folder.id, name});
});
$$('[data-sub]').forEach(button => button.onclick = () => openSub(button.dataset.sub));
$('#crumb').onclick = () => {
  const button = $(`[data-sub="${subpage}"]`);
  closeSub();
  const more = button.closest('details');
  if (more) more.open = true;
  button.focus();
};

const SETUP_TOPICS = [
  ['microphone', 'Microphone', 'For voice commands and dictation.'],
  ['accessibility', 'Accessibility', 'Type at the cursor and control apps.'],
  ['intentModel', 'Cue, the command model', 'Understand commands on this Mac.'],
  ['helper', 'Local helper', 'Share the command model with developer tools.'],
  ['spotify', 'Spotify', 'Play music by voice.']
];
function renderModel(model) {
  $('#modelCheck').closest('.line').hidden = !!model.builtIn;
  text('#modelDesc', [model.installed ? `Version ${model.installed} is installed.` : 'No intent model installed.',
    model.latest && model.update ? `Version ${model.latest} is available.` : '', model.message].filter(Boolean).join(' '));
  text('#modelCheck', model.busy && !model.downloading ? 'Checking…' : 'Check for updates');
  $('#modelCheck').disabled = model.busy;
  $('#modelCheck').hidden = model.downloading;
  $('#modelProg').hidden = !model.downloading;
  $('#modelProg > i').style.width = model.progress + '%';
  $('#modelInstall').hidden = !model.update && !!model.installed && !model.downloading;
  text('#modelInstall', model.downloading ? 'Cancel' : model.installed ? 'Install update' : 'Download model');
  $('#modelInstall').disabled = model.busy && !model.downloading;
}
$('#modelCheck').onclick = () => act('checkModel');
$('#modelInstall').onclick = () => act(state?.model.downloading ? 'cancelModel' : 'installModel');
function speechModelButton(m, inGuide = false) {
  const button = (label, action, args, style) => nativeButton(label, action, args, style, label + ' ' + m.name);
  if (m.busy) return button('Pause', 'cancelSpeechModel', {id:m.id});
  if (!m.available) return '';
  const selected = state.preferences.shortcutEngine;
  if (m.failed) return button('Try again', 'setting', {key:'shortcutEngine', value:m.id});
  if (m.installed) return m.id === selected ? '' : button('Use', 'setting', {key:'shortcutEngine', value:m.id});
  if (inGuide && state.setup.speechModels.some(other => other.busy)) return '<button class="plain" disabled>Download</button>';
  const select = inGuide || !state.setup.speechModels.some(other => other.installed && other.id === selected);
  return button(m.received ? 'Resume' : m.status ? 'Try again' : 'Download', 'installSpeechModel', {id:m.id, select}, inGuide || !select ? 'plain' : 'cta');
}
function renderSetup(setup, model) {
  const done = setup.essentials, mic = setup.microphone === 'Ready';
  const selected = setup.speechModels.find(m => m.id === state.preferences.shortcutEngine);
  const available = setup.speechModels.some(m => m.available);
  const steps = [];
  if (!mic) steps.push('allow microphone access');
  if (!selected?.installed) {
    if (!available) steps.push('check speech model availability');
    else if (setup.speechModels.some(m => m.busy)) steps.push('wait for the speech model to download');
    else steps.push(setup.speechModels.some(m => m.installed) ? 'choose a speech model' : 'download a speech model');
  }
  text('#ringVal', done + '/2');
  $('#ringArc').style.strokeDashoffset = 169.6 * (1 - done / 2);
  text('#setupTitle', done === 2 ? 'Jarvis is ready' : done ? 'One step left' : 'Set up voice shortcuts');
  text('#setupHint', steps.length ? 'To use voice shortcuts, ' + steps.join(' and ') + '.' : 'Press ⇧⌘A for a command or ⇧⌘D to dictate.');
  const list = $('#setupList');
  const focused = list.contains(document.activeElement) ? document.activeElement : null;
  const opener = list.contains(lastFocus) ? lastFocus : null;
  const topic = focused?.dataset.setup || opener?.dataset.setup;
  const speech = focused?.closest('#speechModels .line');
  const rows = SETUP_TOPICS.map(([id, name, desc]) => {
    const ok = SETUP[id](state).ok;
    const label = ok ? 'Ready' : id === 'intentModel' && model.damaged ? 'Repair' : 'Set up';
    const style = ok ? 'link ready' : id === 'microphone' ? 'cta' : 'plain';
    return line(name, desc, `<button class="${style}" data-setup="${id}" aria-label="${name}, ${label}. View details">${ok ? icon('check') : ''}${label}${ok ? icon('next') : ''}</button>`);
  });
  $('#setupCore').innerHTML = rows[0];
  $('#setupOptions').innerHTML = rows.slice(1, 3).join('');
  $('#setupExtras').innerHTML = rows.slice(3).join('');
  $('#speechModels').innerHTML = setup.speechModels.map(m => {
    const active = m === selected && m.installed && !m.failed;
    const status = m.status === 'Installed' && active ? '' : m.status;
    return `<div class="line" id="speech-model-${esc(m.id)}">
      <div>Speech model<small>${esc(m.name)} · ${esc(m.detail)}</small>${status ? `<small role="status">${esc(status)}</small>` : ''}</div>
      <div class="row-actions">
        ${m.busy ? `<div class="progress"><i style="width:${100 * m.received / m.bytes}%"></i></div>` : ''}
        ${active ? `<span class="ready">${icon('check')}In use</span>` : ''}${speechModelButton(m)}
      </div></div>`;
  }).join('') || line('Speech model', 'No speech models available.', '');
  if (topic) {
    const button = $(`[data-setup="${topic}"]`, list);
    if (focused?.dataset.setup) button.focus({preventScroll: true});
    if (opener) lastFocus = button;
  }
  if (speech) document.getElementById(speech.id)?.querySelector('button')?.focus({preventScroll: true});
  for (const m of setup.speechModels) {
    for (const option of $$('#shortcutModel option').filter(option => option.value === m.id)) {
      option.disabled = !m.installed; option.textContent = (NAMES[m.id] ?? m.name) + (m.installed ? '' : ' (not installed)');
    }
  }
}
/* Setup sheets. The status region follows the app; the forms below it are drawn once, so typing is never lost. */
const setupButton = (topic, label = 'Details') => `<button class="plain" data-setup="${topic}">${esc(label)}</button>`;
const setupStep = (label, operation, style = 'plain') => ({label, operation, style});
const SETUP = {
  microphone: ({setup}) => setup.microphone === 'Ready'
    ? {ok: true, title: 'Microphone access is on', detail: 'Jarvis listens only while you record or use live listening.', steps: [setupStep('Open System Settings', 'settings')]}
    : {title: 'Jarvis needs the microphone', detail: 'It is used for voice commands, dictation and live listening. Audio stays on this Mac.', steps: [setupStep('Allow microphone', 'request', 'cta'), setupStep('Open System Settings', 'settings')]},
  accessibility: ({setup}) => setup.accessibility === 'Ready'
    ? {ok: true, title: 'Accessibility access is on', detail: 'Jarvis can type dictation at your cursor and control apps.', steps: [setupStep('Open System Settings', 'settings')]}
    : {title: 'Jarvis needs Accessibility access', detail: 'It lets Jarvis type dictation at your cursor and control apps.',
      list: ['Open System Settings.', 'Turn on Jarvis under Privacy & Security → Accessibility.', 'If Jarvis is on already but this still shows, turn it off and on again.'], steps: [setupStep('Open System Settings', 'settings', 'cta')]},
  intentModel: ({model}) => model.builtIn ? {ok: true, title: 'Cue is built in', detail: 'Understands your commands on this Mac when assistant mode is off. It updates together with Jarvis.', steps: []} : ({
    ok: !!model.installed && !model.damaged,
    title: model.damaged ? 'The model needs repair' : model.installed ? `Version ${model.installed} is installed` : 'The model is not installed',
    detail: ['Understands your commands on this Mac.', model.message || (model.latest && model.update ? `Version ${model.latest} is available.` : '')].filter(Boolean).join(' '),
    busy: model.busy, progress: model.downloading ? model.progress : null,
    actions: model.downloading ? nativeButton('Cancel', 'cancelModel')
      : (model.installed && !model.update ? '' : nativeButton(model.installed ? 'Install update' : 'Download model', 'installModel', {}, 'cta'))
        + nativeButton('Check for updates', 'checkModel') + (model.installed ? setupAction('intentModel', setupStep('Reinstall', 'reinstall')) : '')
  }),
  helper: ({setup}) => setup.helper === 'Backend running'
    ? {ok: true, title: 'The helper is running', detail: 'It shares the command model with developer tools on this Mac.', steps: [setupStep('Restart helper', 'start')]}
    : {title: setup.helper === 'Backend off' ? 'The helper is off' : setup.helper, detail: 'Optional. It shares the command model with developer tools on this Mac.', steps: [setupStep('Start helper', 'start', 'cta')]},
  spotify: ({setup: {details: d}}) => d.spotifyInstalled
    ? {ok: true, title: 'Spotify is installed', detail: 'Jarvis controls the Spotify app. macOS may ask you to allow it the first time.', steps: [setupStep('Open Spotify', 'open'), setupStep('Automation settings', 'settings')]}
    : {title: 'Spotify is not installed', detail: 'Install the Spotify desktop app to play music by voice.', steps: []}
};
const setupAction = (topic, {label, operation, style}) => `<button class="${style}" data-setup-run="${operation}" data-topic="${topic}">${esc(label)}</button>`;
const setupTopic = () => currentDialog.startsWith('setup:') ? currentDialog.slice(6) : '';
function setupSheet(topic) {
  if (!state || !Object.hasOwn(SETUP, topic)) return;
  dialog('setup:' + topic, SETUP_TOPICS.find(([id]) => id === topic)[1], `<div id="setupStatus"></div>${topic === 'helper' ? `<div class="group">
    ${line('When to run', '', '<select data-pref="helperMode" aria-label="When to run the helper"><option value="automatic">Automatic</option><option value="always">Always running</option><option value="off">Off</option></select>')}</div>` : ''}
    `);
  renderSetupSheet();
  act('setupOpened', {topic});
}
function renderSetupSheet() {
  const topic = setupTopic(), root = $('#setupStatus');
  if (!topic || !root) return;
  const view = SETUP[topic](state), d = state.setup.details;
  const working = d.busy === topic, notice = d.notice?.topic === topic ? d.notice : null;
  const actions = view.actions ?? view.steps.map(step => setupAction(topic, step)).join('');
  const html = `<div class="setup-state ${view.ok ? 'ok' : ''}"><span class="mark ${view.ok ? 'done' : 'partly'}">${icon(view.ok ? 'check' : 'info')}</span><div><b>${esc(view.title)}</b><p>${esc(view.detail)}</p></div></div>
    ${view.list ? `<ol class="how">${view.list.map(item => `<li>${esc(item)}</li>`).join('')}</ol>` : ''}
    ${view.progress != null ? `<div class="progress"><i style="width:${Number(view.progress)}%"></i></div>` : ''}
    ${working ? `<p class="setup-note" role="status"><span class="busy"></span><span>${esc(d.progress || 'Working…')}</span></p>` : notice ? `<p class="setup-note ${notice.failed ? 'bad' : ''}" role="status">${esc(notice.text)}</p>` : ''}
    ${actions ? `<div class="row-actions">${actions}</div>` : ''}`;
  if (root.dataset.content !== html) {
    const position = root.contains(document.activeElement) ? $$('button', root).indexOf(document.activeElement) : -1;
    root.dataset.content = html; root.innerHTML = html;
    if (position >= 0) ($$('button', root)[position] ?? sheetEl).focus({preventScroll: true});
  }
  $$('[data-setup-run]', sheetEl).forEach(button => { button.disabled = !!d.busy; });
}
document.addEventListener('click', event => {
  const opener = event.target.closest('[data-setup]'), run = event.target.closest('[data-setup-run]');
  if (opener) setupSheet(opener.dataset.setup);
  if (run && !run.disabled) act('setupAction', {topic: run.dataset.topic, operation: run.dataset.setupRun});
});

$('#runnerToggle').onclick = () => {
  const runner = $('#runner'); runner.hidden = !runner.hidden;
  text('#runnerToggle', runner.hidden ? 'Start test runner' : 'Close test runner');
  if (!runner.hidden) $('#runnerInput').focus();
};
async function runTest() {
  const value = $('#runnerInput').value.trim();
  if (!value) return;
  $('#runnerGo').disabled = true; text('#runnerStatus', 'Evaluating…');
  try {
    const result = await native('testIntent', {text: value});
    text('#runnerStatus', `${result.outcome} · ${result.elapsedMs} ms`);
    text('#runnerOut', JSON.stringify(result, null, 2));
  } catch (error) { text('#runnerStatus', error.message || String(error)); text('#runnerOut', '{ }'); }
  finally { $('#runnerGo').disabled = false; }
}
$('#runnerGo').onclick = runTest;
$('#runnerInput').onkeydown = event => { if (event.key === 'Enter') runTest(); };
$('#fullRunner').onclick = () => act(state?.testRunning ? 'stopRunner' : 'openRunner');

/* ------------------------------------------------------------------ file search */
const DRAFT = {query: '', scope: '', mode: 'name', kind: 'any', date: 'any', minBytes: 0, maxBytes: 0};
let draft = {...DRAFT}, searchResults = [], selected = 0, searchTimer, searchGeneration = 0;
const spotOpen = () => !shade.hidden && shade.dataset.kind === 'files';
function fileKind(file) {
  if (file.directory) return 'folder';
  const ext = file.name.split('.').pop().toLowerCase();
  if (ext === 'pdf') return 'pdf';
  if (['png', 'jpg', 'jpeg', 'gif', 'heic', 'webp', 'tiff', 'svg'].includes(ext)) return 'image';
  if (ext === 'app') return 'app';
  return 'doc';
}
function fileIcon(kind) {
  let art;
  if (kind === 'folder') art = '<path d="M1 9Q1 6 4 6H13L17 10H31Q35 10 35 14V30H1Z" fill="#328cdc"/><path d="M3 12H33V29H3Z" fill="#e0f7ff"/><rect x="1" y="14" width="34" height="20" rx="3" fill="#68bdf8"/><path d="M2 16H34" stroke="#abe3ff"/>';
  else if (kind === 'image') art = '<rect x="2" y="6" width="32" height="28" rx="4" fill="#ecf6ff"/><rect x="4" y="8" width="28" height="24" rx="2" fill="#8694eb"/><circle cx="24" cy="15" r="4" fill="#ffe9cd"/><path d="M4 28L13 17L25 32H4Z" fill="#d9cdff"/><path d="M12 32L24 21L32 28V32Z" fill="#554fa0"/>';
  else if (kind === 'app') art = '<rect x="3" y="4" width="30" height="30" rx="8" fill="#5b8cff"/><path d="M12 19h12M18 13v12" stroke="white" stroke-width="2.6" stroke-linecap="round"/>';
  else art = '<path d="M6 5Q6 2 9 2H22L31 11V35Q31 38 28 38H9Q6 38 6 35Z" fill="#e8edf5"/><path d="M22 2L31 11H24Q22 11 22 9Z" fill="#9aacc3"/><path stroke="#96a3ba" stroke-width="1.4" d="M10 15H27M10 19H27M10 23H27M10 27H23"/>' +
    (kind === 'pdf' ? '<rect x="2" y="22" width="25" height="12" rx="2.5" fill="#ed575e"/><text x="14.5" y="31" fill="white" text-anchor="middle" font-family="system-ui" font-size="8.5" font-weight="700">PDF</text>' : '');
  return `<svg class="file-glyph" viewBox="0 0 36 40" aria-hidden="true">${art}</svg>`;
}
const KIND_NAMES = {folder: 'Folder', pdf: 'PDF document', image: 'Image', app: 'Application', doc: 'Document'};
function finderMarkup() {
  const options = (list, value) => list.map(o => `<option value="${esc(o.value)}" ${o.value === value ? 'selected' : ''}>${esc(o.title)}</option>`).join('');
  return `<section class="float finder"><div class="lookup">${icon('search')}<input id="spotInput" type="search" autocomplete="off" aria-label="Search files" placeholder="Search files and folders"><button class="icon" data-spot="clear" aria-label="Clear search">${icon('close')}</button></div>
    <div class="filterbar"><div class="segment" id="spotMode"><button data-mode="name" aria-pressed="true">Name</button><button data-mode="content" aria-pressed="false">Contents</button></div>
      <select id="spotScope" aria-label="Location">${folderOptions(draft.scope)}</select><span class="grow"></span>
      <button class="plain" data-spot="filters" aria-expanded="false">${icon('sliders')}Filters</button></div>
    <div class="filterbar" id="spotMore" hidden><select id="spotKind" aria-label="File type">${options(searchControls.kinds, draft.kind)}</select>
      <select id="spotDate" aria-label="Modified">${options(searchControls.dates, draft.date)}</select><button class="link" data-spot="reset">Reset</button></div>
    <div class="file-body empty" id="spotBody"><div class="results" id="spotList" role="listbox" aria-label="Search results"></div><div class="file-preview" id="spotPreview"></div></div>
    <div class="file-footer"><small role="status" id="spotCount"></small><button class="hud-btn" data-file="preview">Quick Look</button><button class="hud-btn" data-file="finder">Show in Finder</button><button class="hud-btn primary" data-file="open">Open ↵</button></div></section>`;
}
function applyDraft(next) {
  draft = {...DRAFT, ...next};
  $('#spotInput').value = draft.query ?? '';
  $('#spotScope').value = draft.scope && $$('#spotScope option').some(o => o.value === draft.scope) ? draft.scope : '';
  $('#spotKind').value = draft.kind; $('#spotDate').value = draft.date;
  press($('#spotMode'), 'mode', draft.mode);
  const filtered = draft.kind !== 'any' || draft.date !== 'any';
  $('#spotMore').hidden = !filtered; $('[data-spot="filters"]').setAttribute('aria-expanded', filtered);
}
async function openSpot(next) {
  if (spotOpen()) {
    if (next && next.query !== $('#spotInput').value.trim()) { clearTimeout(searchTimer); searchGeneration++; applyDraft(next); }
    $('#spotInput').focus(); return;
  }
  if (shade.hidden) lastFocus = document.activeElement;
  if (app.classList.contains('open')) sidebar(false);
  currentDialog = 'files'; shade.hidden = false; shade.dataset.kind = 'files'; shade.classList.remove('pop');
  sheetEl.classList.remove('wide'); sheetEl.removeAttribute('aria-labelledby'); sheetEl.setAttribute('aria-label', 'Search files');
  $('aside').inert = $('main').inert = true;
  sheetEl.innerHTML = finderMarkup();
  applyDraft(next ?? {scope: S.scope});
  $('#spotInput').focus();
  renderSearch({files: [], status: '', selectedID: ''});
  const generation = ++searchGeneration;
  const result = await act('searchState');
  if (!spotOpen() || generation !== searchGeneration || !result) return;
  if (result.hasContext) applyDraft(result.draft);
  renderSearch(result);
}
function closeSpot(notify = true) {
  if (!spotOpen()) return;
  clearTimeout(searchTimer); searchGeneration++;
  delete shade.dataset.kind;
  shade.hidden = true; sheetEl.replaceChildren(); currentDialog = '';
  $('aside').inert = $('main').inert = false;
  if (lastFocus?.isConnected) lastFocus.focus({preventScroll: true});
  if (notify) act('closeSearch');
}
function runSearch(delay = 210) {
  clearTimeout(searchTimer); searchGeneration++;
  draft.query = $('#spotInput').value.trim();
  if (!draft.query) { act('cancelSearch'); renderSearch({files: [], status: '', selectedID: ''}); return; }
  searchTimer = setTimeout(() => act('search', {...draft}), delay);
}
function renderSearch(result) {
  if (!spotOpen() || !result || (result.draft?.query && result.draft.query !== $('#spotInput').value.trim())) return;
  searchResults = result.files;
  selected = Math.max(0, searchResults.findIndex(file => file.id === result.selectedID));
  const list = $('#spotList');
  $('#spotBody').classList.toggle('empty', !searchResults.length);
  text('#spotCount', searchResults.length ? `${searchResults.length} result${searchResults.length === 1 ? '' : 's'}` : result.searching ? 'Searching…' : '');
  $$('[data-file]', sheetEl).forEach(button => { button.disabled = !searchResults.length; });
  if (!searchResults.length) {
    list.replaceChildren();
    $('#spotPreview').innerHTML = `<div class="files-empty" role="status">${esc(result.status || ($('#spotInput').value ? 'No matching files yet.\nTry a shorter name or change the filters.' : 'Type a file, folder or project name.'))}</div>`;
    return;
  }
  let group;
  list.innerHTML = searchResults.map((file, i) => {
    const heading = file.folder !== group ? `<div class="group-label">${esc(file.folder)}</div>` : '';
    group = file.folder;
    return heading + `<button class="match" role="option" tabindex="-1" data-i="${i}">${fileIcon(fileKind(file))}<span><b>${esc(file.name)}</b><small>${esc(file.path ?? file.folder)}</small></span></button>`;
  }).join('');
  previewFile();
}
function previewFile() {
  const file = searchResults[selected];
  $$('#spotList .match').forEach((item, i) => { item.setAttribute('aria-selected', i === selected); item.tabIndex = i === selected ? 0 : -1; });
  if (!file) { $('#spotPreview').replaceChildren(); return; }
  const kind = fileKind(file);
  $('#spotPreview').innerHTML = `${fileIcon(kind)}<b>${esc(file.name)}</b><small>${KIND_NAMES[kind]}${file.directory ? '' : ' · ' + esc(file.size)}</small>
    <dl><dt>Modified</dt><dd>${esc(file.date)}</dd><dt>Where</dt><dd>${esc(file.path ?? file.folder)}</dd></dl>`;
}
async function fileAction(operation, index = selected) {
  const file = searchResults[index];
  if (!file) return;
  const result = await act('fileAction', {operation, index: index + 1, id: file.id});
  if (result?.success && operation !== 'preview') closeSpot();
  if (result?.message) toast(result.message);
}
sheetEl.addEventListener('input', event => { if (event.target.id === 'spotInput') runSearch(); });
sheetEl.addEventListener('change', event => {
  if (!spotOpen()) return;
  if (event.target.id === 'spotScope') draft.scope = event.target.value;
  else if (event.target.id === 'spotKind') draft.kind = event.target.value;
  else if (event.target.id === 'spotDate') draft.date = event.target.value;
  else return;
  runSearch(0);
});
sheetEl.addEventListener('click', event => {
  if (!spotOpen()) return;
  const mode = event.target.closest('#spotMode [data-mode]');
  if (mode) { draft.mode = mode.dataset.mode; press($('#spotMode'), 'mode', draft.mode); runSearch(0); return; }
  const control = event.target.closest('[data-spot]')?.dataset.spot;
  if (control === 'clear') { $('#spotInput').value = ''; runSearch(); $('#spotInput').focus(); }
  if (control === 'filters') { const more = $('#spotMore'); more.hidden = !more.hidden; $('[data-spot="filters"]').setAttribute('aria-expanded', !more.hidden); }
  if (control === 'reset') { draft.kind = 'any'; draft.date = 'any'; $('#spotKind').value = 'any'; $('#spotDate').value = 'any'; runSearch(0); }
  const match = event.target.closest('.match');
  if (match) { selected = Number(match.dataset.i); previewFile(); }
  const file = event.target.closest('[data-file]');
  if (file && !file.disabled) fileAction(file.dataset.file);
});
sheetEl.addEventListener('dblclick', event => { const match = event.target.closest('.match'); if (match) fileAction('open', Number(match.dataset.i)); });
function keySearch(event) {
  if (!spotOpen() || event.target.tagName === 'SELECT') return false;
  if (['ArrowDown', 'ArrowUp'].includes(event.key) && searchResults.length) {
    event.preventDefault();
    selected = Math.min(searchResults.length - 1, Math.max(0, selected + (event.key === 'ArrowDown' ? 1 : -1)));
    previewFile(); $('.match[aria-selected="true"]')?.scrollIntoView({block: 'nearest'});
    return true;
  }
  if (event.key === 'Enter' && searchResults[selected] && (event.target.id === 'spotInput' || event.target.closest('.match'))) {
    event.preventDefault();
    fileAction(event.altKey ? 'preview' : event.metaKey ? 'finder' : 'open');
    return true;
  }
  return false;
}

const guide = setupGuide({act, copyText, nativeButton, speechModelButton, setupAction, setupStep, switchFor, text, efforts: EFFORTS, navigate});
/* ------------------------------------------------------------------ state */
function updateDesktop(snapshot) {
  const previous = state; state = snapshot;
  const changed = key => !previous || JSON.stringify(snapshot[key]) !== JSON.stringify(previous[key]);
  if (changed('preferences')) { renderPreferences(snapshot.preferences); renderTrusted(); }
  if (changed('assistant')) renderAssistant(snapshot.assistant);
  if (changed('agents')) renderAgents(snapshot.agents);
  if (changed('volume')) renderVolume(snapshot.volume);
  if (changed('display')) renderDisplay(snapshot.display);
  if (changed('model')) renderModel(snapshot.model);
  if (changed('setup') || changed('model') || changed('preferences')) { renderSetup(snapshot.setup, snapshot.model); renderSetupSheet(); }
  if (changed('dictation')) { dictation = snapshot.dictation; renderDictation(); }
  if (changed('recent')) renderRecent(snapshot.recent);
  if (changed('folders')) renderFolders();
  if (changed('appNotes')) renderAppNotes();
  if (changed('actionTypes')) actionTypes = snapshot.actionTypes;
  if (changed('routines') || changed('actionTypes')) { routines = snapshot.routines; renderRoutines(); }
  if (changed('build')) for (const [id, value] of Object.entries(snapshot.build)) text('#' + id, value);
  if (S.view === 'activity' && activityFilter !== 'stats' && (changed('history') || changed('logCount'))) renderLog();
  text('#fullRunner', snapshot.testRunning ? 'Stop full runner' : 'Open full runner');
  if (subpage) renderSub();
  guide.update(snapshot);
}

document.addEventListener('keydown', event => {
  if (event.isComposing) return;
  if (!$('#guide').hidden && shade.hidden) {
    if (event.key === 'Escape') act('guide', {move:'skip'});
    return;
  }
  if (keySearch(event)) return;
  if (event.key === 'Escape') {
    if (!shade.hidden) { event.preventDefault(); closeSheet(); }
    else if ($('#answer').classList.contains('show')) $('#answer').classList.remove('show');
    else if (app.classList.contains('open')) sidebar(false);
    return;
  }
  if (!shade.hidden && event.key === 'Tab') {
    const all = $$('button,input,select,textarea,summary', sheetEl).filter(b => !b.disabled && b.tabIndex >= 0 && b.getClientRects().length);
    if (event.shiftKey && (document.activeElement === all[0] || document.activeElement === sheetEl)) { event.preventDefault(); all.at(-1)?.focus(); }
    else if (!event.shiftKey && document.activeElement === all.at(-1)) { event.preventDefault(); all[0]?.focus(); }
    return;
  }
  if (!event.metaKey || event.shiftKey) return;
  const key = event.key.toLowerCase();
  if (event.altKey) {
    if (event.code === 'KeyK') { event.preventDefault(); closeSpot(false); act('advancedSearch'); }
    return;
  }
  if (key === 'k') { event.preventDefault(); openSpot(); }
  else if (/^[1-6]$/.test(key) && shade.hidden) { event.preventDefault(); navigate(Object.keys(TITLES)[Number(key) - 1]); }
});

window.jarvisUI = {
  state: updateDesktop, result: commandResult, appearance: setAppearance, meter: renderMeter, toast, answer,
  activityChanged: () => { if (S.view === 'activity' && activityFilter === 'stats') renderActivity(); },
  visibility: on => { Orb.cfg.visible = on; if (on) { Orb.redrawStatic(); Orb.wake(); } },
  navigate: ({section, tab}) => navigate(section, tab, false), settingsGroup: openSub,
  openSearch: openSpot, search: renderSearch, closeSearch: () => closeSpot(false)
};
syncMic(); applyLook();
native('ready').then(payload => {
  searchControls = payload.search ?? searchControls;
  setAppearance(payload.appearance); updateDesktop(payload.state);
  navigate(payload.state.nav.section, payload.state.nav.tab, false);
  payload.results.forEach(commandResult);
}).catch(error => toast(error.message || String(error)));
})();
