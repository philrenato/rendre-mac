// The Rendre side-by-side link (see LINK.md): messages over BroadcastChannel('rendre-wriggler-link') and the opener's
// postMessage, same origin only. Every message carries { v:1, link, msgId, from, type } with its fields beside them.
// Messages for another link, from another sender, of another version or already seen are dropped.

const CHANNEL = 'rendre-wriggler-link';
const HELLO_EVERY = 500, HELLO_MAX = 20000, ACK_WAIT = 6000;

export function linkIdFromHash(hash) {
  const m = /(?:^#|&)link=([A-Za-z0-9_-]{8,80})(?:&|$)/.exec(hash || '');
  return m ? m[1] : null;
}

let msgCount = 0;
const newId = () => (globalThis.crypto && crypto.randomUUID ? crypto.randomUUID() : 'm' + Date.now().toString(36) + '-' + (++msgCount).toString(36));
const toBuffer = (b) => (b instanceof ArrayBuffer ? b : b && b.buffer instanceof ArrayBuffer && ArrayBuffer.isView(b) ? b.buffer.slice(b.byteOffset, b.byteOffset + b.byteLength) : null);

/** handlers: { part(msg), ack(msg), bye(), timeout(), noack(why), wait(note) }. `limits` rides on every hello (see LINK.md).
 *  Returns { start, rig, close }. */
export function createLink(link, handlers, limits = null) {
  const seen = new Set();
  let channel = null, timer = null, started = 0, gotPart = false, closed = false, sentRig = false, replyWin = null, ackTimer = null;
  try { if (typeof BroadcastChannel !== 'undefined') channel = new BroadcastChannel(CHANNEL); } catch (_) { channel = null; }

  function accept(m, origin, source) {
    if (!m || typeof m !== 'object' || m.v !== 1 || m.link !== link || m.from !== 'rendre' || typeof m.msgId !== 'string' || typeof m.type !== 'string') return;
    if (origin !== undefined && origin !== location.origin) return;
    if (seen.has(m.msgId)) return;
    seen.add(m.msgId);
    if (source && source !== window) replyWin = source; // Rendre's own window: replies go back the way its messages came
    if (m.type === 'part') {
      if (gotPart) return;
      const glb = toBuffer(m.glb);
      if (!glb || !Array.isArray(m.parts) || !m.parts.length || !(m.metresPerUnit > 0)) return;
      gotPart = true; clearInterval(timer);
      handlers.part({ parts: m.parts.map(p => ({ partId: String(p.partId), name: p.name ? String(p.name) : String(p.partId) })), glb, metresPerUnit: +m.metresPerUnit, rig: toBuffer(m.rig), state: m.state && typeof m.state === 'object' ? m.state : null });
    } else if (m.type === 'ack') {
      clearTimeout(ackTimer);
      handlers.ack({ ok: !!m.ok, note: typeof m.note === 'string' ? m.note : '' });
      if (m.ok && sentRig) returnToRendre();
      else if (!m.ok && sentRig && handlers.noack) { sentRig = false; handlers.noack('refused'); }
    } else if (m.type === 'bye') {
      clearTimeout(ackTimer); handlers.bye();
      if (sentRig && handlers.noack) { sentRig = false; handlers.noack('closed'); }
    } else if (m.type === 'wait') { started = performance.now(); if (handlers.wait) handlers.wait(typeof m.note === 'string' ? m.note : ''); }
  }
  const onChannel = (e) => accept(e.data, undefined, null); // a BroadcastChannel only reaches this origin
  const onWindow = (e) => accept(e.data, e.origin, e.source);
  if (channel) channel.addEventListener('message', onChannel);
  window.addEventListener('message', onWindow);

  // Replies go to the window Rendre's messages arrived from (event.source, which holds even when window.opener was cut), then
  // window.opener, then the BroadcastChannel (which only reaches a page in the same storage). Returns how many routes took it.
  function send(type, body) {
    if (closed) return 0;
    const msg = { v: 1, link, msgId: newId(), from: 'wriggler', type, ...(body || {}) };
    let routes = 0;
    const wins = [replyWin, window.opener].filter((w, i, a) => w && w !== window && a.indexOf(w) === i);
    for (const w of wins) { try { if (!w.closed) { w.postMessage(msg, location.origin); routes++; } } catch (_) { /* that window is gone */ } }
    if (channel) { try { channel.postMessage(msg); routes++; } catch (_) { /* channel closed */ } }
    return routes;
  }
  // After Rendre accepted a rig: bring Rendre's window forward and, when Rendre opened this one, close it (a window a script opened
  // may close itself), so the person lands back on the parts. The rig and its state live in Rendre; Edit in Wriggler reopens them.
  function returnToRendre() {
    sentRig = false;
    const o = replyWin || window.opener; if (!o || o === window || o.closed) return;
    try { o.focus(); } catch (_) { /* a browser may refuse to move focus */ }
    setTimeout(() => { try { window.close(); } catch (_) { /* not ours to close */ } }, 1200);
  }
  function start() {
    started = performance.now(); send('hello', limits ? { limits } : null);
    timer = setInterval(() => {
      if (gotPart) return clearInterval(timer);
      if (performance.now() - started > HELLO_MAX) { clearInterval(timer); handlers.timeout(); return; }
      send('hello', limits ? { limits } : null);
    }, HELLO_EVERY);
  }
  const bye = () => { if (!closed) { send('bye'); } };
  window.addEventListener('pagehide', bye);
  return {
    start,
    rig: (glb, partIds, clipNames, state) => {
      sentRig = true; clearTimeout(ackTimer);
      const routes = send('rig', { glb, partIds, clipNames, state });
      // Rendre never answers when its page is gone (reloaded, discarded, closed) or no route reached it: say so and let the file carry it
      ackTimer = setTimeout(() => { if (sentRig && !closed && handlers.noack) { sentRig = false; handlers.noack('silent'); } }, routes ? ACK_WAIT : 0);
    },
    close() { closed = true; clearInterval(timer); clearTimeout(ackTimer); window.removeEventListener('message', onWindow); window.removeEventListener('pagehide', bye); if (channel) channel.close(); },
  };
}
