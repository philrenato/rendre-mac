// Three.js stage: the mesh, region colours, flex-line handles, hold points, floor, picking. No app logic here.
import * as THREE from 'three';
import { OrbitControls } from 'three/addons/controls/OrbitControls.js';

export class Viewer {
  constructor(canvas) {
    this.canvas = canvas;
    this.renderer = new THREE.WebGLRenderer({ canvas, antialias: true, alpha: false, preserveDrawingBuffer: true });
    this.renderer.setPixelRatio(Math.min(window.devicePixelRatio || 1, 2));
    this.scene = new THREE.Scene();
    this.scene.background = new THREE.Color(0x25124f);
    this.camera = new THREE.PerspectiveCamera(40, 1, 0.001, 100);
    this.controls = new OrbitControls(this.camera, canvas);
    this.controls.enableDamping = true;
    this.scene.add(new THREE.HemisphereLight(0xffffff, 0x4a2f8a, 0.9));
    const key = new THREE.DirectionalLight(0xffffff, 2.4); key.position.set(2, 4, 3); this.scene.add(key);
    const rim = new THREE.DirectionalLight(0xa98bff, 0.7); rim.position.set(-3, 1, -2); this.scene.add(rim);
    this.group = new THREE.Group(); this.scene.add(this.group);
    this.ray = new THREE.Raycaster();
    this.size = 1; this.center = new THREE.Vector3();
    this.flex = []; this.frameHooks = []; this.world = null; this.worldParts = []; this.worldThings = []; this.worldGround = null;
    this.normalsEvery = 1; this._n = 0;
    new ResizeObserver(() => this.resize()).observe(canvas.parentElement);
    this.resize();
    const loop = () => {
      requestAnimationFrame(loop);
      try { this.controls.update(); for (const f of this.frameHooks) f(); this.renderer.render(this.scene, this.camera); this.lastError = null; }
      catch (e) { if (!this.lastError || this.lastError.message !== e.message) console.error('frame: ' + e.message); this.lastError = e; }
    };
    requestAnimationFrame(loop);
  }

  resize() {
    const p = this.canvas.parentElement, w = Math.max(1, p.clientWidth), h = Math.max(1, p.clientHeight);
    this.renderer.setSize(w, h, false);
    this.camera.aspect = w / h; this.camera.updateProjectionMatrix();
  }

  setMesh(mesh) {
    this.clearWorld();
    this.clear();
    const g = new THREE.BufferGeometry();
    this.positions = new THREE.BufferAttribute(Float32Array.from(mesh.positions), 3);
    this.positions.setUsage(THREE.DynamicDrawUsage);
    g.setAttribute('position', this.positions);
    this.colors = new THREE.BufferAttribute(new Float32Array(mesh.positions.length).fill(0.8), 3);
    g.setAttribute('color', this.colors);
    g.setIndex(new THREE.BufferAttribute(mesh.indices, 1));
    g.computeVertexNormals();
    this.geometry = g;
    this.material = new THREE.MeshStandardMaterial({ vertexColors: true, roughness: 0.62, metalness: 0.0, side: THREE.DoubleSide });
    this.mesh = new THREE.Mesh(g, this.material);
    this.mesh.frustumCulled = false;
    this.group.add(this.mesh);
    const { min, max } = mesh.bbox;
    this.size = Math.hypot(max[0] - min[0], max[1] - min[1], max[2] - min[2]) || 1;
    this.center.set((min[0] + max[0]) / 2, (min[1] + max[1]) / 2, (min[2] + max[2]) / 2);
    this.floorY = min[1];
    this.normalsEvery = mesh.positions.length / 3 > 120000 ? 4 : 1;
    this.frameMesh();
    this.floor = new THREE.GridHelper(this.size * 3, 24, 0x7a5fd0, 0x3f2780);
    this.floor.position.set(this.center.x, this.floorY - this.size * 0.0005, this.center.z);
    this.group.add(this.floor);
    this.holdPoints = null; this.flex = []; this.marker = null;
  }

  frameMesh() {
    this.camera.near = this.size / 200; this.camera.far = this.size * 60; this.camera.updateProjectionMatrix();
    this.camera.position.copy(this.center).add(new THREE.Vector3(0.9, 0.55, 1.6).multiplyScalar(this.size * 0.95));
    this.controls.target.copy(this.center); this.controls.minDistance = this.size * 0.3; this.controls.maxDistance = this.size * 8;
    this.controls.update();
  }

  // Frames the stage when one is shown, else the model.
  frame() { if (this.world) this.frameWorld(); else if (this.mesh) this.frameMesh(); }

  // What a left drag (or one finger) does to the view: 'orbit', 'pan' or 'zoom'.
  setDragMode(mode) {
    const M = THREE.MOUSE, T = THREE.TOUCH;
    this.controls.mouseButtons.LEFT = mode === 'pan' ? M.PAN : mode === 'zoom' ? M.DOLLY : M.ROTATE;
    this.controls.touches.ONE = mode === 'pan' ? T.PAN : T.ROTATE;
  }

  clear() {
    for (const c of [...this.group.children]) { this.group.remove(c); c.geometry && c.geometry.dispose(); }
    this.mesh = null; this.floor = null; this.holdPoints = null; this.flex = []; this.marker = null;
  }

  getView() { return { position: this.camera.position.toArray(), target: this.controls.target.toArray() }; }

  setView(v) { this.camera.position.fromArray(v.position); this.controls.target.fromArray(v.target); this.controls.update(); }

  setColors(rgb) { this.colors.array.set(rgb); this.colors.needsUpdate = true; }

  setFloor(on) { this.floorOn = on; if (this.floor && !this.world) this.floor.visible = on; }

  // Writes deformed vertex positions; normals refresh every normalsEvery calls.
  updatePositions(p, force) {
    this.positions.array.set(p); this.positions.needsUpdate = true;
    if (force || ++this._n % this.normalsEvery === 0) this.geometry.computeVertexNormals();
  }

  pointerRay(cx, cy) {
    const r = this.canvas.getBoundingClientRect();
    const ndc = new THREE.Vector2(((cx - r.left) / r.width) * 2 - 1, -((cy - r.top) / r.height) * 2 + 1);
    this.ray.setFromCamera(ndc, this.camera);
    return this.ray.ray;
  }

  pickMesh(cx, cy) {
    if (!this.mesh) return null;
    this.pointerRay(cx, cy);
    const hit = this.ray.intersectObject(this.mesh, false)[0];
    return hit ? { point: hit.point.clone(), face: hit.faceIndex } : null;
  }

  project(p) {
    const v = new THREE.Vector3(p[0], p[1], p[2]).project(this.camera);
    const r = this.canvas.getBoundingClientRect();
    return { x: (v.x * 0.5 + 0.5) * r.width, y: (-v.y * 0.5 + 0.5) * r.height, behind: v.z > 1 };
  }

  // Held and unheld proxy nodes as points; held ones are yellow.
  setHoldPoints(nodes, held, show) {
    if (this.holdPoints) { this.group.remove(this.holdPoints); this.holdPoints.geometry.dispose(); this.holdPoints = null; }
    if (!show) return;
    const col = new Float32Array(nodes.length);
    for (let i = 0; i < held.length; i++) {
      const c = held[i] ? [1, 0.82, 0.25] : [0.6, 0.5, 0.9];
      col.set(c, i * 3);
    }
    const g = new THREE.BufferGeometry();
    g.setAttribute('position', new THREE.BufferAttribute(Float32Array.from(nodes), 3));
    g.setAttribute('color', new THREE.BufferAttribute(col, 3));
    const m = new THREE.PointsMaterial({ size: this.size * 0.016, vertexColors: true, depthTest: true, sizeAttenuation: true });
    this.holdPoints = new THREE.Points(g, m);
    this.group.add(this.holdPoints);
  }

  // Flex lines: a segment along the hinge axis and a handle at its point. Dragging moves the point along dir.
  setFlexLines(lines) {
    for (const f of this.flex) { this.group.remove(f.line); this.group.remove(f.handle); f.line.geometry.dispose(); f.handle.geometry.dispose(); }
    this.flex = [];
    lines.forEach((l, i) => {
      const half = this.size * 0.32;
      const g = new THREE.BufferGeometry();
      g.setAttribute('position', new THREE.BufferAttribute(new Float32Array(6), 3));
      const line = new THREE.Line(g, new THREE.LineBasicMaterial({ color: 0xffd23f, depthTest: false, linewidth: 2 }));
      line.renderOrder = 10;
      const handle = new THREE.Mesh(new THREE.SphereGeometry(this.size * 0.022, 16, 12), new THREE.MeshBasicMaterial({ color: 0xffd23f, depthTest: false }));
      handle.renderOrder = 11; handle.userData.flexIndex = i;
      this.group.add(line); this.group.add(handle);
      this.flex.push({ line, handle, half, axis: l.axis, normal: l.normal, id: l.id });
      this.moveFlex(i, l.point);
    });
  }

  moveFlex(i, point) {
    const f = this.flex[i], a = f.axis, a3 = new THREE.Vector3(a[0], a[1], a[2]).normalize();
    const p = new THREE.Vector3(point[0], point[1], point[2]);
    const arr = f.line.geometry.attributes.position.array;
    const s = p.clone().addScaledVector(a3, -f.half), e = p.clone().addScaledVector(a3, f.half);
    arr.set([s.x, s.y, s.z, e.x, e.y, e.z]); f.line.geometry.attributes.position.needsUpdate = true;
    f.handle.position.copy(p);
  }

  setFlexVisible(v) { for (const f of this.flex) { f.line.visible = v; f.handle.visible = v; } }

  pickFlexHandle(cx, cy) {
    if (!this.flex.length) return -1;
    const ray = this.pointerRay(cx, cy);
    let best = -1, bd = Infinity;
    this.flex.forEach((f, i) => {
      if (!f.handle.visible) return;
      const to = f.handle.position.clone().sub(ray.origin);
      const t = to.dot(ray.direction), d = to.addScaledVector(ray.direction, -t).length();
      if (d < this.size * 0.045 && d < bd) { bd = d; best = i; }
    });
    return best;
  }

  // Closest point on the line (origin o, direction d) to the pointer ray.
  closestOnLine(cx, cy, o, d) {
    const ray = this.pointerRay(cx, cy);
    const O = new THREE.Vector3(...o), D = new THREE.Vector3(...d).normalize();
    const w = O.clone().sub(ray.origin), b = D.dot(ray.direction), dd = D.dot(w), e = ray.direction.dot(w);
    const den = 1 - b * b;
    const s = Math.abs(den) < 1e-6 ? 0 : (b * e - dd) / den;
    return O.addScaledVector(D, s).toArray();
  }

  // Intersection of the pointer ray with the plane through p facing the camera.
  onViewPlane(cx, cy, p) {
    const ray = this.pointerRay(cx, cy);
    const n = this.camera.getWorldDirection(new THREE.Vector3()).negate();
    const plane = new THREE.Plane().setFromNormalAndCoplanarPoint(n, new THREE.Vector3(...p));
    const out = new THREE.Vector3();
    return ray.intersectPlane(plane, out) ? out.toArray() : null;
  }

  setMarker(p) {
    if (this.marker) { this.group.remove(this.marker); this.marker.geometry.dispose(); this.marker = null; }
    if (!p) return;
    this.marker = new THREE.Mesh(new THREE.SphereGeometry(this.size * 0.014, 12, 10), new THREE.MeshBasicMaterial({ color: 0xffffff, depthTest: false }));
    this.marker.renderOrder = 12; this.marker.position.set(p[0], p[1], p[2]); this.group.add(this.marker);
  }

  // ---- the stage: static parts, a ground plane and the soft things placed on it (one dynamic mesh each)
  // spec: { ground: { y, color } | null, parts: [{ positions, indices, color, selected }], things: [{ positions, indices, color, selected }] }
  setWorld(spec) {
    this.clearWorld();
    this.world = new THREE.Group(); this.scene.add(this.world);
    const mk = (item, dynamic) => {
      const g = new THREE.BufferGeometry();
      const pos = new THREE.BufferAttribute(Float32Array.from(item.positions), 3);
      if (dynamic) pos.setUsage(THREE.DynamicDrawUsage);
      g.setAttribute('position', pos);
      g.setIndex(new THREE.BufferAttribute(Uint32Array.from(item.indices), 1));
      g.computeVertexNormals();
      const c = item.color || [0.6, 0.6, 0.62];
      const m = new THREE.MeshStandardMaterial({ color: new THREE.Color(c[0], c[1], c[2]), roughness: 0.7, metalness: 0, side: THREE.DoubleSide, emissive: new THREE.Color(item.selected ? 0x3a3010 : 0x000000) });
      const mesh = new THREE.Mesh(g, m); mesh.frustumCulled = false;
      this.world.add(mesh);
      return mesh;
    };
    this.worldParts = spec.parts.map((p) => mk(p, false));
    this.worldThings = spec.things.map((t) => mk(t, true));
    this.worldThings.forEach((m, i) => { m.userData.thing = i; });
    this.worldParts.forEach((m, i) => { m.userData.part = i; });
    const mn = [Infinity, Infinity, Infinity], mx = [-Infinity, -Infinity, -Infinity];
    for (const it of [...spec.parts, ...spec.things]) for (let i = 0; i < it.positions.length; i += 3) for (let a = 0; a < 3; a++) { mn[a] = Math.min(mn[a], it.positions[i + a]); mx[a] = Math.max(mx[a], it.positions[i + a]); }
    if (spec.ground) {
      const span = Math.max(1, mx[0] - mn[0], mx[2] - mn[2]) * 1.8;
      const grid = new THREE.GridHelper(span, 24, 0x7a5fd0, 0x3f2780);
      grid.position.set((mn[0] + mx[0]) / 2, spec.ground.y - 1e-4, (mn[2] + mx[2]) / 2);
      const c = spec.ground.color || [0.3, 0.22, 0.5];
      const plane = new THREE.Mesh(new THREE.PlaneGeometry(span, span), new THREE.MeshStandardMaterial({ color: new THREE.Color(c[0], c[1], c[2]), roughness: 0.9, side: THREE.DoubleSide }));
      plane.rotation.x = -Math.PI / 2; plane.position.set(grid.position.x, spec.ground.y - 2e-4, grid.position.z);
      this.world.add(plane, grid);
      this.worldGround = spec.ground.y;
    } else this.worldGround = null;
    this.worldBox = { min: mn, max: mx };
    if (this.mesh) this.mesh.visible = false;
    if (this.floor) this.floor.visible = false;
    if (this.holdPoints) this.holdPoints.visible = false;
    for (const f of this.flex) { f.line.visible = false; f.handle.visible = false; }
  }

  clearWorld() {
    if (this.poseBeforeWorld) { const q = this.poseBeforeWorld; this.poseBeforeWorld = null; this.camera.position.copy(q.pos); this.controls.target.copy(q.target); this.camera.near = q.near; this.camera.far = q.far; this.controls.minDistance = q.minD; this.controls.maxDistance = q.maxD; this.camera.updateProjectionMatrix(); this.controls.update(); }
    if (this.world) {
      this.scene.remove(this.world);
      this.world.traverse((o) => { if (o.geometry) o.geometry.dispose(); if (o.material) o.material.dispose(); });
      this.world = null;
    }
    this.worldParts = []; this.worldThings = []; this.worldGround = null;
    if (this.mesh) this.mesh.visible = true;
    if (this.floor) this.floor.visible = this.floorOn !== false;
    if (this.holdPoints) this.holdPoints.visible = true;
  }

  hasWorld() { return !!this.world; }

  frameWorld() {
    if (!this.poseBeforeWorld) this.poseBeforeWorld = { pos: this.camera.position.clone(), target: this.controls.target.clone(), near: this.camera.near, far: this.camera.far, minD: this.controls.minDistance, maxD: this.controls.maxDistance };
    const { min, max } = this.worldBox, size = Math.hypot(max[0] - min[0], max[1] - min[1], max[2] - min[2]) || 1;
    const c = new THREE.Vector3((min[0] + max[0]) / 2, (min[1] + max[1]) / 2, (min[2] + max[2]) / 2);
    this.camera.near = size / 200; this.camera.far = size * 60; this.camera.updateProjectionMatrix();
    this.camera.position.copy(c).add(new THREE.Vector3(0.9, 0.7, 1.6).multiplyScalar(size * 0.8));
    this.controls.target.copy(c); this.controls.minDistance = size * 0.15; this.controls.maxDistance = size * 10;
    this.controls.update();
  }

  updateThing(i, positions) {
    const m = this.worldThings[i]; if (!m) return;
    const a = m.geometry.attributes.position; a.array.set(positions); a.needsUpdate = true;
    m.geometry.computeVertexNormals();
  }

  // The nearest part or thing under the pointer: { kind: 'part' | 'thing', index, point }.
  pickWorld(cx, cy) {
    if (!this.world) return null;
    this.pointerRay(cx, cy);
    const hit = this.ray.intersectObjects([...this.worldThings, ...this.worldParts], false)[0];
    if (!hit) return null;
    const o = hit.object;
    return o.userData.thing !== undefined ? { kind: 'thing', index: o.userData.thing, point: hit.point.toArray() } : { kind: 'part', index: o.userData.part, point: hit.point.toArray() };
  }

  // The point where the pointer ray meets the horizontal plane at height y.
  groundPoint(cx, cy, y) {
    const ray = this.pointerRay(cx, cy);
    const out = new THREE.Vector3();
    return ray.intersectPlane(new THREE.Plane(new THREE.Vector3(0, 1, 0), -y), out) ? out.toArray() : null;
  }
}
