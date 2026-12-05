// GLB / glTF (embedded buffers) -> one flattened indexed Mesh. Units are whatever the file holds (glTF: metres).
// Rules: node transforms are baked; a node with a negative-determinant matrix has its winding flipped;
// non-indexed primitives get indices 0..n; only triangle lists, strips and fans are read; skins, animations and
// sparse accessors are ignored; external buffer files are refused.

const COMP = { 5120: [Int8Array, 1], 5121: [Uint8Array, 1], 5122: [Int16Array, 2], 5123: [Uint16Array, 2], 5125: [Uint32Array, 4], 5126: [Float32Array, 4] };
const NCOMP = { SCALAR: 1, VEC2: 2, VEC3: 3, VEC4: 4, MAT2: 4, MAT3: 9, MAT4: 16 };

function b64ToBytes(s) {
  const bin = atob(s);
  const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
  return out;
}

function parseContainer(ab) {
  const u8 = new Uint8Array(ab);
  const dv = new DataView(ab);
  if (u8.length >= 12 && dv.getUint32(0, true) === 0x46546c67) {
    if (dv.getUint32(4, true) !== 2) throw new Error('GLB version must be 2');
    let off = 12, json = null, bin = null;
    while (off + 8 <= u8.length) {
      const len = dv.getUint32(off, true), type = dv.getUint32(off + 4, true);
      const body = u8.subarray(off + 8, off + 8 + len);
      if (type === 0x4e4f534a) json = JSON.parse(new TextDecoder().decode(body));
      else if (type === 0x004e4942 && !bin) bin = body;
      off += 8 + len + ((4 - (len % 4)) % 4);
    }
    if (!json) throw new Error('GLB has no JSON chunk');
    return { json, bin };
  }
  return { json: JSON.parse(new TextDecoder().decode(u8)), bin: null };
}

function loadBuffers(json, bin) {
  return (json.buffers || []).map((b, i) => {
    if (b.uri === undefined) {
      if (!bin) throw new Error('buffer ' + i + ' has no data');
      return bin;
    }
    const m = /^data:[^,]*;base64,(.*)$/s.exec(b.uri);
    if (!m) throw new Error('external buffer files are not supported (buffer ' + i + ')');
    return b64ToBytes(m[1]);
  });
}

// Reads an accessor into a Float32Array (floats and normalised ints) or an integer typed array (indices).
function readAccessor(json, buffers, idx, asFloat) {
  const acc = json.accessors[idx];
  const [Ctor, size] = COMP[acc.componentType];
  const n = NCOMP[acc.type], count = acc.count;
  const out = asFloat ? new Float32Array(count * n) : new Uint32Array(count * n);
  if (acc.bufferView === undefined) return out;
  const bv = json.bufferViews[acc.bufferView];
  const buf = buffers[bv.buffer];
  const base = (bv.byteOffset || 0) + (acc.byteOffset || 0);
  const stride = bv.byteStride || size * n;
  const dv = new DataView(buf.buffer, buf.byteOffset, buf.byteLength);
  const norm = !!acc.normalized && acc.componentType !== 5126;
  const ct = acc.componentType;
  for (let i = 0; i < count; i++) {
    for (let k = 0; k < n; k++) {
      const o = base + i * stride + k * size;
      let v;
      switch (ct) {
        case 5126: v = dv.getFloat32(o, true); break;
        case 5125: v = dv.getUint32(o, true); break;
        case 5123: v = dv.getUint16(o, true); break;
        case 5122: v = dv.getInt16(o, true); break;
        case 5121: v = dv.getUint8(o); break;
        default: v = dv.getInt8(o);
      }
      if (norm) {
        if (ct === 5121) v /= 255; else if (ct === 5123) v /= 65535;
        else if (ct === 5120) v = Math.max(v / 127, -1); else if (ct === 5122) v = Math.max(v / 32767, -1);
      }
      out[i * n + k] = v;
    }
  }
  return out;
}

function mul4(a, b) { // column-major a*b
  const o = new Array(16);
  for (let c = 0; c < 4; c++) for (let r = 0; r < 4; r++) {
    let s = 0;
    for (let k = 0; k < 4; k++) s += a[k * 4 + r] * b[c * 4 + k];
    o[c * 4 + r] = s;
  }
  return o;
}

function nodeMatrix(n) {
  if (n.matrix) return n.matrix.slice();
  const t = n.translation || [0, 0, 0], q = n.rotation || [0, 0, 0, 1], s = n.scale || [1, 1, 1];
  const [x, y, z, w] = q;
  const xx = x * x, yy = y * y, zz = z * z, xy = x * y, xz = x * z, yz = y * z, wx = w * x, wy = w * y, wz = w * z;
  return [
    (1 - 2 * (yy + zz)) * s[0], 2 * (xy + wz) * s[0], 2 * (xz - wy) * s[0], 0,
    2 * (xy - wz) * s[1], (1 - 2 * (xx + zz)) * s[1], 2 * (yz + wx) * s[1], 0,
    2 * (xz + wy) * s[2], 2 * (yz - wx) * s[2], (1 - 2 * (xx + yy)) * s[2], 0,
    t[0], t[1], t[2], 1,
  ];
}

function det3(m) {
  return m[0] * (m[5] * m[10] - m[6] * m[9]) - m[4] * (m[1] * m[10] - m[2] * m[9]) + m[8] * (m[1] * m[6] - m[2] * m[5]);
}

export function loadGLB(arrayBuffer) {
  const { json, bin } = parseContainer(arrayBuffer);
  const buffers = loadBuffers(json, bin);
  const nodes = json.nodes || [];
  const scene = (json.scenes && json.scenes[json.scene || 0]) || null;
  let roots;
  if (scene) roots = scene.nodes || [];
  else {
    const child = new Set();
    nodes.forEach(n => (n.children || []).forEach(c => child.add(c)));
    roots = nodes.map((_, i) => i).filter(i => !child.has(i));
  }
  const partNames = nodes.map((n, i) => n.name || ('node' + i));
  const posChunks = [], idxChunks = [], partChunks = [], prims = [];
  let vBase = 0, tBase = 0;
  const I4 = [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1];
  const seen = new Set();

  const visit = (ni, parentM) => {
    if (seen.has(ni)) return; // a node reached twice would be a cycle in a valid file
    seen.add(ni);
    const n = nodes[ni];
    const M = mul4(parentM, nodeMatrix(n));
    if (n.mesh !== undefined) {
      const flip = det3(M) < 0, shared = new Map(); // primitives of one node sharing a POSITION accessor share its vertices
      for (const p of json.meshes[n.mesh].primitives) {
        const mode = p.mode === undefined ? 4 : p.mode;
        if (mode < 4 || p.attributes.POSITION === undefined) continue;
        const known = shared.get(p.attributes.POSITION);
        let pos, nv, base;
        if (known) { nv = known.nv; base = known.base; pos = null; }
        else {
          pos = readAccessor(json, buffers, p.attributes.POSITION, true);
          nv = pos.length / 3; base = vBase;
          for (let i = 0; i < nv; i++) {
            const x = pos[i * 3], y = pos[i * 3 + 1], z = pos[i * 3 + 2];
            pos[i * 3] = M[0] * x + M[4] * y + M[8] * z + M[12];
            pos[i * 3 + 1] = M[1] * x + M[5] * y + M[9] * z + M[13];
            pos[i * 3 + 2] = M[2] * x + M[6] * y + M[10] * z + M[14];
          }
          shared.set(p.attributes.POSITION, { nv, base });
        }
        let raw;
        if (p.indices !== undefined) raw = readAccessor(json, buffers, p.indices, false);
        else { raw = new Uint32Array(nv); for (let i = 0; i < nv; i++) raw[i] = i; }
        let tri;
        if (mode === 4) tri = raw.subarray(0, raw.length - (raw.length % 3));
        else {
          const list = [];
          for (let i = 2; i < raw.length; i++) {
            if (mode === 5) (i % 2 === 0) ? list.push(raw[i - 2], raw[i - 1], raw[i]) : list.push(raw[i - 1], raw[i - 2], raw[i]);
            else list.push(raw[0], raw[i - 1], raw[i]);
          }
          tri = Uint32Array.from(list);
        }
        const out = new Uint32Array(tri.length);
        for (let i = 0; i < tri.length; i += 3) {
          const a = tri[i], b = tri[i + 1], c = tri[i + 2];
          if (a >= nv || b >= nv || c >= nv) throw new Error('index out of range');
          out[i] = a + base;
          out[i + 1] = flip ? c + base : b + base;
          out[i + 2] = flip ? b + base : c + base;
        }
        const mat = p.material !== undefined && json.materials ? json.materials[p.material] : null;
        const color = (mat && mat.pbrMetallicRoughness && mat.pbrMetallicRoughness.baseColorFactor) || [0.8, 0.8, 0.8, 1];
        idxChunks.push(out);
        if (pos) {
          posChunks.push(pos);
          partChunks.push(new Uint16Array(nv).fill(ni));
          vBase += nv;
        }
        prims.push({ triStart: tBase, triCount: out.length / 3, vertStart: base, vertCount: nv, color: color.slice(0, 4), name: mat && mat.name ? mat.name : '' });
        tBase += out.length / 3;
      }
    }
    for (const c of n.children || []) visit(c, M);
  };
  for (const r of roots) visit(r, I4);
  if (vBase === 0) throw new Error('no triangle meshes in file');

  const positions = new Float32Array(vBase * 3), indices = new Uint32Array(tBase * 3), partOf = new Uint16Array(vBase);
  let po = 0, io = 0, vo = 0;
  for (let i = 0; i < posChunks.length; i++) {
    positions.set(posChunks[i], po); po += posChunks[i].length;
    indices.set(idxChunks[i], io); io += idxChunks[i].length;
    partOf.set(partChunks[i], vo); vo += partChunks[i].length;
  }
  const min = [Infinity, Infinity, Infinity], max = [-Infinity, -Infinity, -Infinity];
  for (let i = 0; i < positions.length; i += 3) for (let k = 0; k < 3; k++) {
    const v = positions[i + k];
    if (v < min[k]) min[k] = v;
    if (v > max[k]) max[k] = v;
  }
  return { positions, indices, partOf, partNames, bbox: { min, max }, prims };
}

/** Animations of a rig this app wrote: { name, fps, frames: Float32Array(3N)[] } per animation, one node per skin joint. */
export function readRigClips(arrayBuffer) {
  const { json, bin } = parseContainer(arrayBuffer);
  const buffers = loadBuffers(json, bin);
  const joints = json.skins && json.skins[0] ? json.skins[0].joints : [];
  const slot = new Map(joints.map((n, i) => [n, i]));
  const out = [];
  for (const an of json.animations || []) {
    let F = 0, fps = 30; const tracks = [];
    for (const ch of an.channels) {
      if (ch.target.path !== 'translation' || !slot.has(ch.target.node)) continue;
      const smp = an.samplers[ch.sampler];
      const t = readAccessor(json, buffers, smp.input, true), v = readAccessor(json, buffers, smp.output, true);
      F = t.length; if (t.length > 1 && t[1] > t[0]) fps = Math.round(1 / (t[1] - t[0]));
      tracks.push([slot.get(ch.target.node), v]);
    }
    const N = joints.length, frames = Array.from({ length: F }, () => new Float32Array(N * 3));
    for (const [j, v] of tracks) for (let f = 0; f < F; f++) frames[f].set(v.subarray(f * 3, f * 3 + 3), j * 3);
    out.push({ name: an.name || 'clip', fps, frames });
  }
  return out;
}
