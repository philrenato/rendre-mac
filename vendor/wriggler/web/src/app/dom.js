// A small element builder: h('button', { class: 'btn', onclick }, 'Label', ...kids).
export function h(tag, props, ...kids) {
  const e = document.createElement(tag);
  for (const [k, v] of Object.entries(props || {})) {
    if (typeof v === 'boolean' && k.startsWith('aria-')) { e.setAttribute(k, String(v)); continue; }
    if (v === undefined || v === null || v === false) continue;
    if (k === 'class') e.className = v;
    else if (k.startsWith('on')) e.addEventListener(k.slice(2), v);
    else e.setAttribute(k, v === true ? '' : v);
  }
  for (const c of kids.flat()) if (c !== null && c !== undefined && c !== false) e.append(c.nodeType ? c : document.createTextNode(String(c)));
  return e;
}

/** The wordmark: W and gler in two palette colours, "rig" on the accent. `cls` adds 'big' or 'small'. */
export function wordmark(cls) {
  const e = h('span', { class: 'brand' + (cls ? ' ' + cls : ''), role: 'img', 'aria-label': 'Wriggler' }, h('span', { class: 'w', 'aria-hidden': 'true' }, 'W'), h('span', { class: 'rig', 'aria-hidden': 'true' }, 'rig'), h('span', { class: 'gler', 'aria-hidden': 'true' }, 'gler'));
  return e;
}
