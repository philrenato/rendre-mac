// Rendre's exact .3dm path: one Brep in, its solve cut out. build.sh bundles this file with the
// Centina modules it imports into centina_exact.js, a classic script that defines `RendreExact`;
// the Mac runs it in JavaScriptCore and the web in a worker (and node, for the parity script), so
// both editions cut with the same code.
//
// A Brep reaches the cutter as a MIRROR: plain JSON of exactly what rhino3dm exposes of an
// ON_Brep (vertex locations, each edge's NURBS form, each face's surface NURBS form, orientation,
// loops with their trims by edge index and direction) plus openNURBS's own IsValid verdict and the
// file's model tolerance. The web builds it from rhino3dm objects (mirrorFromRhino); the Mac's
// COpenNURBS builds the same text from ON_Brep. `adapter` turns a mirror back into the duck-typed
// rhino3dm surface Centina's exchangeBodyFromRhinoBrep reads, so one reader makes the exchange
// body on both editions. A non-finite number is null in a mirror (JSON has no NaN) and NaN again
// in the adapter, where the exchange validator names it.
//
// A cut is refused whole, with a reason naming what failed: no Brep topology, a body the exchange
// validator rejects, a Brep openNURBS calls invalid, a trim whose edge lies off its face's surface
// (a trim outside the surface's domain shows here, since no pcurve is read), a tessellator refusal
// or a refused face. The caller falls back to the file's render mesh, or names the object.
//
// Output: triangle soup in the importers' convention, Y-up ((x, y, z) -> (x, z, -y)), file units,
// float32 positions and per-corner exact normals (9 floats per triangle each), plus the exchange
// body, the chord and angle it was cut at, and the tessellator's report.
import { exchangeBodyFromRhinoBrep } from 'centina/io3dm.mjs';
import { validateExchangeBody } from 'centina/kernel/exchange.mjs';
import { tessellateBrep } from 'centina/kernel/brepmesh.mjs';
import { solveTolerance, faceBounds, distanceToBox } from 'centina/kernel/exactbounds.mjs';
import { curvePoint } from 'centina/kernel/curve.mjs';
import { surfacePointAndPartials } from 'centina/kernel/surface.mjs';
import { refineClosestPointOnSurface } from 'centina/kernel/trim.mjs';

export const centina = __CENTINA__;
/** The `exact` record's version (the part key both editions write). */
export const recordVersion = 1;

const num = (x) => (typeof x === 'number' && Number.isFinite(x) ? x : null);
const N = (x) => (x === null ? NaN : x);
const firstLine = (s) => String(s || '').split('\n').map((l) => l.trim()).find((l) => l) || '';
const msg = (e) => String((e && e.message) || e);

// rhino3dm -> mirror (web)

function listOf(lst, f) { const out = []; for (let i = 0; i < lst.count; i++) out.push(f(lst.get(i), i)); return out; }
function free(o) { try { if (o && o.delete) o.delete(); } catch (_) { /* already freed */ } }

function mirrorCurve(nc) {
  if (!nc) return null;
  const k = listOf(nc.knots(), (x) => num(x));
  const cv = [];
  const pts = nc.points();
  for (let i = 0; i < pts.count; i++) { const p = pts.get(i); cv.push(num(p[0]), num(p[1]), num(p[2]), num(p[3])); }
  return { deg: nc.degree, k, cv };
}

function mirrorSurface(ns) {
  if (!ns) return null;
  const ku = listOf(ns.knotsU(), (x) => num(x)), kv = listOf(ns.knotsV(), (x) => num(x));
  const pts = ns.points();
  const nu = pts.countU, nv = pts.countV, cv = [];
  for (let i = 0; i < nu; i++) for (let j = 0; j < nv; j++) { const p = pts.get(i, j); cv.push(num(p[0]), num(p[1]), num(p[2]), num(p[3])); }
  return { ou: ns.orderU, ov: ns.orderV, ku, kv, nu, nv, cv };
}

/** A rhino3dm Brep as a mirror. `tol` is the file's model absolute tolerance. */
export function mirrorFromRhino(brep, tol) {
  const m = { tol: num(tol), valid: true, log: '', V: [], E: [], F: [] };
  try { const v = brep.isValidWithLog; m.valid = !!v[0]; if (!m.valid) m.log = firstLine(v[1]); } catch (_) { /* no verdict: trusted */ }
  const faces = brep.faces(), edges = brep.edges(), verts = brep.vertices();
  if (!faces || !edges || !verts) return { topology: false };
  m.V = listOf(verts, (v) => { const p = v.location; return [num(p[0]), num(p[1]), num(p[2])]; });
  m.E = listOf(edges, (e) => { let nc = null; try { nc = e.toNurbsCurve(); return mirrorCurve(nc); } catch (_) { return null; } finally { free(nc); } });
  for (let fi = 0; fi < faces.count; fi++) {
    const f = faces.get(fi);
    const loops = f.loops;
    if (!loops || typeof loops.count !== 'number') return { topology: false };
    let s = null, ns = null, srf = null;
    try { s = f.underlyingSurface(); ns = s.toNurbsSurface(); srf = mirrorSurface(ns); } catch (_) { srf = null; } finally { free(ns); free(s); }
    const L = listOf(loops, (l) => {
      const ctor = l.loopType && l.loopType.constructor ? l.loopType.constructor.name : '';
      return { type: ctor.replace('BrepLoopType_', '').toLowerCase(),
        T: listOf(l.trims, (t) => ({ e: t.edgeIndex, r: !!t.isReversed, a: t.startVertexIndex, b: t.endVertexIndex })) };
    });
    m.F.push({ rev: !!f.orientationIsReversed, s: srf, L });
  }
  return m;
}

/** What `kind` of geometry `read3dm` cuts, and its Brep form (null when it has none). */
export function brepFormOf(rhino, g) {
  if (!g) return null;
  if (rhino.Brep && g instanceof rhino.Brep) return { brep: g, own: false };
  if (rhino.Extrusion && g instanceof rhino.Extrusion) { const b = g.toBrep(true); return b ? { brep: b, own: true } : null; }
  if (rhino.Surface && g instanceof rhino.Surface) { const b = rhino.Brep.createFromSurface(g); return b ? { brep: b, own: true } : null; }
  return null;
}

/** Every object of a .3dm (bytes) the exact path cuts, by object index: [{ i, ...cut }]. Others are absent. */
export function read3dm(rhino, bytes, opts = {}) {
  const doc = rhino.File3dm.fromByteArray(bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes));
  if (!doc) throw new Error('not a readable 3DM');
  let tol = null;
  try { tol = doc.settings().modelAbsoluteTolerance; } catch (_) { tol = null; }
  const objs = doc.objects(), out = [];
  for (let i = 0; i < objs.count; i++) {
    const ob = objs.get(i);
    const g = ob.geometry();
    let form = null;
    try { form = brepFormOf(rhino, g); } catch (_) { form = null; }
    if (form) {
      let m = null;
      try { m = mirrorFromRhino(form.brep, tol); } catch (e) { m = null; }
      out.push(Object.assign({ i }, m ? cut(m, opts) : { ok: false, reason: 'unreadable Brep' }));
      if (form.own) free(form.brep);
    }
    free(g); free(ob);
  }
  free(doc);
  return out;
}

// mirror -> the rhino3dm surface exchangeBodyFromRhinoBrep reads

function list(arr, f) { return { count: arr.length, get: (i) => f(arr[i], i) }; }
function curveView(c) {
  return { degree: c.deg, knots: () => list(c.k, N),
    points: () => ({ count: c.cv.length / 4, get: (i) => [N(c.cv[4 * i]), N(c.cv[4 * i + 1]), N(c.cv[4 * i + 2]), N(c.cv[4 * i + 3])] }) };
}
function surfaceView(s) {
  return { orderU: s.ou, orderV: s.ov, knotsU: () => list(s.ku, N), knotsV: () => list(s.kv, N),
    points: () => ({ countU: s.nu, countV: s.nv, get: (i, j) => { const o = 4 * (i * s.nv + j); return [N(s.cv[o]), N(s.cv[o + 1]), N(s.cv[o + 2]), N(s.cv[o + 3])]; } }) };
}
function adapter(m) {
  return {
    vertices: () => list(m.V, (p) => ({ location: [N(p[0]), N(p[1]), N(p[2])] })),
    edges: () => list(m.E, (c) => ({ toNurbsCurve: () => (c ? curveView(c) : null) })),
    faces: () => list(m.F, (f) => ({
      orientationIsReversed: f.rev,
      underlyingSurface: () => ({ toNurbsSurface: () => (f.s ? surfaceView(f.s) : null) }),
      loops: list(f.L, (l) => ({ loopType: { constructor: { name: 'BrepLoopType_' + l.type } },
        trims: list(l.T, (t) => ({ edgeIndex: t.e, isReversed: t.r, startVertexIndex: t.a, endVertexIndex: t.b })) })),
    })),
  };
}

// The pcurves a mirror carries (the STEP/IGES reader writes OpenCascade's; rhino3dm exposes none) on the exchange
// body's trims. exchangeBodyFromRhinoBrep keeps each face's outer and inner loops that have trims, the outer first
// (a stable sort), and every trim of them in order, so the mirror's loops map onto the body's in that order.
function withPcurves(m, body) {
  m.F.forEach((f, fi) => {
    const F = body.faces[fi];
    if (!f || !F) return;
    const kept = f.L.filter((l) => l && (l.type === 'outer' || l.type === 'inner') && l.T.length);
    const order = [...kept.filter((l) => l.type === 'outer'), ...kept.filter((l) => l.type === 'inner')];
    order.forEach((l, li) => {
      const L = F.loops[li];
      if (!L || L.trims.length !== l.T.length) return;
      l.T.forEach((t, ti) => { if (t && t.pc) { L.trims[ti].curve = t.pc; L.trims[ti].domain = t.pd; if (t.sp) L.trims[ti].sameParameter = true; } });
    });
  });
}

// The farthest any trim's edge lies outside its face's exact box (the control net's box, which
// holds the whole surface by the convex-hull property), over three interior points per edge: a
// trim whose pcurve leaves the surface's domain has an edge that leaves the surface with it. A
// refusal names the face; a loose Rhino edge sits within its tolerance and passes (the limit is
// 1% of the body's diagonal, and never under 100 model tolerances).
function offSurface(body, tol) {
  const diag = solveTolerance(body).diagonal;
  const lim = Math.max(diag * 1e-2, 100 * (tol > 0 ? tol : 0));
  const boxes = faceBounds(body);
  let worst = 0, where = null;
  body.faces.forEach((f, fi) => {
    for (const l of f.loops) for (const t of l.trims) {
      if (t.singular) continue;
      const c = body.edges[t.edgeIndex] && body.edges[t.edgeIndex].curve;
      if (!c) continue;
      const t0 = c.knots[c.degree], t1 = c.knots[c.knots.length - 1 - c.degree];
      for (const q of [0.25, 0.5, 0.75]) {
        const d = distanceToBox(curvePoint(c, t0 + (t1 - t0) * q), boxes, 6 * fi);
        if (d > worst) { worst = d; where = { fi, ei: t.edgeIndex }; }
      }
    }
  });
  return worst > lim ? { face: where.fi, edge: where.ei, distance: worst, limit: lim } : null;
}

// FNV-1a over bytes (a word-wise FNV keeps a sign flip in bit 31 alone, so a part mirrored through an axis would
// hash equal to its twin).
function fnv(buf, h = 0x811c9dc5) {
  const b = new Uint8Array(buf.buffer, buf.byteOffset, buf.byteLength);
  for (let i = 0; i < b.length; i++) { h ^= b[i]; h = Math.imul(h, 0x01000193); }
  return h >>> 0;
}

/**
 * One mirror cut at the solve tolerance (Centina's solveTolerance: 1/2000 of the body's control-net
 * diagonal, 15 degrees). opts.chordScale multiplies the chord. Returns { ok: true, body, chord,
 * angle, triangles, positions (shared, float64, Z-up), pos, nrm (float32 soup, Y-up), hash,
 * nakedEdges, maxChord, maxAngleDeg } or { ok: false, reason }.
 */
export function cut(m, opts = {}) {
  const fail = (reason) => ({ ok: false, reason });
  if (!m || m.topology === false) return fail('this Brep exposes no topology');
  let r;
  try { r = exchangeBodyFromRhinoBrep(adapter(m), { tolerance: m.tol }); } catch (e) { return fail('unreadable Brep: ' + msg(e)); }
  if (!r.body) return fail(r.reason);
  const body = r.body;
  if (m.checker === 'OCCT') withPcurves(m, body);
  positiveZeros(body);
  const errs = validateExchangeBody(body);
  if (errs.length) return fail(errs[0]);
  if (!m.valid) return fail((m.checker === 'OCCT' ? 'OpenCascade' : 'openNURBS') + ' calls the Brep invalid' + (m.log ? ' (' + m.log + ')' : ''));
  let off;
  try { off = offSurface(body, m.tol); } catch (e) { return fail('a trim could not be measured: ' + msg(e)); }
  if (off) return fail(`face ${off.face}: edge ${off.edge} lies ${off.distance.toPrecision(3)} off the surface (limit ${off.limit.toPrecision(3)}); its trim is outside the surface's domain`);
  const sol = solveTolerance(body);
  const chord = sol.chord * (opts.chordScale > 0 ? opts.chordScale : 1), angle = sol.angle;
  let mesh;
  try { mesh = tess(body, { chord, angle, refit: opts.refit !== false }); } catch (e) { return fail(msg(e)); }
  const rep = mesh.report;
  if (rep.refusedFaces.length) return fail(`face ${rep.refusedFaces[0].face}: ${rep.refusedFaces[0].reason}`);
  const nT = mesh.triangles.length / 3;
  if (!nT) return fail('the cut has no triangles');
  const { pos, nrm, hash } = soup(mesh);
  const out = { ok: true, centina: centina.label, body, chord, angle, triangles: nT, positions: mesh.positions, pos, nrm, hash,
    nakedEdges: rep.nakedEdges, maxChord: rep.maxChord, maxAngleDeg: rep.maxAngleDeg };
  if (opts.keepMesh) out.mesh = mesh;
  return out;
}

// Every -0 in a body as +0: a file's JSON writes -0 as 0, and a cut from the body it reads back must be this one.
function positiveZeros(o) {
  if (Array.isArray(o)) { for (let i = 0; i < o.length; i++) { const v = o[i]; if (v === 0) o[i] = 0; else if (v && typeof v === 'object') positiveZeros(v); } return; }
  if (ArrayBuffer.isView(o)) { if (o instanceof Float64Array || o instanceof Float32Array) for (let i = 0; i < o.length; i++) if (o[i] === 0) o[i] = 0; return; }
  if (o && typeof o === 'object') for (const k in o) { const v = o[k]; if (v === 0) o[k] = 0; else if (v && typeof v === 'object') positiveZeros(v); }
}

// Centina's cut, with a face that refines for ever stopped early. Where a surface folds on itself its normals never
// settle: no split brings the angle down, and the cutter goes on to its cap of 2,000,000 vertices at any tolerance.
// A face that reaches the first cap is cut again with three times the vertices; when its worst angle has not come
// down it is such a face, and the small cut stands. A face that only needs many triangles gets them all.
const RUNAWAY_VERTICES = 40000;
function tess(body, opts) {
  const m = tessellateBrep(body, { ...opts, maxFaceVertices: RUNAWAY_VERTICES });
  const at = (r) => r.report.faces.flatMap((f, i) => (f.capped ? [i] : []));
  const hit = at(m);
  if (!hit.length) return m;
  const n = tessellateBrep(body, { ...opts, maxFaceVertices: 3 * RUNAWAY_VERTICES });
  if (!at(n).length) return n;
  const settles = at(n).some((f) => n.report.faces[f].maxAngleDeg < 0.8 * m.report.faces[f].maxAngleDeg);
  return settles ? tessellateBrep(body, opts) : m;
}

// A mesh as float32 soup, Y-up, with per-corner exact normals, and its FNV-1a hash.
function soup(mesh) {
  const nT = mesh.triangles.length / 3;
  const P = mesh.positions, VP = mesh.vertexPosition, VN = mesh.normals, T = mesh.triangles;
  const pos = new Float32Array(nT * 9), nrm = new Float32Array(nT * 9);
  for (let t = 0; t < nT; t++) for (let c = 0; c < 3; c++) {
    const v = T[3 * t + c], p = 3 * VP[v], o = 9 * t + 3 * c;
    pos[o] = P[p]; pos[o + 1] = P[p + 2]; pos[o + 2] = -P[p + 1];
    nrm[o] = VN[3 * v]; nrm[o + 1] = VN[3 * v + 2]; nrm[o + 2] = -VN[3 * v + 1];
  }
  return { pos, nrm, hash: ('00000000' + fnv(nrm, fnv(pos)).toString(16)).slice(-8) };
}

// The view cut. An exact part's mesh space is its record's frame applied to the body: mesh = s (x, z, -y) + t.
// A view is given in that space (the caller maps the camera through the part's placement): eye, focalPx (image
// height / (2 tan(fov/2)), or worldPerPx for orthographic), near (the nearest distance a face is taken at), and
// optionally frustum planes [a, b, c, d] (inside where a.m + d >= 0). A still passes its own height's focalPx.
// A similarity placement keeps px * d / focalPx right in any of these spaces.
const VIEW_ANGLE = 8, VIEW_ANGLE_GLASS = 4;

function toBody(frame, m) {
  const s = frame[0];
  const q0 = (m[0] - frame[1]) / s, q1 = (m[1] - frame[2]) / s, q2 = (m[2] - frame[3]) / s;
  return [q0, -q2, q1];
}

/**
 * Per face, the chord and angle a view asks of a body: px pixels at the face's nearest possible point (its exact
 * box, or its solve cut less the solve chord when the eye is near the box), the solve cut's chord as the floor and its angle off the frame; 8 degrees in the frame, 4 on glass.
 * opts: { px = 0.5, glass = false, scale = 1 (a budget's chord multiplier), current (the faceChord now drawn), key
 * (the record's hash: caches the solve cut a close face is measured against) }.
 * Returns { faceChord, faceAngle, inFrame, recut }: recut is false while every face's chord is within 2x of
 * `current` (the hysteresis), true without one.
 */
// Per body (by the caller's key), its solve cut's triangles grouped by face, Z-up: a face's surface lies within the
// solve chord of them, so the distance from the eye to them less that chord is where the face can be nearest. A
// face's exact box contains the eye whenever the eye is inside a curved face's hull, which no camera distance
// survives. Kept for the last 32 keys.
const solveFaces = new Map();
function facesOf(body, key) {
  if (key && solveFaces.has(key)) return solveFaces.get(key);
  const sol = solveTolerance(body);
  const mesh = tess(body, { chord: sol.chord, angle: sol.angle });
  const nF = body.faces.length, counts = new Uint32Array(nF);
  const nT = mesh.triangles.length / 3, TF = mesh.triangleFace, T = mesh.triangles, VP = mesh.vertexPosition, P = mesh.positions;
  for (let t = 0; t < nT; t++) counts[TF[t]]++;
  const faces = Array.from(counts, (c) => ({ tri: new Float64Array(9 * c), n: 0 }));
  for (let t = 0; t < nT; t++) {
    const F = faces[TF[t]];
    for (let c = 0; c < 3; c++) { const p = 3 * VP[T[3 * t + c]]; F.tri.set([P[p], P[p + 1], P[p + 2]], 9 * F.n + 3 * c); }
    F.n++;
  }
  const out = { faces, chord: sol.chord };
  if (key) {
    solveFaces.set(key, out);
    if (solveFaces.size > 32) solveFaces.delete(solveFaces.keys().next().value);
  }
  return out;
}

// Distance from p to triangle (a, b, c) (Ericson, Real-Time Collision Detection 5.1.5).
function pointTriangleDistance(p, T, o) {
  const ax = T[o], ay = T[o + 1], az = T[o + 2];
  const abx = T[o + 3] - ax, aby = T[o + 4] - ay, abz = T[o + 5] - az;
  const acx = T[o + 6] - ax, acy = T[o + 7] - ay, acz = T[o + 8] - az;
  const apx = p[0] - ax, apy = p[1] - ay, apz = p[2] - az;
  const d1 = abx * apx + aby * apy + abz * apz, d2 = acx * apx + acy * apy + acz * apz;
  let qx, qy, qz;
  const at = (v, w) => { qx = ax + v * abx + w * acx; qy = ay + v * aby + w * acy; qz = az + v * abz + w * acz; };
  if (d1 <= 0 && d2 <= 0) at(0, 0);
  else {
    const bpx = p[0] - T[o + 3], bpy = p[1] - T[o + 4], bpz = p[2] - T[o + 5];
    const d3 = abx * bpx + aby * bpy + abz * bpz, d4 = acx * bpx + acy * bpy + acz * bpz;
    const cpx = p[0] - T[o + 6], cpy = p[1] - T[o + 7], cpz = p[2] - T[o + 8];
    const d5 = abx * cpx + aby * cpy + abz * cpz, d6 = acx * cpx + acy * cpy + acz * cpz;
    const vc = d1 * d4 - d3 * d2, vb = d5 * d2 - d1 * d6, va = d3 * d6 - d5 * d4;
    if (d3 >= 0 && d4 <= d3) at(1, 0);
    else if (d6 >= 0 && d5 <= d6) at(0, 1);
    else if (vc <= 0 && d1 >= 0 && d3 <= 0) at(d1 / (d1 - d3), 0);
    else if (vb <= 0 && d2 >= 0 && d6 <= 0) at(0, d2 / (d2 - d6));
    else if (va <= 0 && d4 - d3 >= 0 && d5 - d6 >= 0) { const w = (d4 - d3) / ((d4 - d3) + (d5 - d6)); at(1 - w, w); }
    else { const den = 1 / (va + vb + vc); at(vb * den, vc * den); }
  }
  const dx = p[0] - qx, dy = p[1] - qy, dz = p[2] - qz;
  return Math.sqrt(dx * dx + dy * dy + dz * dz);
}

function faceDistance(eye, F, boxD) {
  let best = Infinity;
  for (let i = 0; i < F.n; i++) {
    const d = pointTriangleDistance(eye, F.tri, 9 * i);
    if (d < best) { best = d; if (best <= boxD) break; }
  }
  return best;
}

/**
 * A stored body cut again as its import cut it (one chord and angle for every face): the same triangles and hash
 * as the record's, so a saved part can carry its surfaces without its mesh. Returns { ok, pos, nrm, hash,
 * triangles } or { ok: false, reason }.
 */
export function solveCut(body, chord, angle) {
  let mesh;
  try { mesh = tess(body, { chord, angle }); } catch (e) { return { ok: false, reason: msg(e) }; }
  const nT = mesh.triangles.length / 3;
  if (!nT) return { ok: false, reason: 'the cut has no triangles' };
  const { pos, nrm, hash } = soup(mesh);
  return { ok: true, pos, nrm, hash, triangles: nT };
}

export function viewTolerances(body, view, opts = {}) {
  const px = opts.px > 0 ? opts.px : 0.5, k = opts.scale > 0 ? opts.scale : 1;
  const sol = solveTolerance(body), floor = sol.chord, s = view.frame[0];
  const eye = toBody(view.frame, view.eye), near = (view.near > 0 ? view.near : 0) / s;
  const planes = (view.frustum || []).map(([a, b, c, d]) =>
    [s * a, -s * c, s * b, a * view.frame[1] + b * view.frame[2] + c * view.frame[3] + d]);
  const B = faceBounds(body), nF = body.faces.length;
  const faceChord = new Float64Array(nF), faceAngle = new Float64Array(nF), outOfFrame = new Uint8Array(nF);
  const a = opts.glass ? VIEW_ANGLE_GLASS : VIEW_ANGLE;
  let inFrame = 0;
  for (let f = 0; f < nF; f++) {
    let out = false;
    for (const [pa, pb, pc, pd] of planes) {
      const o = 6 * f;
      const x = pa >= 0 ? B[o + 3] : B[o], y = pb >= 0 ? B[o + 4] : B[o + 1], z = pc >= 0 ? B[o + 5] : B[o + 2];
      if (pa * x + pb * y + pc * z + pd < 0) { out = true; break; }
    }
    if (out) { faceChord[f] = floor; faceAngle[f] = sol.angle; outOfFrame[f] = 1; continue; }
    inFrame++;
    let c;
    if (view.worldPerPx > 0) c = px * view.worldPerPx / s;
    else {
      let d = distanceToBox(eye, B, 6 * f);
      if (d < 4 * sol.chord) {
        const S = facesOf(body, opts.key);
        if (S.faces[f].n) d = Math.max(d, faceDistance(eye, S.faces[f], d) - S.chord);
      }
      if (d < near) d = near;
      c = px * d / view.focalPx;
    }
    c *= k;
    if (!(c > 0)) c = floor * 1e-6;
    faceChord[f] = c < floor ? c : floor;
    faceAngle[f] = a < sol.angle ? a : sol.angle;
  }
  let recut = !opts.current || opts.current.length !== nF;
  if (!recut) for (let f = 0; f < nF; f++) {
    const r = faceChord[f] / opts.current[f];
    if (r >= 2 || r <= 0.5) { recut = true; break; }
  }
  return { faceChord, faceAngle, outOfFrame, inFrame, recut };
}

/**
 * The view cut's bound as the camera sees it (gate nurbsview): the cut viewTolerances and cutAt make for `view`
 * (opts as viewTolerances', plus k, the budget scale, and samples), or the cut drawn now (opts.drawn: { faceChord,
 * faceAngle } as cutAt returned them), measured as measure() measures the solve cut,
 * each sample's distance to the surface divided by its own distance from the eye and times focalPx: projected
 * pixels. Faces out of the frame (cut at the floor) are not counted. Returns { worstPx, worstChord, samples,
 * triangles } or { ok: false, reason }.
 */
export function measureView(body, view, opts = {}) {
  const tol = viewTolerances(body, view, opts);
  const k = opts.k > 0 ? opts.k : 1, nF = body.faces.length, rk = Math.sqrt(k);
  let faceChord = new Float64Array(nF), faceAngle = new Float64Array(nF);
  if (opts.drawn) { faceChord = Float64Array.from(opts.drawn.faceChord); faceAngle = Float64Array.from(opts.drawn.faceAngle); }
  else for (let f = 0; f < nF; f++) { faceChord[f] = tol.faceChord[f] * k; const x = tol.faceAngle[f] * rk; faceAngle[f] = x < 60 ? x : 60; }
  let mesh;
  try { mesh = tess(body, { faceChord, faceAngle }); } catch (e) { return { ok: false, reason: msg(e) }; }
  const eye = toBody(view.frame, view.eye);
  const T = mesh.triangles, VP = mesh.vertexPosition, P = mesh.positions, UV = mesh.uvs, nT = T.length / 3;
  const stride = Math.max(1, Math.ceil(nT / (opts.samples || 20000)));
  const W = [[0.5, 0.5, 0], [0, 0.5, 0.5], [0.5, 0, 0.5], [1 / 3, 1 / 3, 1 / 3]];
  let worstPx = 0, worstChord = 0, samples = 0;
  for (let t = 0; t < nT; t += stride) {
    const fi = mesh.triangleFace[t];
    if (tol.outOfFrame[fi]) continue;
    const S = body.surfaces[body.faces[fi].surfaceIndex];
    for (const w of W) {
      const X = [0, 0, 0];
      let u = 0, v = 0;
      for (let c = 0; c < 3; c++) {
        const vi = T[3 * t + c], p = 3 * VP[vi];
        for (let a = 0; a < 3; a++) X[a] += w[c] * P[p + a];
        u += w[c] * UV[2 * vi]; v += w[c] * UV[2 * vi + 1];
      }
      const r = refineClosestPointOnSurface(S, X, u, v);
      const dx = X[0] - eye[0], dy = X[1] - eye[1], dz = X[2] - eye[2];
      const de = Math.sqrt(dx * dx + dy * dy + dz * dz);
      const px = view.worldPerPx > 0 ? r.distance * view.frame[0] / view.worldPerPx : r.distance * view.focalPx / Math.max(de, 1e-12);
      if (px > worstPx) worstPx = px;
      if (r.distance > worstChord) worstChord = r.distance;
      samples++;
    }
  }
  return { ok: true, worstPx, worstChord, samples, triangles: nT };
}

/**
 * A body cut at per-face tolerances (viewTolerances' output), with an optional budget scale k: chord x k,
 * angle x sqrt(k) (capped at 60). Returns { ok, triangles, pos, nrm (float32 soup, Y-up, file units), hash,
 * faceChord and faceAngle (as cut), nakedEdges, maxChord, maxAngleDeg } or { ok: false, reason }.
 */
export function cutAt(body, tol, k = 1) {
  const fail = (reason) => ({ ok: false, reason });
  const nF = body.faces.length;
  const faceChord = new Float64Array(nF), faceAngle = new Float64Array(nF), rk = Math.sqrt(k);
  for (let f = 0; f < nF; f++) {
    faceChord[f] = tol.faceChord[f] * k;
    const x = tol.faceAngle[f] * rk;
    faceAngle[f] = x < 60 ? x : 60;
  }
  let mesh;
  try { mesh = tess(body, { faceChord, faceAngle }); } catch (e) { return fail(msg(e)); }
  const rep = mesh.report;
  if (rep.refusedFaces.length) return fail(`face ${rep.refusedFaces[0].face}: ${rep.refusedFaces[0].reason}`);
  const nT = mesh.triangles.length / 3;
  if (!nT) return fail('the cut has no triangles');
  const { pos, nrm, hash } = soup(mesh);
  return { ok: true, triangles: nT, pos, nrm, hash, faceChord, faceAngle, nakedEdges: rep.nakedEdges, maxChord: rep.maxChord, maxAngleDeg: rep.maxAngleDeg };
}

/**
 * Several parts' view cuts held to a triangle budget. The rule: a refine may only make a part finer. No face is cut
 * coarser than the import's cut, or than what is drawn now where the camera asks for more than that; a part that
 * cannot be made finer inside its share keeps what is drawn ({ keep: true }).
 * items: [{ body, tol (viewTolerances' output), tris (drawn now), drawn (faceChord, faceAngle as cutAt returned them;
 * absent while the import's cut is drawn) }]. room: triangles left for these parts after everything else drawn.
 * The smallest ask is served first, each up to an even share of what is left, so one heavy part takes nothing from
 * the others. Counts come from real cuts, coarse to fine, so no trial is far over the share.
 * Returns { cuts, scale }: per item cutAt's result, { keep: true } or { ok: false, reason }; scale is the worst
 * chord in the frame against the one asked for (1 when every part fit).
 */
export function cutToFit(items, room) {
  const plans = items.map((it, at) => {
    const sol = solveTolerance(it.body), nF = it.body.faces.length, T = it.tol;
    const D = it.drawn && it.drawn.faceChord.length === nF ? it.drawn : null;
    const capC = new Float64Array(nF), capA = new Float64Array(nF);
    let top = 1, more = 1;
    for (let f = 0; f < nF; f++) {
      const c = D ? D.faceChord[f] : sol.chord, a = D ? D.faceAngle[f] : sol.angle;
      capC[f] = Math.max(T.faceChord[f], Math.min(c, sol.chord));
      capA[f] = Math.max(T.faceAngle[f], Math.min(a, sol.angle));
      const rc = capC[f] / T.faceChord[f], ra = capA[f] / T.faceAngle[f];
      top = Math.max(top, rc, ra * ra); more = Math.max(more, c / T.faceChord[f], (a / T.faceAngle[f]) ** 2);
    }
    return { it, at, capC, capA, top, ask: Math.max(1, it.tris) * more };
  }).sort((a, b) => a.ask - b.ask || a.at - b.at);
  const cuts = new Array(items.length);
  let left = Math.max(0, room), scale = 1;
  plans.forEach((p, i) => {
    const share = left / (plans.length - i), T = p.it.tol;
    const tolAt = (k) => ({ faceChord: T.faceChord.map((c, f) => Math.min(c * k, p.capC[f])), faceAngle: T.faceAngle.map((a, f) => Math.min(a * Math.sqrt(k), p.capA[f])) });
    const keep = () => { cuts[p.at] = { keep: true }; };
    // the import's cut, or one coarser than asked for, is already over: anything finer is too
    if (!p.it.drawn && p.it.tris > share) return keep();
    let k = 1, c = null;
    if (p.ask > share) {
      k = p.top; c = cutAt(p.it.body, tolAt(k));
      while (c.ok && k > 1 && c.triangles * 4 <= share) {
        const j = Math.max(1, k / 4), d = cutAt(p.it.body, tolAt(j));
        if (!d.ok || d.triangles > share) break;
        c = d; k = j;
      }
      if (c.ok && c.triangles > share) return keep();
      // the count falls about as 1/k: one more step to what the share has room for
      const fine = c.ok ? Math.max(1, k * c.triangles / (0.9 * share)) : k;
      if (fine < 0.8 * k) { const d = cutAt(p.it.body, tolAt(fine)); if (d.ok && d.triangles <= share) { c = d; k = fine; } }
      if (c.ok && k > 1) {
        const D = p.it.drawn, sol = solveTolerance(p.it.body);
        let finer = false, asked = 1;
        for (let f = 0; f < c.faceChord.length; f++) {
          if (T.outOfFrame && T.outOfFrame[f]) continue;
          if (c.faceChord[f] < 0.75 * (D ? D.faceChord[f] : sol.chord) || c.faceAngle[f] < 0.75 * (D ? D.faceAngle[f] : sol.angle)) finer = true;
          asked = Math.max(asked, c.faceChord[f] / T.faceChord[f]);
        }
        if (!finer) return keep();
        scale = Math.max(scale, asked);
      }
    } else c = cutAt(p.it.body, tolAt(1));
    cuts[p.at] = c;
    if (c.ok) left = Math.max(0, left - c.triangles);
  });
  return { cuts, scale };
}

/**
 * The chord and angle bound measured on a cut (the nurbs gates' G2): at the edge midpoints and the centroid of
 * every k-th triangle (k keeps the count near opts.samples, default 20000), the distance to the face's surface by
 * Gauss-Newton from the corners' interpolated (u, v), and the angle between the interpolated corner normal and the
 * exact normal at that interpolated (u, v) (where the tessellator bounds it; a degenerate point, a pole, is skipped). Returns { ok, chord, angle, tol, worstChord, worstAngle, samples } or the cut's refusal.
 */
export function measure(m, opts = {}) {
  const c = cut(m, Object.assign({}, opts, { keepMesh: true }));
  if (!c.ok) return c;
  const { body, mesh } = c;
  const nT = mesh.triangles.length / 3, stride = Math.max(1, Math.ceil(nT / (opts.samples || 20000)));
  const T = mesh.triangles, VP = mesh.vertexPosition, P = mesh.positions, VN = mesh.normals, UV = mesh.uvs;
  let worstChord = 0, worstAngle = 0, samples = 0;
  const W = [[0.5, 0.5, 0], [0, 0.5, 0.5], [0.5, 0, 0.5], [1 / 3, 1 / 3, 1 / 3]];
  for (let t = 0; t < nT; t += stride) {
    const F = body.faces[mesh.triangleFace[t]], S = body.surfaces[F.surfaceIndex], sg = F.reversed ? -1 : 1;
    const v = [T[3 * t], T[3 * t + 1], T[3 * t + 2]];
    for (const w of W) {
      const X = [0, 0, 0], N = [0, 0, 0];
      let u = 0, vv = 0;
      for (let k = 0; k < 3; k++) {
        const p = 3 * VP[v[k]];
        for (let a = 0; a < 3; a++) { X[a] += w[k] * P[p + a]; N[a] += w[k] * VN[3 * v[k] + a]; }
        u += w[k] * UV[2 * v[k]]; vv += w[k] * UV[2 * v[k] + 1];
      }
      const r = refineClosestPointOnSurface(S, X, u, vv);
      if (r.distance > worstChord) worstChord = r.distance;
      const { su, sv } = surfacePointAndPartials(S, u, vv);
      const e = [sg * (su[1] * sv[2] - su[2] * sv[1]), sg * (su[2] * sv[0] - su[0] * sv[2]), sg * (su[0] * sv[1] - su[1] * sv[0])];
      const el = Math.sqrt(e[0] * e[0] + e[1] * e[1] + e[2] * e[2]), nl = Math.sqrt(N[0] * N[0] + N[1] * N[1] + N[2] * N[2]);
      samples++;
      if (!(el > 0) || !(nl > 0)) continue;
      const cs = Math.max(-1, Math.min(1, (e[0] * N[0] + e[1] * N[1] + e[2] * N[2]) / (el * nl)));
      const deg = Math.acos(cs) * 180 / Math.PI;
      if (deg > worstAngle) worstAngle = deg;
    }
  }
  return { ok: true, chord: c.chord, angle: c.angle, tol: m.tol > 0 ? m.tol : 0, worstChord, worstAngle, samples, triangles: c.triangles };
}

/** measure() of a mirror given as JSON text. */
export function measureText(text, opts) {
  let m;
  try { m = JSON.parse(text); } catch (e) { return { ok: false, reason: 'unreadable Brep mirror: ' + msg(e) }; }
  return measure(m, opts || {});
}

/** cut() of a mirror given as JSON text (the Mac hands COpenNURBS's text over as is). */
export function cutText(text, opts) {
  let m;
  try { m = JSON.parse(text); } catch (e) { return { ok: false, reason: 'unreadable Brep mirror: ' + msg(e) }; }
  return cut(m, opts || {});
}
