// Form reading: voxelize a mesh, measure thickness, split into regions, classify, find flex lines and symmetry.
// Pure ES module, typed arrays, deterministic. Units follow the mesh (metres); grid index = x + nx*(y + ny*z).

const PAD = 2;
const LTO = 1; // offset in log(offset + thickness): thickness below two cells is quantisation noise
const SHIFT = 0.4137; // keeps axis-aligned faces off cell boundaries, so a flat sheet fills one cell layer
const INF_D = 1e12;

// ---------------------------------------------------------------------------------------------------------------
// Neighbourhood tables
// ---------------------------------------------------------------------------------------------------------------
function makeOffsets(nx, ny) {
  const off = [], wt = [], fwd = [];
  for (let dz = -1; dz <= 1; dz++) for (let dy = -1; dy <= 1; dy++) for (let dx = -1; dx <= 1; dx++) {
    if (!dx && !dy && !dz) continue;
    const o = dx + nx * (dy + ny * dz);
    const k = Math.abs(dx) + Math.abs(dy) + Math.abs(dz);
    off.push(o); wt.push(k === 1 ? 3 : k === 2 ? 4 : 5);
    if (dz > 0 || (dz === 0 && (dy > 0 || (dy === 0 && dx > 0)))) fwd.push(o);
  }
  return { off: Int32Array.from(off), wt: Int32Array.from(wt), fwd: Int32Array.from(fwd) };
}

// ---------------------------------------------------------------------------------------------------------------
// voxelize
// ---------------------------------------------------------------------------------------------------------------
export function voxelize(mesh, opts = {}) {
  const P = mesh.positions, I = mesh.indices;
  const nT = (I.length / 3) | 0;
  const mn = [Infinity, Infinity, Infinity], mx = [-Infinity, -Infinity, -Infinity];
  for (let i = 0; i < P.length; i += 3) {
    for (let a = 0; a < 3; a++) {
      const v = P[i + a];
      if (!Number.isFinite(v)) continue;
      if (v < mn[a]) mn[a] = v;
      if (v > mx[a]) mx[a] = v;
    }
  }
  if (!Number.isFinite(mn[0]) || !Number.isFinite(mx[0])) throw new Error('voxelize: mesh has no finite vertices');
  const size = [mx[0] - mn[0], mx[1] - mn[1], mx[2] - mn[2]];
  const L = Math.max(size[0], size[1], size[2], 1e-12);
  const explicitH = opts.h > 0;
  let h = explicitH ? opts.h : L / 64;
  const cap = explicitH ? 8e6 : 3e5;
  let dims;
  for (let it = 0; it < 400; it++) {
    dims = size.map(s => Math.floor(s / h + SHIFT) + 2 + 2 * PAD);
    if (dims[0] * dims[1] * dims[2] <= cap) break;
    h *= 1.02;
  }
  const [nx, ny, nz] = dims;
  const N = nx * ny * nz;
  const o = (PAD + SHIFT) * h;
  const origin = [mn[0] - o, mn[1] - o, mn[2] - o];
  const solid = new Uint8Array(N);

  const partOf = mesh.partOf;
  let hasParts = false;
  if (partOf && partOf.length) {
    const p0 = partOf[0];
    for (let i = 1; i < partOf.length; i++) if (partOf[i] !== p0) { hasParts = true; break; }
  }
  const part = hasParts ? new Int16Array(N).fill(-1) : null;

  const inv = 1 / h;
  for (let t = 0; t < nT; t++) {
    const ia = I[3 * t] * 3, ib = I[3 * t + 1] * 3, ic = I[3 * t + 2] * 3;
    const ax = (P[ia] - origin[0]) * inv, ay = (P[ia + 1] - origin[1]) * inv, az = (P[ia + 2] - origin[2]) * inv;
    const bx = (P[ib] - origin[0]) * inv, by = (P[ib + 1] - origin[1]) * inv, bz = (P[ib + 2] - origin[2]) * inv;
    const cx = (P[ic] - origin[0]) * inv, cy = (P[ic + 1] - origin[1]) * inv, cz = (P[ic + 2] - origin[2]) * inv;
    if (!(ax + ay + az + bx + by + bz + cx + cy + cz === ax + ay + az + bx + by + bz + cx + cy + cz)) continue;
    const pid = hasParts ? partOf[I[3 * t]] : 0;
    const x0 = Math.max(0, Math.floor(Math.min(ax, bx, cx) - 1e-9)), x1 = Math.min(nx - 1, Math.floor(Math.max(ax, bx, cx) + 1e-9));
    const y0 = Math.max(0, Math.floor(Math.min(ay, by, cy) - 1e-9)), y1 = Math.min(ny - 1, Math.floor(Math.max(ay, by, cy) + 1e-9));
    const z0 = Math.max(0, Math.floor(Math.min(az, bz, cz) - 1e-9)), z1 = Math.min(nz - 1, Math.floor(Math.max(az, bz, cz) + 1e-9));
    const e0x = bx - ax, e0y = by - ay, e0z = bz - az;
    const e1x = cx - bx, e1y = cy - by, e1z = cz - bz;
    const e2x = ax - cx, e2y = ay - cy, e2z = az - cz;
    // normal = e0 x (c - a)
    const nxv = e0y * -e2z - e0z * -e2y, nyv = e0z * -e2x - e0x * -e2z, nzv = e0x * -e2y - e0y * -e2x;
    const nl2 = nxv * nxv + nyv * nyv + nzv * nzv;
    if (nl2 < 1e-16) {
      // degenerate: mark only the cells holding its vertices
      for (const [px, py, pz] of [[ax, ay, az], [bx, by, bz], [cx, cy, cz]]) {
        const X = Math.floor(px), Y = Math.floor(py), Z = Math.floor(pz);
        if (X < 0 || Y < 0 || Z < 0 || X >= nx || Y >= ny || Z >= nz) continue;
        const idx = X + nx * (Y + ny * Z);
        solid[idx] = 1;
        if (part && part[idx] < 0) part[idx] = pid;
      }
      continue;
    }
    const rN = 0.5 * (Math.abs(nxv) + Math.abs(nyv) + Math.abs(nzv)) + 1e-9 * Math.sqrt(nl2);
    const nd = nxv * ax + nyv * ay + nzv * az;
    const EPS = 1e-9;
    for (let z = z0; z <= z1; z++) for (let y = y0; y <= y1; y++) for (let x = x0; x <= x1; x++) {
      const ox = x + 0.5, oy = y + 0.5, oz = z + 0.5;
      const dd = nxv * ox + nyv * oy + nzv * oz - nd;
      if (dd > rN || dd < -rN) continue;
      const pax = ax - ox, pay = ay - oy, paz = az - oz;
      const pbx = bx - ox, pby = by - oy, pbz = bz - oz;
      const pcx = cx - ox, pcy = cy - oy, pcz = cz - oz;
      let ok = true;
      // nine edge cross-axis tests
      for (let e = 0; e < 3 && ok; e++) {
        const fx = e === 0 ? e0x : e === 1 ? e1x : e2x;
        const fy = e === 0 ? e0y : e === 1 ? e1y : e2y;
        const fz = e === 0 ? e0z : e === 1 ? e1z : e2z;
        const afx = Math.abs(fx), afy = Math.abs(fy), afz = Math.abs(fz);
        // axis (1,0,0) x f = (0,-fz,fy)
        let p0 = -fz * pay + fy * paz, p1 = -fz * pby + fy * pbz, p2 = -fz * pcy + fy * pcz;
        let r = 0.5 * (afz + afy) + EPS;
        if (Math.min(p0, p1, p2) > r || Math.max(p0, p1, p2) < -r) { ok = false; break; }
        // axis (0,1,0) x f = (fz,0,-fx)
        p0 = fz * pax - fx * paz; p1 = fz * pbx - fx * pbz; p2 = fz * pcx - fx * pcz;
        r = 0.5 * (afz + afx) + EPS;
        if (Math.min(p0, p1, p2) > r || Math.max(p0, p1, p2) < -r) { ok = false; break; }
        // axis (0,0,1) x f = (-fy,fx,0)
        p0 = -fy * pax + fx * pay; p1 = -fy * pbx + fx * pby; p2 = -fy * pcx + fx * pcy;
        r = 0.5 * (afy + afx) + EPS;
        if (Math.min(p0, p1, p2) > r || Math.max(p0, p1, p2) < -r) { ok = false; break; }
      }
      if (!ok) continue;
      const idx = x + nx * (y + ny * z);
      solid[idx] = 1;
      if (part && part[idx] < 0) part[idx] = pid;
    }
  }

  // Interior = empty cells not reachable from the padded border through empty cells (6-connected).
  const outside = new Uint8Array(N);
  const stack = new Int32Array(N);
  let sp = 0;
  outside[0] = 1; stack[sp++] = 0;
  const nxy = nx * ny;
  while (sp > 0) {
    const c = stack[--sp];
    const x = c % nx, y = ((c / nx) | 0) % ny, z = (c / nxy) | 0;
    if (x > 0) { const n = c - 1; if (!outside[n] && !solid[n]) { outside[n] = 1; stack[sp++] = n; } }
    if (x < nx - 1) { const n = c + 1; if (!outside[n] && !solid[n]) { outside[n] = 1; stack[sp++] = n; } }
    if (y > 0) { const n = c - nx; if (!outside[n] && !solid[n]) { outside[n] = 1; stack[sp++] = n; } }
    if (y < ny - 1) { const n = c + nx; if (!outside[n] && !solid[n]) { outside[n] = 1; stack[sp++] = n; } }
    if (z > 0) { const n = c - nxy; if (!outside[n] && !solid[n]) { outside[n] = 1; stack[sp++] = n; } }
    if (z < nz - 1) { const n = c + nxy; if (!outside[n] && !solid[n]) { outside[n] = 1; stack[sp++] = n; } }
  }
  for (let i = 0; i < N; i++) if (!solid[i] && !outside[i]) solid[i] = 2;
  const grid = { dims: [nx, ny, nz], origin, h, solid };
  if (part) grid.part = part; // optional extra: node index of the first triangle that touched each surface cell
  return grid;
}

// ---------------------------------------------------------------------------------------------------------------
// Distance transform and local thickness
// ---------------------------------------------------------------------------------------------------------------
function dt1(f, d, v, z, n) {
  let k = 0;
  v[0] = 0; z[0] = -Infinity; z[1] = Infinity;
  for (let q = 1; q < n; q++) {
    let s;
    for (;;) {
      const p = v[k];
      s = ((f[q] + q * q) - (f[p] + p * p)) / (2 * q - 2 * p);
      if (s <= z[k]) k--; else break;
    }
    k++; v[k] = q; z[k] = s; z[k + 1] = Infinity;
  }
  k = 0;
  for (let q = 0; q < n; q++) {
    while (z[k + 1] < q) k++;
    const dq = q - v[k];
    d[q] = dq * dq + f[v[k]];
  }
}

// Squared distance (in cells) from each solid cell to the nearest non-solid cell; 0 on empty cells.
function edt2(S, nx, ny, nz) {
  const N = nx * ny * nz;
  const g = new Float64Array(N);
  for (let i = 0; i < N; i++) g[i] = S[i] ? INF_D : 0;
  const m = Math.max(nx, ny, nz);
  const f = new Float64Array(m), d = new Float64Array(m), v = new Int32Array(m), z = new Float64Array(m + 1);
  for (let zz = 0; zz < nz; zz++) for (let y = 0; y < ny; y++) {
    const b = nx * (y + ny * zz);
    for (let x = 0; x < nx; x++) f[x] = g[b + x];
    dt1(f, d, v, z, nx);
    for (let x = 0; x < nx; x++) g[b + x] = d[x];
  }
  for (let zz = 0; zz < nz; zz++) for (let x = 0; x < nx; x++) {
    const b = x + nx * ny * zz;
    for (let y = 0; y < ny; y++) f[y] = g[b + nx * y];
    dt1(f, d, v, z, ny);
    for (let y = 0; y < ny; y++) g[b + nx * y] = d[y];
  }
  for (let y = 0; y < ny; y++) for (let x = 0; x < nx; x++) {
    const b = x + nx * y, st = nx * ny;
    for (let zz = 0; zz < nz; zz++) f[zz] = g[b + st * zz];
    dt1(f, d, v, z, nz);
    for (let zz = 0; zz < nz; zz++) g[b + st * zz] = d[zz];
  }
  return g;
}

// Local thickness in cells: at each cell the diameter of the largest inscribed sphere that covers it.
// Spheres are painted from medial (locally maximal) cells, largest first; a sphere already inside a painted
// one of equal size is skipped.
function localThickness(S, d2, nx, ny, nz, off) {
  const N = nx * ny * nz, nxy = nx * ny;
  const lt = new Float32Array(N);
  const dt = new Float32Array(N);
  for (let c = 0; c < N; c++) dt[c] = S[c] ? Math.sqrt(d2[c]) : 0;
  const dist = new Float32Array(26);
  for (let k = 0; k < 26; k++) {
    let m = 0, o = off[k];
    // recover |step| from the offset: decompose into dx,dy,dz in {-1,0,1}
    const dz = Math.round(o / nxy);
    const rest = o - dz * nxy;
    const dy = Math.round(rest / nx);
    const dx = rest - dy * nx;
    m = dx * dx + dy * dy + dz * dz;
    dist[k] = Math.sqrt(m);
  }
  // medial cells: those whose inscribed sphere is not inside a neighbour's sphere
  const ridge = [];
  for (let c = 0; c < N; c++) {
    if (!S[c]) continue;
    const v = dt[c];
    lt[c] = 2 * v - 1;
    let isR = true;
    for (let k = 0; k < 26; k++) if (dt[c + off[k]] >= v + dist[k] - 1e-4) { isR = false; break; }
    if (isR) ridge.push(d2[c] * N + c);
  }
  const keys = Float64Array.from(ridge);
  keys.sort();
  let budget = 120e6;
  const painted = new Uint8Array(N);
  for (let i = keys.length - 1; i >= 0; i--) {
    const key = keys[i];
    const v = Math.floor(key / N), c = key - v * N;
    const val = 2 * Math.sqrt(v) - 1;
    if (val <= 1.0001) continue;
    // a neighbouring sphere of nearly the same size has already covered this one
    let skip = false;
    for (let k = 0; k < 26; k++) { const n = c + off[k]; if (painted[n] && dt[n] <= dt[c] + 0.75 && dt[n] >= dt[c] - 0.75 && dt[n] >= dt[c]) { skip = true; break; } }
    if (skip) continue;
    painted[c] = 1;
    const r = Math.sqrt(v) + 0.6, R = Math.ceil(r), r2 = r * r;
    const cx = c % nx, cy = ((c / nx) | 0) % ny, cz = (c / nxy) | 0;
    budget -= 4 * R * R * R;
    if (budget < 0) break;
    for (let dz = -R; dz <= R; dz++) {
      const z = cz + dz;
      if (z < 0 || z >= nz) continue;
      for (let dy = -R; dy <= R; dy++) {
        const y = cy + dy;
        if (y < 0 || y >= ny) continue;
        const rem = r2 - dy * dy - dz * dz;
        if (rem <= 0) continue;
        let dxm = Math.ceil(Math.sqrt(rem)) - 1;
        if (dxm < 0) continue;
        const x0 = Math.max(0, cx - dxm), x1 = Math.min(nx - 1, cx + dxm);
        const base = nx * (y + ny * z);
        for (let x = x0; x <= x1; x++) { const n = base + x; if (S[n] && lt[n] < val) lt[n] = val; }
      }
    }
  }
  // Rim and corner cells that no inscribed sphere reaches belong to the thick body next to them.
  for (let pass = 0; pass < 2; pass++) {
    const prev = lt.slice();
    for (let c = 0; c < N; c++) {
      if (!S[c]) continue;
      let m = prev[c], cnt = 0;
      const lim = 2.2 * prev[c];
      for (let k = 0; k < 26; k++) {
        const n = c + off[k];
        if (!S[n]) continue;
        const v = prev[n];
        if (v >= lim) { cnt++; if (v > m) m = v; }
      }
      if (cnt >= 5) lt[c] = m;
    }
  }
  return lt;
}

// ---------------------------------------------------------------------------------------------------------------
// Small linear algebra
// ---------------------------------------------------------------------------------------------------------------
// Eigen-decomposition of a symmetric 3x3 [xx,xy,xz,yy,yz,zz]; returns values descending and unit vectors.
function eig3(c) {
  const A = [[c[0], c[1], c[2]], [c[1], c[3], c[4]], [c[2], c[4], c[5]]];
  const V = [[1, 0, 0], [0, 1, 0], [0, 0, 1]];
  for (let sweep = 0; sweep < 40; sweep++) {
    const off = A[0][1] * A[0][1] + A[0][2] * A[0][2] + A[1][2] * A[1][2];
    if (off < 1e-24) break;
    for (const [p, q] of [[0, 1], [0, 2], [1, 2]]) {
      if (Math.abs(A[p][q]) < 1e-30) continue;
      const th = (A[q][q] - A[p][p]) / (2 * A[p][q]);
      const t = Math.sign(th || 1) / (Math.abs(th) + Math.sqrt(th * th + 1));
      const cs = 1 / Math.sqrt(t * t + 1), sn = t * cs;
      for (let k = 0; k < 3; k++) {
        const akp = A[k][p], akq = A[k][q];
        A[k][p] = cs * akp - sn * akq; A[k][q] = sn * akp + cs * akq;
      }
      for (let k = 0; k < 3; k++) {
        const apk = A[p][k], aqk = A[q][k];
        A[p][k] = cs * apk - sn * aqk; A[q][k] = sn * apk + cs * aqk;
      }
      for (let k = 0; k < 3; k++) {
        const vkp = V[k][p], vkq = V[k][q];
        V[k][p] = cs * vkp - sn * vkq; V[k][q] = sn * vkp + cs * vkq;
      }
    }
  }
  const idx = [0, 1, 2].sort((a, b) => A[b][b] - A[a][a] || a - b);
  const vals = idx.map(i => A[i][i]);
  const vecs = idx.map(i => {
    const v = [V[0][i], V[1][i], V[2][i]];
    let m = 0; for (let k = 1; k < 3; k++) if (Math.abs(v[k]) > Math.abs(v[m]) + 1e-12) m = k;
    if (v[m] < 0) { v[0] = -v[0]; v[1] = -v[1]; v[2] = -v[2]; }
    return v;
  });
  return { vals, vecs };
}
const dot = (a, b) => a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
const cross = (a, b) => [a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0]];
const norm = a => Math.hypot(a[0], a[1], a[2]);
function unit(a, fb = [1, 0, 0]) { const n = norm(a); return n > 1e-12 ? [a[0] / n, a[1] / n, a[2] / n] : fb.slice(); }
const sub = (a, b) => [a[0] - b[0], a[1] - b[1], a[2] - b[2]];
function median(arr) {
  if (!arr.length) return 0;
  const a = Float64Array.from(arr); a.sort();
  return a[a.length >> 1];
}
function perpTo(t) {
  const ax = Math.abs(t[0]) < 0.6 ? [1, 0, 0] : Math.abs(t[1]) < 0.6 ? [0, 1, 0] : [0, 0, 1];
  return unit(cross(t, ax));
}

// ---------------------------------------------------------------------------------------------------------------
// Geodesic (chamfer 3-4-5) distance inside a set of cells flagged in C.mem
// ---------------------------------------------------------------------------------------------------------------
function chamfer(C, cells, src) {
  const { mem, dist, off, wt } = C;
  const BIG = 0x3fffffff;
  for (let i = 0; i < cells.length; i++) dist[cells[i]] = BIG;
  const buckets = [[], [], [], [], [], []];
  dist[src] = 0; buckets[0].push(src);
  let pending = 1, cur = 0, far = src, farD = 0;
  while (pending > 0) {
    const b = buckets[cur % 6];
    while (b.length) {
      const c = b.pop(); pending--;
      if (dist[c] !== cur) continue;
      if (cur > farD) { farD = cur; far = c; }
      for (let k = 0; k < 26; k++) {
        const n = c + off[k];
        if (!mem[n]) continue;
        const nd = cur + wt[k];
        if (nd < dist[n]) { dist[n] = nd; buckets[nd % 6].push(n); pending++; }
      }
    }
    cur++;
  }
  return { far, farD };
}

// ---------------------------------------------------------------------------------------------------------------
// Region analysis: PCA, thickness, slice graph (curve skeleton + cross-sections), width profile
// ---------------------------------------------------------------------------------------------------------------
function analyze(C, cells) {
  const key = cells.length + ':' + cells[0] + ':' + cells[cells.length - 1] + ':' + cells[cells.length >> 1];
  const hit = C.anCache.get(key);
  if (hit) return hit;
  const an = analyzeRaw(C, cells);
  C.anCache.set(key, an);
  return an;
}

function analyzeRaw(C, cells) {
  const { nx, ny, nxy, h, mem, dist, lt, off, S, origin } = C;
  const n = cells.length;
  const an = { n };
  let mx = 0, my = 0, mz = 0;
  for (let i = 0; i < n; i++) {
    const c = cells[i];
    mx += c % nx; my += ((c / nx) | 0) % ny; mz += (c / nxy) | 0;
  }
  mx /= n; my /= n; mz /= n;
  let sxx = 0, sxy = 0, sxz = 0, syy = 0, syz = 0, szz = 0, inter = 0;
  for (let i = 0; i < n; i++) {
    const c = cells[i];
    const x = (c % nx) - mx, y = (((c / nx) | 0) % ny) - my, z = ((c / nxy) | 0) - mz;
    sxx += x * x; sxy += x * y; sxz += x * z; syy += y * y; syz += y * z; szz += z * z;
    if (S[c] === 2) inter++;
  }
  const ev = eig3([sxx / n, sxy / n, sxz / n, syy / n, syz / n, szz / n]);
  an.e = ev.vecs;
  an.centroid = [origin[0] + (mx + 0.5) * h, origin[1] + (my + 0.5) * h, origin[2] + (mz + 0.5) * h];
  an.interior = inter;
  const ext = [0, 0, 0];
  let s0 = cells[0], s0v = Infinity;
  for (let a = 0; a < 3; a++) {
    const e = ev.vecs[a];
    let lo = Infinity, hi = -Infinity;
    for (let i = 0; i < n; i++) {
      const c = cells[i];
      const p = ((c % nx) - mx) * e[0] + ((((c / nx) | 0) % ny) - my) * e[1] + (((c / nxy) | 0) - mz) * e[2];
      if (p < lo) lo = p; if (p > hi) hi = p;
      if (a === 0 && p < s0v) { s0v = p; s0 = c; }
    }
    ext[a] = (hi - lo + 1) * h;
  }
  an.ext = ext;
  // length of the wide part: narrow tails (a neck left on one side of a cut) at either end are not counted
  {
    const e = ev.vecs[0], f = ev.vecs[1];
    const NB = Math.ceil(ext[0] / h) + 2;
    const lo2 = new Float64Array(NB).fill(Infinity), hi2 = new Float64Array(NB).fill(-Infinity), cnt = new Int32Array(NB);
    let pmin = Infinity;
    for (let i = 0; i < n; i++) {
      const c = cells[i];
      const p0 = ((c % nx) - mx) * e[0] + ((((c / nx) | 0) % ny) - my) * e[1] + (((c / nxy) | 0) - mz) * e[2];
      if (p0 < pmin) pmin = p0;
    }
    for (let i = 0; i < n; i++) {
      const c = cells[i];
      const x = (c % nx) - mx, y = (((c / nx) | 0) % ny) - my, z = ((c / nxy) | 0) - mz;
      const k = Math.min(NB - 1, Math.floor(x * e[0] + y * e[1] + z * e[2] - pmin));
      const q2 = x * f[0] + y * f[1] + z * f[2];
      if (q2 < lo2[k]) lo2[k] = q2; if (q2 > hi2[k]) hi2[k] = q2; cnt[k]++;
    }
    let mxw = 0; const wd = new Float64Array(NB);
    for (let k = 0; k < NB; k++) if (cnt[k]) { wd[k] = hi2[k] - lo2[k] + 1; if (wd[k] > mxw) mxw = wd[k]; }
    let a0 = 0, b0 = NB - 1;
    while (a0 < b0 && (!cnt[a0] || wd[a0] < 0.5 * mxw)) a0++;
    while (b0 > a0 && (!cnt[b0] || wd[b0] < 0.5 * mxw)) b0--;
    an.wideLen = Math.min(ext[0], (b0 - a0 + 1) * h);
  }
  const tmp = new Float32Array(n);
  for (let i = 0; i < n; i++) tmp[i] = lt[cells[i]];
  tmp.sort();
  an.tMed = tmp[n >> 1];
  an.tMax = tmp[n - 1];
  an.tTyp = tmp[Math.min(n - 1, Math.floor(0.75 * n))];

  // slice graph from geodesic distance
  for (let i = 0; i < n; i++) mem[cells[i]] = 1;
  const r1 = chamfer(C, cells, s0);
  const a = r1.far;
  const r2 = chamfer(C, cells, a);
  const nb = Math.floor(r2.farD / 6) + 1;
  an.nb = nb;
  const cellBin = new Int32Array(n);
  const binCount = new Int32Array(nb + 1);
  for (let i = 0; i < n; i++) { const b = Math.floor(dist[cells[i]] / 6); cellBin[i] = b; binCount[b + 1]++; }
  an.cellBin = cellBin;
  const cellG = new Int32Array(n);
  for (let i = 0; i < n; i++) cellG[i] = dist[cells[i]];
  an.cellG = cellG;
  for (let b = 0; b < nb; b++) binCount[b + 1] += binCount[b];
  const order = new Int32Array(n), fill = binCount.slice(0, nb);
  for (let i = 0; i < n; i++) order[fill[cellBin[i]]++] = cells[i];

  // components inside each bin (26-connected)
  const comp = C.comp;
  const stack = new Int32Array(n);
  const nodeBin = [], nodeCnt = [];
  let nNodes = 0;
  for (let b = 0; b < nb; b++) {
    for (let p = binCount[b]; p < binCount[b + 1]; p++) {
      const s = order[p];
      if (comp[s] >= 0) continue;
      let sp = 0; stack[sp++] = s; comp[s] = nNodes;
      let cnt = 0;
      while (sp > 0) {
        const c = stack[--sp]; cnt++;
        for (let k = 0; k < 26; k++) {
          const q = c + off[k];
          if (mem[q] && comp[q] < 0 && ((dist[q] / 6) | 0) === b) { comp[q] = nNodes; stack[sp++] = q; }
        }
      }
      nodeBin.push(b); nodeCnt.push(cnt); nNodes++;
    }
  }
  // links between consecutive bins
  const linkSet = new Set(), links = [];
  for (let i = 0; i < n; i++) {
    const c = cells[i], b = cellBin[i], cc = comp[c];
    for (let k = 0; k < 26; k++) {
      const q = c + off[k];
      if (!mem[q]) continue;
      if (((dist[q] / 6) | 0) === b + 1) {
        const key = cc * nNodes + comp[q];
        if (!linkSet.has(key)) { linkSet.add(key); links.push(cc, comp[q]); }
      }
    }
  }
  // node centroids (cells) and members grouped by node
  const nc = new Float64Array(nNodes * 3);
  const ns = new Int32Array(nNodes + 1);
  for (let i = 0; i < n; i++) ns[comp[cells[i]] + 1]++;
  for (let k = 0; k < nNodes; k++) ns[k + 1] += ns[k];
  const nf = ns.slice(0, nNodes), mem2 = new Int32Array(n);
  for (let i = 0; i < n; i++) {
    const c = cells[i], k = comp[c];
    mem2[nf[k]++] = c;
    nc[3 * k] += c % nx; nc[3 * k + 1] += ((c / nx) | 0) % ny; nc[3 * k + 2] += (c / nxy) | 0;
  }
  for (let k = 0; k < nNodes; k++) { const m = nodeCnt[k]; nc[3 * k] /= m; nc[3 * k + 1] /= m; nc[3 * k + 2] /= m; }
  for (let i = 0; i < n; i++) { comp[cells[i]] = -1; mem[cells[i]] = 0; }

  const prevL = Array.from({ length: nNodes }, () => []), nextL = Array.from({ length: nNodes }, () => []);
  const adj = Array.from({ length: nNodes }, () => []);
  for (let i = 0; i < links.length; i += 2) {
    const u = links[i], v = links[i + 1];
    nextL[u].push(v); prevL[v].push(u); adj[u].push(v); adj[v].push(u);
  }
  // cross-section of each node, measured in the plane normal to the local tangent
  const tgs = new Float64Array(nNodes * 3);
  const nodeWG = new Float64Array(nNodes);
  const nodeW = new Float64Array(nNodes), nodeT = new Float64Array(nNodes), nodeRing = new Float64Array(nNodes);
  for (let k = 0; k < nNodes; k++) {
    const cxk = nc[3 * k], cyk = nc[3 * k + 1], czk = nc[3 * k + 2];
    let px = cxk, py = cyk, pz = czk, qx = cxk, qy = cyk, qz = czk;
    if (prevL[k].length) { px = py = pz = 0; for (const j of prevL[k]) { px += nc[3 * j]; py += nc[3 * j + 1]; pz += nc[3 * j + 2]; } px /= prevL[k].length; py /= prevL[k].length; pz /= prevL[k].length; }
    if (nextL[k].length) { qx = qy = qz = 0; for (const j of nextL[k]) { qx += nc[3 * j]; qy += nc[3 * j + 1]; qz += nc[3 * j + 2]; } qx /= nextL[k].length; qy /= nextL[k].length; qz /= nextL[k].length; }
    const tg = unit([qx - px, qy - py, qz - pz], ev.vecs[0]);
    tgs[3 * k] = tg[0]; tgs[3 * k + 1] = tg[1]; tgs[3 * k + 2] = tg[2];
    const u = perpTo(tg), v = cross(tg, u);
    let suu = 0, svv = 0, suv = 0;
    const m = nodeCnt[k];
    if (m === 1) { nodeW[k] = 1; nodeT[k] = 1; continue; }
    for (let p = ns[k]; p < ns[k + 1]; p++) {
      const c = mem2[p];
      const x = (c % nx) - cxk, y = (((c / nx) | 0) % ny) - cyk, z = ((c / nxy) | 0) - czk;
      const du = x * u[0] + y * u[1] + z * u[2], dv = x * v[0] + y * v[1] + z * v[2];
      suu += du * du; svv += dv * dv; suv += du * dv;
    }
    const th = 0.5 * Math.atan2(2 * suv, suu - svv);
    const c1 = Math.cos(th), s1 = Math.sin(th);
    let lo1 = Infinity, hi1 = -Infinity, lo2 = Infinity, hi2 = -Infinity;
    let secMask = 0;
    for (let p = ns[k]; p < ns[k + 1]; p++) {
      const c = mem2[p];
      const x = (c % nx) - cxk, y = (((c / nx) | 0) % ny) - cyk, z = ((c / nxy) | 0) - czk;
      const du = x * u[0] + y * u[1] + z * u[2], dv = x * v[0] + y * v[1] + z * v[2];
      if (du * du + dv * dv > 1) secMask |= 1 << (Math.min(11, Math.floor((Math.atan2(dv, du) + Math.PI) / (Math.PI / 6))));
      const p1 = du * c1 + dv * s1, p2 = -du * s1 + dv * c1;
      if (p1 < lo1) lo1 = p1; if (p1 > hi1) hi1 = p1;
      if (p2 < lo2) lo2 = p2; if (p2 > hi2) hi2 = p2;
    }
    const w1 = hi1 - lo1 + 1, w2 = hi2 - lo2 + 1;
    nodeW[k] = Math.max(w1, w2); nodeT[k] = Math.min(w1, w2);
    let bits = 0; for (let q2 = secMask; q2; q2 &= q2 - 1) bits++;
    nodeRing[k] = bits / 12;
  }
  for (let k = 0; k < nNodes; k++) nodeWG[k] = nodeW[k];
  // Comps of one slice that lie close together (the slats of a slotted plate) are one cross-section.
  {
    const byBin = new Map();
    for (let k = 0; k < nNodes; k++) { if (!byBin.has(nodeBin[k])) byBin.set(nodeBin[k], []); byBin.get(nodeBin[k]).push(k); }
    for (const list of byBin.values()) {
      if (list.length < 2) continue;
      const par = list.map((_, i) => i);
      const find = i => { while (par[i] !== i) { par[i] = par[par[i]]; i = par[i]; } return i; };
      for (let i = 0; i < list.length; i++) for (let j = i + 1; j < list.length; j++) {
        const a = list[i], b = list[j];
        const d = Math.hypot(nc[3 * a] - nc[3 * b], nc[3 * a + 1] - nc[3 * b + 1], nc[3 * a + 2] - nc[3 * b + 2]);
        if (d <= 0.5 * (nodeW[a] + nodeW[b]) + 3) par[find(i)] = find(j);
      }
      const groups = new Map();
      list.forEach((k, i) => { const r = find(i); if (!groups.has(r)) groups.set(r, []); groups.get(r).push(k); });
      for (const g of groups.values()) {
        if (g.length < 2) continue;
        let gx = 0, gy = 0, gz = 0, tx = 0, ty = 0, tz = 0, m = 0;
        for (const k of g) { gx += nc[3 * k] * nodeCnt[k]; gy += nc[3 * k + 1] * nodeCnt[k]; gz += nc[3 * k + 2] * nodeCnt[k]; m += nodeCnt[k]; tx += tgs[3 * k]; ty += tgs[3 * k + 1]; tz += tgs[3 * k + 2]; }
        gx /= m; gy /= m; gz /= m;
        const tg = unit([tx, ty, tz], ev.vecs[0]);
        const u = perpTo(tg), v = cross(tg, u);
        let suu = 0, svv = 0, suv = 0;
        const pts2 = [];
        for (const k of g) for (let p = ns[k]; p < ns[k + 1]; p++) {
          const c = mem2[p];
          const x = (c % nx) - gx, y = (((c / nx) | 0) % ny) - gy, z = ((c / nxy) | 0) - gz;
          const du = x * u[0] + y * u[1] + z * u[2], dv = x * v[0] + y * v[1] + z * v[2];
          suu += du * du; svv += dv * dv; suv += du * dv; pts2.push(du, dv);
        }
        const th = 0.5 * Math.atan2(2 * suv, suu - svv), c1 = Math.cos(th), s1 = Math.sin(th);
        let lo1 = Infinity, hi1 = -Infinity, lo2 = Infinity, hi2 = -Infinity;
        for (let i = 0; i < pts2.length; i += 2) {
          const p1 = pts2[i] * c1 + pts2[i + 1] * s1, p2 = -pts2[i] * s1 + pts2[i + 1] * c1;
          if (p1 < lo1) lo1 = p1; if (p1 > hi1) hi1 = p1; if (p2 < lo2) lo2 = p2; if (p2 > hi2) hi2 = p2;
        }
        const w1 = hi1 - lo1 + 1, w2 = hi2 - lo2 + 1;
        // only a flat strip of slats counts as one cross-section; a pile of touching turns does not
        if (Math.min(w1, w2) <= 4) for (const k of g) nodeWG[k] = Math.max(w1, w2);
      }
    }
  }
  // width profile per bin
  const wProf = new Float64Array(nb), wCnt = new Int32Array(nb);
  for (let k = 0; k < nNodes; k++) { wProf[nodeBin[k]] += nodeWG[k]; wCnt[nodeBin[k]]++; }
  for (let b = 0; b < nb; b++) if (wCnt[b]) wProf[b] /= wCnt[b];
  an.wProf = wProf; an.binCum = binCount;
  const lo = nb >= 8 ? Math.floor(nb * 0.15) : 0, hi = nb >= 8 ? Math.ceil(nb * 0.85) : nb;
  const mw = [], mt = [], mr = [];
  for (let k = 0; k < nNodes; k++) if (nodeBin[k] >= lo && nodeBin[k] < hi) { mw.push(nodeW[k]); mt.push(nodeT[k]); if (nodeCnt[k] >= 8) mr.push(nodeRing[k]); }
  if (!mw.length) for (let k = 0; k < nNodes; k++) { mw.push(nodeW[k]); mt.push(nodeT[k]); if (nodeCnt[k] >= 8) mr.push(nodeRing[k]); }
  { const g2 = []; for (let k = 0; k < nNodes; k++) if (nodeBin[k] >= lo && nodeBin[k] < hi) g2.push(nodeWG[k]); an.wg = g2.length ? median(g2) : 0; }
  an.w = median(mw); an.tMinor = median(mt); an.ring = mr.length ? median(mr) : 0;

  // spanning tree, diameter path
  const treeAdj = Array.from({ length: nNodes }, () => []);
  const seen = new Uint8Array(nNodes), q = [0];
  seen[0] = 1;
  let treeEdges = 0;
  for (let qi = 0; qi < q.length; qi++) {
    const u = q[qi];
    for (const v of adj[u]) if (!seen[v]) { seen[v] = 1; q.push(v); treeAdj[u].push(v); treeAdj[v].push(u); treeEdges++; }
  }
  const nodeDist = (u, v) => Math.hypot(nc[3 * u] - nc[3 * v], nc[3 * u + 1] - nc[3 * v + 1], nc[3 * u + 2] - nc[3 * v + 2]);
  const sweep = src => {
    const d = new Float64Array(nNodes).fill(-1), par = new Int32Array(nNodes).fill(-1);
    d[src] = 0; const st = [src]; let best = src;
    for (let qi = 0; qi < st.length; qi++) {
      const u = st[qi];
      if (d[u] > d[best]) best = u;
      for (const v of treeAdj[u]) if (d[v] < 0) { d[v] = d[u] + nodeDist(u, v); par[v] = u; st.push(v); }
    }
    return { best, par };
  };
  const sw1 = sweep(0), sw2 = sweep(sw1.best);
  const path = [];
  for (let u = sw2.best; u >= 0; u = sw2.par[u]) path.push(u);
  // path runs sw2.best -> sw1.best; order it from the lower bin end
  if (nodeBin[path[0]] > nodeBin[path[path.length - 1]]) path.reverse();
  const cycles = links.length / 2 - treeEdges;
  const pts = [];
  const world = (x, y, z) => [origin[0] + (x + 0.5) * h, origin[1] + (y + 0.5) * h, origin[2] + (z + 0.5) * h];
  const cellPos = c => world(c % nx, ((c / nx) | 0) % ny, (c / nxy) | 0);
  for (const u of path) pts.push(world(nc[3 * u], nc[3 * u + 1], nc[3 * u + 2]));
  // The first slices around an end are caps centred off the axis: replace them by a straight run-in that
  // stops at the last cell of the form along the end direction.
  const closed = cycles > 0 && pts.length > 3 && norm(sub(pts[pts.length - 1], pts[0])) <= Math.max(4, 1.3 * an.w + 2) * h;
  {
    const m = Math.min(Math.round(an.w * 0.6) + 1, Math.floor(pts.length / 4));
    if (!closed && m >= 2 && pts.length >= 4 * m + 1) {
      const pb = path.map(u => nodeBin[u]);
      const runIn = (from, step) => {
        const q0 = pts[from + step * m], q1 = pts[from + step * 2 * m];
        const t = sub(q0, q1), l = norm(t);
        if (l < 1e-12) return;
        const u = t.map(v => v / l);
        const lastBin = pb[from + step * m];
        const firstBin = pb[from];
        let send = 0, any = false;
        for (let i = 0; i < n; i++) {
          const b = cellBin[i];
          if (b < Math.min(firstBin, lastBin) || b > Math.max(firstBin, lastBin)) continue;
          const c = cells[i];
          const pp = cellPos(c);
          const s2 = (pp[0] - q0[0]) * u[0] + (pp[1] - q0[1]) * u[1] + (pp[2] - q0[2]) * u[2];
          if (s2 > send) send = s2;
          any = true;
        }
        if (!any) return;
        send += 0.5 * h;
        for (let i = 0; i < m; i++) {
          const f = (m - i) / m; // node i sits between q0 (f=0) and the end (f=1)
          const q = pts[from + step * i];
          q[0] = q0[0] + u[0] * send * f; q[1] = q0[1] + u[1] * send * f; q[2] = q0[2] + u[2] * send * f;
        }
      };
      runIn(0, 1); runIn(pts.length - 1, -1);
    }
  }
  // one smoothing pass, ends fixed
  const sm = pts.map(p => p.slice());
  for (let i = 1; i < pts.length - 1; i++) for (let k = 0; k < 3; k++) sm[i][k] = 0.25 * pts[i - 1][k] + 0.5 * pts[i][k] + 0.25 * pts[i + 1][k];
  let Ls = 0;
  for (let i = 1; i < sm.length; i++) Ls += norm(sub(sm[i], sm[i - 1]));
  const chord = sm.length > 1 ? norm(sub(sm[sm.length - 1], sm[0])) : 0;
  if (closed) Ls += chord;
  an.path = sm; an.Ls = Ls; an.chord = chord; an.closed = closed; an.cycles = cycles;
  // side branches: leaves not on the diameter path, traced back to it
  const onPath = new Uint8Array(nNodes); for (const u of path) onPath[u] = 1;
  an.branches = [];
  // (tree leaves)
  const leaves = [];
  for (let u = 0; u < nNodes; u++) if (!onPath[u] && treeAdj[u].length === 1) leaves.push(u);
  if (leaves.length) {
    // BFS from the path to get parents toward the path
    const par2 = new Int32Array(nNodes).fill(-2), qq = [];
    for (const u of path) { par2[u] = -1; qq.push(u); }
    for (let qi = 0; qi < qq.length; qi++) { const u = qq[qi]; for (const v of treeAdj[u]) if (par2[v] === -2) { par2[v] = u; qq.push(v); } }
    for (const lf of leaves) {
      const pl = [];
      for (let u = lf; u >= 0; u = par2[u]) { pl.push(u); if (onPath[u]) break; }
      if (pl.length >= 4) an.branches.push(pl.reverse().map(u => world(nc[3 * u], nc[3 * u + 1], nc[3 * u + 2])));
    }
    an.branches.sort((p, q2) => q2.length - p.length);
  }
  return an;
}

// Valley in the width profile along the geodesic coordinate, or null.
function findNeck(an, h) {
  const nb = an.nb, w = an.wProf;
  if (nb < 7) return null;
  const sm = new Float64Array(nb);
  for (let b = 0; b < nb; b++) {
    const a0 = w[Math.max(0, b - 1)], a1 = w[b], a2 = w[Math.min(nb - 1, b + 1)];
    sm[b] = 0.25 * a0 + 0.5 * a1 + 0.25 * a2;
  }
  const Lm = new Float64Array(nb), Rm = new Float64Array(nb), La = new Int32Array(nb), Ra = new Int32Array(nb);
  let m = -1, ma = 0;
  for (let b = 0; b < nb; b++) { if (sm[b] > m) { m = sm[b]; ma = b; } Lm[b] = m; La[b] = ma; }
  m = -1; ma = nb - 1;
  for (let b = nb - 1; b >= 0; b--) { if (sm[b] >= m) { m = sm[b]; ma = b; } Rm[b] = m; Ra[b] = ma; }
  let best = null;
  for (let k = 2; k < nb - 2; k++) {
    if (sm[k] > sm[k - 1] + 1e-9 || sm[k] > sm[k + 1] + 1e-9) continue;
    const pk = Math.min(Lm[k], Rm[k]), pmax = Math.max(Lm[k], Rm[k]);
    if (pk < 3) continue;
    const v = sm[k];
    if (pk - v < 1.0) continue;
    if (k - La[k] < 2 || Ra[k] - k < 2) continue;
    if (an.binCum[k] < 12 || an.n - an.binCum[k + 1] < 12) continue;
    // the narrow stretch around the valley, and how abruptly each side widens beyond it
    let lo = k, hi = k;
    const lim = v * 1.08 + 0.3;
    while (lo > 0 && sm[lo - 1] <= lim) lo--;
    while (hi < nb - 1 && sm[hi + 1] <= lim) hi++;
    let jl = 0, jr = 0;
    for (let b = Math.max(0, lo - 3); b < lo; b++) jl = Math.max(jl, sm[b]);
    for (let b = hi + 1; b <= Math.min(nb - 1, hi + 3); b++) jr = Math.max(jr, sm[b]);
    const abruptL = jl / v >= 1.5, abruptR = jr / v >= 1.5;
    const r = v / pk;
    // a neck: both sides clearly wider and one side widening quickly; or one side far wider (a blade) widening
    // quickly while the other side is still wider than the neck
    const twoSided = r <= 0.55 && (abruptL || abruptR);
    const wideSideJump = Lm[k] >= Rm[k] ? jl : jr;
    const oneSided = v / pmax <= 0.3 && pk / v >= 1.25 && wideSideJump / v >= 2;
    if (!twoSided && !oneSided) continue;
    const score = Math.min(r, 0.55);
    if (!best || score < best.score - 1e-9) best = { k, score, lo, hi, v, abruptL, abruptR };
  }
  if (!best) return null;
  const { lo, hi } = best;
  return { lo, hi, width: best.v, abruptL: best.abruptL, abruptR: best.abruptR, midG: (lo + hi + 1) * 3, ratio: best.score };
}

// ---------------------------------------------------------------------------------------------------------------
// Classification
// ---------------------------------------------------------------------------------------------------------------
function classify(an, h, areaEst) {
  const E = an.ext;
  const Ls = Math.max(an.Ls, E[0]);
  const w = Math.max(an.w * h, h);
  const T = Math.min(an.tMed * h, w);
  // a cross-section of a few cells cannot show its shape: take it as round
  const lam = Ls / w, phi = an.w <= 3.5 ? Math.max(Math.min(1, T / w), 0.8) : Math.min(1, T / w);
  const wrap = an.tMinor * h / Math.max(T, h);
  const curved = an.closed || (an.chord > 0 && an.Ls / an.chord > 1.2);
  let kind, conf = 0.9, note;
  // area of the thin sheet versus the strip the slices account for: a wrapped shell covers more than its slices do
  const areaRatio = (an.n / Math.max(1, an.tMed)) / Math.max(1, (an.Ls / h) * an.w);
  const bulky = E[2] / h >= 4 * Math.max(1, an.tMed) && E[1] / h >= 1.6 * an.w;
  const deep = E[2] >= 0.4 * E[1]; // a gently bent sheet stays a plate
  if (deep && ((phi < 0.25 && wrap >= 2.6 && an.w >= 3.5) || (phi < 0.35 && areaRatio > 1.4 && bulky && (!an.closed || E[2] / h > 1.3 * an.w)))) {
    kind = 'shell';
    note = 'thin and curved across its width';
    if (wrap < 3.5) conf -= 0.2;
    if (lam >= 4 && an.ring >= 0.9) { kind = 'tube'; note = 'hollow strand: thin wall all the way around'; conf = Math.min(conf, 0.75); }
  } else if (lam >= 4) {
    if (curved) {
      kind = 'strand';
      if (phi < 0.3) note = an.closed ? 'flat strap loop' : 'flat strap';
    } else if (an.tMed <= 2.2 && (an.wg || 0) >= 1.8 * an.w && E[1] / h >= 2.2 * an.w && an.Ls / Math.max(E[0], h) < 1.3) {
      kind = 'plate';
      note = 'wide thin sheet whose slices break into slats (slotted or ribbed)';
      conf = Math.min(conf, 0.7);
    } else if (phi >= 0.7) {
      kind = (lam >= 6 && T / Ls <= 0.04) ? 'strand' : 'bar';
      if (lam < 7) { conf -= 0.2; note = 'round and straight: strand or bar'; }
    } else kind = 'bar';
    if (lam < 5) { conf -= 0.2; note = note || 'short for a strand or bar'; }
    if (kind === 'bar' && phi < 0.12) note = note || 'thin flat strip';
  } else if (phi < 0.25) {
    const flat = E[2] <= 2.2 * T + 1.5 * h;
    kind = flat ? 'plate' : 'shell';
    if (phi > 0.18) { conf -= 0.2; note = 'thin, may be a blob'; }
    if (an.interior === 0 && flat) note = note || 'one cell thick: surface or open sheet, true thickness below grid resolution';
  } else {
    kind = 'blob';
    if (lam >= 2.5) { conf -= 0.25; note = 'short bar or blob'; }
    if (lam > 3.4) conf -= 0.1;
    if (phi < 0.35) { conf -= 0.2; note = note || 'thin for a blob'; }
  }
  if (lam > 3.2 && lam < 4.8) conf = Math.min(conf, 0.6);
  const alongLen = kind === 'strand' || kind === 'bar' || kind === 'tube';
  // typical thickness of the form, less the one cell that surface voxels add on a solid body
  const tt = an.tTyp >= 3 ? an.tTyp - 1 : an.tTyp;
  let thickness = Math.max(h, Math.min(tt * h, Math.max(w, tt * h))), width = alongLen && kind !== 'plate' ? w : E[1];
  let length = alongLen ? Ls : kind === 'plate' ? an.wideLen : E[0];
  if (kind === 'strand' && areaEst > 0 && an.tMed <= 2.2) {
    const d = areaEst / (Math.PI * Ls);
    if (d > 0 && d < T) { thickness = d; width = d; note = (note ? note + '; ' : '') + 'thickness from surface area (below grid resolution)'; }
  }
  return { kind, confidence: Math.max(0.3, Math.min(1, conf)), note, length, width, thickness };
}

// ---------------------------------------------------------------------------------------------------------------
// readForm
// ---------------------------------------------------------------------------------------------------------------
export function readForm(mesh, grid) {
  const [nx, ny, nz] = grid.dims, h = grid.h, origin = grid.origin;
  const N = nx * ny * nz, nxy = nx * ny;
  // work copy with the outer layer cleared, so neighbour offsets never leave the array
  const S = new Uint8Array(grid.solid);
  for (let z = 0; z < nz; z++) for (let y = 0; y < ny; y++) for (let x = 0; x < nx; x++) {
    if (x === 0 || y === 0 || z === 0 || x === nx - 1 || y === ny - 1 || z === nz - 1) S[x + nx * (y + ny * z)] = 0;
  }
  const { off, wt, fwd } = makeOffsets(nx, ny);
  const solidCells = [];
  for (let c = 0; c < N; c++) if (S[c]) solidCells.push(c);
  const nSolid = solidCells.length;
  const read = { regions: [], regionOf: new Int16Array(N).fill(-1), flexLines: [], symmetry: { plane: null, score: 0 }, skeleton: [] };
  if (nSolid === 0) return read;

  const d2 = edt2(S, nx, ny, nz);
  const lt = localThickness(S, d2, nx, ny, nz, off);
  const C = { nx, ny, nz, nxy, N, h, origin, S, lt, off, wt, fwd, mem: new Uint8Array(N), dist: new Int32Array(N), comp: new Int32Array(N).fill(-1), anCache: new Map() };

  // ---- A. connected pieces, cut at narrow cross-sections --------------------------------------------------
  const minCells = Math.max(8, Math.ceil(0.005 * nSolid));
  const cutMark = new Uint8Array(N);
  const one = new Int32Array(N).fill(-1);
  for (const c of solidCells) one[c] = 0;
  let pc = splitDisconnected(C, one, solidCells);
  pc = cutNecks(C, pc, solidCells, cutMark);

  // ---- B. regions by thickness continuity inside each piece, then cut again ---------------------------------
  let lab = segmentByThickness(C, solidCells, grid.part || null, pc);
  absorbTiny(C, lab, solidCells, minCells, pc);
  lab = cutNecks(C, lab, solidCells, cutMark);
  lab = splitDisconnected(C, lab, solidCells);
  absorbTiny(C, lab, solidCells, minCells, null);

  lab = splitThickAttachments(C, lab, solidCells, minCells);
  if (grid.part) lab = splitEndParts(C, lab, solidCells, vertexParts(mesh, grid));
  lab = dissolveConnectors(C, lab, solidCells, cutMark);

  // ---- C. final regions, ordered by size -------------------------------------------------------------------
  const groups = groupCells(lab, solidCells).filter(g => g.length > 0);
  groups.sort((a, b) => b.length - a.length || a[0] - b[0]);
  const R = groups.length;
  const rid = new Int32Array(N).fill(-1);
  groups.forEach((g, i) => { for (let k = 0; k < g.length; k++) rid[g[k]] = i; });

  // triangle area per region (surface-area estimate of thin strands)
  const area = new Float64Array(R);
  {
    const P = mesh.positions, I = mesh.indices, inv = 1 / h;
    for (let t = 0; t < I.length; t += 3) {
      const a = I[t] * 3, b = I[t + 1] * 3, c = I[t + 2] * 3;
      const ux = P[b] - P[a], uy = P[b + 1] - P[a + 1], uz = P[b + 2] - P[a + 2];
      const vx = P[c] - P[a], vy = P[c + 1] - P[a + 1], vz = P[c + 2] - P[a + 2];
      const ar = 0.5 * Math.hypot(uy * vz - uz * vy, uz * vx - ux * vz, ux * vy - uy * vx);
      const gx = Math.floor(((P[a] + P[b] + P[c]) / 3 - origin[0]) * inv), gy = Math.floor(((P[a + 1] + P[b + 1] + P[c + 1]) / 3 - origin[1]) * inv), gz = Math.floor(((P[a + 2] + P[b + 2] + P[c + 2]) / 3 - origin[2]) * inv);
      if (gx < 0 || gy < 0 || gz < 0 || gx >= nx || gy >= ny || gz >= nz) continue;
      const r = rid[gx + nx * (gy + ny * gz)];
      if (r >= 0) area[r] += ar;
    }
  }

  const ans = [], cls = [];
  for (let i = 0; i < R; i++) {
    const an = analyze(C, groups[i]);
    ans.push(an);
    cls.push(classify(an, h, area[i]));
  }
  for (let i = 0; i < R; i++) {
    const an = ans[i], cl = cls[i];
    const axis = (cl.kind === 'strand' && !an.closed && an.chord > 0.5 * an.Ls)
      ? unit(sub(an.path[an.path.length - 1], an.path[0]), an.e[0]) : an.e[0].slice();
    const reg = { id: i, kind: cl.kind, cells: null, axis, length: cl.length, thickness: cl.thickness,
      width: cl.width, centroid: an.centroid, confidence: cl.confidence };
    reg.cells = Uint32Array.from(groups[i]);
    if (cl.note) reg.note = cl.note;
    if (an.interior === 0 && an.n > 0 && !reg.note && (cl.kind === 'plate' || cl.kind === 'shell')) reg.note = 'no interior cells: open or zero-thickness surface';
    if (an.closed && (cl.kind === 'strand' || cl.kind === 'bar')) reg.closed = true;
    read.regions.push(reg);
    for (let k = 0; k < groups[i].length; k++) read.regionOf[groups[i][k]] = i;
    if ((cl.kind === 'strand' || cl.kind === 'bar' || cl.kind === 'tube') && an.path.length >= 2) {
      const pts = an.path;
      const f = new Float32Array(pts.length * 3);
      pts.forEach((p, j) => { f[3 * j] = p[0]; f[3 * j + 1] = p[1]; f[3 * j + 2] = p[2]; });
      const sk = { region: i, points: f };
      if (an.closed && cl.kind !== 'tube') sk.closed = true;
      read.skeleton.push(sk);
      for (const br of an.branches.slice(0, 4)) {
        const g = new Float32Array(br.length * 3);
        br.forEach((p, j) => { g[3 * j] = p[0]; g[3 * j + 1] = p[1]; g[3 * j + 2] = p[2]; });
        read.skeleton.push({ region: i, points: g, branch: true });
      }
    }
  }

  // ---- D. flex lines ---------------------------------------------------------------------------------------
  const ctx = { C, rid, ans, cls, read, cutMark, R };
  neckFlexLines(ctx);
  footwearFlexLine(ctx);

  // ---- E. symmetry -----------------------------------------------------------------------------------------
  read.symmetry = findSymmetry(C, solidCells, S);
  return read;
}

// ---------------------------------------------------------------------------------------------------------------
// Segmentation helpers
// ---------------------------------------------------------------------------------------------------------------
function groupCells(lab, solidCells) {
  let max = -1;
  for (const c of solidCells) if (lab[c] > max) max = lab[c];
  const cnt = new Int32Array(max + 2);
  for (const c of solidCells) if (lab[c] >= 0) cnt[lab[c] + 1]++;
  const out = [];
  for (let i = 0; i <= max; i++) out.push(new Int32Array(cnt[i + 1]));
  const fill = new Int32Array(max + 1);
  for (const c of solidCells) { const l = lab[c]; if (l >= 0) out[l][fill[l]++] = c; }
  return out;
}

function segmentByThickness(C, solidCells, partArr, pc) {
  const { N, lt, off, fwd, S } = C;
  const q = new Int8Array(N).fill(-1);
  for (const c of solidCells) q[c] = Math.round(2 * Math.log2(LTO + Math.max(2, lt[c])));
  const lab = new Int32Array(N).fill(-1);
  let nl = 0;
  const stack = new Int32Array(solidCells.length);
  const cnt = [], sum = [];
  for (const s of solidCells) {
    if (lab[s] >= 0) continue;
    let sp = 0; stack[sp++] = s; lab[s] = nl;
    let m = 0, sl = 0;
    while (sp > 0) {
      const c = stack[--sp]; m++; sl += Math.log(LTO + Math.max(2, lt[c]));
      for (let k = 0; k < 26; k++) {
        const n = c + off[k];
        if (S[n] && lab[n] < 0 && q[n] === q[c] && pc[n] === pc[c]) { lab[n] = nl; stack[sp++] = n; }
      }
    }
    cnt.push(m); sum.push(sl); nl++;
  }
  // part hint: dominant node of each component
  let hist = null;
  if (partArr) {
    hist = Array.from({ length: nl }, () => null);
    for (const c of solidCells) {
      if (S[c] !== 1 || partArr[c] < 0) continue;
      const l = lab[c];
      if (!hist[l]) hist[l] = new Map();
      hist[l].set(partArr[c], (hist[l].get(partArr[c]) || 0) + 1);
    }
  }
  // interface statistics between components
  const emap = new Map();
  const ea = [], eb = [], ec = [], esa = [], esb = [];
  for (const c of solidCells) {
    const lc = lab[c];
    for (let k = 0; k < fwd.length; k++) {
      const n = c + fwd[k];
      if (!S[n]) continue;
      const ln = lab[n];
      if (ln === lc || pc[n] !== pc[c]) continue;
      let a = lc, b = ln, la = Math.log(LTO + Math.max(2, lt[c])), lb = Math.log(LTO + Math.max(2, lt[n]));
      if (a > b) { const t = a; a = b; b = t; const u = la; la = lb; lb = u; }
      const key = a * nl + b;
      let idx = emap.get(key);
      if (idx === undefined) { idx = ea.length; emap.set(key, idx); ea.push(a); eb.push(b); ec.push(0); esa.push(0); esb.push(0); }
      ec[idx]++; esa[idx] += la; esb[idx] += lb;
    }
  }
  const E = ea.length;
  const smooth = new Float64Array(E);
  for (let i = 0; i < E; i++) smooth[i] = Math.abs(esa[i] - esb[i]) / ec[i];
  const ord = Array.from({ length: E }, (_, i) => i).sort((x, y) => smooth[x] - smooth[y] || x - y);
  const par = Int32Array.from({ length: nl }, (_, i) => i);
  const find = x => { while (par[x] !== x) { par[x] = par[par[x]]; x = par[x]; } return x; };
  const rc = cnt.slice(), rs = sum.slice();
  const domOf = r => {
    if (!hist || !hist[r]) return null;
    let best = -1, bc = 0, tot = 0;
    for (const [p, v] of hist[r]) { tot += v; if (v > bc || (v === bc && p < best)) { bc = v; best = p; } }
    return tot ? { p: best, pur: bc / tot } : null;
  };
  for (const i of ord) {
    const ra = find(ea[i]), rb = find(eb[i]);
    if (ra === rb) continue;
    let ithr = 0.55, rthr = 0.65;
    if (hist) {
      const da = domOf(ra), db = domOf(rb);
      if (da && db && da.p !== db.p && da.pur >= 0.85 && db.pur >= 0.85) { ithr = 0.25; rthr = 0.5; }
    }
    if (smooth[i] > ithr) break;
    if (Math.abs(rs[ra] / rc[ra] - rs[rb] / rc[rb]) > rthr) continue;
    par[rb] = ra; rc[ra] += rc[rb]; rs[ra] += rs[rb];
    if (hist) {
      if (hist[rb]) { if (!hist[ra]) hist[ra] = new Map(); for (const [p, v] of hist[rb]) hist[ra].set(p, (hist[ra].get(p) || 0) + v); }
    }
  }
  // Second look: regions whose whole shared interface is smooth (a taper that the mean test cut) join up.
  {
    const agg = new Map();
    for (let i = 0; i < E; i++) {
      let ra = find(ea[i]), rb = find(eb[i]);
      if (ra === rb) continue;
      let sa = esa[i], sb = esb[i];
      if (ra > rb) { const t = ra; ra = rb; rb = t; const u = sa; sa = sb; sb = u; }
      const key = ra * nl + rb;
      let e = agg.get(key);
      if (!e) { e = { a: ra, b: rb, c: 0, sa: 0, sb: 0 }; agg.set(key, e); }
      e.c += ec[i]; e.sa += sa; e.sb += sb;
    }
    const list = [...agg.values()].filter(e => e.c >= 12).map(e => ({ ...e, d: Math.abs(e.sa - e.sb) / e.c }));
    list.sort((x, y) => x.d - y.d || x.a - y.a || x.b - y.b);
    for (const e of list) {
      if (e.d > 0.2) break;
      const ra = find(e.a), rb = find(e.b);
      if (ra !== rb) { par[rb] = ra; rc[ra] += rc[rb]; rs[ra] += rs[rb]; }
    }
  }
  const ids = new Int32Array(nl).fill(-1);
  let m = 0;
  for (let i = 0; i < nl; i++) { const r = find(i); if (ids[r] < 0) ids[r] = m++; ids[i] = ids[r]; }
  for (const c of solidCells) lab[c] = ids[lab[c]];
  return lab;
}

function labelAdjacency(C, lab, solidCells, pc) {
  const { fwd, S } = C;
  const map = new Map();
  for (const c of solidCells) {
    const lc = lab[c];
    if (lc < 0) continue;
    for (let k = 0; k < fwd.length; k++) {
      const n = c + fwd[k];
      if (!S[n]) continue;
      const ln = lab[n];
      if (ln === lc || ln < 0 || (pc && pc[n] !== pc[c])) continue;
      const a = Math.min(lc, ln), b = Math.max(lc, ln);
      const key = a * 1048576 + b;
      map.set(key, (map.get(key) || 0) + 1);
    }
  }
  return map;
}

// Merge regions smaller than minCells into the neighbour sharing most contact (labels edited in place).
function absorbTiny(C, lab, solidCells, minCells, pc) {
  for (let pass = 0; pass < 10; pass++) {
    const sizes = new Map();
    for (const c of solidCells) { const l = lab[c]; if (l >= 0) sizes.set(l, (sizes.get(l) || 0) + 1); }
    const adj = labelAdjacency(C, lab, solidCells, pc);
    const nbrs = new Map();
    for (const [key, v] of adj) {
      const a = Math.floor(key / 1048576), b = key % 1048576;
      if (!nbrs.has(a)) nbrs.set(a, []); if (!nbrs.has(b)) nbrs.set(b, []);
      nbrs.get(a).push([b, v]); nbrs.get(b).push([a, v]);
    }
    const tiny = [...sizes.entries()].filter(([, m]) => m < minCells).sort((x, y) => x[1] - y[1] || x[0] - y[0]);
    if (!tiny.length) break;
    const remap = new Map();
    let changed = false;
    const res = l => { while (remap.has(l)) l = remap.get(l); return l; };
    for (const [l] of tiny) {
      if (remap.has(l)) continue;
      const list = (nbrs.get(l) || []).map(([o, v]) => [res(o), v]).filter(([o]) => o !== l);
      if (!list.length) continue;
      let best = list[0];
      for (const e of list) if (e[1] > best[1] || (e[1] === best[1] && e[0] < best[0])) best = e;
      remap.set(l, best[0]); changed = true;
    }
    if (!changed) break;
    for (const c of solidCells) { const l = lab[c]; if (l >= 0 && remap.has(l)) lab[c] = res(l); }
  }
  return lab;
}

function splitDisconnected(C, lab, solidCells) {
  const { N, off, S } = C;
  const out = new Int32Array(N).fill(-1);
  const stack = new Int32Array(solidCells.length);
  let nl = 0;
  for (const s of solidCells) {
    if (out[s] >= 0 || lab[s] < 0) continue;
    let sp = 0; stack[sp++] = s; out[s] = nl;
    const l = lab[s];
    while (sp > 0) {
      const c = stack[--sp];
      for (let k = 0; k < 26; k++) {
        const n = c + off[k];
        if (S[n] && out[n] < 0 && lab[n] === l) { out[n] = nl; stack[sp++] = n; }
      }
    }
    nl++;
  }
  return out;
}

// ---------------------------------------------------------------------------------------------------------------
// Flex lines
// ---------------------------------------------------------------------------------------------------------------
function cellWorld(C, c, out) {
  const { nx, ny, nxy, h, origin } = C;
  out[0] = origin[0] + ((c % nx) + 0.5) * h;
  out[1] = origin[1] + ((((c / nx) | 0) % ny) + 0.5) * h;
  out[2] = origin[2] + (((c / nxy) | 0) + 0.5) * h;
  return out;
}

function neckFlexLines(ctx) {
  const { C, rid, ans, cls, read, cutMark, R } = ctx;
  const { off, S, h } = C;
  const N = C.N;
  const pairCount = new Map();
  // unique interface cells per pair
  const iface = new Map();
  for (let c = 0; c < N; c++) {
    if (!S[c]) continue;
    const a = rid[c];
    if (a < 0) continue;
    let touched = null;
    for (let k = 0; k < 26; k++) {
      const n = c + off[k];
      if (!S[n]) continue;
      const b = rid[n];
      if (b < 0 || b === a) continue;
      if (!touched) touched = new Set();
      if (touched.has(b)) continue;
      touched.add(b);
      const key = Math.min(a, b) * R + Math.max(a, b);
      let e = iface.get(key);
      if (!e) { e = { a: Math.min(a, b), b: Math.max(a, b), cells: [] }; iface.set(key, e); }
      e.cells.push(c);
      pairCount.set(key, (pairCount.get(key) || 0) + 1);
    }
  }
  const chainKinds = new Set(['bar', 'strand', 'tube']);
  const keys = [...iface.keys()].sort((x, y) => x - y);
  for (const key of keys) {
    const e = iface.get(key);
    if (e.cells.length < 3) continue;
    const ka = cls[e.a].kind, kb = cls[e.b].kind;
    const nI = e.cells.length / 2;
    let marked = 0;
    for (const c of e.cells) if (cutMark[c]) marked++;
    const fromCut = marked >= 0.5 * e.cells.length;
    const areaOf = i => ans[i].n / Math.max(1, ans[i].ext[0] / h);
    const neckLike = nI <= 0.6 * Math.min(areaOf(e.a), areaOf(e.b));
    const chainPlate = (chainKinds.has(ka) && kb === 'plate') || (chainKinds.has(kb) && ka === 'plate');
    if (!(fromCut || (neckLike && ka !== 'shell' && kb !== 'shell' && !(ka === 'blob' && kb === 'blob')) || chainPlate)) continue;
    // geometry
    const p = [0, 0, 0], t = [0, 0, 0];
    for (const c of e.cells) { cellWorld(C, c, t); p[0] += t[0]; p[1] += t[1]; p[2] += t[2]; }
    p[0] /= e.cells.length; p[1] /= e.cells.length; p[2] /= e.cells.length;
    const Rr = Math.max(3, 1.6 * Math.sqrt(e.cells.length)) * h;
    const near = (r, out) => {
      let m = 0, sx = 0, sy = 0, sz = 0;
      const cells = ans[r] && read.regions[r].cells;
      for (let i = 0; i < cells.length; i++) {
        cellWorld(C, cells[i], t);
        if (Math.abs(t[0] - p[0]) > Rr || Math.abs(t[1] - p[1]) > Rr || Math.abs(t[2] - p[2]) > Rr) continue;
        if (Math.hypot(t[0] - p[0], t[1] - p[1], t[2] - p[2]) > Rr) continue;
        sx += t[0]; sy += t[1]; sz += t[2]; m++;
        out.push(cells[i]);
      }
      return m ? [sx / m, sy / m, sz / m] : [p[0], p[1], p[2]];
    };
    const la = [], lb = [];
    const ca = near(e.a, la), cb = near(e.b, lb);
    let d = unit(sub(cb, ca), read.regions[e.a].axis);
    // cross-section: nearby cells of both regions within a slab around the interface
    let s11 = 0, s12 = 0, s22 = 0, m = 0;
    const u = perpTo(d), v = cross(d, u);
    const slab = [];
    for (const arr of [la, lb]) for (const c of arr) {
      cellWorld(C, c, t);
      const dx = t[0] - p[0], dy = t[1] - p[1], dz = t[2] - p[2];
      if (Math.abs(dx * d[0] + dy * d[1] + dz * d[2]) > 1.6 * h) continue;
      slab.push([dx * u[0] + dy * u[1] + dz * u[2], dx * v[0] + dy * v[1] + dz * v[2]]);
    }
    for (const [a1, b1] of slab) { s11 += a1 * a1; s12 += a1 * b1; s22 += b1 * b1; m++; }
    let axis, ratio = 1;
    if (m >= 3) {
      const th = 0.5 * Math.atan2(2 * s12, s11 - s22);
      const c1 = Math.cos(th), s1 = Math.sin(th);
      let lo1 = Infinity, hi1 = -Infinity, lo2 = Infinity, hi2 = -Infinity;
      for (const [a1, b1] of slab) {
        const q1 = a1 * c1 + b1 * s1, q2 = -a1 * s1 + b1 * c1;
        lo1 = Math.min(lo1, q1); hi1 = Math.max(hi1, q1); lo2 = Math.min(lo2, q2); hi2 = Math.max(hi2, q2);
      }
      const w1 = hi1 - lo1 + h, w2 = hi2 - lo2 + h;
      ratio = Math.max(w1, w2) / Math.min(w1, w2);
      const dirMajor = w1 >= w2 ? [c1, s1] : [-s1, c1];
      axis = unit([u[0] * dirMajor[0] + v[0] * dirMajor[1], u[1] * dirMajor[0] + v[1] * dirMajor[1], u[2] * dirMajor[0] + v[2] * dirMajor[1]]);
    }
    if (!axis || ratio < 1.4) {
      const up = Math.abs(d[1]) < 0.9 ? [0, 1, 0] : [1, 0, 0];
      axis = unit(cross(d, up));
    }
    // a narrow stretch around the interface: the line belongs at its centre
    const perp = cross(d, axis);
    const tail = (r, sgn) => {
      const cells = read.regions[r].cells, NB = 80;
      const l1 = new Float64Array(NB).fill(Infinity), h1 = new Float64Array(NB).fill(-Infinity);
      const l2 = new Float64Array(NB).fill(Infinity), h2 = new Float64Array(NB).fill(-Infinity), cn = new Int32Array(NB);
      for (let i = 0; i < cells.length; i++) {
        cellWorld(C, cells[i], t);
        const rx = t[0] - p[0], ry = t[1] - p[1], rz = t[2] - p[2];
        const sd = sgn * (rx * d[0] + ry * d[1] + rz * d[2]);
        const k = Math.floor(sd / h + 0.5);
        if (k < 0 || k >= NB) continue;
        const a1 = rx * axis[0] + ry * axis[1] + rz * axis[2], a2 = rx * perp[0] + ry * perp[1] + rz * perp[2];
        if (a1 < l1[k]) l1[k] = a1; if (a1 > h1[k]) h1[k] = a1;
        if (a2 < l2[k]) l2[k] = a2; if (a2 > h2[k]) h2[k] = a2;
        cn[k]++;
      }
      const wd = new Float64Array(NB); let mxw = 0;
      for (let k = 0; k < NB; k++) if (cn[k]) { wd[k] = Math.max(h1[k] - l1[k], h2[k] - l2[k]) + h; if (wd[k] > mxw) mxw = wd[k]; }
      let k = 0;
      while (k < NB && cn[k] && wd[k] <= 0.6 * mxw) k++;
      return k * h;
    };
    const shift = 0.5 * (tail(e.b, 1) - tail(e.a, -1));
    if (Math.abs(shift) > 0.5 * h) { p[0] += d[0] * shift; p[1] += d[1] * shift; p[2] += d[2] * shift; }
    let nrm = unit(cross(d, axis));
    // fixed sign convention: largest component positive
    let mi = 0; for (let k = 1; k < 3; k++) if (Math.abs(nrm[k]) > Math.abs(nrm[mi])) mi = k;
    if (nrm[mi] < 0) nrm = nrm.map(x => -x);
    read.flexLines.push({
      id: read.flexLines.length, point: p, axis, normal: nrm, between: [e.a, e.b], guessed: true,
      note: `guessed: ${fromCut ? 'narrow neck' : 'joint'} between ${ka} and ${kb}, check`,
    });
  }
}

// A long sole-like blob with a thin shell over it: ball line 70 % from the heel.
function footwearFlexLine(ctx) {
  const { C, ans, cls, read, R } = ctx;
  const { h, off, S } = C;
  const rid = ctx.rid;
  let best = null;
  for (let b = 0; b < R; b++) {
    if (cls[b].kind !== 'blob' && cls[b].kind !== 'plate') continue;
    const an = ans[b];
    const E = an.ext;
    if (E[0] < 2.2 * E[1] || E[0] < 3 * E[2] * 0.9) continue;
    // adjacent shell
    for (let s = 0; s < R; s++) {
      if (cls[s].kind !== 'shell') continue;
      let contact = 0;
      const cs = read.regions[s].cells;
      const { nx, ny, nxy } = C;
      for (let i = 0; i < cs.length && contact < 5; i++) {
        const c = cs[i], cx = c % nx, cy = ((c / nx) | 0) % ny, cz = (c / nxy) | 0;
        let hit = false;
        for (let dz = -2; dz <= 2 && !hit; dz++) for (let dy = -2; dy <= 2 && !hit; dy++) for (let dx = -2; dx <= 2; dx++) {
          const x = cx + dx, y = cy + dy, z = cz + dz;
          if (x < 0 || y < 0 || z < 0 || x >= nx || y >= ny || z >= C.nz) continue;
          const n = x + nx * (y + ny * z);
          if (S[n] && rid[n] === b) { hit = true; break; }
        }
        if (hit) contact++;
      }
      if (contact < 5) continue;
      const score = an.n * 1 + ans[s].n * 0.1;
      if (!best || score > best.score) best = { b, s, score };
    }
  }
  if (!best) return;
  const { b, s } = best;
  const an = ans[b];
  const e1 = an.e[0], e2 = an.e[1];
  let e3 = an.e[2];
  const tmp = [0, 0, 0];
  const sole = read.regions[b].cells, shell = read.regions[s].cells;
  const cb = an.centroid;
  const sh = ans[s].centroid;
  if (dot(sub(sh, cb), e3) < 0) e3 = e3.map(x => -x); // up = toward the shell
  // projections along the long axis
  let lo = Infinity, hi = -Infinity;
  for (const arr of [sole, shell]) for (let i = 0; i < arr.length; i++) {
    cellWorld(C, arr[i], tmp);
    const p = (tmp[0] - cb[0]) * e1[0] + (tmp[1] - cb[1]) * e1[1] + (tmp[2] - cb[2]) * e1[2];
    if (p < lo) lo = p; if (p > hi) hi = p;
  }
  const len = hi - lo;
  const tOf = c => {
    cellWorld(C, c, tmp);
    return (((tmp[0] - cb[0]) * e1[0] + (tmp[1] - cb[1]) * e1[1] + (tmp[2] - cb[2]) * e1[2]) - lo) / len;
  };
  const uOf = c => { cellWorld(C, c, tmp); return (tmp[0] - cb[0]) * e3[0] + (tmp[1] - cb[1]) * e3[1] + (tmp[2] - cb[2]) * e3[2]; };
  // cue 1: the upper stands tallest toward the heel
  let sw = 0, swt = 0;
  let soleTop = -Infinity;
  for (let i = 0; i < sole.length; i++) soleTop = Math.max(soleTop, uOf(sole[i]));
  for (let i = 0; i < shell.length; i++) {
    const wgt = Math.max(0, uOf(shell[i]) - soleTop + h);
    sw += wgt; swt += wgt * tOf(shell[i]);
  }
  const cue1 = sw > 0 ? Math.max(-1, Math.min(1, (0.5 - swt / sw) * 4)) : 0;
  // cue 2 and 3: sole depth and underside height at each end
  const endStat = (t0, t1) => {
    let mn = Infinity, mxv = -Infinity, m = 0;
    for (let i = 0; i < sole.length; i++) {
      const t = tOf(sole[i]);
      if (t < t0 || t > t1) continue;
      const u = uOf(sole[i]); if (u < mn) mn = u; if (u > mxv) mxv = u; m++;
    }
    return m ? { mn, mx: mxv } : null;
  };
  const e0 = endStat(0, 0.2), e1s = endStat(0.8, 1.01);
  let cue2 = 0, cue3 = 0;
  if (e0 && e1s) {
    const th0 = e0.mx - e0.mn + h, th1 = e1s.mx - e1s.mn + h;
    cue2 = Math.max(-1, Math.min(1, (th0 - th1) / (th0 + th1) * 3));
    cue3 = Math.max(-1, Math.min(1, (e1s.mn - e0.mn) / (an.ext[2] + h) * 2));
  }
  // each cue votes by its sign (a strong value in one cue does not outweigh two agreeing ones)
  const vote = c => (Math.abs(c) < 0.03 ? 0 : Math.sign(c));
  const total = (vote(cue1) + vote(cue2) + vote(cue3)) + 0.01 * (cue1 + cue2 + cue3);
  const heelAtLow = total >= 0;
  const tBall = heelAtLow ? 0.7 : 0.3;
  // cross-section centre at the ball line
  let mxp = 0, my = 0, mz = 0, m = 0;
  for (let i = 0; i < sole.length; i++) {
    if (Math.abs(tOf(sole[i]) - tBall) > 1.2 * h / len) continue;
    cellWorld(C, sole[i], tmp); mxp += tmp[0]; my += tmp[1]; mz += tmp[2]; m++;
  }
  let point;
  if (m) point = [mxp / m, my / m, mz / m];
  else point = [cb[0] + e1[0] * (lo + tBall * len), cb[1] + e1[1] * (lo + tBall * len), cb[2] + e1[2] * (lo + tBall * len)];
  const axis = unit(sub(e2, e1.map(x => x * dot(e2, e1))), e2);
  const normal = unit(cross(e1, axis));
  const nrm = dot(normal, e3) >= 0 ? normal : normal.map(x => -x);
  const conf = Math.abs(total) / 3;
  read.flexLines.push({
    id: read.flexLines.length, point, axis, normal: nrm, between: [b, s], guessed: true,
    note: `guessed: shoe ball line at 70% from the heel (heel at ${heelAtLow ? 'the low' : 'the high'} end of the long axis; upper height ${cue1.toFixed(2)}, heel depth ${cue2.toFixed(2)}, toe spring ${cue3.toFixed(2)}; heel confidence ${conf.toFixed(2)}), check`,
  });
}

// ---------------------------------------------------------------------------------------------------------------
// Symmetry
// ---------------------------------------------------------------------------------------------------------------
function findSymmetry(C, solidCells, S) {
  const { nx, ny, nz, nxy, h, origin } = C;
  const n = solidCells.length;
  let mx = 0, my = 0, mz = 0;
  for (const c of solidCells) { mx += c % nx; my += ((c / nx) | 0) % ny; mz += (c / nxy) | 0; }
  mx /= n; my /= n; mz /= n;
  let sxx = 0, sxy = 0, sxz = 0, syy = 0, syz = 0, szz = 0;
  for (const c of solidCells) {
    const x = (c % nx) - mx, y = (((c / nx) | 0) % ny) - my, z = ((c / nxy) | 0) - mz;
    sxx += x * x; sxy += x * y; sxz += x * z; syy += y * y; syz += y * z; szz += z * z;
  }
  const ev = eig3([sxx / n, sxy / n, sxz / n, syy / n, syz / n, szz / n]);
  let best = { score: -1, axis: 0 };
  for (let a = 0; a < 3; a++) {
    const e = ev.vecs[a];
    let hit = 0;
    for (const c of solidCells) {
      const x = (c % nx) - mx, y = (((c / nx) | 0) % ny) - my, z = ((c / nxy) | 0) - mz;
      const d = 2 * (x * e[0] + y * e[1] + z * e[2]);
      // nearest cell to the mirrored cell centre
      const xi = Math.round(mx + x - d * e[0]), yi = Math.round(my + y - d * e[1]), zi = Math.round(mz + z - d * e[2]);
      if (xi < 1 || yi < 1 || zi < 1 || xi >= nx - 1 || yi >= ny - 1 || zi >= nz - 1) continue;
      const i0 = xi + nx * (yi + ny * zi);
      if (S[i0] || S[i0 + 1] || S[i0 - 1] || S[i0 + nx] || S[i0 - nx] || S[i0 + nxy] || S[i0 - nxy]) hit++;
    }
    const score = hit / n;
    if (score > best.score + 0.01) best = { score, axis: a };
  }
  const e = ev.vecs[best.axis];
  const point = [origin[0] + (mx + 0.5) * h, origin[1] + (my + 0.5) * h, origin[2] + (mz + 0.5) * h];
  return { plane: best.score > 0.9 ? { point, normal: e.slice() } : null, score: best.score };
}

// ---------------------------------------------------------------------------------------------------------------
// A short narrow region between exactly two larger ones is a neck, not a part: split it down its middle between
// the two neighbours and mark the cut so a flex line is placed there.
// ---------------------------------------------------------------------------------------------------------------
function quickExt(C, cells) {
  const { nx, ny, nxy, h } = C;
  const n = cells.length;
  let mx = 0, my = 0, mz = 0;
  for (let i = 0; i < n; i++) { const c = cells[i]; mx += c % nx; my += ((c / nx) | 0) % ny; mz += (c / nxy) | 0; }
  mx /= n; my /= n; mz /= n;
  let sxx = 0, sxy = 0, sxz = 0, syy = 0, syz = 0, szz = 0;
  for (let i = 0; i < n; i++) {
    const c = cells[i];
    const x = (c % nx) - mx, y = (((c / nx) | 0) % ny) - my, z = ((c / nxy) | 0) - mz;
    sxx += x * x; sxy += x * y; sxz += x * z; syy += y * y; syz += y * z; szz += z * z;
  }
  const ev = eig3([sxx / n, sxy / n, sxz / n, syy / n, syz / n, szz / n]);
  const ext = [0, 0, 0];
  for (let a = 0; a < 3; a++) {
    const e = ev.vecs[a];
    let lo = Infinity, hi = -Infinity;
    for (let i = 0; i < n; i++) {
      const c = cells[i];
      const p = ((c % nx) - mx) * e[0] + ((((c / nx) | 0) % ny) - my) * e[1] + (((c / nxy) | 0) - mz) * e[2];
      if (p < lo) lo = p; if (p > hi) hi = p;
    }
    ext[a] = (hi - lo + 1) * h;
  }
  return { ext, c: [mx, my, mz], e: ev.vecs };
}

function dissolveConnectors(C, lab, solidCells, cutMark) {
  const { off, S } = C;
  for (let round = 0; round < 6; round++) {
    const groups = groupCells(lab, solidCells);
    const R = groups.length;
    if (R < 3) return lab;
    const nb = Array.from({ length: R }, () => new Map());
    for (const c of solidCells) {
      const a = lab[c]; if (a < 0) continue;
      let seen = null;
      for (let k = 0; k < 26; k++) {
        const n = c + off[k];
        if (!S[n]) continue;
        const b = lab[n];
        if (b < 0 || b === a) continue;
        if (!seen) seen = new Set();
        if (seen.has(b)) continue;
        seen.add(b);
        nb[a].set(b, (nb[a].get(b) || 0) + 1);
      }
    }
    const st = groups.map(g => (g.length >= 6 ? quickExt(C, g) : null));
    let done = false;
    for (let x = 0; x < R && !done; x++) {
      if (!st[x]) continue;
      const nbrs = [...nb[x].entries()].filter(([, m]) => m >= 3).map(([k]) => k);
      if (nbrs.length !== 2) continue;
      const [a, b] = nbrs;
      if (!st[a] || !st[b]) continue;
      if (groups[x].length > 0.35 * Math.min(groups[a].length, groups[b].length)) continue;
      if (st[x].ext[1] > 1.3 * Math.min(st[a].ext[1], st[b].ext[1])) continue;
      if (st[x].ext[0] >= 2.5 * st[x].ext[1]) continue; // a long narrow part is a part, not a joint
      const { nx, ny, nxy } = C;
      // cut marks inside the neighbours tell which side the existing cut is on: join the connector to the other
      let ma = 0, mb = 0;
      for (const c of groups[a]) if (cutMark[c]) ma++;
      for (const c of groups[b]) if (cutMark[c]) mb++;
      if (ma + mb > 0 && ma !== mb) {
        const into = ma > mb ? b : a;
        for (const c of groups[x]) lab[c] = into;
      } else {
        const ca = st[a].c, cb = st[b].c, cx = st[x].c;
        const d = unit([cb[0] - ca[0], cb[1] - ca[1], cb[2] - ca[2]]);
        for (const c of groups[x]) {
          const p = ((c % nx) - cx[0]) * d[0] + ((((c / nx) | 0) % ny) - cx[1]) * d[1] + (((c / nxy) | 0) - cx[2]) * d[2];
          lab[c] = p <= 0 ? a : b;
          if (Math.abs(p) <= 1.6) cutMark[c] = 1;
        }
      }
      done = true;
    }
    if (!done) return lab;
    lab = splitDisconnected(C, lab, solidCells);
  }
  return lab;
}

// Repeatedly cut regions at the sharpest valley of their width profile (not for shells).
function cutNecks(C, lab, solidCells, cutMark) {
  const { N, h } = C;
  const queue = groupCells(lab, solidCells).filter(g => g.length > 0).reverse();
  const final = [];
  let cuts = 0;
  while (queue.length) {
    const cells = queue.pop();
    if (cells.length < 40 || cuts >= 24) { final.push(cells); continue; }
    const an = analyze(C, cells);
    const neck = findNeck(an, h);
    if (neck && !['shell', 'tube'].includes(classify(an, h, 0).kind)) {
      // a long narrow stretch is a part of its own: cut at the ends where it widens abruptly;
      // a short one is a neck: cut through its middle
      const longRun = (neck.hi - neck.lo + 1) * 2 > 3 * neck.width + 3;
      const cutsG = [];
      if (longRun) {
        if (neck.abruptL) cutsG.push(neck.lo * 6);
        if (neck.abruptR) cutsG.push((neck.hi + 1) * 6);
      } else cutsG.push(neck.midG);
      const pieces = cutsG.map(() => []).concat([[]]);
      for (let i = 0; i < cells.length; i++) {
        const g = an.cellG[i];
        let k = 0;
        for (const c of cutsG) if (g >= c) k++;
        for (const c of cutsG) if (Math.abs(g - c) <= 6) cutMark[cells[i]] = 1;
        pieces[k].push(cells[i]);
      }
      if (pieces.every(p => p.length >= 8)) {
        cuts += pieces.length - 1;
        for (let k = pieces.length - 1; k >= 0; k--) queue.push(Int32Array.from(pieces[k]));
        continue;
      }
    }
    final.push(cells);
  }
  const out = new Int32Array(N).fill(-1);
  final.forEach((g, i) => { for (let k = 0; k < g.length; k++) out[g[k]] = i; });
  return out;
}

// A thin-walled region carrying a substantial thick part (a mug handle, a bead, a buckle) gives that part its own region.
function splitThickAttachments(C, lab, solidCells, minCells) {
  const { N, lt, off, S } = C;
  const groups = groupCells(lab, solidCells);
  let next = groups.length;
  const out = lab;
  const mark = new Uint8Array(N);
  const stack = new Int32Array(solidCells.length);
  for (const g of groups) {
    if (g.length < 60) continue;
    const v = new Float32Array(g.length);
    for (let i = 0; i < g.length; i++) v[i] = lt[g[i]];
    v.sort();
    const m = v[g.length >> 1];
    if (m > 4) continue;
    const thr = Math.max(1.6 * m, m + 1.5);
    let nThick = 0;
    for (let i = 0; i < g.length; i++) if (lt[g[i]] >= thr) { mark[g[i]] = 1; nThick++; }
    if (nThick >= Math.max(minCells, 0.05 * g.length)) {
      for (let i = 0; i < g.length; i++) {
        const s0 = g[i];
        if (mark[s0] !== 1) continue;
        let sp = 0, cnt = 0;
        stack[sp++] = s0; mark[s0] = 2;
        const members = [];
        while (sp > 0) {
          const c = stack[--sp]; members.push(c); cnt++;
          for (let k = 0; k < 26; k++) { const n = c + off[k]; if (S[n] && mark[n] === 1) { mark[n] = 2; stack[sp++] = n; } }
        }
        if (cnt >= Math.max(minCells, 0.05 * g.length)) { for (const c of members) out[c] = next; next++; }
      }
    }
    for (let i = 0; i < g.length; i++) mark[g[i]] = 0;
  }
  return out;
}

// A mesh node that forms a compact piece at one end of a longer region (a plug on a cord) is its own region.
function splitEndParts(C, lab, solidCells, part) {
  const { N, nx, ny, nxy, off, S } = C;
  const groups = groupCells(lab, solidCells);
  let next = groups.length;
  const tag = new Int32Array(N).fill(-1);
  for (const g of groups) {
    if (g.length < 20) continue;
    const hist = new Map();
    for (const c of g) if (S[c] === 1 && part[c] >= 0) hist.set(part[c], (hist.get(part[c]) || 0) + 1);
    const ids = [...hist.entries()].filter(([, m]) => m >= 3).map(([p]) => p).sort((a, b) => a - b);
    if (ids.length < 2 || ids.length > 6) continue;
    // every cell takes the node of the nearest labelled surface cell (breadth-first inside the region)
    const queue = [];
    for (const c of g) if (S[c] === 1 && part[c] >= 0 && hist.get(part[c]) >= 3) { tag[c] = part[c]; queue.push(c); }
    const inG = new Uint8Array(N);
    for (const c of g) inG[c] = 1;
    for (let qi = 0; qi < queue.length; qi++) {
      const c = queue[qi];
      for (let k = 0; k < 26; k++) { const q = c + off[k]; if (inG[q] && tag[q] < 0) { tag[q] = tag[c]; queue.push(q); } }
    }
    const ex = quickExt(C, g);
    const e = ex.e[0];
    const proj = c => ((c % nx) - ex.c[0]) * e[0] + ((((c / nx) | 0) % ny) - ex.c[1]) * e[1] + (((c / nxy) | 0) - ex.c[2]) * e[2];
    let lo = Infinity, hi = -Infinity;
    for (const c of g) { const p = proj(c); if (p < lo) lo = p; if (p > hi) hi = p; }
    const span = hi - lo + 1;
    for (const pid of ids) {
      const cells = g.filter(c => tag[c] === pid);
      if (cells.length < 3 || cells.length > 0.4 * g.length) continue;
      let a = Infinity, b = -Infinity;
      for (const c of cells) { const p = proj(c); if (p < a) a = p; if (p > b) b = p; }
      const atEnd = (a - lo) <= 0.15 * span || (hi - b) <= 0.15 * span;
      if (b - a + 1 <= 0.3 * span && atEnd) { for (const c of cells) lab[c] = next; next++; }
    }
    for (const c of g) tag[c] = -1;
  }
  return lab;
}

// Node index per cell by majority of the mesh vertices inside it (falls back to the node of the first
// triangle that touched the cell), so a cell on a node boundary follows the surface that sits in it.
function vertexParts(mesh, grid) {
  const [nx, ny, nz] = grid.dims, h = grid.h, o = grid.origin;
  const out = Int16Array.from(grid.part);
  const votes = new Map();
  const P = mesh.positions, po = mesh.partOf;
  for (let i = 0; i < P.length / 3; i++) {
    const x = Math.floor((P[3 * i] - o[0]) / h), y = Math.floor((P[3 * i + 1] - o[1]) / h), z = Math.floor((P[3 * i + 2] - o[2]) / h);
    if (x < 0 || y < 0 || z < 0 || x >= nx || y >= ny || z >= nz) continue;
    const c = x + nx * (y + ny * z);
    const key = c * 64 + (po[i] & 63);
    votes.set(key, (votes.get(key) || 0) + 1);
  }
  const best = new Map();
  for (const [key, v] of votes) {
    const c = Math.floor(key / 64), pid = key % 64;
    const b = best.get(c);
    if (!b || v > b[1] || (v === b[1] && pid < b[0])) best.set(c, [pid, v]);
  }
  for (const [c, [pid]] of best) out[c] = pid;
  return out;
}
