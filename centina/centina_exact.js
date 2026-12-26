/* centina_exact.js — Rendre's exact .3dm cutter (centina/exact_entry.mjs), built by centina/build.sh.
   Centina (MIT, https://github.com/philrenato/centina) tess-c1 d9c86d2, commit d9c86d20a528b2d533a08c05070fe03cdc9acf08:
   io3dm.mjs, kernel/exchange.mjs, brepmesh.mjs, exactbounds.mjs, cdt2d.mjs, detmath.mjs and what they import.
   Do not edit: rebuild from a Centina checkout. */
var RendreExact = (() => {
  var __defProp = Object.defineProperty;
  var __getOwnPropDesc = Object.getOwnPropertyDescriptor;
  var __getOwnPropNames = Object.getOwnPropertyNames;
  var __hasOwnProp = Object.prototype.hasOwnProperty;
  var __export = (target, all) => {
    for (var name in all)
      __defProp(target, name, { get: all[name], enumerable: true });
  };
  var __copyProps = (to, from, except, desc) => {
    if (from && typeof from === "object" || typeof from === "function") {
      for (let key of __getOwnPropNames(from))
        if (!__hasOwnProp.call(to, key) && key !== except)
          __defProp(to, key, { get: () => from[key], enumerable: !(desc = __getOwnPropDesc(from, key)) || desc.enumerable });
    }
    return to;
  };
  var __toCommonJS = (mod) => __copyProps(__defProp({}, "__esModule", { value: true }), mod);

  // centina/exact_entry.mjs
  var exact_entry_exports = {};
  __export(exact_entry_exports, {
    brepFormOf: () => brepFormOf,
    centina: () => centina,
    cut: () => cut,
    cutAt: () => cutAt,
    cutText: () => cutText,
    cutToFit: () => cutToFit,
    measure: () => measure,
    measureText: () => measureText,
    measureView: () => measureView,
    mirrorFromRhino: () => mirrorFromRhino,
    read3dm: () => read3dm,
    recordVersion: () => recordVersion,
    solveCut: () => solveCut,
    viewTolerances: () => viewTolerances
  });

  // <define:__CENTINA__>
  var define_CENTINA_default = { commit: "d9c86d20a528b2d533a08c05070fe03cdc9acf08", label: "tess-c1 d9c86d2" };

  // ../../UnRest/centina/release/centina-tess-c1/io3dm.mjs
  function rhinoKnotsToOurs(reduced) {
    return [reduced[0], ...reduced, reduced[reduced.length - 1]];
  }
  function knotsClamped(knots, p) {
    const m = knots.length - 1;
    const span = Math.abs(knots[m] - knots[0]) || 1;
    const eps = 1e-12 * span;
    for (let i = 1; i <= p; i++) {
      if (Math.abs(knots[i] - knots[0]) > eps) return false;
      if (Math.abs(knots[m - i] - knots[m]) > eps) return false;
    }
    return true;
  }
  function insertKnotOnce(p, U, P, u) {
    const n = P.length - 1;
    let k = p;
    while (k + 1 < U.length - 1 && U[k + 1] <= u) k++;
    let s = 0;
    for (let i = 0; i < U.length; i++) if (U[i] === u) s++;
    const Q = [];
    for (let i = 0; i <= n + 1; i++) {
      if (i <= k - p) Q.push(P[i].slice());
      else if (i > k - s) Q.push(P[i - 1].slice());
      else {
        const a = (u - U[i]) / (U[i + p] - U[i]);
        Q.push(P[i].map((c, d) => a * c + (1 - a) * P[i - 1][d]));
      }
    }
    const V = [...U.slice(0, k + 1), u, ...U.slice(k + 1)];
    return { U: V, P: Q };
  }
  function multiplicity(U, u) {
    let s = 0;
    for (const x of U) if (x === u) s++;
    return s;
  }
  function clampHomogeneous(p, U, P) {
    const a = U[p], b = U[P.length];
    let cur = { U: U.slice(), P: P.map((x) => x.slice()) };
    while (multiplicity(cur.U, a) < p) cur = insertKnotOnce(p, cur.U, cur.P, a);
    while (multiplicity(cur.U, b) < p) cur = insertKnotOnce(p, cur.U, cur.P, b);
    const r = cur.U.indexOf(a);
    const t = cur.U.indexOf(b);
    return {
      U: [a, ...cur.U.slice(r, t + p), b],
      P: cur.P.slice(r - 1, t)
    };
  }
  var toH = ([x, y, z, w]) => [x * w, y * w, z * w, w];
  var fromH = ([X, Y, Z, W]) => [X / W, Y / W, Z / W, W];
  function clampCurveKnots(crv) {
    const { degree: p, knots, ctrlPts } = crv;
    if (knotsClamped(knots, p)) return crv;
    const c = clampHomogeneous(p, knots, ctrlPts.map(toH));
    return { degree: p, knots: c.U, ctrlPts: c.P.map(fromH) };
  }
  function clampSurfaceKnots(srf) {
    let { degU, degV, knotsU, knotsV, ctrlNet } = srf;
    if (!knotsClamped(knotsV, degV)) {
      let outV = null;
      ctrlNet = ctrlNet.map((row) => {
        const c = clampHomogeneous(degV, knotsV, row.map(toH));
        outV = c.U;
        return c.P.map(fromH);
      });
      knotsV = outV;
    }
    if (!knotsClamped(knotsU, degU)) {
      const nv = ctrlNet[0].length;
      const cols = [];
      let outU = null;
      for (let j = 0; j < nv; j++) {
        const c = clampHomogeneous(degU, knotsU, ctrlNet.map((row) => toH(row[j])));
        outU = c.U;
        cols.push(c.P.map(fromH));
      }
      ctrlNet = cols[0].map((_, i) => cols.map((col) => col[i]));
      knotsU = outU;
    }
    return { degU, degV, knotsU, knotsV, ctrlNet };
  }
  function curveFromRhino(rhinoCrv) {
    const degree = rhinoCrv.degree;
    const knotList = rhinoCrv.knots();
    const reduced = [];
    for (let i = 0; i < knotList.count; i++) reduced.push(knotList.get(i));
    const knots = rhinoKnotsToOurs(reduced);
    const ptList = rhinoCrv.points();
    const ctrlPts = [];
    for (let i = 0; i < ptList.count; i++) {
      const [X, Y, Z, W] = ptList.get(i);
      ctrlPts.push([X / W, Y / W, Z / W, W]);
    }
    return clampCurveKnots({ degree, knots, ctrlPts });
  }
  function surfaceFromRhino(rhinoSrf) {
    const degU = rhinoSrf.orderU - 1;
    const degV = rhinoSrf.orderV - 1;
    const knotsUList = rhinoSrf.knotsU();
    const redU = [];
    for (let i = 0; i < knotsUList.count; i++) redU.push(knotsUList.get(i));
    const knotsU = rhinoKnotsToOurs(redU);
    const knotsVList = rhinoSrf.knotsV();
    const redV = [];
    for (let i = 0; i < knotsVList.count; i++) redV.push(knotsVList.get(i));
    const knotsV = rhinoKnotsToOurs(redV);
    const ptList = rhinoSrf.points();
    const nu = ptList.countU;
    const nv = ptList.countV;
    const ctrlNet = [];
    for (let i = 0; i < nu; i++) {
      const row = [];
      for (let j = 0; j < nv; j++) {
        const [X, Y, Z, W] = ptList.get(i, j);
        row.push([X / W, Y / W, Z / W, W]);
      }
      ctrlNet.push(row);
    }
    return clampSurfaceKnots({ degU, degV, knotsU, knotsV, ctrlNet });
  }
  function exchangeBodyFromRhinoBrep(brep, opts = {}) {
    const tolerance = opts.tolerance ?? null;
    const faces = brep.faces(), edges = brep.edges(), verts = brep.vertices();
    if (!faces || !edges || !verts) return { body: null, reason: "this rhino3dm build exposes no Brep topology" };
    const vertices = [];
    for (let i = 0; i < verts.count; i++) {
      const p = verts.get(i).location;
      vertices.push([p[0], p[1], p[2]]);
    }
    const edgeOut = [];
    for (let i = 0; i < edges.count; i++) {
      const e = edges.get(i);
      const nc = e.toNurbsCurve();
      const curve = curveFromRhino(nc);
      const out = { curve, start: null, end: null };
      if (tolerance != null) out.tolerance = tolerance;
      edgeOut.push(out);
    }
    const surfaces = [], faceOut = [];
    for (let fi = 0; fi < faces.count; fi++) {
      const f = faces.get(fi);
      const ns = f.underlyingSurface().toNurbsSurface();
      if (!ns) return { body: null, reason: `face ${fi} has no NURBS form` };
      surfaces.push(surfaceFromRhino(ns));
      const loops = f.loops;
      if (!loops || typeof loops.count !== "number") return { body: null, reason: "this rhino3dm build exposes no trim loops" };
      const outLoops = [];
      for (let li = 0; li < loops.count; li++) {
        const loop = loops.get(li);
        const kindName = loop.loopType && loop.loopType.constructor ? loop.loopType.constructor.name : "";
        const kind = kindName.replace("BrepLoopType_", "").toLowerCase();
        if (kind !== "outer" && kind !== "inner") continue;
        const trims = [];
        for (let ti = 0; ti < loop.trims.count; ti++) {
          const t = loop.trims.get(ti);
          if (t.edgeIndex < 0 || t.edgeIndex >= edges.count) {
            trims.push({ singular: true, vertex: t.startVertexIndex, point: vertices[t.startVertexIndex], curve: null });
            continue;
          }
          const reversed = !!t.isReversed;
          const e = edgeOut[t.edgeIndex];
          if (!e.vertices) e.vertices = reversed ? [t.endVertexIndex, t.startVertexIndex] : [t.startVertexIndex, t.endVertexIndex];
          trims.push({ edgeIndex: t.edgeIndex, reversed, curve: null });
        }
        if (trims.length) outLoops.push({ loopType: kind, trims });
      }
      outLoops.sort((a, b) => (a.loopType === "outer" ? 0 : 1) - (b.loopType === "outer" ? 0 : 1));
      if (!outLoops.length || outLoops[0].loopType !== "outer") return { body: null, reason: `face ${fi} has no outer loop` };
      faceOut.push({ surfaceIndex: fi, reversed: !!f.orientationIsReversed, loops: outLoops });
    }
    for (const e of edgeOut) {
      if (!e.vertices) e.vertices = null;
      if (!e.vertices) {
        const c = e.curve, a = c.ctrlPts[0], b = c.ctrlPts[c.ctrlPts.length - 1];
        e.start = [a[0], a[1], a[2]];
        e.end = [b[0], b[1], b[2]];
        delete e.vertices;
      } else {
        delete e.start;
        delete e.end;
      }
    }
    return { body: { surfaces, vertices, edges: edgeOut, faces: faceOut } };
  }

  // ../../UnRest/centina/release/centina-tess-c1/kernel/exchange.mjs
  function isNum(x) {
    return typeof x === "number" && Number.isFinite(x);
  }
  function isPoint3(p) {
    return Array.isArray(p) && p.length === 3 && p.every(isNum);
  }
  function checkKnots(knots, count, degree, where, errs) {
    if (!Array.isArray(knots) || !knots.every(isNum)) {
      errs.push(`${where}: knots must be an array of finite numbers`);
      return;
    }
    if (knots.length !== count + degree + 1) {
      errs.push(`${where}: ${knots.length} knots for ${count} control points of degree ${degree} (expected ${count + degree + 1})`);
      return;
    }
    for (let i = 1; i < knots.length; i++) if (knots[i] < knots[i - 1]) {
      errs.push(`${where}: knots decrease at index ${i}`);
      return;
    }
    if (!(knots[knots.length - 1 - degree] > knots[degree])) errs.push(`${where}: the knot vector has an empty domain`);
  }
  function checkCurve(crv, where, errs, planar) {
    if (!crv || typeof crv !== "object") {
      errs.push(`${where}: expected a curve { degree, knots, ctrlPts }`);
      return;
    }
    if (!Number.isInteger(crv.degree) || crv.degree < 1) {
      errs.push(`${where}: degree must be an integer >= 1`);
      return;
    }
    if (!Array.isArray(crv.ctrlPts) || crv.ctrlPts.length < crv.degree + 1) {
      errs.push(`${where}: needs at least degree + 1 control points`);
      return;
    }
    for (let i = 0; i < crv.ctrlPts.length; i++) {
      const c = crv.ctrlPts[i];
      if (!Array.isArray(c) || c.length !== 4 || !c.every(isNum)) {
        errs.push(`${where}.ctrlPts[${i}]: expected [x, y, z, w] of finite numbers`);
        return;
      }
      if (!(c[3] > 0)) {
        errs.push(`${where}.ctrlPts[${i}]: weight must be positive`);
        return;
      }
      if (planar && c[2] !== 0) {
        errs.push(`${where}.ctrlPts[${i}]: a pcurve is [u, v, 0, w]`);
        return;
      }
    }
    checkKnots(crv.knots, crv.ctrlPts.length, crv.degree, `${where}.knots`, errs);
  }
  function checkDomain(dom, crv, where, errs) {
    if (dom == null) return;
    if (!Array.isArray(dom) || dom.length !== 2 || !dom.every(isNum) || !(dom[1] > dom[0])) {
      errs.push(`${where}: domain must be [t0, t1] with t1 > t0`);
      return;
    }
    if (crv && Array.isArray(crv.knots)) {
      const lo = crv.knots[crv.degree], hi = crv.knots[crv.knots.length - 1 - crv.degree];
      const eps = (hi - lo) * 1e-9;
      if (dom[0] < lo - eps || dom[1] > hi + eps) errs.push(`${where}: domain [${dom[0]}, ${dom[1]}] is outside the curve's [${lo}, ${hi}]`);
    }
  }
  function checkSurface(srf, where, errs) {
    if (!srf || typeof srf !== "object") {
      errs.push(`${where}: expected a surface { degU, degV, knotsU, knotsV, ctrlNet }`);
      return;
    }
    if (!Number.isInteger(srf.degU) || srf.degU < 1 || !Number.isInteger(srf.degV) || srf.degV < 1) {
      errs.push(`${where}: degU and degV must be integers >= 1`);
      return;
    }
    const net = srf.ctrlNet;
    if (!Array.isArray(net) || net.length < srf.degU + 1 || !Array.isArray(net[0]) || net[0].length < srf.degV + 1) {
      errs.push(`${where}: ctrlNet must be at least (degU+1) x (degV+1)`);
      return;
    }
    const nv = net[0].length;
    for (let i = 0; i < net.length; i++) {
      if (!Array.isArray(net[i]) || net[i].length !== nv) {
        errs.push(`${where}.ctrlNet[${i}]: rows must all have ${nv} points`);
        return;
      }
      for (let j = 0; j < nv; j++) {
        const c = net[i][j];
        if (!Array.isArray(c) || c.length !== 4 || !c.every(isNum)) {
          errs.push(`${where}.ctrlNet[${i}][${j}]: expected [x, y, z, w] of finite numbers`);
          return;
        }
        if (!(c[3] > 0)) {
          errs.push(`${where}.ctrlNet[${i}][${j}]: weight must be positive`);
          return;
        }
      }
    }
    checkKnots(srf.knotsU, net.length, srf.degU, `${where}.knotsU`, errs);
    checkKnots(srf.knotsV, nv, srf.degV, `${where}.knotsV`, errs);
  }
  function validateExchangeBody(body, where = "body") {
    const errs = [];
    if (!body || typeof body !== "object") return [`${where}: expected an object`];
    if (body.name != null && typeof body.name !== "string") errs.push(`${where}.name: must be a string`);
    if (body.layer != null && typeof body.layer !== "string") errs.push(`${where}.layer: must be a string`);
    if (body.color != null && !(Array.isArray(body.color) && body.color.length === 3 && body.color.every((c) => isNum(c) && c >= 0 && c <= 1))) errs.push(`${where}.color: must be [r, g, b] in 0..1`);
    if (!Array.isArray(body.surfaces)) errs.push(`${where}.surfaces: must be an array`);
    if (!Array.isArray(body.edges)) errs.push(`${where}.edges: must be an array`);
    if (!Array.isArray(body.faces) || !body.faces.length) errs.push(`${where}.faces: must be a non-empty array`);
    if (errs.length) return errs;
    const nVerts = body.vertices == null ? 0 : Array.isArray(body.vertices) ? body.vertices.length : -1;
    if (nVerts < 0) errs.push(`${where}.vertices: must be an array`);
    else if (body.vertices) body.vertices.forEach((p, i) => {
      if (!isPoint3(p)) errs.push(`${where}.vertices[${i}]: expected [x, y, z]`);
    });
    body.surfaces.forEach((s, i) => checkSurface(s, `${where}.surfaces[${i}]`, errs));
    body.edges.forEach((e, i) => {
      const w = `${where}.edges[${i}]`;
      if (!e || typeof e !== "object") {
        errs.push(`${w}: expected an object`);
        return;
      }
      if (e.curve != null) {
        checkCurve(e.curve, `${w}.curve`, errs, false);
        checkDomain(e.domain, e.curve, `${w}.domain`, errs);
      }
      if (e.vertices != null) {
        if (!Array.isArray(e.vertices) || e.vertices.length !== 2 || !e.vertices.every((k) => Number.isInteger(k) && k >= 0 && k < nVerts)) errs.push(`${w}.vertices: must be two indices into vertices`);
      } else if (!isPoint3(e.start) || !isPoint3(e.end)) errs.push(`${w}: needs start and end points, or vertices`);
      if (e.tolerance != null && !(isNum(e.tolerance) && e.tolerance >= 0)) errs.push(`${w}.tolerance: must be a non-negative number`);
    });
    const uses = new Array(body.edges.length).fill(0);
    const pcurveOn = new Array(body.edges.length).fill(false);
    body.faces.forEach((f, fi) => {
      const w = `${where}.faces[${fi}]`;
      if (!f || typeof f !== "object") {
        errs.push(`${w}: expected an object`);
        return;
      }
      if (!Number.isInteger(f.surfaceIndex) || f.surfaceIndex < 0 || f.surfaceIndex >= body.surfaces.length) errs.push(`${w}.surfaceIndex: not an index into surfaces`);
      if (f.reversed != null && typeof f.reversed !== "boolean") errs.push(`${w}.reversed: must be a boolean`);
      if (!Array.isArray(f.loops) || !f.loops.length) {
        errs.push(`${w}.loops: a face needs at least its outer loop`);
        return;
      }
      f.loops.forEach((l, li) => {
        const wl = `${w}.loops[${li}]`;
        if (!l || l.loopType !== "outer" && l.loopType !== "inner") {
          errs.push(`${wl}.loopType: must be 'outer' or 'inner'`);
          return;
        }
        if (li === 0 !== (l.loopType === "outer")) errs.push(`${wl}: the outer loop must come first and be the only one`);
        if (!Array.isArray(l.trims) || !l.trims.length) {
          errs.push(`${wl}.trims: a loop needs at least one trim`);
          return;
        }
        let real = 0;
        l.trims.forEach((t, ti) => {
          const wt = `${wl}.trims[${ti}]`;
          if (!t || typeof t !== "object") {
            errs.push(`${wt}: expected an object`);
            return;
          }
          if (t.curve != null) {
            checkCurve(t.curve, `${wt}.curve`, errs, true);
            checkDomain(t.domain, t.curve, `${wt}.domain`, errs);
          }
          if (t.sameParameter != null && typeof t.sameParameter !== "boolean") errs.push(`${wt}.sameParameter: must be a boolean`);
          if (t.singular) {
            if (!isPoint3(t.point) && !(Number.isInteger(t.vertex) && t.vertex >= 0 && t.vertex < nVerts)) errs.push(`${wt}: a singular trim needs its point or vertex`);
            return;
          }
          real++;
          if (!Number.isInteger(t.edgeIndex) || t.edgeIndex < 0 || t.edgeIndex >= body.edges.length) {
            errs.push(`${wt}.edgeIndex: not an index into edges`);
            return;
          }
          if (typeof t.reversed !== "boolean") errs.push(`${wt}.reversed: must be a boolean`);
          uses[t.edgeIndex]++;
          if (t.curve) pcurveOn[t.edgeIndex] = true;
        });
        if (!real) errs.push(`${wl}: a loop of singular trims only bounds nothing`);
      });
    });
    uses.forEach((n, i) => {
      if (n > 2) errs.push(`${where}.edges[${i}]: used by ${n} trims; a manifold edge has at most 2`);
      const e = body.edges[i];
      if (e && e.curve == null && n > 0 && !pcurveOn[i]) errs.push(`${where}.edges[${i}]: has no 3-D curve and no trim with a pcurve, so it has no geometry`);
    });
    return errs;
  }

  // ../../UnRest/centina/release/centina-tess-c1/kernel/basis.mjs
  var scratchP = -1;
  var sLeft;
  var sRight;
  var sNdu;
  var sA;
  function ensureScratch(p) {
    if (p <= scratchP) return;
    scratchP = p;
    sLeft = new Float64Array(p + 1);
    sRight = new Float64Array(p + 1);
    sNdu = new Float64Array((p + 1) * (p + 1));
    sA = new Float64Array(2 * (p + 1));
  }
  function findSpan(n, p, u, U) {
    if (u >= U[n + 1]) return n;
    if (u <= U[p]) return p;
    let low = p, high = n + 1;
    let mid = Math.floor((low + high) / 2);
    while (u < U[mid] || u >= U[mid + 1]) {
      if (u < U[mid]) high = mid;
      else low = mid;
      mid = Math.floor((low + high) / 2);
    }
    return mid;
  }
  function basisFunsInto(i, u, p, U, out) {
    ensureScratch(p);
    const left = sLeft, right = sRight;
    out[0] = 1;
    for (let j = 1; j <= p; j++) {
      left[j] = u - U[i + 1 - j];
      right[j] = U[i + j] - u;
      let saved = 0;
      for (let r = 0; r < j; r++) {
        const temp = out[r] / (right[r + 1] + left[j - r]);
        out[r] = saved + right[r + 1] * temp;
        saved = left[j - r] * temp;
      }
      out[j] = saved;
    }
    return out;
  }
  function basisFuns(i, u, p, U) {
    return basisFunsInto(i, u, p, U, new Array(p + 1).fill(0));
  }
  function dersBasisFunsInto(i, u, p, n, U, out) {
    ensureScratch(p);
    const left = sLeft, right = sRight, ndu = sNdu, a = sA;
    const w = p + 1;
    ndu[0] = 1;
    for (let j = 1; j <= p; j++) {
      left[j] = u - U[i + 1 - j];
      right[j] = U[i + j] - u;
      let saved = 0;
      for (let r = 0; r < j; r++) {
        ndu[j * w + r] = right[r + 1] + left[j - r];
        const temp = ndu[r * w + (j - 1)] / ndu[j * w + r];
        ndu[r * w + j] = saved + right[r + 1] * temp;
        saved = left[j - r] * temp;
      }
      ndu[j * w + j] = saved;
    }
    const row0 = out[0];
    for (let j = 0; j <= p; j++) row0[j] = ndu[j * w + p];
    for (let r = 0; r <= p; r++) {
      let s1 = 0, s2 = w;
      a[0] = 1;
      for (let k = 1; k <= n; k++) {
        let d = 0;
        const rk = r - k, pk = p - k;
        if (r >= k) {
          a[s2] = a[s1] / ndu[(pk + 1) * w + rk];
          d = a[s2] * ndu[rk * w + pk];
        }
        const j1 = rk >= -1 ? 1 : -rk;
        const j2 = r - 1 <= pk ? k - 1 : p - r;
        for (let j = j1; j <= j2; j++) {
          a[s2 + j] = (a[s1 + j] - a[s1 + j - 1]) / ndu[(pk + 1) * w + (rk + j)];
          d += a[s2 + j] * ndu[(rk + j) * w + pk];
        }
        if (r <= pk) {
          a[s2 + k] = -a[s1 + k - 1] / ndu[(pk + 1) * w + r];
          d += a[s2 + k] * ndu[r * w + pk];
        }
        out[k][r] = d;
        const tmp = s1;
        s1 = s2;
        s2 = tmp;
      }
    }
    let f = p;
    for (let k = 1; k <= n; k++) {
      const row = out[k];
      for (let j = 0; j <= p; j++) row[j] *= f;
      f *= p - k;
    }
    return out;
  }
  function dersBasisFuns(i, u, p, n, U) {
    const out = new Array(n + 1);
    for (let k = 0; k <= n; k++) out[k] = new Array(p + 1).fill(0);
    return dersBasisFunsInto(i, u, p, n, U, out);
  }

  // ../../UnRest/centina/release/centina-tess-c1/kernel/detmath.mjs
  var DET_PI = 3.141592653589793;
  var DET_HALF_PI = 1.5707963267948966;
  var DEG = DET_PI / 180;
  function detLength3(x, y, z) {
    return Math.sqrt(x * x + y * y + z * z);
  }
  var COS_C = [
    -1 / 2,
    1 / 24,
    -1 / 720,
    1 / 40320,
    -1 / 3628800,
    1 / 479001600,
    -1 / 87178291200,
    1 / 20922789888e3,
    -1 / 6402373705728e3,
    1 / 243290200817664e4,
    -1 / 11240007277776077e5,
    1 / 6204484017332394e8
  ];
  var SIN_C = [
    -1 / 6,
    1 / 120,
    -1 / 5040,
    1 / 362880,
    -1 / 39916800,
    1 / 6227020800,
    -1 / 1307674368e3,
    1 / 355687428096e3,
    -1 / 121645100408832e3,
    1 / 5109094217170944e4,
    -1 / 2585201673888498e7,
    1 / 15511210043330986e9
  ];
  function cosSeries(x) {
    const x2 = x * x;
    let s = 0;
    for (let k = COS_C.length - 1; k >= 0; k--) s = COS_C[k] + x2 * s;
    return 1 + x2 * s;
  }
  function detCos(x) {
    if (!Number.isFinite(x)) return NaN;
    const a = x < 0 ? -x : x;
    if (a > DET_PI + 1e-12) throw new Error(`detCos: ${x} is outside [-pi, pi]`);
    return a <= DET_HALF_PI ? cosSeries(a) : -cosSeries(DET_PI - a);
  }
  function detCosDeg(deg) {
    return detCos(deg * DEG);
  }
  function detAtan(x) {
    if (Number.isNaN(x)) return NaN;
    if (x === Infinity) return DET_HALF_PI;
    if (x === -Infinity) return -DET_HALF_PI;
    const neg = x < 0;
    let a = neg ? -x : x;
    let base = 0;
    let sign = 1;
    if (a > 1) {
      a = 1 / a;
      base = DET_HALF_PI;
      sign = -1;
    }
    a = a / (1 + Math.sqrt(1 + a * a));
    a = a / (1 + Math.sqrt(1 + a * a));
    const a2 = a * a;
    let s = 0;
    for (let k = 25; k >= 1; k--) s = (k % 2 ? -1 : 1) / (2 * k + 1) + a2 * s;
    const r = 4 * (a + a * a2 * s);
    const out = base + sign * r;
    return neg ? -out : out;
  }
  function detAtan2(y, x) {
    if (Number.isNaN(x) || Number.isNaN(y)) return NaN;
    if (x > 0) return detAtan(y / x);
    if (x < 0) return y >= 0 ? detAtan(y / x) + DET_PI : detAtan(y / x) - DET_PI;
    if (y > 0) return DET_HALF_PI;
    if (y < 0) return -DET_HALF_PI;
    return 0;
  }
  function detAngleBetween(a, b) {
    const la = detLength3(a[0], a[1], a[2]);
    const lb = detLength3(b[0], b[1], b[2]);
    if (!(la > 0) || !(lb > 0)) return 0;
    const ux = a[0] * lb, uy = a[1] * lb, uz = a[2] * lb;
    const vx = b[0] * la, vy = b[1] * la, vz = b[2] * la;
    const d = detLength3(ux - vx, uy - vy, uz - vz);
    const s = detLength3(ux + vx, uy + vy, uz + vz);
    return 2 * detAtan2(d, s);
  }
  function detDegrees(rad) {
    return rad / DEG;
  }

  // ../../UnRest/centina/release/centina-tess-c1/kernel/cdt2d.mjs
  var EPS = 11102230246251565e-32;
  var CCW_ERR_A = (3 + 16 * EPS) * EPS;
  var SPLITTER = 134217729;
  function twoProduct(a, b, out, k) {
    const x = a * b;
    let c = SPLITTER * a;
    const ahi = c - (c - a), alo = a - ahi;
    c = SPLITTER * b;
    const bhi = c - (c - b), blo = b - bhi;
    out[k] = alo * blo - (x - ahi * bhi - alo * bhi - ahi * blo);
    out[k + 1] = x;
  }
  function growExpansion(e, n, b) {
    let q = b;
    for (let i = 0; i < n; i++) {
      const x = q + e[i];
      const bv = x - q, av = x - bv;
      e[i] = q - av + (e[i] - bv);
      q = x;
    }
    e[n] = q;
    return n + 1;
  }
  var prodScratch = new Float64Array(12);
  var expScratch = new Float64Array(13);
  function orientExactSign(ax, ay, bx, by, cx, cy) {
    const p = prodScratch;
    twoProduct(ax, by, p, 0);
    twoProduct(-ay, bx, p, 2);
    twoProduct(bx, cy, p, 4);
    twoProduct(-by, cx, p, 6);
    twoProduct(cx, ay, p, 8);
    twoProduct(-cy, ax, p, 10);
    let n = 0;
    for (let i = 0; i < 12; i++) n = growExpansion(expScratch, n, p[i]);
    for (let i = n - 1; i >= 0; i--) if (expScratch[i] !== 0) return expScratch[i] > 0 ? 1 : -1;
    return 0;
  }
  function orient2dSign(ax, ay, bx, by, cx, cy) {
    const l = (ax - cx) * (by - cy), r = (ay - cy) * (bx - cx);
    const det = l - r;
    const sum = (l < 0 ? -l : l) + (r < 0 ? -r : r);
    const bound = CCW_ERR_A * sum;
    if (det > bound) return 1;
    if (-det > bound) return -1;
    if (sum === 0) return 0;
    return orientExactSign(ax, ay, bx, by, cx, cy);
  }
  var CDT2D = class {
    constructor(capacity = 64) {
      this.nv = 0;
      this.nt = 0;
      this.X = new Float64Array(capacity);
      this.Y = new Float64Array(capacity);
      this.VT = new Int32Array(capacity);
      const tc = capacity * 2 + 8;
      this.V = new Int32Array(tc * 3);
      this.N = new Int32Array(tc * 3);
      this.C = new Uint8Array(tc * 3);
      this.inside = new Uint8Array(tc);
      this.touched = [];
      this.flipBudget = 0;
    }
    growV(n) {
      if (n <= this.X.length) return;
      let cap = this.X.length * 2;
      while (cap < n) cap *= 2;
      const X = new Float64Array(cap);
      X.set(this.X);
      this.X = X;
      const Y = new Float64Array(cap);
      Y.set(this.Y);
      this.Y = Y;
      const VT = new Int32Array(cap);
      VT.set(this.VT);
      this.VT = VT;
    }
    growT(n) {
      if (n * 3 <= this.V.length) return;
      let cap = this.V.length / 3 * 2;
      while (cap < n) cap *= 2;
      const V = new Int32Array(cap * 3);
      V.set(this.V);
      this.V = V;
      const N2 = new Int32Array(cap * 3);
      N2.set(this.N);
      this.N = N2;
      const C = new Uint8Array(cap * 3);
      C.set(this.C);
      this.C = C;
      const I = new Uint8Array(cap);
      I.set(this.inside);
      this.inside = I;
    }
    addVertex(x, y) {
      this.growV(this.nv + 1);
      this.X[this.nv] = x;
      this.Y[this.nv] = y;
      this.VT[this.nv] = -1;
      return this.nv++;
    }
    newTri() {
      this.growT(this.nt + 1);
      return this.nt++;
    }
    setTri(t, a, b, c, nab, nbc, nca, cab, cbc, cca, ins) {
      const k = 3 * t, V = this.V, N2 = this.N, C = this.C;
      V[k] = a;
      V[k + 1] = b;
      V[k + 2] = c;
      N2[k] = nab;
      N2[k + 1] = nbc;
      N2[k + 2] = nca;
      C[k] = cab;
      C[k + 1] = cbc;
      C[k + 2] = cca;
      this.inside[t] = ins;
      this.VT[a] = t;
      this.VT[b] = t;
      this.VT[c] = t;
      this.touched.push(t);
    }
    // Points neighbor `n`'s edge that pointed at `from` at `to` instead.
    relink(n, from, to) {
      if (n < 0) return;
      const k = 3 * n, N2 = this.N;
      if (N2[k] === from) N2[k] = to;
      else if (N2[k + 1] === from) N2[k + 1] = to;
      else if (N2[k + 2] === from) N2[k + 2] = to;
    }
    orient(a, b, c) {
      const X = this.X, Y = this.Y;
      return orient2dSign(X[a], Y[a], X[b], Y[b], X[c], Y[c]);
    }
    // > 0 when d lies strictly inside the circumcircle of counterclockwise
    // (a, b, c), by more than the relative dead band.
    inCircle(a, b, c, d) {
      const X = this.X, Y = this.Y;
      const adx = X[a] - X[d], ady = Y[a] - Y[d];
      const bdx = X[b] - X[d], bdy = Y[b] - Y[d];
      const cdx = X[c] - X[d], cdy = Y[c] - Y[d];
      const al = adx * adx + ady * ady, bl = bdx * bdx + bdy * bdy, cl = cdx * cdx + cdy * cdy;
      const t1 = bdx * cdy - cdx * bdy, t2 = cdx * ady - adx * cdy, t3 = adx * bdy - bdx * ady;
      const det = al * t1 + bl * t2 + cl * t3;
      const perm = al * (Math.abs(bdx * cdy) + Math.abs(cdx * bdy)) + bl * (Math.abs(cdx * ady) + Math.abs(adx * cdy)) + cl * (Math.abs(adx * bdy) + Math.abs(bdx * ady));
      return det > perm * 1e-12 ? 1 : 0;
    }
    /** Starts a triangulation covering the box [x0,x1] x [y0,y1] with a wide
        margin: four hull vertices (ids 0..3) and two triangles. */
    initBox(x0, y0, x1, y1) {
      const w = Math.max(x1 - x0, y1 - y0, 1e-300);
      const m = w * 16;
      const a = this.addVertex(x0 - m, y0 - m), b = this.addVertex(x1 + m, y0 - m);
      const c = this.addVertex(x1 + m, y1 + m), d = this.addVertex(x0 - m, y1 + m);
      const t0 = this.newTri(), t1 = this.newTri();
      this.setTri(t0, a, b, c, -1, -1, t1, 0, 0, 0, 0);
      this.setTri(t1, a, c, d, t0, -1, -1, 0, 0, 0, 0);
      this.lastTri = t0;
    }
    /** Inserts a point during the build phase, locating it by walking.
        Returns its vertex id, or an existing id when it coincides exactly. */
    insertPoint(x, y) {
      const X = this.X, Y = this.Y, V = this.V, N2 = this.N;
      let t = this.lastTri;
      if (!(t >= 0 && t < this.nt)) t = 0;
      let steps = 0;
      const limit = 4 * this.nt + 64;
      for (; ; ) {
        if (++steps > limit) throw new Error("CDT2D.insertPoint: the walk did not terminate");
        const k2 = 3 * t;
        let moved = false;
        const r = steps % 3;
        for (let e = 0; e < 3; e++) {
          const i = (e + r) % 3;
          const a = V[k2 + i], b = V[k2 + (i + 1) % 3];
          if (orient2dSign(X[a], Y[a], X[b], Y[b], x, y) < 0) {
            const n = N2[k2 + i];
            if (n < 0) throw new Error("CDT2D.insertPoint: point outside the hull");
            t = n;
            moved = true;
            break;
          }
        }
        if (!moved) break;
      }
      const k = 3 * t;
      let zeros = 0, onEdge = -1;
      for (let i = 0; i < 3; i++) {
        const a = V[k + i], b = V[k + (i + 1) % 3];
        if (orient2dSign(X[a], Y[a], X[b], Y[b], x, y) === 0) {
          zeros++;
          onEdge = i;
        }
      }
      for (let i = 0; i < 3; i++) {
        const a = V[k + i];
        if (X[a] === x && Y[a] === y) return a;
      }
      const p = this.addVertex(x, y);
      if (zeros === 0) this.splitTriangle(t, p);
      else this.splitEdge(t, onEdge, p);
      this.lastTri = this.VT[p];
      return p;
    }
    /** The triangle holding (x, y), by a walk from the last insertion that
        ignores constraints; { t, edge } as locateFrom. */
    locate(x, y) {
      const X = this.X, Y = this.Y, V = this.V, N2 = this.N;
      let t = this.lastTri >= 0 && this.lastTri < this.nt ? this.lastTri : 0;
      const limit = 4 * this.nt + 64;
      for (let steps = 1; steps <= limit; steps++) {
        const k = 3 * t;
        let moved = false, zeroEdge = -1, zeros = 0;
        const r = steps % 3;
        for (let e = 0; e < 3; e++) {
          const i = (e + r) % 3;
          const a = V[k + i], b = V[k + (i + 1) % 3];
          const o = orient2dSign(X[a], Y[a], X[b], Y[b], x, y);
          if (o < 0) {
            if (N2[k + i] < 0) return null;
            t = N2[k + i];
            moved = true;
            break;
          }
          if (o === 0) {
            zeros++;
            zeroEdge = i;
          }
        }
        if (!moved) return { t, edge: zeros === 1 ? zeroEdge : -1, onVertex: zeros > 1 };
      }
      return null;
    }
    /** Walks from triangle t toward (x, y) without crossing a constrained
        edge. Returns { t, edge } (edge -1 when strictly inside, else the edge
        the point lies on), or null when a constrained edge is in the way. */
    locateFrom(t, x, y) {
      const X = this.X, Y = this.Y, V = this.V, N2 = this.N, C = this.C;
      const limit = 4 * this.nt + 64;
      for (let steps = 1; ; steps++) {
        if (steps > limit) return null;
        const k = 3 * t;
        let moved = false, zeroEdge = -1, zeros = 0;
        const r = steps % 3;
        for (let e = 0; e < 3; e++) {
          const i = (e + r) % 3;
          const a = V[k + i], b = V[k + (i + 1) % 3];
          const o = orient2dSign(X[a], Y[a], X[b], Y[b], x, y);
          if (o < 0) {
            if (C[k + i] || N2[k + i] < 0) return null;
            t = N2[k + i];
            moved = true;
            break;
          }
          if (o === 0) {
            zeros++;
            zeroEdge = i;
          }
        }
        if (moved) continue;
        if (zeros > 1) return null;
        return { t, edge: zeros ? zeroEdge : -1 };
      }
    }
    /** Splits triangle t at new vertex p (inside it), then legalizes. */
    splitTriangle(t, p) {
      const k = 3 * t, V = this.V, N2 = this.N, C = this.C;
      const a = V[k], b = V[k + 1], c = V[k + 2];
      const nab = N2[k], nbc = N2[k + 1], nca = N2[k + 2];
      const cab = C[k], cbc = C[k + 1], cca = C[k + 2];
      const ins = this.inside[t];
      const t1 = this.newTri(), t2 = this.newTri();
      this.setTri(t, a, b, p, nab, t1, t2, cab, 0, 0, ins);
      this.setTri(t1, b, c, p, nbc, t2, t, cbc, 0, 0, ins);
      this.setTri(t2, c, a, p, nca, t, t1, cca, 0, 0, ins);
      this.relink(nbc, t, t1);
      this.relink(nca, t, t2);
      this.VT[p] = t;
      this.legalize([t, 0, t1, 0, t2, 0]);
    }
    /** Splits edge `i` of triangle t at new vertex p (on it), then legalizes.
        A constrained edge stays constrained on both halves. */
    splitEdge(t, i, p) {
      const V = this.V, N2 = this.N, C = this.C;
      const k = 3 * t;
      const a = V[k + i], b = V[k + (i + 1) % 3], c = V[k + (i + 2) % 3];
      const nbc = N2[k + (i + 1) % 3], nca = N2[k + (i + 2) % 3];
      const cbc = C[k + (i + 1) % 3], cca = C[k + (i + 2) % 3];
      const ce = C[k + i];
      const t2 = N2[k + i];
      const ins = this.inside[t];
      const t3 = this.newTri();
      if (t2 < 0) {
        this.setTri(t, p, b, c, -1, nbc, t3, ce, cbc, 0, ins);
        this.setTri(t3, a, p, c, -1, t, nca, ce, 0, cca, ins);
        this.relink(nca, t, t3);
        this.VT[p] = t;
        this.legalize([t, 1, t3, 2]);
        return;
      }
      const k2 = 3 * t2;
      let j = 0;
      while (N2[k2 + j] !== t) j++;
      const d = V[k2 + (j + 2) % 3];
      const nad = N2[k2 + (j + 1) % 3], ndb = N2[k2 + (j + 2) % 3];
      const cad = C[k2 + (j + 1) % 3], cdb = C[k2 + (j + 2) % 3];
      const ins2 = this.inside[t2];
      const t4 = this.newTri();
      this.setTri(t, p, b, c, t4, nbc, t3, ce, cbc, 0, ins);
      this.setTri(t3, a, p, c, t2, t, nca, ce, 0, cca, ins);
      this.setTri(t2, p, a, d, t3, nad, t4, ce, cad, 0, ins2);
      this.setTri(t4, b, p, d, t, t2, ndb, ce, 0, cdb, ins2);
      this.relink(nca, t, t3);
      this.relink(ndb, t2, t4);
      this.VT[p] = t;
      this.legalize([t, 1, t3, 2, t2, 1, t4, 2]);
    }
    // Flips edge i of triangle t (shared with its neighbor) to the other
    // diagonal of the quad. Returns false when the quad is not strictly convex.
    flip(t, i) {
      const V = this.V, N2 = this.N, C = this.C;
      const k = 3 * t;
      const t2 = N2[k + i];
      if (t2 < 0) return false;
      const a = V[k + i], b = V[k + (i + 1) % 3], c = V[k + (i + 2) % 3];
      const k2 = 3 * t2;
      let j = 0;
      while (N2[k2 + j] !== t) j++;
      const d = V[k2 + (j + 2) % 3];
      if (this.orient(c, a, d) <= 0 || this.orient(d, b, c) <= 0) return false;
      const nbc = N2[k + (i + 1) % 3], nca = N2[k + (i + 2) % 3];
      const cbc = C[k + (i + 1) % 3], cca = C[k + (i + 2) % 3];
      const nad = N2[k2 + (j + 1) % 3], ndb = N2[k2 + (j + 2) % 3];
      const cad = C[k2 + (j + 1) % 3], cdb = C[k2 + (j + 2) % 3];
      const ins = this.inside[t], ins2 = this.inside[t2];
      this.setTri(t, c, a, d, nca, nad, t2, cca, cad, 0, ins);
      this.setTri(t2, d, b, c, ndb, nbc, t, cdb, cbc, 0, ins2);
      this.relink(nad, t2, t);
      this.relink(nbc, t, t2);
      return true;
    }
    // Lawson's legalization from a stack of (triangle, edge) pairs: an edge
    // whose opposite vertex lies inside the circumcircle is flipped, and the
    // four outer edges of the new pair are checked in turn.
    legalize(stack) {
      const V = this.V, N2 = this.N, C = this.C;
      while (stack.length) {
        const i = stack.pop(), t = stack.pop();
        const k = 3 * t;
        if (C[k + i]) continue;
        const t2 = N2[k + i];
        if (t2 < 0) continue;
        const a = V[k + i], b = V[k + (i + 1) % 3], c = V[k + (i + 2) % 3];
        const k2 = 3 * t2;
        let j = 0;
        while (j < 3 && N2[k2 + j] !== t) j++;
        if (j === 3) continue;
        const d = V[k2 + (j + 2) % 3];
        if (!this.inCircle(a, b, c, d)) continue;
        if (++this.flipBudget > 5e7) throw new Error("CDT2D.legalize: flip budget exhausted");
        if (!this.flip(t, i)) continue;
        stack.push(t, 0, t, 1, t2, 0, t2, 1);
      }
    }
    // The triangle holding directed edge a -> b, and that edge's index, or
    // null. Walks the fan around a.
    findEdge(a, b) {
      const V = this.V, N2 = this.N;
      const start = this.VT[a];
      if (start < 0) return null;
      let t = start;
      for (let guard = 0; guard < 1e5; guard++) {
        const k = 3 * t;
        let ia = 0;
        while (V[k + ia] !== a) ia++;
        if (V[k + (ia + 1) % 3] === b) return { t, i: ia };
        const n = N2[k + (ia + 2) % 3];
        if (n < 0 || n === start) break;
        t = n;
      }
      t = start;
      for (let guard = 0; guard < 1e5; guard++) {
        const k = 3 * t;
        let ia = 0;
        while (V[k + ia] !== a) ia++;
        if (V[k + (ia + 1) % 3] === b) return { t, i: ia };
        const n = N2[k + ia];
        if (n < 0 || n === start) break;
        t = n;
      }
      return null;
    }
    // Every triangle incident to a, in fan order.
    fan(a) {
      const out = [];
      const V = this.V, N2 = this.N;
      const start = this.VT[a];
      if (start < 0) return out;
      let t = start;
      for (let guard = 0; guard < 1e5; guard++) {
        out.push(t);
        const k = 3 * t;
        let ia = 0;
        while (V[k + ia] !== a) ia++;
        const n = N2[k + (ia + 2) % 3];
        if (n < 0) {
          let u = start;
          for (let g2 = 0; g2 < 1e5; g2++) {
            const k2 = 3 * u;
            let ib = 0;
            while (V[k2 + ib] !== a) ib++;
            const m = N2[k2 + ib];
            if (m < 0) break;
            out.push(m);
            u = m;
          }
          return out;
        }
        if (n === start) return out;
        t = n;
      }
      return out;
    }
    // kind 1 is a boundary (it counts for inside/outside), kind 2 an interior
    // constraint such as a crease (it only stops flips).
    markConstrained(t, i, kind = 1) {
      const k = 3 * t;
      if (this.C[k + i] === 1) return;
      this.C[k + i] = kind;
      const n = this.N[k + i];
      if (n < 0) return;
      const k2 = 3 * n;
      for (let j = 0; j < 3; j++) if (this.N[k2 + j] === t) {
        this.C[k2 + j] = kind;
        return;
      }
    }
    /** Makes segment a-b an edge of the triangulation and marks it
        constrained. A vertex lying exactly on the segment splits it in two.
        Returns false when the segment crosses another constrained edge. */
    insertSegment(a, b, kind = 1) {
      const work = [[a, b]];
      let guard = 0;
      while (work.length) {
        if (++guard > 1e6) return false;
        const [p, q] = work.pop();
        if (p === q) continue;
        const e = this.findEdge(p, q) || this.findEdge(q, p);
        if (e) {
          this.markConstrained(e.t, e.i, kind);
          continue;
        }
        const r = this.crossings(p, q);
        if (r === null) return false;
        if (r.through != null) {
          work.push([r.through, q], [p, r.through]);
          continue;
        }
        if (!this.flipOut(p, q, r.edges)) return false;
        const e2 = this.findEdge(p, q) || this.findEdge(q, p);
        if (!e2) return false;
        this.markConstrained(e2.t, e2.i, kind);
      }
      return true;
    }
    // The edges segment p-q crosses, walking from p, as vertex pairs; or the
    // first vertex lying exactly on the segment; or null when a constrained
    // edge is crossed.
    crossings(p, q) {
      const V = this.V, N2 = this.N, C = this.C;
      const X = this.X, Y = this.Y;
      const px = X[p], py = Y[p], qx = X[q], qy = Y[q];
      const onSeg = (v) => {
        if (orient2dSign(px, py, qx, qy, X[v], Y[v]) !== 0) return false;
        const dx = qx - px, dy = qy - py;
        const s = (X[v] - px) * dx + (Y[v] - py) * dy;
        return s > 0 && s < dx * dx + dy * dy;
      };
      let t = -1, ei = -1;
      for (const f of this.fan(p)) {
        const k = 3 * f;
        let ip = 0;
        while (V[k + ip] !== p) ip++;
        const v1 = V[k + (ip + 1) % 3], v2 = V[k + (ip + 2) % 3];
        if (onSeg(v1)) return { through: v1 };
        if (onSeg(v2)) return { through: v2 };
        const o1 = orient2dSign(px, py, X[v1], Y[v1], qx, qy);
        const o2 = orient2dSign(px, py, X[v2], Y[v2], qx, qy);
        if (o1 > 0 && o2 < 0) {
          t = f;
          ei = (ip + 1) % 3;
          break;
        }
      }
      if (t < 0) return null;
      const edges = [];
      for (let guard = 0; guard < 1e6; guard++) {
        const k = 3 * t;
        if (C[k + ei]) return null;
        const a = V[k + ei], b = V[k + (ei + 1) % 3];
        edges.push(a, b);
        const n = N2[k + ei];
        if (n < 0) return null;
        const k2 = 3 * n;
        let j = 0;
        while (N2[k2 + j] !== t) j++;
        const d = V[k2 + (j + 2) % 3];
        if (d === q) return { edges };
        if (onSeg(d)) return { through: d };
        const od = orient2dSign(px, py, qx, qy, X[d], Y[d]);
        ei = od > 0 ? (j + 1) % 3 : (j + 2) % 3;
        t = n;
      }
      return null;
    }
    // Sloan's recovery: flip every crossing edge whose quad is convex, and
    // queue the rest again, until none crosses p-q.
    flipOut(p, q, pairs) {
      const X = this.X, Y = this.Y;
      const px = X[p], py = Y[p], qx = X[q], qy = Y[q];
      const crosses = (u, w) => {
        if (u === p || u === q || w === p || w === q) return false;
        const o1 = orient2dSign(px, py, qx, qy, X[u], Y[u]);
        const o2 = orient2dSign(px, py, qx, qy, X[w], Y[w]);
        if (o1 * o2 >= 0) return false;
        const o3 = orient2dSign(X[u], Y[u], X[w], Y[w], px, py);
        const o4 = orient2dSign(X[u], Y[u], X[w], Y[w], qx, qy);
        return o3 * o4 < 0;
      };
      const queue = [];
      for (let i = 0; i < pairs.length; i += 2) queue.push(pairs[i], pairs[i + 1]);
      let head = 0, stall = 0;
      while (head < queue.length) {
        const u = queue[head++], w = queue[head++];
        const e = this.findEdge(u, w);
        if (!e) continue;
        if (!crosses(u, w)) continue;
        if (this.C[3 * e.t + e.i]) return false;
        if (!this.flip(e.t, e.i)) {
          queue.push(u, w);
          if (++stall > 4 * queue.length + 1e3) return false;
          continue;
        }
        stall = 0;
        const k = 3 * e.t;
        const c = this.V[k], d = this.V[k + 2];
        if (crosses(c, d)) queue.push(c, d);
        if (queue.length > 4e6) return false;
      }
      return true;
    }
    /** Inside = an odd number of constrained edges crossed from the hull. */
    classify() {
      const nt = this.nt, N2 = this.N, C = this.C;
      const depth = new Int32Array(nt).fill(-1);
      let layer = [this.VT[0]];
      for (let d = 0; layer.length; d++) {
        const next = [];
        const stack = layer;
        while (stack.length) {
          const t = stack.pop();
          if (depth[t] !== -1) continue;
          depth[t] = d;
          const k = 3 * t;
          for (let i = 0; i < 3; i++) {
            const n = N2[k + i];
            if (n < 0 || depth[n] !== -1) continue;
            if (C[k + i] === 1) next.push(n);
            else stack.push(n);
          }
        }
        layer = next;
      }
      for (let t = 0; t < nt; t++) this.inside[t] = depth[t] >= 0 && depth[t] & 1 ? 1 : 0;
    }
    /** Lawson over every unconstrained edge: the constrained Delaunay
        triangulation of what is there. */
    delaunayAll() {
      const stack = [];
      for (let t = 0; t < this.nt; t++) stack.push(t, 0, t, 1, t, 2);
      this.legalize(stack);
    }
  };

  // ../../UnRest/centina/release/centina-tess-c1/kernel/exactbounds.mjs
  function solveTolerance(body) {
    const b = bodyBounds(body);
    const dx = b[3] - b[0], dy = b[4] - b[1], dz = b[5] - b[2];
    const diag = Math.sqrt(dx * dx + dy * dy + dz * dz);
    return { chord: diag > 0 ? diag / 2e3 : 1e-9, angle: 15, diagonal: diag };
  }
  function netBox(srf, i0, i1, j0, j1, out, o) {
    const net = srf.ctrlNet;
    for (let i = i0; i <= i1; i++) for (let j = j0; j <= j1; j++) {
      const c = net[i][j];
      for (let k = 0; k < 3; k++) {
        if (c[k] < out[o + k]) out[o + k] = c[k];
        if (c[k] > out[o + 3 + k]) out[o + 3 + k] = c[k];
      }
    }
  }
  function bodyBounds(body) {
    const out = new Float64Array([Infinity, Infinity, Infinity, -Infinity, -Infinity, -Infinity]);
    for (const s of body.surfaces) netBox(s, 0, s.ctrlNet.length - 1, 0, s.ctrlNet[0].length - 1, out, 0);
    return out;
  }
  function liveRange(knots, p, count, a, b) {
    let lo = count, hi = -1;
    for (let i = 0; i < count; i++) {
      if (knots[i] <= b && knots[i + p + 1] >= a) {
        if (i < lo) lo = i;
        if (i > hi) hi = i;
      }
    }
    return lo <= hi ? [lo, hi] : [0, count - 1];
  }
  function faceBounds(body) {
    const nF = body.faces.length;
    const out = new Float64Array(6 * nF);
    for (let f = 0; f < nF; f++) {
      const face = body.faces[f];
      const srf = body.surfaces[face.surfaceIndex];
      const o = 6 * f;
      out[o] = out[o + 1] = out[o + 2] = Infinity;
      out[o + 3] = out[o + 4] = out[o + 5] = -Infinity;
      let ua = Infinity, ub = -Infinity, va = Infinity, vb = -Infinity, all = true;
      for (const l of face.loops) for (const t of l.trims) {
        if (!t.curve) {
          if (!t.singular) all = false;
          continue;
        }
        for (const c of t.curve.ctrlPts) {
          if (c[0] < ua) ua = c[0];
          if (c[0] > ub) ub = c[0];
          if (c[1] < va) va = c[1];
          if (c[1] > vb) vb = c[1];
        }
      }
      const nu = srf.ctrlNet.length, nv = srf.ctrlNet[0].length;
      if (all && ua <= ub && va <= vb) {
        const [i0, i1] = liveRange(srf.knotsU, srf.degU, nu, ua, ub);
        const [j0, j1] = liveRange(srf.knotsV, srf.degV, nv, va, vb);
        netBox(srf, i0, i1, j0, j1, out, o);
      } else netBox(srf, 0, nu - 1, 0, nv - 1, out, o);
    }
    return out;
  }
  function distanceToBox(e, b, o = 0) {
    let s = 0;
    for (let k = 0; k < 3; k++) {
      const lo = b[o + k], hi = b[o + 3 + k];
      const d = e[k] < lo ? lo - e[k] : e[k] > hi ? e[k] - hi : 0;
      s += d * d;
    }
    return Math.sqrt(s);
  }

  // ../../UnRest/centina/release/centina-tess-c1/kernel/brepmesh.mjs
  function prepSurface(srf) {
    const p = srf.degU, q = srf.degV, net = srf.ctrlNet;
    const nu = net.length, nv = net[0].length;
    const P = new Float64Array(nu * nv * 4);
    let x0 = Infinity, y0 = Infinity, z0 = Infinity, x1 = -Infinity, y1 = -Infinity, z1 = -Infinity;
    for (let i = 0; i < nu; i++) for (let j = 0; j < nv; j++) {
      const c = net[i][j], w = c[3], o = (i * nv + j) * 4;
      P[o] = c[0] * w;
      P[o + 1] = c[1] * w;
      P[o + 2] = c[2] * w;
      P[o + 3] = w;
      if (c[0] < x0) x0 = c[0];
      if (c[0] > x1) x1 = c[0];
      if (c[1] < y0) y0 = c[1];
      if (c[1] > y1) y1 = c[1];
      if (c[2] < z0) z0 = c[2];
      if (c[2] > z1) z1 = c[2];
    }
    const U = Float64Array.from(srf.knotsU), V = Float64Array.from(srf.knotsV);
    const dx = x1 - x0, dy = y1 - y0, dz = z1 - z0;
    const diag = Math.sqrt(dx * dx + dy * dy + dz * dz);
    const near = (a, b) => {
      const ex = a[0] - b[0], ey = a[1] - b[1], ez = a[2] - b[2];
      return Math.sqrt(ex * ex + ey * ey + ez * ez) <= diag * 1e-9;
    };
    let closedU = true, closedV = true;
    for (let j = 0; j < nv && closedU; j++) if (!near(net[0][j], net[nu - 1][j])) closedU = false;
    for (let i = 0; i < nu && closedV; i++) if (!near(net[i][0], net[i][nv - 1])) closedV = false;
    const S = {
      p,
      q,
      nu,
      nv,
      P,
      U,
      V,
      u0: U[p],
      u1: U[nu],
      v0: V[q],
      v1: V[nv],
      closedU,
      closedV,
      diag,
      du: [new Float64Array(p + 1), new Float64Array(p + 1)],
      dv: [new Float64Array(q + 1), new Float64Array(q + 1)],
      creaseU: [],
      creaseV: []
    };
    S.creaseU = creaseKnots(S, 0);
    S.creaseV = creaseKnots(S, 1);
    return S;
  }
  var CREASE_COS = 0.9999619230641713;
  function creaseKnots(S, dir) {
    const K = dir ? S.V : S.U, deg = dir ? S.q : S.p, n = dir ? S.nv : S.nu;
    const lo = K[deg], hi = K[n], oLo = dir ? S.u0 : S.v0, oHi = dir ? S.u1 : S.v1;
    const out = [];
    const na = [0, 0, 0], nb = [0, 0, 0];
    for (let i = deg + 1; i < n; ) {
      const k = K[i];
      let m = 1;
      while (i + m < n && K[i + m] === k) m++;
      i += m;
      if (!(k > lo && k < hi) || m < deg) continue;
      const d = (hi - lo) * 1e-9;
      let creased = false;
      for (let j = 1; j <= 9 && !creased; j++) {
        const o = oLo + (oHi - oLo) * (j / 10);
        if (dir) {
          surfaceNormal(S, o, k - d, na);
          surfaceNormal(S, o, k + d, nb);
        } else {
          surfaceNormal(S, k - d, o, na);
          surfaceNormal(S, k + d, o, nb);
        }
        if (na[0] * nb[0] + na[1] * nb[1] + na[2] * nb[2] < CREASE_COS) creased = true;
      }
      if (creased) out.push(k);
    }
    return out;
  }
  function onCrease(S, dir, t) {
    const list2 = dir ? S.creaseV : S.creaseU;
    if (!list2.length) return null;
    const lo = dir ? S.v0 : S.u0, hi = dir ? S.v1 : S.u1, per = hi - lo;
    const closed = dir ? S.closedV : S.closedU;
    for (const c of list2) {
      const cc = closed ? c + per * Math.round((t - c) / per) : c;
      if (Math.abs(t - cc) <= per * 1e-11) return cc;
    }
    return null;
  }
  function wrapOrClamp(t, t0, t1, closed) {
    if (closed) {
      const span = t1 - t0, eps = span * 1e-12;
      if (t < t0 - eps || t > t1 + eps) t = t - span * Math.floor((t - t0) / span);
      if (t > t1) t = t1;
      if (t < t0) t = t0;
      return t;
    }
    return t < t0 ? t0 : t > t1 ? t1 : t;
  }
  function snapToSeedSide(S, r, su, sv) {
    if (S.closedU) {
      const P = S.u1 - S.u0, w = (r[0] - S.u0) / P, k = Math.round(w);
      if (Math.abs(w - k) < 1e-9) r[0] = S.u0 + P * Math.round((su - S.u0) / P);
    }
    if (S.closedV) {
      const P = S.v1 - S.v0, w = (r[1] - S.v0) / P, k = Math.round(w);
      if (Math.abs(w - k) < 1e-9) r[1] = S.v0 + P * Math.round((sv - S.v0) / P);
    }
  }
  function otherSeamSide(S, u, v) {
    let ou = u, ov = v, on = false;
    if (S.closedU) {
      const P = S.u1 - S.u0, w = (u - S.u0) / P;
      if (Math.abs(w - Math.round(w)) < 1e-9) {
        ou = wrapOrClamp(u, S.u0, S.u1, true) - S.u0 < P * 0.5 ? S.u1 : S.u0;
        on = true;
      }
    }
    if (S.closedV) {
      const P = S.v1 - S.v0, w = (v - S.v0) / P;
      if (Math.abs(w - Math.round(w)) < 1e-9) {
        ov = wrapOrClamp(v, S.v0, S.v1, true) - S.v0 < P * 0.5 ? S.v1 : S.v0;
        on = true;
      }
    }
    return on ? [ou, ov] : null;
  }
  function evalSurface(S, u, v, o) {
    u = wrapOrClamp(u, S.u0, S.u1, S.closedU);
    v = wrapOrClamp(v, S.v0, S.v1, S.closedV);
    const p = S.p, q = S.q, nv = S.nv, P = S.P;
    const us = findSpan(S.nu - 1, p, u, S.U);
    dersBasisFunsInto(us, u, p, 1, S.U, S.du);
    const vs = findSpan(nv - 1, q, v, S.V);
    dersBasisFunsInto(vs, v, q, 1, S.V, S.dv);
    const Nu0 = S.du[0], Nu1 = S.du[1], Nv0 = S.dv[0], Nv1 = S.dv[1];
    let x = 0, y = 0, z = 0, w = 0, xu = 0, yu = 0, zu = 0, wu = 0, xv = 0, yv = 0, zv = 0, wv = 0;
    for (let k = 0; k <= p; k++) {
      const row = (us - p + k) * nv;
      const a0 = Nu0[k], a1 = Nu1[k];
      for (let l = 0; l <= q; l++) {
        const o4 = (row + vs - q + l) * 4;
        const b0 = Nv0[l], b1 = Nv1[l];
        const px = P[o4], py = P[o4 + 1], pz = P[o4 + 2], pw = P[o4 + 3];
        const c00 = a0 * b0, c10 = a1 * b0, c01 = a0 * b1;
        x += c00 * px;
        y += c00 * py;
        z += c00 * pz;
        w += c00 * pw;
        xu += c10 * px;
        yu += c10 * py;
        zu += c10 * pz;
        wu += c10 * pw;
        xv += c01 * px;
        yv += c01 * py;
        zv += c01 * pz;
        wv += c01 * pw;
      }
    }
    const X = x / w, Y = y / w, Z = z / w;
    o[0] = X;
    o[1] = Y;
    o[2] = Z;
    o[3] = (xu - wu * X) / w;
    o[4] = (yu - wu * Y) / w;
    o[5] = (zu - wu * Z) / w;
    o[6] = (xv - wv * X) / w;
    o[7] = (yv - wv * Y) / w;
    o[8] = (zv - wv * Z) / w;
  }
  var evScratch = new Float64Array(9);
  function surfaceNormal(S, u, v, n, o = evScratch) {
    evalSurface(S, u, v, o);
    if (crossInto(o, n)) return;
    const lsu = o[3] * o[3] + o[4] * o[4] + o[5] * o[5];
    const lsv = o[6] * o[6] + o[7] * o[7] + o[8] * o[8];
    const hu = (S.u1 - S.u0) * 1e-5, hv = (S.v1 - S.v0) * 1e-5;
    let uu = u, vv = v;
    if (lsu <= lsv) vv = v - S.v0 < S.v1 - v ? v + hv : v - hv;
    else uu = u - S.u0 < S.u1 - u ? u + hu : u - hu;
    const keep0 = o[0], keep1 = o[1], keep2 = o[2];
    evalSurface(S, uu, vv, o);
    if (!crossInto(o, n)) {
      uu = u - S.u0 < S.u1 - u ? u + hu : u - hu;
      vv = v - S.v0 < S.v1 - v ? v + hv : v - hv;
      evalSurface(S, uu, vv, o);
      if (!crossInto(o, n)) {
        n[0] = 0;
        n[1] = 0;
        n[2] = 0;
      }
    }
    o[0] = keep0;
    o[1] = keep1;
    o[2] = keep2;
  }
  function crossInto(o, n) {
    const ax = o[3], ay = o[4], az = o[5], bx = o[6], by = o[7], bz = o[8];
    const cx = ay * bz - az * by, cy = az * bx - ax * bz, cz = ax * by - ay * bx;
    const l2 = cx * cx + cy * cy + cz * cz;
    const m = ax * ax + ay * ay + az * az + (bx * bx + by * by + bz * bz);
    if (!(l2 > m * m * 1e-20)) return false;
    const l = Math.sqrt(l2);
    n[0] = cx / l;
    n[1] = cy / l;
    n[2] = cz / l;
    return true;
  }
  function prepCurve(crv) {
    const p = crv.degree, n = crv.ctrlPts.length;
    const P = new Float64Array(n * 4);
    for (let i = 0; i < n; i++) {
      const c = crv.ctrlPts[i], w = c[3];
      P[4 * i] = c[0] * w;
      P[4 * i + 1] = c[1] * w;
      P[4 * i + 2] = c[2] * w;
      P[4 * i + 3] = w;
    }
    const U = Float64Array.from(crv.knots);
    return { p, n, P, U, t0: U[p], t1: U[n], d: [new Float64Array(p + 1), new Float64Array(p + 1)] };
  }
  function evalCurve(C, t, o) {
    if (t < C.t0) t = C.t0;
    else if (t > C.t1) t = C.t1;
    const p = C.p, P = C.P;
    const s = findSpan(C.n - 1, p, t, C.U);
    dersBasisFunsInto(s, t, p, 1, C.U, C.d);
    const N0 = C.d[0], N1 = C.d[1];
    let x = 0, y = 0, z = 0, w = 0, xd = 0, yd = 0, zd = 0, wd = 0;
    for (let k = 0; k <= p; k++) {
      const o4 = (s - p + k) * 4, a = N0[k], b = N1[k];
      x += a * P[o4];
      y += a * P[o4 + 1];
      z += a * P[o4 + 2];
      w += a * P[o4 + 3];
      xd += b * P[o4];
      yd += b * P[o4 + 1];
      zd += b * P[o4 + 2];
      wd += b * P[o4 + 3];
    }
    const X = x / w, Y = y / w, Z = z / w;
    o[0] = X;
    o[1] = Y;
    o[2] = Z;
    o[3] = (xd - wd * X) / w;
    o[4] = (yd - wd * Y) / w;
    o[5] = (zd - wd * Z) / w;
  }
  function interiorKnots(C, t0, t1) {
    const out = [];
    for (let i = C.p + 1; i < C.n; i++) {
      const k = C.U[i];
      if (k > t0 && k < t1 && (!out.length || k > out[out.length - 1])) out.push(k);
    }
    return out;
  }
  var projScratch = new Float64Array(9);
  function projectOnSurface(S, P, u, v) {
    const o = projScratch;
    evalSurface(S, u, v, o);
    let d2 = sq(o[0] - P[0], o[1] - P[1], o[2] - P[2]);
    const spanU = S.u1 - S.u0, spanV = S.v1 - S.v0;
    for (let it = 0; it < 40; it++) {
      const rx = o[0] - P[0], ry = o[1] - P[1], rz = o[2] - P[2];
      const a = o[3] * o[3] + o[4] * o[4] + o[5] * o[5];
      const b = o[3] * o[6] + o[4] * o[7] + o[5] * o[8];
      const c = o[6] * o[6] + o[7] * o[7] + o[8] * o[8];
      const g1 = o[3] * rx + o[4] * ry + o[5] * rz;
      const g2 = o[6] * rx + o[7] * ry + o[8] * rz;
      const det = a * c - b * b;
      let du, dv;
      if (det > a * c * 1e-12 && det > 0) {
        du = (-c * g1 + b * g2) / det;
        dv = (b * g1 - a * g2) / det;
      } else if (a >= c && a > 0) {
        du = -g1 / a;
        dv = 0;
      } else if (c > 0) {
        du = 0;
        dv = -g2 / c;
      } else break;
      const lim = 0.25;
      if (du > spanU * lim) du = spanU * lim;
      else if (du < -spanU * lim) du = -spanU * lim;
      if (dv > spanV * lim) dv = spanV * lim;
      else if (dv < -spanV * lim) dv = -spanV * lim;
      let step = 1, moved = false;
      for (let h = 0; h < 8; h++) {
        let nu = u + du * step, nv = v + dv * step;
        if (!S.closedU) nu = nu < S.u0 ? S.u0 : nu > S.u1 ? S.u1 : nu;
        if (!S.closedV) nv = nv < S.v0 ? S.v0 : nv > S.v1 ? S.v1 : nv;
        evalSurface(S, nu, nv, o);
        const nd2 = sq(o[0] - P[0], o[1] - P[1], o[2] - P[2]);
        if (nd2 < d2) {
          u = nu;
          v = nv;
          d2 = nd2;
          moved = true;
          break;
        }
        step *= 0.5;
      }
      if (!moved) {
        evalSurface(S, u, v, o);
        break;
      }
      const au = du < 0 ? -du : du, av = dv < 0 ? -dv : dv;
      if (au * step <= spanU * 1e-15 && av * step <= spanV * 1e-15) break;
    }
    return [u, v, d2];
  }
  function sq(x, y, z) {
    return x * x + y * y + z * z;
  }
  function gridSeed(S, P) {
    const o = projScratch;
    let best = Infinity, bu = S.u0, bv = S.v0;
    for (let i = 0; i <= 16; i++) {
      const u = S.u0 + (S.u1 - S.u0) * (i / 16);
      for (let j = 0; j <= 16; j++) {
        const v = S.v0 + (S.v1 - S.v0) * (j / 16);
        evalSurface(S, u, v, o);
        const d2 = sq(o[0] - P[0], o[1] - P[1], o[2] - P[2]);
        if (d2 < best) {
          best = d2;
          bu = u;
          bv = v;
        }
      }
    }
    return [bu, bv];
  }
  function collapsedDirection(S, u, v) {
    const o = projScratch;
    evalSurface(S, u, v, o);
    const lsu = o[3] * o[3] + o[4] * o[4] + o[5] * o[5];
    const lsv = o[6] * o[6] + o[7] * o[7] + o[8] * o[8];
    if (lsu <= lsv * 1e-16) return "u";
    if (lsv <= lsu * 1e-16) return "v";
    return null;
  }
  function unionFind(n) {
    const parent = new Int32Array(n);
    for (let i = 0; i < n; i++) parent[i] = i;
    const find = (x) => {
      while (parent[x] !== x) {
        parent[x] = parent[parent[x]];
        x = parent[x];
      }
      return x;
    };
    const union = (a, b) => {
      a = find(a);
      b = find(b);
      if (a === b) return;
      if (a < b) parent[b] = a;
      else parent[a] = b;
    };
    return { find, union };
  }
  function prepareBody(body, opts) {
    const nF = body.faces.length, nE = body.edges.length;
    const surfaces = body.surfaces.map(prepSurface);
    const sol = solveTolerance(body);
    const chord = opts.chord ?? sol.chord;
    const angle = opts.angle ?? sol.angle;
    if (!(chord > 0)) throw new Error(`tessellateBrep: chord tolerance must be positive, got ${chord}`);
    if (!(angle > 0 && angle < 90)) throw new Error(`tessellateBrep: angle tolerance must be in (0, 90) degrees, got ${angle}`);
    const faceChord = new Float64Array(nF), faceCos = new Float64Array(nF), faceAngle = new Float64Array(nF), faceCos2 = new Float64Array(nF);
    for (let f = 0; f < nF; f++) {
      const c = opts.faceChord ? opts.faceChord[f] : chord;
      const a = opts.faceAngle ? opts.faceAngle[f] : angle;
      if (!(c > 0)) throw new Error(`tessellateBrep: faceChord[${f}] must be positive, got ${c}`);
      if (!(a > 0 && a < 90)) throw new Error(`tessellateBrep: faceAngle[${f}] must be in (0, 90) degrees, got ${a}`);
      faceChord[f] = c;
      faceAngle[f] = a;
      faceCos[f] = detCosDeg(a);
      faceCos2[f] = detCosDeg(a < 45 ? 2 * a : 90);
    }
    const uses = Array.from({ length: nE }, () => []);
    const singularNode = [];
    let nNodes = 2 * nE;
    body.faces.forEach((f, fi) => f.loops.forEach((l, li) => l.trims.forEach((t, ti) => {
      if (t.singular) {
        singularNode.push({ fi, li, ti, node: nNodes++ });
        return;
      }
      uses[t.edgeIndex].push({ face: fi, loop: li, trim: ti, reversed: !!t.reversed, curve: t.curve || null, domain: t.domain || null, sameParameter: !!(t.curve && t.sameParameter) });
    })));
    const vBase = nNodes;
    const nVerts = body.vertices ? body.vertices.length : 0;
    nNodes += nVerts;
    const uf = unionFind(nNodes);
    const sKey = new Map(singularNode.map((s) => [`${s.fi}/${s.li}/${s.ti}`, s.node]));
    const startNode = (t, fi, li, ti) => t.singular ? sKey.get(`${fi}/${li}/${ti}`) : 2 * t.edgeIndex + (t.reversed ? 1 : 0);
    const endNode = (t, fi, li, ti) => t.singular ? sKey.get(`${fi}/${li}/${ti}`) : 2 * t.edgeIndex + (t.reversed ? 0 : 1);
    body.faces.forEach((f, fi) => f.loops.forEach((l, li) => {
      const k = l.trims.length;
      for (let i = 0; i < k; i++) {
        const a = l.trims[i], b = l.trims[(i + 1) % k];
        uf.union(endNode(a, fi, li, i), startNode(b, fi, li, (i + 1) % k));
      }
      l.trims.forEach((t, ti) => {
        if (t.singular && Number.isInteger(t.vertex)) uf.union(sKey.get(`${fi}/${li}/${ti}`), vBase + t.vertex);
      });
    }));
    body.edges.forEach((e, ei) => {
      if (e.vertices) {
        uf.union(2 * ei, vBase + e.vertices[0]);
        uf.union(2 * ei + 1, vBase + e.vertices[1]);
      }
    });
    const curves = body.edges.map((e) => e.curve ? prepCurve(e.curve) : null);
    const edgeEnd = (ei, end) => {
      const e = body.edges[ei];
      const pt = end ? e.end : e.start;
      if (pt) return [pt[0], pt[1], pt[2]];
      const C = curves[ei];
      if (C) {
        const o = new Float64Array(6);
        const dom = e.domain || [C.t0, C.t1];
        evalCurve(C, end ? dom[1] : dom[0], o);
        return [o[0], o[1], o[2]];
      }
      return null;
    };
    const singularPoint = /* @__PURE__ */ new Map();
    for (const s of singularNode) singularPoint.set(s.node, body.faces[s.fi].loops[s.li].trims[s.ti].point || null);
    const positions = [];
    const nodePos = new Int32Array(nNodes).fill(-1);
    const rootPos = /* @__PURE__ */ new Map();
    const rootVertex = /* @__PURE__ */ new Map();
    for (let v = 0; v < nVerts; v++) {
      const r = uf.find(vBase + v);
      if (!rootVertex.has(r)) rootVertex.set(r, v);
    }
    for (let node = 0; node < nNodes; node++) {
      const r = uf.find(node);
      if (r !== node) continue;
      let pt = null;
      if (rootVertex.has(r)) pt = body.vertices[rootVertex.get(r)];
      else if (r < 2 * nE) pt = edgeEnd(r >> 1, r & 1);
      else if (singularPoint.has(r)) pt = singularPoint.get(r);
      if (!pt) {
        for (let m = 0; m < 2 * nE && !pt; m++) if (uf.find(m) === r) pt = edgeEnd(m >> 1, m & 1);
      }
      if (!pt) continue;
      rootPos.set(r, positions.length / 3);
      positions.push(pt[0], pt[1], pt[2]);
    }
    for (let node = 0; node < nNodes; node++) {
      const r = uf.find(node);
      nodePos[node] = rootPos.has(r) ? rootPos.get(r) : -1;
    }
    return {
      body,
      nF,
      nE,
      surfaces,
      curves,
      uses,
      faceChord,
      faceCos,
      faceCos2,
      faceAngle,
      chord,
      angle,
      positions,
      nodePos,
      sKey,
      edgeStartPos: (ei) => nodePos[2 * ei],
      edgeEndPos: (ei) => nodePos[2 * ei + 1],
      singularPos: (fi, li, ti) => nodePos[sKey.get(`${fi}/${li}/${ti}`)]
    };
  }
  function trimDomain(use) {
    const C = use.C;
    return use.domain ? use.domain : [C.t0, C.t1];
  }
  function edgeGeometry(ctx, ei) {
    const e = ctx.body.edges[ei];
    const C = ctx.curves[ei];
    const uses = ctx.uses[ei];
    for (const u of uses) {
      u.S = ctx.surfaces[ctx.body.faces[u.face].surfaceIndex];
      u.C = u.curve ? prepCurve(u.curve) : null;
    }
    const o6 = new Float64Array(6), o9 = new Float64Array(9);
    if (C) {
      const dom = e.domain || [C.t0, C.t1];
      return { T0: dom[0], T1: dom[1], ref: null, knots: interiorKnots(C, dom[0], dom[1]), point: (t) => {
        evalCurve(C, t, o6);
        return [o6[0], o6[1], o6[2]];
      } };
    }
    const ref = uses.find((u) => u.C);
    const [s0, s1] = trimDomain(ref);
    const sOf = (t) => ref.reversed ? s0 + s1 - t : t;
    const kn = interiorKnots(ref.C, s0, s1).map(sOf).sort((a, b) => a - b);
    return {
      T0: s0,
      T1: s1,
      ref,
      knots: kn,
      point: (t) => {
        evalCurve(ref.C, sOf(t), o6);
        evalSurface(ref.S, o6[0], o6[1], o9);
        return [o9[0], o9[1], o9[2]];
      },
      refUV: (t) => {
        evalCurve(ref.C, sOf(t), o6);
        return [o6[0], o6[1]];
      }
    };
  }
  function makeUseMapper(ctx, geo, use) {
    const S = use.S;
    const T0 = geo.T0, T1 = geo.T1;
    if (use === geo.ref) return { uv: (t) => geo.refUV(t), endUV: (t) => geo.refUV(t) };
    if (use.C) {
      const [s0, s1] = trimDomain(use);
      const sOf = (t) => {
        const f = (t - T0) / (T1 - T0);
        return use.reversed ? s1 - f * (s1 - s0) : s0 + f * (s1 - s0);
      };
      const o6 = new Float64Array(6), o9 = new Float64Array(9);
      const at = (s) => {
        evalCurve(use.C, s, o6);
        return [o6[0], o6[1]];
      };
      if (use.sameParameter) return { endUV: (t) => at(sOf(t)), uv: (t) => at(sOf(t)) };
      return {
        endUV: (t) => at(sOf(t)),
        uv: (t, P) => {
          let s = sOf(t);
          const lo = s0 < s1 ? s0 : s1, hi = s0 < s1 ? s1 : s0;
          evalCurve(use.C, s, o6);
          evalSurface(S, o6[0], o6[1], o9);
          let d2 = sq(o9[0] - P[0], o9[1] - P[1], o9[2] - P[2]);
          for (let it = 0; it < 12 && d2 > 0; it++) {
            const tx = o9[3] * o6[3] + o9[6] * o6[4], ty = o9[4] * o6[3] + o9[7] * o6[4], tz = o9[5] * o6[3] + o9[8] * o6[4];
            const tt = tx * tx + ty * ty + tz * tz;
            if (!(tt > 0)) break;
            const ds = -((o9[0] - P[0]) * tx + (o9[1] - P[1]) * ty + (o9[2] - P[2]) * tz) / tt;
            let step = 1, moved = false;
            for (let h = 0; h < 6; h++) {
              let ns = s + ds * step;
              ns = ns < lo ? lo : ns > hi ? hi : ns;
              evalCurve(use.C, ns, o6);
              evalSurface(S, o6[0], o6[1], o9);
              const nd2 = sq(o9[0] - P[0], o9[1] - P[1], o9[2] - P[2]);
              if (nd2 < d2) {
                s = ns;
                d2 = nd2;
                moved = true;
                break;
              }
              step *= 0.5;
            }
            if (!moved) break;
            if ((ds < 0 ? -ds : ds) * step <= (hi - lo) * 1e-15) break;
          }
          evalCurve(use.C, s, o6);
          return [o6[0], o6[1]];
        }
      };
    }
    const M = 32 + 8 * geo.knots.length;
    const pu = new Float64Array(M + 1), pv = new Float64Array(M + 1);
    const pole = new Uint8Array(M + 1);
    for (let i = 0; i <= M; i++) {
      const t = T0 + (T1 - T0) * (i / M);
      const P = geo.point(t);
      const seed = i === 0 ? gridSeed(S, P) : [pu[i - 1], pv[i - 1]];
      const r = projectOnSurface(S, P, seed[0], seed[1]);
      snapToSeedSide(S, r, seed[0], seed[1]);
      pu[i] = r[0];
      pv[i] = r[1];
      const cd = collapsedDirection(S, r[0], r[1]);
      pole[i] = cd === "u" ? 1 : cd === "v" ? 2 : 0;
    }
    for (let i = 0; i <= M; i++) {
      if (!pole[i]) continue;
      let j = -1;
      for (let d = 1; d <= M && j < 0; d++) {
        if (i + d <= M && !pole[i + d]) j = i + d;
        else if (i - d >= 0 && !pole[i - d]) j = i - d;
      }
      if (j < 0) continue;
      if (pole[i] === 1) pu[i] = pu[j];
      else pv[i] = pv[j];
    }
    const seedAt = (t) => {
      let f = (t - T0) / (T1 - T0) * M;
      if (f < 0) f = 0;
      if (f > M) f = M;
      const i = Math.floor(f) >= M ? M - 1 : Math.floor(f);
      const a = f - i;
      return [pu[i] + (pu[i + 1] - pu[i]) * a, pv[i] + (pv[i + 1] - pv[i]) * a];
    };
    const proj = (t, P) => {
      const s = seedAt(t);
      const r = projectOnSurface(S, P, s[0], s[1]);
      snapToSeedSide(S, r, s[0], s[1]);
      const cd = collapsedDirection(S, r[0], r[1]);
      if (cd === "u") r[0] = s[0];
      else if (cd === "v") r[1] = s[1];
      return [r[0], r[1]];
    };
    return { uv: proj, endUV: null, projected: true };
  }
  function cutEdge(ctx, ei) {
    const uses = ctx.uses[ei];
    if (!uses.length) return null;
    const geo = edgeGeometry(ctx, ei);
    const mappers = uses.map((u) => makeUseMapper(ctx, geo, u));
    let chord = Infinity;
    for (const u of uses) if (ctx.faceChord[u.face] < chord) chord = ctx.faceChord[u.face];
    const cosT = uses.map((u) => ctx.faceCos[u.face]);
    const cosT2 = uses.map((u) => ctx.faceCos2[u.face]);
    const startPos = ctx.edgeStartPos(ei), endPos = ctx.edgeEndPos(ei);
    const P0 = ctx.positions.slice(3 * startPos, 3 * startPos + 3);
    const P1 = ctx.positions.slice(3 * endPos, 3 * endPos + 3);
    const nTmp = [0, 0, 0];
    const mk = (t, P, pos, end) => {
      const s = { t, P, pos, uv: new Array(uses.length), n: new Array(uses.length), alt: new Array(uses.length) };
      for (let k = 0; k < uses.length; k++) {
        const m = mappers[k];
        const uv = end !== 0 && m.endUV ? m.endUV(t) : m.uv(t, P);
        s.uv[k] = uv;
        surfaceNormal(uses[k].S, uv[0], uv[1], nTmp);
        s.n[k] = [nTmp[0], nTmp[1], nTmp[2]];
        sideNormals(s, k, m.projected);
      }
      return s;
    };
    function sideNormals(s, k, projected) {
      const S = uses[k].S, uv = s.uv[k];
      const cu = onCrease(S, 0, uv[0]), cv = onCrease(S, 1, uv[1]);
      if (cu !== null || cv !== null) {
        const d0 = (S.u1 - S.u0) * 1e-9, d1 = (S.v1 - S.v0) * 1e-9;
        surfaceNormal(S, cu !== null ? cu + d0 : uv[0], cv !== null ? cv + d1 : uv[1], nTmp);
        s.n[k] = [nTmp[0], nTmp[1], nTmp[2]];
        surfaceNormal(S, cu !== null ? cu - d0 : uv[0], cv !== null ? cv - d1 : uv[1], nTmp);
        s.alt[k] = [nTmp[0], nTmp[1], nTmp[2]];
        return;
      }
      const o = projected ? otherSeamSide(S, uv[0], uv[1]) : null;
      if (o) {
        surfaceNormal(S, o[0], o[1], nTmp);
        s.alt[k] = [nTmp[0], nTmp[1], nTmp[2]];
      } else s.alt[k] = s.n[k];
    }
    const nearer = (smp, k, ref) => {
      const x = smp.n[k], y = smp.alt[k];
      if (x === y) return x;
      return x[0] * ref[0] + x[1] * ref[1] + x[2] * ref[2] >= y[0] * ref[0] + y[1] * ref[1] + y[2] * ref[2] ? x : y;
    };
    const A = mk(geo.T0, P0, startPos, -1);
    const B = mk(geo.T1, P1, endPos, 1);
    const inits = [A];
    let params = geo.knots.slice();
    if (startPos === endPos && params.length < 2) {
      params = [geo.T0 + (geo.T1 - geo.T0) / 3, geo.T0 + 2 * (geo.T1 - geo.T0) / 3];
    }
    for (const t of params) {
      const P = geo.point(t);
      inits.push(mk(t, P, -1, 0));
    }
    inits.push(B);
    const out = [A];
    const stack = [];
    for (let i = inits.length - 1; i >= 1; i--) stack.push(inits[i - 1], inits[i]);
    const minDt = (geo.T1 - geo.T0) * 1e-10;
    const cap = ctx.maxEdgeSamples;
    let capped = false;
    while (stack.length) {
      const b = stack.pop(), a = stack.pop();
      const seg = Math.sqrt(sq(b.P[0] - a.P[0], b.P[1] - a.P[1], b.P[2] - a.P[2]));
      if (b.t - a.t <= minDt || out.length >= cap || seg < chord * 1e-3 && a.pos < 0 && b.pos < 0) {
        if (out.length >= cap) capped = true;
        out.push(b);
        continue;
      }
      let split = false;
      const tm = 0.5 * (a.t + b.t);
      const Pm = geo.point(tm);
      for (const f of [0.5, 0.25, 0.75]) {
        const P = f === 0.5 ? Pm : geo.point(a.t + (b.t - a.t) * f);
        const lx = a.P[0] + (b.P[0] - a.P[0]) * f, ly = a.P[1] + (b.P[1] - a.P[1]) * f, lz = a.P[2] + (b.P[2] - a.P[2]) * f;
        if (Math.sqrt(sq(P[0] - lx, P[1] - ly, P[2] - lz)) > chord) {
          split = true;
          break;
        }
      }
      let m = null;
      if (!split) {
        m = mk(tm, Pm, -1, 0);
        for (let k = 0; k < uses.length && !split; k++) {
          const seamA = a.alt[k] !== a.n[k], seamB = b.alt[k] !== b.n[k];
          const variants = seamA && seamB ? [[a.n[k], b.n[k], m.n[k]], [a.alt[k], b.alt[k], m.alt[k]]] : [[nearer(a, k, m.n[k]), nearer(b, k, m.n[k]), m.n[k]]];
          for (const [na, nb, nm] of variants) {
            const ix = na[0] + nb[0], iy = na[1] + nb[1], iz = na[2] + nb[2];
            const il = Math.sqrt(ix * ix + iy * iy + iz * iz);
            if (!(il > 0)) {
              split = true;
              break;
            }
            const c = (ix * nm[0] + iy * nm[1] + iz * nm[2]) / il;
            if (c < cosT[k]) {
              split = true;
              break;
            }
            if (na[0] * nb[0] + na[1] * nb[1] + na[2] * nb[2] < cosT2[k]) {
              split = true;
              break;
            }
          }
        }
      }
      if (split) {
        if (!m) m = mk(tm, Pm, -1, 0);
        stack.push(m, b, a, m);
      } else out.push(b);
    }
    for (let k = 0; k < uses.length; k++) {
      const S = uses[k].S;
      if (!S.creaseU.length && !S.creaseV.length) continue;
      for (let i = 0; i + 1 < out.length; ) {
        const a = out[i], b = out[i + 1];
        let hit = null;
        for (let dir = 0; dir < 2 && !hit; dir++) {
          const list2 = dir ? S.creaseV : S.creaseU;
          const per = dir ? S.v1 - S.v0 : S.u1 - S.u0, closed = dir ? S.closedV : S.closedU;
          for (const c of list2) {
            const mid = 0.5 * (a.uv[k][dir] + b.uv[k][dir]);
            const cc = closed ? c + per * Math.round((mid - c) / per) : c;
            if ((a.uv[k][dir] - cc) * (b.uv[k][dir] - cc) < 0) {
              hit = { dir, c: cc };
              break;
            }
          }
        }
        if (!hit) {
          i++;
          continue;
        }
        let lo = a.t, hi = b.t;
        const sideA = a.uv[k][hit.dir] < hit.c;
        for (let it = 0; it < 60; it++) {
          const tm = 0.5 * (lo + hi);
          const uvm = mappers[k].uv(tm, geo.point(tm));
          if (uvm[hit.dir] < hit.c === sideA) lo = tm;
          else hi = tm;
        }
        const tc = 0.5 * (lo + hi);
        const smp = mk(tc, geo.point(tc), -1, 0);
        smp.uv[k] = hit.dir ? [smp.uv[k][0], hit.c] : [hit.c, smp.uv[k][1]];
        sideNormals(smp, k, mappers[k].projected);
        out.splice(i + 1, 0, smp);
      }
    }
    return { ei, samples: out, uses, mappers, capped };
  }
  function sampleChainFor(ctx, edgeCut, useIdx, reversed) {
    const pts = edgeCut.samples.map((s) => ({ pos: s.pos, P: s.P, u: s.uv[useIdx][0], v: s.uv[useIdx][1], n: s.n[useIdx] }));
    if (reversed) pts.reverse();
    return pts;
  }
  function unfoldChain(pts, S) {
    const n = [0, 0, 0];
    for (let pass = 0; pass < 8; pass++) {
      let moved = false;
      for (let i = 1; i + 1 < pts.length; i++) {
        const a = pts[i - 1], p = pts[i], b = pts[i + 1];
        const du0 = p.u - a.u, dv0 = p.v - a.v, du1 = b.u - p.u, dv1 = b.v - p.v;
        if (du0 * du1 + dv0 * dv1 >= 0) continue;
        p.u = 0.5 * (a.u + b.u);
        p.v = 0.5 * (a.v + b.v);
        surfaceNormal(S, p.u, p.v, n);
        p.n = [n[0], n[1], n[2]];
        moved = true;
      }
      if (!moved) return;
    }
  }
  function buildLoops(ctx, fi, edgeCuts, refit) {
    const face = ctx.body.faces[fi];
    const S = ctx.surfaces[face.surfaceIndex];
    const cosT = ctx.faceCos[fi];
    const loops = [];
    for (let li = 0; li < face.loops.length; li++) {
      const l = face.loops[li];
      const chains = [];
      let anyPcurve = false, anyProjected = false;
      for (let ti = 0; ti < l.trims.length; ti++) {
        const t = l.trims[ti];
        if (t.singular) {
          chains.push({ singular: true, pos: ctx.singularPos(fi, li, ti), curve: t.curve || null });
          continue;
        }
        const cut2 = edgeCuts[t.edgeIndex];
        if (!cut2) return { refusal: `edge ${t.edgeIndex} has no samples` };
        const k = cut2.uses.findIndex((u) => u.face === fi && u.loop === li && u.trim === ti);
        const projected = !!cut2.mappers[k].projected;
        if (projected) anyProjected = true;
        else anyPcurve = true;
        const pts2 = sampleChainFor(ctx, cut2, k, t.reversed);
        if (refit && !projected) {
          const n = [0, 0, 0];
          for (const p of pts2) {
            const r = projectOnSurface(S, p.P, p.u, p.v);
            snapToSeedSide(S, r, p.u, p.v);
            const cd = collapsedDirection(S, r[0], r[1]);
            if (cd !== "u") p.u = r[0];
            if (cd !== "v") p.v = r[1];
            surfaceNormal(S, p.u, p.v, n);
            p.n = [n[0], n[1], n[2]];
          }
        }
        if (refit === 2) unfoldChain(pts2, S);
        chains.push({ pts: pts2, projected });
      }
      placeProjectedChains(S, chains, l.loopType === "outer");
      const perU = S.u1 - S.u0, perV = S.v1 - S.v0;
      for (let i = 0; i < chains.length; i++) {
        const c = chains[i];
        if (!c.singular) continue;
        let pi = (i - 1 + chains.length) % chains.length, ni = (i + 1) % chains.length;
        while (chains[pi].singular && pi !== i) pi = (pi - 1 + chains.length) % chains.length;
        while (chains[ni].singular && ni !== i) ni = (ni + 1) % chains.length;
        if (chains[pi].singular || chains[ni].singular) return { refusal: "a loop of singular trims only" };
        const a = chains[pi].pts[chains[pi].pts.length - 1], b = chains[ni].pts[0];
        c.pts = poleLine(S, a.u, a.v, b.u, b.v, c.pos, cosT);
      }
      const pts = [];
      for (const c of chains) for (let k = 0; k < c.pts.length - 1; k++) pts.push(c.pts[k]);
      if (anyProjected && !anyPcurve) {
        if (S.closedU) shiftIntoDomain(pts, "u", S.u0, S.u1);
        if (S.closedV) shiftIntoDomain(pts, "v", S.v0, S.v1);
        for (const p of pts) {
          if (p.u < S.u0 - perU * 1e-9 || p.u > S.u1 + perU * 1e-9 || p.v < S.v0 - perV * 1e-9 || p.v > S.v1 + perV * 1e-9) return { refusal: "a projected trim loop does not fit inside the surface domain (it crosses a seam)" };
        }
      }
      if (anyProjected) {
        const n = [0, 0, 0];
        for (const c of chains) if (c.projected) for (const p of c.pts) {
          surfaceNormal(S, p.u, p.v, n);
          p.n = [n[0], n[1], n[2]];
        }
      }
      if (pts.length < 3 && !(pts.length === 2 && chains.some((c) => c.singular))) {
        if (pts.length < 2) return { refusal: `loop ${li} has fewer than three boundary points` };
      }
      loops.push(pts);
    }
    return { loops };
  }
  function placeProjectedChains(S, chains, outer) {
    if (!S.closedU && !S.closedV) return;
    const perU = S.u1 - S.u0, perV = S.v1 - S.v0;
    const n = chains.length;
    const firstSing = chains.findIndex((c) => c.singular);
    const groups = [];
    let cur = null;
    for (let s = 0; s < n; s++) {
      const i = firstSing < 0 ? s : (firstSing + 1 + s) % n;
      const c = chains[i];
      if (c.singular) {
        cur = null;
        continue;
      }
      if (!cur) {
        cur = [];
        groups.push(cur);
      }
      cur.push(c);
    }
    for (const g of groups) {
      for (let i = 1; i < g.length; i++) {
        const c = g[i];
        if (!c.projected) continue;
        const a = g[i - 1].pts[g[i - 1].pts.length - 1], b = c.pts[0];
        const ku = S.closedU ? Math.round((a.u - b.u) / perU) : 0;
        const kv = S.closedV ? Math.round((a.v - b.v) / perV) : 0;
        if (ku || kv) for (const p of c.pts) {
          p.u += ku * perU;
          p.v += kv * perV;
        }
      }
      const anchor = g.findIndex((c) => !c.projected);
      if (anchor > 0) {
        const ref = g[anchor].pts[0], prev = g[anchor - 1].pts[g[anchor - 1].pts.length - 1];
        const ku = S.closedU ? Math.round((ref.u - prev.u) / perU) : 0;
        const kv = S.closedV ? Math.round((ref.v - prev.v) / perV) : 0;
        if (ku || kv) {
          for (let i = 0; i < anchor; i++) if (g[i].projected) for (const p of g[i].pts) {
            p.u += ku * perU;
            p.v += kv * perV;
          }
        }
      }
    }
    if (groups.length < 2) return;
    const fixedIdx = Math.max(0, groups.findIndex((g) => g.some((c) => !c.projected)));
    const movable = groups.map((g, i) => i !== fixedIdx && g.every((c) => c.projected));
    const moves = [];
    for (const du of S.closedU ? [0, -1, 1] : [0]) for (const dv of S.closedV ? [0, -1, 1] : [0]) moves.push([du, dv]);
    const idx = groups.map((_, i) => i).filter((i) => movable[i]);
    if (!idx.length || idx.length > 4) return;
    const choice = new Array(groups.length).fill(0);
    let best = null, bestKey = -Infinity;
    let total = 1;
    for (let i = 0; i < idx.length; i++) total *= moves.length;
    for (let combo = 0; combo < total; combo++) {
      let c = combo;
      for (const gi of idx) {
        choice[gi] = c % moves.length;
        c = Math.floor(c / moves.length);
      }
      let area = 0, umin = Infinity, umax = -Infinity, vmin = Infinity, vmax = -Infinity;
      let first = null, last = null;
      for (let gi = 0; gi < groups.length; gi++) {
        const [mu, mv] = moves[choice[gi]];
        const ou = mu * perU, ov = mv * perV;
        for (const ch of groups[gi]) for (const p of ch.pts) {
          const u = p.u + ou, v = p.v + ov;
          if (last) area += last[0] * v - u * last[1];
          else first = [u, v];
          last = [u, v];
          if (u < umin) umin = u;
          if (u > umax) umax = u;
          if (v < vmin) vmin = v;
          if (v > vmax) vmax = v;
        }
      }
      area += last[0] * first[1] - first[0] * last[1];
      area *= 0.5;
      if (S.closedU && umax - umin > perU * (1 + 1e-9)) continue;
      if (S.closedV && vmax - vmin > perV * (1 + 1e-9)) continue;
      const signed = outer ? area : -area;
      if (!(signed > 0)) continue;
      if (signed > bestKey) {
        bestKey = signed;
        best = choice.slice();
      }
    }
    if (!best) return;
    for (let gi = 0; gi < groups.length; gi++) {
      const [mu, mv] = moves[best[gi]];
      if (!mu && !mv) continue;
      for (const ch of groups[gi]) for (const p of ch.pts) {
        p.u += mu * perU;
        p.v += mv * perV;
      }
    }
  }
  function shiftIntoDomain(pts, key, lo, hi) {
    const per = hi - lo;
    let mn = Infinity;
    for (const p of pts) if (p[key] < mn) mn = p[key];
    const k = Math.floor((mn - lo) / per + 1e-9);
    if (k) for (const p of pts) p[key] -= k * per;
  }
  function poleLine(S, u0, v0, u1, v1, pos, cosT) {
    const n = [0, 0, 0];
    const node = (u, v) => {
      surfaceNormal(S, u, v, n);
      return { pos, u, v, n: [n[0], n[1], n[2]] };
    };
    const A = node(u0, v0), B = node(u1, v1);
    const out = [A];
    const stack = [A, B];
    let guard = 0;
    while (stack.length) {
      const b = stack.pop(), a = stack.pop();
      const m = node(0.5 * (a.u + b.u), 0.5 * (a.v + b.v));
      const ix = a.n[0] + b.n[0], iy = a.n[1] + b.n[1], iz = a.n[2] + b.n[2];
      const il = Math.sqrt(ix * ix + iy * iy + iz * iz);
      const c = il > 0 ? (ix * m.n[0] + iy * m.n[1] + iz * m.n[2]) / il : -1;
      if (c < cosT && ++guard < 512) stack.push(m, b, a, m);
      else out.push(b);
    }
    return out;
  }
  function creaseChain(S, dir, c, o0, o1, chord, cosT) {
    const o = new Float64Array(9);
    const d = (dir ? S.v1 - S.v0 : S.u1 - S.u0) * 1e-9;
    const pt = (t) => {
      if (dir) evalSurface(S, t, c, o);
      else evalSurface(S, c, t, o);
      return [o[0], o[1], o[2]];
    };
    const nrm = (t, side) => {
      const n = [0, 0, 0];
      if (dir) surfaceNormal(S, t, c + side * d, n);
      else surfaceNormal(S, c + side * d, t, n);
      return n;
    };
    const node = (t) => ({ t, P: pt(t), nl: nrm(t, -1), nr: nrm(t, 1) });
    const A = node(o0), B = node(o1);
    const out = [o0];
    const stack = [A, B];
    let guard = 0;
    while (stack.length) {
      const b = stack.pop(), a = stack.pop();
      let split = false;
      for (const f of [0.5, 0.25, 0.75]) {
        const P = pt(a.t + (b.t - a.t) * f);
        const lx = a.P[0] + (b.P[0] - a.P[0]) * f, ly = a.P[1] + (b.P[1] - a.P[1]) * f, lz = a.P[2] + (b.P[2] - a.P[2]) * f;
        if (Math.sqrt(sq(P[0] - lx, P[1] - ly, P[2] - lz)) > chord) {
          split = true;
          break;
        }
      }
      const m = node(0.5 * (a.t + b.t));
      if (!split) {
        for (const [x, y, z] of [[a.nl, b.nl, m.nl], [a.nr, b.nr, m.nr]]) {
          const ix = x[0] + y[0], iy = x[1] + y[1], iz = x[2] + y[2];
          const il = Math.sqrt(ix * ix + iy * iy + iz * iz);
          if (!(il > 0) || (ix * z[0] + iy * z[1] + iz * z[2]) / il < cosT) {
            split = true;
            break;
          }
        }
      }
      if (split && ++guard < 1e5 && b.t - a.t > (o1 - o0) * 1e-9) stack.push(m, b, a, m);
      else out.push(b.t);
    }
    return out;
  }
  var probeO = new Float64Array(9);
  var probeN = [0, 0, 0];
  function meshFace(ctx, fi, edgeCuts) {
    const r = meshFaceFrom(ctx, fi, edgeCuts, 0);
    if (!ctx.refit || !r.refusal || !(r.refusal === CROSSES || r.refusal === SAME_UV)) return r;
    for (const refit of [1, 2]) {
      const again = meshFaceFrom(ctx, fi, edgeCuts, refit);
      if (!again.refusal) return again;
      if (!(again.refusal === CROSSES || again.refusal === SAME_UV)) break;
    }
    return r;
  }
  var CROSSES = "a trim boundary crosses another one in (u, v)";
  var SAME_UV = "two boundary points of different vertices fall on the same (u, v)";
  function meshFaceFrom(ctx, fi, edgeCuts, refit) {
    const face = ctx.body.faces[fi];
    const S = ctx.surfaces[face.surfaceIndex];
    const chordTol = ctx.faceChord[fi], cosTol = ctx.faceCos[fi], cosTol2 = ctx.faceCos2[fi];
    const built = buildLoops(ctx, fi, edgeCuts, refit);
    if (built.refusal) return { refusal: built.refusal };
    const loops = built.loops;
    let ua = Infinity, ub = -Infinity, va = Infinity, vb = -Infinity;
    for (const l of loops) for (const p of l) {
      if (p.u < ua) ua = p.u;
      if (p.u > ub) ub = p.u;
      if (p.v < va) va = p.v;
      if (p.v > vb) vb = p.v;
    }
    let su = 0, sv = 0;
    for (let i = 0; i < 5; i++) for (let j = 0; j < 5; j++) {
      evalSurface(S, ua + (ub - ua) * (i + 0.5) / 5, va + (vb - va) * (j + 0.5) / 5, probeO);
      su += Math.sqrt(probeO[3] * probeO[3] + probeO[4] * probeO[4] + probeO[5] * probeO[5]);
      sv += Math.sqrt(probeO[6] * probeO[6] + probeO[7] * probeO[7] + probeO[8] * probeO[8]);
    }
    su /= 25;
    sv /= 25;
    if (!(su > 0) && !(sv > 0)) return { refusal: "the surface has no extent over the trimmed region" };
    if (!(su > 0)) su = sv;
    if (!(sv > 0)) sv = su;
    const uc = 0.5 * (ua + ub), vc = 0.5 * (va + vb);
    const toX = (u) => (u - uc) * su, toY = (v) => (v - vc) * sv;
    let nBoundary = 0;
    for (const l of loops) nBoundary += l.length;
    const cdt = new CDT2D(nBoundary + 16);
    cdt.initBox(toX(ua), toY(va), toX(ub), toY(vb));
    let attrCap = nBoundary * 4 + 64;
    let AU = new Float64Array(attrCap), AV = new Float64Array(attrCap), AP = new Int32Array(attrCap), AN = new Float64Array(attrCap * 3);
    const growAttr = (n) => {
      if (n <= attrCap) return;
      let c = attrCap * 2;
      while (c < n) c *= 2;
      const nu = new Float64Array(c);
      nu.set(AU);
      AU = nu;
      const nv = new Float64Array(c);
      nv.set(AV);
      AV = nv;
      const np = new Int32Array(c);
      np.set(AP);
      AP = np;
      const nn = new Float64Array(c * 3);
      nn.set(AN);
      AN = nn;
      attrCap = c;
    };
    const setAttr = (id, u, v, pos, n) => {
      growAttr(id + 1);
      AU[id] = u;
      AV[id] = v;
      AP[id] = pos;
      AN[3 * id] = n[0];
      AN[3 * id + 1] = n[1];
      AN[3 * id + 2] = n[2];
    };
    const loopIds = [];
    for (const l of loops) {
      const ids = [];
      for (const p of l) {
        const before = cdt.nv;
        const id = cdt.insertPoint(toX(p.u), toY(p.v));
        if (id < before) {
          if (AP[id] !== p.pos) return { refusal: SAME_UV };
        } else setAttr(id, p.u, p.v, p.pos, p.n);
        if (!ids.length || ids[ids.length - 1] !== id) ids.push(id);
      }
      if (ids.length > 1 && ids[0] === ids[ids.length - 1]) ids.pop();
      loopIds.push(ids);
    }
    for (const ids of loopIds) {
      for (let i = 0; i < ids.length; i++) {
        if (!cdt.insertSegment(ids[i], ids[(i + 1) % ids.length])) return { refusal: CROSSES };
      }
    }
    cdt.classify();
    cdt.delaunayAll();
    const local = [];
    let AK = new Uint8Array(attrCap);
    const creaseLines = [];
    for (const c of S.creaseU) if (c > ua && c < ub) creaseLines.push([0, c]);
    for (const c of S.creaseV) if (c > va && c < vb) creaseLines.push([1, c]);
    let creaseEdges = 0;
    if (creaseLines.length) {
      const epsU = (S.u1 - S.u0) * 1e-11, epsV = (S.v1 - S.v0) * 1e-11;
      const n3 = [0, 0, 0];
      const addPoint = (u, v) => {
        const before = cdt.nv;
        const id = cdt.insertPoint(toX(u), toY(v));
        if (id >= before) {
          evalSurface(S, u, v, probeO);
          local.push(probeO[0], probeO[1], probeO[2]);
          surfaceNormal(S, u, v, n3);
          setAttr(id, u, v, ~(local.length / 3 - 1), n3);
        }
        return id;
      };
      for (const [dir, c] of creaseLines) {
        const eps = dir ? epsV : epsU;
        const lo = dir ? ua : va, hi = dir ? ub : vb;
        const stations = [];
        for (let id = 4; id < cdt.nv; id++) {
          if (Math.abs((dir ? AV[id] : AU[id]) - c) <= eps) stations.push(dir ? AU[id] : AV[id]);
        }
        for (const [d2, c2] of creaseLines) if (d2 !== dir && c2 > lo && c2 < hi) stations.push(c2);
        stations.sort((x, y) => x - y);
        for (let i = 0; i + 1 < stations.length; i++) {
          const o0 = stations[i], o1 = stations[i + 1];
          if (!(o1 > o0)) continue;
          const om = 0.5 * (o0 + o1);
          const loc = cdt.locate(toX(dir ? om : c), toY(dir ? c : om));
          if (!loc || !cdt.inside[loc.t] || loc.onVertex) continue;
          if (loc.edge >= 0 && cdt.C[3 * loc.t + loc.edge] === 1) continue;
          const os = creaseChain(S, dir, c, o0, o1, chordTol, cosTol);
          let prev = -1;
          for (const o of os) {
            const id = addPoint(dir ? o : c, dir ? c : o);
            if (prev >= 0 && prev !== id) {
              if (cdt.insertSegment(prev, id, 2)) creaseEdges++;
            }
            prev = id;
          }
        }
      }
      growAttr(cdt.nv);
      if (AK.length < attrCap) {
        const k2 = new Uint8Array(attrCap);
        k2.set(AK);
        AK = k2;
      }
      for (let id = 4; id < cdt.nv; id++) {
        for (const [dir, c] of creaseLines) if (Math.abs((dir ? AV[id] : AU[id]) - c) <= (dir ? epsV : epsU)) AK[id] |= dir ? 2 : 1;
      }
    }
    const cornerNormal = (id, cu, cv, out) => {
      if (!AK[id]) {
        out[0] = AN[3 * id];
        out[1] = AN[3 * id + 1];
        out[2] = AN[3 * id + 2];
        return;
      }
      surfaceNormal(S, AU[id] + (cu - AU[id]) * 1e-6, AV[id] + (cv - AV[id]) * 1e-6, out);
    };
    const na = [0, 0, 0], nb = [0, 0, 0], nc = [0, 0, 0];
    let triErr = new Float64Array(cdt.nt + 64), triCos = new Float64Array(cdt.nt + 64);
    const growTri = (n) => {
      if (n <= triErr.length) return;
      let c = triErr.length * 2;
      while (c < n) c *= 2;
      const a = new Float64Array(c);
      a.set(triErr);
      triErr = a;
      const b = new Float64Array(c);
      b.set(triCos);
      triCos = b;
    };
    const posOf = (id, out) => {
      const p = AP[id];
      if (p >= 0) {
        out[0] = ctx.positions[3 * p];
        out[1] = ctx.positions[3 * p + 1];
        out[2] = ctx.positions[3 * p + 2];
      } else {
        const k = 3 * ~p;
        out[0] = local[k];
        out[1] = local[k + 1];
        out[2] = local[k + 2];
      }
    };
    const pa = [0, 0, 0], pb = [0, 0, 0], pc = [0, 0, 0];
    const queue = [];
    let queued = new Uint8Array(cdt.nt + 64);
    const enqueue = (t) => {
      if (t >= queued.length) {
        let c = queued.length * 2;
        while (c <= t) c *= 2;
        const q = new Uint8Array(c);
        q.set(queued);
        queued = q;
      }
      if (!cdt.inside[t] || queued[t]) return;
      queued[t] = 1;
      queue.push(t);
    };
    for (let t = 0; t < cdt.nt; t++) enqueue(t);
    const area0 = (toX(ub) - toX(ua)) * (toY(vb) - toY(va));
    const areaFloor = area0 > 0 ? area0 * 1e-14 : 0;
    const maxVerts = ctx.maxFaceVertices;
    let capped = false, floorHits = 0;
    const cand = { kind: 0, edge: -1, u: 0, v: 0, n: [0, 0, 0], p: [0, 0, 0], score: 0 };
    let head = 0;
    while (head < queue.length) {
      const t = queue[head++];
      queued[t] = 0;
      if (!cdt.inside[t]) continue;
      growTri(cdt.nt);
      const k = 3 * t;
      const a = cdt.V[k], b = cdt.V[k + 1], c = cdt.V[k + 2];
      posOf(a, pa);
      posOf(b, pb);
      posOf(c, pc);
      const tcu = (AU[a] + AU[b] + AU[c]) / 3, tcv = (AV[a] + AV[b] + AV[c]) / 3;
      const creased = AK[a] || AK[b] || AK[c];
      cornerNormal(a, tcu, tcv, na);
      cornerNormal(b, tcu, tcv, nb);
      cornerNormal(c, tcu, tcv, nc);
      let worstErr = 0, worstCos = 1;
      cand.score = 0;
      cand.kind = 0;
      for (let e = 0; e < 4; e++) {
        let u, v, lx, ly, lz, ix, iy, iz;
        if (e < 3) {
          const i0 = cdt.V[k + e], i1 = cdt.V[k + (e + 1) % 3];
          const P0 = e === 0 ? pa : e === 1 ? pb : pc, P1 = e === 0 ? pb : e === 1 ? pc : pa;
          u = 0.5 * (AU[i0] + AU[i1]);
          v = 0.5 * (AV[i0] + AV[i1]);
          lx = 0.5 * (P0[0] + P1[0]);
          ly = 0.5 * (P0[1] + P1[1]);
          lz = 0.5 * (P0[2] + P1[2]);
          const N0 = e === 0 ? na : e === 1 ? nb : nc, N1 = e === 0 ? nb : e === 1 ? nc : na;
          ix = N0[0] + N1[0];
          iy = N0[1] + N1[1];
          iz = N0[2] + N1[2];
        } else {
          u = (AU[a] + AU[b] + AU[c]) / 3;
          v = (AV[a] + AV[b] + AV[c]) / 3;
          lx = (pa[0] + pb[0] + pc[0]) / 3;
          ly = (pa[1] + pb[1] + pc[1]) / 3;
          lz = (pa[2] + pb[2] + pc[2]) / 3;
          ix = na[0] + nb[0] + nc[0];
          iy = na[1] + nb[1] + nc[1];
          iz = na[2] + nb[2] + nc[2];
        }
        if (creased) surfaceNormal(S, u + (tcu - u) * 1e-6, v + (tcv - v) * 1e-6, probeN, probeO);
        else surfaceNormal(S, u, v, probeN, probeO);
        if (creased) evalSurface(S, u, v, probeO);
        const err = Math.sqrt(sq(probeO[0] - lx, probeO[1] - ly, probeO[2] - lz));
        const il = Math.sqrt(ix * ix + iy * iy + iz * iz);
        const cs = il > 0 ? (ix * probeN[0] + iy * probeN[1] + iz * probeN[2]) / il : -1;
        if (err > worstErr) worstErr = err;
        if (cs < worstCos) worstCos = cs;
        const constrained = e < 3 && cdt.C[k + e];
        if (constrained) continue;
        const score = Math.max(err / chordTol, (1 - cs) / (1 - cosTol));
        if (score > 1 && score > cand.score) {
          cand.score = score;
          cand.kind = e < 3 ? 1 : 2;
          cand.edge = e;
          cand.u = u;
          cand.v = v;
          cand.p[0] = probeO[0];
          cand.p[1] = probeO[1];
          cand.p[2] = probeO[2];
          cand.n[0] = probeN[0];
          cand.n[1] = probeN[1];
          cand.n[2] = probeN[2];
        }
      }
      triErr[t] = worstErr;
      triCos[t] = worstCos;
      if (!cand.kind) {
        const dab = na[0] * nb[0] + na[1] * nb[1] + na[2] * nb[2];
        const dbc = nb[0] * nc[0] + nb[1] * nc[1] + nb[2] * nc[2];
        const dca = nc[0] * na[0] + nc[1] * na[1] + nc[2] * na[2];
        const dmin = Math.min(dab, dbc, dca);
        if (dmin < cosTol2) {
          const e = dab === dmin ? 0 : dbc === dmin ? 1 : 2;
          const i0 = cdt.V[k + e], i1 = cdt.V[k + (e + 1) % 3];
          if (!cdt.C[k + e]) {
            cand.kind = 1;
            cand.edge = e;
            cand.u = 0.5 * (AU[i0] + AU[i1]);
            cand.v = 0.5 * (AV[i0] + AV[i1]);
          } else {
            cand.kind = 2;
            cand.u = tcu;
            cand.v = tcv;
          }
          evalSurface(S, cand.u, cand.v, probeO);
          cand.p[0] = probeO[0];
          cand.p[1] = probeO[1];
          cand.p[2] = probeO[2];
          surfaceNormal(S, cand.u, cand.v, cand.n);
          if (triCos[t] > dmin) triCos[t] = dmin;
        }
      }
      if (!cand.kind) continue;
      const X = cdt.X, Y = cdt.Y;
      const ar = 0.5 * Math.abs((X[b] - X[a]) * (Y[c] - Y[a]) - (X[c] - X[a]) * (Y[b] - Y[a]));
      if (ar <= areaFloor) {
        floorHits++;
        continue;
      }
      if (cdt.nv >= maxVerts) {
        capped = true;
        continue;
      }
      let placed = false;
      {
        const ax = X[a], ay = Y[a], bx = X[b] - ax, by = Y[b] - ay, cx = X[c] - ax, cy = Y[c] - ay;
        const dd = 2 * (bx * cy - by * cx);
        if (dd > 0) {
          const b2 = bx * bx + by * by, c2 = cx * cx + cy * cy;
          const ox = (cy * b2 - by * c2) / dd, oy = (bx * c2 - cx * b2) / dd;
          const px = ax + ox, py = ay + oy;
          const loc = cdt.locateFrom(t, px, py);
          if (loc && cdt.inside[loc.t]) {
            const lk = 3 * loc.t;
            const r2 = ox * ox + oy * oy;
            let crowded = false;
            for (let q = 0; q < 3 && !crowded; q++) {
              const w = cdt.V[lk + q];
              const ex = X[w] - px, ey = Y[w] - py;
              if (ex * ex + ey * ey < r2 * 0.0625) crowded = true;
            }
            if (!crowded && !(loc.edge >= 0 && cdt.C[lk + loc.edge])) {
              const u = px / su + uc, v = py / sv + vc;
              surfaceNormal(S, u, v, probeN, probeO);
              const id = cdt.addVertex(px, py);
              local.push(probeO[0], probeO[1], probeO[2]);
              setAttr(id, u, v, ~(local.length / 3 - 1), probeN);
              cdt.touched.length = 0;
              if (loc.edge >= 0) cdt.splitEdge(loc.t, loc.edge, id);
              else cdt.splitTriangle(loc.t, id);
              placed = true;
            }
          }
        }
      }
      if (!placed) {
        const id = cdt.addVertex(toX(cand.u), toY(cand.v));
        local.push(cand.p[0], cand.p[1], cand.p[2]);
        setAttr(id, cand.u, cand.v, ~(local.length / 3 - 1), cand.n);
        cdt.touched.length = 0;
        if (cand.kind === 2) cdt.splitTriangle(t, id);
        else {
          const e = cand.edge;
          const i0 = cdt.V[k + e], i1 = cdt.V[k + (e + 1) % 3];
          const o = orient2dSign(X[i0], Y[i0], X[i1], Y[i1], X[id], Y[id]);
          if (o === 0) cdt.splitEdge(t, e, id);
          else if (o > 0) cdt.splitTriangle(t, id);
          else {
            cdt.splitTriangle(cdt.N[k + e], id);
          }
        }
      }
      for (const tt of cdt.touched) enqueue(tt);
    }
    const vmap = new Int32Array(cdt.nv).fill(-1);
    const sideMap = /* @__PURE__ */ new Map();
    const verts = [];
    const tris = [];
    const nTmp3 = [0, 0, 0];
    const vertexOf = (id, cu, cv) => {
      if (!AK[id]) {
        if (vmap[id] < 0) {
          vmap[id] = verts.length;
          verts.push({ id, n: [AN[3 * id], AN[3 * id + 1], AN[3 * id + 2]] });
        }
        return vmap[id];
      }
      const side = (AK[id] & 1 ? cu > AU[id] ? 1 : 0 : 0) | (AK[id] & 2 ? cv > AV[id] ? 2 : 0 : 0);
      const key = id * 4 + side;
      if (!sideMap.has(key)) {
        cornerNormal(id, cu, cv, nTmp3);
        sideMap.set(key, verts.length);
        verts.push({ id, n: [nTmp3[0], nTmp3[1], nTmp3[2]] });
      }
      return sideMap.get(key);
    };
    let maxErr = 0, minCos = 1;
    for (let t = 0; t < cdt.nt; t++) {
      if (!cdt.inside[t]) continue;
      const k = 3 * t;
      const a = cdt.V[k], b = cdt.V[k + 1], c = cdt.V[k + 2];
      const qa = AP[a], qb = AP[b], qc = AP[c];
      if (qa === qb || qb === qc || qa === qc) continue;
      if (triErr[t] > maxErr) maxErr = triErr[t];
      if (triCos[t] < minCos) minCos = triCos[t];
      const cu = (AU[a] + AU[b] + AU[c]) / 3, cv = (AV[a] + AV[b] + AV[c]) / 3;
      tris.push(vertexOf(a, cu, cv), vertexOf(b, cu, cv), vertexOf(c, cu, cv));
    }
    return {
      verts: verts.map(({ id, n }) => ({ pos: AP[id], u: AU[id], v: AV[id], n })),
      tris,
      local,
      maxErr,
      minCos,
      capped,
      floorHits,
      creaseEdges
    };
  }
  function tessellateBrep(body, opts = {}) {
    const errs = validateExchangeBody(body);
    if (errs.length) throw new Error(`tessellateBrep: refused \u2014 ${errs[0]}`);
    const ctx = prepareBody(body, opts);
    ctx.maxFaceVertices = opts.maxFaceVertices ?? 2e6;
    ctx.maxEdgeSamples = opts.maxEdgeSamples ?? 2e5;
    ctx.refit = opts.refit !== false;
    const edgeCuts = new Array(ctx.nE).fill(null);
    let edgesCapped = 0;
    for (let ei = 0; ei < ctx.nE; ei++) {
      const cut2 = cutEdge(ctx, ei);
      if (!cut2) continue;
      for (const s of cut2.samples) if (s.pos < 0) {
        s.pos = ctx.positions.length / 3;
        ctx.positions.push(s.P[0], s.P[1], s.P[2]);
      }
      if (cut2.capped) edgesCapped++;
      edgeCuts[ei] = cut2;
    }
    const order = opts.order ? Array.from(opts.order) : Array.from({ length: ctx.nF }, (_, i) => i);
    if (order.length !== ctx.nF || new Set(order).size !== ctx.nF || order.some((i) => !(i >= 0 && i < ctx.nF))) throw new Error("tessellateBrep: order must be a permutation of the face indices");
    const faceOut = new Array(ctx.nF);
    for (const fi of order) faceOut[fi] = meshFace(ctx, fi, edgeCuts);
    const basePos = ctx.positions.length / 3;
    let nPos = basePos, nV = 0, nT = 0;
    for (const fo of faceOut) if (!fo.refusal) {
      nPos += fo.local.length / 3;
      nV += fo.verts.length;
      nT += fo.tris.length / 3;
    }
    const positions = new Float64Array(nPos * 3);
    positions.set(ctx.positions);
    const vertexPosition = new Uint32Array(nV), normals = new Float64Array(nV * 3), uvs = new Float64Array(nV * 2), vertexFace = new Uint32Array(nV);
    const triangles = new Uint32Array(nT * 3), triangleFace = new Uint32Array(nT);
    let pBase = basePos, vBase = 0, tBase = 0;
    let maxChord = 0, minCos = 1;
    const faces = [], refusedFaces = [];
    for (let fi = 0; fi < ctx.nF; fi++) {
      const fo = faceOut[fi];
      if (fo.refusal) {
        refusedFaces.push({ face: fi, reason: fo.refusal });
        faces.push({ triangles: 0, refused: fo.refusal });
        continue;
      }
      positions.set(fo.local, pBase * 3);
      const rev = !!ctx.body.faces[fi].reversed;
      const sgn = rev ? -1 : 1;
      for (let i = 0; i < fo.verts.length; i++) {
        const v = fo.verts[i], o = vBase + i;
        vertexPosition[o] = v.pos >= 0 ? v.pos : pBase + ~v.pos;
        normals[3 * o] = sgn * v.n[0];
        normals[3 * o + 1] = sgn * v.n[1];
        normals[3 * o + 2] = sgn * v.n[2];
        uvs[2 * o] = v.u;
        uvs[2 * o + 1] = v.v;
        vertexFace[o] = fi;
      }
      const nt = fo.tris.length / 3;
      for (let i = 0; i < nt; i++) {
        const o = 3 * (tBase + i);
        triangles[o] = vBase + fo.tris[3 * i];
        triangles[o + 1] = vBase + fo.tris[3 * i + (rev ? 2 : 1)];
        triangles[o + 2] = vBase + fo.tris[3 * i + (rev ? 1 : 2)];
        triangleFace[tBase + i] = fi;
      }
      if (fo.maxErr > maxChord) maxChord = fo.maxErr;
      if (fo.minCos < minCos) minCos = fo.minCos;
      faces.push({ triangles: nt, vertices: fo.verts.length, maxChord: fo.maxErr, maxAngleDeg: cosToDeg(fo.minCos), capped: fo.capped, floorHits: fo.floorHits, creaseEdges: fo.creaseEdges });
      pBase += fo.local.length / 3;
      vBase += fo.verts.length;
      tBase += nt;
    }
    const mesh = { positions, vertexPosition, normals, uvs, vertexFace, triangles, triangleFace };
    const topo = brepMeshTopology(mesh);
    mesh.report = {
      triangles: nT,
      vertices: nV,
      positions: nPos,
      edges: edgeCuts.filter(Boolean).length,
      chord: ctx.chord,
      angle: ctx.angle,
      maxChord,
      maxAngleDeg: cosToDeg(minCos),
      nakedEdges: topo.nakedEdges,
      nonManifoldEdges: topo.nonManifoldEdges,
      misorientedEdges: topo.misorientedEdges,
      refusedFaces,
      edgesCapped,
      faces,
      edgeSamples: Uint32Array.from(edgeCuts, (c) => c ? c.samples.length : 0)
    };
    return mesh;
  }
  function cosToDeg(c) {
    if (!(c < 1)) return 0;
    if (c <= -1) return 180;
    return detDegrees(detAngleBetween([1, 0, 0], [c, Math.sqrt(1 - c * c), 0]));
  }
  function brepMeshTopology(mesh) {
    const tri = mesh.triangles, vp = mesh.vertexPosition;
    const nT = tri.length / 3;
    const nP = mesh.positions.length / 3;
    const fwd = /* @__PURE__ */ new Map(), bwd = /* @__PURE__ */ new Map();
    const key = (a, b) => a * nP + b;
    for (let t = 0; t < nT; t++) {
      for (let e = 0; e < 3; e++) {
        const a = vp[tri[3 * t + e]], b = vp[tri[3 * t + (e + 1) % 3]];
        if (a < b) fwd.set(key(a, b), (fwd.get(key(a, b)) || 0) + 1);
        else bwd.set(key(b, a), (bwd.get(key(b, a)) || 0) + 1);
      }
    }
    let naked = 0, nonManifold = 0, misoriented = 0;
    const allKeys = /* @__PURE__ */ new Set([...fwd.keys(), ...bwd.keys()]);
    for (const k of allKeys) {
      const f = fwd.get(k) || 0, b = bwd.get(k) || 0;
      const n = f + b;
      if (n === 1) naked++;
      else if (n > 2) nonManifold++;
      else if (n === 2 && (f === 2 || b === 2)) misoriented++;
    }
    const parent = new Int32Array(nP);
    for (let i = 0; i < nP; i++) parent[i] = i;
    const find = (x) => {
      while (parent[x] !== x) {
        parent[x] = parent[parent[x]];
        x = parent[x];
      }
      return x;
    };
    const used = new Uint8Array(nP);
    for (let t = 0; t < nT; t++) {
      const a = vp[tri[3 * t]], b = vp[tri[3 * t + 1]], c = vp[tri[3 * t + 2]];
      used[a] = used[b] = used[c] = 1;
      const ra = find(a), rb = find(b), rc = find(c);
      const m = Math.min(ra, rb, rc);
      parent[ra] = m;
      parent[rb] = m;
      parent[rc] = m;
    }
    const comp = /* @__PURE__ */ new Map();
    const get = (r) => {
      if (!comp.has(r)) comp.set(r, { vertices: 0, edges: 0, faces: 0, euler: 0 });
      return comp.get(r);
    };
    for (let i = 0; i < nP; i++) if (used[i]) get(find(i)).vertices++;
    for (let t = 0; t < nT; t++) get(find(vp[tri[3 * t]])).faces++;
    for (const k of allKeys) get(find(Math.floor(k / nP))).edges++;
    const components = [...comp.keys()].sort((x, y) => x - y).map((r) => {
      const c = comp.get(r);
      c.euler = c.vertices - c.edges + c.faces;
      return c;
    });
    return { nakedEdges: naked, nonManifoldEdges: nonManifold, misorientedEdges: misoriented, components };
  }

  // ../../UnRest/centina/release/centina-tess-c1/kernel/vec3.mjs
  function sub(a, b) {
    return [a[0] - b[0], a[1] - b[1], a[2] - b[2]];
  }
  function dot(a, b) {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
  }

  // ../../UnRest/centina/release/centina-tess-c1/kernel/curve.mjs
  function toHomogeneous(ctrlPts) {
    return ctrlPts.map(([x, y, z, w]) => [x * w, y * w, z * w, w]);
  }
  function lastIndex(crv) {
    return crv.ctrlPts.length - 1;
  }
  function curvePointHomogeneous(crv, u) {
    assertCurve(crv, "curvePoint");
    const uMin = crv.knots[0], uMax = crv.knots[crv.knots.length - 1];
    const span0 = uMax - uMin;
    if (!(u >= uMin - span0 * 1e-9 && u <= uMax + span0 * 1e-9)) {
      throw new Error(`curvePoint: u = ${u} is outside the curve's domain [${uMin}, ${uMax}] \u2014 a NURBS curve is not defined there, and evaluating anyway returns a plausible-looking point that means nothing`);
    }
    const { degree: p, knots: U } = crv;
    const Pw = toHomogeneous(crv.ctrlPts);
    const n = lastIndex(crv);
    const span = findSpan(n, p, u, U);
    const N2 = basisFuns(span, u, p, U);
    const Cw = [0, 0, 0, 0];
    for (let i = 0; i <= p; i++) {
      const cp = Pw[span - p + i];
      for (let k = 0; k < 4; k++) Cw[k] += N2[i] * cp[k];
    }
    return Cw;
  }
  function assertCurve(crv, fn = "this function") {
    if (!crv || typeof crv !== "object") throw new Error(`${fn}: expected a curve object { degree, knots, ctrlPts }, got ${crv === null ? "null" : typeof crv}`);
    if (!Array.isArray(crv.knots) || crv.knots.length < 2) throw new Error(`${fn}: the curve has no usable knot vector \u2014 expected { degree, knots, ctrlPts }`);
    if (!Array.isArray(crv.ctrlPts) || crv.ctrlPts.length < 1) throw new Error(`${fn}: the curve has no control points \u2014 expected { degree, knots, ctrlPts }`);
    if (!Number.isFinite(crv.degree)) throw new Error(`${fn}: the curve has no degree \u2014 expected { degree, knots, ctrlPts }`);
    return crv;
  }
  function curvePoint(crv, u) {
    const Cw = curvePointHomogeneous(crv, u);
    return [Cw[0] / Cw[3], Cw[1] / Cw[3], Cw[2] / Cw[3]];
  }

  // ../../UnRest/centina/release/centina-tess-c1/kernel/surface.mjs
  function toHomogeneousNet(ctrlNet) {
    return ctrlNet.map((row) => row.map(([x, y, z, w]) => [x * w, y * w, z * w, w]));
  }
  function surfacePointHomogeneous(srf, u, v) {
    assertSurface(srf, "surfacePoint");
    const { degU: p, degV: q, knotsU: U, knotsV: V } = srf;
    const Pw = toHomogeneousNet(srf.ctrlNet);
    const n = Pw.length - 1;
    const m = Pw[0].length - 1;
    const uspan = findSpan(n, p, u, U);
    const Nu = basisFuns(uspan, u, p, U);
    const vspan = findSpan(m, q, v, V);
    const Nv = basisFuns(vspan, v, q, V);
    const temp = [];
    for (let l = 0; l <= q; l++) {
      const s = [0, 0, 0, 0];
      for (let k = 0; k <= p; k++) {
        const cp = Pw[uspan - p + k][vspan - q + l];
        for (let c = 0; c < 4; c++) s[c] += Nu[k] * cp[c];
      }
      temp.push(s);
    }
    const Sw = [0, 0, 0, 0];
    for (let l = 0; l <= q; l++) {
      for (let c = 0; c < 4; c++) Sw[c] += Nv[l] * temp[l][c];
    }
    return Sw;
  }
  function assertSurface(srf, fn = "this function") {
    if (!srf || typeof srf !== "object") throw new Error(`${fn}: expected a surface object { degU, knotsU, degV, knotsV, ctrlNet }, got ${srf === null ? "null" : typeof srf}`);
    if (!Array.isArray(srf.knotsU) || !Array.isArray(srf.knotsV)) throw new Error(`${fn}: the surface has no usable knot vectors \u2014 expected { degU, knotsU, degV, knotsV, ctrlNet }`);
    if (!Array.isArray(srf.ctrlNet) || !Array.isArray(srf.ctrlNet[0])) throw new Error(`${fn}: the surface has no control net \u2014 expected ctrlNet indexed [u][v]`);
    if (!Number.isFinite(srf.degU) || !Number.isFinite(srf.degV)) throw new Error(`${fn}: the surface has no degrees \u2014 expected { degU, degV }`);
    return srf;
  }
  function surfacePoint(srf, u, v) {
    const Sw = surfacePointHomogeneous(srf, u, v);
    return [Sw[0] / Sw[3], Sw[1] / Sw[3], Sw[2] / Sw[3]];
  }
  function surfaceClosure(srf, tol = 1e-6) {
    const net = srf.ctrlNet;
    const nu = net.length, nv = net[0].length;
    const same = (a, b) => Math.hypot(a[0] - b[0], a[1] - b[1], a[2] - b[2]) <= tol && Math.abs(a[3] - b[3]) <= tol;
    let closedU = true;
    for (let j = 0; j < nv; j++) if (!same(net[0][j], net[nu - 1][j])) {
      closedU = false;
      break;
    }
    let closedV = true;
    for (let i = 0; i < nu; i++) if (!same(net[i][0], net[i][nv - 1])) {
      closedV = false;
      break;
    }
    return { closedU, closedV };
  }
  function surfacePointAndPartials(srf, u, v) {
    const { degU: p, degV: q, knotsU: U, knotsV: V } = srf;
    const Pw = toHomogeneousNet(srf.ctrlNet);
    const n = Pw.length - 1;
    const m = Pw[0].length - 1;
    const uspan = findSpan(n, p, u, U);
    const dersU = dersBasisFuns(uspan, u, p, 1, U);
    const vspan = findSpan(m, q, v, V);
    const dersV = dersBasisFuns(vspan, v, q, 1, V);
    const Sw = [0, 0, 0, 0], Swu = [0, 0, 0, 0], Swv = [0, 0, 0, 0];
    for (let k = 0; k <= p; k++) {
      for (let l = 0; l <= q; l++) {
        const cp = Pw[uspan - p + k][vspan - q + l];
        const Nu0 = dersU[0][k], Nu1 = dersU[1][k];
        const Nv0 = dersV[0][l], Nv1 = dersV[1][l];
        for (let c = 0; c < 4; c++) {
          Sw[c] += Nu0 * Nv0 * cp[c];
          Swu[c] += Nu1 * Nv0 * cp[c];
          Swv[c] += Nu0 * Nv1 * cp[c];
        }
      }
    }
    const w = Sw[3];
    const point = [Sw[0] / w, Sw[1] / w, Sw[2] / w];
    const su = [(Swu[0] - Swu[3] * point[0]) / w, (Swu[1] - Swu[3] * point[1]) / w, (Swu[2] - Swu[3] * point[2]) / w];
    const sv = [(Swv[0] - Swv[3] * point[0]) / w, (Swv[1] - Swv[3] * point[1]) / w, (Swv[2] - Swv[3] * point[2]) / w];
    return { point, su, sv };
  }
  function wrapParam(t, tMin, tMax, closed) {
    const span = tMax - tMin;
    if (!closed || span <= 0) return Math.max(tMin, Math.min(tMax, t));
    let r = (t - tMin) % span;
    if (r < 0) r += span;
    return tMin + r;
  }
  function escapeDegeneratePoint(srf, targetPt, u, v, curDistSq, Juu, Jvv, closedU, closedV) {
    if (Juu < 1e-14 && Jvv < 1e-14) return null;
    const uMin = srf.knotsU[0], uMax = srf.knotsU[srf.knotsU.length - 1];
    const vMin = srf.knotsV[0], vMax = srf.knotsV[srf.knotsV.length - 1];
    const liveIsU = Juu >= Jvv;
    const liveMin = liveIsU ? uMin : vMin, liveMax = liveIsU ? uMax : vMax;
    const deadMin = liveIsU ? vMin : uMin, deadMax = liveIsU ? vMax : uMax;
    const here = liveIsU ? u : v;
    const inward = here - liveMin < (liveMax - liveMin) * 0.5 ? 1 : -1;
    const stepped = wrapParam(here + inward * (liveMax - liveMin) * 1e-3, liveMin, liveMax, liveIsU ? closedU : closedV);
    let bestDead = null, bestDistSq = curDistSq;
    for (let k = 0; k < 24; k++) {
      const dead = deadMin + (deadMax - deadMin) * (k / 24);
      const p = liveIsU ? surfacePoint(srf, stepped, dead) : surfacePoint(srf, dead, stepped);
      const dx = p[0] - targetPt[0], dy = p[1] - targetPt[1], dz = p[2] - targetPt[2];
      const d = dx * dx + dy * dy + dz * dz;
      if (d < bestDistSq) {
        bestDistSq = d;
        bestDead = dead;
      }
    }
    if (bestDead === null) return null;
    return liveIsU ? { u: stepped, v: bestDead, distSq: bestDistSq } : { u: bestDead, v: stepped, distSq: bestDistSq };
  }

  // ../../UnRest/centina/release/centina-tess-c1/kernel/trim.mjs
  function refineClosestPointOnSurface(srf, targetPt, u0, v0) {
    const uMin = srf.knotsU[0], uMax = srf.knotsU[srf.knotsU.length - 1];
    const vMin = srf.knotsV[0], vMax = srf.knotsV[srf.knotsV.length - 1];
    const { closedU, closedV } = surfaceClosure(srf);
    const distSq = (p) => {
      const d = sub(p, targetPt);
      return dot(d, d);
    };
    let u = wrapParam(u0, uMin, uMax, closedU), v = wrapParam(v0, vMin, vMax, closedV);
    let curDistSq = distSq(surfacePointAndPartials(srf, u, v).point);
    for (let iter = 0; iter < 20; iter++) {
      const { point, su, sv } = surfacePointAndPartials(srf, u, v);
      const r = sub(point, targetPt);
      const Juu = dot(su, su), Juv = dot(su, sv), Jvv = dot(sv, sv);
      const bu = dot(su, r), bv = dot(sv, r);
      const det = Juu * Jvv - Juv * Juv;
      if (Math.abs(det) < 1e-14) {
        const esc = escapeDegeneratePoint(srf, targetPt, u, v, curDistSq, Juu, Jvv, closedU, closedV);
        if (!esc) break;
        u = esc.u;
        v = esc.v;
        curDistSq = esc.distSq;
        continue;
      }
      const du = -(Jvv * bu - Juv * bv) / det;
      const dv = -(Juu * bv - Juv * bu) / det;
      let accepted = false, didConverge = false;
      for (let bt = 0, step = 1; bt < 5; bt++, step *= 0.5) {
        const uNext = wrapParam(u + du * step, uMin, uMax, closedU);
        const vNext = wrapParam(v + dv * step, vMin, vMax, closedV);
        const nextPt = surfacePointAndPartials(srf, uNext, vNext).point;
        const nextDistSq = distSq(nextPt);
        if (nextDistSq <= curDistSq + 1e-12) {
          didConverge = Math.abs(uNext - u) < 1e-10 && Math.abs(vNext - v) < 1e-10;
          u = uNext;
          v = vNext;
          curDistSq = nextDistSq;
          accepted = true;
          break;
        }
      }
      if (!accepted || didConverge) break;
    }
    return { u, v, distance: Math.sqrt(curDistSq) };
  }

  // centina/exact_entry.mjs
  var centina = define_CENTINA_default;
  var recordVersion = 1;
  var num = (x) => typeof x === "number" && Number.isFinite(x) ? x : null;
  var N = (x) => x === null ? NaN : x;
  var firstLine = (s) => String(s || "").split("\n").map((l) => l.trim()).find((l) => l) || "";
  var msg = (e) => String(e && e.message || e);
  function listOf(lst, f) {
    const out = [];
    for (let i = 0; i < lst.count; i++) out.push(f(lst.get(i), i));
    return out;
  }
  function free(o) {
    try {
      if (o && o.delete) o.delete();
    } catch (_) {
    }
  }
  function mirrorCurve(nc) {
    if (!nc) return null;
    const k = listOf(nc.knots(), (x) => num(x));
    const cv = [];
    const pts = nc.points();
    for (let i = 0; i < pts.count; i++) {
      const p = pts.get(i);
      cv.push(num(p[0]), num(p[1]), num(p[2]), num(p[3]));
    }
    return { deg: nc.degree, k, cv };
  }
  function mirrorSurface(ns) {
    if (!ns) return null;
    const ku = listOf(ns.knotsU(), (x) => num(x)), kv = listOf(ns.knotsV(), (x) => num(x));
    const pts = ns.points();
    const nu = pts.countU, nv = pts.countV, cv = [];
    for (let i = 0; i < nu; i++) for (let j = 0; j < nv; j++) {
      const p = pts.get(i, j);
      cv.push(num(p[0]), num(p[1]), num(p[2]), num(p[3]));
    }
    return { ou: ns.orderU, ov: ns.orderV, ku, kv, nu, nv, cv };
  }
  function mirrorFromRhino(brep, tol) {
    const m = { tol: num(tol), valid: true, log: "", V: [], E: [], F: [] };
    try {
      const v = brep.isValidWithLog;
      m.valid = !!v[0];
      if (!m.valid) m.log = firstLine(v[1]);
    } catch (_) {
    }
    const faces = brep.faces(), edges = brep.edges(), verts = brep.vertices();
    if (!faces || !edges || !verts) return { topology: false };
    m.V = listOf(verts, (v) => {
      const p = v.location;
      return [num(p[0]), num(p[1]), num(p[2])];
    });
    m.E = listOf(edges, (e) => {
      let nc = null;
      try {
        nc = e.toNurbsCurve();
        return mirrorCurve(nc);
      } catch (_) {
        return null;
      } finally {
        free(nc);
      }
    });
    for (let fi = 0; fi < faces.count; fi++) {
      const f = faces.get(fi);
      const loops = f.loops;
      if (!loops || typeof loops.count !== "number") return { topology: false };
      let s = null, ns = null, srf = null;
      try {
        s = f.underlyingSurface();
        ns = s.toNurbsSurface();
        srf = mirrorSurface(ns);
      } catch (_) {
        srf = null;
      } finally {
        free(ns);
        free(s);
      }
      const L = listOf(loops, (l) => {
        const ctor = l.loopType && l.loopType.constructor ? l.loopType.constructor.name : "";
        return {
          type: ctor.replace("BrepLoopType_", "").toLowerCase(),
          T: listOf(l.trims, (t) => ({ e: t.edgeIndex, r: !!t.isReversed, a: t.startVertexIndex, b: t.endVertexIndex }))
        };
      });
      m.F.push({ rev: !!f.orientationIsReversed, s: srf, L });
    }
    return m;
  }
  function brepFormOf(rhino, g) {
    if (!g) return null;
    if (rhino.Brep && g instanceof rhino.Brep) return { brep: g, own: false };
    if (rhino.Extrusion && g instanceof rhino.Extrusion) {
      const b = g.toBrep(true);
      return b ? { brep: b, own: true } : null;
    }
    if (rhino.Surface && g instanceof rhino.Surface) {
      const b = rhino.Brep.createFromSurface(g);
      return b ? { brep: b, own: true } : null;
    }
    return null;
  }
  function read3dm(rhino, bytes, opts = {}) {
    const doc = rhino.File3dm.fromByteArray(bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes));
    if (!doc) throw new Error("not a readable 3DM");
    let tol = null;
    try {
      tol = doc.settings().modelAbsoluteTolerance;
    } catch (_) {
      tol = null;
    }
    const objs = doc.objects(), out = [];
    for (let i = 0; i < objs.count; i++) {
      const ob = objs.get(i);
      const g = ob.geometry();
      let form = null;
      try {
        form = brepFormOf(rhino, g);
      } catch (_) {
        form = null;
      }
      if (form) {
        let m = null;
        try {
          m = mirrorFromRhino(form.brep, tol);
        } catch (e) {
          m = null;
        }
        out.push(Object.assign({ i }, m ? cut(m, opts) : { ok: false, reason: "unreadable Brep" }));
        if (form.own) free(form.brep);
      }
      free(g);
      free(ob);
    }
    free(doc);
    return out;
  }
  function list(arr, f) {
    return { count: arr.length, get: (i) => f(arr[i], i) };
  }
  function curveView(c) {
    return {
      degree: c.deg,
      knots: () => list(c.k, N),
      points: () => ({ count: c.cv.length / 4, get: (i) => [N(c.cv[4 * i]), N(c.cv[4 * i + 1]), N(c.cv[4 * i + 2]), N(c.cv[4 * i + 3])] })
    };
  }
  function surfaceView(s) {
    return {
      orderU: s.ou,
      orderV: s.ov,
      knotsU: () => list(s.ku, N),
      knotsV: () => list(s.kv, N),
      points: () => ({ countU: s.nu, countV: s.nv, get: (i, j) => {
        const o = 4 * (i * s.nv + j);
        return [N(s.cv[o]), N(s.cv[o + 1]), N(s.cv[o + 2]), N(s.cv[o + 3])];
      } })
    };
  }
  function adapter(m) {
    return {
      vertices: () => list(m.V, (p) => ({ location: [N(p[0]), N(p[1]), N(p[2])] })),
      edges: () => list(m.E, (c) => ({ toNurbsCurve: () => c ? curveView(c) : null })),
      faces: () => list(m.F, (f) => ({
        orientationIsReversed: f.rev,
        underlyingSurface: () => ({ toNurbsSurface: () => f.s ? surfaceView(f.s) : null }),
        loops: list(f.L, (l) => ({
          loopType: { constructor: { name: "BrepLoopType_" + l.type } },
          trims: list(l.T, (t) => ({ edgeIndex: t.e, isReversed: t.r, startVertexIndex: t.a, endVertexIndex: t.b }))
        }))
      }))
    };
  }
  function withPcurves(m, body) {
    m.F.forEach((f, fi) => {
      const F = body.faces[fi];
      if (!f || !F) return;
      const kept = f.L.filter((l) => l && (l.type === "outer" || l.type === "inner") && l.T.length);
      const order = [...kept.filter((l) => l.type === "outer"), ...kept.filter((l) => l.type === "inner")];
      order.forEach((l, li) => {
        const L = F.loops[li];
        if (!L || L.trims.length !== l.T.length) return;
        l.T.forEach((t, ti) => {
          if (t && t.pc) {
            L.trims[ti].curve = t.pc;
            L.trims[ti].domain = t.pd;
            if (t.sp) L.trims[ti].sameParameter = true;
          }
        });
      });
    });
  }
  function offSurface(body, tol) {
    const diag = solveTolerance(body).diagonal;
    const lim = Math.max(diag * 0.01, 100 * (tol > 0 ? tol : 0));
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
          if (d > worst) {
            worst = d;
            where = { fi, ei: t.edgeIndex };
          }
        }
      }
    });
    return worst > lim ? { face: where.fi, edge: where.ei, distance: worst, limit: lim } : null;
  }
  function fnv(buf, h = 2166136261) {
    const b = new Uint8Array(buf.buffer, buf.byteOffset, buf.byteLength);
    for (let i = 0; i < b.length; i++) {
      h ^= b[i];
      h = Math.imul(h, 16777619);
    }
    return h >>> 0;
  }
  function cut(m, opts = {}) {
    const fail = (reason) => ({ ok: false, reason });
    if (!m || m.topology === false) return fail("this Brep exposes no topology");
    let r;
    try {
      r = exchangeBodyFromRhinoBrep(adapter(m), { tolerance: m.tol });
    } catch (e) {
      return fail("unreadable Brep: " + msg(e));
    }
    if (!r.body) return fail(r.reason);
    const body = r.body;
    if (m.checker === "OCCT") withPcurves(m, body);
    positiveZeros(body);
    const errs = validateExchangeBody(body);
    if (errs.length) return fail(errs[0]);
    if (!m.valid) return fail((m.checker === "OCCT" ? "OpenCascade" : "openNURBS") + " calls the Brep invalid" + (m.log ? " (" + m.log + ")" : ""));
    let off;
    try {
      off = offSurface(body, m.tol);
    } catch (e) {
      return fail("a trim could not be measured: " + msg(e));
    }
    if (off) return fail(`face ${off.face}: edge ${off.edge} lies ${off.distance.toPrecision(3)} off the surface (limit ${off.limit.toPrecision(3)}); its trim is outside the surface's domain`);
    const sol = solveTolerance(body);
    const chord = sol.chord * (opts.chordScale > 0 ? opts.chordScale : 1), angle = sol.angle;
    let mesh;
    try {
      mesh = tess(body, { chord, angle, refit: opts.refit !== false });
    } catch (e) {
      return fail(msg(e));
    }
    const rep = mesh.report;
    if (rep.refusedFaces.length) return fail(`face ${rep.refusedFaces[0].face}: ${rep.refusedFaces[0].reason}`);
    const nT = mesh.triangles.length / 3;
    if (!nT) return fail("the cut has no triangles");
    const { pos, nrm, hash } = soup(mesh);
    const out = {
      ok: true,
      centina: centina.label,
      body,
      chord,
      angle,
      triangles: nT,
      positions: mesh.positions,
      pos,
      nrm,
      hash,
      nakedEdges: rep.nakedEdges,
      maxChord: rep.maxChord,
      maxAngleDeg: rep.maxAngleDeg
    };
    if (opts.keepMesh) out.mesh = mesh;
    return out;
  }
  function positiveZeros(o) {
    if (Array.isArray(o)) {
      for (let i = 0; i < o.length; i++) {
        const v = o[i];
        if (v === 0) o[i] = 0;
        else if (v && typeof v === "object") positiveZeros(v);
      }
      return;
    }
    if (ArrayBuffer.isView(o)) {
      if (o instanceof Float64Array || o instanceof Float32Array) {
        for (let i = 0; i < o.length; i++) if (o[i] === 0) o[i] = 0;
      }
      return;
    }
    if (o && typeof o === "object") for (const k in o) {
      const v = o[k];
      if (v === 0) o[k] = 0;
      else if (v && typeof v === "object") positiveZeros(v);
    }
  }
  var RUNAWAY_VERTICES = 4e4;
  function tess(body, opts) {
    const m = tessellateBrep(body, { ...opts, maxFaceVertices: RUNAWAY_VERTICES });
    const at = (r) => r.report.faces.flatMap((f, i) => f.capped ? [i] : []);
    const hit = at(m);
    if (!hit.length) return m;
    const n = tessellateBrep(body, { ...opts, maxFaceVertices: 3 * RUNAWAY_VERTICES });
    if (!at(n).length) return n;
    const settles = at(n).some((f) => n.report.faces[f].maxAngleDeg < 0.8 * m.report.faces[f].maxAngleDeg);
    return settles ? tessellateBrep(body, opts) : m;
  }
  function soup(mesh) {
    const nT = mesh.triangles.length / 3;
    const P = mesh.positions, VP = mesh.vertexPosition, VN = mesh.normals, T = mesh.triangles;
    const pos = new Float32Array(nT * 9), nrm = new Float32Array(nT * 9);
    for (let t = 0; t < nT; t++) for (let c = 0; c < 3; c++) {
      const v = T[3 * t + c], p = 3 * VP[v], o = 9 * t + 3 * c;
      pos[o] = P[p];
      pos[o + 1] = P[p + 2];
      pos[o + 2] = -P[p + 1];
      nrm[o] = VN[3 * v];
      nrm[o + 1] = VN[3 * v + 2];
      nrm[o + 2] = -VN[3 * v + 1];
    }
    return { pos, nrm, hash: ("00000000" + fnv(nrm, fnv(pos)).toString(16)).slice(-8) };
  }
  var VIEW_ANGLE = 8;
  var VIEW_ANGLE_GLASS = 4;
  function toBody(frame, m) {
    const s = frame[0];
    const q0 = (m[0] - frame[1]) / s, q1 = (m[1] - frame[2]) / s, q2 = (m[2] - frame[3]) / s;
    return [q0, -q2, q1];
  }
  var solveFaces = /* @__PURE__ */ new Map();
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
      for (let c = 0; c < 3; c++) {
        const p = 3 * VP[T[3 * t + c]];
        F.tri.set([P[p], P[p + 1], P[p + 2]], 9 * F.n + 3 * c);
      }
      F.n++;
    }
    const out = { faces, chord: sol.chord };
    if (key) {
      solveFaces.set(key, out);
      if (solveFaces.size > 32) solveFaces.delete(solveFaces.keys().next().value);
    }
    return out;
  }
  function pointTriangleDistance(p, T, o) {
    const ax = T[o], ay = T[o + 1], az = T[o + 2];
    const abx = T[o + 3] - ax, aby = T[o + 4] - ay, abz = T[o + 5] - az;
    const acx = T[o + 6] - ax, acy = T[o + 7] - ay, acz = T[o + 8] - az;
    const apx = p[0] - ax, apy = p[1] - ay, apz = p[2] - az;
    const d1 = abx * apx + aby * apy + abz * apz, d2 = acx * apx + acy * apy + acz * apz;
    let qx, qy, qz;
    const at = (v, w) => {
      qx = ax + v * abx + w * acx;
      qy = ay + v * aby + w * acy;
      qz = az + v * abz + w * acz;
    };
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
      else if (va <= 0 && d4 - d3 >= 0 && d5 - d6 >= 0) {
        const w = (d4 - d3) / (d4 - d3 + (d5 - d6));
        at(1 - w, w);
      } else {
        const den = 1 / (va + vb + vc);
        at(vb * den, vc * den);
      }
    }
    const dx = p[0] - qx, dy = p[1] - qy, dz = p[2] - qz;
    return Math.sqrt(dx * dx + dy * dy + dz * dz);
  }
  function faceDistance(eye, F, boxD) {
    let best = Infinity;
    for (let i = 0; i < F.n; i++) {
      const d = pointTriangleDistance(eye, F.tri, 9 * i);
      if (d < best) {
        best = d;
        if (best <= boxD) break;
      }
    }
    return best;
  }
  function solveCut(body, chord, angle) {
    let mesh;
    try {
      mesh = tess(body, { chord, angle });
    } catch (e) {
      return { ok: false, reason: msg(e) };
    }
    const nT = mesh.triangles.length / 3;
    if (!nT) return { ok: false, reason: "the cut has no triangles" };
    const { pos, nrm, hash } = soup(mesh);
    return { ok: true, pos, nrm, hash, triangles: nT };
  }
  function viewTolerances(body, view, opts = {}) {
    const px = opts.px > 0 ? opts.px : 0.5, k = opts.scale > 0 ? opts.scale : 1;
    const sol = solveTolerance(body), floor = sol.chord, s = view.frame[0];
    const eye = toBody(view.frame, view.eye), near = (view.near > 0 ? view.near : 0) / s;
    const planes = (view.frustum || []).map(([a2, b, c, d]) => [s * a2, -s * c, s * b, a2 * view.frame[1] + b * view.frame[2] + c * view.frame[3] + d]);
    const B = faceBounds(body), nF = body.faces.length;
    const faceChord = new Float64Array(nF), faceAngle = new Float64Array(nF), outOfFrame = new Uint8Array(nF);
    const a = opts.glass ? VIEW_ANGLE_GLASS : VIEW_ANGLE;
    let inFrame = 0;
    for (let f = 0; f < nF; f++) {
      let out = false;
      for (const [pa, pb, pc, pd] of planes) {
        const o = 6 * f;
        const x = pa >= 0 ? B[o + 3] : B[o], y = pb >= 0 ? B[o + 4] : B[o + 1], z = pc >= 0 ? B[o + 5] : B[o + 2];
        if (pa * x + pb * y + pc * z + pd < 0) {
          out = true;
          break;
        }
      }
      if (out) {
        faceChord[f] = floor;
        faceAngle[f] = sol.angle;
        outOfFrame[f] = 1;
        continue;
      }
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
      if (r >= 2 || r <= 0.5) {
        recut = true;
        break;
      }
    }
    return { faceChord, faceAngle, outOfFrame, inFrame, recut };
  }
  function measureView(body, view, opts = {}) {
    const tol = viewTolerances(body, view, opts);
    const k = opts.k > 0 ? opts.k : 1, nF = body.faces.length, rk = Math.sqrt(k);
    let faceChord = new Float64Array(nF), faceAngle = new Float64Array(nF);
    if (opts.drawn) {
      faceChord = Float64Array.from(opts.drawn.faceChord);
      faceAngle = Float64Array.from(opts.drawn.faceAngle);
    } else for (let f = 0; f < nF; f++) {
      faceChord[f] = tol.faceChord[f] * k;
      const x = tol.faceAngle[f] * rk;
      faceAngle[f] = x < 60 ? x : 60;
    }
    let mesh;
    try {
      mesh = tess(body, { faceChord, faceAngle });
    } catch (e) {
      return { ok: false, reason: msg(e) };
    }
    const eye = toBody(view.frame, view.eye);
    const T = mesh.triangles, VP = mesh.vertexPosition, P = mesh.positions, UV = mesh.uvs, nT = T.length / 3;
    const stride = Math.max(1, Math.ceil(nT / (opts.samples || 2e4)));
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
          u += w[c] * UV[2 * vi];
          v += w[c] * UV[2 * vi + 1];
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
  function cutAt(body, tol, k = 1) {
    const fail = (reason) => ({ ok: false, reason });
    const nF = body.faces.length;
    const faceChord = new Float64Array(nF), faceAngle = new Float64Array(nF), rk = Math.sqrt(k);
    for (let f = 0; f < nF; f++) {
      faceChord[f] = tol.faceChord[f] * k;
      const x = tol.faceAngle[f] * rk;
      faceAngle[f] = x < 60 ? x : 60;
    }
    let mesh;
    try {
      mesh = tess(body, { faceChord, faceAngle });
    } catch (e) {
      return fail(msg(e));
    }
    const rep = mesh.report;
    if (rep.refusedFaces.length) return fail(`face ${rep.refusedFaces[0].face}: ${rep.refusedFaces[0].reason}`);
    const nT = mesh.triangles.length / 3;
    if (!nT) return fail("the cut has no triangles");
    const { pos, nrm, hash } = soup(mesh);
    return { ok: true, triangles: nT, pos, nrm, hash, faceChord, faceAngle, nakedEdges: rep.nakedEdges, maxChord: rep.maxChord, maxAngleDeg: rep.maxAngleDeg };
  }
  function cutToFit(items, room) {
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
        top = Math.max(top, rc, ra * ra);
        more = Math.max(more, c / T.faceChord[f], (a / T.faceAngle[f]) ** 2);
      }
      return { it, at, capC, capA, top, ask: Math.max(1, it.tris) * more };
    }).sort((a, b) => a.ask - b.ask || a.at - b.at);
    const cuts = new Array(items.length);
    let left = Math.max(0, room), scale2 = 1;
    plans.forEach((p, i) => {
      const share = left / (plans.length - i), T = p.it.tol;
      const tolAt = (k2) => ({ faceChord: T.faceChord.map((c2, f) => Math.min(c2 * k2, p.capC[f])), faceAngle: T.faceAngle.map((a, f) => Math.min(a * Math.sqrt(k2), p.capA[f])) });
      const keep = () => {
        cuts[p.at] = { keep: true };
      };
      if (!p.it.drawn && p.it.tris > share) return keep();
      let k = 1, c = null;
      if (p.ask > share) {
        k = p.top;
        c = cutAt(p.it.body, tolAt(k));
        while (c.ok && k > 1 && c.triangles * 4 <= share) {
          const j = Math.max(1, k / 4), d = cutAt(p.it.body, tolAt(j));
          if (!d.ok || d.triangles > share) break;
          c = d;
          k = j;
        }
        if (c.ok && c.triangles > share) return keep();
        const fine = c.ok ? Math.max(1, k * c.triangles / (0.9 * share)) : k;
        if (fine < 0.8 * k) {
          const d = cutAt(p.it.body, tolAt(fine));
          if (d.ok && d.triangles <= share) {
            c = d;
            k = fine;
          }
        }
        if (c.ok && k > 1) {
          const D = p.it.drawn, sol = solveTolerance(p.it.body);
          let finer = false, asked = 1;
          for (let f = 0; f < c.faceChord.length; f++) {
            if (T.outOfFrame && T.outOfFrame[f]) continue;
            if (c.faceChord[f] < 0.75 * (D ? D.faceChord[f] : sol.chord) || c.faceAngle[f] < 0.75 * (D ? D.faceAngle[f] : sol.angle)) finer = true;
            asked = Math.max(asked, c.faceChord[f] / T.faceChord[f]);
          }
          if (!finer) return keep();
          scale2 = Math.max(scale2, asked);
        }
      } else c = cutAt(p.it.body, tolAt(1));
      cuts[p.at] = c;
      if (c.ok) left = Math.max(0, left - c.triangles);
    });
    return { cuts, scale: scale2 };
  }
  function measure(m, opts = {}) {
    const c = cut(m, Object.assign({}, opts, { keepMesh: true }));
    if (!c.ok) return c;
    const { body, mesh } = c;
    const nT = mesh.triangles.length / 3, stride = Math.max(1, Math.ceil(nT / (opts.samples || 2e4)));
    const T = mesh.triangles, VP = mesh.vertexPosition, P = mesh.positions, VN = mesh.normals, UV = mesh.uvs;
    let worstChord = 0, worstAngle = 0, samples = 0;
    const W = [[0.5, 0.5, 0], [0, 0.5, 0.5], [0.5, 0, 0.5], [1 / 3, 1 / 3, 1 / 3]];
    for (let t = 0; t < nT; t += stride) {
      const F = body.faces[mesh.triangleFace[t]], S = body.surfaces[F.surfaceIndex], sg = F.reversed ? -1 : 1;
      const v = [T[3 * t], T[3 * t + 1], T[3 * t + 2]];
      for (const w of W) {
        const X = [0, 0, 0], N2 = [0, 0, 0];
        let u = 0, vv = 0;
        for (let k = 0; k < 3; k++) {
          const p = 3 * VP[v[k]];
          for (let a = 0; a < 3; a++) {
            X[a] += w[k] * P[p + a];
            N2[a] += w[k] * VN[3 * v[k] + a];
          }
          u += w[k] * UV[2 * v[k]];
          vv += w[k] * UV[2 * v[k] + 1];
        }
        const r = refineClosestPointOnSurface(S, X, u, vv);
        if (r.distance > worstChord) worstChord = r.distance;
        const { su, sv } = surfacePointAndPartials(S, u, vv);
        const e = [sg * (su[1] * sv[2] - su[2] * sv[1]), sg * (su[2] * sv[0] - su[0] * sv[2]), sg * (su[0] * sv[1] - su[1] * sv[0])];
        const el = Math.sqrt(e[0] * e[0] + e[1] * e[1] + e[2] * e[2]), nl = Math.sqrt(N2[0] * N2[0] + N2[1] * N2[1] + N2[2] * N2[2]);
        samples++;
        if (!(el > 0) || !(nl > 0)) continue;
        const cs = Math.max(-1, Math.min(1, (e[0] * N2[0] + e[1] * N2[1] + e[2] * N2[2]) / (el * nl)));
        const deg = Math.acos(cs) * 180 / Math.PI;
        if (deg > worstAngle) worstAngle = deg;
      }
    }
    return { ok: true, chord: c.chord, angle: c.angle, tol: m.tol > 0 ? m.tol : 0, worstChord, worstAngle, samples, triangles: c.triangles };
  }
  function measureText(text, opts) {
    let m;
    try {
      m = JSON.parse(text);
    } catch (e) {
      return { ok: false, reason: "unreadable Brep mirror: " + msg(e) };
    }
    return measure(m, opts || {});
  }
  function cutText(text, opts) {
    let m;
    try {
      m = JSON.parse(text);
    } catch (e) {
      return { ok: false, reason: "unreadable Brep mirror: " + msg(e) };
    }
    return cut(m, opts || {});
  }
  return __toCommonJS(exact_entry_exports);
})();
