// Wriggler app shell: seven steps over one model. The left card lists the steps, the view sits in the middle, the
// right card holds the step's controls with its main action at the foot. State lives in S; cards are rebuilt from it.
import { loadGLB, readRigClips } from '../mesh.js';
import { createSession, scaleMesh, meshParts, makeClip, serializeSession, restoreSession, simOptions, heldIndices } from '../session.js';
import { createLink, linkIdFromHash } from './link.js';
import { exportGLB } from '../export.js';
import { deform, FEELS, defaultFeel, createSim, VERBS, verbAvailable, MAX_AMOUNT } from '../core.js';
import { Viewer } from './viewer.js';
import { h, wordmark } from './dom.js';
import { icon } from './icons.js';
import { loadOBJ } from './obj.js';
import { STEPS, STEP_TIPS, KINDS, STOPS, NEEDS, KEY } from './words.js';
import { mountHelp } from './help.js';
import { createTour } from './tour.js';
import { stressBall, spatula } from './sample.js';
import { VERSION } from '../version.js';
import { limitsFor, verdict, lighterTarget, sizeMessage, fmtTris, decimateMesh } from '../limits.js';
import { createStageUI, freshStage } from './stage_ui.js';

const ADV = [['compliance', 'Give', 'any', 'How much it sags under its own weight; higher is softer'], ['volume', 'Volume kept', 0.01, '0 lets it squash flat, 1 keeps its volume nearly fixed'], ['damping', 'Damping', 0.01, 'How quickly motion dies away'], ['bendLimitDeg', 'Bend limit', 1, 'Largest curl in degrees the material allows'], ['memory', 'Memory', 0.01, '0 springs back, 1 stays where it was pushed'], ['stretch', 'Stretch', 0.01, '0 keeps lengths fixed, 1 stretches freely']];
const REGION_RGB = [[1, 0.243, 0.541], [0, 0.722, 0.784], [1, 0.82, 0.25], [0.482, 0.247, 0.894], [1, 0.478, 0.102], [0.557, 0.89, 0.631], [0.663, 0.545, 1], [1, 0.97, 0.9]];
const HINTS = {
  1: 'Drop a GLB, glTF or OBJ on the view, or start from a sample.',
  2: 'Drag a yellow dot to move a flex line along the form, if there is one. Pick a label to change what a region is.',
  3: 'Click or paint on the form to hold nodes still. Hold the Shift key to erase.',
  4: 'Pick how each region feels. Advanced shows the numbers.',
  5: 'Drag a part or a thing on the ground to place it. Pick its surface.',
  6: 'Drag any point on the form to poke it. Click once to set where a verb acts.',
  7: 'Send the rigged GLB back to Rendre, or download it and drop it into Rendre.',
};
const TITLES = ['Load a model', 'What Wriggler sees', 'What stays put', 'How it feels', 'The stage', 'Make it move', 'Send it on'];

const LIM = limitsFor();
const $ = (id) => document.getElementById(id);
let viewer;
const worksOn = (e) => window.WorksOn && WorksOn.boot({ mark: $('ver'), mount: $('stage') })
  .then((r) => { if (e && r.state !== 'no') WorksOn.fail('viewer', e, { feature: 'webgl', mount: $('stage') }); });
try { viewer = new Viewer($('view')); }
catch (e) { worksOn(e); throw e; }
worksOn();
$('view').addEventListener('webglcontextlost', () => { if (window.WorksOn) WorksOn.fail('lost', 'graphics context lost', { feature: 'webgl', mount: $('stage') }); });

const S = {
  step: 1, name: '', mesh: null, grid: null, read: null, proxy: null, feels: [], feelUser: [], held: null, floorOn: true,
  clips: [], params: { amount: 0.6, speed: 1, ease: 'snappy', loop: 'once' }, verb: 'squeeze', where: null,
  vertexRegion: null, hold: { tool: 'paint', radius: 0.1 }, advanced: false, exported: null, note: '',
  stage: freshStage(), stageKeep: null, visited: new Set(), dragMode: 'orbit',
  recArmed: false, rec: null, playing: null, live: null, busy: false, dragN: 0, flexAll: [], link: null,
};
let meshOut = null; // reusable deformed vertex buffer

// ---------- small helpers
const tick = (ms = 16) => new Promise(r => setTimeout(r, ms));
const hint = (t) => { $('hint').textContent = t; };
const plural = (n, w) => `${n} ${w}${n === 1 ? '' : 's'}`;
async function busy(text, fn) {
  S.busy = true; $('busyText').textContent = text; $('busy').hidden = false; await tick(30);
  try { return await fn(); } finally { $('busy').hidden = true; S.busy = false; }
}
const iconBtn = (cls, name, label, props = {}) => h('button', { class: cls, ...props }, icon(name), label || null);

// ---------- undo: snapshots of the setup a person edits (kinds, flex lines, holds, feels, floor, clips, point, stage)
const hist = { past: [], future: [] };
function capture() {
  const st = S.stage;
  return {
    kinds: S.read ? S.read.regions.map(r => [r, r.kind, r.confidence, r.note]) : [],
    flex: S.read ? S.read.flexLines.map(l => [l, l.point.slice(), l.guessed]) : [],
    feels: S.feels.map(f => f && { ...f }), feelUser: S.feelUser.slice(), held: S.held ? S.held.slice() : null,
    floorOn: S.floorOn, clips: S.clips.slice(), where: S.where && S.where.slice(),
    ground: { ...st.ground },
    parts: st.parts.map(p => [p, p.x, p.z, p.lift, p.rotY, p.angleDeg, p.surface, p.size && p.size.slice()]),
    things: st.things.map(e => [e, e.x, e.z, e.lift]),
  };
}
const stageKey = (s) => JSON.stringify([s.ground, s.parts.map(p => p.slice(1)), s.things.map(t => t.slice(1))]);
function applySnap(s) {
  const st = S.stage, stageWas = stageKey(capture());
  for (const [r, k, c, n] of s.kinds) { r.kind = k; r.confidence = c; r.note = n; }
  if (S.read) S.read.flexLines = s.flex.map(([l, p, g]) => { l.point = p.slice(); l.guessed = g; return l; });
  S.feels = s.feels.map(f => f && { ...f }); S.feelUser = s.feelUser.slice();
  if (s.held && S.held && s.held.length === S.held.length) S.held.set(s.held);
  S.floorOn = s.floorOn; S.clips = s.clips.slice(); S.where = s.where && s.where.slice();
  st.ground = { ...s.ground };
  st.parts = s.parts.map(([p, x, z, lift, rotY, angleDeg, surface, size]) => Object.assign(p, { x, z, lift, rotY, angleDeg, surface, size: size && size.slice() }));
  st.things = s.things.map(([e, x, z, lift]) => Object.assign(e, { x, z, lift }));
  if (st.sel && !(st.sel.kind === 'part' ? st.parts : st.things)[st.sel.i]) st.sel = null;
  if (stageKey(s) !== stageWas) st.run = null;
  S.live = null; S.exported = null;
  if (S.read) { viewer.setFlexLines(S.read.flexLines); viewer.setFlexVisible(S.step === 2); buildTags(); }
  viewer.setFloor(S.floorOn); viewer.setMarker(S.step === 6 ? S.where : null);
  refreshHold(); recolor(); renderStrip(); stageUI.refresh(); renderPanel();
}
function commit() { hist.past.push(capture()); if (hist.past.length > 100) hist.past.shift(); hist.future = []; updateUndo(); }
function clearHistory() { hist.past = []; hist.future = []; updateUndo(); }
function undo() { if (!hist.past.length || S.busy || tour.running()) return; stopAll(); hist.future.push(capture()); applySnap(hist.past.pop()); updateUndo(); hint('Undone.'); }
function redo() { if (!hist.future.length || S.busy || tour.running()) return; stopAll(); hist.past.push(capture()); applySnap(hist.future.pop()); updateUndo(); hint('Redone.'); }
function updateUndo() {
  $('undoBtn').setAttribute('aria-disabled', !hist.past.length); $('redoBtn').setAttribute('aria-disabled', !hist.future.length);
}

// ---------- the step list
const stepsNav = $('steps');
const sums = [];
STEPS.forEach((n, i) => {
  const sum = h('span', { class: 'stepsum', 'aria-hidden': 'true' });
  sums.push(sum);
  stepsNav.append(h('div', { class: 'stepRow' }, h('button', { class: 'step', 'data-step': i + 1, onclick: () => goStep(i + 1), title: STEP_TIPS[i] }, h('b', {}, i + 1), n), sum));
});
function stepSummary(i) {
  if (i === 1) return S.stage.adding ? 'adding a thing' : S.mesh ? S.name : 'GLB, glTF or OBJ';
  if (!S.proxy) return '';
  const R = S.read, st = S.stage, L = S.link;
  if (i === 2) return `${plural(R.regions.length, 'region')}, ${R.flexLines.length} flex`;
  if (i === 3) { const n = heldIdx().length; return n ? `${n} nodes held` : 'nothing held'; }
  if (i === 4) { const names = new Set(R.regions.map(r => stopOf(S.feels[r.id]) || 'custom')); return names.size === 1 ? [...names][0] : plural(names.size, 'feel'); }
  if (i === 5) return `${plural(st.parts.length, 'part')}, ${plural(st.things.length, 'thing')}`;
  if (i === 6) return S.clips.length ? plural(S.clips.length, 'clip') : 'no clips yet';
  if (L && S.linkMesh) return L.ack ? (L.ack.ok ? 'Rendre updated' : 'Rendre refused') : L.sent ? 'sent' : 'back to Rendre';
  return S.exported ? 'saved' : 'rigged GLB';
}
const progressEl = $('progress');
STEPS.forEach(() => progressEl.append(document.createElement('i')));
function refreshSteps() {
  [...progressEl.children].forEach((e, k) => { const i = k + 1; e.className = i === S.step ? 'here' : (i === 1 ? !!S.mesh : !!S.proxy && S.visited.has(i)) ? 'done' : ''; });
  for (const b of stepsNav.querySelectorAll('.step')) {
    const i = +b.dataset.step;
    if (i === S.step) b.setAttribute('aria-current', 'step'); else b.removeAttribute('aria-current');
    b.setAttribute('aria-disabled', i > 1 && !S.proxy ? 'true' : 'false');
    b.dataset.done = String(i !== S.step && (i === 1 ? !!S.mesh : !!S.proxy && S.visited.has(i)));
    sums[i - 1].textContent = stepSummary(i);
  }
}
function goStep(n) {
  if (n > 1 && !S.proxy) return;
  stopAll();
  S.step = n; S.visited.add(n);
  const cur = stepsNav.querySelector(`.step[data-step="${n}"]`); if (cur && cur.scrollIntoView && matchMedia('(max-width: 860px)').matches) cur.scrollIntoView({ inline: 'nearest', block: 'nearest' });
  hint(HINTS[n]);
  viewer.setFlexVisible(n === 2);
  viewer.setMarker(n === 6 ? S.where : null);
  if (n === 5) stageUI.enter(); else if (n === 6 && S.stage.run) stageUI.showRun(); else stageUI.leave();
  refreshHold();
  recolor();
  if (n === 6) ensureLive();
  renderEmpty();
  renderPanel();
}

// ---------- the empty card on the view: drop a file or try a sample
const fileInput = h('input', { type: 'file', accept: '.glb,.gltf,.obj', hidden: true, id: 'file' });
fileInput.addEventListener('change', () => { if (fileInput.files[0]) openFile(fileInput.files[0]); fileInput.value = ''; });
function renderEmpty() {
  const box = $('empty'), on = S.step === 1;
  document.body.classList.toggle('has-model', !!S.mesh);
  box.hidden = !on;
  if (!on) return;
  box.textContent = '';
  const head = S.stage.adding ? 'Load another soft thing' : S.mesh ? 'Load another model' : 'Drop a GLB, glTF or OBJ';
  box.append(wordmark('big'), h('h2', {}, head),
    h('div', { class: 'row' },
      h('button', { class: 'btn primary', id: 'spatulaBtn', title: 'A bar handle, a thin neck and a flat blade', onclick: () => loadMesh(spatula(), 'spatula') }, 'Try the spatula'),
      h('button', { class: 'btn', id: 'sampleBtn', title: 'A soft round lump with one region', onclick: () => loadMesh(stressBall(), 'stress ball') }, 'Try the stress ball'),
      h('button', { class: 'btn', id: 'fileBtn', title: 'Pick a GLB, glTF or OBJ file from your computer', onclick: () => fileInput.click() }, 'Choose a file')),
    fileInput);
}

// ---------- loading and reading
async function loadMesh(mesh, name, opts = {}) {
  const adding = S.stage.adding;
  await busy('Reading the form', async () => {
    S.clips = []; S.exported = null; S.where = null; S.dragN = 0; S.live = null; S.linkMesh = !!opts.link; S.lighter = opts.lighter || null; S.big = null; S.verb = 'squeeze';
    S.params = { amount: 0.6, speed: 1, ease: 'snappy', loop: 'once' };
    viewer.setMesh(mesh);
    meshOut = new Float32Array(mesh.positions.length);
    await tick();
    Object.assign(S, createSession(mesh, name));
    stageUI.onLoaded(adding);
    await tick();
    let note = '';
    if (opts.state) {
      let drags = null;
      if (opts.rig) { try { drags = readRigClips(opts.rig).map(c => ({ ...c, frames: c.frames.map(f => Float32Array.from(f, v => v * opts.mpu)) })); } catch (_) { drags = null; } }
      const res = restoreSession(S, opts.state, drags);
      if (res.clips) {
        S.clips = res.clips;
        if (res.ui) { S.verb = res.ui.verb; S.params = { ...S.params, ...res.ui.params }; S.where = res.ui.where; }
        S.dragN = S.clips.filter(c => /^drag \d+$/.test(c.name)).length;
      }
      note = res.notes.join(' ');
    }
    showSession(false);
    S.restoreNote = note;
  });
  S.visited = new Set([1]);
  clearHistory();
  goStep(2);
  if (S.restoreNote) hint(S.restoreNote);
  else if (S.lighter) hint(lighterNote());
  else if (opts.state && S.clips.length) hint(`Picked up where you left off: ${plural(S.clips.length, 'clip')}.`);
  else if (opts.note) hint(opts.note);
}

// Puts the session in S on the stage: mesh, floor, region labels, flex lines and the clip strip.
function showSession(remesh = true) {
  if (remesh) { viewer.setMesh(S.mesh); meshOut = new Float32Array(S.mesh.positions.length); }
  viewer.setFloor(S.floorOn);
  computeVertexRegion();
  viewer.setFlexLines(S.read.flexLines);
  buildTags();
  renderStrip();
}

function computeVertexRegion() {
  const { grid, read, proxy, mesh } = S, [nx, ny, nz] = grid.dims, P = mesh.positions, V = P.length / 3;
  const idOf = new Map(read.regions.map((r, i) => [r.id, i]));
  const out = new Int16Array(V);
  for (let v = 0; v < V; v++) {
    const x = Math.floor((P[v * 3] - grid.origin[0]) / grid.h), y = Math.floor((P[v * 3 + 1] - grid.origin[1]) / grid.h), z = Math.floor((P[v * 3 + 2] - grid.origin[2]) / grid.h);
    let r = -1;
    for (let d = 0; d <= 2 && r < 0; d++) {
      for (let dz = -d; dz <= d && r < 0; dz++) for (let dy = -d; dy <= d && r < 0; dy++) for (let dx = -d; dx <= d; dx++) {
        const i = x + dx, j = y + dy, k = z + dz;
        if (i < 0 || j < 0 || k < 0 || i >= nx || j >= ny || k >= nz) continue;
        const id = read.regionOf[i + nx * (j + ny * k)];
        if (id >= 0) { r = id; break; }
      }
    }
    if (r < 0) { let bk = 0; for (let k = 1; k < 4; k++) if (proxy.embed.w[v * 4 + k] > proxy.embed.w[v * 4 + bk]) bk = k; r = proxy.regionOfNode[proxy.tets[proxy.embed.tet[v] * 4 + bk]]; }
    out[v] = idOf.has(r) ? idOf.get(r) : 0;
  }
  S.vertexRegion = out;
}

function recolor() {
  if (!S.mesh || !S.vertexRegion || !S.proxy) return;
  const V = S.mesh.positions.length / 3, rgb = new Float32Array(V * 3), prims = S.mesh.prims || [];
  const base = new Float32Array(V * 3).fill(0.78);
  for (const p of prims) if (p.color) for (let v = p.vertStart; v < p.vertStart + p.vertCount; v++) { base[v * 3] = p.color[0]; base[v * 3 + 1] = p.color[1]; base[v * 3 + 2] = p.color[2]; }
  const mix = S.step === 2 ? 0.92 : S.step === 4 ? 0.55 : 0;
  const { proxy, held } = S;
  for (let v = 0; v < V; v++) {
    const c = REGION_RGB[S.vertexRegion[v] % REGION_RGB.length];
    for (let k = 0; k < 3; k++) rgb[v * 3 + k] = base[v * 3 + k] * (1 - mix) + c[k] * mix;
    if (S.step === 3) { // held fraction of the embed nodes tints toward yellow
      let f = 0; for (let k = 0; k < 4; k++) f += proxy.embed.w[v * 4 + k] * held[proxy.tets[proxy.embed.tet[v] * 4 + k]];
      const g = [1, 0.82, 0.25];
      for (let k = 0; k < 3; k++) rgb[v * 3 + k] = base[v * 3 + k] * 0.55 * (1 - f) + g[k] * f + base[v * 3 + k] * 0.25 * f;
    }
  }
  for (let i = 0; i < rgb.length; i++) rgb[i] = Math.pow(Math.min(1, Math.max(0, rgb[i])), 2.2); // authored as sRGB, shaded as linear
  viewer.setColors(rgb);
}

// ---------- kind labels over the model
let tagEls = [];
function buildTags() {
  const box = $('labels'); box.textContent = ''; tagEls = [];
  S.read.regions.forEach((r, i) => {
    const c = REGION_RGB[i % REGION_RGB.length];
    const sel = kindSelect(r, i);
    const el = h('div', { class: 'tag' }, h('i', { style: `background: rgb(${c.map(v => Math.round(v * 255))})` }), sel);
    box.append(el); tagEls.push({ el, r });
  });
}
function kindSelect(r, i) {
  const s = h('select', { 'aria-label': `What region ${i + 1} is`, title: 'Change what this region is' }, KINDS.map(k => h('option', { value: k }, k)));
  if (!KINDS.includes(r.kind)) s.prepend(h('option', { value: r.kind }, r.kind));
  s.value = r.kind;
  s.addEventListener('change', () => setKind(r, s.value));
  return s;
}
function setKind(r, kind) {
  commit();
  const untouched = !S.feelUser[r.id];
  r.kind = kind; r.confidence = Math.max(r.confidence, 0.9); r.note = undefined;
  if (untouched) S.feels[r.id] = defaultFeel(kind);
  S.live = null;
  buildTags(); renderPanel();
}
// Labels sit above their region and push apart until none overlap; a leader line joins each to its region.
const SVGNS = 'http://www.w3.org/2000/svg';
function placeTags() {
  const box = $('labels'), W = box.clientWidth, H = box.clientHeight, PAD = 6;
  let svg = box.querySelector('svg.leaders');
  if (!svg) { svg = document.createElementNS(SVGNS, 'svg'); svg.setAttribute('class', 'leaders'); box.prepend(svg); }
  const items = [];
  for (const t of tagEls) {
    const p = viewer.project(t.r.centroid), w = t.el.offsetWidth, h = t.el.offsetHeight;
    t.el.style.visibility = p.behind ? 'hidden' : 'visible';
    if (p.behind) continue;
    items.push({ t, ax: p.x, ay: p.y, w, h, x: p.x, y: p.y - h * 1.4 });
  }
  const clamp = (o) => { o.x = Math.min(Math.max(o.x, o.w / 2 + 6), Math.max(o.w / 2 + 6, W - o.w / 2 - 6)); o.y = Math.min(Math.max(o.y, o.h / 2 + 6), Math.max(o.h / 2 + 6, H - o.h / 2 - 6)); };
  items.forEach(clamp);
  for (let it = 0; it < 60; it++) {
    let moved = false;
    for (let i = 0; i < items.length; i++) for (let j = i + 1; j < items.length; j++) {
      const a = items[i], b = items[j];
      const ox = (a.w + b.w) / 2 + PAD - Math.abs(a.x - b.x), oy = (a.h + b.h) / 2 + PAD - Math.abs(a.y - b.y);
      if (ox <= 0 || oy <= 0) continue;
      moved = true;
      if (oy <= ox) { const d = (oy / 2 + 0.5) * (a.y <= b.y ? 1 : -1); a.y -= d; b.y += d; }
      else { const d = (ox / 2 + 0.5) * (a.x <= b.x ? 1 : -1); a.x -= d; b.x += d; }
    }
    items.forEach(clamp);
    if (!moved) break;
  }
  while (svg.firstChild) svg.firstChild.remove();
  for (const o of items) {
    o.t.el.style.left = Math.round(o.x) + 'px'; o.t.el.style.top = Math.round(o.y) + 'px';
    const ey = o.ay < o.y ? o.y - o.h / 2 : o.y + o.h / 2;
    const ln = document.createElementNS(SVGNS, 'line');
    for (const [k, v] of [['x1', o.ax], ['y1', o.ay], ['x2', o.x], ['y2', ey]]) ln.setAttribute(k, v.toFixed(1));
    const dot = document.createElementNS(SVGNS, 'circle');
    for (const [k, v] of [['cx', o.ax.toFixed(1)], ['cy', o.ay.toFixed(1)], ['r', 2.5]]) dot.setAttribute(k, v);
    svg.append(ln, dot);
  }
}
viewer.frameHooks.push(() => {
  const on = S.step === 2 && !!S.read;
  $('labels').style.display = on ? '' : 'none';
  if (on) placeTags();
});

// ---------- hold
const heldIdx = () => heldIndices(S.held);
function refreshHold() { if (S.proxy) viewer.setHoldPoints(S.proxy.nodes, S.held, !viewer.hasWorld() && (S.step === 3 || (S.step === 6 && heldIdx().length > 0))); }
function paintAt(point, erase) {
  const r = S.hold.radius * viewer.size, n = S.proxy.nodes, r2 = r * r;
  let changed = false;
  for (let i = 0; i < S.held.length; i++) {
    const d = (n[i * 3] - point.x) ** 2 + (n[i * 3 + 1] - point.y) ** 2 + (n[i * 3 + 2] - point.z) ** 2;
    if (d <= r2 && S.held[i] !== (erase ? 0 : 1)) { S.held[i] = erase ? 0 : 1; changed = true; }
  }
  if (changed) { S.live = null; refreshHold(); recolor(); updateHoldCount(); }
}
function toggleRegionHold(ri) {
  commit();
  const id = S.read.regions[ri].id, ro = S.proxy.regionOfNode;
  let all = true; for (let i = 0; i < S.held.length; i++) if (ro[i] === id && !S.held[i]) { all = false; break; }
  for (let i = 0; i < S.held.length; i++) if (ro[i] === id) S.held[i] = all ? 0 : 1;
  S.live = null; refreshHold(); recolor(); updateHoldCount();
}
function updateHoldCount() { const e = $('holdCount'); if (e) e.textContent = `${heldIdx().length} of ${S.held.length} nodes held`; refreshSteps(); }

// ---------- feel helpers
function stopOf(f) { if (!f) return null; for (const [n] of STOPS) { const s = FEELS[n]; if (s && Math.abs(s.compliance - f.compliance) < 1e-12 && s.memory === f.memory && s.damping === f.damping && s.volume === f.volume) return n; } return null; }

// ---------- sim
const simOpts = (forLive) => simOptions(S, forLive);
function ensureLive() {
  if (S.live) return S.live;
  const sim = createSim(S.proxy, simOpts(true));
  const idx = heldIdx(); if (idx.length) sim.setPins(idx, null);
  S.live = { sim, grab: null, settle: 0, acc: 0, recAcc: 0 };
  return S.live;
}
function showNodes(x) { viewer.updatePositions(deform(S.proxy, x, meshOut)); }
function showRest() { viewer.updatePositions(S.mesh.positions, true); }

// ---------- clips and playback
function stopAll() {
  stageUI.stopRun();
  if (S.playing) { S.playing = null; markPlaying(); showRest(); }
  if (S.rec) finishRecord();
  S.recArmed = false;
  if (S.live && S.live.grab) endGrab(false);
}
function markPlaying() { renderStrip(); const b = $('playBtn'); if (b) setPlayBtn(b); }
function startPlay(clip, loop) {
  S.playing = { clip, t0: performance.now(), loop };
  markPlaying();
}
function addClip(clip) {
  commit();
  const i = S.clips.findIndex(c => c.name === clip.name);
  if (i >= 0) S.clips[i] = clip; else S.clips.push(clip);
  S.exported = null; renderStrip();
}
function removeClip(c) {
  commit();
  if (S.playing && S.playing.clip === c) stopAll();
  S.clips = S.clips.filter(k => k !== c); S.exported = null; renderStrip(); renderPanel();
}
function renderStrip() {
  const box = $('strip'); box.textContent = '';
  refreshSteps();
  box.hidden = !S.proxy;
  if (!S.clips.length) { box.append(h('span', { class: 'none' }, 'No clips yet. Play a verb or record a drag; each becomes a clip.')); return; }
  box.append(h('span', { class: 'lbl' }, 'Clips'));
  for (const c of S.clips) {
    const on = S.playing && S.playing.clip === c;
    box.append(h('div', { class: 'clip' + (on ? ' on' : ''), 'data-clip': c.name },
      h('button', { class: 'play', title: on ? `Stop ${c.name}` : `Play ${c.name}`, onclick: () => { if (on) { stopAll(); } else { stopAll(); startPlay(c, 'once'); } } },
        h('span', { class: 'nm' }, c.name), h('span', { class: 'du' }, `${(c.frames.length / c.fps).toFixed(1)} s, ${c.frames.length} frames`)),
      h('button', { class: 'x', 'aria-label': `Remove ${c.name}`, title: `Remove ${c.name}`, onclick: () => removeClip(c) }, icon('close')),
      h('div', { class: 'bar' })));
  }
}

async function playVerb() {
  if (S.playing) { stopAll(); return; }
  const name = S.verb;
  if (!verbAvailable(name, S.read)) return;
  if (viewer.hasWorld()) { stageUI.leave(); viewer.setFloor(S.floorOn); }
  let clip;
  await busy('Making the clip', async () => {
    try { clip = makeClip(S, name, { ...S.params, where: S.where }); }
    catch (e) { hint('That verb failed: ' + (e && e.message || e)); }
  });
  if (!clip) return;
  addClip(clip); startPlay(clip, S.params.loop);
}

function startRecord() { S.recArmed = !S.recArmed; hint(S.recArmed ? 'Recording is armed. Drag a point on the form.' : HINTS[6]); const b = $('recBtn'); if (b) b.setAttribute('aria-pressed', S.recArmed); }
function finishRecord() {
  const r = S.rec; S.rec = null; S.recArmed = false;
  const b = $('recBtn'); if (b) b.setAttribute('aria-pressed', 'false');
  if (r && r.frames.length > 2) { addClip({ name: 'drag ' + (++S.dragN), fps: 30, frames: r.frames, meta: { drag: true } }); hint(`Recorded drag ${S.dragN}: ${r.frames.length} frames.`); renderPanel(); }
}

// ---------- the frame loop: live sim, playback, recording
let last = performance.now();
viewer.frameHooks.push(() => {
  const now = performance.now(), dt = Math.min(0.05, (now - last) / 1000); last = now;
  if (!S.proxy) return;
  stageUI.previewTick(now);
  if (S.playing) {
    const { clip, t0, loop } = S.playing, F = clip.frames.length;
    let f = ((now - t0) / 1000) * clip.fps;
    if (loop === 'loop') f = F > 1 ? f % (F - 1) : 0;
    else if (loop === 'pingpong') { const p = 2 * (F - 1), m = f % p; f = m <= F - 1 ? m : p - m; }
    else if (f >= F - 1) { if (f > F + 5) { S.playing = null; markPlaying(); showRest(); return; } f = F - 1; }
    const i = Math.floor(f), j = Math.min(F - 1, i + 1), a = f - i, A = clip.frames[i], B = clip.frames[j];
    const mix = S.mixBuf && S.mixBuf.length === A.length ? S.mixBuf : (S.mixBuf = new Float32Array(A.length));
    for (let k = 0; k < A.length; k++) mix[k] = A[k] + (B[k] - A[k]) * a;
    showNodes(mix);
    const bar = document.querySelector('.clip.on .bar'); if (bar) bar.style.width = Math.min(100, (f / Math.max(1, F - 1)) * 100) + '%';
    return;
  }
  const L = S.live;
  if (!L || S.step !== 6) return;
  if (L.grab || L.settle > 0) {
    L.acc += dt;
    while (L.acc >= 1 / 60) { L.sim.step(1 / 60); L.acc -= 1 / 60; if (!L.grab) L.settle -= 1 / 60; }
    showNodes(L.sim.x);
    if (S.rec) {
      L.recAcc += dt;
      while (L.recAcc >= 1 / 30) { S.rec.frames.push(Float32Array.from(L.sim.x)); L.recAcc -= 1 / 30; }
      if (!L.grab && L.settle <= 0) finishRecord();
    }
    if (!L.grab && L.settle <= 0) showRest();
  }
});

// ---------- pointer interaction on the stage
const stage = $('stage'), canvas = $('view');
let drag = null;
stage.addEventListener('pointerdown', (e) => {
  if (!S.proxy || e.button !== 0 || e.target.closest('.tag, .nav, .empty, .strip, .tour')) return;
  const step = S.step;
  if (step === 2) {
    const i = viewer.pickFlexHandle(e.clientX, e.clientY);
    if (i >= 0) { commit(); viewer.controls.enabled = false; drag = { kind: 'flex', i }; canvas.setPointerCapture(e.pointerId); e.stopPropagation(); }
  } else if (step === 3) {
    const hit = viewer.pickMesh(e.clientX, e.clientY);
    if (hit) { commit(); viewer.controls.enabled = false; drag = { kind: 'paint', erase: e.shiftKey || S.hold.tool === 'erase' }; paintAt(hit.point, drag.erase); canvas.setPointerCapture(e.pointerId); }
  } else if (step === 5 || (step === 6 && S.stage.aimArmed)) {
    if (stageUI.pointerDown(e)) { viewer.controls.enabled = false; drag = { kind: 'stage' }; canvas.setPointerCapture(e.pointerId); }
  } else if (step === 6 && !S.playing) {
    if (viewer.hasWorld()) { stageUI.leave(); viewer.setFloor(S.floorOn); refreshHold(); }
    const hit = viewer.pickMesh(e.clientX, e.clientY);
    if (hit) { viewer.controls.enabled = false; startGrab(hit, e); canvas.setPointerCapture(e.pointerId); }
  }
}, true);
stage.addEventListener('pointermove', (e) => {
  if (!drag) return;
  if (drag.kind === 'stage') { stageUI.pointerMove(e); return; }
  if (drag.kind === 'flex') {
    const l = S.read.flexLines[drag.i], a = l.axis, n = l.normal;
    const dir = [a[1] * n[2] - a[2] * n[1], a[2] * n[0] - a[0] * n[2], a[0] * n[1] - a[1] * n[0]];
    if (Math.hypot(...dir) < 1e-6) return;
    const p = viewer.closestOnLine(e.clientX, e.clientY, drag.o || (drag.o = l.point.slice()), dir);
    const { min, max } = S.mesh.bbox;
    for (let k = 0; k < 3; k++) p[k] = Math.min(max[k], Math.max(min[k], p[k]));
    l.point = p; l.guessed = false; viewer.moveFlex(drag.i, p); drag.moved = true;
  } else if (drag.kind === 'paint') {
    const hit = viewer.pickMesh(e.clientX, e.clientY); if (hit) paintAt(hit.point, drag.erase);
  } else if (drag.kind === 'grab') {
    if (Math.hypot(e.clientX - drag.x0, e.clientY - drag.y0) > 4) drag.moved = true;
    moveGrab(e);
  }
});
const endDrag = (e) => {
  if (!drag) return;
  const d = drag; drag = null; viewer.controls.enabled = true;
  try { canvas.releasePointerCapture(e.pointerId); } catch (_) { /* not captured */ }
  if (d.kind === 'stage') { stageUI.pointerUp(); return; }
  if (d.kind === 'flex' && d.moved) renderPanel();
  if (d.kind === 'grab') {
    const click = !d.moved && performance.now() - d.t0 < 400;
    endGrab(click);
    if (click) { commit(); S.where = d.hitPoint; viewer.setMarker(S.where); hint('Verbs now act at this point.'); renderPanel(); }
  }
};
stage.addEventListener('pointerup', endDrag);
stage.addEventListener('pointercancel', endDrag);

function startGrab(hit, e) {
  const L = ensureLive(), x = L.sim.x, N = x.length / 3, r2 = (0.14 * viewer.size) ** 2, p = hit.point;
  const idx = [];
  for (let i = 0; i < N; i++) if ((x[i * 3] - p.x) ** 2 + (x[i * 3 + 1] - p.y) ** 2 + (x[i * 3 + 2] - p.z) ** 2 <= r2 && !(S.held && S.held[i])) idx.push(i);
  if (!idx.length) { viewer.controls.enabled = true; return; }
  const base = new Float32Array(idx.length * 3); idx.forEach((n, k) => { base[k * 3] = x[n * 3]; base[k * 3 + 1] = x[n * 3 + 1]; base[k * 3 + 2] = x[n * 3 + 2]; });
  L.grab = { idx: Uint32Array.from(idx), base, p: p.toArray() };
  L.settle = 2.5; L.recAcc = 0;
  drag = { kind: 'grab', x0: e.clientX, y0: e.clientY, t0: performance.now(), hitPoint: p.toArray() };
  if (S.recArmed && !S.rec) { S.rec = { frames: [Float32Array.from(x)] }; hint('Recording. Release to let it spring back.'); }
}
function moveGrab(e) {
  const L = S.live; if (!L || !L.grab) return;
  const q = viewer.onViewPlane(e.clientX, e.clientY, L.grab.p); if (!q) return;
  const lim = 0.6 * viewer.size;
  let d = [q[0] - L.grab.p[0], q[1] - L.grab.p[1], q[2] - L.grab.p[2]];
  const m = Math.hypot(...d); if (m > lim) d = d.map(v => v * lim / m);
  const t = new Float32Array(L.grab.base.length);
  for (let k = 0; k < L.grab.idx.length; k++) for (let c = 0; c < 3; c++) t[k * 3 + c] = L.grab.base[k * 3 + c] + d[c];
  L.sim.setDriven(L.grab.idx, t);
}
function endGrab() {
  const L = S.live; if (!L || !L.grab) return;
  L.sim.setDriven(new Uint32Array(0), new Float32Array(0));
  L.grab = null; L.settle = 2.5;
}

// ---------- view controls: orbit, pan, zoom and frame
const NAV = [['orbit', 'Orbit', 'Drag to turn the view around the model'], ['pan', 'Pan', 'Drag to slide the view'], ['zoom', 'Zoom', 'Drag up or down to zoom']];
function renderNav() {
  const box = $('nav'); box.textContent = '';
  for (const [m, label, tip] of NAV) box.append(iconBtn('navdisc', m, null, { 'aria-label': label, 'aria-pressed': S.dragMode === m, 'data-nav': m, title: tip, onclick: () => { S.dragMode = m; viewer.setDragMode(m); renderNav(); } }));
  box.append(iconBtn('navdisc', 'frame', null, { id: 'frameBtn', 'aria-label': 'Frame', title: `Frame the model in the view (${KEY.frame})`, onclick: () => viewer.frame() }));
}

// ---------- the stage
const stageUI = createStageUI({
  S, viewer, hint, tick, renderPanel: () => renderPanel(), goStep: (n) => goStep(n), showSession: () => showSession(),
  busy: (t, f) => busy(t, f), busyText: (t) => { $('busyText').textContent = t; }, busyNow: () => S.busy, commit: () => commit(), clearHistory: () => clearHistory(),
});

// ---------- the right card
const panel = $('panel'), act = $('act');
function renderPanel() {
  panel.textContent = ''; act.textContent = '';
  $('iStep').textContent = `Step ${S.step} of ${STEPS.length}`;
  $('iTitle').textContent = TITLES[S.step - 1];
  const f = [null, panelLoad, panelRead, panelHold, panelFeel, panelStage, panelMove, panelSend][S.step];
  const keep = panel.scrollTop;
  f(); panel.scrollTop = keep;
  refreshSteps(); setPill();
}
const nextBtn = (n) => iconBtn('btn primary', 'next', `Next: ${STEPS[n - 1]}`, { title: `Go to ${STEPS[n - 1]}: ${STEP_TIPS[n - 1].toLowerCase()}`, onclick: () => goStep(n) });
function slider(label, key, min, max, step, fmt, tip) {
  const out = h('output', { class: 'numbox' }, fmt(S.params[key]));
  const inp = h('input', { type: 'range', min, max, step, value: S.params[key], 'aria-label': label, title: `${tip} (${fmt(S.params[key])})` });
  inp.addEventListener('input', () => { S.params[key] = +inp.value; out.textContent = fmt(+inp.value); inp.title = `${tip} (${fmt(+inp.value)})`; });
  return h('div', { class: 'field' }, h('label', {}, label), inp, out);
}
// Amount runs to MAX_AMOUNT; 1 is the natural move for the Feel, and the stretch of the track past the tick is "more than natural".
function amountSlider() {
  const fmt = (v) => v.toFixed(2);
  const out = h('output', { class: 'numbox' + (S.params.amount > 1 ? ' over' : ''), id: 'amountOut' }, fmt(S.params.amount));
  const tipOf = (v) => (v > 1 ? `More than natural (${fmt(v)}). 1 is what the Feel does` : `How far it goes. 1 is natural, more goes beyond (${fmt(v)})`);
  const inp = h('input', { type: 'range', min: 0, max: MAX_AMOUNT, step: 0.05, value: S.params.amount, id: 'amountIn', 'aria-label': 'Amount', title: tipOf(S.params.amount) });
  inp.addEventListener('input', () => { const v = +inp.value; S.params.amount = v; out.textContent = fmt(v); out.classList.toggle('over', v > 1); inp.title = tipOf(v); });
  const tick = h('span', { class: 'natural', style: `left:${(100 / MAX_AMOUNT).toFixed(2)}%`, title: 'Natural: what the Feel does by itself' });
  return h('div', { class: 'field' }, h('label', {}, 'Amount'), h('div', { class: 'amountTrack' }, inp, tick), out);
}
function seg(options, current, onpick, label) {
  return h('div', { class: 'seg', role: 'group', 'aria-label': label }, options.map(([v, t, tip]) => h('button', { 'aria-pressed': v === current, title: tip, onclick: () => onpick(v) }, t)));
}

function panelLoad() {
  panel.append(h('section', {},
    h('h2', {}, S.stage.adding ? 'Another soft thing' : 'Bring in a form'),
    h('p', { class: 'small' }, 'GLB and glTF are read in metres. An OBJ whose largest side is over 10 is read in millimetres.'),
    S.big ? panelBig() : null,
    S.mesh ? h('div', { class: 'kv' }, h('span', {}, 'Model'), h('span', {}, S.name), h('span', {}, 'Vertices'), h('span', {}, S.mesh.positions.length / 3), h('span', {}, 'Triangles'), h('span', {}, S.mesh.indices.length / 3),
      h('span', {}, 'Size'), h('span', {}, [0, 1, 2].map(k => ((S.mesh.bbox.max[k] - S.mesh.bbox.min[k]) * 100).toFixed(1)).join(' x ') + ' cm')) : null));
  if (S.proxy && !S.stage.adding) act.append(nextBtn(2));
}
async function openFile(file) {
  try {
    const obj = /\.obj$/i.test(file.name);
    const mesh = obj ? loadOBJ(await file.text()) : loadGLB(await file.arrayBuffer());
    await openMesh(mesh, file.name.replace(/\.[^.]+$/, ''), { note: obj && mesh.unit === 'mm' ? 'Read the OBJ in millimetres.' : null });
  } catch (e) { hint('Could not read that file: ' + (e && e.message || e)); }
}
// A model over the soft limit waits on the Load panel until the person picks: a lighter copy, as it is (only under the
// hard limit) or another file.
async function openMesh(mesh, name, opts = {}) {
  const tris = mesh.indices.length / 3, v = verdict(tris, LIM);
  if (v === 'ok') return loadMesh(mesh, name, opts);
  S.big = { mesh, name, tris, verdict: v, opts };
  goStep(1); hint(sizeMessage(tris, LIM));
}
async function useLighter() {
  const b = S.big; if (!b) return;
  const target = lighterTarget(b.tris, LIM);
  let light = null;
  await busy('Making a lighter copy', async () => { light = decimateMesh(b.mesh, target); });
  const got = light.indices.length / 3;
  await loadMesh(light, b.name, { ...b.opts, lighter: { from: b.tris, to: got } });
}
const lighterNote = () => `Using a lighter copy: ${fmtTris(S.lighter.to)} of ${fmtTris(S.lighter.from)} triangles. The GLB you save is this lighter mesh.`;
function panelBig() {
  const b = S.big, hard = b.verdict === 'hard', target = lighterTarget(b.tris, LIM);
  return h('div', { class: 'bigbox', id: 'bigBox', 'data-verdict': b.verdict },
    h('h2', {}, hard ? 'Too big to use as it is' : 'A big model'),
    h('p', { id: 'bigText' }, sizeMessage(b.tris, LIM) + ' The GLB you save then holds the lighter mesh; your file is not changed.'),
    h('div', { class: 'row' },
      h('button', { class: 'btn primary', id: 'lighterBtn', title: 'Make a simpler copy that keeps the shape, then use it', onclick: useLighter }, `Make a lighter copy (about ${fmtTris(target)})`),
      hard ? null : h('button', { class: 'btn', id: 'asIsBtn', title: 'Load every triangle; slower to read and play', onclick: () => { const m = S.big; loadMesh(m.mesh, m.name, m.opts); } }, 'Use it as it is'),
      h('button', { class: 'btn', id: 'otherBtn', title: 'Drop this model and pick a different file', onclick: () => { S.big = null; renderPanel(); hint(HINTS[1]); } }, 'Choose another file')));
}
const dropCard = () => $('empty');
window.addEventListener('dragover', (e) => { e.preventDefault(); if (S.step === 1) dropCard().classList.add('over'); });
window.addEventListener('dragleave', () => dropCard().classList.remove('over'));
window.addEventListener('drop', (e) => {
  e.preventDefault(); dropCard().classList.remove('over');
  const f = e.dataTransfer.files[0]; if (!f) return;
  if (S.link) { hint('Linked to Rendre: the parts come from Rendre.'); return; }
  if (S.step === 5 && /\.(glb|gltf)$/i.test(f.name)) { stageUI.loadPartFile(f); return; }
  openFile(f);
});

function readNotes() {
  const notes = [], R = S.read, kindOf = new Map(R.regions.map(r => [r.id, r.kind]));
  R.flexLines.forEach((l, i) => {
    const between = `between ${kindOf.get(l.between[0])} and ${kindOf.get(l.between[1])}`;
    let text;
    if (!l.guessed) text = `flex line ${between} - set by you`;
    else if (l.note && /^guessed/i.test(l.note)) text = l.note.replace(/,\s*check\s*$/i, '') + ' - check';
    else text = `guessed: flex line ${l.note ? l.note.replace(/^flex line\s*/i, '') : between} - check`;
    notes.push({ check: l.guessed, text, flex: i });
  });
  R.regions.forEach((r, i) => {
    if (r.confidence < 0.6) notes.push({ check: true, text: `guessed: region ${i + 1} is ${r.kind}${r.note ? ' (' + r.note + ')' : ''} - check` });
    else if (r.note) notes.push({ check: false, text: `region ${i + 1} (${r.kind}): ${r.note}` });
  });
  if (R.symmetry && R.symmetry.plane && R.symmetry.score >= 0.5) notes.push({ check: false, text: `mirror symmetry found (score ${R.symmetry.score.toFixed(2)})` });
  return notes;
}
function panelRead() {
  const R = S.read;
  const sec1 = h('section', {}, h('h2', {}, 'Regions'), h('p', {}, `${plural(R.regions.length, 'region')}, ${plural(R.flexLines.length, 'flex line')}.`));
  R.regions.forEach((r, i) => {
    const c = REGION_RGB[i % REGION_RGB.length];
    sec1.append(h('div', { class: 'reg' }, h('div', { class: 'top2' }, h('span', { class: 'sw', style: `background: rgb(${c.map(v => Math.round(v * 255))})` }), kindSelect(r, i),
      h('span', { class: 'small' }, `${(r.length * 100).toFixed(1)} cm long, ${(r.thickness * 100).toFixed(1)} cm thick`))));
  });
  const notes = readNotes(), sec2 = h('section', {}, h('h2', {}, 'Please check'));
  if (!notes.length) sec2.append(h('p', {}, 'Nothing to flag.'));
  for (const n of notes) {
    const row = h('p', { class: 'note' + (n.check ? ' check' : '') }, n.text);
    if (n.flex !== undefined) {
      const btns = h('span', { class: 'row' }, h('button', { class: 'btn small', title: 'Delete this flex line', onclick: () => { commit(); R.flexLines.splice(n.flex, 1); viewer.setFlexLines(R.flexLines); viewer.setFlexVisible(true); S.live = null; renderPanel(); } }, 'Remove'));
      if (n.check) btns.append(h('button', { class: 'btn small', title: 'Mark this flex line as right', onclick: () => { commit(); R.flexLines[n.flex].guessed = false; renderPanel(); } }, 'It is right'));
      row.append(btns);
    }
    sec2.append(row);
  }
  panel.append(sec1, sec2);
  act.append(nextBtn(3));
}

function panelHold() {
  const sec = h('section', {}, h('h2', {}, 'Brush'),
    h('div', { class: 'row' }, seg([['paint', 'Paint', 'Click or paint to hold nodes'], ['erase', 'Erase', 'Click or paint to release nodes']], S.hold.tool, (v) => { S.hold.tool = v; renderPanel(); }, 'Brush')),
    radiusField(),
    h('p', { class: 'small', id: 'holdCount' }, ''));
  const regs = h('section', {}, h('h2', {}, 'Hold a whole region'), h('div', { class: 'row' }, S.read.regions.map((r, i) => h('button', { class: 'btn', 'data-region': i, title: `Hold or release all of region ${i + 1}`, onclick: () => toggleRegionHold(i) }, `${i + 1} ${r.kind}`))));
  const fl = h('section', {}, h('h2', {}, 'Floor'), h('div', { class: 'row' }, seg([['on', 'On', 'Rest on a floor; gravity acts'], ['off', 'Off', 'No floor; live dragging floats']], S.floorOn ? 'on' : 'off', (v) => { commit(); S.floorOn = v === 'on'; viewer.setFloor(S.floorOn); S.live = null; renderPanel(); }, 'Floor'),
    h('button', { class: 'btn', title: 'Release every held node', onclick: () => { commit(); S.held.fill(0); S.live = null; refreshHold(); recolor(); updateHoldCount(); } }, 'Clear holds')));
  panel.append(sec, regs, fl);
  act.append(nextBtn(4));
  updateHoldCount();
}
function radiusField() {
  const out = h('output', { class: 'numbox' }, Math.round(S.hold.radius * 100) + '%');
  const inp = h('input', { type: 'range', min: 0.03, max: 0.3, step: 0.01, value: S.hold.radius, 'aria-label': 'Brush radius', title: 'Brush size as a share of the form' });
  inp.addEventListener('input', () => { S.hold.radius = +inp.value; out.textContent = Math.round(S.hold.radius * 100) + '%'; });
  return h('div', { class: 'field' }, h('label', {}, 'Radius'), inp, out);
}

function panelFeel() {
  const sec = h('section', {}, h('h2', {}, 'One stop per region'),
    h('div', { class: 'row' }, h('button', { class: 'btn small', 'aria-pressed': S.advanced, title: 'Show or hide the numbers behind each stop', onclick: () => { S.advanced = !S.advanced; renderPanel(); } }, 'Advanced')));
  S.read.regions.forEach((r, i) => {
    const f = S.feels[r.id], cur = stopOf(f), c = REGION_RGB[i % REGION_RGB.length];
    const row = h('div', { class: 'reg' }, h('div', { class: 'top2' }, h('span', { class: 'sw', style: `background: rgb(${c.map(v => Math.round(v * 255))})` }), h('strong', {}, `${i + 1} ${r.kind}`), h('span', { class: 'small' }, cur ? '' : 'custom numbers')),
      h('div', { class: 'feels' }, STOPS.map(([n, tip]) => h('button', { class: 'btn', 'data-region': i, 'data-stop': n, 'aria-pressed': cur === n, title: tip, onclick: () => { commit(); S.feels[r.id] = { ...FEELS[n] }; S.feelUser[r.id] = true; S.live = null; renderPanel(); } }, n))));
    if (S.advanced) {
      const adv = h('div', { class: 'adv' });
      for (const [k, label, step, tip] of ADV) {
        const inp = h('input', { class: 'num', type: 'number', step, value: +(+f[k]).toPrecision(4), 'aria-label': `${label} for region ${i + 1}`, title: tip });
        inp.addEventListener('change', () => { const v = parseFloat(inp.value); if (Number.isFinite(v)) { commit(); S.feels[r.id] = { ...S.feels[r.id], [k]: v }; S.feelUser[r.id] = true; S.live = null; renderPanel(); } });
        adv.append(h('label', {}, label, inp));
      }
      row.append(adv);
    }
    sec.append(row);
  });
  panel.append(sec);
  act.append(nextBtn(5));
}

function panelStage() { stageUI.panelStage(panel); act.append(nextBtn(6)); }

function setPlayBtn(b) {
  b.textContent = ''; const playing = !!S.playing;
  b.append(icon(playing ? 'stop' : 'play'), playing ? 'Stop' : 'Play');
  b.title = playing ? 'Stop playing' : `Make the ${S.verb} clip and play it`;
}
function panelMove() {
  const verbs = Object.keys(VERBS);
  const grid = h('div', { class: 'verbs', role: 'group', 'aria-label': 'Verbs' });
  for (const v of verbs) {
    const ok = verbAvailable(v, S.read);
    grid.append(h('button', { class: 'btn', 'data-verb': v, 'aria-pressed': S.verb === v && ok, 'aria-disabled': !ok, title: ok ? `Use ${v} for the next play` : `Greyed out: needs ${NEEDS[v]}`, onclick: () => { if (!ok) return; S.verb = v; renderPanel(); } }, v));
  }
  panel.append(
    h('section', {}, h('h2', {}, 'Verb'), grid),
    h('section', {}, h('h2', {}, 'How it plays'),
      amountSlider(), slider('Speed', 'speed', 0.25, 3, 0.05, v => v.toFixed(2) + 'x', 'How fast the move happens'),
      h('div', { class: 'row' }, h('span', { class: 'rowlbl' }, 'Ease'), seg([['snappy', 'Snappy', 'Fast start, slow settle'], ['lazy', 'Lazy', 'Eases in and out']], S.params.ease, (v) => { S.params.ease = v; renderPanel(); }, 'Ease')),
      h('div', { class: 'row' }, h('span', { class: 'rowlbl' }, 'Loop'), seg([['once', 'Once', 'Play the move once'], ['loop', 'Loop', 'Repeat the move without a seam'], ['pingpong', 'Ping-pong', 'Go out and back']], S.params.loop, (v) => { S.params.loop = v; renderPanel(); }, 'Loop')),
      h('div', { class: 'row' }, h('span', { class: 'small' }, S.where ? 'Acts at the point you clicked.' : 'Acts on the whole form.'), S.where ? h('button', { class: 'btn small', title: 'Act on the whole form again', onclick: () => { commit(); S.where = null; viewer.setMarker(null); renderPanel(); } }, 'Clear point') : null),
      ),
    stageUI.dropPanel());
  const play = h('button', { class: 'btn primary', id: 'playBtn', onclick: playVerb });
  setPlayBtn(play);
  const rec = iconBtn('btn rec', 'rec', 'Record', { id: 'recBtn', 'aria-pressed': S.recArmed, title: 'Arm, then drag the form to record a clip', onclick: startRecord });
  act.append(play, rec, iconBtn('btn', 'next', 'Send', { title: 'Go to Send: download or send the rigged GLB', onclick: () => goStep(7) }));
}

function exportBuffer() {
  const L = S.link, linked = L && S.linkMesh;
  return exportGLB(S.mesh, S.proxy, S.clips, linked ? { name: S.name, version: VERSION, parts: L.parts.map(p => ({ node: p.node, name: p.partId })), scale: 1 / L.mpu } : { name: S.name, version: VERSION });
}
function panelSend() {
  const x = S.exported, L = S.link, linked = L && S.linkMesh, open = linked && L.status === 'linked';
  const kv = [h('span', {}, 'Model'), h('span', {}, S.name), h('span', {}, 'Joints'), h('span', {}, S.proxy.nodes.length / 3), h('span', {}, 'Clips'), h('span', {}, S.clips.length ? S.clips.map(c => c.name).join(', ') : 'none')];
  if (linked) kv.push(h('span', {}, 'Parts'), h('span', {}, L.parts.map(p => p.name).join(', ')));
  const note = !linked ? null : L.status === 'closed' ? 'Rendre closed. Send downloads the GLB instead.'
    : L.ack ? L.ack.note || (L.ack.ok ? 'Rendre updated the parts.' : 'Rendre refused the update.')
    : L.sent ? 'Sent. Waiting for Rendre.' : null;
  panel.append(h('section', {}, h('h2', {}, open ? 'Back to Rendre' : 'The rigged GLB'),
    open ? h('p', {}, 'Back to Rendre replaces these parts in Rendre with the rigged ones, clips and all.') : null,
    h('div', { class: 'kv' }, kv),
    S.lighter ? h('p', { class: 'note', id: 'lighterNote' }, lighterNote()) : null,
    S.clips.length ? null : h('p', {}, 'No clips yet. The GLB will carry the skin only. Play a verb in Move first to add motion.'),
    note ? h('p', { class: 'note' + (L.ack && !L.ack.ok ? ' check' : ''), id: 'ackNote' }, note) : null,
    x ? h('p', { class: 'note', id: 'sendNote' }, `Saved ${x.name}, ${(x.bytes / 1024).toFixed(0)} KB, ${plural(x.clips, 'clip')}.`) : null,
    open ? h('p', { class: 'small' }, 'Rendre keeps the clips on the parts it sent. Open Wriggler from them again to keep editing.') : null),
    S.stage.run ? h('section', {}, h('h2', {}, 'The last run'), h('div', { class: 'row' },
      iconBtn('btn', 'download', 'Scene GLB', { id: 'sceneBtn', title: 'Save every thing from the last run as one GLB', onclick: () => saveStage('scene') }),
      iconBtn('btn', 'download', 'Stage GLB', { id: 'stageBtn', title: 'Save the stage as it was collided', onclick: () => saveStage('stage') }))) : null);
  if (open) act.append(h('button', { class: 'btn primary', id: 'backBtn', title: 'Replace these parts in Rendre with the rigged ones', onclick: backToRendre }, 'Back to Rendre'));
  act.append(h('button', { class: open ? 'btn' : 'btn primary', id: 'sendBtn', title: 'Save the rigged GLB to your computer', onclick: sendGLB }, open ? 'Download GLB' : 'Download GLB for Rendre'));
}
async function saveStage(which) {
  await busy('Writing the GLB', async () => {
    try {
      const buf = which === 'scene' ? stageUI.sceneGLB() : stageUI.stageGLB();
      if (!buf) return;
      const url = URL.createObjectURL(new Blob([buf], { type: 'model/gltf-binary' }));
      const a = h('a', { href: url, download: (S.name || 'wriggler').replace(/[^\w.-]+/g, '_') + (which === 'scene' ? '_scene.glb' : '_stage.glb') }); document.body.append(a); a.click(); a.remove();
      setTimeout(() => URL.revokeObjectURL(url), 10000);
      S.stageSaved = { which, bytes: buf.byteLength };
    } catch (e) { hint('Export failed: ' + (e && e.message || e)); }
  });
  renderPanel();
}
async function backToRendre() {
  const L = S.link; if (!L || L.status !== 'linked' || !S.linkMesh) return;
  await busy('Writing the GLB', async () => {
    try {
      stopAll();
      const glb = exportBuffer();
      L.ack = null; L.sent = true;
      L.client.rig(glb, L.parts.map(p => p.partId), S.clips.map(c => c.name), serializeSession(S, S.clips, { verb: S.verb, params: S.params, where: S.where }, VERSION));
    } catch (e) { hint('Export failed: ' + (e && e.message || e)); }
  });
  renderPanel();
}
async function sendGLB() {
  await busy('Writing the GLB', async () => {
    try {
      const buf = exportBuffer();
      const name = (S.name || 'wriggler').replace(/[^\w.-]+/g, '_') + '_wriggler.glb';
      const url = URL.createObjectURL(new Blob([buf], { type: 'model/gltf-binary' }));
      const a = h('a', { href: url, download: name }); document.body.append(a); a.click(); a.remove();
      setTimeout(() => URL.revokeObjectURL(url), 10000);
      S.exported = { name, bytes: buf.byteLength, clips: S.clips.length };
    } catch (e) { hint('Export failed: ' + (e && e.message || e)); }
  });
  renderPanel();
}

// ---------- the Rendre link: a card at the top of the left column while linked
function setPill() {
  const L = S.link, pill = $('linkPill'), card = $('linkCard');
  pill.hidden = !L; card.hidden = !L;
  if (!L) return;
  const names = L.parts ? L.parts.map(p => p.name).join(', ') : '';
  pill.textContent = L.status === 'linked' ? 'Linked to Rendre: ' + names : L.status === 'waiting' ? 'Linking to Rendre' : L.status === 'closed' ? 'Rendre closed' : L.status === 'toobig' ? 'Part too big to link' : 'Rendre did not answer';
  pill.title = L.status === 'linked' ? 'These parts came from Rendre and go back there' : 'The link to Rendre';
  pill.dataset.status = L.status; card.dataset.status = L.status;
  $('linkBack').hidden = !(L.status === 'linked' && S.linkMesh);
  $('linkAck').textContent = L.status === 'closed' ? 'Send downloads the GLB instead.'
    : L.ack ? L.ack.note || (L.ack.ok ? 'Rendre updated the parts.' : 'Rendre refused the update.') : L.sent ? 'Sent. Waiting for Rendre.' : '';
}
$('linkBack').addEventListener('click', backToRendre);
async function startLink(id) {
  const L = S.link = { id, status: 'waiting', parts: null, mpu: 1, ack: null, sent: false, client: null };
  L.client = createLink(id, {
    part: async (m) => {
      try {
        const mesh = scaleMesh(loadGLB(m.glb), m.metresPerUnit);
        if (verdict(mesh.indices.length / 3, LIM) === 'hard') { L.status = 'toobig'; setPill(); hint(`Rendre sent ${fmtTris(mesh.indices.length / 3)} triangles; Wriggler takes up to ${fmtTris(LIM.hardTris)} here. Send a lighter copy from Rendre.`); return; }
        L.mpu = m.metresPerUnit;
        L.parts = meshParts(mesh, m.parts);
        L.status = 'linked'; setPill();
        await loadMesh(mesh, L.parts.map(p => p.name).join(' + '), { link: true, state: m.state, rig: m.rig, mpu: m.metresPerUnit });
        if (S.step === 7) renderPanel(); else setPill();
      } catch (e) { L.status = 'timeout'; setPill(); hint('Could not read the parts from Rendre: ' + (e && e.message || e)); }
    },
    ack: (a) => { L.ack = a; if (S.step === 7) renderPanel(); else { setPill(); refreshSteps(); } },
    noack: (why) => { hint(why === 'refused' ? 'Rendre refused the rig, so Wriggler saved the GLB: import that file in Rendre (it comes in as a new part with its clips).' : 'Rendre did not answer (its window may have closed or reloaded), so Wriggler saved the GLB: import that file in Rendre (it comes in as a new part with its clips).'); sendGLB(); },
    bye: () => { L.status = 'closed'; if (S.step === 7) renderPanel(); else setPill(); },
    timeout: () => { L.status = 'timeout'; setPill(); hint('Rendre did not answer. Open Wriggler from Rendre again, or load a file here.'); },
    wait: (note) => hint(note || 'Rendre is preparing the parts.'),
  }, { softTris: LIM.softTris, hardTris: LIM.hardTris, targetTris: LIM.targetTris, env: LIM.env });
  setPill(); setTourAvailable(); hint('Waiting for Rendre to send its parts.');
  L.client.start();
}

// ---------- help, tour, the inspector toggle
const help = mountHelp(document.body, { onToggle: (on) => { $('helpBtn').setAttribute('aria-pressed', on); document.body.classList.toggle('helping', on); } });
const STEP_SECTION = ['load', 'read', 'hold', 'feel', 'stage', 'move', 'send'];
$('helpBtn').addEventListener('click', () => help.toggle(STEP_SECTION[S.step - 1]));
function showInspector(on) {
  document.body.classList.toggle('insp-off', !on);
  $('inspector').hidden = !on; $('inspShow').hidden = on;
}
$('inspHide').append(icon('hide'));
$('inspHide').addEventListener('click', () => showInspector(false));
$('inspShow').addEventListener('click', () => showInspector(true));
matchMedia('(max-width: 860px)').addEventListener('change', (e) => { if (e.matches) showInspector(true); });

// What the tour puts back: the whole session in S, the undo history, the camera and the step. The tour loads its own
// sample, which replaces the session objects in S but never edits the old ones.
function snapshotScene() { return { S: { ...S, visited: new Set(S.visited) }, view: viewer.getView(), hist: { past: hist.past.slice(), future: hist.future.slice() } }; }
function restoreScene(snap) {
  stopAll();
  Object.assign(S, snap.S);
  hist.past = snap.hist.past; hist.future = snap.hist.future; updateUndo();
  if (S.mesh) { showSession(); viewer.setView(snap.view); } else { viewer.clear(); $('labels').textContent = ''; tagEls = []; }
  renderStrip();
  goStep(snap.S.step);
  hint(HINTS[S.step]);
}
const tour = createTour({
  bar: $('tour'), state: () => S,
  regionIndex: (kind) => { const i = S.read ? S.read.regions.findIndex(r => r.kind === kind) : -1; return i < 0 ? 0 : i; },
  snapshot: snapshotScene, restore: restoreScene,
});
function setTourAvailable() {
  const b = $('tourBtn'), blocked = !!S.link;
  b.setAttribute('aria-disabled', blocked); b.title = blocked ? 'Greyed out: not while linked to Rendre' : 'Play a short guided demo on the sample spatula';
}
$('tourBtn').append('Tour');
$('tourBtn').addEventListener('click', () => {
  if (S.busy || S.link || tour.running()) return;
  stopAll(); help.close(); showInspector(true); tour.start();
});
setTourAvailable();

// ---------- keys: the family's verbs where they exist
$('undoBtn').append(icon('undo')); $('redoBtn').append(icon('redo'));
$('undoBtn').title = `Undo (${KEY.undo})`; $('redoBtn').title = `Redo (${KEY.redo})`;
$('undoBtn').addEventListener('click', undo); $('redoBtn').addEventListener('click', redo);
const typing = (t) => /^(select|textarea)$/i.test(t.tagName) || (/^input$/i.test(t.tagName) && !/^(range|checkbox|radio|button)$/i.test(t.type));
window.addEventListener('keydown', (e) => {
  if (e.key === 'Escape') { if (tour.running()) tour.stop(); else if (help.isOpen()) help.close(); else { stopAll(); renderPanel(); } return; }
  if (typing(e.target) || tour.running()) return;
  const mod = e.metaKey || e.ctrlKey;
  if (mod && (e.key === 'z' || e.key === 'Z')) { e.preventDefault(); if (e.shiftKey) redo(); else undo(); }
  else if (mod && (e.key === 'y' || e.key === 'Y')) { e.preventDefault(); redo(); }
  else if (mod && (e.key === 's' || e.key === 'S')) { e.preventDefault(); if (!S.proxy || S.busy) return; if (S.link && S.linkMesh && S.link.status === 'linked') backToRendre(); else sendGLB(); }
  else if (mod || e.altKey) return;
  else if (e.key === '?') { e.preventDefault(); help.toggle(STEP_SECTION[S.step - 1]); }
  else if (e.key === 'f' || e.key === 'F') { e.preventDefault(); viewer.frame(); }
  else if ((e.key === 'Delete' || e.key === 'Backspace') && S.proxy) {
    if (S.step === 5 && stageUI.removeSelected()) e.preventDefault();
    else if (S.playing) { e.preventDefault(); removeClip(S.playing.clip); }
  } else if (e.key === ' ' && S.step === 6 && (e.target === document.body || e.target === canvas)) { e.preventDefault(); playVerb(); }
});

// A read-only view for gates.
window.__wr = {
  view: () => viewer.getView(), tour: (opts) => { showInspector(true); return tour.start(opts); }, tourRunning: () => tour.running(), help: { open: (id) => help.open(id), close: () => help.close(), isOpen: () => help.isOpen() }, session: () => JSON.parse(JSON.stringify(serializeSession(S, S.clips, { verb: S.verb, params: S.params, where: S.where }, VERSION))), stageCmd: (c, ...a) => stageUI[c](...a), clipSum: () => S.clips.map(c => [c.name, c.frames.reduce((t, f) => t + f.reduce((a, b) => a + b, 0), 0)]), moveFlex: (i, p) => { S.read.flexLines[i].point = p.slice(); S.read.flexLines[i].guessed = false; viewer.moveFlex(i, p); }, feelOf: (i) => S.feels[S.read.regions[i].id] && S.feels[S.read.regions[i].id].name, linkInfo: () => S.link ? { status: S.link.status, parts: S.link.parts && S.link.parts.map(p => p.partId), ack: S.link.ack, sent: S.link.sent, pill: $('linkPill').textContent } : null, info: () => ({ version: VERSION, busy: S.busy, limits: LIM, big: S.big ? { tris: S.big.tris, verdict: S.big.verdict } : null, lighter: S.lighter || null, triangles: S.mesh ? S.mesh.indices.length / 3 : 0, sizeM: S.mesh ? [0, 1, 2].map(k => S.mesh.bbox.max[k] - S.mesh.bbox.min[k]) : null, step: S.step, loaded: !!S.mesh, regions: S.read ? S.read.regions.map(r => r.kind) : [], flex: S.read ? S.read.flexLines.map(l => l.point.slice()) : [], clips: S.clips.map(c => [c.name, c.frames.length]), held: S.held ? heldIdx().length : 0, playing: !!S.playing, exported: S.exported, vertices: S.mesh ? S.mesh.positions.length / 3 : 0, live: S.live ? { grab: !!S.live.grab, settle: S.live.settle } : null, dispMax: S.live ? maxDisp(S.live.sim.x) : 0, stage: { ground: S.stage.ground, parts: S.stage.parts.map(p => p.kind), things: S.stage.things.length, run: S.stage.run ? { frames: S.stage.run.frames[0].length, things: S.stage.run.specs.map(x => x.name), world: viewer.hasWorld(), drift: stageUI.drift() } : null, world: viewer.hasWorld() }, saved: S.stageSaved || null, undo: [hist.past.length, hist.future.length], dragMode: S.dragMode, inspector: !$('inspector').hidden }), project: (p) => viewer.project(p), size: () => viewer.size, undo: () => undo(), redo: () => redo(), loadOBJText: (text, name) => loadMesh(loadOBJ(text), name || 'obj'),
};
function maxDisp(x) { let m = 0; const n = S.proxy.nodes; for (let i = 0; i < x.length; i++) m = Math.max(m, Math.abs(x[i] - n[i])); return m; }

$('ver').textContent = VERSION;
renderNav();
updateUndo();
renderStrip();
goStep(1);
{ const id = linkIdFromHash(location.hash); if (id) startLink(id); }
