const root = document.querySelector('main');
let view, original = false;
let previousMarkup = '';
function draw() {
    if (!view) return;
    const {level, ...values} = view;
    const markup = glassHUD({...values, original, hasOriginal:!!view.original,
        message:original ? view.original : view.message});
    if (markup !== previousMarkup) {
        // Keep the focused controls and waveform elements stable as the clock advances.
        const next = document.createElement('template');
        next.innerHTML = markup;
        const clock = root.querySelector('[data-timer]');
        const partial = root.querySelector('.hud-partial');
        const nextClock = next.content.querySelector('[data-timer]');
        const nextPartial = next.content.querySelector('.hud-partial');
        if (clock && nextClock && !!partial === !!nextPartial && root.dataset.layout === view.layout) {
            clock.textContent = nextClock.textContent;
            if (partial) partial.textContent = nextPartial.textContent;
        } else {
            root.replaceChildren(next.content);
        }
        root.dataset.layout = view.layout;
        previousMarkup = markup;
    }
    root.querySelectorAll('.wave i').forEach((bar,index) => {
        const envelope = Math.sin(index / 55 * Math.PI);
        const height = 3 + envelope * 32 * Math.sqrt(level) * (.42 + ((index * 13 + Math.floor(performance.now() / 90)) % 19) / 32);
        bar.style.height = height + 'px';
    });
}
root.onclick = event => {
    const action = event.target.closest('[data-hud]')?.dataset.hud;
    if (!action) return;
    if (action === 'orig') { original = !original; draw(); }
    else native(action, {original});
};
window.jarvisUI = {
    appearance: applyGlassMaterial,
    recording(values) {
        if (view?.session !== values.session || values.phase !== 'result') original = false;
        view = values;
        draw();
    }
};
