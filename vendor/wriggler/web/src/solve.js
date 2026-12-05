// NOTICE: written from the published methods.
//  - Muller, Heidelberger, Hennix, Ratcliff 2007, "Position Based Dynamics": predict, project, update velocity.
//  - Macklin, Muller, Chentanez 2016, "XPBD": compliant constraints, lambda-based correction with alpha/dt^2;
//    Macklin et al. 2019 "Small Steps in Physics Simulation": one iteration per substep.
//  - Muller, Heidelberger, Teschner, Gross 2005, "Meshless Deformations Based on Shape Matching": per-region
//    goal positions from the best-fit rotation (rotation extracted with Muller et al. 2016, "A Robust Method
//    to Extract the Rotational Part of Deformations").
//  - Velocity damping relative to the region's rigid motion: Muller et al. 2007, PBD section 3.5.
import { defaultFeel, resolveFeel, GRAVITY, stretchFactor } from './feel.js';

const PI2 = Math.PI * Math.PI;

export function createSim(proxy, opts = {}) {
  const substeps = opts.substeps ?? 8;
  const dt = opts.dt ?? 1 / 60;
  const N = proxy.nodes.length / 3;
  const tets = proxy.tets, M = tets.length / 4;
  const edges = proxy.edges, E = edges.length / 2;
  const bendT = proxy.bend || new Uint32Array(0), B = bendT.length / 3;
  const rest = proxy.nodes;
  const size = proxy.size || 1;
  const floorY = { value: opts.floorY ?? proxy.floorY ?? 0 };
  const nodeFloor = proxy.nodeFloor || new Float32Array(N).fill(floorY.value);
  const nodeDrop = new Float32Array(N);
  for (let i = 0; i < N; i++) nodeDrop[i] = floorY.value - nodeFloor[i];
  const k0 = (opts.alphaGain ?? 0.25) * PI2 / (size * GRAVITY);

  // feels per region id; a region without a feel takes the last one given
  const feelList = (opts.feels && opts.feels.length ? opts.feels : [defaultFeel('blob')]).map(resolveFeel);
  const feelOfRegion = (r) => feelList[Math.min(Math.max(r, 0), feelList.length - 1)];
  const nodeFeel = new Array(N);
  for (let i = 0; i < N; i++) nodeFeel[i] = feelOfRegion(proxy.regionOfNode[i]);

  // tet rest volumes and node masses (total mass 1, weighted by density)
  const V0r = new Float32Array(M);
  const x = new Float32Array(rest), v = new Float32Array(3 * N), prev = new Float32Array(3 * N);
  const tetVolume = (t, p) => {
    const a = 3 * tets[4 * t], b = 3 * tets[4 * t + 1], c = 3 * tets[4 * t + 2], d = 3 * tets[4 * t + 3];
    const ux = p[b] - p[a], uy = p[b + 1] - p[a + 1], uz = p[b + 2] - p[a + 2];
    const vx = p[c] - p[a], vy = p[c + 1] - p[a + 1], vz = p[c + 2] - p[a + 2];
    const wx = p[d] - p[a], wy = p[d + 1] - p[a + 1], wz = p[d + 2] - p[a + 2];
    return (ux * (vy * wz - vz * wy) - uy * (vx * wz - vz * wx) + uz * (vx * wy - vy * wx)) / 6;
  };
  const nodeVol = new Float64Array(N);
  for (let t = 0; t < M; t++) {
    V0r[t] = tetVolume(t, rest);
    for (let q = 0; q < 4; q++) nodeVol[tets[4 * t + q]] += Math.abs(V0r[t]) / 4;
  }
  const mass = new Float32Array(N);
  let tot = 0;
  for (let i = 0; i < N; i++) { mass[i] = nodeVol[i] * nodeFeel[i].density; tot += mass[i]; }
  for (let i = 0; i < N; i++) mass[i] = Math.max(mass[i] / tot, 1e-9);
  // compliance uses a regional reference mass (not the local lump) so stiffness does not depend on how
  // much volume a node happens to own
  let rhoBar = 0;
  for (let i = 0; i < N; i++) rhoBar += nodeFeel[i].density / N;
  const mRef = (i) => nodeFeel[i].density / rhoBar / N;
  const w0 = new Float32Array(N), w = new Float32Array(N), wy = new Float32Array(N);
  const contact = new Uint8Array(N);
  for (let i = 0; i < N; i++) w0[i] = w[i] = 1 / mass[i];

  // distance constraints: edges, then bending (two collinear edges)
  const C = E + B;
  const ca = new Uint32Array(C), cb = new Uint32Array(C);
  const cRest0 = new Float32Array(C), cRest = new Float32Array(C), cAlpha = new Float32Array(C);
  const cMem = new Float32Array(C), cYield = new Float32Array(C);
  const dist = (i, j) => Math.hypot(rest[3 * i] - rest[3 * j], rest[3 * i + 1] - rest[3 * j + 1], rest[3 * i + 2] - rest[3 * j + 2]);
  for (let e = 0; e < E; e++) {
    const i = edges[2 * e], j = edges[2 * e + 1];
    ca[e] = i; cb[e] = j;
    const a = dist(i, j);
    cRest0[e] = cRest[e] = a;
    const fi = nodeFeel[i], fj = nodeFeel[j];
    const m = 0.5 * (mRef(i) + mRef(j));
    cAlpha[e] = k0 * a * a * 0.5 * (fi.compliance * stretchFactor(fi) + fj.compliance * stretchFactor(fj)) / m;
    cMem[e] = 0.5 * (fi.memory + fj.memory); cYield[e] = 0.5 * (fi.yieldStrain + fj.yieldStrain);
  }
  let nb = 0;
  for (let b = 0; b < B; b++) {
    const i = bendT[3 * b], mid = bendT[3 * b + 1], j = bendT[3 * b + 2];
    const fm = nodeFeel[mid];
    if (fm.bend < 0.12) continue;
    const c = E + nb++;
    ca[c] = i; cb[c] = j;
    const a = dist(i, j);
    cRest0[c] = cRest[c] = a;
    const m = 0.5 * (mRef(i) + mRef(j));
    cAlpha[c] = k0 * a * a * fm.compliance / m * (0.05 + 4 * (1 - fm.bend) * (1 - fm.bend));
    cMem[c] = fm.memory; cYield[c] = fm.yieldStrain;
  }
  const nC = E + nb;
  const ca3 = new Int32Array(nC), cb3 = new Int32Array(nC), cAT = new Float32Array(nC);
  for (let c = 0; c < nC; c++) { ca3[c] = 3 * ca[c]; cb3[c] = 3 * cb[c]; }
  const plasticC = [];
  for (let c = 0; c < nC; c++) if (cMem[c] > 0) plasticC.push(c);

  // volume constraints C = V/V0 - 1
  const volList = [];
  const tAlpha = new Float32Array(M), tMem = new Float32Array(M), tYield = new Float32Array(M);
  const V0 = new Float32Array(V0r);
  for (let t = 0; t < M; t++) {
    let m = 0, eps = 0, vol = 0, mem = 0, yl = 0;
    for (let q = 0; q < 4; q++) {
      const n = tets[4 * t + q];
      m += mRef(n) / 4; eps += nodeFeel[n].compliance / 4; vol += nodeFeel[n].volume / 4;
      mem += nodeFeel[n].memory / 4; yl += nodeFeel[n].yieldStrain / 4;
    }
    if (vol < 0.05 || Math.abs(V0r[t]) < 1e-30) continue;
    const kappa = 0.004 + 10 * (1 - vol) * (1 - vol);
    tAlpha[t] = kappa * k0 * eps / m;
    tMem[t] = mem; tYield[t] = yl;
    volList.push(t);
  }
  const volT = Uint32Array.from(volList);
  const tAT = new Float32Array(M);
  let lastH = -1, sigmaS = substeps;

  // regions: shape matching and relative damping
  const groups = new Map();
  for (let i = 0; i < N; i++) {
    const r = Math.max(0, proxy.regionOfNode[i]);
    if (!groups.has(r)) groups.set(r, []);
    groups.get(r).push(i);
  }
  const regs = [];
  for (const [id, list] of [...groups.entries()].sort((a, b) => a[0] - b[0])) {
    const nodes = Uint32Array.from(list);
    const f = feelOfRegion(id);
    let M0 = 0, cx = 0, cy = 0, cz = 0;
    for (const i of nodes) { M0 += mass[i]; cx += mass[i] * rest[3 * i]; cy += mass[i] * rest[3 * i + 1]; cz += mass[i] * rest[3 * i + 2]; }
    cx /= M0; cy /= M0; cz /= M0;
    const q = new Float32Array(3 * nodes.length);
    nodes.forEach((i, k) => { q[3 * k] = rest[3 * i] - cx; q[3 * k + 1] = rest[3 * i + 1] - cy; q[3 * k + 2] = rest[3 * i + 2] - cz; });
    const sigma = nodes.length >= 4 ? f.shape * (1 - f.memory) : 0;
    regs.push({ id, nodes, q, M: M0, sigmaTot: sigma, sigma: 1 - Math.pow(1 - sigma, 1 / substeps), damping: Math.max(f.damping, opts.dampingFloor || 0), quat: [0, 0, 0, 1] });
  }

  // kinematic nodes (pins and driven)
  const pinFlag = new Uint8Array(N), drvFlag = new Uint8Array(N);
  const pinTgt = new Float32Array(rest), drvTgt = new Float32Array(rest);
  let kin = new Uint32Array(0);
  const from = new Float32Array(3 * N);
  const rebuildKin = () => {
    const list = [];
    for (let i = 0; i < N; i++) {
      const k = pinFlag[i] | drvFlag[i];
      w[i] = k ? 0 : w0[i];
      if (k) list.push(i);
    }
    kin = Uint32Array.from(list);
  };

  const sim = {
    x, v, prev, w, nodeCount: N, size, mass, dt, substeps, feels: feelList, nodeFeel, proxy,
    // small forms fall in proportion: g * size/0.25 m (capped at g), so settling is the same fraction of the form at any scale
    gravity: opts.gravity ? [...opts.gravity] : [0, -GRAVITY * Math.min(1, size / 0.25), 0],
    gravityScale: 1,
    homing: 0,
    supportRadius: size * 0.04, // distance from rest over which a node is still held up
    plastic: true, // plastic memory acts while true (verbs switch it off while settling)
    drag: 0.6, // 1/s, air-like loss on all motion
    floorY: floorY.value,
    noFloor: !!opts.noFloor, // contact belongs to the caller (a stage world)
    friction: 0.6,
    time: 0,
    setPins(nodeIdx, targets) {
      pinFlag.fill(0);
      if (nodeIdx) for (let k = 0; k < nodeIdx.length; k++) {
        const i = nodeIdx[k];
        pinFlag[i] = 1;
        for (let a = 0; a < 3; a++) pinTgt[3 * i + a] = targets ? targets[3 * k + a] : rest[3 * i + a];
      }
      rebuildKin();
    },
    setDriven(nodeIdx, targets) {
      drvFlag.fill(0);
      if (nodeIdx) for (let k = 0; k < nodeIdx.length; k++) {
        const i = nodeIdx[k];
        drvFlag[i] = 1;
        for (let a = 0; a < 3; a++) drvTgt[3 * i + a] = targets[3 * k + a];
        // a driven node cannot be pushed through the floor
        const fy = sim.floorY - nodeDrop[i];
        if (drvTgt[3 * i + 1] < fy) drvTgt[3 * i + 1] = fy;
      }
      rebuildKin();
    },
    applyImpulse(nodeIdx, dv) {
      for (let k = 0; k < nodeIdx.length; k++) { const i = nodeIdx[k]; v[3 * i] += dv[0]; v[3 * i + 1] += dv[1]; v[3 * i + 2] += dv[2]; }
    },
    reset() {
      x.set(rest); v.fill(0); prev.set(rest);
      cRest.set(cRest0); V0.set(V0r);
      pinFlag.fill(0); drvFlag.fill(0); rebuildKin();
      sim.gravityScale = 1; sim.homing = 0; sim.time = 0; sim.drag = 0.6; sim.plastic = true;
      for (const r of regs) r.quat = [0, 0, 0, 1];
    },
    volume(regionId) {
      let s = 0;
      for (let t = 0; t < M; t++) {
        if (regionId !== undefined && regionId !== null && proxy.regionOfTet[t] !== regionId) continue;
        s += Math.abs(tetVolume(t, x));
      }
      return s;
    },
    restVolume(regionId) {
      let s = 0;
      for (let t = 0; t < M; t++) {
        if (regionId !== undefined && regionId !== null && proxy.regionOfTet[t] !== regionId) continue;
        s += Math.abs(V0r[t]);
      }
      return s;
    },
    kinetic() {
      let s = 0;
      for (let i = 0; i < N; i++) s += 0.5 * mass[i] * (v[3 * i] * v[3 * i] + v[3 * i + 1] * v[3 * i + 1] + v[3 * i + 2] * v[3 * i + 2]);
      return s;
    },
    step(stepDt) {
      const dtt = stepDt || sim.dt;
      const S = sim.substeps;
      sim.beginFrame(dtt, S);
      for (let s = 0; s < S; s++) { sim.subPredict(s); sim.subSolve(); sim.subFinish(); }
      sim.endFrame(dtt);
    },
    // The same step in pieces, so a world can run contact between bodies inside each substep: beginFrame, then for
    // every substep subPredict, subSolve, (contacts), subFinish; endFrame once.
    beginFrame(dtt, S) {
      sim.curS = S; sim.curH = dtt / S;
      const h = sim.curH;
      if (h !== lastH) { lastH = h; for (let c = 0; c < nC; c++) cAT[c] = cAlpha[c] * (1 / (h * h)); for (let t = 0; t < M; t++) tAT[t] = tAlpha[t] * (1 / (h * h)); }
      if (S !== sigmaS) { sigmaS = S; for (const r of regs) r.sigma = 1 - Math.pow(1 - r.sigmaTot, 1 / S); }
      for (let q = 0; q < kin.length; q++) {
        const i = kin[q];
        for (let a = 0; a < 3; a++) from[3 * i + a] = x[3 * i + a];
      }
    },
    subPredict(s) {
      const S = sim.curS, h = sim.curH;
      const gx = sim.gravity[0] * sim.gravityScale, gy = sim.gravity[1] * sim.gravityScale, gz = sim.gravity[2] * sim.gravityScale;
      const invR2 = sim.supportRadius > 0 ? 1 / (sim.supportRadius * sim.supportRadius) : 0;
      const gbx = sim.gravity[0], gby = sim.gravity[1], gbz = sim.gravity[2];
      const dragK = Math.exp(-sim.drag * h);
      const frac = (s + 1) / S;
      for (let i = 0; i < N; i++) {
        const i3 = 3 * i;
        prev[i3] = x[i3]; prev[i3 + 1] = x[i3 + 1]; prev[i3 + 2] = x[i3 + 2];
        if (w[i] === 0) continue;
        // the scanned pose is a resting pose: a node near its rest position is held up by whatever held the
        // form there, so gravity only acts on a node that has moved away from it
        let sw = 0;
        if (invR2 > 0) {
          const ex = x[i3] - rest[i3], ey = x[i3 + 1] - rest[i3 + 1], ez = x[i3 + 2] - rest[i3 + 2];
          sw = 1 - (ex * ex + ey * ey + ez * ez) * invR2;
          sw = sw > 0 ? sw * sw : 0;
        }
        const bx = gbx * sw, by = gby * sw, bz = gbz * sw;
        v[i3] = (v[i3] + (gx - bx) * h) * dragK; v[i3 + 1] = (v[i3 + 1] + (gy - by) * h) * dragK; v[i3 + 2] = (v[i3 + 2] + (gz - bz) * h) * dragK;
        x[i3] += v[i3] * h; x[i3 + 1] += v[i3 + 1] * h; x[i3 + 2] += v[i3 + 2] * h;
      }
      for (let q = 0; q < kin.length; q++) {
        const i3 = 3 * kin[q];
        const tg = drvFlag[kin[q]] ? drvTgt : pinTgt;
        x[i3] = from[i3] + (tg[i3] - from[i3]) * frac;
        x[i3 + 1] = from[i3 + 1] + (tg[i3 + 1] - from[i3 + 1]) * frac;
        x[i3 + 2] = from[i3 + 2] + (tg[i3 + 2] - from[i3 + 2]) * frac;
      }
    },
    subSolve() {
      const h = sim.curH;
      const fl = sim.floorY, mu = sim.friction;
      const homeK = sim.homing > 0 ? 1 - Math.exp(-sim.homing * h) : 0;
      // floor contact acts first: a node on the floor cannot move down during the solve
      let nContact = 0;
      if (sim.noFloor) { for (let i = 0; i < N; i++) { wy[i] = w[i]; contact[i] = 0; } }
      else for (let i = 0; i < N; i++) {
        const f = fl - nodeDrop[i];
        if (w[i] !== 0 && x[3 * i + 1] <= f) { x[3 * i + 1] = f; wy[i] = 0; contact[i] = 1; nContact++; } else { wy[i] = w[i]; contact[i] = 0; }
      }
      // distance constraints (lambda starts at 0 each substep)
      for (let c = 0; c < nC; c++) {
        const a3 = ca3[c], b3 = cb3[c];
        const a = a3 / 3, b = b3 / 3;
        const wa = w[a], wb = w[b];
        if (wa + wb === 0) continue;
        const dx = x[a3] - x[b3], dy = x[a3 + 1] - x[b3 + 1], dz = x[a3 + 2] - x[b3 + 2];
        const d2 = dx * dx + dy * dy + dz * dz;
        if (d2 < 1e-24) continue;
        const d = Math.sqrt(d2);
        const way = wy[a], wby = wy[b];
        let ws = wa + wb;
        // generalized inverse mass along the constraint direction (y of a contact node is fixed)
        if (way !== wa || wby !== wb) ws = ((wa + wb) * (dx * dx + dz * dz) + (way + wby) * dy * dy) / d2;
        const k = -(d - cRest[c]) / ((ws + cAT[c]) * d);
        x[a3] += wa * k * dx; x[a3 + 1] += way * k * dy; x[a3 + 2] += wa * k * dz;
        x[b3] -= wb * k * dx; x[b3 + 1] -= wby * k * dy; x[b3 + 2] -= wb * k * dz;
      }
      // tet volume constraints
      for (let q = 0; q < volT.length; q++) {
        const t = volT[q];
        const t4 = 4 * t;
        const ia = 3 * tets[t4], ib = 3 * tets[t4 + 1], ic = 3 * tets[t4 + 2], id = 3 * tets[t4 + 3];
        const ux = x[ib] - x[ia], uy = x[ib + 1] - x[ia + 1], uz = x[ib + 2] - x[ia + 2];
        const vx = x[ic] - x[ia], vy = x[ic + 1] - x[ia + 1], vz = x[ic + 2] - x[ia + 2];
        const wx = x[id] - x[ia], wy = x[id + 1] - x[ia + 1], wz = x[id + 2] - x[ia + 2];
        // gradients of V wrt b, c, d
        const g1x = (vy * wz - vz * wy) / 6, g1y = (vz * wx - vx * wz) / 6, g1z = (vx * wy - vy * wx) / 6;
        const g2x = (wy * uz - wz * uy) / 6, g2y = (wz * ux - wx * uz) / 6, g2z = (wx * uy - wy * ux) / 6;
        const g3x = (uy * vz - uz * vy) / 6, g3y = (uz * vx - ux * vz) / 6, g3z = (ux * vy - uy * vx) / 6;
        const g0x = -(g1x + g2x + g3x), g0y = -(g1y + g2y + g3y), g0z = -(g1z + g2z + g3z);
        const vol = ux * g1x + uy * g1y + uz * g1z + vx * g2x + vy * g2y + vz * g2z + wx * g3x + wy * g3y + wz * g3z;
        // vol above equals 3V (Euler); use the determinant form
        const Vc = vol / 3;
        const inv = 1 / V0[t];
        const w0_ = w[tets[t4]], w1_ = w[tets[t4 + 1]], w2_ = w[tets[t4 + 2]], w3_ = w[tets[t4 + 3]];
        const W = (w0_ * (g0x * g0x + g0y * g0y + g0z * g0z) + w1_ * (g1x * g1x + g1y * g1y + g1z * g1z) +
          w2_ * (g2x * g2x + g2y * g2y + g2z * g2z) + w3_ * (g3x * g3x + g3y * g3y + g3z * g3z)) * inv * inv;
        if (W === 0) continue;
        const Cv = Vc * inv - 1;
        const lam = -Cv / (W + tAT[t]) * inv;
        x[ia] += w0_ * lam * g0x; x[ia + 1] += w0_ * lam * g0y; x[ia + 2] += w0_ * lam * g0z;
        x[ib] += w1_ * lam * g1x; x[ib + 1] += w1_ * lam * g1y; x[ib + 2] += w1_ * lam * g1z;
        x[ic] += w2_ * lam * g2x; x[ic + 1] += w2_ * lam * g2y; x[ic + 2] += w2_ * lam * g2z;
        x[id] += w3_ * lam * g3x; x[id + 1] += w3_ * lam * g3y; x[id + 2] += w3_ * lam * g3z;
      }
      // shape matching
      for (const r of regs) if (r.sigma > 0) shapeMatch(r);
      // floor: clamp, then Coulomb friction. The weight of the whole form is shared by the contact nodes,
      // so a contact node holds a tangential displacement up to mu * g * h^2 * W / (nContact * m).
      if (!sim.noFloor) {
        const gy = sim.gravity[1];
        const fricK = nContact ? mu * Math.abs(gy) * h * h / nContact : 0;
        for (let i = 0; i < N; i++) {
          if (w[i] === 0) continue;
          const i3 = 3 * i, f = fl - nodeDrop[i];
          if (x[i3 + 1] < f) x[i3 + 1] = f;
          if (contact[i] && fricK > 0) {
            const dx = x[i3] - prev[i3], dz = x[i3 + 2] - prev[i3 + 2];
            const len = Math.sqrt(dx * dx + dz * dz);
            if (len > 0) {
              const budget = fricK / mass[i];
              const k = len <= budget ? 1 : budget / len;
              x[i3] -= dx * k; x[i3 + 2] -= dz * k;
            }
          }
        }
      }
      if (homeK > 0) {
        // a light tether to the rest pose (rate in 1/s), applied after contact so friction cannot hold a node away
        for (let i = 0; i < N; i++) {
          if (w[i] === 0) continue;
          const i3 = 3 * i;
          x[i3] += homeK * (rest[i3] - x[i3]); x[i3 + 1] += homeK * (rest[i3 + 1] - x[i3 + 1]); x[i3 + 2] += homeK * (rest[i3 + 2] - x[i3 + 2]);
        }
      }
    },
    subFinish() {
      const h = sim.curH, ih = 1 / h;
      for (let i = 0; i < 3 * N; i++) v[i] = (x[i] - prev[i]) * ih;
      for (const r of regs) dampRegion(r, h);
    },
    endFrame(dtt) {
      if (plasticC.length && sim.plastic) creep(dtt);
      sim.time += dtt;
    },
  };

  // Rotation extraction (Muller et al. 2016): iterate the quaternion toward the rotation of A.
  function extractRotation(A, qt) {
    let [qx, qy, qz, qw] = qt;
    const R = new Float64Array(9);
    for (let it = 0; it < 6; it++) {
      const xx = qx * qx, yy = qy * qy, zz = qz * qz;
      R[0] = 1 - 2 * (yy + zz); R[1] = 2 * (qx * qy - qz * qw); R[2] = 2 * (qx * qz + qy * qw);
      R[3] = 2 * (qx * qy + qz * qw); R[4] = 1 - 2 * (xx + zz); R[5] = 2 * (qy * qz - qx * qw);
      R[6] = 2 * (qx * qz - qy * qw); R[7] = 2 * (qy * qz + qx * qw); R[8] = 1 - 2 * (xx + yy);
      let ox = 0, oy = 0, oz = 0, den = 0;
      for (let c = 0; c < 3; c++) {
        const rx = R[c], ry = R[3 + c], rz = R[6 + c], ax = A[c], ay = A[3 + c], az = A[6 + c];
        ox += ry * az - rz * ay; oy += rz * ax - rx * az; oz += rx * ay - ry * ax;
        den += rx * ax + ry * ay + rz * az;
      }
      den = 1 / (Math.abs(den) + 1e-9);
      ox *= den; oy *= den; oz *= den;
      const wl = Math.sqrt(ox * ox + oy * oy + oz * oz);
      if (wl < 1e-9) break;
      const sn = Math.sin(wl / 2) / wl, cs = Math.cos(wl / 2);
      const dx = ox * sn, dy = oy * sn, dz = oz * sn;
      // q' = dq * q, dq = (d, cs)
      const nxx = cs * qx + qw * dx + (dy * qz - dz * qy);
      const nyy = cs * qy + qw * dy + (dz * qx - dx * qz);
      const nzz = cs * qz + qw * dz + (dx * qy - dy * qx);
      const nw = cs * qw - dx * qx - dy * qy - dz * qz;
      const nl = 1 / Math.sqrt(nxx * nxx + nyy * nyy + nzz * nzz + nw * nw);
      qx = nxx * nl; qy = nyy * nl; qz = nzz * nl; qw = nw * nl;
    }
    qt[0] = qx; qt[1] = qy; qt[2] = qz; qt[3] = qw;
    const xx = qx * qx, yy = qy * qy, zz = qz * qz;
    R[0] = 1 - 2 * (yy + zz); R[1] = 2 * (qx * qy - qz * qw); R[2] = 2 * (qx * qz + qy * qw);
    R[3] = 2 * (qx * qy + qz * qw); R[4] = 1 - 2 * (xx + zz); R[5] = 2 * (qy * qz - qx * qw);
    R[6] = 2 * (qx * qz - qy * qw); R[7] = 2 * (qy * qz + qx * qw); R[8] = 1 - 2 * (xx + yy);
    return R;
  }

  const A9 = new Float64Array(9);
  function shapeMatch(r) {
    const nd = r.nodes, q = r.q;
    let cx = 0, cy = 0, cz = 0;
    for (let k = 0; k < nd.length; k++) { const i = nd[k], m = mass[i]; cx += m * x[3 * i]; cy += m * x[3 * i + 1]; cz += m * x[3 * i + 2]; }
    cx /= r.M; cy /= r.M; cz /= r.M;
    A9.fill(0);
    for (let k = 0; k < nd.length; k++) {
      const i = nd[k], m = mass[i];
      const px = x[3 * i] - cx, py = x[3 * i + 1] - cy, pz = x[3 * i + 2] - cz;
      const qx = q[3 * k], qy = q[3 * k + 1], qz = q[3 * k + 2];
      A9[0] += m * px * qx; A9[1] += m * px * qy; A9[2] += m * px * qz;
      A9[3] += m * py * qx; A9[4] += m * py * qy; A9[5] += m * py * qz;
      A9[6] += m * pz * qx; A9[7] += m * pz * qy; A9[8] += m * pz * qz;
    }
    const R = extractRotation(A9, r.quat);
    const sg = r.sigma;
    for (let k = 0; k < nd.length; k++) {
      const i = nd[k];
      if (w[i] === 0) continue;
      const qx = q[3 * k], qy = q[3 * k + 1], qz = q[3 * k + 2];
      x[3 * i] += sg * (R[0] * qx + R[1] * qy + R[2] * qz + cx - x[3 * i]);
      x[3 * i + 1] += sg * (R[3] * qx + R[4] * qy + R[5] * qz + cy - x[3 * i + 1]);
      x[3 * i + 2] += sg * (R[6] * qx + R[7] * qy + R[8] * qz + cz - x[3 * i + 2]);
    }
  }

  // Remove the part of the velocity that is not the region's rigid motion, at rate `damping`.
  function dampRegion(r, h) {
    const nd = r.nodes;
    const k = Math.min(1, r.damping * h);
    if (k <= 0 || nd.length < 2) return;
    let cx = 0, cy = 0, cz = 0, vx = 0, vy = 0, vz = 0;
    for (let q = 0; q < nd.length; q++) {
      const i = nd[q], m = mass[i];
      cx += m * x[3 * i]; cy += m * x[3 * i + 1]; cz += m * x[3 * i + 2];
      vx += m * v[3 * i]; vy += m * v[3 * i + 1]; vz += m * v[3 * i + 2];
    }
    cx /= r.M; cy /= r.M; cz /= r.M; vx /= r.M; vy /= r.M; vz /= r.M;
    let Lx = 0, Ly = 0, Lz = 0, I00 = 0, I01 = 0, I02 = 0, I11 = 0, I12 = 0, I22 = 0;
    for (let q = 0; q < nd.length; q++) {
      const i = nd[q], m = mass[i];
      const rx = x[3 * i] - cx, ry = x[3 * i + 1] - cy, rz = x[3 * i + 2] - cz;
      const ux = v[3 * i], uy = v[3 * i + 1], uz = v[3 * i + 2];
      Lx += m * (ry * uz - rz * uy); Ly += m * (rz * ux - rx * uz); Lz += m * (rx * uy - ry * ux);
      const r2 = rx * rx + ry * ry + rz * rz;
      I00 += m * (r2 - rx * rx); I11 += m * (r2 - ry * ry); I22 += m * (r2 - rz * rz);
      I01 -= m * rx * ry; I02 -= m * rx * rz; I12 -= m * ry * rz;
    }
    // omega = I^-1 L (3x3 symmetric inverse by cofactors)
    const c00 = I11 * I22 - I12 * I12, c01 = I02 * I12 - I01 * I22, c02 = I01 * I12 - I02 * I11;
    const det = I00 * c00 + I01 * c01 + I02 * c02;
    let ox = 0, oy = 0, oz = 0;
    if (Math.abs(det) > 1e-30) {
      const c11 = I00 * I22 - I02 * I02, c12 = I01 * I02 - I00 * I12, c22 = I00 * I11 - I01 * I01;
      const id = 1 / det;
      ox = id * (c00 * Lx + c01 * Ly + c02 * Lz);
      oy = id * (c01 * Lx + c11 * Ly + c12 * Lz);
      oz = id * (c02 * Lx + c12 * Ly + c22 * Lz);
    }
    for (let q = 0; q < nd.length; q++) {
      const i = nd[q];
      if (w[i] === 0) continue;
      const rx = x[3 * i] - cx, ry = x[3 * i + 1] - cy, rz = x[3 * i + 2] - cz;
      const tx = vx + oy * rz - oz * ry, ty = vy + oz * rx - ox * rz, tz = vz + ox * ry - oy * rx;
      v[3 * i] += k * (tx - v[3 * i]); v[3 * i + 1] += k * (ty - v[3 * i + 1]); v[3 * i + 2] += k * (tz - v[3 * i + 2]);
    }
  }

  // Plastic memory: past the yield strain the rest length moves toward the current length until
  // `memory` of the deformation is absorbed; the set stays when the load is released.
  function creep(dtt) {
    const rate = Math.min(1, 15 * dtt);
    for (const c of plasticC) {
      const a = 3 * ca[c], b = 3 * cb[c];
      const l = Math.hypot(x[a] - x[b], x[a + 1] - x[b + 1], x[a + 2] - x[b + 2]);
      const r = cRest[c];
      const s = (l - r) / r;
      if (Math.abs(s) <= cYield[c]) continue;
      const tgt = cRest0[c] + cMem[c] * (l - cRest0[c]);
      const goal = cMem[c] >= 0.999 ? l - Math.sign(s) * cYield[c] * r : tgt;
      if ((goal - r) * s > 0) {
        // the set is bounded so a badly stretched constraint cannot run away
        const lim = 0.35 * cRest0[c];
        cRest[c] = Math.min(cRest0[c] + lim, Math.max(cRest0[c] - lim, r + rate * (goal - r)));
      }
    }
    for (let q = 0; q < volT.length; q++) {
      const t = volT[q];
      if (tMem[t] <= 0) continue;
      const Vc = Math.abs(tetVolume(t, x)) * Math.sign(V0r[t]);
      const s = Vc / V0[t] - 1;
      if (Math.abs(s) <= tYield[t]) continue;
      const tgt = V0r[t] + tMem[t] * (Vc - V0r[t]);
      if ((tgt - V0[t]) * s > 0) V0[t] += rate * (tgt - V0[t]);
    }
  }

  sim.constraints = { ca, cb, cRest, cRest0, count: nC, edgeCount: E };
  sim.reset();
  return sim;
}
