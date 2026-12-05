// Procedural stress ball: a subdivided icosphere, radius 0.035 m, resting on y = 0.
export function stressBall(subdiv = 4, radius = 0.035) {
  const t = (1 + Math.sqrt(5)) / 2;
  let P = [[-1, t, 0], [1, t, 0], [-1, -t, 0], [1, -t, 0], [0, -1, t], [0, 1, t], [0, -1, -t], [0, 1, -t], [t, 0, -1], [t, 0, 1], [-t, 0, -1], [-t, 0, 1]].map(v => { const l = Math.hypot(...v); return v.map(c => c / l); });
  let F = [[0, 11, 5], [0, 5, 1], [0, 1, 7], [0, 7, 10], [0, 10, 11], [1, 5, 9], [5, 11, 4], [11, 10, 2], [10, 7, 6], [7, 1, 8], [3, 9, 4], [3, 4, 2], [3, 2, 6], [3, 6, 8], [3, 8, 9], [4, 9, 5], [2, 4, 11], [6, 2, 10], [8, 6, 7], [9, 8, 1]];
  for (let s = 0; s < subdiv; s++) {
    const cache = new Map(), NF = [];
    const mid = (a, b) => {
      const k = a < b ? a * 100000 + b : b * 100000 + a;
      let i = cache.get(k);
      if (i === undefined) { const m = P[a].map((c, j) => c + P[b][j]); const l = Math.hypot(...m); i = P.length; P.push(m.map(c => c / l)); cache.set(k, i); }
      return i;
    };
    for (const [a, b, c] of F) { const ab = mid(a, b), bc = mid(b, c), ca = mid(c, a); NF.push([a, ab, ca], [b, bc, ab], [c, ca, bc], [ab, bc, ca]); }
    F = NF;
  }
  const positions = new Float32Array(P.length * 3);
  P.forEach((p, i) => { positions[i * 3] = p[0] * radius; positions[i * 3 + 1] = p[1] * radius + radius; positions[i * 3 + 2] = p[2] * radius; });
  const indices = Uint32Array.from(F.flat());
  return {
    positions, indices, partOf: new Uint16Array(P.length), partNames: ['stress ball'],
    bbox: { min: [-radius, 0, -radius], max: [radius, 2 * radius, radius] },
    prims: [{ triStart: 0, triCount: F.length, vertStart: 0, vertCount: P.length, color: [0.86, 0.36, 0.22, 1], name: 'ball' }],
  };
}

// Procedural spatula lying flat along x: bar handle, thin neck, wide thin blade (three closed boxes that overlap
// slightly so they read as one form). Handle and neck share a colour; the blade has its own.
export function spatula() {
  const boxes = [
    { name: 'handle', x: [0, 0.14], y: [0, 0.014], z: [-0.009, 0.009], color: [0.16, 0.16, 0.18, 1] },
    { name: 'neck', x: [0.138, 0.175], y: [0.003, 0.011], z: [-0.005, 0.005], color: [0.16, 0.16, 0.18, 1] },
    { name: 'blade', x: [0.173, 0.27], y: [0.004, 0.0075], z: [-0.04, 0.04], color: [0.92, 0.55, 0.2, 1] },
  ];
  const pos = [], idx = [], prims = [];
  for (const b of boxes) {
    const v0 = pos.length / 3, t0 = idx.length / 3;
    for (let c = 0; c < 8; c++) pos.push(b.x[c & 1 ? 1 : 0], b.y[c & 2 ? 1 : 0], b.z[c & 4 ? 1 : 0]);
    // corner bits: x = bit0, y = bit1, z = bit2; wind outward by testing against the box centre
    const cx = (b.x[0] + b.x[1]) / 2, cy = (b.y[0] + b.y[1]) / 2, cz = (b.z[0] + b.z[1]) / 2;
    for (const f of [[0, 1, 3, 2], [4, 6, 7, 5], [0, 4, 5, 1], [2, 3, 7, 6], [0, 2, 6, 4], [1, 5, 7, 3]]) {
      for (const tri of [[f[0], f[1], f[2]], [f[0], f[2], f[3]]]) {
        const p = tri.map(i => pos.slice((v0 + i) * 3, (v0 + i) * 3 + 3));
        const u = p[1].map((v, k) => v - p[0][k]), w = p[2].map((v, k) => v - p[0][k]);
        const n = [u[1] * w[2] - u[2] * w[1], u[2] * w[0] - u[0] * w[2], u[0] * w[1] - u[1] * w[0]];
        const out = n[0] * (p[0][0] - cx) + n[1] * (p[0][1] - cy) + n[2] * (p[0][2] - cz) > 0;
        idx.push(...(out ? tri : [tri[0], tri[2], tri[1]]).map(i => v0 + i));
      }
    }
    prims.push({ triStart: t0, triCount: 12, vertStart: v0, vertCount: 8, color: b.color, name: b.name });
  }
  return {
    positions: Float32Array.from(pos), indices: Uint32Array.from(idx), partOf: Uint16Array.from({ length: pos.length / 3 }, (_, i) => Math.floor(i / 8)),
    partNames: boxes.map(b => b.name), bbox: { min: [0, 0, -0.04], max: [0.27, 0.014, 0.04] }, prims,
  };
}
