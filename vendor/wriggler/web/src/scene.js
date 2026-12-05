// A stage scene as plain data (see STAGE.md): things with placements and velocities, stage parts, a ground. Building a
// world from it, running it, and writing the results is shared by tools/run_stage.mjs, the gates and the app.
import { loadGLB } from './mesh.js';
import { builtinMesh, placeMesh, groundMesh } from './stage.js';
import { placeThing, prepareThing, thingThickness, buildColliders, createWorld, simulate } from './world.js';
import { exportSceneGLB, exportStageGLB } from './export.js';

const SURFACE_COLOR = { hard: [0.62, 0.62, 0.65, 1], wood: [0.62, 0.44, 0.28, 1], mat: [0.28, 0.42, 0.62, 1], foam: [0.88, 0.78, 0.36, 1] };

/**
 * buildScene(scene, readFile) -> { world, parts, specs, thinWarnings, duration, fps }
 * `readFile(name)` returns the ArrayBuffer of a GLB named in the scene (next to the scene file).
 */
function buildScene(scene, readFile) {
  const duration = scene.duration ?? 4, fps = scene.fps ?? 30;
  const specs = (scene.things || []).map((t) => {
    const mesh = placeThing(loadGLB(readFile(t.glb)), t.at || [0, 0, 0]);
    return { ...prepareThing({ name: t.name, mesh, feel: t.feel || null }), velocity: t.velocity || null, spin: t.spin || null };
  });
  const thickness = specs.length ? Math.min(...specs.map(thingThickness)) : 0.05;
  const parts = (scene.stage || []).map((s) => {
    const src = s.glb ? loadGLB(readFile(s.glb)) : builtinMesh(s.builtin.kind, s.builtin.size, s.builtin.angleDeg);
    const m = placeMesh(src, s.at || [0, 0, 0], s.rotYDeg || 0);
    return { name: s.name, positions: m.positions, indices: m.indices, surface: s.surface || 'hard', color: SURFACE_COLOR[s.surface] || SURFACE_COLOR.hard };
  });
  const ground = scene.ground ? { y: scene.ground.y ?? 0, surface: scene.ground.surface || 'hard' } : null;
  const colliders = buildColliders(parts, ground, thickness);
  const thinWarnings = colliders.filter((c) => c.kind === 'mesh' && c.thin).map((c) => c.name);
  const world = createWorld({ things: specs, colliders });
  return { world, parts, specs, ground, thinWarnings, duration, fps };
}

/** The stage meshes exactly as collided, plus the ground as a 40 m square. */
export function stageFile(parts, ground, version) {
  const list = parts.slice();
  if (ground) { const g = groundMesh(ground.y, 40); list.push({ name: 'ground', positions: g.positions, indices: g.indices, color: SURFACE_COLOR[ground.surface] || SURFACE_COLOR.hard }); }
  return exportStageGLB(list, { version });
}

/** Runs a scene: { glb, stage, report } where report is the per-scene JSON of STAGE.md without `scene` and `deterministic`. */
export function runScene(scene, readFile, version) {
  const sc = buildScene(scene, readFile);
  const res = simulate(sc.world, { duration: sc.duration, fps: sc.fps });
  const things = sc.specs.map((s, k) => ({ name: s.name, mesh: s.mesh, proxy: s.proxy, frames: res.frames[k] }));
  const glb = things.length ? exportSceneGLB(things, { fps: sc.fps, name: 'scene', version }) : null;
  return {
    glb, stage: stageFile(sc.parts, sc.ground, version),
    report: {
      ms: Math.round(res.ms), frames: res.frames.length ? res.frames[0].length : 0, nan: res.nan, thinWarnings: sc.thinWarnings,
      things: res.perThing, substepsMax: res.substepsMax, substepsAvg: Math.round(res.substepsAvg * 10) / 10, substepCapFrames: res.capped,
    },
  };
}
