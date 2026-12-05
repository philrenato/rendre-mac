// Interface glyphs, drawn on a 24-unit grid as round-capped strokes (or a filled shape where noted).
const PATHS = {
  undo: 'M9 14 4 9l5-5M4 9h10.5a5.5 5.5 0 0 1 0 11H11',
  redo: 'M15 14l5-5-5-5M20 9H9.5a5.5 5.5 0 0 0 0 11H13',
  orbit: 'M19.5 12a7.5 7.5 0 1 1-2.2-5.3M19.5 4.5v4h-4',
  pan: 'M12 3v18M3 12h18M12 3 9.5 5.5M12 3l2.5 2.5M12 21l-2.5-2.5M12 21l2.5-2.5M3 12l2.5-2.5M3 12l2.5 2.5M21 12l-2.5-2.5M21 12l-2.5 2.5',
  zoom: 'M10.5 4.5a6 6 0 1 0 0 12 6 6 0 0 0 0-12zM15 15l5 5M10.5 8v5M8 10.5h5',
  frame: 'M4 9V4h5M15 4h5v5M20 15v5h-5M9 20H4v-5M9.5 9.5h5v5h-5z',
  play: 'M7 4.5l12 7.5-12 7.5z',
  stop: 'M6 6h12v12H6z',
  rec: 'M12 5.5a6.5 6.5 0 1 0 0 13 6.5 6.5 0 0 0 0-13z',
  download: 'M12 4v11M7.5 10.5 12 15l4.5-4.5M5 19.5h14',
  back: 'M9.5 6 4 11.5 9.5 17M4 11.5h10.5a5.5 5.5 0 0 1 5.5 5.5v1.5',
  hide: 'M9 6l6 6-6 6',
  next: 'M5 12h14M13.5 6.5 19 12l-5.5 5.5',
  upload: 'M12 15.5V4M7 9l5-5 5 5M4 15.5V19a1 1 0 0 0 1 1h14a1 1 0 0 0 1-1v-3.5',
  tour: 'M12 3a9 9 0 1 0 0 18 9 9 0 0 0 0-18zM10 8.5l5.5 3.5-5.5 3.5z',
  close: 'M6.5 6.5l11 11M17.5 6.5l-11 11',
};
const FILLED = new Set(['play', 'stop', 'rec']);

/** An inline SVG glyph; `cls` adds classes (for example 'big'). */
export function icon(name, cls) {
  const NS = 'http://www.w3.org/2000/svg';
  const s = document.createElementNS(NS, 'svg');
  s.setAttribute('viewBox', '0 0 24 24'); s.setAttribute('aria-hidden', 'true');
  s.setAttribute('class', cls || ('i' + (FILLED.has(name) ? ' fill' : '')));
  const p = document.createElementNS(NS, 'path'); p.setAttribute('d', PATHS[name]); s.append(p);
  return s;
}
