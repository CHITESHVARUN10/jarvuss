'use strict';
// Tide line icons, shared by the window and the floating panels.
const TIDE_PATHS = {
  side: '<rect x="2" y="4" width="20" height="16" rx="3"/><path d="M9 4v16M5.5 8h.1m-.1 4h.1"/>',
  search: '<circle cx="10.5" cy="10.5" r="7.3"/><path d="m16 16 5 5"/>',
  wave: 'M2 10v4m4-8v12m4-15v18m4-14v10m4-12v14m4-9v4',
  mic: 'M8.5 6a3.5 3.5 0 0 1 7 0v6a3.5 3.5 0 0 1-7 0zM5 11v1a7 7 0 0 0 14 0v-1M12 19v3',
  bolt: 'M13.5 2 4 14h7l-.5 8L20 9.5h-7z',
  chart: 'M3 21h18M5 17v-5m7 5V3m7 14V7',
  appearance: '<circle cx="12" cy="12" r="9"/><path fill="currentColor" stroke="none" d="M12 3v18a9 9 0 0 0 0-18"/>',
  settings: '<circle cx="12" cy="12" r="3.3"/><path d="m9.3 4.3.8-2.2h3.8l.8 2.2 1.1.5 2.2-.9 2.4 2.5-.9 2.1.5 1.1 2.1.8v3.4l-2.1.8-.5 1.1.9 2.1-2.4 2.4-2.2-.9-1.1.5-.8 2.2h-3.8l-.8-2.2-1.1-.5-2.2.9-2.4-2.4.9-2.1-.5-1.1-2.1-.8v-3.4L4 9.6l.5-1.1-.9-2.1L6 3.9l2.2.9z"/>',
  chevrons: 'm8 9 4-4 4 4M8 15l4 4 4-4',
  new: 'M13 4H6a3 3 0 0 0-3 3v11a3 3 0 0 0 3 3h11a3 3 0 0 0 3-3v-7M9 15l.6-3.5L19 2.1a1.5 1.5 0 0 1 2.3 0l.6.6a1.5 1.5 0 0 1 0 2.3l-9.4 9.4z',
  sliders: '<path d="M3 6h9m5 0h4m-18 6h3m5 0h10M3 18h11m5 0h2"/><circle cx="14.5" cy="6" r="2"/><circle cx="8.5" cy="12" r="2"/><circle cx="16.5" cy="18" r="2"/>',
  folder: 'M2 7V6a2 2 0 0 1 2-2h5l2.5 2.6H20a2 2 0 0 1 2 2V18a2 2 0 0 1-2 2H4a2 2 0 0 1-2-2zM2 10h20',
  music: '<path d="M9 18V6l11-2v12M9 10l11-2"/><ellipse cx="6.5" cy="18" rx="2.5" ry="2"/><ellipse cx="17.5" cy="16" rx="2.5" ry="2"/>',
  doc: 'M5 4a2 2 0 0 1 2-2h7l5 5v13a2 2 0 0 1-2 2H7a2 2 0 0 1-2-2zM14 2v6h5M9 12h6m-6 4h4',
  next: 'M9 5l7 7-7 7', back: 'M15 5l-7 7 7 7', up: 'M12 20V4m-7 7 7-7 7 7', close: 'm6 6 12 12M18 6 6 18',
  check: 'm4 12 5 5L20 6', plus: 'M12 4v16M4 12h16', minus: 'M6 12h12',
  copy: '<rect x="8" y="8" width="13" height="13" rx="3"/><path d="M15 8V6a3 3 0 0 0-3-3H6a3 3 0 0 0-3 3v6a3 3 0 0 0 3 3h2"/>',
  lock: '<rect x="4" y="10" width="16" height="11" rx="3"/><path d="M7 10V7a5 5 0 0 1 10 0v3"/>',
  play: 'M7 4.5v15l12.5-7.5z', edit: 'M4 20h4L19.5 8.5a2.1 2.1 0 0 0-3-3L5 17v3zM14.5 7.5l3 3',
  trash: 'M4 7h16M9.5 7V4h5v3M6.5 7l1 13h9l1-13M10 11v5m4-5v5',
  globe: '<circle cx="12" cy="12" r="9"/><path d="M3 12h18M12 3c3 3.5 3 14.5 0 18M12 3c-3 3.5-3 14.5 0 18"/>',
  app: '<rect x="4" y="4" width="16" height="16" rx="4.5"/><path d="M9 12h6M12 9v6"/>',
  speaker: 'M4 9.5h3.5L12 5v14l-4.5-4.5H4zM16 9a4 4 0 0 1 0 6m2.5-8.5a7.5 7.5 0 0 1 0 11',
  sun: '<circle cx="12" cy="12" r="4"/><path d="M12 2.5v2m0 15v2M2.5 12h2m15 0h2M5.3 5.3l1.4 1.4m10.6 10.6 1.4 1.4M5.3 18.7l1.4-1.4M17.3 6.7l1.4-1.4"/>',
  shield: 'M12 3 4.5 6v6c0 4.5 3.2 7.8 7.5 9 4.3-1.2 7.5-4.5 7.5-9V6z',
  server: '<rect x="4" y="4" width="16" height="7" rx="2"/><rect x="4" y="13" width="16" height="7" rx="2"/><path d="M8 7.5h.01M8 16.5h.01"/>',
  cpu: '<rect x="6" y="6" width="12" height="12" rx="2.5"/><path d="M9 2.5V6m6-3.5V6M9 18v3.5m6-3.5v3.5M2.5 9H6m-3.5 6H6m12-6h3.5M18 15h3.5"/>',
  db: '<ellipse cx="12" cy="5.5" rx="7.5" ry="2.5"/><path d="M4.5 5.5v13c0 1.4 3.4 2.5 7.5 2.5s7.5-1.1 7.5-2.5v-13M4.5 12c0 1.4 3.4 2.5 7.5 2.5s7.5-1.1 7.5-2.5"/>',
  key: '<circle cx="8" cy="14" r="4.5"/><path d="m11.5 11 8.5-8.5M17 5.5l2.5 2.5M14.5 8l2 2"/>',
  undo: 'M9 14 4 9l5-5M4 9h10.5a5.5 5.5 0 0 1 0 11H11',
  info: '<circle cx="12" cy="12" r="9"/><path d="M12 11v6m0-9.5h.01"/>',
  restore: '<rect x="3" y="4.5" width="18" height="12" rx="2.5"/><path d="M8 20.5h8M12 16.5v4m-2.5-10 2 2 3.5-4"/>'
};
function tideIcon(name, extra = '') {
  const path = TIDE_PATHS[name] ?? TIDE_PATHS.info;
  return `<svg class="i ${extra}" aria-hidden="true" viewBox="0 0 24 24">${path.startsWith('<') ? path : '<path d="' + path + '"/>'}</svg>`;
}
function tideEscape(value) {
  return String(value ?? '').replace(/[&<>"']/g, c => ({'&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;'})[c]);
}
function tideIcons(root = document) {
  root.querySelectorAll('[data-i]').forEach(node => {
    if (node.querySelector(':scope > svg.i')) return;
    node.insertAdjacentHTML('afterbegin', tideIcon(node.dataset.i));
    if (node.getAttribute('aria-label') && !node.title) node.title = node.getAttribute('aria-label');
  });
}
// Appearance arrives from Swift as {hex, rgb, glass, contrast, scale, orb, motion}.
function applyTideMaterial({hex, rgb, glass, contrast, scale}) {
  const style = document.documentElement.style;
  if (hex) style.setProperty('--tint', hex);
  if (rgb) style.setProperty('--tint-rgb', rgb);
  if (glass !== undefined) style.setProperty('--glass', glass);
  if (contrast !== undefined) style.setProperty('--contrast', contrast);
  if (scale !== undefined) style.setProperty('--scale', scale);
}
