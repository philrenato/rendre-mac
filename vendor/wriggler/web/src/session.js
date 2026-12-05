// Session helpers shared by the app and the gates: building a clip from the current setup, capturing and
// restoring the setup (kinds, flex lines, holds, feels, floor) a clip was made under, and the JSON-safe state that
// travels with a rig. A session object holds { mesh, read, proxy, feels, feelUser, held, floorOn, flexAll }.
import * as core from './core.js';

const STATE_VERSION = 1;
const { createSim, runVerb, voxelize, readForm, buildProxy, defaultFeel } = core;

/** Multiplies every position of a mesh (and its bbox) in place. */
export function scaleMesh(mesh, s) {
  if (s === 1) return mesh;
  for (let i = 0; i < mesh.positions.length; i++) mesh.positions[i] *= s;
  for (const k of ['min', 'max']) mesh.bbox[k] = mesh.bbox[k].map(v => v * s);
  return mesh;
}

/** The parts a mesh carries: [{ node, partId, name }], in the order the sender listed them (else node order). */
export function meshParts(mesh, metaParts) {
  const used = new Set();
  for (let v = 0; v < mesh.partOf.length; v++) used.add(mesh.partOf[v]);
  const nodes = [...used].sort((a, b) => a - b);
  const found = nodes.map(n => ({ node: n, partId: mesh.partNames[n], name: mesh.partNames[n] }));
  if (!metaParts || !metaParts.length) return found;
  const meta = new Map(metaParts.map(p => [p.partId, p]));
  for (const f of found) { const m = meta.get(f.partId); if (m && m.name) f.name = m.name; }
  const order = new Map(metaParts.map((p, i) => [p.partId, i]));
  return found.sort((a, b) => (order.has(a.partId) ? order.get(a.partId) : 1e9) - (order.has(b.partId) ? order.get(b.partId) : 1e9) || a.node - b.node);
}

/** Reads a mesh and builds everything a session holds (grid, read, proxy, default feels, no holds). */
export function createSession(mesh, name) {
  const grid = voxelize(mesh), read = readForm(mesh, grid), proxy = buildProxy(mesh, grid, read, { target: 800 });
  const sess = { name, mesh, grid, read, proxy, feels: [], feelUser: [], held: new Uint8Array(proxy.nodes.length / 3), floorOn: true, flexAll: read.flexLines.slice() };
  for (const r of read.regions) sess.feels[r.id] = defaultFeel(r.kind, r);
  return sess;
}

export function simOptions(sess, forLive) {
  const o = { feels: sess.feels };
  if (sess.floorOn) o.floorY = sess.mesh.bbox.min[1];
  if (forLive) o.gravity = sess.floorOn ? [0, -9.8, 0] : [0, 0, 0];
  return o;
}

export function heldIndices(held) {
  const a = [];
  if (held) for (let i = 0; i < held.length; i++) if (held[i]) a.push(i);
  return Uint32Array.from(a);
}

/** Runs one verb under the session's current setup; the clip carries the verb, params and setup it was made under. */
export function makeClip(sess, verb, params) {
  const p = { amount: params.amount, speed: params.speed, ease: params.ease, loop: params.loop, where: params.where ? params.where.slice() : null };
  const sim = createSim(sess.proxy, simOptions(sess, false));
  const holds = heldIndices(sess.held);
  if (holds.length) sim.setPins(holds, null);
  const clip = runVerb(sim, sess.proxy, sess.read, verb, { amount: p.amount, speed: p.speed, ease: p.ease, loop: p.loop, where: p.where ? { point: p.where } : undefined, holds: holds.length ? holds : undefined, fps: 30, duration: 2 });
  clip.meta = { verb, params: p, setup: captureSetup(sess) };
  const eased = keepHealthy(sess.proxy, clip.frames);
  if (eased) clip.meta.eased = eased;
  return clip;
}

/**
 * Posed health of one frame against the rest pose: every coordinate finite; the posed bounds neither collapsed (diagonal
 * under 35 % of rest) nor flung off (over 6x, or the centre moved more than 4 sizes); no overall volume loss past 70 %.
 * Returns '' when healthy, else the reason.
 */
export function frameHealth(proxy, f, rest = proxy.nodes) {
  const N = f.length / 3;
  const mn = [Infinity, Infinity, Infinity], mx = [-Infinity, -Infinity, -Infinity], r0 = [Infinity, Infinity, Infinity], r1 = [-Infinity, -Infinity, -Infinity];
  for (let i = 0; i < N; i++) for (let a = 0; a < 3; a++) {
    const v = f[3 * i + a];
    if (!Number.isFinite(v)) return 'not finite';
    if (v < mn[a]) mn[a] = v; if (v > mx[a]) mx[a] = v;
    const r = rest[3 * i + a]; if (r < r0[a]) r0[a] = r; if (r > r1[a]) r1[a] = r;
  }
  const diag = Math.hypot(mx[0] - mn[0], mx[1] - mn[1], mx[2] - mn[2]), diag0 = Math.hypot(r1[0] - r0[0], r1[1] - r0[1], r1[2] - r0[2]);
  if (diag < 0.35 * diag0) return 'collapsed';
  if (diag > 6 * diag0) return 'flung';
  const shift = Math.hypot((mn[0] + mx[0] - r0[0] - r1[0]) / 2, (mn[1] + mx[1] - r0[1] - r1[1]) / 2, (mn[2] + mx[2] - r0[2] - r1[2]) / 2);
  if (shift > 4 * proxy.size) return 'flung';
  const T = proxy.tets, M = T.length / 4;
  let v0 = 0, v1 = 0;
  for (let t = 0; t < M; t++) {
    const a = 3 * T[4 * t], b = 3 * T[4 * t + 1], c = 3 * T[4 * t + 2], d = 3 * T[4 * t + 3];
    for (const [X, w] of [[rest, 0], [f, 1]]) {
      const ux = X[b] - X[a], uy = X[b + 1] - X[a + 1], uz = X[b + 2] - X[a + 2], vx = X[c] - X[a], vy = X[c + 1] - X[a + 1], vz = X[c + 2] - X[a + 2], wx = X[d] - X[a], wy = X[d + 1] - X[a + 1], wz = X[d + 2] - X[a + 2];
      const vol = Math.abs(ux * (vy * wz - vz * wy) - uy * (vx * wz - vz * wx) + uz * (vx * wy - vy * wx)) / 6;
      if (w) v1 += vol; else v0 += vol;
    }
  }
  if (v1 < 0.3 * v0) return 'collapsed';
  return '';
}

// A frame that fails frameHealth is eased back toward the rest pose by the largest share that passes, so a clip never
// sinks a part to a speck or throws it out of frame whatever the verb, Feel or Amount. Returns how many frames were eased.
function keepHealthy(proxy, frames) {
  const X = proxy.nodes;
  let eased = 0;
  const at = (f, s) => { const o = new Float32Array(f.length); for (let i = 0; i < f.length; i++) o[i] = X[i] + (f[i] - X[i]) * s; return o; };
  for (let k = 0; k < frames.length; k++) {
    if (!frameHealth(proxy, frames[k])) continue;
    let lo = 0, hi = 1;
    const src = frames[k].map((v, i) => (Number.isFinite(v) ? v : X[i]));
    const base = Float32Array.from(src);
    for (let it = 0; it < 7; it++) { const m = (lo + hi) / 2; if (frameHealth(proxy, at(base, m))) hi = m; else lo = m; }
    frames[k] = at(base, lo);
    eased++;
  }
  return eased;
}

const encodeRuns = (held) => { const r = []; for (let i = 0; i < held.length;) { if (!held[i]) { i++; continue; } let j = i; while (j < held.length && held[j]) j++; r.push(i, j - i); i = j; } return r; };
const decodeRuns = (runs, n) => { const h = new Uint8Array(n); for (let k = 0; k + 1 < runs.length; k += 2) for (let i = runs[k]; i < runs[k] + runs[k + 1] && i < n; i++) h[i] = 1; return h; };

/** Everything that shapes a clip besides its verb parameters, JSON-safe. */
export function captureSetup(sess) {
  const flexAll = sess.flexAll || sess.read.flexLines;
  return {
    kinds: sess.read.regions.map(r => r.kind),
    flex: sess.read.flexLines.map(l => ({ i: Math.max(0, flexAll.findIndex(f => f.id === l.id)), point: Array.from(l.point), guessed: !!l.guessed })),
    held: encodeRuns(sess.held),
    feels: sess.read.regions.map(r => ({ id: r.id, user: !!sess.feelUser[r.id], f: JSON.parse(JSON.stringify(sess.feels[r.id] || null)) })),
    floor: !!sess.floorOn,
  };
}

export function applySetup(sess, s) {
  const R = sess.read;
  R.regions.forEach((r, i) => { if (s.kinds[i] && s.kinds[i] !== r.kind) { r.kind = s.kinds[i]; r.confidence = Math.max(r.confidence, 0.9); r.note = undefined; } });
  const all = sess.flexAll || R.flexLines;
  R.flexLines = s.flex.filter(e => all[e.i]).map(e => ({ ...all[e.i], point: e.point.slice(), guessed: e.guessed }));
  sess.held = decodeRuns(s.held, sess.proxy.nodes.length / 3);
  sess.feelUser = [];
  for (const e of s.feels) if (e.f) { sess.feels[e.id] = e.f; sess.feelUser[e.id] = e.user; }
  sess.floorOn = s.floor;
}

/** The session as JSON: a deduplicated list of setups, the current one, and one entry per clip. */
export function serializeSession(sess, clips, ui, version) {
  const setups = [], keys = new Map();
  const put = (s) => { const k = JSON.stringify(s); if (!keys.has(k)) { keys.set(k, setups.length); setups.push(s); } return keys.get(k); };
  const current = put(captureSetup(sess));
  const list = clips.map(c => c.meta && !c.meta.drag
    ? { name: c.name, verb: c.meta.verb, params: c.meta.params, setup: put(c.meta.setup) }
    : { name: c.name, drag: true });
  return {
    v: STATE_VERSION, app: version, name: sess.name || '', vertices: sess.mesh.positions.length / 3, nodes: sess.proxy.nodes.length / 3,
    ui: { verb: ui.verb, params: { ...ui.params }, where: ui.where ? Array.from(ui.where) : null },
    setups, current, clips: list,
  };
}

/** Applies a state to a freshly read session and rebuilds its clips. Returns { clips, notes } or null when the state does not fit. */
export function restoreSession(sess, state, dragClips) {
  const notes = [];
  if (!state || state.v !== STATE_VERSION) return { clips: null, notes: ['Rendre sent a session this Wriggler does not know; starting fresh.'] };
  if (state.vertices !== sess.mesh.positions.length / 3 || state.nodes !== sess.proxy.nodes.length / 3) return { clips: null, notes: ['The form changed since the last session; starting fresh.'] };
  const clips = [];
  for (const e of state.clips) {
    if (e.drag) {
      const d = dragClips && dragClips.find(c => c.name === e.name);
      if (d) { d.meta = { drag: true }; clips.push(d); } else notes.push(`Could not bring back the recorded clip ${e.name}.`);
      continue;
    }
    if (!state.setups[e.setup]) { notes.push(`Skipped clip ${e.name}.`); continue; }
    applySetup(sess, state.setups[e.setup]);
    clips.push(makeClip(sess, e.verb, e.params));
  }
  applySetup(sess, state.setups[state.current]);
  return { clips, notes, ui: state.ui };
}
