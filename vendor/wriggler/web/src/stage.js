// Stage parts: the built-in shapes, placing a part in the world, and the colliders the solver queries.
// A stage part is static and rigid. Its collider is a signed distance field with exact refinement (src/sdf.js);
// the ground is an analytic plane. Units are metres, Y up.
import { buildSDF, sdfQuery, maxInteriorDepth } from './sdf.js';

export const SURFACES = Object.freeze({
  hard: { name: 'hard', mu: 0.4, bounce: 1.0 },
  wood: { name: 'wood', mu: 0.5, bounce: 0.85 },
  mat: { name: 'mat', mu: 0.9, bounce: 0.5 },
  foam: { name: 'foam', mu: 0.7, bounce: 0.2 },
});
const surfaceOf = (name) => SURFACES[name] || SURFACES.hard;

export const BUILTINS = Object.freeze(['hemisphere', 'step', 'ramp', 'bowl', 'box', 'plate']);

// ---------------------------------------------------------------------------------------------------------------
// Built-in meshes: closed, outward-wound triangle meshes centred on their bounding box
// ---------------------------------------------------------------------------------------------------------------
class Soup {
  constructor() { this.p = []; this.i = []; }
  v(x, y, z) { this.p.push(x, y, z); return this.p.length / 3 - 1; }
  tri(a, b, c) { this.i.push(a, b, c); }
  quad(a, b, c, d) { this.i.push(a, b, c, a, c, d); }
  done() { return { positions: Float32Array.from(this.p), indices: Uint32Array.from(this.i) }; }
}

// Makes the windings of a closed, orientable mesh agree across shared edges, then points them away from the volume
// (signed volume > 0).
function orientOutward(m) {
  const I = m.indices, T = I.length / 3, P = m.positions;
  const edge = new Map();
  for (let t = 0; t < T; t++) for (let q = 0; q < 3; q++) {
    const a = I[3 * t + q], b = I[3 * t + (q + 1) % 3], k = Math.min(a, b) * 1e7 + Math.max(a, b);
    let l = edge.get(k); if (!l) edge.set(k, l = []); l.push(t);
  }
  const seen = new Uint8Array(T);
  const dirOf = (t, a, b) => { for (let q = 0; q < 3; q++) if (I[3 * t + q] === a && I[3 * t + (q + 1) % 3] === b) return true; return false; };
  for (let s0 = 0; s0 < T; s0++) {
    if (seen[s0]) continue;
    seen[s0] = 1;
    const stack = [s0];
    while (stack.length) {
      const t = stack.pop();
      for (let q = 0; q < 3; q++) {
        const a = I[3 * t + q], b = I[3 * t + (q + 1) % 3];
        for (const u of edge.get(Math.min(a, b) * 1e7 + Math.max(a, b))) {
          if (u === t || seen[u]) continue;
          if (dirOf(u, a, b)) { const x = I[3 * u + 1]; I[3 * u + 1] = I[3 * u + 2]; I[3 * u + 2] = x; }
          seen[u] = 1; stack.push(u);
        }
      }
    }
  }
  let vol = 0;
  for (let t = 0; t < I.length; t += 3) {
    const a = I[t] * 3, b = I[t + 1] * 3, c = I[t + 2] * 3;
    vol += (P[a] * (P[b + 1] * P[c + 2] - P[b + 2] * P[c + 1]) - P[a + 1] * (P[b] * P[c + 2] - P[b + 2] * P[c]) + P[a + 2] * (P[b] * P[c + 1] - P[b + 1] * P[c])) / 6;
  }
  if (vol < 0) for (let t = 0; t < I.length; t += 3) { const x = I[t + 1]; I[t + 1] = I[t + 2]; I[t + 2] = x; }
  return m;
}

// Triangulates a simple polygon (points [u, v]) by ear clipping; returns index triples.
function earClip(poly) {
  const n = poly.length;
  let area = 0;
  for (let k = 0; k < n; k++) { const [x0, y0] = poly[k], [x1, y1] = poly[(k + 1) % n]; area += x0 * y1 - x1 * y0; }
  const idx = poly.map((_, k) => k);
  if (area < 0) idx.reverse();
  const cross = (o, a, b) => (poly[a][0] - poly[o][0]) * (poly[b][1] - poly[o][1]) - (poly[a][1] - poly[o][1]) * (poly[b][0] - poly[o][0]);
  const out = [];
  let guard = 4 * n * n;
  while (idx.length > 3 && guard-- > 0) {
    let clipped = false;
    for (let k = 0; k < idx.length; k++) {
      const a = idx[(k + idx.length - 1) % idx.length], b = idx[k], c = idx[(k + 1) % idx.length];
      if (cross(a, b, c) <= 1e-12) continue;
      let inside = false;
      for (const d of idx) {
        if (d === a || d === b || d === c) continue;
        if (cross(a, b, d) >= 0 && cross(b, c, d) >= 0 && cross(c, a, d) >= 0) { inside = true; break; }
      }
      if (inside) continue;
      out.push([a, b, c]); idx.splice(k, 1); clipped = true; break;
    }
    if (!clipped) break;
  }
  if (idx.length === 3) out.push([idx[0], idx[1], idx[2]]);
  return out;
}

// A polygon given as points (u, v) on a plane, extruded between w0 and w1 along the third axis; `map` places (u, v, w).
function prism(poly, w0, w1, map) {
  const s = new Soup(), n = poly.length;
  const lo = poly.map(([u, v]) => s.v(...map(u, v, w0))), hi = poly.map(([u, v]) => s.v(...map(u, v, w1)));
  for (const [a, b, c] of earClip(poly)) { s.tri(lo[a], lo[b], lo[c]); s.tri(hi[a], hi[b], hi[c]); }
  for (let k = 0; k < n; k++) { const j = (k + 1) % n; s.quad(lo[k], lo[j], hi[j], hi[k]); }
  return orientOutward(s.done());
}
const alongY = (u, v, w) => [u, w, v]; // polygon in (x, z), extruded in y
const alongZ = (u, v, w) => [u, v, w]; // polygon in (x, y), extruded in z

function ellipsoidCap(sx, sy, sz, rings, segs, flatBase) {
  // dome: x, z radii sx, sz; height sy above y = 0, optionally with a flat base disc
  const s = new Soup();
  const top = s.v(0, sy, 0);
  const ring = [];
  for (let r = 1; r <= rings; r++) {
    const phi = (r / rings) * Math.PI / 2; // 0 at the top
    const row = [];
    for (let k = 0; k < segs; k++) {
      const th = (k / segs) * 2 * Math.PI;
      row.push(s.v(sx * Math.sin(phi) * Math.cos(th), sy * Math.cos(phi), sz * Math.sin(phi) * Math.sin(th)));
    }
    ring.push(row);
  }
  for (let k = 0; k < segs; k++) s.tri(top, ring[0][(k + 1) % segs], ring[0][k]);
  for (let r = 0; r + 1 < rings; r++) for (let k = 0; k < segs; k++) {
    const j = (k + 1) % segs;
    s.quad(ring[r][k], ring[r][j], ring[r + 1][j], ring[r + 1][k]);
  }
  if (flatBase) {
    const c = s.v(0, 0, 0), last = ring[rings - 1];
    for (let k = 0; k < segs; k++) s.tri(c, last[k], last[(k + 1) % segs]);
  }
  return orientOutward(s.done());
}

function bowlMesh(sx, sy, sz, rings, segs) {
  // an ellipsoid shell, open at the top: the outer surface spans the bounding box, the wall is 12% of the width
  const wall = 0.12 * Math.min(sx, sz);
  const s = new Soup();
  const rox = sx / 2, roz = sz / 2, roy = sy;
  const rix = Math.max(rox - wall, rox * 0.2), riz = Math.max(roz - wall, roz * 0.2), riy = Math.max(roy - wall, roy * 0.2);
  // outer: bottom half-ellipsoid with its centre at y = sy (the rim), inner: same centre, smaller
  const mk = (rx, ry, rz) => {
    const bottom = s.v(0, sy - ry, 0), rows = [];
    for (let r = 1; r <= rings; r++) {
      const phi = (r / rings) * Math.PI / 2;
      const row = [];
      for (let k = 0; k < segs; k++) {
        const th = (k / segs) * 2 * Math.PI;
        row.push(s.v(rx * Math.sin(phi) * Math.cos(th), sy - ry * Math.cos(phi), rz * Math.sin(phi) * Math.sin(th)));
      }
      rows.push(row);
    }
    return { bottom, rows };
  };
  const out = mk(rox, roy, roz), inn = mk(rix, riy, riz);
  const face = (g, flip) => {
    const T = (a, b, c) => (flip ? s.tri(a, c, b) : s.tri(a, b, c));
    for (let k = 0; k < segs; k++) T(g.bottom, g.rows[0][k], g.rows[0][(k + 1) % segs]);
    for (let r = 0; r + 1 < rings; r++) for (let k = 0; k < segs; k++) {
      const j = (k + 1) % segs, a = g.rows[r][k], b = g.rows[r][j], c = g.rows[r + 1][j], d = g.rows[r + 1][k];
      T(a, d, c); T(a, c, b);
    }
  };
  face(out, false); face(inn, true);
  const ro = out.rows[rings - 1], ri = inn.rows[rings - 1];
  for (let k = 0; k < segs; k++) { const j = (k + 1) % segs; s.quad(ro[k], ro[j], ri[j], ri[k]); }
  return orientOutward(s.done());
}

/**
 * builtinMesh(kind, size, angleDeg) -> { positions, indices } centred on the middle of its bounding box.
 *  box, plate   a box of `size`.
 *  step         a two-tread stair: the -x half is half as tall as the +x half.
 *  ramp         a wedge rising along +x; with `angleDeg` the height is size[0] * tan(angle), otherwise size[1].
 *  hemisphere   a dome on a flat base disc: x and z radii size/2, height size[1].
 *  bowl         a thick-walled open shell, opening up, filling the bounding box.
 */
export function builtinMesh(kind, size, angleDeg) {
  const [sx, sy0, sz] = size;
  let sy = sy0;
  let m;
  if (kind === 'box' || kind === 'plate') {
    m = prism([[-sx / 2, -sz / 2], [sx / 2, -sz / 2], [sx / 2, sz / 2], [-sx / 2, sz / 2]], 0, sy, alongY);
  } else if (kind === 'step') {
    m = prism([[-sx / 2, 0], [sx / 2, 0], [sx / 2, sy], [0, sy], [0, sy / 2], [-sx / 2, sy / 2]], -sz / 2, sz / 2, alongZ);
  } else if (kind === 'ramp') {
    if (angleDeg > 0) sy = sx * Math.tan(angleDeg * Math.PI / 180);
    const s = new Soup();
    const v = [s.v(-sx / 2, 0, -sz / 2), s.v(sx / 2, 0, -sz / 2), s.v(sx / 2, 0, sz / 2), s.v(-sx / 2, 0, sz / 2), s.v(sx / 2, sy, -sz / 2), s.v(sx / 2, sy, sz / 2)];
    s.quad(v[0], v[3], v[2], v[1]); // base
    s.tri(v[0], v[1], v[4]); s.tri(v[3], v[5], v[2]); // sides
    s.quad(v[1], v[2], v[5], v[4]); // back
    s.quad(v[0], v[4], v[5], v[3]); // slope
    m = orientOutward(s.done());
  } else if (kind === 'hemisphere') {
    m = ellipsoidCap(sx / 2, sy, sz / 2, 12, 32, true);
  } else if (kind === 'bowl') {
    m = bowlMesh(sx, sy, sz, 10, 32);
  } else throw new Error('unknown stage builtin: ' + kind);
  // centre on the bounding box
  const P = m.positions;
  const mn = [Infinity, Infinity, Infinity], mx = [-Infinity, -Infinity, -Infinity];
  for (let i = 0; i < P.length; i += 3) for (let a = 0; a < 3; a++) { mn[a] = Math.min(mn[a], P[i + a]); mx[a] = Math.max(mx[a], P[i + a]); }
  for (let i = 0; i < P.length; i += 3) for (let a = 0; a < 3; a++) P[i + a] -= (mn[a] + mx[a]) / 2;
  return m;
}

/** A square ground, `side` metres wide, top face at y, outward winding, for the exported stage file. */
export function groundMesh(y, side = 40) {
  const h = side / 2;
  return {
    positions: Float32Array.from([-h, y, -h, h, y, -h, h, y, h, -h, y, h]),
    indices: Uint32Array.from([0, 2, 1, 0, 3, 2]),
  };
}

/**
 * Places a part mesh: rotate about the vertical axis through its bounding-box centre, then move that centre to `at`.
 * Returns new typed arrays; the input is untouched.
 */
export function placeMesh(mesh, at, rotYDeg = 0) {
  const P = mesh.positions, n = P.length / 3;
  const mn = [Infinity, Infinity, Infinity], mx = [-Infinity, -Infinity, -Infinity];
  for (let i = 0; i < P.length; i += 3) for (let a = 0; a < 3; a++) { mn[a] = Math.min(mn[a], P[i + a]); mx[a] = Math.max(mx[a], P[i + a]); }
  const c = [(mn[0] + mx[0]) / 2, (mn[1] + mx[1]) / 2, (mn[2] + mx[2]) / 2];
  const r = rotYDeg * Math.PI / 180, cs = Math.cos(r), sn = Math.sin(r);
  const out = new Float32Array(P.length);
  for (let i = 0; i < n; i++) {
    const x = P[3 * i] - c[0], z = P[3 * i + 2] - c[2];
    out[3 * i] = cs * x + sn * z + at[0];
    out[3 * i + 1] = P[3 * i + 1] - c[1] + at[1];
    out[3 * i + 2] = -sn * x + cs * z + at[2];
  }
  return { positions: out, indices: Uint32Array.from(mesh.indices) };
}

// ---------------------------------------------------------------------------------------------------------------
// Colliders
// ---------------------------------------------------------------------------------------------------------------

/**
 * The cell size a stage part is collided at: a third of the thinnest thing's thickness, at most half the part's
 * smallest feature, never finer than 2 mm and never so fine that the grid passes the cell cap.
 */
function stageCell(partSize, thingThickness) {
  const sizeMax = Math.max(partSize[0], partSize[1], partSize[2], 1e-6);
  const raw = Math.min(thingThickness / 3, sizeMax / 64);
  return Math.max(raw, 0.002);
}

/**
 * makeCollider({ name, positions, indices, surface }, { thingThickness }) -> collider.
 * `thick` is the part's own thickness (twice its deepest interior), `thin` is true when that is under two cells
 * or the part encloses nothing (an open sheet): the solver still collides it exactly and sweeps it, and the
 * harness reports it in thinWarnings.
 */
export function makeCollider(part, opts = {}) {
  const P = part.positions;
  const mn = [Infinity, Infinity, Infinity], mx = [-Infinity, -Infinity, -Infinity];
  for (let i = 0; i < P.length; i += 3) for (let a = 0; a < 3; a++) { mn[a] = Math.min(mn[a], P[i + a]); mx[a] = Math.max(mx[a], P[i + a]); }
  const size = [mx[0] - mn[0], mx[1] - mn[1], mx[2] - mn[2]];
  const h = stageCell(size, opts.thingThickness ?? 0.03);
  const sdf = buildSDF(P, part.indices, { h });
  const thick = 2 * maxInteriorDepth(sdf);
  const thin = thick < 2 * h;
  return {
    kind: 'mesh', name: part.name, surface: surfaceOf(part.surface), sdf, h: sdf.h, thin, thickness: thick,
    bbox: { min: mn, max: mx },
    query: (x, y, z, out) => sdfQuery(sdf, x, y, z, out),
  };
}

/** The ground: the plane y = `y`, normal +Y. */
export function makeGround(y, surface) {
  return {
    kind: 'plane', name: 'ground', surface: surfaceOf(surface), h: Infinity, thin: false, y,
    bbox: { min: [-1e9, -1e9, -1e9], max: [1e9, y, 1e9] },
    query: (x, yy, z, out) => { out[0] = yy - y; out[1] = 0; out[2] = 1; out[3] = 0; return out; },
  };
}
