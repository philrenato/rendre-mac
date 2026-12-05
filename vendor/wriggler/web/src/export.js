// Skinned GLB writer. One joint per proxy node, all joints children of one root node; joint rest translation =
// rest node position; inverse bind = translate(-rest node); every clip is one animation whose per-joint
// translation channel holds the node's absolute position per frame (LINEAR, times i/fps).
// A vertex at sample i is v + sum_k w_k (x_k - rest_k), which equals deform(proxy, frame) wherever the embed
// reproduces the rest vertex (sum_k w_k rest_k = v); a vertex clamped outside its tet keeps its true rest position.
// Weights are renormalised to sum 1. Vertex normals are area-weighted from the mesh.

import { VERSION } from './version.js';

const MAX_JOINTS = 65535;

function vertexNormals(positions, indices) {
  const n = new Float32Array(positions.length);
  for (let t = 0; t < indices.length; t += 3) {
    const a = indices[t] * 3, b = indices[t + 1] * 3, c = indices[t + 2] * 3;
    const ux = positions[b] - positions[a], uy = positions[b + 1] - positions[a + 1], uz = positions[b + 2] - positions[a + 2];
    const vx = positions[c] - positions[a], vy = positions[c + 1] - positions[a + 1], vz = positions[c + 2] - positions[a + 2];
    const nx = uy * vz - uz * vy, ny = uz * vx - ux * vz, nz = ux * vy - uy * vx;
    for (const i of [a, b, c]) { n[i] += nx; n[i + 1] += ny; n[i + 2] += nz; }
  }
  for (let i = 0; i < n.length; i += 3) {
    const l = Math.hypot(n[i], n[i + 1], n[i + 2]);
    if (l > 0) { n[i] /= l; n[i + 1] /= l; n[i + 2] /= l; } else { n[i + 1] = 1; }
  }
  return n;
}

/**
 * exportGLB(mesh, proxy, clips, opts) -> ArrayBuffer: one thing, one animation per clip.
 */
export function exportGLB(mesh, proxy, clips = [], opts = {}) {
  const name = opts.name || 'wriggler';
  return writeGLB([{ name, mesh, proxy, parts: opts.parts, scale: opts.scale }], clips.map((c) => ({ name: c.name, fps: c.fps || 30, tracks: [c.frames] })), opts);
}

/**
 * exportSceneGLB(things, { fps, name, version }) -> ArrayBuffer: several things in one file, each its own skinned mesh
 * node (node name = thing name) and skin, with ONE animation "sim" on the shared clock. `things` are
 * [{ name, mesh, proxy, frames: Float32Array[] /* node positions per frame, world space *\/ }]; every thing has the same
 * number of frames. Joint tracks hold world positions, so travel is part of the animation.
 */
export function exportSceneGLB(things, opts = {}) {
  const fps = opts.fps || 30;
  return writeGLB(things.map((t) => ({ name: t.name, mesh: t.mesh, proxy: t.proxy, parts: undefined, scale: undefined })),
    [{ name: 'sim', fps, tracks: things.map((t) => t.frames) }], opts);
}

/**
 * exportStageGLB(parts, { version }) -> ArrayBuffer: static meshes, one node per part (node name = part name), with
 * flat normals so a face keeps its true shape. `parts` are [{ name, positions, indices, color? }].
 */
export function exportStageGLB(parts, opts = {}) {
  const chunks = [], views = [], accessors = [], meshes = [], nodes = [], materials = [];
  let total = 0;
  const addView = (bytes, target) => {
    const pad = (4 - (total % 4)) % 4;
    if (pad) { chunks.push(new Uint8Array(pad)); total += pad; }
    views.push({ buffer: 0, byteOffset: total, byteLength: bytes.byteLength, target });
    chunks.push(bytes); total += bytes.byteLength;
    return views.length - 1;
  };
  const acc = (view, componentType, count, type, mm) => { const a = { bufferView: view, byteOffset: 0, componentType, count, type }; if (mm) { a.min = mm.min; a.max = mm.max; } accessors.push(a); return accessors.length - 1; };
  for (const part of parts) {
    const P = part.positions, I = part.indices, n = P.length / 3;
    const mn = [Infinity, Infinity, Infinity], mx = [-Infinity, -Infinity, -Infinity];
    for (let i = 0; i < P.length; i += 3) for (let k = 0; k < 3; k++) { if (P[i + k] < mn[k]) mn[k] = P[i + k]; if (P[i + k] > mx[k]) mx[k] = P[i + k]; }
    const nor = vertexNormals(P, I);
    const color = part.color || [0.55, 0.55, 0.58, 1];
    materials.push({ name: part.name, pbrMetallicRoughness: { baseColorFactor: color, metallicFactor: 0, roughnessFactor: 0.8 }, doubleSided: true });
    const pa = acc(addView(new Uint8Array(Float32Array.from(P).buffer), 34962), 5126, n, 'VEC3', { min: mn, max: mx });
    const na = acc(addView(new Uint8Array(nor.buffer), 34962), 5126, n, 'VEC3');
    const ia = acc(addView(new Uint8Array(Uint32Array.from(I).buffer), 34963), 5125, I.length, 'SCALAR');
    meshes.push({ name: part.name, primitives: [{ attributes: { POSITION: pa, NORMAL: na }, indices: ia, material: materials.length - 1, mode: 4 }] });
    nodes.push({ name: part.name, mesh: meshes.length - 1 });
  }
  return packGLB({
    asset: { version: '2.0', generator: 'Wriggler ' + (opts.version || VERSION) },
    scene: 0, scenes: [{ name: 'stage', nodes: nodes.map((_, i) => i) }], nodes, meshes, materials, accessors, bufferViews: views, buffers: [{ byteLength: 0 }],
  }, chunks, total);
}

function packGLB(json, chunks, total) {
  const binPad = (4 - (total % 4)) % 4;
  json.buffers[0].byteLength = total + binPad;
  let js = new TextEncoder().encode(JSON.stringify(json));
  const jpad = (4 - (js.length % 4)) % 4;
  if (jpad) { const p = new Uint8Array(js.length + jpad).fill(0x20); p.set(js); js = p; }
  const binLen = total + binPad;
  const out = new Uint8Array(12 + 8 + js.length + 8 + binLen);
  const dv = new DataView(out.buffer);
  dv.setUint32(0, 0x46546c67, true); dv.setUint32(4, 2, true); dv.setUint32(8, out.length, true);
  dv.setUint32(12, js.length, true); dv.setUint32(16, 0x4e4f534a, true);
  out.set(js, 20);
  let o = 20 + js.length;
  dv.setUint32(o, binLen, true); dv.setUint32(o + 4, 0x004e4942, true);
  o += 8;
  for (const c of chunks) { out.set(c, o); o += c.byteLength; }
  return out.buffer;
}

// things: [{ name, mesh, proxy, parts?, scale? }]; anims: [{ name, fps, tracks: Float32Array[][] /* per thing: node positions per frame, or null */ }]
function writeGLB(things, anims, opts) {
  const views = [], accessors = [];
  const chunks = []; let total = 0;
  const addView = (bytes, target) => {
    const pad = (4 - (total % 4)) % 4;
    if (pad) { chunks.push(new Uint8Array(pad)); total += pad; }
    const v = { buffer: 0, byteOffset: total, byteLength: bytes.byteLength };
    if (target) v.target = target;
    views.push(v); chunks.push(bytes); total += bytes.byteLength;
    return views.length - 1;
  };
  const bytesOf = (ta) => new Uint8Array(ta.buffer, ta.byteOffset, ta.byteLength);
  const addAcc = (view, byteOffset, componentType, count, type, minmax) => {
    const a = { bufferView: view, byteOffset, componentType, count, type };
    if (minmax) { a.min = minmax.min; a.max = minmax.max; }
    accessors.push(a);
    return accessors.length - 1;
  };
  const bounds = (arr, n) => {
    const min = new Array(n).fill(Infinity), max = new Array(n).fill(-Infinity);
    for (let i = 0; i < arr.length; i += n) for (let k = 0; k < n; k++) { const v = arr[i + k]; if (v < min[k]) min[k] = v; if (v > max[k]) max[k] = v; }
    return { min, max };
  };
  const attrs = (pos, nor, jnt, wgt, n) => ({
    POSITION: addAcc(addView(bytesOf(pos), 34962), 0, 5126, n, 'VEC3', bounds(pos, 3)),
    NORMAL: addAcc(addView(bytesOf(nor), 34962), 0, 5126, n, 'VEC3'),
    JOINTS_0: addAcc(addView(bytesOf(jnt), 34962), 0, 5123, n, 'VEC4'),
    WEIGHTS_0: addAcc(addView(bytesOf(wgt), 34962), 0, 5126, n, 'VEC4'),
  });
  const materials = [], matKey = new Map(), meshes = [];
  const per = []; // per thing: mesh node names (in mesh order) and the joint count
  for (const th of things) {
    const { mesh, proxy } = th;
    const scale = th.scale === undefined ? 1 : th.scale;
    const N = proxy.nodes.length / 3, V = mesh.positions.length / 3;
    if (N > MAX_JOINTS) throw new Error('too many proxy nodes for 16-bit joints: ' + N);
    if (proxy.embed.tet.length !== V) throw new Error('embed does not cover the mesh');
  }
  anims.forEach((an) => an.tracks.forEach((frames, k) => { if (frames) for (const f of frames) if (f.length !== things[k].proxy.nodes.length) throw new Error('clip frame size mismatch: ' + an.name); }));

  for (const th of things) {
    const { mesh, proxy } = th;
    const scale = th.scale === undefined ? 1 : th.scale;
    const N = proxy.nodes.length / 3, V = mesh.positions.length / 3;
    // vertex attributes
    const positions = Float32Array.from(mesh.positions);
    const normals = vertexNormals(mesh.positions, mesh.indices);
    if (scale !== 1) for (let i = 0; i < positions.length; i++) positions[i] *= scale;
    const joints = new Uint16Array(V * 4), weights = new Float32Array(V * 4);
    for (let v = 0; v < V; v++) {
      const t = proxy.embed.tet[v];
      let s = 0;
      for (let k = 0; k < 4; k++) { const w = Math.max(0, proxy.embed.w[v * 4 + k]); weights[v * 4 + k] = w; s += w; }
      if (s <= 0) { weights[v * 4] = 1; s = 1; }
      for (let k = 0; k < 4; k++) { weights[v * 4 + k] /= s; joints[v * 4 + k] = proxy.tets[t * 4 + k]; }
    }
    // primitives: one per source material colour range (a single range when the mesh carries none)
    const T = mesh.indices.length / 3;
    const ranges = mesh.prims && mesh.prims.length ? mesh.prims : [{ triStart: 0, triCount: T, color: [0.8, 0.8, 0.8, 1] }];
    for (const r of ranges) {
      const key = r.color.join(',');
      if (matKey.has(key)) continue;
      matKey.set(key, materials.length);
      materials.push({ name: r.name || ('material' + materials.length), pbrMetallicRoughness: { baseColorFactor: r.color.slice(0, 4), metallicFactor: 0, roughnessFactor: 0.7 } });
    }
    const meshNodes = [];
    if (!th.parts) {
      const at = attrs(positions, normals, joints, weights, V);
      const idxView = addView(bytesOf(Uint32Array.from(mesh.indices)), 34963);
      const primitives = [];
      for (const r of ranges) {
        if (r.triCount === 0) continue;
        const ai = addAcc(idxView, r.triStart * 12, 5125, r.triCount * 3, 'SCALAR');
        primitives.push({ attributes: at, indices: ai, material: matKey.get(r.color.join(',')), mode: 4 });
      }
      meshes.push({ name: th.name, primitives });
      meshNodes.push(th.name);
    } else {
      const triRange = new Int32Array(T).fill(0);
      ranges.forEach((r, k) => { for (let t = r.triStart; t < r.triStart + r.triCount; t++) triRange[t] = k; });
      const partOf = mesh.partOf || new Uint16Array(V);
      const owner = new Map(); // node index -> part slot
      th.parts.forEach((p, k) => owner.set(p.node, k));
      const slotOfV = new Int32Array(V), local = new Uint32Array(V), counts = new Uint32Array(th.parts.length);
      for (let v = 0; v < V; v++) { const k = owner.has(partOf[v]) ? owner.get(partOf[v]) : -1; slotOfV[v] = k; if (k >= 0) local[v] = counts[k]++; }
      th.parts.forEach((part, k) => {
        const n = counts[k];
        if (!n) throw new Error('part has no vertices: ' + part.name);
        const pp = new Float32Array(n * 3), pn = new Float32Array(n * 3), pj = new Uint16Array(n * 4), pw = new Float32Array(n * 4);
        for (let v = 0; v < V; v++) {
          if (slotOfV[v] !== k) continue;
          const o = local[v];
          pp.set(positions.subarray(v * 3, v * 3 + 3), o * 3); pn.set(normals.subarray(v * 3, v * 3 + 3), o * 3);
          pj.set(joints.subarray(v * 4, v * 4 + 4), o * 4); pw.set(weights.subarray(v * 4, v * 4 + 4), o * 4);
        }
        const groups = new Map(); // material key -> local index list
        for (let t = 0; t < T; t++) {
          const a = mesh.indices[t * 3];
          if (slotOfV[a] !== k) continue;
          const b = mesh.indices[t * 3 + 1], c = mesh.indices[t * 3 + 2];
          if (slotOfV[b] !== k || slotOfV[c] !== k) throw new Error('triangle spans parts: ' + part.name);
          const key = ranges[triRange[t]].color.join(',');
          let g = groups.get(key); if (!g) groups.set(key, g = []);
          g.push(local[a], local[b], local[c]);
        }
        const at = attrs(pp, pn, pj, pw, n);
        const primitives = [];
        for (const [key, list] of groups) {
          if (!list.length) continue;
          const ai = addAcc(addView(bytesOf(Uint32Array.from(list)), 34963), 0, 5125, list.length, 'SCALAR');
          primitives.push({ attributes: at, indices: ai, material: matKey.get(key), mode: 4 });
        }
        meshes.push({ name: part.name, primitives });
        meshNodes.push(part.name);
      });
    }
    per.push({ meshNodes, N, scale });
  }

  // inverse bind matrices, column-major translate(-rest)
  things.forEach((th, k) => {
    const { N, scale } = per[k], proxy = th.proxy;
    const ibm = new Float32Array(N * 16);
    for (let i = 0; i < N; i++) {
      const o = i * 16;
      ibm[o] = ibm[o + 5] = ibm[o + 10] = ibm[o + 15] = 1;
      ibm[o + 12] = -proxy.nodes[i * 3] * scale; ibm[o + 13] = -proxy.nodes[i * 3 + 1] * scale; ibm[o + 14] = -proxy.nodes[i * 3 + 2] * scale;
    }
    per[k].aIbm = addAcc(addView(bytesOf(ibm)), 0, 5126, N, 'MAT4');
  });

  // nodes per thing: root, N joints, then its mesh nodes
  const gnodes = [], skins = [], sceneNodes = [];
  let meshIdx = 0;
  things.forEach((th, k) => {
    const { N, scale, meshNodes } = per[k], proxy = th.proxy;
    const base = gnodes.length;
    per[k].jointBase = base + 1;
    gnodes.push({ name: th.name + '_root', children: Array.from({ length: N }, (_, i) => base + i + 1) });
    for (let i = 0; i < N; i++) gnodes.push({ name: 'n' + i, translation: [proxy.nodes[i * 3] * scale, proxy.nodes[i * 3 + 1] * scale, proxy.nodes[i * 3 + 2] * scale] });
    sceneNodes.push(base);
    skins.push({ inverseBindMatrices: per[k].aIbm, joints: Array.from({ length: N }, (_, i) => base + i + 1), skeleton: base });
    meshNodes.forEach((nm) => { sceneNodes.push(gnodes.length); gnodes.push({ name: nm, mesh: meshIdx++, skin: k }); });
  });

  // animations
  const animations = [];
  for (const an of anims) {
    const F = an.tracks.find((t) => t) ? an.tracks.find((t) => t).length : 0;
    if (F === 0) continue;
    const fps = an.fps || 30;
    const times = new Float32Array(F);
    for (let i = 0; i < F; i++) times[i] = i / fps;
    const aTime = addAcc(addView(bytesOf(times)), 0, 5126, F, 'SCALAR', { min: [times[0]], max: [times[F - 1]] });
    const samplers = [], channels = [];
    an.tracks.forEach((frames, k) => {
      if (!frames) return;
      const { N, scale, jointBase } = per[k];
      const out = new Float32Array(N * F * 3);
      for (let f = 0; f < F; f++) {
        const fr = frames[f];
        for (let n = 0; n < N; n++) {
          const o = (n * F + f) * 3;
          out[o] = fr[n * 3] * scale; out[o + 1] = fr[n * 3 + 1] * scale; out[o + 2] = fr[n * 3 + 2] * scale;
        }
      }
      const view = addView(bytesOf(out));
      for (let n = 0; n < N; n++) {
        const a = addAcc(view, n * F * 12, 5126, F, 'VEC3');
        samplers.push({ input: aTime, output: a, interpolation: 'LINEAR' });
        channels.push({ sampler: samplers.length - 1, target: { node: jointBase + n, path: 'translation' } });
      }
    });
    animations.push({ name: an.name, samplers, channels });
  }

  const sceneName = opts.name || things[0].name;
  const json = {
    asset: { version: '2.0', generator: 'Wriggler ' + (opts.version || VERSION) },
    scene: 0,
    scenes: [{ name: sceneName, nodes: sceneNodes }],
    nodes: gnodes,
    skins,
    meshes,
    materials,
    accessors, bufferViews: views,
    buffers: [{ byteLength: 0 }],
  };
  if (animations.length) json.animations = animations;
  return packGLB(json, chunks, total);
}
