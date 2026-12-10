const panel = document.getElementById('panel');
let oldHeight = 0;
new ResizeObserver(() => {
    const height = Math.ceil(panel.getBoundingClientRect().height);
    if (height && height !== oldHeight) {
        oldHeight = height;
        native('height', {height});
    }
}).observe(panel);

function refreshAnswer({title, text, meta}) {
    document.getElementById('answerLabel').textContent = title;
    panel.querySelector('.quick-answer-val').textContent = text;
    document.getElementById('answerMeta').textContent = meta ?? '';
}
panel.querySelector('[data-hud="close"]').onclick = () => native('close');
window.addEventListener('keydown', event => { if (event.key === 'Escape') native('close'); });
window.jarvisUI = {answer:refreshAnswer, appearance:applyGlassMaterial};
