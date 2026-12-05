// How big a model Wriggler takes, per environment, and the lighter copy it can make of one that is too big.
// Pure ES module (runs in Node and the browser). Counts are triangles; a copy keeps every part, colour and the silhouette.

/** Triangle limits. soft: past it, say so and offer a lighter copy. hard: past it, a lighter copy is required.
 *  target: the size a lighter copy aims for. Basis (desktop Chrome, see _verify/_size_table.mjs): reading, the proxy and the solver
 *  cost the same at any size; what grows is loading, picking (raycast), the per-frame deform and the GLB. Dragging stays at 60 fps
 *  and picking under 50 ms to about 400 k triangles, falls to 40 fps at 800 k and under 30 fps past 1.4 M; the GLB is 4 MB at
 *  100 k triangles and 30 MB at 800 k. The web page is the tightest (tablets and phones have less memory and slower CPUs): soft is
 *  half the smooth size, hard is where dragging reaches 40 fps. The Mac and Windows apps run the same page with more memory. */
export const LIMITS = {
  web: { softTris: 200000, hardTris: 800000, targetTris: 150000 },
  mac: { softTris: 300000, hardTris: 1200000, targetTris: 200000 },
  win: { softTris: 300000, hardTris: 1200000, targetTris: 200000 },
};

/** 'web', 'mac' or 'win'. The apps load the page from their own scheme (wriggler:// on the Mac, wriggler.localhost on
 *  Windows); `?env=` overrides it for tests. */
export function environment(loc = typeof location !== 'undefined' ? location : null) {
  if (!loc) return 'web';
  const q = /[?&]env=(web|mac|win)(?:&|$)/.exec(loc.search || '');
  if (q) return q[1];
  if (loc.protocol === 'wriggler:') return 'mac';
  if (/(^|\.)wriggler\.localhost$/.test(loc.hostname || '')) return 'win';
  return 'web';
}

/** The limits for an environment. `?limits=soft,hard,target` overrides all three (for tests). */
export function limitsFor(env = environment(), loc = typeof location !== 'undefined' ? location : null) {
  const base = { env, ...(LIMITS[env] || LIMITS.web) };
  const q = loc && /[?&]limits=(\d+),(\d+),(\d+)(?:&|$)/.exec(loc.search || '');
  return q ? { ...base, softTris: +q[1], hardTris: +q[2], targetTris: +q[3] } : base;
}

/** 'ok' under the soft limit, 'soft' between the limits, 'hard' past the hard one. */
export function verdict(tris, limits) { return tris > limits.hardTris ? 'hard' : tris > limits.softTris ? 'soft' : 'ok'; }

/** The size a lighter copy of `tris` triangles aims for. */
export function lighterTarget(tris, limits) { return Math.min(tris, limits.targetTris); }

/** "1.4 M", "380 k", "950" */
export function fmtTris(n) {
  if (n >= 1e6) return (n / 1e6).toFixed(n >= 1e7 ? 0 : 1) + ' M';
  if (n >= 1e4) return Math.round(n / 1e3) + ' k';
  if (n >= 1e3) return (n / 1e3).toFixed(1) + ' k';
  return String(n);
}

/** The plain-words message for a model over a limit. */
export function sizeMessage(tris, limits) {
  const v = verdict(tris, limits);
  if (v === 'ok') return '';
  const t = fmtTris(tris), s = fmtTris(limits.softTris), lt = fmtTris(lighterTarget(tris, limits));
  return v === 'hard'
    ? `This model has ${t} triangles. Wriggler takes up to ${fmtTris(limits.hardTris)} here, and works best under ${s}. A lighter copy of about ${lt} triangles keeps its shape and can be rigged.`
    : `This model has ${t} triangles. Wriggler works best under ${s}. A lighter copy of about ${lt} triangles keeps its shape and moves faster.`;
}

// ---------------------------------------------------------------------------------------------------------------
// The lighter copy: vertex clustering. Every vertex moves to the mean of its grid cell; a triangle whose corners land
// in three different cells survives, the rest collapse. Closed surfaces stay closed, parts and colours stay apart, and
// the result is deterministic. The cell size is solved in a few cheap counting passes.
// ---------------------------------------------------------------------------------------------------------------
function clusterPrim(P, I, t0, nT, target) {
  const verts = new Map(); // old vertex -> local slot, in first-use order
  const local = new Uint32Array(nT * 3);
  const order = [];
  for (let k = 0; k < nT * 3; k++) {
    const v = I[t0 * 3 + k];
    let s = verts.get(v);
    if (s === undefined) { s = order.length; verts.set(v, s); order.push(v); }
    local[k] = s;
  }
  const nV = order.length;
  let mnx = Infinity, mny = Infinity, mnz = Infinity, mxx = -Infinity, mxy = -Infinity, mxz = -Infinity;
  for (let s = 0; s < nV; s++) {
    const o = order[s] * 3, x = P[o], y = P[o + 1], z = P[o + 2];
    if (x < mnx) mnx = x; if (y < mny) mny = y; if (z < mnz) mnz = z;
    if (x > mxx) mxx = x; if (y > mxy) mxy = y; if (z > mxz) mxz = z;
  }
  const ex = Math.max(mxx - mnx, 1e-9), ey = Math.max(mxy - mny, 1e-9), ez = Math.max(mxz - mnz, 1e-9), diag = Math.hypot(ex, ey, ez);
  const key = new Float64Array(nV);
  const setKeys = (h) => {
    const nx = Math.floor(ex / h) + 2, ny = Math.floor(ey / h) + 2;
    for (let s = 0; s < nV; s++) {
      const o = order[s] * 3;
      key[s] = Math.floor((P[o] - mnx) / h) + nx * (Math.floor((P[o + 1] - mny) / h) + ny * Math.floor((P[o + 2] - mnz) / h));
    }
  };
  const keptAt = (h) => {
    setKeys(h);
    let n = 0;
    for (let t = 0; t < nT; t++) { const a = key[local[t * 3]], b = key[local[t * 3 + 1]], c = key[local[t * 3 + 2]]; if (a !== b && b !== c && a !== c) n++; }
    return n;
  };
  let h = diag / Math.sqrt(target) * 0.6, best = h, bestErr = Infinity;
  for (let it = 0; it < 9; it++) {
    const k = keptAt(h), err = Math.abs(k - target) / target;
    if (err < bestErr) { bestErr = err; best = h; }
    if (err < 0.04) break;
    h *= Math.pow(Math.max(k, 1) / target, 0.5);
  }
  setKeys(best);
  const slot = new Map(); let nOut = 0;
  const sum = [], cnt = [];
  const cellOf = new Uint32Array(nV);
  for (let s = 0; s < nV; s++) {
    let c = slot.get(key[s]);
    if (c === undefined) { c = nOut++; slot.set(key[s], c); sum.push(0, 0, 0); cnt.push(0); }
    cellOf[s] = c;
    const o = order[s] * 3;
    sum[c * 3] += P[o]; sum[c * 3 + 1] += P[o + 1]; sum[c * 3 + 2] += P[o + 2]; cnt[c]++;
  }
  const idx = [];
  for (let t = 0; t < nT; t++) {
    const a = cellOf[local[t * 3]], b = cellOf[local[t * 3 + 1]], c = cellOf[local[t * 3 + 2]];
    if (a !== b && b !== c && a !== c) idx.push(a, b, c);
  }
  // keep only the cells a surviving triangle uses
  const remap = new Int32Array(nOut).fill(-1); let used = 0;
  for (let i = 0; i < idx.length; i++) if (remap[idx[i]] < 0) remap[idx[i]] = used++;
  const pos = new Float32Array(used * 3);
  for (let c = 0; c < nOut; c++) if (remap[c] >= 0) { const r = remap[c] * 3; pos[r] = sum[c * 3] / cnt[c]; pos[r + 1] = sum[c * 3 + 1] / cnt[c]; pos[r + 2] = sum[c * 3 + 2] / cnt[c]; }
  const out = new Uint32Array(idx.length);
  for (let i = 0; i < idx.length; i++) out[i] = remap[idx[i]];
  return { pos, idx: out };
}

/**
 * decimateMesh(mesh, targetTris) -> Mesh with about targetTris triangles (never more than the input), same shape as
 * loadGLB's: positions, indices, partOf, partNames, bbox, prims. Each primitive is lightened on its own so colours and
 * parts stay apart; the target is shared out by triangle count.
 */
export function decimateMesh(mesh, targetTris) {
  const nT = mesh.indices.length / 3;
  if (!(targetTris < nT)) return mesh;
  const prims = mesh.prims && mesh.prims.length ? mesh.prims : [{ triStart: 0, triCount: nT, vertStart: 0, vertCount: mesh.positions.length / 3, color: [0.8, 0.8, 0.8, 1], name: '' }];
  const pieces = prims.map(p => {
    const t = Math.max(8, Math.round(targetTris * p.triCount / nT));
    const r = p.triCount <= t ? null : clusterPrim(mesh.positions, mesh.indices, p.triStart, p.triCount, t);
    if (r) return { prim: p, ...r };
    const slotOf = new Map(), pos = [], idx = new Uint32Array(p.triCount * 3);
    for (let k = 0; k < idx.length; k++) {
      const v = mesh.indices[p.triStart * 3 + k]; let s = slotOf.get(v);
      if (s === undefined) { s = pos.length / 3; slotOf.set(v, s); pos.push(mesh.positions[v * 3], mesh.positions[v * 3 + 1], mesh.positions[v * 3 + 2]); }
      idx[k] = s;
    }
    return { prim: p, pos: Float32Array.from(pos), idx };
  });
  let V = 0, T = 0;
  for (const q of pieces) { V += q.pos.length / 3; T += q.idx.length / 3; }
  const positions = new Float32Array(V * 3), indices = new Uint32Array(T * 3), partOf = new Uint16Array(V), outPrims = [];
  let vo = 0, to = 0;
  for (const q of pieces) {
    const nv = q.pos.length / 3, nt = q.idx.length / 3;
    positions.set(q.pos, vo * 3);
    for (let i = 0; i < q.idx.length; i++) indices[to * 3 + i] = q.idx[i] + vo;
    let node = 0; if (mesh.partOf && mesh.partOf.length) node = mesh.partOf[mesh.indices[q.prim.triStart * 3]] || 0;
    partOf.fill(node, vo, vo + nv);
    outPrims.push({ triStart: to, triCount: nt, vertStart: vo, vertCount: nv, color: q.prim.color, name: q.prim.name });
    vo += nv; to += nt;
  }
  const min = [Infinity, Infinity, Infinity], max = [-Infinity, -Infinity, -Infinity];
  for (let i = 0; i < positions.length; i += 3) for (let k = 0; k < 3; k++) { const v = positions[i + k]; if (v < min[k]) min[k] = v; if (v > max[k]) max[k] = v; }
  return { positions, indices, partOf, partNames: mesh.partNames, bbox: { min, max }, prims: outPrims };
}
