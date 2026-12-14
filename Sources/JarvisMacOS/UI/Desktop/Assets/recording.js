const root = document.querySelector('main');
const box = root.querySelector('.voicebox');
let view, original = false;
let previousMarkup = '';
let reportedHeight = 0;
function reportResultHeight() {
    if (view?.phase !== 'result') return;
    const height = Math.ceil(root.getBoundingClientRect().height);
    if (height && height !== reportedHeight) {
        reportedHeight = height;
        native('resultHeight', {height, session:view.session});
    }
}
new ResizeObserver(reportResultHeight).observe(root);

function draw() {
    if (!view) return;
    const {level, ...values} = view;
    const markup = tideHUD({...values, original, hasOriginal:!!view.original,
        message:original ? view.original : view.message});
    if (markup !== previousMarkup) {
        // Keep the waveform and focused controls stable as the clock advances.
        const next = document.createElement('template');
        next.innerHTML = markup;
        const clock = box.querySelector('[data-timer]');
        const partial = box.querySelector('.partial');
        const nextClock = next.content.querySelector('[data-timer]');
        const nextPartial = next.content.querySelector('.partial');
        const finish = box.querySelector('[data-hud="finish"]');
        if (clock && nextClock && !!partial === !!nextPartial && root.dataset.layout === view.layout) {
            clock.textContent = nextClock.textContent;
            if (partial) partial.textContent = nextPartial.textContent;
            if (finish) finish.disabled = !!view.starting;
        } else {
            box.replaceChildren(next.content);
        }
        root.dataset.layout = view.layout;
        previousMarkup = markup;
        reportResultHeight();
    }
    box.querySelector('.sound')?.style.setProperty('--amp', Math.sqrt(Math.max(0, Math.min(1, level || 0))).toFixed(3));
}
root.onmousedown = event => {
    if (event.target.closest('button')) event.preventDefault();
};
root.onclick = async event => {
    const action = event.target.closest('[data-hud]')?.dataset.hud;
    if (!action) return;
    if (action === 'orig') { original = !original; draw(); }
    else if (action === 'copy') {
        const status = box.querySelector('[data-status]');
        if (await native('copy', {original}) && status?.isConnected) {
            status.classList.add('ok');
            status.textContent = 'Copied to clipboard';
        }
    } else native(action, {original});
};
window.jarvisUI = {
    appearance: applyTideMaterial,
    recording(values) {
        const newSession = view?.session !== values.session;
        if (newSession || values.phase !== 'result') {
            original = false;
            reportedHeight = 0;
        }
        view = values;
        root.classList.toggle('hud-result', view.phase === 'result' && view.mode === 'dictation');
        draw();
        if (newSession) reportResultHeight();
    }
};
