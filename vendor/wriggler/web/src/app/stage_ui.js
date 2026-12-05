// The Stage step and the Drop and Throw runs. The stage is parts (built-in shapes or a loaded GLB), a ground, and one or
// more soft things placed on it. State lives in S.stage; the viewer shows it in world mode. A run simulates every thing
// on one clock (src/world.js) and the preview plays the frames; Send writes them as one GLB.
import { loadGLB } from '../mesh.js';
import { deform } from '../core.js';
import { builtinMesh, placeMesh, BUILTINS, SURFACES } from '../stage.js';
import { createWorld, startRun, thingFromSession, thingThickness, buildColliders } from '../world.js';
import { exportSceneGLB } from '../export.js';
import { stageFile } from '../scene.js';
import { VERSION } from '../version.js';
import { h } from './dom.js';
import { BUILTIN_TIPS, SURFACE_TIPS } from './words.js';

const SESSION_KEYS = ['name', 'mesh', 'grid', 'read', 'proxy', 'feels', 'feelUser', 'held', 'floorOn', 'flexAll', 'clips', 'vertexRegion', 'params', 'verb', 'where', 'dragN', 'exported', 'note', 'linkMesh'];
const SURFACE_RGB = { hard: [0.78, 0.74, 0.9], wood: [0.84, 0.52, 0.3], mat: [0.0, 0.55, 0.62], foam: [1, 0.82, 0.25] };
const THING_RGB = [[1, 0.243, 0.541], [0, 0.722, 0.784], [1, 0.478, 0.102], [0.557, 0.89, 0.631]];
const DEFAULT_SIZE = { box: [0.3, 0.2, 0.3], plate: [0.5, 0.004, 0.5], step: [0.4, 0.1, 0.4], ramp: [0.6, 0.2, 0.4], bowl: [0.4, 0.15, 0.4], hemisphere: [0.4, 0.15, 0.4] };
const cm = (v) => +(v * 100).toFixed(1);

export function freshStage(prev) {
  return { ground: prev ? { ...prev.ground } : { on: true, surface: 'hard' }, parts: prev ? prev.parts : [], things: [], active: null, sel: null, run: null, nextId: prev ? prev.nextId : 1, adding: false, throwSpeed: 3, aimArmed: false };
}

export function createStageUI(env) {
  const { S, viewer, hint, tick, renderPanel, goStep, commit } = env;
  let drag = null;

  const stash = () => { const o = {}; for (const k of SESSION_KEYS) o[k] = S[k]; return o; };
  const sessOf = (e) => (e.id === S.stage.active ? S : e.sess);
  const uniqueNames = () => { const seen = new Map(); return S.stage.things.map((e) => { const base = sessOf(e).name || 'thing'; const n = (seen.get(base) || 0) + 1; seen.set(base, n); return n === 1 ? base : `${base} ${n}`; }); };
  const groundY = () => (S.stage.ground.on ? 0 : -0.0);
  const partMesh = (p) => {
    if (p.kind === 'file') return p.mesh;
    return builtinMesh(p.kind, p.size, p.angleDeg);
  };
  const extent = (m) => { const mn = [1e9, 1e9, 1e9], mx = [-1e9, -1e9, -1e9]; for (let i = 0; i < m.positions.length; i += 3) for (let a = 0; a < 3; a++) { mn[a] = Math.min(mn[a], m.positions[i + a]); mx[a] = Math.max(mx[a], m.positions[i + a]); } return mx.map((v, a) => v - mn[a]); };
  const placedPart = (p) => {
    const base = partMesh(p), ext = extent(base);
    return placeMesh(base, [p.x, groundY() + ext[1] / 2 + p.lift, p.z], p.rotY);
  };
  const thingShift = (e) => {
    const s = sessOf(e), mn = s.mesh.bbox.min, mx = s.mesh.bbox.max;
    const half = (mx[1] - mn[1]) / 2;
    return [e.x - (mn[0] + mx[0]) / 2, groundY() + half + e.lift - (mn[1] + mx[1]) / 2, e.z - (mn[2] + mx[2]) / 2];
  };

  // ---- the session list
  function onLoaded(adding) {
    const st = S.stage = freshStage(S.stage);
    const e = { id: st.nextId++, sess: null, x: 0, z: 0, lift: 0.1 };
    if (adding && S.stageKeep) {
      st.things = S.stageKeep.things.slice(); st.nextId = S.stageKeep.nextId + 1; e.id = st.nextId - 1;
      const n = st.things.length; e.x = 0.25 * n; e.z = 0.1 * n;
    }
    st.things.push(e); st.active = e.id; S.stageKeep = null;
  }
  function addThing() {
    const st = S.stage, cur = st.things.find((e) => e.id === st.active);
    if (cur) cur.sess = stash();
    S.stageKeep = { things: st.things.slice(), nextId: st.nextId };
    st.active = null; st.adding = true;
    hint('Load another soft thing. It joins the stage when it is read.');
    goStep(1);
  }
  function edit(id) {
    const st = S.stage;
    if (id === st.active) return;
    const cur = st.things.find((e) => e.id === st.active), next = st.things.find((e) => e.id === id);
    if (!next || !next.sess) return;
    if (cur) cur.sess = stash();
    Object.assign(S, next.sess); next.sess = null; st.active = id; S.live = null;
    env.clearHistory();
    env.showSession();
    goStep(2);
  }
  function removeThing(id) {
    const st = S.stage;
    if (st.things.length < 2 || id === st.active) return;
    commit();
    st.things = st.things.filter((e) => e.id !== id); st.run = null;
    renderPanel(); refreshWorld();
  }

  // ---- the world view
  function worldSpec() {
    const st = S.stage;
    const parts = st.parts.map((p, i) => { const m = placedPart(p); return { positions: m.positions, indices: m.indices, color: SURFACE_RGB[p.surface], selected: st.sel && st.sel.kind === 'part' && st.sel.i === i }; });
    const things = st.things.map((e, i) => {
      const s = sessOf(e), d = thingShift(e), pos = Float32Array.from(s.mesh.positions);
      for (let k = 0; k < pos.length; k += 3) { pos[k] += d[0]; pos[k + 1] += d[1]; pos[k + 2] += d[2]; }
      return { positions: pos, indices: s.mesh.indices, color: THING_RGB[i % THING_RGB.length], selected: st.sel && st.sel.kind === 'thing' && st.sel.i === i };
    });
    return { ground: st.ground.on ? { y: 0, color: SURFACE_RGB[st.ground.surface] } : null, parts, things };
  }
  function refreshWorld(frame) {
    viewer.setWorld(worldSpec());
    if (frame) viewer.frameWorld();
  }
  function enter() { S.stage.run = null; refreshWorld(true); }
  function leave() { if (viewer.hasWorld()) viewer.clearWorld(); drag = null; S.stage.aimArmed = false; }
  // the last frame of a finished run, shown when the Move step is entered again
  function showRun() {
    const r = S.stage.run;
    if (!r || viewer.hasWorld()) return;
    refreshWorld(true);
    r.specs.forEach((spec, k) => viewer.updateThing(k, deform(spec.proxy, r.frames[k][r.frames[k].length - 1], r.buf[k])));
  }

  // ---- placement by dragging on the ground
  function pointerDown(e) {
    const st = S.stage;
    if (S.step === 5) {
      const hit = viewer.pickWorld(e.clientX, e.clientY);
      if (!hit) return false;
      st.sel = { kind: hit.kind, i: hit.index };
      const gp = viewer.groundPoint(e.clientX, e.clientY, groundY());
      const it = hit.kind === 'part' ? st.parts[hit.index] : st.things[hit.index];
      if (gp) { commit(); drag = { kind: 'place', it, dx: it.x - gp[0], dz: it.z - gp[2] }; }
      renderPanel(); refreshWorld();
      return true;
    }
    if (S.step === 6 && st.aimArmed) {
      const act = st.things.findIndex((x) => x.id === st.active);
      const gp = viewer.groundPoint(e.clientX, e.clientY, groundY());
      if (act < 0 || !gp) return false;
      drag = { kind: 'aim', gp };
      return true;
    }
    return false;
  }
  function pointerMove(e) {
    if (!drag) return false;
    if (drag.kind === 'place') {
      const gp = viewer.groundPoint(e.clientX, e.clientY, groundY());
      if (gp) { drag.it.x = gp[0] + drag.dx; drag.it.z = gp[2] + drag.dz; drag.moved = true; refreshWorld(); }
    } else drag.to = viewer.groundPoint(e.clientX, e.clientY, groundY());
    return true;
  }
  async function pointerUp() {
    if (!drag) return false;
    const d = drag; drag = null;
    if (d.kind === 'place') { renderPanel(); return true; }
    const st = S.stage;
    st.aimArmed = false;
    if (d.to) {
      const e = st.things.find((x) => x.id === st.active), at = [e.x, 0, e.z];
      let v = [d.to[0] - at[0], 0, d.to[2] - at[2]];
      const l = Math.hypot(v[0], v[2]);
      if (l > 1e-3) v = [v[0] / l, 0, v[2] / l]; else v = [1, 0, 0];
      await run({ velocity: [v[0] * st.throwSpeed, 0.35 * st.throwSpeed, v[2] * st.throwSpeed] });
    } else renderPanel();
    return true;
  }

  // ---- a run
  let cancel = false;
  async function run({ velocity } = {}) {
    const st = S.stage;
    if (!S.proxy || env.busyNow()) return;
    cancel = false;
    st.run = null;
    await env.busy('Simulating the stage', async () => {
      const names = uniqueNames();
      const specs = st.things.map((e, i) => {
        const spec = thingFromSession(sessOf(e), names[i], thingShift(e));
        if (velocity && e.id === st.active) spec.velocity = velocity;
        return spec;
      });
      const th = Math.min(...specs.map(thingThickness));
      const parts = st.parts.map((p, i) => { const m = placedPart(p); return { name: p.name || p.kind + (i + 1), positions: m.positions, indices: m.indices, surface: p.surface, color: [...SURFACE_RGB[p.surface], 1] }; });
      const ground = st.ground.on ? { y: 0, surface: st.ground.surface } : null;
      const world = createWorld({ things: specs, colliders: buildColliders(parts, ground, th) });
      const r = startRun(world, { duration: 3, fps: 30 });
      let last = performance.now();
      while (!r.done() && !cancel) {
        r.advance(1);
        if (performance.now() - last > 80) { env.busyText(`Simulating the stage: ${r.frames[0].length} of ${r.total}`); await tick(); last = performance.now(); }
      }
      if (cancel) { hint('Simulation stopped.'); return; }
      const res = r.result();
      st.run = { specs, frames: r.frames, fps: 30, parts, ground, result: res, t0: performance.now(), playing: true, buf: specs.map((s) => new Float32Array(s.mesh.positions.length)) };
      st.sel = null;
    });
    if (st.run) { refreshWorld(true); hint(`Played ${st.run.frames[0].length} frames of ${st.run.specs.length} thing${st.run.specs.length === 1 ? '' : 's'} on one clock.`); }
    renderPanel();
  }
  function stopRun() { cancel = true; const r = S.stage.run; if (r) r.playing = false; }
  function previewTick(now) {
    const r = S.stage && S.stage.run;
    if (!r || !r.playing || !viewer.hasWorld()) return;
    const F = r.frames[0].length;
    let f = ((now - r.t0) / 1000) * r.fps;
    if (f >= F - 1) { f = F - 1; r.playing = false; }
    const i = Math.floor(f), j = Math.min(F - 1, i + 1), a = f - i;
    r.specs.forEach((spec, k) => {
      const A = r.frames[k][i], B = r.frames[k][j], mix = r.mix && r.mix[k] ? r.mix[k] : ((r.mix = r.mix || [])[k] = new Float32Array(A.length));
      for (let n = 0; n < A.length; n++) mix[n] = A[n] + (B[n] - A[n]) * a;
      viewer.updateThing(k, deform(spec.proxy, mix, r.buf[k]));
    });
  }
  // how far each thing's middle moved over the run, in metres [dx, dy, dz]
  function drift() {
    const r = S.stage.run;
    if (!r) return [];
    return r.frames.map((fr) => { const a = fr[0], b = fr[fr.length - 1], n = a.length / 3, d = [0, 0, 0]; for (let i = 0; i < n; i++) for (let k = 0; k < 3; k++) d[k] += (b[3 * i + k] - a[3 * i + k]) / n; return d; });
  }
  function replay() { const r = S.stage.run; if (!r) return; r.t0 = performance.now(); r.playing = true; showRun(); }

  // ---- files
  function sceneGLB() {
    const r = S.stage.run;
    if (!r) return null;
    return exportSceneGLB(r.specs.map((s, k) => ({ name: s.name, mesh: s.mesh, proxy: s.proxy, frames: r.frames[k] })), { fps: r.fps, name: 'scene', version: VERSION });
  }
  function stageGLB() {
    const r = S.stage.run;
    return r ? stageFile(r.parts, r.ground, VERSION) : null;
  }

  // ---- panels
  const num = (label, value, tip, onset, step = 1) => {
    const inp = h('input', { class: 'num', type: 'number', step, value, 'aria-label': label, title: tip });
    inp.addEventListener('change', () => { const v = parseFloat(inp.value); if (Number.isFinite(v)) { commit(); onset(v); } });
    return h('label', {}, label, inp);
  };
  const surfaceRow = (cur, onpick, label) => h('div', { class: 'seg', role: 'group', 'aria-label': label }, Object.keys(SURFACES).map((n) => h('button', { 'aria-pressed': n === cur, 'data-surface': n, title: SURFACE_TIPS[n], onclick: () => { commit(); onpick(n); } }, n)));
  function addPart(kind, mesh, name) {
    commit();
    const st = S.stage, n = st.parts.length;
    const size = DEFAULT_SIZE[kind] ? DEFAULT_SIZE[kind].slice() : null;
    st.parts.push({ id: st.nextId++, name: name || kind, kind, size, angleDeg: kind === 'ramp' ? 18 : 0, x: 0.35 * (n + 1), z: 0, lift: 0, rotY: 0, surface: 'hard', mesh });
    st.sel = { kind: 'part', i: n }; st.run = null;
    renderPanel(); refreshWorld();
  }
  async function loadPartFile(file) {
    try { const m = loadGLB(await file.arrayBuffer()); addPart('file', { positions: m.positions, indices: m.indices }, file.name.replace(/\.[^.]+$/, '')); }
    catch (e) { hint('Could not read that stage file: ' + (e && e.message || e)); }
  }
  function panelStage(panel) {
    const st = S.stage;
    const input = h('input', { type: 'file', accept: '.glb,.gltf', hidden: true, id: 'stageFile' });
    input.addEventListener('change', () => input.files[0] && loadPartFile(input.files[0]));
    const edit1 = () => { st.run = null; renderPanel(); refreshWorld(); };
    const ground = h('section', {}, h('h2', {}, 'Ground'),
      h('div', { class: 'row' }, h('div', { class: 'seg', role: 'group', 'aria-label': 'Ground' }, [['on', 'On', 'A flat ground at height zero'], ['off', 'Off', 'No ground; things fall until they land on a part']].map(([v, t, tip]) => h('button', { 'aria-pressed': (v === 'on') === st.ground.on, 'data-ground': v, title: tip, onclick: () => { commit(); st.ground.on = v === 'on'; edit1(); } }, t)))),
      st.ground.on ? h('div', { class: 'row' }, surfaceRow(st.ground.surface, (n) => { st.ground.surface = n; edit1(); }, 'Ground surface')) : null);
    const add = h('section', {}, h('h2', {}, 'Add a stage part'),
      h('div', { class: 'row' }, BUILTINS.map((k) => h('button', { class: 'btn', 'data-builtin': k, title: BUILTIN_TIPS[k], onclick: () => addPart(k) }, k)),
        h('button', { class: 'btn', title: 'Load a GLB as a rigid stage part', onclick: () => input.click() }, 'Load a file')), input);
    const parts = h('section', {}, h('h2', {}, 'Stage parts'));
    st.parts.forEach((p, i) => {
      const on = st.sel && st.sel.kind === 'part' && st.sel.i === i;
      const row = h('div', { class: 'reg' }, h('div', { class: 'top2' },
        h('button', { class: 'btn', 'data-part': i, 'aria-pressed': on, title: 'Select this part to edit it', onclick: () => { st.sel = { kind: 'part', i }; renderPanel(); refreshWorld(); } }, `${i + 1} ${p.name}`),
        h('button', { class: 'btn small', 'aria-label': `Remove part ${i + 1}`, title: 'Remove this part', onclick: () => { commit(); st.parts.splice(i, 1); st.sel = null; edit1(); } }, 'Remove')));
      if (on) {
        const f = h('div', { class: 'adv' },
          num('X cm', cm(p.x), 'Position along the ground, left to right', (v) => { p.x = v / 100; edit1(); }),
          num('Z cm', cm(p.z), 'Position along the ground, front to back', (v) => { p.z = v / 100; edit1(); }),
          num('Lift cm', cm(p.lift), 'Height of the part above the ground', (v) => { p.lift = Math.max(0, v) / 100; edit1(); }),
          num('Turn deg', p.rotY, 'Turn about the vertical axis', (v) => { p.rotY = v; edit1(); }, 5));
        if (p.size) ['Wide', 'High', 'Deep'].forEach((lab, a) => f.append(num(`${lab} cm`, cm(p.size[a]), `Size of the part along this axis`, (v) => { p.size[a] = Math.max(0.2, v) / 100; edit1(); })));
        if (p.kind === 'ramp') f.append(num('Slope deg', p.angleDeg, 'Slope of the ramp; 0 uses the height', (v) => { p.angleDeg = Math.min(70, Math.max(0, v)); edit1(); }, 1));
        row.append(f, h('div', { class: 'row' }, surfaceRow(p.surface, (n) => { p.surface = n; edit1(); }, 'Part surface')));
      }
      parts.append(row);
    });
    const names = uniqueNames();
    const things = h('section', {}, h('h2', {}, 'Soft things'));
    st.things.forEach((e, i) => {
      const on = st.sel && st.sel.kind === 'thing' && st.sel.i === i, isActive = e.id === st.active;
      const row = h('div', { class: 'reg' }, h('div', { class: 'top2' },
        h('button', { class: 'btn', 'data-thing': i, 'aria-pressed': on, title: 'Select this thing to place it', onclick: () => { st.sel = { kind: 'thing', i }; renderPanel(); refreshWorld(); } }, `${i + 1} ${names[i]}`),
        isActive ? h('span', { class: 'small' }, 'being edited') : h('button', { class: 'btn small', 'data-edit': i, title: 'Edit this thing\'s read, holds and Feel', onclick: () => edit(e.id) }, 'Edit'),
        st.things.length > 1 && !isActive ? h('button', { class: 'btn small', 'aria-label': `Remove thing ${i + 1}`, title: 'Remove this soft thing from the stage', onclick: () => removeThing(e.id) }, 'Remove') : null));
      if (on) row.append(h('div', { class: 'adv' },
        num('X cm', cm(e.x), 'Position along the ground, left to right', (v) => { e.x = v / 100; edit1(); }),
        num('Z cm', cm(e.z), 'Position along the ground, front to back', (v) => { e.z = v / 100; edit1(); }),
        num('Lift cm', cm(e.lift), 'Height of its underside above the surface', (v) => { e.lift = Math.max(0, v) / 100; edit1(); })));
      things.append(row);
    });
    things.append(h('div', { class: 'row' }, h('button', { class: 'btn', id: 'addThing', title: 'Load another soft thing onto this stage', onclick: addThing }, 'Add a soft thing')));
    panel.append(ground, add, parts, things);
  }

  // The Drop and Throw controls shown in the Move panel.
  function dropPanel() {
    const st = S.stage, r = st.run;
    const speed = h('input', { type: 'range', min: 0.5, max: 12, step: 0.1, value: st.throwSpeed, 'aria-label': 'Throw speed', title: `Speed of the throw in metres per second (${st.throwSpeed.toFixed(1)})` });
    const out = h('output', { class: 'numbox' }, st.throwSpeed.toFixed(1) + ' m/s');
    speed.addEventListener('input', () => { st.throwSpeed = +speed.value; out.textContent = st.throwSpeed.toFixed(1) + ' m/s'; speed.title = `Speed of the throw in metres per second (${st.throwSpeed.toFixed(1)})`; });
    return h('section', {}, h('h2', {}, 'Drop and throw'),
      h('p', { class: 'small' }, 'Runs every thing on the stage together for 3 seconds.'),
      h('div', { class: 'field' }, h('label', {}, 'Throw speed'), speed, out),
      h('div', { class: 'row' },
        h('button', { class: 'btn', id: 'dropBtn', title: 'Let go of every thing where the Stage step placed it', onclick: () => run() }, 'Drop'),
        h('button', { class: 'btn', id: 'throwBtn', 'aria-pressed': st.aimArmed, title: 'Arm, then drag on the ground to aim and release', onclick: () => { st.aimArmed = !st.aimArmed; if (st.aimArmed) { if (!viewer.hasWorld()) refreshWorld(true); hint('Drag on the ground to aim. Release to throw.'); } renderPanel(); } }, 'Throw'),
        r ? h('button', { class: 'btn', id: 'replayBtn', title: 'Play the last run again', onclick: replay }, 'Replay') : null,
        r ? h('button', { class: 'btn', id: 'doneRunBtn', title: 'Hide the run and go back to the single thing', onclick: () => { st.run = null; leave(); showSessionBack(); renderPanel(); } }, 'Clear run') : null),
      r ? h('p', { class: 'note', id: 'runNote' }, `${r.frames[0].length} frames, ${r.specs.length} thing${r.specs.length === 1 ? '' : 's'}, computed in ${(r.result.ms / 1000).toFixed(1)} s.`) : null);
  }
  function showSessionBack() { env.showSession(); }

  // after an undo: redraw the stage if it is showing
  function refresh() { if (S.step === 5 && viewer.hasWorld()) refreshWorld(); }
  // the Delete key in the Stage step: the selected part, or a selected thing that is not being edited
  function removeSelected() {
    const st = S.stage, sel = st.sel;
    if (!sel) return false;
    if (sel.kind === 'part' && st.parts[sel.i]) { commit(); st.parts.splice(sel.i, 1); st.sel = null; st.run = null; renderPanel(); refreshWorld(); return true; }
    const e = sel.kind === 'thing' && st.things[sel.i];
    if (e && e.id !== st.active && st.things.length > 1) { st.sel = null; removeThing(e.id); return true; }
    return false;
  }

  return { onLoaded, enter, leave, showRun, panelStage, dropPanel, pointerDown, pointerMove, pointerUp, previewTick, stopRun, sceneGLB, stageGLB, replay, edit, drift, refresh, removeSelected, loadPartFile };
}
