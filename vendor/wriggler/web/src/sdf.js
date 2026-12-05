// Signed distance field of a triangle mesh on a regular grid, with exact refinement near the surface.
//
// The grid stores a signed distance at its nodes: exact point-triangle distances inside a band around the
// surface, then a chamfer sweep carries distance and sign outward and inward (so a closed shell gets a deep
// negative inside and an open or broken one stays one-sided). Every grid cell also keeps the list of triangles
// that can be the nearest feature for a point inside it. A query inside the band measures the listed triangles
// exactly (distance, normal, sign from the nearest face), so the contact never depends on how coarse the grid is;
// a query farther away reads the trilinear grid value and its gradient. `segmentHit` finds the first triangle a
// moving point crosses, so a fast particle cannot pass through a plate thinner than one step.
// Point-triangle closest point: the region test of Ericson, "Real-Time Collision Detection" (2004), section 5.1.5.

const CAP_CELLS = 2000000;

/** Squared distance from p to triangle abc; the closest point is written to cp. */
export function closestOnTriangle(px, py, pz, ax, ay, az, bx, by, bz, cx, cy, cz, cp) {
  const abx = bx - ax, aby = by - ay, abz = bz - az, acx = cx - ax, acy = cy - ay, acz = cz - az;
  const apx = px - ax, apy = py - ay, apz = pz - az;
  const d1 = abx * apx + aby * apy + abz * apz, d2 = acx * apx + acy * apy + acz * apz;
  let qx, qy, qz;
  if (d1 <= 0 && d2 <= 0) { qx = ax; qy = ay; qz = az; }
  else {
    const bpx = px - bx, bpy = py - by, bpz = pz - bz;
    const d3 = abx * bpx + aby * bpy + abz * bpz, d4 = acx * bpx + acy * bpy + acz * bpz;
    if (d3 >= 0 && d4 <= d3) { qx = bx; qy = by; qz = bz; }
    else {
      const vc = d1 * d4 - d3 * d2;
      if (vc <= 0 && d1 >= 0 && d3 <= 0) {
        const v = d1 / (d1 - d3); qx = ax + v * abx; qy = ay + v * aby; qz = az + v * abz;
      } else {
        const cpx = px - cx, cpy = py - cy, cpz = pz - cz;
        const d5 = abx * cpx + aby * cpy + abz * cpz, d6 = acx * cpx + acy * cpy + acz * cpz;
        if (d6 >= 0 && d5 <= d6) { qx = cx; qy = cy; qz = cz; }
        else {
          const vb = d5 * d2 - d1 * d6;
          if (vb <= 0 && d2 >= 0 && d6 <= 0) {
            const w = d2 / (d2 - d6); qx = ax + w * acx; qy = ay + w * acy; qz = az + w * acz;
          } else {
            const va = d3 * d6 - d5 * d4;
            if (va <= 0 && d4 - d3 >= 0 && d5 - d6 >= 0) {
              const w = (d4 - d3) / ((d4 - d3) + (d5 - d6));
              qx = bx + w * (cx - bx); qy = by + w * (cy - by); qz = bz + w * (cz - bz);
            } else {
              const den = 1 / (va + vb + vc), v = vb * den, w = vc * den;
              qx = ax + abx * v + acx * w; qy = ay + aby * v + acy * w; qz = az + abz * v + acz * w;
            }
          }
        }
      }
    }
  }
  cp[0] = qx; cp[1] = qy; cp[2] = qz;
  const dx = px - qx, dy = py - qy, dz = pz - qz;
  return dx * dx + dy * dy + dz * dz;
}

/**
 * buildSDF(positions, indices, { h, band }) -> SDF.
 * `h` is the grid spacing (raised when the grid would pass 2M cells); `band` is the exact band in cells (default 4).
 */
export function buildSDF(positions, indices, opts = {}) {
  const T = (indices.length / 3) | 0;
  const mn = [Infinity, Infinity, Infinity], mx = [-Infinity, -Infinity, -Infinity];
  for (let i = 0; i < positions.length; i += 3) for (let a = 0; a < 3; a++) {
    const v = positions[i + a];
    if (v < mn[a]) mn[a] = v;
    if (v > mx[a]) mx[a] = v;
  }
  const size = [mx[0] - mn[0], mx[1] - mn[1], mx[2] - mn[2]];
  const L = Math.max(size[0], size[1], size[2], 1e-9);
  const band = opts.band ?? 4;
  let h = opts.h > 0 ? opts.h : L / 48;
  const cap = opts.maxCells ?? CAP_CELLS;
  let dims;
  for (let it = 0; it < 400; it++) {
    dims = size.map(s => Math.ceil(s / h) + 2 * (band + 1) + 1);
    if (dims[0] * dims[1] * dims[2] <= cap) break;
    h *= 1.03;
  }
  const [nx, ny, nz] = dims;
  const NN = nx * ny * nz;
  const origin = [mn[0] - (band + 1) * h, mn[1] - (band + 1) * h, mn[2] - (band + 1) * h];
  const P = Float32Array.from(positions), I = Uint32Array.from(indices);

  // face normals (unit), degenerate faces flagged
  const nrm = new Float32Array(3 * T), ok = new Uint8Array(T);
  for (let t = 0; t < T; t++) {
    const a = I[3 * t] * 3, b = I[3 * t + 1] * 3, c = I[3 * t + 2] * 3;
    const ux = P[b] - P[a], uy = P[b + 1] - P[a + 1], uz = P[b + 2] - P[a + 2];
    const vx = P[c] - P[a], vy = P[c + 1] - P[a + 1], vz = P[c + 2] - P[a + 2];
    let x = uy * vz - uz * vy, y = uz * vx - ux * vz, z = ux * vy - uy * vx;
    const l = Math.hypot(x, y, z);
    if (l > 1e-20) { nrm[3 * t] = x / l; nrm[3 * t + 1] = y / l; nrm[3 * t + 2] = z / l; ok[t] = 1; }
  }

  const BIG = Math.fround(1e30);
  const phi = new Float32Array(NN).fill(BIG);
  const nodeIdx = (i, j, k) => i + nx * (j + ny * k);
  const cp = [0, 0, 0];
  const bandD = band * h;

  // exact signed distance at nodes near each triangle
  for (let t = 0; t < T; t++) {
    if (!ok[t]) continue;
    const a = I[3 * t] * 3, b = I[3 * t + 1] * 3, c = I[3 * t + 2] * 3;
    const ax = P[a], ay = P[a + 1], az = P[a + 2], bx = P[b], by = P[b + 1], bz = P[b + 2], cx = P[c], cy = P[c + 1], cz = P[c + 2];
    const lo = [Math.min(ax, bx, cx), Math.min(ay, by, cy), Math.min(az, bz, cz)];
    const hi = [Math.max(ax, bx, cx), Math.max(ay, by, cy), Math.max(az, bz, cz)];
    const i0 = [0, 0, 0], i1 = [0, 0, 0];
    for (let q = 0; q < 3; q++) {
      i0[q] = Math.max(0, Math.floor((lo[q] - bandD - origin[q]) / h));
      i1[q] = Math.min(dims[q] - 1, Math.ceil((hi[q] + bandD - origin[q]) / h));
    }
    const nx_ = nrm[3 * t], ny_ = nrm[3 * t + 1], nz_ = nrm[3 * t + 2];
    const d0 = nx_ * ax + ny_ * ay + nz_ * az;
    for (let k = i0[2]; k <= i1[2]; k++) {
      const pz = origin[2] + k * h;
      for (let j = i0[1]; j <= i1[1]; j++) {
        const py = origin[1] + j * h;
        for (let i = i0[0]; i <= i1[0]; i++) {
          const px = origin[0] + i * h;
          const pd = nx_ * px + ny_ * py + nz_ * pz - d0;
          if (pd > bandD || pd < -bandD) continue;
          const d2 = closestOnTriangle(px, py, pz, ax, ay, az, bx, by, bz, cx, cy, cz, cp);
          const d = Math.sqrt(d2);
          const n = nodeIdx(i, j, k);
          if (d < Math.abs(phi[n])) {
            const s = (px - cp[0]) * nx_ + (py - cp[1]) * ny_ + (pz - cp[2]) * nz_;
            phi[n] = s < 0 ? -d : d;
          }
        }
      }
    }
  }
  // Beyond the exact band: the sign comes from connectivity (nodes the grid border can reach are outside, nodes
  // walled in by the surface are inside) and the magnitude from chamfer sweeps over the exact values.
  // a node whose nearest evaluated triangle is farther than the band may have missed the true nearest one: not exact
  for (let n = 0; n < NN; n++) if (Math.abs(phi[n]) > bandD) phi[n] = BIG;
  const exact = new Uint8Array(NN), mag = new Float32Array(NN);
  for (let n = 0; n < NN; n++) { if (phi[n] !== BIG) { exact[n] = 1; mag[n] = Math.abs(phi[n]); } else mag[n] = BIG; }
  const outside = new Uint8Array(NN), queue = new Int32Array(NN);
  let qh = 0, qt = 0;
  const seed = (n) => { if (!exact[n] && !outside[n]) { outside[n] = 1; queue[qt++] = n; } };
  for (let k = 0; k < nz; k++) for (let j = 0; j < ny; j++) for (let i = 0; i < nx; i++) if (i === 0 || j === 0 || k === 0 || i === nx - 1 || j === ny - 1 || k === nz - 1) seed(nodeIdx(i, j, k));
  while (qh < qt) {
    const n = queue[qh++], i = n % nx, j = Math.floor(n / nx) % ny, k = Math.floor(n / (nx * ny));
    if (i > 0) seed(n - 1); if (i < nx - 1) seed(n + 1);
    if (j > 0) seed(n - nx); if (j < ny - 1) seed(n + nx);
    if (k > 0) seed(n - nx * ny); if (k < nz - 1) seed(n + nx * ny);
  }
  const W1 = h, W2 = h * Math.SQRT2, W3 = h * Math.sqrt(3);
  const fwd = [], bwd = [];
  for (let dz = -1; dz <= 1; dz++) for (let dy = -1; dy <= 1; dy++) for (let dx = -1; dx <= 1; dx++) {
    if (!dx && !dy && !dz) continue;
    const k = Math.abs(dx) + Math.abs(dy) + Math.abs(dz);
    const e = { dx, dy, dz, w: k === 1 ? W1 : k === 2 ? W2 : W3 };
    const before = dz < 0 || (dz === 0 && (dy < 0 || (dy === 0 && dx < 0)));
    (before ? fwd : bwd).push(e);
  }
  const sweep = (list, reverse) => {
    for (let kk = 0; kk < nz; kk++) {
      const k = reverse ? nz - 1 - kk : kk;
      for (let jj = 0; jj < ny; jj++) {
        const j = reverse ? ny - 1 - jj : jj;
        for (let ii = 0; ii < nx; ii++) {
          const i = reverse ? nx - 1 - ii : ii;
          const n = nodeIdx(i, j, k);
          if (exact[n]) continue;
          let best = mag[n];
          for (const e of list) {
            const a = i + e.dx, b = j + e.dy, c = k + e.dz;
            if (a < 0 || b < 0 || c < 0 || a >= nx || b >= ny || c >= nz) continue;
            const m = mag[nodeIdx(a, b, c)] + e.w;
            if (m < best) best = m;
          }
          mag[n] = best;
        }
      }
    }
  };
  sweep(fwd, false);
  sweep(bwd, true);
  sweep(fwd, false);
  for (let n = 0; n < NN; n++) if (!exact[n]) phi[n] = (outside[n] ? 1 : -1) * mag[n];

  // per-cell triangle lists: triangles within reach of the cell's centre
  const cx_ = nx - 1, cy_ = ny - 1, cz_ = nz - 1, NC = cx_ * cy_ * cz_;
  const reach = h * (Math.sqrt(3) / 2 + 1.0);
  const cellIdx = (i, j, k) => i + cx_ * (j + cy_ * k);
  const visit = (fn) => {
    for (let t = 0; t < T; t++) {
      if (!ok[t]) continue;
      const a = I[3 * t] * 3, b = I[3 * t + 1] * 3, c = I[3 * t + 2] * 3;
      const ax = P[a], ay = P[a + 1], az = P[a + 2], bx = P[b], by = P[b + 1], bz = P[b + 2], cx = P[c], cy = P[c + 1], cz = P[c + 2];
      const lo = [Math.min(ax, bx, cx), Math.min(ay, by, cy), Math.min(az, bz, cz)];
      const hi = [Math.max(ax, bx, cx), Math.max(ay, by, cy), Math.max(az, bz, cz)];
      const i0 = [0, 0, 0], i1 = [0, 0, 0];
      const dims1 = [cx_, cy_, cz_];
      for (let q = 0; q < 3; q++) {
        i0[q] = Math.max(0, Math.floor((lo[q] - reach - origin[q]) / h));
        i1[q] = Math.min(dims1[q] - 1, Math.floor((hi[q] + reach - origin[q]) / h));
      }
      const nx_ = nrm[3 * t], ny_ = nrm[3 * t + 1], nz_ = nrm[3 * t + 2];
      const d0 = nx_ * ax + ny_ * ay + nz_ * az;
      const r2 = reach * reach;
      for (let k = i0[2]; k <= i1[2]; k++) {
        const pz = origin[2] + (k + 0.5) * h;
        for (let j = i0[1]; j <= i1[1]; j++) {
          const py = origin[1] + (j + 0.5) * h;
          for (let i = i0[0]; i <= i1[0]; i++) {
            const px = origin[0] + (i + 0.5) * h;
            const pd = nx_ * px + ny_ * py + nz_ * pz - d0;
            if (pd > reach || pd < -reach) continue;
            if (closestOnTriangle(px, py, pz, ax, ay, az, bx, by, bz, cx, cy, cz, cp) > r2) continue;
            fn(cellIdx(i, j, k), t);
          }
        }
      }
    }
  };
  const cellStart = new Uint32Array(NC + 1);
  visit((c) => { cellStart[c + 1]++; });
  for (let c = 0; c < NC; c++) cellStart[c + 1] += cellStart[c];
  const cellTris = new Uint32Array(cellStart[NC]);
  const fill = cellStart.slice(0, NC);
  visit((c, t) => { cellTris[fill[c]++] = t; });

  const sdf = {
    origin, dims, h, phi, P, I, nrm, cellStart, cellTris, cellDims: [cx_, cy_, cz_], band: bandD,
    bbox: { min: mn, max: mx },
    // box of the grid itself (queries outside it measure distance to this box)
    lo: origin.slice(), hi: [origin[0] + (nx - 1) * h, origin[1] + (ny - 1) * h, origin[2] + (nz - 1) * h],
  };
  return sdf;
}

const SC = [0, 0, 0];

/**
 * Signed distance and unit gradient at (x, y, z): out[0] = phi, out[1..3] = normal. Negative inside.
 * Exact inside the cell lists' reach (distance below one cell), trilinear beyond it.
 */
export function sdfQuery(s, x, y, z, out) {
  const h = s.h, o = s.origin, [nx, ny] = s.dims;
  const fx = (x - o[0]) / h, fy = (y - o[1]) / h, fz = (z - o[2]) / h;
  const [cxn, cyn, czn] = s.cellDims;
  if (fx < 0 || fy < 0 || fz < 0 || fx >= cxn || fy >= cyn || fz >= czn) {
    // outside the grid: distance to its box plus a floor value
    const ex = Math.max(s.lo[0] - x, 0, x - s.hi[0]), ey = Math.max(s.lo[1] - y, 0, y - s.hi[1]), ez = Math.max(s.lo[2] - z, 0, z - s.hi[2]);
    const e = Math.hypot(ex, ey, ez);
    out[0] = e + s.band;
    if (e > 0) {
      out[1] = (x < s.lo[0] ? -ex : x > s.hi[0] ? ex : 0) / e; out[2] = (y < s.lo[1] ? -ey : y > s.hi[1] ? ey : 0) / e; out[3] = (z < s.lo[2] ? -ez : z > s.hi[2] ? ez : 0) / e;
    } else { out[1] = 0; out[2] = 1; out[3] = 0; }
    return out;
  }
  const i = Math.floor(fx), j = Math.floor(fy), k = Math.floor(fz);
  // trilinear first: far from the surface it is the answer, near it the listed triangles refine it
  const u = fx - i, v = fy - j, w = fz - k;
  const n000 = i + nx * (j + ny * k), n100 = n000 + 1, n010 = n000 + nx, n110 = n010 + 1;
  const sl = nx * ny;
  const p = s.phi;
  const c000 = p[n000], c100 = p[n100], c010 = p[n010], c110 = p[n110], c001 = p[n000 + sl], c101 = p[n100 + sl], c011 = p[n010 + sl], c111 = p[n110 + sl];
  const c00 = c000 + (c100 - c000) * u, c10 = c010 + (c110 - c010) * u, c01 = c001 + (c101 - c001) * u, c11 = c011 + (c111 - c011) * u;
  const c0 = c00 + (c10 - c00) * v, c1 = c01 + (c11 - c01) * v;
  out[0] = c0 + (c1 - c0) * w;
  const gx = ((c100 - c000) * (1 - v) + (c110 - c010) * v) * (1 - w) + ((c101 - c001) * (1 - v) + (c111 - c011) * v) * w;
  const gy = (c10 - c00) * (1 - w) + (c11 - c01) * w;
  const gz = c1 - c0;
  const gl = Math.hypot(gx, gy, gz);
  if (gl > 1e-12) { out[1] = gx / gl; out[2] = gy / gl; out[3] = gz / gl; } else { out[1] = 0; out[2] = 1; out[3] = 0; }
  const c = i + cxn * (j + cyn * k);
  const a0 = s.cellStart[c], a1 = s.cellStart[c + 1];
  if (a1 > a0 && Math.abs(out[0]) < 1.25 * h) {
    let best = Infinity, bt = -1;
    const P = s.P, I = s.I;
    let bx = 0, by = 0, bz = 0;
    for (let q = a0; q < a1; q++) {
      const t = s.cellTris[q];
      const a = I[3 * t] * 3, b = I[3 * t + 1] * 3, cc = I[3 * t + 2] * 3;
      const d2 = closestOnTriangle(x, y, z, P[a], P[a + 1], P[a + 2], P[b], P[b + 1], P[b + 2], P[cc], P[cc + 1], P[cc + 2], SC);
      if (d2 < best) { best = d2; bt = t; bx = SC[0]; by = SC[1]; bz = SC[2]; }
    }
    const d = Math.sqrt(best);
    if (d < h) {
      const ntx = s.nrm[3 * bt], nty = s.nrm[3 * bt + 1], ntz = s.nrm[3 * bt + 2];
      const dx = x - bx, dy = y - by, dz = z - bz;
      const sd = dx * ntx + dy * nty + dz * ntz;
      const inside = sd < 0;
      out[0] = inside ? -d : d;
      if (d > 1e-7 * h) {
        // gradient of the signed distance: from the closest point toward p when outside, toward the surface when inside
        const sg = inside ? -1 / d : 1 / d;
        out[1] = dx * sg; out[2] = dy * sg; out[3] = dz * sg;
      } else { out[1] = ntx; out[2] = nty; out[3] = ntz; }
      return out;
    }
  }
  return out;
}

/**
 * First triangle crossed by the segment p0 -> p1 (cells along the segment are searched). Returns
 * { t, tri, nx, ny, nz, side } or null; `side` is +1 when p0 is on the face's normal side. The hit point is p0 + t (p1 - p0).
 */
export function segmentHit(s, x0, y0, z0, x1, y1, z1, out) {
  const dx = x1 - x0, dy = y1 - y0, dz = z1 - z0;
  const len = Math.hypot(dx, dy, dz);
  if (len < 1e-12) return null;
  const h = s.h, o = s.origin;
  const [cxn, cyn, czn] = s.cellDims;
  const steps = Math.max(1, Math.ceil(len / (0.5 * h)));
  let bestT = 2, bestTri = -1;
  let last = -1;
  const P = s.P, I = s.I;
  for (let st = 0; st <= steps; st++) {
    const f = st / steps;
    const i = Math.floor((x0 + dx * f - o[0]) / h), j = Math.floor((y0 + dy * f - o[1]) / h), k = Math.floor((z0 + dz * f - o[2]) / h);
    if (i < 0 || j < 0 || k < 0 || i >= cxn || j >= cyn || k >= czn) continue;
    const c = i + cxn * (j + cyn * k);
    if (c === last) continue;
    last = c;
    for (let q = s.cellStart[c]; q < s.cellStart[c + 1]; q++) {
      const t = s.cellTris[q];
      const a = I[3 * t] * 3, b = I[3 * t + 1] * 3, cc = I[3 * t + 2] * 3;
      // Moller-Trumbore, segment form
      const e1x = P[b] - P[a], e1y = P[b + 1] - P[a + 1], e1z = P[b + 2] - P[a + 2];
      const e2x = P[cc] - P[a], e2y = P[cc + 1] - P[a + 1], e2z = P[cc + 2] - P[a + 2];
      const px = dy * e2z - dz * e2y, py = dz * e2x - dx * e2z, pz = dx * e2y - dy * e2x;
      const det = e1x * px + e1y * py + e1z * pz;
      if (Math.abs(det) < 1e-18) continue;
      const id = 1 / det;
      const tx = x0 - P[a], ty = y0 - P[a + 1], tz = z0 - P[a + 2];
      const u = (tx * px + ty * py + tz * pz) * id;
      if (u < -1e-6 || u > 1 + 1e-6) continue;
      const qx = ty * e1z - tz * e1y, qy = tz * e1x - tx * e1z, qz = tx * e1y - ty * e1x;
      const v = (dx * qx + dy * qy + dz * qz) * id;
      if (v < -1e-6 || u + v > 1 + 1e-6) continue;
      const tt = (e2x * qx + e2y * qy + e2z * qz) * id;
      if (tt < 0 || tt > 1 || tt >= bestT) continue;
      bestT = tt; bestTri = t;
    }
  }
  if (bestTri < 0) return null;
  const nx = s.nrm[3 * bestTri], ny = s.nrm[3 * bestTri + 1], nz = s.nrm[3 * bestTri + 2];
  const res = out || {};
  res.t = bestT; res.tri = bestTri; res.nx = nx; res.ny = ny; res.nz = nz;
  res.side = (dx * nx + dy * ny + dz * nz) < 0 ? 1 : -1;
  return res;
}

/** Depth of the deepest interior node, in length units (0 for a shell with no interior). */
export function maxInteriorDepth(s) {
  let m = 0;
  const p = s.phi;
  for (let n = 0; n < p.length; n++) if (p[n] < m) m = p[n];
  return -m;
}
