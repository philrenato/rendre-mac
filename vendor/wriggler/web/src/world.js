// A world of soft things on a static stage, one shared clock.
//
// Every thing is its own XPBD body (src/solve.js). Each substep all bodies predict and solve their own constraints,
// then contact is resolved across the whole world, then velocities are taken from the positions:
//  - stage contact: contact particles are every proxy node plus a few hundred samples on the render mesh. A sample is
//    a point on a render triangle, so it follows the visible surface exactly; its correction goes to the (up to 12)
//    proxy nodes that carry it, by weights, so a coarse proxy cannot let the visible skin sink into a bumpy stage.
//    Each particle is tested against the stage part's exact signed distance (src/sdf.js) and, when it moved far enough
//    to cross a thin part, against the swept segment.
//  - soft against soft: a sample of one body is located in the other body's current tets; its rest-space position is
//    looked up in the other body's rest distance field; a negative value is a penetration whose depth and direction
//    are carried back through the tet's deformation (normal = F^-T n_rest). Both bodies are corrected by their inverse
//    masses, so two soft things push each other by their own shapes and weights with no gap between them.
//  - friction: Coulomb per contact from that contact's own normal correction; mu = sqrt(grip * surface) (or sqrt of
//    both grips between two things).
//  - rebound: contacts are inelastic at the particle level and the body squashes and recoils on its own; the speed it
//    leaves a surface with is set from the Feel's `rebound` (times the surface factor), so a ball of each Feel stop
//    reaches its target on a hard surface at any proxy size.
//  - substeps follow the fastest particle so none moves more than half a stage cell per substep (cap 64).
// Positions of a frame are world positions, so travel is part of the clip.
import { voxelize, readForm } from './read.js';
import { buildProxy } from './proxy.js';
import { createSim } from './solve.js';
import { FEELS, defaultFeel, GRAVITY } from './feel.js';
import { buildSDF, sdfQuery, segmentHit } from './sdf.js';
import { makeCollider, makeGround } from './stage.js';

const MAX_SUBSTEPS = 64, MIN_SUBSTEPS = 8, STEP_RATE = 60;
const SAMPLES = 520, EXTREMES = 96, VERTEX_PARTICLES = 3000, MAX_SAMPLES = 2400;
const SETTLE_DAMPING = 25; // 1/s: a floor under every Feel's damping, so a body that has stopped moving stops vibrating
const REF_SIZE = 0.12; // bounding-box diagonal of the 7 cm reference ball
const DENSITY = 1000; // kg per m^3 at density 1

/** A mesh shifted so the middle of its bounding box sits at `at`. */
export function placeThing(mesh, at) {
  const mn = mesh.bbox.min, mx = mesh.bbox.max;
  const d = [at[0] - (mn[0] + mx[0]) / 2, at[1] - (mn[1] + mx[1]) / 2, at[2] - (mn[2] + mx[2]) / 2];
  const positions = Float32Array.from(mesh.positions);
  for (let i = 0; i < positions.length; i += 3) { positions[i] += d[0]; positions[i + 1] += d[1]; positions[i + 2] += d[2]; }
  return { ...mesh, positions, bbox: { min: mn.map((v, k) => v + d[k]), max: mx.map((v, k) => v + d[k]) } };
}

/** Reads a (placed) mesh into a body spec: grid, read, proxy, one feel per region. */
export function prepareThing({ name, mesh, feel, target = 900 }) {
  const grid = voxelize(mesh), read = readForm(mesh, grid);
  const proxy = buildProxy(mesh, grid, read, { target });
  const feels = [];
  for (const r of read.regions) feels[r.id] = feel && typeof feel === 'object' ? feel : feel && FEELS[feel] ? FEELS[feel] : defaultFeel(r.kind, r);
  return { name, mesh, grid, read, proxy, feels };
}

/** The thinnest thing thickness that matters for the stage cell: smallest thickness of a region holding >= 8% of the cells. */
export function thingThickness(spec) {
  const regs = spec.read.regions;
  let total = 0;
  for (const r of regs) total += r.cells.length;
  let t = Infinity;
  for (const r of regs) if (r.cells.length >= 0.08 * total && r.thickness > 0) t = Math.min(t, r.thickness);
  if (!Number.isFinite(t)) for (const r of regs) if (r.thickness > 0) t = Math.min(t, r.thickness);
  const b = spec.mesh.bbox, diag = Math.hypot(b.max[0] - b.min[0], b.max[1] - b.min[1], b.max[2] - b.min[2]);
  return Math.max(Number.isFinite(t) ? t : diag / 10, diag / 200);
}

// ---------------------------------------------------------------------------------------------------------------
// Contact particles
// ---------------------------------------------------------------------------------------------------------------
const GOLD1 = 0.7548776662466927, GOLD2 = 0.5698402909980532;
const fract = (v) => v - Math.floor(v);

function buildParticles(spec, rest) {
  const { mesh, proxy } = spec;
  const N = proxy.nodes.length / 3, P = mesh.positions, I = mesh.indices, T = I.length / 3;
  const { tet, w } = proxy.embed, tets = proxy.tets;
  const area = new Float64Array(T);
  let total = 0;
  for (let t = 0; t < T; t++) {
    const a = I[3 * t] * 3, b = I[3 * t + 1] * 3, c = I[3 * t + 2] * 3;
    const ux = P[b] - P[a], uy = P[b + 1] - P[a + 1], uz = P[b + 2] - P[a + 2], vx = P[c] - P[a], vy = P[c + 1] - P[a + 1], vz = P[c + 2] - P[a + 2];
    area[t] = 0.5 * Math.hypot(uy * vz - uz * vy, uz * vx - ux * vz, ux * vy - uy * vx);
    total += area[t];
  }
  const cum = new Float64Array(T);
  let run = 0;
  for (let t = 0; t < T; t++) { run += area[t]; cum[t] = run; }
  // extremal vertices along fixed directions: corners and edges are where a skin first meets a stage
  const dirs = [[1, 0, 0], [-1, 0, 0], [0, 1, 0], [0, -1, 0], [0, 0, 1], [0, 0, -1]];
  for (let k = 0; k < EXTREMES - 6; k++) {
    const yy = 1 - 2 * (k + 0.5) / (EXTREMES - 6), r = Math.sqrt(1 - yy * yy), th = k * 2.399963229728653;
    dirs.push([r * Math.cos(th), yy, r * Math.sin(th)]);
  }
  const extremeV = [];
  const V = P.length / 3;
  for (const d of dirs) {
    let best = -Infinity, bv = -1;
    for (let v = 0; v < V; v++) { const s = P[3 * v] * d[0] + P[3 * v + 1] * d[1] + P[3 * v + 2] * d[2]; if (s > best) { best = s; bv = v; } }
    if (bv >= 0 && !extremeV.includes(bv)) extremeV.push(bv);
  }
  // the render mesh's own vertices (all of them up to a cap): what is drawn is what is tested
  const stride = Math.max(1, Math.ceil(V / VERTEX_PARTICLES));
  const vertexP = [];
  for (let v = 0; v < V; v += stride) if (!extremeV.includes(v)) vertexP.push(v);
  // area samples: dense enough that thin forms are covered at a third of their thickness
  const thick = Math.max(spec.proxy.cell * 2, 1e-4);
  const nSamples = T > 0 ? Math.min(MAX_SAMPLES, Math.max(Math.max(150, SAMPLES - vertexP.length), Math.ceil(total / ((thick / 3) * (thick / 3))))) : 0;
  const n = N + extremeV.length + vertexP.length + nSamples;
  const idx = new Int32Array(n * 12), cf = new Float32Array(n * 12), cnt = new Uint8Array(n), rad = new Float32Array(n);
  const isSample = new Uint8Array(n), skip = new Uint8Array(n), near = new Uint8Array(n);
  let p = 0;
  for (let i = 0; i < N; i++, p++) { idx[p * 12] = i; cf[p * 12] = 1; cnt[p] = 1; }
  const add = (pp, node, c) => {
    for (let q = 0; q < cnt[pp]; q++) if (idx[pp * 12 + q] === node) { cf[pp * 12 + q] += c; return; }
    idx[pp * 12 + cnt[pp]] = node; cf[pp * 12 + cnt[pp]] = c; cnt[pp]++;
  };
  const addVertex = (pp, v, c) => { const tt = tet[v]; for (let q = 0; q < 4; q++) if (w[4 * v + q] !== 0) add(pp, tets[4 * tt + q], c * w[4 * v + q]); };
  for (const v of extremeV) { isSample[p] = 1; addVertex(p, v, 1); p++; }
  for (const v of vertexP) { isSample[p] = 1; addVertex(p, v, 1); p++; }
  for (let j = 0; j < nSamples; j++) {
    const target = (j + 0.5) / nSamples * total;
    let lo = 0, hi = T - 1;
    while (lo < hi) { const mid = (lo + hi) >> 1; if (cum[mid] < target) lo = mid + 1; else hi = mid; }
    let u = fract(0.5 + GOLD1 * j), v = fract(0.5 + GOLD2 * j);
    if (u + v > 1) { u = 1 - u; v = 1 - v; }
    isSample[p] = 1;
    addVertex(p, I[3 * lo], 1 - u - v); addVertex(p, I[3 * lo + 1], u); addVertex(p, I[3 * lo + 2], v);
    p++;
  }
  // a node outside the visible form may sink into a stage by its distance to the form: the form's own surface is what stops
  for (let i = 0; i < N; i++) {
    const q = [0, 0, 0, 0];
    sdfQuery(rest, proxy.nodes[3 * i], proxy.nodes[3 * i + 1], proxy.nodes[3 * i + 2], q);
    rad[i] = Math.max(0, Math.min(q[0], 2 * proxy.blockSize));
    // a node deep inside the form cannot meet a stage before the skin does
    if (q[0] < -1.5 * proxy.blockSize) skip[i] = 1;
  }
  return { count: p, idx, cf, cnt, rad, isSample, skip, near, sp: new Float32Array(3 * n) };
}

// ---------------------------------------------------------------------------------------------------------------
// Bodies
// ---------------------------------------------------------------------------------------------------------------
function makeBody(spec, colliders) {
  const { proxy } = spec;
  const N = proxy.nodes.length / 3;
  const sim = createSim(proxy, { feels: spec.feels, noFloor: true, gravity: [0, -GRAVITY, 0], substeps: MIN_SUBSTEPS, dampingFloor: SETTLE_DAMPING });
  sim.supportRadius = 0;
  sim.drag = 0.02;
  const rest = buildSDF(spec.mesh.positions, spec.mesh.indices, { h: Math.max(proxy.blockSize * 0.75, 1e-4), band: 3, maxCells: 400000 });
  const parts = buildParticles(spec, rest);
  // averages of the Feels over the body, weighted by node volume share (equal weights per node)
  let rebound = 0, grip = 0, density = 0;
  for (let i = 0; i < N; i++) { const f = sim.nodeFeel[i]; rebound += f.rebound / N; grip += f.grip / N; density += f.density / N; }
  const restVol = sim.restVolume();
  // how ball-like the form is: 1 for equal extents, 0 for a sheet or rod (flat and long forms rebound less)
  const ex = [0, 1, 2].map((a) => { let lo = Infinity, hi = -Infinity; for (let i = 0; i < N; i++) { lo = Math.min(lo, proxy.nodes[3 * i + a]); hi = Math.max(hi, proxy.nodes[3 * i + a]); } return hi - lo; });
  const compact = Math.min(1, Math.max(0, (Math.min(...ex) / Math.max(...ex, 1e-12) - 0.15) / 0.35));
  const body = {
    name: spec.name, spec, sim, proxy, rest, parts, rebound, grip, compact,
    mass: Math.max(restVol * density * DENSITY, 1e-9),
    N, restVolume: restVol,
    // one impact at a time: approach normal (weighted by approach speed), the surface it met, the body's speed along it
    touch: 0, touchBy: new Int32Array(colliders.length || 1), apCol: -1, cn: [0, 0, 0, 0], ap: [0, 0, 0, 0], apSurface: null, ep: null, free: 0,
    bb: new Float64Array(6),
    // soft-soft locator: hash of this body's tets
    hash: null,
    tmp: { q: [0, 0, 0, 0] },
  };
  body.flatStart = new Uint32Array(0);
  return body;
}

function bodyBounds(b) {
  const x = b.sim.x, bb = b.bb;
  bb[0] = bb[1] = bb[2] = Infinity; bb[3] = bb[4] = bb[5] = -Infinity;
  for (let i = 0; i < b.N; i++) for (let a = 0; a < 3; a++) { const v = x[3 * i + a]; if (v < bb[a]) bb[a] = v; if (v > bb[3 + a]) bb[3 + a] = v; }
}

// Uniform hash of a body's tets in their current positions (rebuilt each substep for bodies that are near another).
function buildHash(b) {
  const { proxy, sim } = b, tets = proxy.tets, M = tets.length / 4, x = sim.x;
  const cell = Math.max(proxy.blockSize * 0.6, 1e-5);
  const lo = [b.bb[0] - 1e-6, b.bb[1] - 1e-6, b.bb[2] - 1e-6];
  const dims = [Math.max(1, Math.ceil((b.bb[3] - lo[0]) / cell) + 1), Math.max(1, Math.ceil((b.bb[4] - lo[1]) / cell) + 1), Math.max(1, Math.ceil((b.bb[5] - lo[2]) / cell) + 1)];
  const NC = dims[0] * dims[1] * dims[2];
  const start = new Uint32Array(NC + 1);
  const range = new Int32Array(6 * M);
  for (let t = 0; t < M; t++) {
    const mn = [Infinity, Infinity, Infinity], mx = [-Infinity, -Infinity, -Infinity];
    for (let q = 0; q < 4; q++) { const n = 3 * tets[4 * t + q]; for (let a = 0; a < 3; a++) { const v = x[n + a]; if (v < mn[a]) mn[a] = v; if (v > mx[a]) mx[a] = v; } }
    for (let a = 0; a < 3; a++) { range[6 * t + a] = Math.max(0, Math.floor((mn[a] - 0.25 * cell - lo[a]) / cell)); range[6 * t + 3 + a] = Math.min(dims[a] - 1, Math.floor((mx[a] + 0.25 * cell - lo[a]) / cell)); }
    for (let k = range[6 * t + 2]; k <= range[6 * t + 5]; k++) for (let j = range[6 * t + 1]; j <= range[6 * t + 4]; j++) for (let i = range[6 * t]; i <= range[6 * t + 3]; i++) start[1 + i + dims[0] * (j + dims[1] * k)]++;
  }
  for (let c = 0; c < NC; c++) start[c + 1] += start[c];
  const list = new Uint32Array(start[NC]), fill = start.slice(0, NC);
  for (let t = 0; t < M; t++) {
    for (let k = range[6 * t + 2]; k <= range[6 * t + 5]; k++) for (let j = range[6 * t + 1]; j <= range[6 * t + 4]; j++) for (let i = range[6 * t]; i <= range[6 * t + 3]; i++) list[fill[i + dims[0] * (j + dims[1] * k)]++] = t;
  }
  b.hash = { lo, cell, dims, start, list };
}

// ---------------------------------------------------------------------------------------------------------------
// The world
// ---------------------------------------------------------------------------------------------------------------
/**
 * createWorld({ things: [spec + { velocity?, spin? }], colliders, gravity? }) -> World.
 * `colliders` are stage colliders (stage.js makeCollider / makeGround).
 */
export function createWorld({ things, colliders = [] }) {
  const bodies = things.map((t) => makeBody(t, colliders));
  things.forEach((t, k) => {
    const b = bodies[k], x = b.sim.x, v = b.sim.v, N = b.N;
    let cx = 0, cy = 0, cz = 0;
    for (let i = 0; i < N; i++) { cx += x[3 * i] / N; cy += x[3 * i + 1] / N; cz += x[3 * i + 2] / N; }
    const vel = t.velocity || [0, 0, 0], sp = t.spin || [0, 0, 0];
    for (let i = 0; i < N; i++) {
      const rx = x[3 * i] - cx, ry = x[3 * i + 1] - cy, rz = x[3 * i + 2] - cz;
      v[3 * i] = vel[0] + sp[1] * rz - sp[2] * ry;
      v[3 * i + 1] = vel[1] + sp[2] * rx - sp[0] * rz;
      v[3 * i + 2] = vel[2] + sp[0] * ry - sp[1] * rx;
    }
  });
  let hs = Infinity;
  for (const c of colliders) hs = Math.min(hs, c.h);
  for (const b of bodies) hs = Math.min(hs, 0.5 * b.proxy.blockSize);
  if (!Number.isFinite(hs)) hs = 0.02;
  // a smaller body has a shorter impact time (about the square root of its size), so it gets proportionally more substeps
  let minSize = Infinity;
  for (const b of bodies) minSize = Math.min(minSize, b.proxy.size);
  const minSub = Number.isFinite(minSize) && minSize < REF_SIZE ? Math.min(MAX_SUBSTEPS, Math.ceil(MIN_SUBSTEPS * Math.sqrt(REF_SIZE / minSize))) : MIN_SUBSTEPS;
  const impactMin = IMPACT_MIN * Math.sqrt(Math.min(1, Number.isFinite(minSize) ? minSize / REF_SIZE : 1));
  return { bodies, colliders, hs, minSub, impactMin, time: 0, stamp: 0, capped: 0, substepsMax: 0, substepsTotal: 0, steps: 0, scratch: [0, 0, 0, 0], hit: {} };
}

const pos = (b, p, X, out) => {
  const { idx, cf, cnt } = b.parts;
  let x = 0, y = 0, z = 0;
  const o = p * 12;
  for (let q = 0; q < cnt[p]; q++) { const n = 3 * idx[o + q], c = cf[o + q]; x += c * X[n]; y += c * X[n + 1]; z += c * X[n + 2]; }
  out[0] = x; out[1] = y; out[2] = z;
};

// moves particle p of body b by (dx, dy, dz): each carrying node moves by w c / sum(w c^2) of it
function shift(b, p, dx, dy, dz) {
  const { idx, cf, cnt } = b.parts, w = b.sim.w, X = b.sim.x;
  const o = p * 12;
  let ws = 0;
  for (let q = 0; q < cnt[p]; q++) ws += w[idx[o + q]] * cf[o + q] * cf[o + q];
  if (ws <= 0) return 0;
  const k = 1 / ws;
  for (let q = 0; q < cnt[p]; q++) {
    const n = idx[o + q], g = w[n] * cf[o + q] * k;
    X[3 * n] += g * dx; X[3 * n + 1] += g * dy; X[3 * n + 2] += g * dz;
  }
  return ws;
}
const P0 = [0, 0, 0], P1 = [0, 0, 0];

function stageContacts(world, b, pass) {
  const { colliders } = world;
  if (!colliders.length) return;
  const sim = b.sim, X = sim.x, PV = sim.prev, h = sim.curH;
  const parts = b.parts, q = world.scratch, hit = world.hit;
  const vThr = 6 * GRAVITY * h;
  if (pass === 0) parts.near.fill(0);
  if (pass === 0) { b.touchBy.fill(0); b.touch = 0; b.cn[0] = b.cn[1] = b.cn[2] = b.cn[3] = 0; b.ap[0] = b.ap[1] = b.ap[2] = b.ap[3] = 0; }
  for (let p = 0; p < parts.count; p++) {
    if (parts.skip[p] || (pass > 0 && !parts.near[p])) continue;
    pos(b, p, X, P1);
    const r = parts.rad[p];
    for (let ci = 0; ci < colliders.length; ci++) {
      const col = colliders[ci];
      const bb = col.bbox, m = 1e-3;
      if (P1[0] < bb.min[0] - m || P1[0] > bb.max[0] + m || P1[1] < bb.min[1] - m || P1[1] > bb.max[1] + m || P1[2] < bb.min[2] - m || P1[2] > bb.max[2] + m) {
        if (col.kind !== 'mesh' || pass > 0) continue;
        // the particle may have crossed the box in one step: the swept test below needs the previous point
        pos(b, p, PV, P0);
        if (Math.max(P0[0], P1[0]) < bb.min[0] || Math.min(P0[0], P1[0]) > bb.max[0] || Math.max(P0[1], P1[1]) < bb.min[1] || Math.min(P0[1], P1[1]) > bb.max[1] || Math.max(P0[2], P1[2]) < bb.min[2] || Math.min(P0[2], P1[2]) > bb.max[2]) continue;
      }
      if (col.kind === 'mesh') {
        pos(b, p, PV, P0);
        const dx = P1[0] - P0[0], dy = P1[1] - P0[1], dz = P1[2] - P0[2];
        const travel = Math.hypot(dx, dy, dz);
        if (travel > 0.5 * Math.max(col.thickness, 2e-4)) {
          const s = segmentHit(col.sdf, P0[0], P0[1], P0[2], P1[0], P1[1], P1[2], hit);
          if (s) {
            // stopped at the face it met, on the side it came from
            const e = 2e-5 - r;
            const tx = P0[0] + dx * s.t + s.side * s.nx * e, ty = P0[1] + dy * s.t + s.side * s.ny * e, tz = P0[2] + dz * s.t + s.side * s.nz * e;
            shift(b, p, tx - P1[0], ty - P1[1], tz - P1[2]);
            P1[0] = tx; P1[1] = ty; P1[2] = tz;
          }
        }
      }
      col.query(P1[0], P1[1], P1[2], q);
      const C = q[0] + r;
      if (pass === 0 && C < 0.5 * world.hs) parts.near[p] = 1;
      if (C >= 0) continue;
      // approach speed along the normal before the correction
      pos(b, p, PV, P0);
      const vn = ((P1[0] - P0[0]) * q[1] + (P1[1] - P0[1]) * q[2] + (P1[2] - P0[2]) * q[3]) / h;
      const d = Math.min(-C, 0.25 * world.hs);
      if (shift(b, p, q[1] * d, q[2] * d, q[3] * d) === 0) continue;
      // Coulomb friction from this contact's own correction
      const mu = Math.sqrt(b.grip * col.surface.mu);
      pos(b, p, X, P1);
      const tx = P1[0] - P0[0], ty = P1[1] - P0[1], tz = P1[2] - P0[2];
      const tn = tx * q[1] + ty * q[2] + tz * q[3];
      const ux = tx - tn * q[1], uy = ty - tn * q[2], uz = tz - tn * q[3];
      const ul = Math.hypot(ux, uy, uz);
      if (ul > 1e-12) {
        const k = ul < mu * d ? 1 : Math.min(1, 0.8 * mu * d / ul);
        shift(b, p, -ux * k, -uy * k, -uz * k);
      }
      b.touch++; b.touchBy[ci]++;
      b.cn[0] += q[1] * d; b.cn[1] += q[2] * d; b.cn[2] += q[3] * d; b.cn[3] = col.surface.bounce;
      if (pass === 0 && vn < -vThr) {
        b.ap[0] += q[1] * -vn; b.ap[1] += q[2] * -vn; b.ap[2] += q[3] * -vn;
        if (-vn > b.ap[3]) { b.ap[3] = -vn; b.apSurface = col.surface; b.apCol = ci; }
      }
    }
  }
}

// Release speed of an impact. The body's own squash and recoil decide when and how it leaves a surface; the speed it
// leaves with is set so the centre of mass rebounds at `rebound` x the surface's factor times its approach speed.
const IMPACT_MIN = 0.3, IMPACT_MAX_S = 0.4;
function comAlong(b, nx, ny, nz) {
  const V = b.sim.v, m = b.sim.mass;
  let s = 0, t = 0;
  for (let i = 0; i < b.N; i++) { s += m[i] * (V[3 * i] * nx + V[3 * i + 1] * ny + V[3 * i + 2] * nz); t += m[i]; }
  return s / t;
}
function impactStart(world, b) {
  if (b.ep || b.ap[3] <= 0) return;
  let nx = b.ap[0], ny = b.ap[1], nz = b.ap[2];
  const l = Math.hypot(nx, ny, nz);
  if (l < 1e-12) return;
  nx /= l; ny /= l; nz /= l;
  const vin = comAlong(b, nx, ny, nz);
  if (vin > -world.impactMin) return;
  b.ep = { n: [nx, ny, nz], vin, surface: b.apSurface, col: b.apCol, t: 0 };
  b.free = 0;
}
// Rolling resistance: while a body is held against a surface its centre of mass loses speed along the surface at
// crr * g (a soft ball's squash at the contact patch; more on a soft surface), never reversing it.
const CRR = 0.03;
function rolling(b, h) {
  if (!b.touch) return;
  let nx = b.cn[0], ny = b.cn[1], nz = b.cn[2];
  const l = Math.hypot(nx, ny, nz);
  if (l < 1e-15) return;
  nx /= l; ny /= l; nz /= l;
  const V = b.sim.v, m = b.sim.mass;
  let vx = 0, vy = 0, vz = 0, t = 0;
  for (let i = 0; i < b.N; i++) { vx += m[i] * V[3 * i]; vy += m[i] * V[3 * i + 1]; vz += m[i] * V[3 * i + 2]; t += m[i]; }
  vx /= t; vy /= t; vz /= t;
  const vn = vx * nx + vy * ny + vz * nz;
  const tx = vx - vn * nx, ty = vy - vn * ny, tz = vz - vn * nz;
  const tl = Math.hypot(tx, ty, tz);
  if (tl < 1e-9) return;
  const crr = CRR + 0.06 * (1 - b.cn[3]);
  const k = Math.min(1, crr * GRAVITY * h / tl);
  const w = b.sim.w;
  for (let i = 0; i < b.N; i++) if (w[i] > 0) { V[3 * i] -= k * tx; V[3 * i + 1] -= k * ty; V[3 * i + 2] -= k * tz; }
}

function rebound(world, b) {
  const ep = b.ep;
  if (!ep) return;
  ep.t += b.sim.curH;
  b.free = b.touchBy[ep.col] ? 0 : b.free + 1;
  if (ep.t > IMPACT_MAX_S) { b.ep = null; return; }
  if (b.free < 2) return;
  const [nx, ny, nz] = ep.n;
  const vout = comAlong(b, nx, ny, nz);
  b.ep = null;
  if (vout <= 0) return;
  // a flat or long form hitting edge-on keeps little of its speed: the target is scaled down as the form gets less ball-like
  const want = -b.rebound * ep.surface.bounce * (0.03 + 0.97 * b.compact) * ep.vin;
  const dv = want - vout, V = b.sim.v, w = b.sim.w;
  for (let i = 0; i < b.N; i++) if (w[i] > 0) { V[3 * i] += dv * nx; V[3 * i + 1] += dv * ny; V[3 * i + 2] += dv * nz; }
}

// ---- soft against soft ---------------------------------------------------------------------------------------
const L4 = [0, 0, 0, 0], QR = [0, 0, 0, 0];

function softContacts(world, A, B) {
  const sa = A.sim, sb = B.sim, XA = sa.x, XB = sb.x, PA = sa.prev, PB = sb.prev;
  if (A.bb[0] > B.bb[3] || A.bb[3] < B.bb[0] || A.bb[1] > B.bb[4] || A.bb[4] < B.bb[1] || A.bb[2] > B.bb[5] || A.bb[5] < B.bb[2]) return;
  if (!B.hash) buildHash(B);
  const H = B.hash, tets = B.proxy.tets, restB = B.proxy.nodes;
  const h = sa.curH;
  const massA = A.mass, massB = B.mass;
  const parts = A.parts, bb = B.bb;
  const muAB = Math.sqrt(A.grip * B.grip);
  if (A.spStamp !== world.stamp) {
    A.spStamp = world.stamp;
    for (let p = 0; p < parts.count; p++) if (parts.isSample[p]) { pos(A, p, XA, P0); parts.sp[3 * p] = P0[0]; parts.sp[3 * p + 1] = P0[1]; parts.sp[3 * p + 2] = P0[2]; }
  }
  const mg = 0.5 * world.hs;
  for (let p = 0; p < parts.count; p++) {
    if (!parts.isSample[p]) continue;
    const sx = parts.sp[3 * p], sy = parts.sp[3 * p + 1], sz = parts.sp[3 * p + 2];
    if (sx < bb[0] - mg || sx > bb[3] + mg || sy < bb[1] - mg || sy > bb[4] + mg || sz < bb[2] - mg || sz > bb[5] + mg) continue;
    pos(A, p, XA, P1);
    if (P1[0] < bb[0] || P1[0] > bb[3] || P1[1] < bb[1] || P1[1] > bb[4] || P1[2] < bb[2] || P1[2] > bb[5]) continue;
    const ci = Math.floor((P1[0] - H.lo[0]) / H.cell), cj = Math.floor((P1[1] - H.lo[1]) / H.cell), ck = Math.floor((P1[2] - H.lo[2]) / H.cell);
    if (ci < 0 || cj < 0 || ck < 0 || ci >= H.dims[0] || cj >= H.dims[1] || ck >= H.dims[2]) continue;
    const c = ci + H.dims[0] * (cj + H.dims[1] * ck);
    let found = -1, gx1 = 0, gy1 = 0, gz1 = 0, gx2 = 0, gy2 = 0, gz2 = 0, gx3 = 0, gy3 = 0, gz3 = 0;
    for (let s = H.start[c]; s < H.start[c + 1]; s++) {
      const t = H.list[s];
      const a = 3 * tets[4 * t], bn = 3 * tets[4 * t + 1], cn = 3 * tets[4 * t + 2], dn = 3 * tets[4 * t + 3];
      const ux = XB[bn] - XB[a], uy = XB[bn + 1] - XB[a + 1], uz = XB[bn + 2] - XB[a + 2];
      const vx = XB[cn] - XB[a], vy = XB[cn + 1] - XB[a + 1], vz = XB[cn + 2] - XB[a + 2];
      const wx = XB[dn] - XB[a], wy = XB[dn + 1] - XB[a + 1], wz = XB[dn + 2] - XB[a + 2];
      // gradients of the barycentric coordinates of nodes 1..3 are the rows of Ds^-1
      const c1x = vy * wz - vz * wy, c1y = vz * wx - vx * wz, c1z = vx * wy - vy * wx;
      const det = ux * c1x + uy * c1y + uz * c1z;
      if (Math.abs(det) < 1e-24) continue;
      const id = 1 / det;
      const c2x = wy * uz - wz * uy, c2y = wz * ux - wx * uz, c2z = wx * uy - wy * ux;
      const c3x = uy * vz - uz * vy, c3y = uz * vx - ux * vz, c3z = ux * vy - uy * vx;
      const rx = P1[0] - XB[a], ry = P1[1] - XB[a + 1], rz = P1[2] - XB[a + 2];
      const l1 = (c1x * rx + c1y * ry + c1z * rz) * id, l2 = (c2x * rx + c2y * ry + c2z * rz) * id, l3 = (c3x * rx + c3y * ry + c3z * rz) * id;
      const l0 = 1 - l1 - l2 - l3;
      if (l0 < -1e-3 || l1 < -1e-3 || l2 < -1e-3 || l3 < -1e-3) continue;
      found = t; L4[0] = l0; L4[1] = l1; L4[2] = l2; L4[3] = l3;
      gx1 = c1x * id; gy1 = c1y * id; gz1 = c1z * id; gx2 = c2x * id; gy2 = c2y * id; gz2 = c2z * id; gx3 = c3x * id; gy3 = c3y * id; gz3 = c3z * id;
      break;
    }
    if (found < 0) continue;
    const t = found;
    const n0 = tets[4 * t], n1 = tets[4 * t + 1], n2 = tets[4 * t + 2], n3 = tets[4 * t + 3];
    // rest position of the material point and the rest distance field there
    const qx = L4[0] * restB[3 * n0] + L4[1] * restB[3 * n1] + L4[2] * restB[3 * n2] + L4[3] * restB[3 * n3];
    const qy = L4[0] * restB[3 * n0 + 1] + L4[1] * restB[3 * n1 + 1] + L4[2] * restB[3 * n2 + 1] + L4[3] * restB[3 * n3 + 1];
    const qz = L4[0] * restB[3 * n0 + 2] + L4[1] * restB[3 * n1 + 2] + L4[2] * restB[3 * n2 + 2] + L4[3] * restB[3 * n3 + 2];
    sdfQuery(B.rest, qx, qy, qz, QR);
    if (QR[0] >= 0) continue;
    // normal carried to the current tet: m = sum_k (e_k . n_rest) grad(lambda_k)
    const e1 = (restB[3 * n1] - restB[3 * n0]) * QR[1] + (restB[3 * n1 + 1] - restB[3 * n0 + 1]) * QR[2] + (restB[3 * n1 + 2] - restB[3 * n0 + 2]) * QR[3];
    const e2 = (restB[3 * n2] - restB[3 * n0]) * QR[1] + (restB[3 * n2 + 1] - restB[3 * n0 + 1]) * QR[2] + (restB[3 * n2 + 2] - restB[3 * n0 + 2]) * QR[3];
    const e3 = (restB[3 * n3] - restB[3 * n0]) * QR[1] + (restB[3 * n3 + 1] - restB[3 * n0 + 1]) * QR[2] + (restB[3 * n3 + 2] - restB[3 * n0 + 2]) * QR[3];
    let mx = e1 * gx1 + e2 * gx2 + e3 * gx3, my = e1 * gy1 + e2 * gy2 + e3 * gy3, mz = e1 * gz1 + e2 * gz2 + e3 * gz3;
    const ml = Math.hypot(mx, my, mz);
    if (ml < 1e-12) continue;
    mx /= ml; my /= ml; mz /= ml; // pointing out of B
    const depth = Math.min(-QR[0] / ml, 0.25 * world.hs);
    // inverse masses along the contact: A's carrying nodes (physical mass) and B's four nodes
    const { idx, cf, cnt } = A.parts;
    let wsA = 0;
    for (let q = 0; q < cnt[p]; q++) wsA += sa.w[idx[p * 12 + q]] * cf[p * 12 + q] * cf[p * 12 + q];
    wsA /= massA;
    const nb = [n0, n1, n2, n3];
    let wsB = 0;
    for (let k = 0; k < 4; k++) wsB += sb.w[nb[k]] * L4[k] * L4[k];
    wsB /= massB;
    const den = wsA + wsB;
    if (den <= 0) continue;
    const lam = depth / den;
    // A moves along +n, B along -n
    const dA = lam / massA;
    for (let q = 0; q < cnt[p]; q++) {
      const n = idx[p * 12 + q], g = sa.w[n] * cf[p * 12 + q] * dA;
      XA[3 * n] += g * mx; XA[3 * n + 1] += g * my; XA[3 * n + 2] += g * mz;
    }
    const dB = lam / massB;
    for (let k = 0; k < 4; k++) {
      const g = sb.w[nb[k]] * L4[k] * dB;
      XB[3 * nb[k]] -= g * mx; XB[3 * nb[k] + 1] -= g * my; XB[3 * nb[k] + 2] -= g * mz;
    }
    // friction: relative tangential motion of the two material points over this substep
    pos(A, p, XA, P1); pos(A, p, PA, P0);
    let bx = 0, by = 0, bz = 0, bpx = 0, bpy = 0, bpz = 0;
    for (let k = 0; k < 4; k++) {
      const n = 3 * nb[k];
      bx += L4[k] * XB[n]; by += L4[k] * XB[n + 1]; bz += L4[k] * XB[n + 2];
      bpx += L4[k] * PB[n]; bpy += L4[k] * PB[n + 1]; bpz += L4[k] * PB[n + 2];
    }
    const rx = (P1[0] - P0[0]) - (bx - bpx), ry = (P1[1] - P0[1]) - (by - bpy), rz = (P1[2] - P0[2]) - (bz - bpz);
    const rn = rx * mx + ry * my + rz * mz;
    const tx = rx - rn * mx, ty = ry - rn * my, tz = rz - rn * mz;
    const tl = Math.hypot(tx, ty, tz);
    if (tl > 1e-12) {
      const kk = tl < muAB * depth ? 1 : Math.min(1, 0.8 * muAB * depth / tl);
      const f = kk / den;
      const fA = f / massA, fB = f / massB;
      for (let q = 0; q < cnt[p]; q++) {
        const n = idx[p * 12 + q], g = sa.w[n] * cf[p * 12 + q] * fA;
        XA[3 * n] -= g * tx; XA[3 * n + 1] -= g * ty; XA[3 * n + 2] -= g * tz;
      }
      for (let k = 0; k < 4; k++) {
        const g = sb.w[nb[k]] * L4[k] * fB;
        XB[3 * nb[k]] += g * tx; XB[3 * nb[k] + 1] += g * ty; XB[3 * nb[k] + 2] += g * tz;
      }
    }
  }
}

/** One frame of world time: `dt` seconds split into the substeps the fastest particle needs. */
function stepWorld(world, dt) {
  const { bodies } = world;
  let vmax = 0;
  for (const b of bodies) {
    const v = b.sim.v;
    for (let i = 0; i < 3 * b.N; i += 3) { const s = v[i] * v[i] + v[i + 1] * v[i + 1] + v[i + 2] * v[i + 2]; if (s > vmax) vmax = s; }
  }
  vmax = Math.sqrt(vmax) + GRAVITY * dt;
  let S = Math.ceil(vmax * dt / (0.5 * world.hs));
  if (S > MAX_SUBSTEPS) { S = MAX_SUBSTEPS; world.capped++; }
  if (S < world.minSub) S = world.minSub;
  world.substepsMax = Math.max(world.substepsMax, S); world.substepsTotal += S; world.steps++;
  for (const b of bodies) b.sim.beginFrame(dt, S);
  for (let s = 0; s < S; s++) {
    for (const b of bodies) { b.sim.subPredict(s); b.sim.subSolve(); }
    for (let pass = 0; pass < 2; pass++) {
      world.stamp++;
      for (const b of bodies) { stageContacts(world, b, pass); if (pass === 0) impactStart(world, b); }
      if (bodies.length > 1 && pass === 0) {
        for (const b of bodies) { b.hash = null; bodyBounds(b); }
        for (let i = 0; i < bodies.length; i++) for (let j = 0; j < bodies.length; j++) if (i !== j) softContacts(world, bodies[i], bodies[j]);
      }
    }
    for (const b of bodies) { b.sim.subFinish(); rolling(b, b.sim.curH); rebound(world, b); }
  }
  for (const b of bodies) b.sim.endFrame(dt);
  world.time += dt;
}

/**
 * startRun(world, { duration, fps }) -> run: the frames of a simulation produced a few at a time (so a page can stay
 * responsive). `run.advance(n)` computes up to n more frames and returns true when all are done; `run.frames[k]` are
 * the node positions of body k per frame (frame 0 is the placement, each later frame 1/fps later on the shared clock);
 * `run.result()` is the summary { frames, ms, nan, perThing, capped, substepsMax, substepsAvg }.
 */
export function startRun(world, { duration = 4, fps = 30 } = {}) {
  const F = Math.round(duration * fps) + 1;
  const per = Math.max(1, Math.round(STEP_RATE / fps));
  const dt = 1 / (fps * per);
  const bodies = world.bodies;
  const frames = bodies.map(() => []);
  const info = bodies.map((b) => ({ name: b.name, volumeRatioMin: Infinity, volumeRatioMax: -Infinity, maxPenetrationSelfReport: 0 }));
  let nan = false, ms = 0;
  const q = [0, 0, 0, 0], P = [0, 0, 0];
  const record = () => {
    bodies.forEach((b, k) => {
      frames[k].push(Float32Array.from(b.sim.x));
      const ratio = b.sim.volume() / b.restVolume;
      if (Number.isFinite(ratio)) { info[k].volumeRatioMin = Math.min(info[k].volumeRatioMin, ratio); info[k].volumeRatioMax = Math.max(info[k].volumeRatioMax, ratio); } else nan = true;
      for (let i = 0; i < 3 * b.N; i++) if (!Number.isFinite(b.sim.x[i])) { nan = true; break; }
      for (let p = b.N; p < b.parts.count; p++) {
        pos(b, p, b.sim.x, P);
        for (const col of world.colliders) {
          const bb = col.bbox;
          if (P[0] < bb.min[0] - 0.05 || P[0] > bb.max[0] + 0.05 || P[1] < bb.min[1] - 0.05 || P[1] > bb.max[1] + 0.05 || P[2] < bb.min[2] - 0.05 || P[2] > bb.max[2] + 0.05) continue;
          col.query(P[0], P[1], P[2], q);
          if (-q[0] > info[k].maxPenetrationSelfReport) info[k].maxPenetrationSelfReport = -q[0];
        }
      }
    });
  };
  record();
  return {
    frames, total: F,
    done: () => frames[0] ? frames[0].length >= F : true,
    advance(n) {
      const t0 = performance.now();
      for (let k = 0; k < n && frames[0].length < F; k++) {
        for (let s = 0; s < per; s++) stepWorld(world, dt);
        record();
      }
      ms += performance.now() - t0;
      return frames[0].length >= F;
    },
    result() {
      for (const i of info) { if (!Number.isFinite(i.volumeRatioMin)) i.volumeRatioMin = 1; if (!Number.isFinite(i.volumeRatioMax)) i.volumeRatioMax = 1; }
      return { frames, ms, nan, perThing: info, capped: world.capped, substepsMax: world.substepsMax, substepsAvg: world.steps ? world.substepsTotal / world.steps : 0 };
    },
  };
}

/** simulate(world, { duration, fps }) -> the run's result, computed in one go. */
export function simulate(world, opts) {
  const run = startRun(world, opts);
  run.advance(Infinity);
  return run.result();
}

/**
 * A body spec from an app session (its mesh, proxy, read and feels), moved by `d` metres. The proxy and mesh are copies;
 * the session's own are untouched.
 */
export function thingFromSession(sess, name, d) {
  const mesh = { ...sess.mesh, positions: Float32Array.from(sess.mesh.positions), bbox: { min: sess.mesh.bbox.min.map((v, k) => v + d[k]), max: sess.mesh.bbox.max.map((v, k) => v + d[k]) } };
  for (let i = 0; i < mesh.positions.length; i += 3) { mesh.positions[i] += d[0]; mesh.positions[i + 1] += d[1]; mesh.positions[i + 2] += d[2]; }
  const nodes = Float32Array.from(sess.proxy.nodes);
  for (let i = 0; i < nodes.length; i += 3) { nodes[i] += d[0]; nodes[i + 1] += d[1]; nodes[i + 2] += d[2]; }
  const pb = sess.proxy.bbox;
  const proxy = { ...sess.proxy, nodes, bbox: { min: pb.min.map((v, k) => v + d[k]), max: pb.max.map((v, k) => v + d[k]) } };
  return { name, mesh, grid: sess.grid, read: sess.read, proxy, feels: sess.feels };
}

/** Builds the colliders of a scene: the placed stage parts, then the ground. */
export function buildColliders(parts, ground, thickness) {
  const cols = parts.map((p) => makeCollider(p, { thingThickness: thickness }));
  if (ground) cols.push(makeGround(ground.y ?? 0, ground.surface || 'hard'));
  return cols;
}
