'use strict';

function setupGuide({act, copyText, nativeButton, speechModelButton, setupAction, setupStep, switchFor, text, efforts, navigate}) {
  const $ = selector => document.querySelector(selector), esc = tideEscape, icon = tideIcon;
  const root = $('#guide'), body = $('#guideBody'), status = $('#guideStatus');
  const next = $('[data-move=next]'), back = $('[data-move=back]'), skip = $('[data-move=skip]');
  const screens = {
    welcome: ['Welcome', 'Meet Jarvis', 'Use your voice to open apps, find files and dictate text. You only need a microphone and one speech model.'],
    microphone: ['Microphone', 'Let Jarvis hear you', 'Choose Allow when macOS asks. Your microphone stays off until you start recording or turn on listening.'],
    access: ['Mac controls', 'Choose what Jarvis can do', 'Both permissions are optional. Turn on Jarvis in System Settings for each feature you want.'],
    model: ['Speech model', 'Choose a speech model', 'Download one model for commands and dictation. Both work offline. You can switch later in Voice & Speech.'],
    assistant: ['AI assistant', 'Choose an AI assistant', 'Optional. Sign in through the program you use on this Mac.'],
    practice: ['Try it', 'Try a voice command', 'Press Shift–Command–A, say one of these phrases, then press the same keys again. Or use the button below.'],
    done: ['Finish', 'Your voice shortcuts are ready', 'Use these shortcuts from any app. Press once to start and again to finish.']
  };
  // Copy only. Installation and authentication belong to the provider's Terminal flow.
  const commands = {
    codex: ['brew install --cask codex', 'codex login'],
    claude: ['brew install --cask claude-code', 'claude auth login'],
    opencode: ['brew install anomalyco/tap/opencode-v2', 'opencode auth login'],
    antigravity: ['installer=$(mktemp) && curl -fsSL https://antigravity.google/cli/install.sh -o "$installer" && less "$installer"', 'agy login']
  };
  let step, timer, snapshot, preview, lastHTML, priorFocus;
  const ready = label => `<span class="ready">${icon('check')}${esc(label)}</span>`;
  const row = (glyph, title, detail, action = '') => `<div class="line">${icon(glyph)}<div><b>${esc(title)}</b><small>${esc(detail)}</small></div>${action}</div>`;
  const permission = (topic, label, operation = 'settings') => setupAction(topic, setupStep(label, operation));
  const command = (value, label) => `<div class="guide-command"><code>${esc(value)}</code><button class="plain" data-command aria-label="Copy ${label} command">${icon('copy')}Copy</button></div>`;

  function models({setup, preferences}) {
    return setup.speechModels.map(m => {
      const selected = m.installed && preferences.shortcutEngine === m.id;
      const action = selected ? ready('Selected') : speechModelButton(m, true);
      const progress = !m.installed && (m.received || m.busy) ? `<progress data-model-progress="${esc(m.id)}" max="${m.bytes}" aria-label="${esc(m.name)} download"></progress><small></small>` : '';
      const message = m.available ? (m.busy && m.status.endsWith('%') ? '' : m.status) : 'Rebuild with scripts/setup.zsh to restore the speech tools.';
      return `<div class="line"><div><b>${esc(m.name)}</b><small>${esc(m.detail)}</small>${progress}
        ${!m.installed && message ? `<small class="${m.busy || message === 'Download paused.' ? '' : 'problem'}">${esc(message)}</small>` : ''}</div>${action}</div>`;
    }).join('') + '<p class="note">You can pause a download and resume it later. Jarvis checks each file before use.</p>';
  }

  function agents(list) {
    const agent = list.find(a => a.id === preview) ?? list.find(a => a.chosen) ?? list[0];
    if (!agent) return '';
    const state = a => !a.installed ? 'Not installed' : a.loading ? 'Installed · Checking…'
      : a.signedIn === true ? 'Installed · Signed in' : a.signedIn === false ? 'Installed · Sign in needed' : 'Installed · Sign-in unknown';
    const [install, login] = commands[agent.id];
    const option = (id, label, active) => `<option value="${esc(id)}" ${id === active ? 'selected' : ''}>${esc(label)}</option>`;
    const provider = esc(agent.id), available = agent.installed && agent.signedIn === true;
    const instructions = `<p class="note">${agent.installed ? 'In Terminal, sign in with' : 'In Terminal, install the program, then sign in with'} ${agent.id === 'codex' ? 'ChatGPT' : agent.id === 'claude' ? 'your Claude subscription' : 'your provider'}. Then choose Check again.</p>
      ${agent.installed ? '' : command(install, 'install')}
      ${!agent.installed && agent.id === 'antigravity' ? '<p class="note">Review the installer. Press Q, then run this in the same window if you trust it.</p>' + command('bash "$installer"', 'run installer') : ''}
      ${command(login, 'sign-in')}`;
    return `<div class="providers" role="group" aria-label="Inspect a provider">${list.map(a => `<button data-provider="${esc(a.id)}" aria-pressed="${a === agent}">${esc(a.name)}<small>${state(a)}</small></button>`).join('')}</div>
      <p class="note">Assistant mode sends your words and visible button names to ${esc(agent.recipient)}.</p>
      ${agent.problem && !agent.loading ? `<p class="note problem">${esc(agent.problem)}</p>` : ''}
      ${available ? `<div class="guide-choices">
        <label>Model<select data-agent="${provider}" data-pick="model">${option('', 'Program default', agent.model)}${agent.models.map(m => option(m.id, m.name, agent.model)).join('')}</select></label>
        <label>Reasoning<select data-agent="${provider}" data-pick="effort" ${agent.efforts.length ? '' : 'disabled'}>${agent.efforts.length ? agent.efforts.map(e => option(e, efforts[e] ?? e, agent.effort)).join('') : '<option>Program default</option>'}</select></label>
      </div><details><summary>Sign in again</summary>${instructions}</details>` : agent.loading ? '' : instructions}
      <div class="row-actions" style="margin-top:16px">${available ? agent.chosen ? ready('Selected') : `<button class="plain" data-agent="${provider}">Use ${esc(agent.name)}</button>` : ''}
      <span class="grow"></span><button class="plain" data-recheck ${list.some(a => a.loading) ? 'disabled' : ''}>Check again</button></div>`;
  }

  function contents(state) {
    const {setup:s} = state;
    switch (step) {
      case 'welcome': return row('wave', 'On this Mac', 'Jarvis turns speech into text and understands basic commands locally.')
        + row('lock', 'You choose what to share', 'An AI assistant is optional. When you turn it on, it receives your requests.')
        + row('restore', 'Your history', 'Usage totals and spoken requests stay in one file on this Mac. There is no database to install.', switchFor('eventLog', 'Save what Jarvis hears'))
        + '<p class="note">The switch keeps or leaves out what you say. Totals are always kept. Come back anytime from Settings → Setup.</p>';
      case 'microphone': return row('mic', 'Microphone', 'Required for dictation and voice commands.', s.microphone === 'Ready' ? ready('Allowed')
        : permission('microphone', s.microphoneAsked ? 'Open settings' : 'Allow microphone', 'request'))
        + row('wave', 'Speech recognition', 'Voice shortcuts use the model you’ll choose next. Optional live listening uses Apple Speech on this Mac.');
      case 'access': return row('app', 'Accessibility', 'Paste dictation at your cursor and control apps. Without access, copy text from the dictation card.', s.accessibility === 'Ready' ? ready('Allowed') : permission('accessibility', 'Open Accessibility'))
        + row('restore', 'Screen Recording', 'Let Jarvis take a picture of the front app when the assistant needs to see it.', s.screen ? ready('Allowed') : permission('screen', 'Open Screen Recording'));
      case 'model': return models(state);
      case 'assistant': return agents(state.agents);
      case 'practice': return '<ul class="guide-phrases">' + ['What time is it?', 'What is today’s date?', 'Battery status'].map(phrase => `<li>${icon('wave')}“${phrase}”</li>`).join('') + '</ul>'
        + (s.guide.canContinue ? nativeButton(s.recordingCommand ? 'Finish command' : 'Start command', 'record', {mode:'command'}) : '')
        + '<p class="note">These are real commands. You can also move on without recording.</p>';
      case 'done': return row('wave', 'Voice command', 'Ask for the time or open an app.', '<kbd aria-label="Shift Command A">⇧ ⌘ A</kbd>')
        + row('mic', 'Dictation', s.accessibility === 'Ready' && state.preferences.paste ? 'Speak to type at your cursor.' : 'Copy your words from the dictation card.', '<kbd aria-label="Shift Command D">⇧ ⌘ D</kbd>')
        + row('app', 'More to try', 'In assistant mode, say “show numbers”, “open that link” or “tell me when the download is done”.')
        + '<p class="note">Find this guide and optional extras in Settings → Setup.</p>';
    }
  }

  function update(state) {
    snapshot = state;
    const {setup:s} = state, guide = s.guide;
    text('#openGuide', guide?.step && guide.step !== 'welcome' ? 'Resume guide' : 'Open guide');
    if (!guide?.open) {
      if (!root.hidden) {
        root.hidden = true;
        clearInterval(timer);
        if (step === 'done' && guide.step === 'welcome') navigate('assistant');
        (priorFocus !== document.body && priorFocus?.getClientRects().length ? priorFocus : $('#cmdInput')).focus();
        step = null;
      }
      return;
    }
    const entering = step !== guide.step;
    const mic = s.microphone === 'Ready';
    const correction = !guide.canContinue && guide.step !== 'microphone' && (guide.step !== 'model' || !mic);
    next.disabled = !guide.canContinue && !correction;
    const primary = {welcome:'Get started', done:'Open Jarvis'};
    text(next, correction ? (mic ? 'Choose model' : 'Check microphone') : primary[guide.step] ?? 'Continue');
    if (root.hidden) { priorFocus = document.activeElement; root.hidden = false; }
    if (entering) {
      step = guide.step;
      root.dataset.step = step;
      const entries = Object.entries(screens), index = entries.findIndex(([key]) => key === step);
      text('#guideCount', `Step ${index + 1} of ${entries.length}`);
      $('#guideSteps').innerHTML = entries.map(([key, [name]], i) => `<li ${key === step ? 'aria-current="step"' : ''} class="${i < index ? 'passed' : ''}"><span aria-hidden="true">${i < index ? icon('check') : i + 1}</span>${name}</li>`).join('');
      text('#guideTitle', screens[step][1]); text('#guideIntro', screens[step][2]);
      back.hidden = index === 0; skip.hidden = step === 'done';
      text(status, ''); preview = null;
      clearInterval(timer);
      if (step === 'microphone' || step === 'access') timer = setInterval(() => { if (!document.hidden) act('checkSetup'); }, 1200);
      if (step === 'assistant') act('agentModels');
    }
    const html = contents(state);
    if (html !== lastHTML) {
      const focus = document.activeElement;
      const controls = 'button,select,summary';
      const position = [...body.querySelectorAll(controls)].indexOf(focus);
      const expanded = body.querySelector('details')?.open;
      lastHTML = html; body.innerHTML = html;
      if (expanded && body.querySelector('details')) body.querySelector('details').open = true;
      if (!entering && position >= 0) {
        const replacement = body.querySelectorAll(controls)[position];
        (replacement && !replacement.disabled ? replacement : next).focus({preventScroll:true});
      }
    }
    for (const control of body.querySelectorAll('[role=switch][data-pref]')) control.setAttribute('aria-checked', !!state.preferences[control.dataset.pref]);
    // Update bytes in place so that a quick download never replaces a pressed Pause button.
    for (const bar of body.querySelectorAll('[data-model-progress]')) {
      const m = s.speechModels.find(m => m.id === bar.dataset.modelProgress);
      bar.value = m.received;
      text(bar.nextElementSibling, `${Math.round(m.received / 1e6)} of ${Math.round(m.bytes / 1e6)} MB`);
    }
    const notice = s.details.notice;
    if (step === 'microphone') text(status, mic ? 'Microphone access is on.' : s.microphoneAsked ? 'Turn on Jarvis in Privacy & Security → Microphone.' : '');
    if (step === 'access') text(status, [s.accessibility === 'Ready' ? 'Accessibility is on.' : '', s.screen ? 'Screen Recording is on.' : '',
      notice?.topic === 'screen' && !s.screen || notice?.topic === 'accessibility' && s.accessibility !== 'Ready' ? notice.text : ''].filter(Boolean).join(' '));
    if (step === 'model') text(status, guide.canContinue ? 'Your selected model is ready.' : '');
    if (step === 'done' && !guide.canContinue) text('#guideTitle', 'Check your voice shortcuts');
    if (entering) { $('.guide-scroll').scrollTop = 0; $('#guideTitle').focus({preventScroll:true}); }
  }

  $('#openGuide').onclick = () => act('guide', {move:'open'});
  root.addEventListener('click', event => {
    const button = event.target.closest('button');
    if (!button) return;
    const {move, provider, command, recheck} = button.dataset;
    if (move) act('guide', {move});
    if (provider) { preview = provider; update(snapshot); }
    if (command !== undefined) copyText(button.previousElementSibling.textContent);
    if (recheck !== undefined) act('agentModels');
  });
  return {update, result: result => { if (step === 'practice') text(status, result.message); }};
}
