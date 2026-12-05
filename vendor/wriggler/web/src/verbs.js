// NOTICE: verbs are kinematic drivers (pins, driven targets, impulses) played through the soft solver in
// solve.js (Muller et al. 2007 PBD; Macklin et al. 2016 XPBD; Muller et al. 2005 shape matching).
// Rigid slab motions use Rodrigues' rotation formula.
//
// Availability rules (verbAvailable):
//   squeeze  a region of kind blob|shell|sheet|plate|tube|limb|leaf, or a short chunky bar (isBlockLike)
//   poke     any non-rigid region
//   bend     strand|bar|plate|tube|limb
//   twist    strand|bar|plate|tube|limb, or a blob at least 1.8x longer than wide when the form has no shell
//   stretch  strand|bar|tube
//   sag      strand|sheet|plate|tube|leaf
//   dangle   strand|sheet|plate|tube|leaf (a closed loop or coil hangs from a held point)
//   flex     at least one flex line
//   wobble   any non-rigid region
//   jelly    any non-rigid region (a big sway that rings down)
//   hop      any form: it jumps on an arc, stretching on takeoff and squashing on landing
//   step     a flex line whose note matches the footwear predicate isBallLine() (structured field, note wording, or a blob+shell form)
// Default holds: floor contact for blobs and shoes (the floor itself, plus pinned contact nodes for poke),
// the narrower end for bend/twist/stretch, the handle side for flex, the upper end for dangle, both ends for sag
// (lifted by hand while the span sags).

import { GRAVITY } from './feel.js';

const KINDS = {
  squeeze: ['blob', 'shell', 'sheet', 'plate', 'tube', 'limb', 'leaf'],
  poke: ['blob', 'shell', 'sheet', 'plate', 'tube', 'limb', 'leaf', 'strand', 'bar'],
  bend: ['strand', 'bar', 'plate', 'tube', 'limb'],
  twist: ['strand', 'bar', 'plate', 'tube', 'limb'],
  stretch: ['strand', 'bar', 'tube'],
  sag: ['strand', 'sheet', 'plate', 'tube', 'leaf'],
  dangle: ['strand', 'sheet', 'plate', 'tube', 'leaf'],
  wobble: ['blob', 'shell', 'sheet', 'plate', 'tube', 'limb', 'leaf', 'strand', 'bar'],
  jelly: ['blob', 'shell', 'sheet', 'plate', 'tube', 'limb', 'leaf', 'strand', 'bar'],
};

// Amount 1 is the natural move for the form's Feel; up to MAX_AMOUNT is "more than natural" (the angles are capped so a
// curl or twist cannot wrap around itself, and every clip is checked afterwards by checkClip in session.js).
export const MAX_AMOUNT = 3;

// A footwear ball line is recognised, in order, by a structured field (fl.kind / fl.role / fl.footwear), by
// its note wording, or by the form: a flex line between a blob (sole) and a shell (upper) region.
const BALL_RE = /ball|toe|forefoot|footwear|shoe/i;
function isBallLine(fl, read) {
  if (!fl) return false;
  if (fl.footwear === true) return true;
  const tag = `${fl.kind || ''} ${fl.role || ''}`;
  if (BALL_RE.test(tag)) return true;
  if (BALL_RE.test(fl.note || '')) return true;
  if (read && read.regions && fl.between) {
    const kinds = fl.between.map((id) => (read.regions.find((r) => r.id === id) || {}).kind);
    const hasShell = read.regions.some((r) => r.kind === 'shell'), hasBlob = read.regions.some((r) => r.kind === 'blob');
    return hasShell && hasBlob && kinds.every((k) => k === 'blob' || k === 'shell') && (read.regions.length <= 3);
  }
  return false;
}

// A blob with a clear long axis (length at least 1.8x its width), outside footwear-like forms that have a shell,
// can be twisted between the fingers (an eraser).
function elongatedBlobs(read) {
  if (read.regions.some((r) => r.kind === 'shell')) return [];
  return read.regions.filter((r) => r.kind === 'blob' && r.length >= 1.8 * Math.max(r.width, 1e-9));
}

// A short, chunky bar (an eraser, a rubber block) is a soft block, not a rod: squeezable. A thin or long bar
// (a ruler, a handle) is not. Matches the shape test defaultFeel() uses to give such a bar a rubber feel.
const isBlockLike = (r) => r.kind === 'bar' && r.length <= 4 * Math.max(r.width, 1e-9) && r.thickness >= 0.35 * Math.max(r.width, 1e-9);

export function verbAvailable(verb, read) {
  if (!read || !read.regions) return false;
  const regs = read.regions;
  const has = (kinds) => regs.some((r) => kinds.includes(r.kind));
  switch (verb) {
    case 'twist': return has(KINDS.twist) || elongatedBlobs(read).length > 0;
    case 'squeeze': return has(KINDS.squeeze) || regs.some(isBlockLike);
    case 'bend': case 'stretch': case 'sag': return has(KINDS[verb]);
    case 'poke': case 'wobble': case 'jelly': return has(KINDS[verb]);
    case 'hop': return regs.length > 0;
    case 'dangle': return has(KINDS.dangle);
    case 'flex': return (read.flexLines || []).length > 0;
    case 'step': return (read.flexLines || []).some((f) => isBallLine(f, read));
    default: return false;
  }
}

// ---------- small vector helpers ----------
const dot = (a, b) => a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
const cross = (a, b) => [a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0]];
const norm = (a) => { const l = Math.hypot(a[0], a[1], a[2]) || 1; return [a[0] / l, a[1] / l, a[2] / l]; };
const sub = (a, b) => [a[0] - b[0], a[1] - b[1], a[2] - b[2]];

function rotateInto(out, o, p, pivot, axis, ang) {
  const c = Math.cos(ang), s = Math.sin(ang);
  const rx = p[0] - pivot[0], ry = p[1] - pivot[1], rz = p[2] - pivot[2];
  const kx = axis[1] * rz - axis[2] * ry, ky = axis[2] * rx - axis[0] * rz, kz = axis[0] * ry - axis[1] * rx;
  const kd = (axis[0] * rx + axis[1] * ry + axis[2] * rz) * (1 - c);
  out[o] = pivot[0] + rx * c + kx * s + axis[0] * kd;
  out[o + 1] = pivot[1] + ry * c + ky * s + axis[1] * kd;
  out[o + 2] = pivot[2] + rz * c + kz * s + axis[2] * kd;
}

// Cyclic Jacobi eigen-decomposition of a symmetric 3x3 (row-major); eigenvalues descending.
function eigSym3(m) {
  const A = [m[0], m[1], m[2], m[3], m[4], m[5], m[6], m[7], m[8]];
  const V = [1, 0, 0, 0, 1, 0, 0, 0, 1];
  for (let sweep = 0; sweep < 30; sweep++) {
    const off = Math.abs(A[1]) + Math.abs(A[2]) + Math.abs(A[5]);
    if (off < 1e-18) break;
    for (const [p, q] of [[0, 1], [0, 2], [1, 2]]) {
      const apq = A[3 * p + q];
      if (Math.abs(apq) < 1e-30) continue;
      const th = (A[3 * q + q] - A[3 * p + p]) / (2 * apq);
      const t = Math.sign(th || 1) / (Math.abs(th) + Math.sqrt(th * th + 1));
      const c = 1 / Math.sqrt(t * t + 1), s = t * c;
      for (let k = 0; k < 3; k++) {
        const akp = A[3 * k + p], akq = A[3 * k + q];
        A[3 * k + p] = c * akp - s * akq; A[3 * k + q] = s * akp + c * akq;
      }
      for (let k = 0; k < 3; k++) {
        const apk = A[3 * p + k], aqk = A[3 * q + k];
        A[3 * p + k] = c * apk - s * aqk; A[3 * q + k] = s * apk + c * aqk;
      }
      for (let k = 0; k < 3; k++) {
        const vkp = V[3 * k + p], vkq = V[3 * k + q];
        V[3 * k + p] = c * vkp - s * vkq; V[3 * k + q] = s * vkp + c * vkq;
      }
    }
  }
  const idx = [0, 1, 2].sort((a, b) => A[4 * b] - A[4 * a]);
  return { vals: idx.map((i) => A[4 * i]), vecs: idx.map((i) => [V[i], V[3 + i], V[6 + i]]) };
}

function canon(a) { // sign convention: largest component positive
  let k = 0;
  for (let i = 1; i < 3; i++) if (Math.abs(a[i]) > Math.abs(a[k]) + 1e-9) k = i;
  return a[k] < 0 ? [-a[0], -a[1], -a[2]] : a;
}

function pca(X, list) {
  const n = list.length || 1;
  const c = [0, 0, 0];
  for (const i of list) { c[0] += X[3 * i]; c[1] += X[3 * i + 1]; c[2] += X[3 * i + 2]; }
  c[0] /= n; c[1] /= n; c[2] /= n;
  const C = new Array(9).fill(0);
  for (const i of list) {
    const d = [X[3 * i] - c[0], X[3 * i + 1] - c[1], X[3 * i + 2] - c[2]];
    for (let a = 0; a < 3; a++) for (let b = 0; b < 3; b++) C[3 * a + b] += d[a] * d[b] / n;
  }
  const e = eigSym3(C);
  return { c, vals: e.vals, vecs: e.vecs.map((v) => canon(norm(v))) };
}

function extent(X, list, axis, c) {
  let lo = Infinity, hi = -Infinity;
  for (const i of list) {
    const t = (X[3 * i] - c[0]) * axis[0] + (X[3 * i + 1] - c[1]) * axis[1] + (X[3 * i + 2] - c[2]) * axis[2];
    if (t < lo) lo = t;
    if (t > hi) hi = t;
  }
  return [lo, hi];
}

const centroid = (X, list) => {
  const c = [0, 0, 0];
  for (const i of list) { c[0] += X[3 * i]; c[1] += X[3 * i + 1]; c[2] += X[3 * i + 2]; }
  const n = list.length || 1;
  return [c[0] / n, c[1] / n, c[2] / n];
};

const smooth = (x) => x * x * (3 - 2 * x);
// How soft the material is, 0 (stiff plastic, metal, hard) .. 1 (rubber and softer), from its compliance. Amplitudes that
// scale with the form's size (squeeze, wobble, poke) are multiplied by it, so a soft Feel at amount 1 makes a big move on
// any form while a stiff one stays modest.
const softness = (c) => { const u = Math.min(1, Math.max(0, (c - 0.006) / (0.03 - 0.006))); return u * u * (3 - 2 * u); };
const easeFn = (kind) => (kind === 'lazy' ? smooth : (x) => 1 - Math.pow(1 - x, 3));

// ---------- scene helpers ----------
function sceneOf(sim, proxy, read, p) {
  const X = proxy.nodes, N = X.length / 3, bs = proxy.blockSize || proxy.size / 20;
  const regionNodes = (ids) => {
    const set = new Set(ids);
    const out = [];
    for (let i = 0; i < N; i++) if (set.has(proxy.regionOfNode[i])) out.push(i);
    return out;
  };
  const all = Array.from({ length: N }, (_, i) => i);
  const target = (kinds, extra = []) => {
    const w = p.where && p.where.region;
    if (w !== undefined && w !== null) { const l = regionNodes([w]); if (l.length) return l; }
    const ids = read.regions.filter((r) => kinds.includes(r.kind)).map((r) => r.id).concat(extra.map((r) => r.id));
    const l = ids.length ? regionNodes(ids) : [];
    return l.length >= 4 ? l : all;
  };
  const feelAt = (i) => sim.nodeFeel[i];
  const meanFeel = (list, key) => { let s = 0; for (const i of list) s += feelAt(i)[key]; return s / (list.length || 1); };
  return { X, N, bs, size: proxy.size, all, target, feelAt, meanFeel, regionNodes, sim, proxy, read, p };
}

const slab = (X, list, axis, c, side, thick) => {
  const [lo, hi] = extent(X, list, axis, c);
  return list.filter((i) => {
    const t = (X[3 * i] - c[0]) * axis[0] + (X[3 * i + 1] - c[1]) * axis[1] + (X[3 * i + 2] - c[2]) * axis[2];
    return side < 0 ? t <= lo + thick : t >= hi - thick;
  });
};

// Oriented end frame of a long form: axis, two end slabs, which one is held by default.
function ends(S, list, fracThick = 0.12) {
  const pc = pca(S.X, list);
  const ax = pc.vecs[0];
  const [lo, hi] = extent(S.X, list, ax, pc.c);
  const thick = Math.max(fracThick * (hi - lo), 0.75 * S.bs);
  const A = slab(S.X, list, ax, pc.c, -1, thick), B = slab(S.X, list, ax, pc.c, 1, thick);
  // hold the narrower end (handle); tie -> the end lower along the canonical axis
  let heldIsA = A.length <= B.length;
  if (Math.abs(A.length - B.length) <= 0.3 * Math.max(A.length, B.length)) heldIsA = true;
  return { pc, ax, A, B, heldIsA, length: hi - lo, lo, hi };
}

function bendDirFor(S, ax, pc, isRound) {
  let d;
  if (!isRound) { d = pc.vecs[2]; if (dot(d, ax) > 0.99) d = pc.vecs[1]; }
  else {
    const up = [0, 1, 0];
    d = sub(up, ax.map((a) => a * dot(up, ax)));
    if (Math.hypot(...d) < 0.2) d = sub([1, 0, 0], ax.map((a) => a * ax[0]));
  }
  d = sub(d, ax.map((a) => a * dot(d, ax)));
  d = norm(d);
  if (d[1] < -1e-6 || (Math.abs(d[1]) <= 1e-6 && d[0] < 0)) d = [-d[0], -d[1], -d[2]];
  return d;
}

function pack(S, list) {
  const idx = Uint32Array.from(list);
  const tg = new Float32Array(3 * idx.length);
  idx.forEach((n, k) => { tg[3 * k] = S.X[3 * n]; tg[3 * k + 1] = S.X[3 * n + 1]; tg[3 * k + 2] = S.X[3 * n + 2]; });
  return { idx, tg };
}

// Squeeze of a long form: every node of the form is driven (a smooth, volume-keeping field), no palm patch.
function squeezeAxial(S, list, pc, a1, len, l1) {
  const soft = softness(S.meanFeel(list, 'compliance'));
  const cMax = Math.min(0.62, S.p.amount * (0.04 + 0.26 * soft)); // amount 1: shortens 30 % of its length (soft), 4 % (stiff)
  const mid = 0.5 * (l1[0] + l1[1]);
  const d = pack(S, list);
  const sn = list.map((n) => 2 * ((S.X[3 * n] - pc.c[0]) * a1[0] + (S.X[3 * n + 1] - pc.c[1]) * a1[1] + (S.X[3 * n + 2] - pc.c[2]) * a1[2] - mid) / len);
  return {
    holds: null,
    update(t, env) {
      const c = cMax * env.e;
      const b = 1 / Math.sqrt(Math.max(1 - c, 0.2)) - 1;
      for (let k = 0; k < d.idx.length; k++) {
        const n = d.idx[k], x = S.X[3 * n], y = S.X[3 * n + 1], z = S.X[3 * n + 2];
        const rx = x - pc.c[0], ry = y - pc.c[1], rz = z - pc.c[2];
        const ta = rx * a1[0] + ry * a1[1] + rz * a1[2];
        const cs = Math.cos(0.5 * Math.PI * Math.max(-1, Math.min(1, sn[k])));
        const lat = 1 + b * (0.6 + 0.8 * cs * cs); // barrel: more bulge mid-length, mean 1
        const sh = -c * (ta - mid); // shorten toward the middle of the form
        const px = rx - ta * a1[0], py = ry - ta * a1[1], pz = rz - ta * a1[2];
        d.tg[3 * k] = pc.c[0] + a1[0] * (ta + sh) + px * lat;
        d.tg[3 * k + 1] = pc.c[1] + a1[1] * (ta + sh) + py * lat;
        d.tg[3 * k + 2] = pc.c[2] + a1[2] * (ta + sh) + pz * lat;
      }
      S.sim.setDriven(d.idx, d.tg);
    },
  };
}

// ---------- verb makers: (S) -> { holds, update(t, env) } ----------
const MAKE = {
  squeeze(S) {
    const list = S.target(KINDS.squeeze, S.read.regions.filter((r) => isBlockLike(r) || r.kind === 'bar' || r.kind === 'strand'));
    const pc = pca(S.X, list);
    // press between flat plates along world X or Z, whichever is narrower
    const ex = extent(S.X, list, [1, 0, 0], pc.c), ez = extent(S.X, list, [0, 0, 1], pc.c);
    const ax = (ex[1] - ex[0]) <= (ez[1] - ez[0]) ? [1, 0, 0] : [0, 0, 1];
    const [lo, hi] = extent(S.X, list, ax, pc.c);
    // A long form (bar, strand, tube, limb at least 2.5x longer than wide) is pressed end to end instead: it shortens along
    // its long axis, with a volume-keeping bulge across (it is too slim to flatten between palms).
    {
      const a1 = pc.vecs[0], l1 = extent(S.X, list, a1, pc.c), l2 = extent(S.X, list, pc.vecs[1], pc.c), l3 = extent(S.X, list, pc.vecs[2], pc.c);
      const len = l1[1] - l1[0], wid = Math.max(l2[1] - l2[0], l3[1] - l3[0], 1e-9);
      if (len >= 2.5 * wid) return squeezeAxial(S, list, pc, a1, len, l1);
    }
    const ext = hi - lo, zone = Math.max(0.35 * ext, 1.6 * S.bs);
    // Two soft palms. Each drives the nodes of its end zone with a displacement that is a smooth bump in the
    // lateral distance from the press axis (zero slope at the patch edge) and fades smoothly into the form
    // along the axis; the axial squash is paired with the lateral swell that keeps the volume. There is no
    // flat plate and no clamp: the patch edge is left to the solver.
    const axisOf = (n) => (S.X[3 * n] - pc.c[0]) * ax[0] + (S.X[3 * n + 1] - pc.c[1]) * ax[1] + (S.X[3 * n + 2] - pc.c[2]) * ax[2];
    const latOf = (n) => { const t = axisOf(n); return Math.hypot(S.X[3 * n] - pc.c[0] - t * ax[0], S.X[3 * n + 1] - pc.c[1] - t * ax[1], S.X[3 * n + 2] - pc.c[2] - t * ax[2]); };
    let rl = 0;
    for (const n of list) rl = Math.max(rl, latOf(n));
    const rc = Math.max(0.8 * rl, 1.5 * S.bs);
    const sel = [], side = [], gw = [], ww = [];
    for (const n of list) {
      const t = axisOf(n);
      const u = Math.min(t - lo, hi - t) / zone;
      const rho = latOf(n) / rc;
      if (u >= 1 || rho >= 1) continue;
      const g = (1 - u) * (1 - u) * (1 + 2 * u); // 1 at the surface, zero slope at the inner edge
      const w = (1 - rho * rho) * (1 - rho * rho);
      sel.push(n); side.push(t - lo < hi - t ? 1 : -1); gw.push(g); ww.push(w);
    }
    const d = pack(S, sel);
    const depth = Math.min(S.p.amount, 2.2) * 0.18 * ext * (1 + 0.15 * softness(S.meanFeel(list, 'compliance'))); // amount 1: each palm goes 18 % of the dimension (21 % on a soft form)
    return {
      holds: null,
      update(t, env) {
        const e = env.e * depth;
        for (let k = 0; k < d.idx.length; k++) {
          const n = d.idx[k];
          const lam = Math.max(0.4, 1 - e * ww[k] / zone);
          const ls = 1.3 * (1 / Math.sqrt(lam) - 1) * gw[k];
          const rx = S.X[3 * n] - pc.c[0], ry = S.X[3 * n + 1] - pc.c[1], rz = S.X[3 * n + 2] - pc.c[2];
          const ta = rx * ax[0] + ry * ax[1] + rz * ax[2];
          const push = side[k] * e * gw[k] * ww[k];
          d.tg[3 * k] = S.X[3 * n] + ax[0] * push + (rx - ta * ax[0]) * ls;
          d.tg[3 * k + 1] = S.X[3 * n + 1] + ax[1] * push + (ry - ta * ax[1]) * ls;
          d.tg[3 * k + 2] = S.X[3 * n + 2] + ax[2] * push + (rz - ta * ax[2]) * ls;
        }
        S.sim.setDriven(d.idx, d.tg);
      },
    };
  },

  poke(S) {
    const list = S.target(KINDS.poke);
    let pn = -1;
    const wp = S.p.where && S.p.where.point;
    if (wp) {
      let bd = Infinity;
      for (const i of list) { const dd = Math.hypot(S.X[3 * i] - wp[0], S.X[3 * i + 1] - wp[1], S.X[3 * i + 2] - wp[2]); if (dd < bd) { bd = dd; pn = i; } }
    } else {
      const c = centroid(S.X, list);
      let by = -Infinity, bd = Infinity;
      for (const i of list) {
        const y = S.X[3 * i + 1], dd = Math.hypot(S.X[3 * i] - c[0], S.X[3 * i + 2] - c[2]);
        if (y > by + 1e-9 || (Math.abs(y - by) <= 1e-9 && dd < bd)) { by = y; bd = dd; pn = i; }
      }
    }
    const P = [S.X[3 * pn], S.X[3 * pn + 1], S.X[3 * pn + 2]];
    const nb = list.filter((i) => i !== pn && Math.hypot(S.X[3 * i] - P[0], S.X[3 * i + 1] - P[1], S.X[3 * i + 2] - P[2]) < 2.3 * S.bs);
    let dir = nb.length ? norm(sub(centroid(S.X, nb), P)) : [0, -1, 0];
    const [lo, hi] = extent(S.X, list, dir, P);
    const thin = hi - lo < 3.2 * S.bs;
    if (thin) dir = [0, 1, 0]; // too thin to press into the floor: lift the spot instead
    // A round fingertip: a smooth spherical bump of displacement. The depth stays below about 0.4 of the radius so
    // the bump never folds the surface over itself.
    const R = Math.max(2.2 * S.bs, thin ? 0.2 * S.size : 0.3 * (hi - lo));
    const near = list.filter((i) => Math.hypot(S.X[3 * i] - P[0], S.X[3 * i + 1] - P[1], S.X[3 * i + 2] - P[2]) < R);
    const depth = Math.min(S.p.amount, 2.2) * 0.4 * R;
    const fall = near.map((i) => { const r = Math.hypot(S.X[3 * i] - P[0], S.X[3 * i + 1] - P[1], S.X[3 * i + 2] - P[2]) / R; return (1 - r * r) * (1 - r * r); });
    const d = pack(S, near);
    let minY = Infinity;
    for (const i of list) minY = Math.min(minY, S.X[3 * i + 1]);
    const nearSet = new Set(near);
    const holds = thin ? null : Uint32Array.from(list.filter((i) => S.X[3 * i + 1] <= minY + 0.51 * S.bs && !nearSet.has(i)));
    return {
      holds,
      update(t, env) {
        const e = env.e * depth;
        for (let k = 0; k < d.idx.length; k++) for (let a = 0; a < 3; a++) d.tg[3 * k + a] = S.X[3 * d.idx[k] + a] + dir[a] * e * fall[k];
        S.sim.setDriven(d.idx, d.tg);
      },
    };
  },

  bend(S) {
    const list = S.target(KINDS.bend);
    const E = ends(S, list);
    const round = S.read.regions.some((r) => r.kind === 'strand' || r.kind === 'tube') && !S.read.regions.some((r) => r.kind === 'plate');
    const bd = bendDirFor(S, E.ax, E.pc, round);
    const held = E.heldIsA ? E.A : E.B, mov = E.heldIsA ? E.B : E.A;
    const a = E.heldIsA ? E.ax : E.ax.map((v) => -v);
    const hz = norm(cross(a, bd));
    const cA = centroid(S.X, held), cB = centroid(S.X, mov);
    const L = Math.hypot(...sub(cB, cA));
    const limit = S.meanFeel(list, 'bendLimitDeg') * Math.PI / 180;
    const phiMax = Math.min(S.p.amount * Math.min(limit, 2.1), 2.9);
    const d = pack(S, mov);
    return {
      holds: Uint32Array.from(held),
      update(t, env) {
        const phi = phiMax * env.e;
        const k = phi < 1e-6 ? [L, 0] : [L * Math.sin(phi) / phi, L * (1 - Math.cos(phi)) / phi];
        const nc = [cA[0] + a[0] * k[0] + bd[0] * k[1], cA[1] + a[1] * k[0] + bd[1] * k[1], cA[2] + a[2] * k[0] + bd[2] * k[1]];
        const tmp = [0, 0, 0], o3 = [0, 0, 0];
        for (let q = 0; q < d.idx.length; q++) {
          const n = d.idx[q];
          tmp[0] = S.X[3 * n]; tmp[1] = S.X[3 * n + 1]; tmp[2] = S.X[3 * n + 2];
          rotateInto(o3, 0, tmp, cB, hz, phi);
          d.tg[3 * q] = nc[0] + o3[0] - cB[0]; d.tg[3 * q + 1] = nc[1] + o3[1] - cB[1]; d.tg[3 * q + 2] = nc[2] + o3[2] - cB[2];
        }
        S.sim.setDriven(d.idx, d.tg);
      },
    };
  },

  twist(S) {
    const list = S.target(KINDS.twist, elongatedBlobs(S.read));
    const E = ends(S, list);
    const held = E.heldIsA ? E.A : E.B, mov = E.heldIsA ? E.B : E.A;
    const cB = centroid(S.X, mov);
    const limit = Math.min(S.meanFeel(list, 'bendLimitDeg') * 1.2, 200) * Math.PI / 180;
    const psiMax = Math.min(S.p.amount * limit, 4.2);
    const d = pack(S, mov);
    return {
      holds: Uint32Array.from(held),
      update(t, env) {
        const o3 = [0, 0, 0], tmp = [0, 0, 0];
        for (let q = 0; q < d.idx.length; q++) {
          const n = d.idx[q];
          tmp[0] = S.X[3 * n]; tmp[1] = S.X[3 * n + 1]; tmp[2] = S.X[3 * n + 2];
          rotateInto(o3, 0, tmp, cB, E.ax, psiMax * env.e);
          d.tg[3 * q] = o3[0]; d.tg[3 * q + 1] = o3[1]; d.tg[3 * q + 2] = o3[2];
        }
        S.sim.setDriven(d.idx, d.tg);
      },
    };
  },

  stretch(S) {
    const list = S.target(KINDS.stretch);
    const E = ends(S, list);
    const held = E.heldIsA ? E.A : E.B, mov = E.heldIsA ? E.B : E.A;
    const a = E.heldIsA ? E.ax : E.ax.map((v) => -v);
    const reach = 0.04 + 0.5 * S.meanFeel(list, 'stretch');
    const delta = Math.min(S.p.amount, 2.5) * reach * E.length;
    const d = pack(S, mov);
    return {
      holds: Uint32Array.from(held),
      update(t, env) {
        for (let q = 0; q < d.idx.length; q++) for (let c = 0; c < 3; c++) d.tg[3 * q + c] = S.X[3 * d.idx[q] + c] + a[c] * delta * env.e;
        S.sim.setDriven(d.idx, d.tg);
      },
    };
  },

  flex(S) {
    const fls = S.read.flexLines || [];
    let fl = fls.find((f) => S.p.where && f.id === S.p.where.flexLine) || fls[0];
    if (S.p.where && S.p.where.point && !(S.p.where.flexLine !== undefined)) {
      let bd = Infinity;
      for (const f of fls) { const dd = Math.hypot(...sub(f.point, S.p.where.point)); if (dd < bd) { bd = dd; fl = f; } }
    }
    if (!fl) throw new Error('flex: no flex line');
    return makeHinge(S, fl, false);
  },

  sag(S) {
    const list = S.target(KINDS.sag);
    const E = ends(S, list, 0.08);
    const k = 6 * S.p.amount;
    // the held ends are lifted by hand; the span between them hangs and sags under raised gravity
    const heldList = S.p.holds ? Array.from(S.p.holds) : [...E.A, ...E.B];
    const d = pack(S, heldList);
    const lift = S.p.amount * 0.15 * S.size;
    return {
      holds: null,
      update(t, env) {
        for (let q = 0; q < d.idx.length; q++) { d.tg[3 * q] = S.X[3 * d.idx[q]]; d.tg[3 * q + 1] = S.X[3 * d.idx[q] + 1] + lift * env.e; d.tg[3 * q + 2] = S.X[3 * d.idx[q] + 2]; }
        S.sim.setDriven(d.idx, d.tg);
        S.sim.gravityScale = 1 + k * env.e;
      },
    };
  },

  dangle(S) {
    const regs = S.read.regions.filter((r) => KINDS.dangle.includes(r.kind));
    const ids = regs.map((r) => r.id);
    let list = ids.length ? S.regionNodes(ids) : S.all;
    if (S.p.where && S.p.where.region !== undefined && S.p.where.region !== null) { const l = S.regionNodes([S.p.where.region]); if (l.length) list = l; }
    if (list.length < 4) list = S.all;
    const E = ends(S, list, 0.08);
    let ylo = Infinity, yhi = -Infinity;
    for (const i of list) { ylo = Math.min(ylo, S.X[3 * i + 1]); yhi = Math.max(yhi, S.X[3 * i + 1]); }
    let held;
    if (yhi - ylo > 3 * S.bs) {
      // a standing form (loop, coil, strap) hangs from its highest point
      let top = list[0];
      for (const i of list) if (S.X[3 * i + 1] > S.X[3 * top + 1] + 1e-9) top = i;
      held = list.filter((i) => Math.hypot(S.X[3 * i] - S.X[3 * top], S.X[3 * i + 1] - S.X[3 * top + 1], S.X[3 * i + 2] - S.X[3 * top + 2]) <= 1.6 * S.bs);
    } else {
      const meanY = (l) => l.reduce((s, i) => s + S.X[3 * i + 1], 0) / l.length;
      held = meanY(E.A) >= meanY(E.B) ? E.A : E.B;
    }
    let side = cross(E.ax, [0, 1, 0]);
    if (Math.hypot(...side) < 0.2) side = [1, 0, 0];
    side = norm(side);
    const amp = S.p.amount * 0.12 * S.size;
    const cyc = Math.max(2, Math.round(1.5 * S.p.speed * S.p.duration));
    const d = pack(S, held);
    return {
      holds: null,
      update(t, env) {
        const off = amp * env.e * Math.sin(2 * Math.PI * cyc * t / S.p.duration);
        for (let q = 0; q < d.idx.length; q++) for (let c = 0; c < 3; c++) d.tg[3 * q + c] = S.X[3 * d.idx[q] + c] + side[c] * off;
        S.sim.setDriven(d.idx, d.tg);
        S.sim.drag = 2.0;
      },
    };
  },

  wobble(S) { return wobbleMake(S, false); },
  jelly(S) { return wobbleMake(S, true); },
  hop(S) { return hopMake(S); },

  step(S) {
    const fl = (S.read.flexLines || []).find((f) => isBallLine(f, S.read));
    if (!fl) throw new Error('step: no footwear ball line');
    return makeHinge(S, fl, true);
  },
};

function wobbleMake(S, jelly) {
  {
    const list = S.target(KINDS.wobble);
    const pc = pca(S.X, list);
    const a1 = pc.vecs[0], a2 = pc.vecs[1];
    const h1 = Math.max(extent(S.X, list, a1, pc.c).map(Math.abs).reduce((a, b) => Math.max(a, b)), S.bs);
    const h2 = Math.max(extent(S.X, list, a2, pc.c).map(Math.abs).reduce((a, b) => Math.max(a, b)), S.bs);
    const eps = S.meanFeel(list, 'compliance');
    const V = Math.min(S.p.amount, 2.5) * (1 + (jelly ? 0.9 : 0.4) * softness(eps)) * Math.min(0.3 * Math.sqrt(GRAVITY * S.size / eps), 1.0 * Math.sqrt(GRAVITY * S.size));
    let minY = Infinity;
    for (const i of list) minY = Math.min(minY, S.X[3 * i + 1]);
    // nodes resting on the floor are not kicked: contact friction would slide the whole form
    let kicked = list.filter((i) => S.X[3 * i + 1] > minY + 0.6 * S.bs);
    if (kicked.length < 4) kicked = list;
    const idx = Uint32Array.from(kicked);
    const all3 = Uint32Array.from(list);
    // A soft form also sways as a whole: a smooth, mean-free displacement field (ends against the middle for a long form, a
    // stretch-and-squash for a compact one) with a decaying overshoot, about 6 % of the form's length (peak) at amount 1 and zero at the
    // start and end of the period (so loops close). Stiff forms keep only the kick above.
    // a jelly sway is limited by the stiffest region it carries: a stiff tube on a soft blob swings gently, a uniform soft part swings hard
    const epsMin = Math.min(...list.map((i) => S.feelAt(i).compliance));
    const sway = jelly ? Math.min(1, 0.2 + softness(epsMin)) : softness(eps);
    const swayD = pack(S, list);
    const e1 = extent(S.X, list, a1, pc.c), e2 = extent(S.X, list, a2, pc.c);
    const len1 = e1[1] - e1[0], len2 = Math.max(e2[1] - e2[0], 1e-9);
    const longForm = len1 >= 1.6 * len2;
    const pn = list.map((i) => {
      const px = S.X[3 * i] - pc.c[0], py = S.X[3 * i + 1] - pc.c[1], pz = S.X[3 * i + 2] - pc.c[2];
      return [(px * a1[0] + py * a1[1] + pz * a1[2]) / h1, (px * a2[0] + py * a2[1] + pz * a2[2]) / h2];
    });
    const swayDir = (() => { const a3 = cross(a1, a2); const d = longForm ? (Math.abs(a2[1]) >= Math.abs(a3[1]) ? a2 : a3) : a2; return d[1] < 0 ? d.map((v) => -v) : d; })();
    const ampSway = Math.min(S.p.amount, 3) * sway * (jelly ? 0.085 : 0.075) * Math.max(len1, jelly ? 2.5 * len2 : 0);
    return {
      holds: null,
      update(t, env) {
        if (sway > 0.01) {
          const ph = Math.min(1, Math.max(0, env.phase));
          const g = jelly ? 1.9 * Math.sin(4 * Math.PI * ph) * Math.exp(-3 * ph) * (ph < 1 ? 1 : 0) : 1.75 * Math.sin(4 * Math.PI * ph) * Math.exp(-2.2 * ph) * (ph < 1 ? 1 : 0);
          for (let q = 0; q < swayD.idx.length; q++) {
            const [r1, r2] = pn[q];
            let f1 = 0, f2 = 0, f3 = 0;
            if (longForm) { const c = (3 * r1 * r1 - 1) / 2; f3 = c * g * ampSway; }
            else { f1 = r1 * g * ampSway; f2 = -r2 * g * ampSway; }
            const n = swayD.idx[q];
            for (let c = 0; c < 3; c++) swayD.tg[3 * q + c] = S.X[3 * n + c] + a1[c] * f1 + a2[c] * f2 + swayDir[c] * f3;
          }
          S.sim.setDriven(swayD.idx, swayD.tg);
        }
        // a light hand keeps the form from sliding: pull the horizontal drift of the whole form back
        const dyn = S.sim.x;
        let mx = 0, mz = 0;
        for (let q = 0; q < all3.length; q++) { mx += dyn[3 * all3[q]] - S.X[3 * all3[q]]; mz += dyn[3 * all3[q] + 2] - S.X[3 * all3[q] + 2]; }
        mx /= all3.length; mz /= all3.length;
        for (let i = 0; i < S.N; i++) { dyn[3 * i] -= 0.15 * mx; dyn[3 * i + 2] -= 0.15 * mz; }
        if (S.p.loop === 'once' && env.t > 0.1) S.sim.homing = 3; // the kick rings down toward the rest pose
        if (!env.kick) return;
        const vv = S.sim.v;
        const acc = [0, 0, 0];
        for (let q = 0; q < idx.length; q++) {
          const n = idx[q];
          const px = S.X[3 * n] - pc.c[0], py = S.X[3 * n + 1] - pc.c[1], pz = S.X[3 * n + 2] - pc.c[2];
          const r1 = (px * a1[0] + py * a1[1] + pz * a1[2]) / h1, r2 = (px * a2[0] + py * a2[1] + pz * a2[2]) / h2;
          for (let c = 0; c < 3; c++) { const dv = V * (r1 * a1[c] - r2 * a2[c]); vv[3 * n + c] += dv; acc[c] += dv / idx.length; }
        }
        for (let q = 0; q < idx.length; q++) for (let c = 0; c < 3; c++) vv[3 * idx[q] + c] -= acc[c];
      },
    };
  }
}

// ---------- hop: an arc with stretch on takeoff and squash on landing, sized to the form ----------
// Every node is driven to the form's rest pose, scaled about the middle of its footprint and lifted. The height is
// 0.8 of the form's own height (at least 0.35 of its size), so a bolt-sized part and a shoe both clear the ground by
// what they are. Crouch, takeoff stretch, a slight stretch that eases off on the way up, landing squash and a decaying
// rebound all keep the volume (width goes as 1/sqrt(height scale)).
function hopMake(S) {
  const X = S.X, all = S.all;
  let mn = [Infinity, Infinity, Infinity], mx = [-Infinity, -Infinity, -Infinity];
  for (const i of all) for (let a = 0; a < 3; a++) { mn[a] = Math.min(mn[a], X[3 * i + a]); mx[a] = Math.max(mx[a], X[3 * i + a]); }
  const height = Math.max(mx[1] - mn[1], 1e-9);
  const rise = S.p.amount * Math.max(0.8 * height, 0.35 * S.size);
  const cx = 0.5 * (mn[0] + mx[0]), cz = 0.5 * (mn[2] + mx[2]), y0 = mn[1];
  const squashAmt = Math.min(0.5, 0.28 * S.p.amount), stretchAmt = Math.min(0.5, 0.22 * S.p.amount);
  const d = pack(S, all);
  const prof = (ph) => {
    // sy: height scale, lift: fraction of the rise
    if (ph < 0.2) { const u = smooth(ph / 0.2); return { sy: 1 - squashAmt * u, lift: 0 }; }          // crouch
    if (ph < 0.3) { const u = smooth((ph - 0.2) / 0.1); return { sy: 1 - squashAmt + (squashAmt + stretchAmt) * u, lift: 0 }; } // takeoff stretch
    if (ph < 0.7) { const u = (ph - 0.3) / 0.4; return { sy: 1 + stretchAmt * (1 - smooth(u)) * (1 - 0.3 * u), lift: 4 * u * (1 - u) }; } // arc
    if (ph < 0.8) { const u = smooth((ph - 0.7) / 0.1); return { sy: 1 - squashAmt * 1.15 * u, lift: 0 }; } // landing squash
    const u = (ph - 0.8) / 0.2;
    return { sy: 1 - squashAmt * 1.15 * (1 - u) * Math.cos(2.5 * Math.PI * u) * Math.exp(-1.5 * u) - 0 * u, lift: 0 }; // rebound, settles at 1
  };
  return {
    holds: null,
    update(t, env) {
      const ph = Math.min(1, Math.max(0, env.phase));
      const { sy, lift } = prof(ph);
      const sh = 1 / Math.sqrt(Math.max(sy, 0.2));
      const up = rise * lift;
      for (let q = 0; q < d.idx.length; q++) {
        const n = d.idx[q];
        d.tg[3 * q] = cx + (X[3 * n] - cx) * sh;
        d.tg[3 * q + 1] = y0 + (X[3 * n + 1] - y0) * sy + up;
        d.tg[3 * q + 2] = cz + (X[3 * n + 2] - cz) * sh;
      }
      S.sim.setDriven(d.idx, d.tg);
    },
  };
}

// Hinge about a flex line: rigid sides, a free zone in between. step = footwear cycle on top of it.
function makeHinge(S, fl, gait) {
  const X = S.X;
  const all = S.all;
  const pcAll = pca(X, all);
  const rA = S.read.regions.find((r) => r.id === fl.between[0]), rB = S.read.regions.find((r) => r.id === fl.between[1]);
  let d;
  if (!gait && rA && rB && fl.between[0] !== fl.between[1]) d = sub(rB.centroid, rA.centroid);
  else d = pcAll.vecs[0];
  d = [d[0], gait ? 0 : d[1], d[2]];
  if (Math.hypot(...d) < 1e-9) d = pcAll.vecs[0];
  d = norm(d);
  const axis = norm(fl.axis);
  const P = fl.point;
  const s = new Float32Array(S.N);
  let smin = Infinity, smax = -Infinity;
  for (const i of all) {
    s[i] = (X[3 * i] - P[0]) * d[0] + (X[3 * i + 1] - P[1]) * d[1] + (X[3 * i + 2] - P[2]) * d[2];
    smin = Math.min(smin, s[i]); smax = Math.max(smax, s[i]);
  }
  // free zone around the hinge: at least as wide as the form is thick there, so a fold does not crush it
  let nlo = Infinity, nhi = -Infinity;
  const nrm = norm(fl.normal);
  for (const i of all) {
    if (Math.abs(s[i]) > 2.5 * S.bs) continue;
    const t = (X[3 * i] - P[0]) * nrm[0] + (X[3 * i + 1] - P[1]) * nrm[1] + (X[3 * i + 2] - P[2]) * nrm[2];
    nlo = Math.min(nlo, t); nhi = Math.max(nhi, t);
  }
  const localThick = Math.max(nhi - nlo, S.bs);
  const sideLen = Math.min(-smin, smax);
  const zone = Math.max(1.3 * S.bs, Math.min(Math.max(0.05 * S.size, gait ? 0 : 0.9 * localThick), 0.4 * sideLen));
  const side1 = all.filter((i) => s[i] > zone), side0 = all.filter((i) => s[i] < -zone);
  let movSide, heldSide;
  if (gait) {
    // the heel side is the longer side; the toe side stays flat during toe-off
    const heelIsNeg = -smin >= smax;
    heldSide = heelIsNeg ? side1 : side0; movSide = heelIsNeg ? side0 : side1;
  } else {
    const kindOf = (r) => (r ? r.kind : '');
    const handle = (r) => ['bar', 'strand'].includes(kindOf(r));
    let heldIs1;
    if (rA && rB && fl.between[0] !== fl.between[1] && handle(rA) !== handle(rB)) heldIs1 = handle(rB);
    else heldIs1 = side1.length > side0.length;
    heldSide = heldIs1 ? side1 : side0; movSide = heldIs1 ? side0 : side1;
  }
  const heldSet = new Set(S.p.holds || []);
  // flex: the hinge zone is driven too, turned by a smooth ramp of the angle (no kink where it meets the rigid sides);
  // the step gait keeps a free zone
  const movSign = movSide.length && s[movSide[0]] > 0 ? 1 : -1;
  const zoneNodes = gait ? [] : all.filter((i) => Math.abs(s[i]) <= zone && !heldSet.has(i));
  const movList = (S.p.holds ? movSide.filter((i) => !heldSet.has(i)) : movSide).concat(zoneNodes);
  const ramp = movList.map((i) => { const u = Math.min(1, Math.max(0, (movSign * s[i] + zone) / (2 * zone))); return u * u * (3 - 2 * u); });
  let far = movList[0], fs = 0;
  for (const i of movList) if (Math.abs(s[i]) > fs) { fs = Math.abs(s[i]); far = i; }
  const farP = [X[3 * far], X[3 * far + 1], X[3 * far + 2]];
  const probe = [0, 0, 0];
  rotateInto(probe, 0, farP, P, axis, 0.2);
  const sgn = dot(sub(probe, farP), norm(fl.normal)) >= 0 ? 1 : -1;
  const hingeIdx = [...all].sort((p, q) => Math.abs(s[p]) - Math.abs(s[q]))[0];
  const limit = Math.min(S.feelAt(hingeIdx).bendLimitDeg, 110) * Math.PI / 180;
  const phiMax = S.p.amount * (gait ? limit : Math.min(limit, 1.1 * zone / localThick));
  const d1 = pack(S, movList);

  if (!gait) {
    return {
      holds: Uint32Array.from(S.p.holds || heldSide),
      update(t, env) {
        const tmp = [0, 0, 0], o3 = [0, 0, 0];
        for (let q = 0; q < d1.idx.length; q++) {
          const n = d1.idx[q];
          tmp[0] = X[3 * n]; tmp[1] = X[3 * n + 1]; tmp[2] = X[3 * n + 2];
          rotateInto(o3, 0, tmp, P, axis, sgn * phiMax * env.e * ramp[q]);
          d1.tg[3 * q] = o3[0]; d1.tg[3 * q + 1] = o3[1]; d1.tg[3 * q + 2] = o3[2];
        }
        S.sim.setDriven(d1.idx, d1.tg);
      },
    };
  }

  // gait: toe-up about the heel pivot (strike), flat, heel-lift about the ball line (toe-off)
  let minY = Infinity;
  for (const i of all) minY = Math.min(minY, X[3 * i + 1]);
  const heelDir = movSide.length ? movSide : all;
  let hp = heelDir[0], hs = -Infinity;
  for (const i of heelDir) if (Math.abs(s[i]) > hs) { hs = Math.abs(s[i]); hp = i; }
  const heelPivot = [X[3 * hp], minY, X[3 * hp + 2]];
  const ballPivot = [P[0], minY, P[2]];
  // signs: toe-up lifts the toe side, heel-lift lifts the heel side
  const toeSide = heldSide.length ? heldSide : all;
  let tp = toeSide[0], ts = -1;
  for (const i of toeSide) if (Math.abs(s[i]) > ts) { ts = Math.abs(s[i]); tp = i; }
  const sgnOf = (pivot, pt) => { const q = [0, 0, 0]; rotateInto(q, 0, pt, pivot, axis, 0.1); return q[1] >= pt[1] ? 1 : -1; };
  const sToe = sgnOf(heelPivot, [X[3 * tp], X[3 * tp + 1], X[3 * tp + 2]]);
  const sHeel = sgnOf(ballPivot, [X[3 * hp], X[3 * hp + 1], X[3 * hp + 2]]);
  const driven = [...heldSide, ...movSide];
  const dd = pack(S, driven);
  const nHeld = heldSide.length;
  const toeMax = S.p.amount * 0.45, heelMax = S.p.amount * 0.75;
  const bump = (u, a, b) => (u <= a || u >= b ? 0 : Math.pow(Math.sin(Math.PI * (u - a) / (b - a)), 2));
  return {
    holds: null,
    update(t, env) {
      const u = env.phase;
      const toe = toeMax * bump(u, 0.0, 0.3), heel = heelMax * bump(u, 0.5, 0.9);
      const tmp = [0, 0, 0], o1 = [0, 0, 0], o2 = [0, 0, 0];
      for (let q = 0; q < dd.idx.length; q++) {
        const n = dd.idx[q];
        tmp[0] = X[3 * n]; tmp[1] = X[3 * n + 1]; tmp[2] = X[3 * n + 2];
        if (q >= nHeld) { rotateInto(o1, 0, tmp, ballPivot, axis, sHeel * heel); tmp[0] = o1[0]; tmp[1] = o1[1]; tmp[2] = o1[2]; }
        rotateInto(o2, 0, tmp, heelPivot, axis, sToe * toe);
        dd.tg[3 * q] = o2[0]; dd.tg[3 * q + 1] = o2[1]; dd.tg[3 * q + 2] = o2[2];
      }
      S.sim.setDriven(dd.idx, dd.tg);
    },
  };
}

export const VERBS = {
  squeeze: { label: 'Squeeze', make: MAKE.squeeze },
  poke: { label: 'Poke', make: MAKE.poke },
  bend: { label: 'Bend', make: MAKE.bend },
  flex: { label: 'Flex', make: MAKE.flex },
  twist: { label: 'Twist', make: MAKE.twist },
  stretch: { label: 'Stretch', make: MAKE.stretch },
  sag: { label: 'Sag', make: MAKE.sag },
  dangle: { label: 'Dangle', make: MAKE.dangle },
  wobble: { label: 'Wobble', make: MAKE.wobble },
  jelly: { label: 'Jelly', make: MAKE.jelly },
  hop: { label: 'Hop', make: MAKE.hop },
  step: { label: 'Step', make: MAKE.step },
};

// ---------- clip generation ----------
function simulate(sim, proxy, read, verb, p, loop) {
  const D = p.duration, fps = p.fps;
  const spf = Math.max(1, Math.round(1 / fps / sim.dt));
  const dts = 1 / fps / spf;
  const ease = easeFn(p.ease);
  const nFrames = Math.round(D * fps) + 1;
  const S = sceneOf(sim, proxy, read, p);
  const snap = () => new Float32Array(sim.x);
  sim.reset();
  {
  const ctl = VERBS[verb].make(S);
  const holds = p.holds || ctl.holds;
  sim.setPins(holds && holds.length ? holds : null, null);
  // settle into the gravity pose before recording
  sim.drag = 15; sim.plastic = false;
  for (let i = 0; i < 30; i++) sim.step(sim.dt);
  sim.drag = 0.6; sim.plastic = true;
  sim.v.fill(0);

  const cycles = Math.max(1, Math.round(p.speed));
  const P = D / cycles;
  const T = (() => {
    let a = 0.3, h = 0.1, r = 0.25;
    const k = 1 / Math.max(p.speed, 0.05);
    let tot = (a + h + r) * k;
    const sc = tot > 0.85 ? 0.85 / tot : 1;
    return { a: a * k * sc * D, h: h * k * sc * D, r: r * k * sc * D };
  })();
  const tAct = T.a + T.h + T.r;
  const envAt = (t, first) => {
    if (loop) {
      const ph = (((t % P) + P) % P) / P;
      return { e: ease(0.5 - 0.5 * Math.cos(2 * Math.PI * ph)), phase: ph, kick: first, t };
    }
    let e = 0;
    if (t < T.a) e = ease(t / T.a);
    else if (t < T.a + T.h) e = 1;
    else if (t < tAct) e = 1 - ease((t - T.a - T.h) / T.r);
    return { e, phase: Math.min(1, t / tAct), kick: first, t };
  };
  // A plastic form is let go at the top of the move so the set stays; elastic forms retrace it.
  let memory = 0;
  for (let i = 0; i < sim.nodeCount; i++) memory += sim.nodeFeel[i].memory / sim.nodeCount;
  const plasticForm = memory > 0.05;
  const letGo = !loop && memory > 0.05 && ['squeeze', 'poke', 'bend', 'twist', 'stretch', 'flex'].includes(verb);
  let released = false;
  const run = (tStart, nSteps, rec, kickEvery) => {
    let t = tStart;
    const frames = [];
    let stepIdx = 0;
    if (rec) frames.push(snap());
    for (let f = 0; f < nSteps; f++) {
      for (let k = 0; k < spf; k++) {
        const kick = kickEvery ? (stepIdx % kickEvery === 0) : stepIdx === 0;
        if (!loop && !plasticForm && t >= tAct) sim.homing = 4;
        if (letGo && t >= T.a + T.h) { if (!released) { sim.setDriven(null, null); released = true; } } else ctl.update(t, envAt(t, kick && (loop || tStart === 0)));
        sim.step(dts);
        t += dts; stepIdx++;
      }
      if (rec) frames.push(snap());
    }
    return frames;
  };
  const kickEvery = loop ? Math.round(P / dts) : 0;
  if (loop) { // warm-up so the recorded period is the settled one
    const nPer = Math.max(2, Math.ceil(3 / P));
    run(0, Math.round(P * fps) * nPer, false, kickEvery);
  }
  let frames = run(0, nFrames - 1, true, kickEvery);
  if (loop) {
    const n = frames.length, m = Math.max(2, Math.round(0.2 * n));
    const f0 = frames[0];
    for (let j = n - m; j < n; j++) {
      const w = smooth(Math.min(1, (j - (n - m)) / (m - 1)));
      const fr = frames[j];
      for (let i = 0; i < fr.length; i++) fr[i] = fr[i] * (1 - w) + f0[i] * w;
    }
  }
  return frames;
  }
}

export function runVerb(sim, proxy, read, verbName, params = {}) {
  if (!VERBS[verbName]) throw new Error(`unknown verb ${verbName}`);
  const p = { amount: 0.6, speed: 1, ease: 'snappy', loop: 'once', duration: 2, fps: 30, ...params };
  let frames;
  if (p.loop === 'pingpong') {
    const half = simulate(sim, proxy, read, verbName, { ...p, duration: p.duration / 2 }, false);
    frames = half.concat(half.slice(0, -1).reverse());
  } else frames = simulate(sim, proxy, read, verbName, p, p.loop === 'loop');
  sim.reset();
  return { name: verbName, fps: p.fps, frames };
}
