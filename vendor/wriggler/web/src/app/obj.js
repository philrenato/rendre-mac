// Wavefront OBJ as a mesh in the shape loadGLB returns: positions, indices, one part per object or group, one
// primitive per part. Only vertices and faces are read; faces with more than three corners are fanned.
// OBJ carries no unit: a file whose largest side is over 10 is read as millimetres, otherwise as metres.

export function loadOBJ(text) {
  const P = [], groups = [];
  let cur = null;
  const group = (name) => { cur = { name: name || 'part ' + (groups.length + 1), tris: [] }; groups.push(cur); };
  for (const raw of text.split(/\r?\n/)) {
    const line = raw.trim();
    if (!line || line[0] === '#') continue;
    const t = line.split(/\s+/);
    if (t[0] === 'v') { const x = +t[1], y = +t[2], z = +t[3]; if (![x, y, z].every(Number.isFinite)) throw new Error('a vertex is not three numbers'); P.push(x, y, z); }
    else if (t[0] === 'o' || t[0] === 'g') { const name = t.slice(1).join(' '); if (cur && !cur.tris.length) cur.name = name || cur.name; else group(name); }
    else if (t[0] === 'f') {
      if (!cur) group('');
      const n = P.length / 3;
      const c = t.slice(1).map((s) => { const i = parseInt(s, 10); return i < 0 ? n + i : i - 1; });
      if (c.length < 3 || c.some((i) => !(i >= 0 && i < n))) throw new Error('a face points at a missing vertex');
      for (let k = 1; k + 1 < c.length; k++) cur.tris.push(c[0], c[k], c[k + 1]);
    }
  }
  const used = groups.filter((g) => g.tris.length);
  if (!used.length) throw new Error('no faces in the file');
  let size = 0;
  for (let a = 0; a < 3; a++) { let lo = Infinity, hi = -Infinity; for (const g of used) for (const i of g.tris) { lo = Math.min(lo, P[i * 3 + a]); hi = Math.max(hi, P[i * 3 + a]); } size = Math.max(size, hi - lo); }
  const scale = size > 10 ? 0.001 : 1;
  const pos = [], idx = [], partOf = [], prims = [];
  used.forEach((g, gi) => {
    const local = new Map(), v0 = pos.length / 3, t0 = idx.length / 3;
    for (const i of g.tris) {
      let j = local.get(i);
      if (j === undefined) { j = pos.length / 3; local.set(i, j); pos.push(P[i * 3] * scale, P[i * 3 + 1] * scale, P[i * 3 + 2] * scale); partOf.push(gi); }
      idx.push(j);
    }
    prims.push({ triStart: t0, triCount: g.tris.length / 3, vertStart: v0, vertCount: pos.length / 3 - v0, color: [0.8, 0.8, 0.8, 1], name: g.name });
  });
  const positions = Float32Array.from(pos), min = [Infinity, Infinity, Infinity], max = [-Infinity, -Infinity, -Infinity];
  for (let i = 0; i < positions.length; i += 3) for (let k = 0; k < 3; k++) { min[k] = Math.min(min[k], positions[i + k]); max[k] = Math.max(max[k], positions[i + k]); }
  return { positions, indices: Uint32Array.from(idx), partOf: Uint16Array.from(partOf), partNames: used.map((g) => g.name), bbox: { min, max }, prims, unit: scale === 1 ? 'm' : 'mm' };
}
