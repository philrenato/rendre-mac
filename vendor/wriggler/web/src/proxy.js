// NOTICE: tetrahedral proxy on a coarsened voxel lattice. Each kept cube is split into six tetrahedra
// around its main diagonal (Kuhn / Freudenthal subdivision), which is conforming across neighbouring
// cubes. Mesh vertices are embedded with barycentric weights (linear blend skinning by tet), the
// standard embedded-mesh technique for soft-body proxies (Muller et al. 2004, "Interactive
// Virtual Materials"; Muller et al. 2007, "Position Based Dynamics").

const PERMS = [[0, 1, 2], [0, 2, 1], [1, 0, 2], [1, 2, 0], [2, 0, 1], [2, 1, 0]];
const PERM_INDEX = new Int8Array(9).fill(-1);
PERMS.forEach((p, k) => { PERM_INDEX[p[0] * 3 + p[1]] = k; });

// Corner offsets of tet k of a cube: path 000 -> e[p0] -> e[p0]+e[p1] -> 111.
const TET_CORNERS = PERMS.map((p) => {
  const a = [0, 0, 0], b = [0, 0, 0], c = [0, 0, 0];
  b[p[0]] = 1; c[p[0]] = 1; c[p[1]] = 1;
  return [a, b, c, [1, 1, 1]];
});
// A tet whose signed volume is negative swaps its first two corners (and weights follow).
const TET_SWAP = TET_CORNERS.map(([a, b, c, d]) => {
  const u = [b[0] - a[0], b[1] - a[1], b[2] - a[2]], v = [c[0] - a[0], c[1] - a[1], c[2] - a[2]], w = [d[0] - a[0], d[1] - a[1], d[2] - a[2]];
  const det = u[0] * (v[1] * w[2] - v[2] * w[1]) - u[1] * (v[0] * w[2] - v[2] * w[0]) + u[2] * (v[0] * w[1] - v[1] * w[0]);
  return det < 0;
});

function layoutFor(grid, f) {
  const [nx, ny, nz] = grid.dims, solid = grid.solid;
  const bnx = Math.ceil(nx / f), bny = Math.ceil(ny / f), bnz = Math.ceil(nz / f);
  const kept = new Uint8Array(bnx * bny * bnz);
  for (let z = 0; z < nz; z++) for (let y = 0; y < ny; y++) {
    const row = nx * (y + ny * z);
    const brow = bnx * (Math.floor(y / f) + bny * Math.floor(z / f));
    for (let x = 0; x < nx; x++) if (solid[row + x]) kept[brow + Math.floor(x / f)] = 1;
  }
  const cn = new Uint8Array((bnx + 1) * (bny + 1) * (bnz + 1));
  let nodeCount = 0, blockCount = 0;
  for (let k = 0; k < bnz; k++) for (let j = 0; j < bny; j++) for (let i = 0; i < bnx; i++) {
    if (!kept[i + bnx * (j + bny * k)]) continue;
    blockCount++;
    for (let dz = 0; dz < 2; dz++) for (let dy = 0; dy < 2; dy++) for (let dx = 0; dx < 2; dx++) {
      const ci = (i + dx) + (bnx + 1) * ((j + dy) + (bny + 1) * (k + dz));
      if (!cn[ci]) { cn[ci] = 1; nodeCount++; }
    }
  }
  return { f, bnx, bny, bnz, kept, cn, nodeCount, blockCount };
}

export function buildProxy(mesh, grid, read, opts = {}) {
  const target = opts.target ?? 900;
  const [nx, ny, nz] = grid.dims, h = grid.h, o = grid.origin;
  const maxDim = Math.max(nx, ny, nz);
  // Coarsen one cube-side at a time; a cube is kept when any of its cells is solid, so a one-cell
  // strand stays a connected chain of cubes at every factor.
  let L = null;
  for (let f = 1; f <= maxDim; f++) {
    L = layoutFor(grid, f);
    if (L.nodeCount <= target) break;
  }
  if (L.blockCount === 0) throw new Error('buildProxy: grid has no solid cells');
  const { f, bnx, bny, bnz, kept } = L;
  const bs = f * h;
  const cnx = bnx + 1, cny = bny + 1;

  // nodes
  const nodeAt = new Int32Array(cnx * cny * (bnz + 1)).fill(-1);
  let N = 0;
  const nodeIJK = [];
  for (let k = 0; k <= bnz; k++) for (let j = 0; j <= bny; j++) for (let i = 0; i <= bnx; i++) {
    const ci = i + cnx * (j + cny * k);
    if (L.cn[ci]) { nodeAt[ci] = N++; nodeIJK.push(i, j, k); }
  }
  const nodes = new Float32Array(3 * N);
  for (let n = 0; n < N; n++) {
    nodes[3 * n] = o[0] + nodeIJK[3 * n] * bs;
    nodes[3 * n + 1] = o[1] + nodeIJK[3 * n + 1] * bs;
    nodes[3 * n + 2] = o[2] + nodeIJK[3 * n + 2] * bs;
  }

  // tets
  const slotOfBlock = new Int32Array(bnx * bny * bnz).fill(-1);
  const blockIJK = [];
  let S = 0;
  for (let k = 0; k < bnz; k++) for (let j = 0; j < bny; j++) for (let i = 0; i < bnx; i++) {
    const b = i + bnx * (j + bny * k);
    if (kept[b]) { slotOfBlock[b] = S++; blockIJK.push(i, j, k); }
  }
  const tets = new Uint32Array(4 * 6 * S);
  for (let s = 0; s < S; s++) {
    const i = blockIJK[3 * s], j = blockIJK[3 * s + 1], k = blockIJK[3 * s + 2];
    for (let t = 0; t < 6; t++) {
      const c = TET_CORNERS[t].map(([dx, dy, dz]) => nodeAt[(i + dx) + cnx * ((j + dy) + cny * (k + dz))]);
      if (TET_SWAP[t]) { const tmp = c[0]; c[0] = c[1]; c[1] = tmp; }
      tets.set(c, 4 * (6 * s + t));
    }
  }
  const M = 6 * S;

  // unique edges
  const keys = new Float64Array(6 * M);
  let ke = 0;
  const PAIRS = [[0, 1], [0, 2], [0, 3], [1, 2], [1, 3], [2, 3]];
  for (let t = 0; t < M; t++) for (const [a, b] of PAIRS) {
    const u = tets[4 * t + a], v = tets[4 * t + b];
    keys[ke++] = (u < v ? u : v) * N + (u < v ? v : u);
  }
  keys.sort();
  let E = 0;
  const edgesTmp = new Uint32Array(2 * ke);
  for (let q = 0; q < ke; q++) {
    if (q > 0 && keys[q] === keys[q - 1]) continue;
    edgesTmp[2 * E] = Math.floor(keys[q] / N); edgesTmp[2 * E + 1] = keys[q] - Math.floor(keys[q] / N) * N; E++;
  }
  const edges = edgesTmp.slice(0, 2 * E);

  // bending triples: (prev, mid, next) collinear along a lattice axis
  const bendList = [];
  const step = [1, cnx, cnx * cny];
  for (let n = 0; n < N; n++) {
    const i = nodeIJK[3 * n], j = nodeIJK[3 * n + 1], k = nodeIJK[3 * n + 2];
    const ci = i + cnx * (j + cny * k);
    if (i > 0 && i < bnx) { const a = nodeAt[ci - step[0]], b = nodeAt[ci + step[0]]; if (a >= 0 && b >= 0) bendList.push(a, n, b); }
    if (j > 0 && j < bny) { const a = nodeAt[ci - step[1]], b = nodeAt[ci + step[1]]; if (a >= 0 && b >= 0) bendList.push(a, n, b); }
    if (k > 0 && k < bnz) { const a = nodeAt[ci - step[2]], b = nodeAt[ci + step[2]]; if (a >= 0 && b >= 0) bendList.push(a, n, b); }
  }
  const bend = Uint32Array.from(bendList);

  // regions by majority of cell votes at the cube corners
  const nReg = Math.max(1, ...((read && read.regions) || []).map((r) => r.id + 1));
  const votes = new Float32Array(N * nReg);
  const regionOf = read && read.regionOf;
  if (regionOf) {
    for (let z = 0; z < nz; z++) for (let y = 0; y < ny; y++) for (let x = 0; x < nx; x++) {
      const idx = x + nx * (y + ny * z);
      if (!grid.solid[idx]) continue;
      const r = regionOf[idx];
      if (r < 0 || r >= nReg) continue;
      const bi = Math.floor(x / f), bj = Math.floor(y / f), bk = Math.floor(z / f);
      for (let dz = 0; dz < 2; dz++) for (let dy = 0; dy < 2; dy++) for (let dx = 0; dx < 2; dx++) {
        votes[nodeAt[(bi + dx) + cnx * ((bj + dy) + cny * (bk + dz))] * nReg + r] += 1;
      }
    }
  }
  const regionOfNode = new Int16Array(N);
  for (let n = 0; n < N; n++) {
    let best = 0, bv = -1;
    for (let r = 0; r < nReg; r++) if (votes[n * nReg + r] > bv) { bv = votes[n * nReg + r]; best = r; }
    regionOfNode[n] = bv > 0 ? best : 0;
  }
  // A region with cells but no node takes the node that voted for it most.
  if (regionOf && read.regions) {
    const has = new Uint8Array(nReg);
    for (let n = 0; n < N; n++) has[regionOfNode[n]] = 1;
    for (const reg of read.regions) {
      if (has[reg.id] || !reg.cells || !reg.cells.length) continue;
      let best = -1, bv = 0;
      for (let n = 0; n < N; n++) if (votes[n * nReg + reg.id] > bv) { bv = votes[n * nReg + reg.id]; best = n; }
      if (best >= 0) { regionOfNode[best] = reg.id; has[reg.id] = 1; }
    }
  }
  const regionOfTet = new Int16Array(M);
  for (let t = 0; t < M; t++) {
    const c = new Map();
    let best = regionOfNode[tets[4 * t]], bc = 0;
    for (let q = 0; q < 4; q++) {
      const r = regionOfNode[tets[4 * t + q]];
      const cc = (c.get(r) || 0) + 1; c.set(r, cc);
      if (cc > bc) { bc = cc; best = r; }
    }
    regionOfTet[t] = best;
  }

  // bounds
  let mnx = Infinity, mny = Infinity, mnz = Infinity, mxx = -Infinity, mxy = -Infinity, mxz = -Infinity;
  for (let n = 0; n < N; n++) {
    mnx = Math.min(mnx, nodes[3 * n]); mxx = Math.max(mxx, nodes[3 * n]);
    mny = Math.min(mny, nodes[3 * n + 1]); mxy = Math.max(mxy, nodes[3 * n + 1]);
    mnz = Math.min(mnz, nodes[3 * n + 2]); mxz = Math.max(mxz, nodes[3 * n + 2]);
  }
  const size = Math.hypot(mxx - mnx, mxy - mny, mxz - mnz);

  // embedding
  const V = mesh && mesh.positions ? mesh.positions.length / 3 : 0;
  const embedTet = new Uint32Array(V), embedW = new Float32Array(4 * V);
  const u = [0, 0, 0], ord = [0, 1, 2];
  const weightsAt = (slot, p, clamp) => {
    // local coordinates inside the cube of `slot`; returns [tet, w0..w3] into scratch
    const i = blockIJK[3 * slot], j = blockIJK[3 * slot + 1], k = blockIJK[3 * slot + 2];
    u[0] = (p[0] - (o[0] + i * bs)) / bs; u[1] = (p[1] - (o[1] + j * bs)) / bs; u[2] = (p[2] - (o[2] + k * bs)) / bs;
    if (clamp) for (let q = 0; q < 3; q++) u[q] = u[q] < 0 ? 0 : u[q] > 1 ? 1 : u[q];
    ord[0] = 0; ord[1] = 1; ord[2] = 2;
    if (u[ord[0]] < u[ord[1]]) { const t = ord[0]; ord[0] = ord[1]; ord[1] = t; }
    if (u[ord[1]] < u[ord[2]]) { const t = ord[1]; ord[1] = ord[2]; ord[2] = t; }
    if (u[ord[0]] < u[ord[1]]) { const t = ord[0]; ord[0] = ord[1]; ord[1] = t; }
    const kt = PERM_INDEX[ord[0] * 3 + ord[1]];
    let w0 = 1 - u[ord[0]], w1 = u[ord[0]] - u[ord[1]], w2 = u[ord[1]] - u[ord[2]], w3 = u[ord[2]];
    if (TET_SWAP[kt]) { const t = w0; w0 = w1; w1 = t; }
    return [6 * slot + kt, w0, w1, w2, w3];
  };
  const p = [0, 0, 0];
  for (let vtx = 0; vtx < V; vtx++) {
    p[0] = mesh.positions[3 * vtx]; p[1] = mesh.positions[3 * vtx + 1]; p[2] = mesh.positions[3 * vtx + 2];
    const bi = Math.floor((p[0] - o[0]) / bs), bj = Math.floor((p[1] - o[1]) / bs), bk = Math.floor((p[2] - o[2]) / bs);
    let slot = -1;
    if (bi >= 0 && bj >= 0 && bk >= 0 && bi < bnx && bj < bny && bk < bnz) slot = slotOfBlock[bi + bnx * (bj + bny * bk)];
    let res;
    if (slot >= 0) res = weightsAt(slot, p, true);
    else {
      // nearest kept cube by box distance (rings first, then everything); clamped weights
      let bestSlot = -1, bd = Infinity;
      const box = (s) => {
        const i = blockIJK[3 * s], j = blockIJK[3 * s + 1], k = blockIJK[3 * s + 2];
        const dx = Math.max(o[0] + i * bs - p[0], 0, p[0] - (o[0] + (i + 1) * bs));
        const dy = Math.max(o[1] + j * bs - p[1], 0, p[1] - (o[1] + (j + 1) * bs));
        const dz = Math.max(o[2] + k * bs - p[2], 0, p[2] - (o[2] + (k + 1) * bs));
        return dx * dx + dy * dy + dz * dz;
      };
      for (let r = 1; r <= 3 && bestSlot < 0; r++) {
        for (let k = bk - r; k <= bk + r; k++) for (let j = bj - r; j <= bj + r; j++) for (let i = bi - r; i <= bi + r; i++) {
          if (i < 0 || j < 0 || k < 0 || i >= bnx || j >= bny || k >= bnz) continue;
          const s = slotOfBlock[i + bnx * (j + bny * k)];
          if (s < 0) continue;
          const d = box(s);
          if (d < bd) { bd = d; bestSlot = s; }
        }
      }
      if (bestSlot < 0) for (let s = 0; s < S; s++) { const d = box(s); if (d < bd) { bd = d; bestSlot = s; } }
      res = weightsAt(bestSlot, p, true);
    }
    embedTet[vtx] = res[0];
    for (let q = 0; q < 4; q++) embedW[4 * vtx + q] = res[1 + q];
  }

  // floor: the mesh's lowest point
  let meshMinY = mny;
  if (V) { meshMinY = Infinity; for (let vtx = 0; vtx < V; vtx++) meshMinY = Math.min(meshMinY, mesh.positions[3 * vtx + 1]); }
  const nodeFloor = new Float32Array(N);
  // nodes within one cube of the mesh bottom keep their rest height as their floor, so the skin
  // between them cannot sink; higher nodes meet the floor at the mesh bottom
  for (let n = 0; n < N; n++) nodeFloor[n] = nodes[3 * n + 1] <= meshMinY + 1.01 * bs ? nodes[3 * n + 1] : meshMinY;

  return {
    nodes, tets, regionOfNode, embed: { tet: embedTet, w: embedW }, edges,
    // additions used by the solver and verbs
    bend, regionOfTet, nodeFloor, floorY: meshMinY, size, blockSize: bs, factor: f, cell: h,
    bbox: { min: [mnx, mny, mnz], max: [mxx, mxy, mxz] },
  };
}

/** Mesh vertex positions from node positions (barycentric interpolation). */
export function deform(proxy, x, out) {
  const { tet, w } = proxy.embed, tets = proxy.tets;
  const V = tet.length;
  out = out || new Float32Array(3 * V);
  for (let v = 0; v < V; v++) {
    const t = 4 * tet[v];
    const a = 3 * tets[t], b = 3 * tets[t + 1], c = 3 * tets[t + 2], d = 3 * tets[t + 3];
    const w0 = w[4 * v], w1 = w[4 * v + 1], w2 = w[4 * v + 2], w3 = w[4 * v + 3];
    out[3 * v] = w0 * x[a] + w1 * x[b] + w2 * x[c] + w3 * x[d];
    out[3 * v + 1] = w0 * x[a + 1] + w1 * x[b + 1] + w2 * x[c + 1] + w3 * x[d + 1];
    out[3 * v + 2] = w0 * x[a + 2] + w1 * x[b + 2] + w2 * x[c + 2] + w3 * x[d + 2];
  }
  return out;
}
