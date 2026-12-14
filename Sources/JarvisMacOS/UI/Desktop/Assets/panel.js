const panel = document.getElementById('panel');
let oldHeight = 0, clock, current;
new ResizeObserver(() => {
    const height = Math.ceil(panel.getBoundingClientRect().height);
    if (height && height !== oldHeight) {
        oldHeight = height;
        native('height', {height});
    }
}).observe(panel);

function refreshAnswer(values) {
    current = values;
    clearInterval(clock);
    panel.innerHTML = tideAnswer(values);
    // The clock face keeps time only while the answer is on screen.
    if (tideAnswerKind(values.kind, values.text) === 'time') {
        const stop = Date.now() + (Number(values.duration) || 6000);
        clock = setInterval(() => {
            if (Date.now() > stop) { clearInterval(clock); return; }
            panel.querySelector('.symbol')?.replaceWith(document.createRange().createContextualFragment(tideDial('time')));
        }, 1000);
    }
}
panel.addEventListener('click', event => {
    if (event.target.closest('[data-hud="close"]')) { clearInterval(clock); native('close'); }
});
window.addEventListener('keydown', event => { if (event.key === 'Escape') { clearInterval(clock); native('close'); } });
window.jarvisUI = {answer:refreshAnswer, appearance:applyTideMaterial};
