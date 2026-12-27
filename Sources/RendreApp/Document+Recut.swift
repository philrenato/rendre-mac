import AppKit
import Metal
import simd
import RendreDoc
import RendreExact
import RendreGPU
import RendreScene
import RendreShared

/// The view cut : exact parts cut again for the camera once it settles, and for a still at the
/// still's own height, at Preferences › Surface accuracy pixels (chord = px · distance / focal length per face, the
/// solve cut's chord the floor, 8° in the frame, 4° on glass). A face within 2× of what is drawn is not cut again.
/// A refine only ever makes a part finer: over the triangle budget the smallest asks are served first, each up to an
/// even share, no face coarser than the import's cut, and a part that does not fit keeps what is drawn. The scene is repacked from the
/// geometry packed at load (RecutBase), the exact parts' cuts in place of their meshes and every placement applied,
/// and swapped in; Explodre, Settle and the labels keep reading the solve cut (GPUScene.solveRest), and an exact
/// part's paint is its dab log replayed on whatever is drawn.
struct RecutBase: @unchecked Sendable {
    /// The scene as packed at load (placements baked).
    let doc: RendreDocument
    /// Import i's index in doc.parts; its placement at load.
    let docIndex: [Int]
    let placed: [simd_double4x4?]
    let exact: [Int: Body]
    struct Body {
        /// The record's hash (the cutter keeps each body parsed under it).
        let key: String
        let json: String
        let frame: [Double]
        /// exact.xf: what the web's edits did to the part's points after the frame (12 floats, column-major 3×4);
        /// identity when absent.
        let xf: simd_double4x4
        let chord: Double
        let faces: Int
    }

    init?(_ doc: RendreDocument, placed: [simd_double4x4?]) {
        let idx = doc.parts.indices.filter { doc.parts[$0].src == "import" }
        var ex: [Int: Body] = [:]
        for (pi, k) in idx.enumerated() {
            guard let o = doc.parts[k].raw[ExactRecord.key]?.object, let b = o["body"], let f = o["frame"]?.doubles, f.count == 4,
                  let h = o["hash"]?.string, let c = o["chord"]?.double, let nF = b.object?["faces"]?.array?.count else { continue }
            var xf = matrix_identity_double4x4
            if !Document.mutated("exactXfIgnored"), let x = o["xf"]?.doubles, x.count == 12 {
                xf = simd_double4x4(SIMD4(x[0], x[1], x[2], 0), SIMD4(x[3], x[4], x[5], 0), SIMD4(x[6], x[7], x[8], 0), SIMD4(x[9], x[10], x[11], 1))
            }
            ex[pi] = Body(key: h, json: String(decoding: JSONCodec.serialize(b), as: UTF8.self), frame: f, xf: xf, chord: c, faces: nF)
        }
        guard !ex.isEmpty else { return nil }
        self.doc = doc; docIndex = idx; self.placed = placed; exact = ex
    }
}

/// One brush dab or Fill on an exact part, at rest (placed, not exploded): replayed in order on a new cut.
struct PaintOp: Equatable {
    var fill = false
    var c = SIMD3<Float>.zero, toEye = SIMD3<Float>(0, 0, 1)
    var R: Float = 0, edge0: Float = 0, strength: Float = 0
    var color = SIMD3<Float>.zero
    var erase = false

    /// 14 floats: fill, c, toEye, R, edge0, strength, color, erase.
    var floats: [Float] { [fill ? 1 : 0, c.x, c.y, c.z, toEye.x, toEye.y, toEye.z, R, edge0, strength, color.x, color.y, color.z, erase ? 1 : 0] }
    init() {}
    init?(_ f: ArraySlice<Float>) {
        guard f.count == 14 else { return nil }
        let a = Array(f)
        fill = a[0] != 0; c = SIMD3(a[1], a[2], a[3]); toEye = SIMD3(a[4], a[5], a[6]); R = a[7]; edge0 = a[8]; strength = a[9]
        color = SIMD3(a[10], a[11], a[12]); erase = a[13] != 0
    }

    func placed(_ m: simd_double4x4) -> PaintOp {
        var o = self
        let q = Placement.point(m, SIMD3(Double(c.x), Double(c.y), Double(c.z)))
        o.c = SIMD3(Float(q.x), Float(q.y), Float(q.z))
        let L = simd_double3x3(SIMD3(m.columns.0.x, m.columns.0.y, m.columns.0.z), SIMD3(m.columns.1.x, m.columns.1.y, m.columns.1.z),
                               SIMD3(m.columns.2.x, m.columns.2.y, m.columns.2.z))
        let e = L * SIMD3(Double(toEye.x), Double(toEye.y), Double(toEye.z)), l = simd_length(e)
        if l > 0 { o.toEye = SIMD3(Float(e.x / l), Float(e.y / l), Float(e.z / l)) }
        let s = Float(pow(abs(L.determinant), 1.0 / 3))
        if s > 0 { o.R *= s; o.edge0 *= s }
        return o
    }

    /// The op onto corners (pos, nrm per corner, 3 per triangle) and their paint (12 floats per triangle at `at[k]`).
    func apply(_ idx: PaintIndex, _ F: UnsafeMutablePointer<Float>, at: [Int], throughWalls: Bool) {
        if fill {
            for k in 0 ..< idx.tris.count {
                let t = at[k]
                for corner in 0 ..< 3 {
                    let o = t * 12 + corner * 4
                    F[o] = color.x; F[o + 1] = color.y; F[o + 2] = color.z
                    F[o + 3] = erase ? 0 : max(F[o + 3], strength)
                }
            }
            return
        }
        for k in idx.near(c, R) {
            let t = at[k]
            for corner in 0 ..< 3 {
                let q = idx.pos[k * 3 + corner], d = simd_distance(q, c)
                guard d < R, throughWalls || simd_dot(idx.nrm[k * 3 + corner], toEye) > 0.05 else { continue }
                let f = d <= edge0 ? 1 : max(0, 1 - (d - edge0) / max(R - edge0, 1e-6)), sa = f * strength
                guard sa > 0 else { continue }
                let o = t * 12 + corner * 4
                if erase { F[o + 3] *= 1 - sa; continue }
                let oa = F[o + 3], na = sa + oa * (1 - sa)
                for ch in 0 ..< 3 { F[o + ch] = (color[ch] * sa + F[o + ch] * oa * (1 - sa)) / max(na, 1e-6) }
                F[o + 3] = na
            }
        }
    }
}

/// The view cut's state for one window.
final class RecutState {
    var base: RecutBase?
    var cutter: ViewCutter?
    /// Parts drawn from a view cut: the chord and angle each face was cut at.
    var drawn: [Int: (chord: [Double], angle: [Double])] = [:]
    var timer: Timer?
    var inFlight = false
    /// A cut asked for while one was under way: the latest ask, and everything waiting on it.
    var pending: (cam: OrbitCamera, height: Double, aspect: Double, still: Bool)?
    var waiting: [() -> Void] = []
    /// Bodies (by hash) whose view cut the cutter refused: they keep the cut they have and are not asked again.
    var refused: Set<String> = []
    /// What waits on the cut under way, and its progress pill's timer.
    var running: [() -> Void] = []
    var pill: Timer?
    /// Bumped for each cut under way: a pill started for an earlier one is let go.
    var cutId = 0
    /// Passes the tolerance check reached the cutter (a no-op check counts), and times the pill was shown.
    var checks = 0, pillShown = 0
    /// A script's pause in the cutter queue, standing in for a scene whose check or cut is slow.
    nonisolated(unsafe) static var scriptDelay = 0.0
    /// Bumped by a placement or a load: a cut begun before it is let go.
    var generation = 0
    /// The last cut's budget multiplier, recut count, and seconds.
    var scale = 1.0, count = 0, seconds = 0.0
    /// The last swap's seconds on the main thread (repack excluded): the structure, the buffers, the paint.
    var swapSeconds = 0.0
    /// Whether the cut drawn was made for a still.
    var stillCut = false
}

extension Explodre {
    /// An explode transform as a matrix (it is rigid: the images of the origin and the axes).
    static func matrix(_ xf: Xf) -> simd_double4x4 {
        let o = apply(xf, point: .zero, normal: nil).0
        func col(_ v: SIMD3<Double>) -> SIMD4<Double> { let q = apply(xf, point: v, normal: nil).0 - o; return SIMD4(q, 0) }
        return simd_double4x4(col(SIMD3(1, 0, 0)), col(SIMD3(0, 1, 0)), col(SIMD3(0, 0, 1)), SIMD4(o, 1))
    }
}

extension Document {
    func adoptRecut(_ base: RecutBase?) {
        recut.timer?.invalidate()
        let keep = recut.cutter
        recut = RecutState()
        recut.base = base
        recut.cutter = base == nil ? nil : keep
        paintLogBefore = [:]
        // the load set the camera before this: the first cut is asked for here
        if base != nil { recutSoon() }
    }

    /// The triangle budget a still's cut holds every exact part to, with what else the scene draws inside it: a share of
    /// the GPU's working set at 482 B a triangle while the structure builds. The view's own cut keeps to
    /// 2M (the web's working budget), so a settle never waits on more than a few seconds of cutting.
    var recutBudget: Int {
        if Self.mutated("recutBudgetTiny") { return 30_000 }
        let ws = Double(GPUContext.preferredDevice()?.recommendedMaxWorkingSetSize ?? 8 << 30)
        return min(8_000_000, max(500_000, Int(ws * 0.25 / 482)))
    }

    /// The camera moved: once it has been still 0.4 s, cut again.
    func recutSoon() {
        guard recut.base != nil, Prefs.viewCut, !IntelClass.off("recut") else { return }
        recut.timer?.invalidate()
        recut.timer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.recutIfSettled() }
        }
    }

    private func recutIfSettled() {
        guard let vp = viewport, vp.renderer != nil, vp.camera != nil else { return }
        if vp.isMoving || jobRunning || !paintStroke.isEmpty || settling || stillJob != nil { recutSoon(); return }
        guard let ask = recutAsk() else { return }
        vp.cutSizeRef = vp.drawableSize
        recutFor(camera: ask.camera, height: ask.height, aspect: ask.aspect, still: false, done: nil)
    }

    /// What the view's own cut is asked for: the camera with the view's field (the frame's, widened to the view), its
    /// frustum grown by the slide of its axis, and the height grown with it so the cut's pixel size stays the view's.
    func recutAsk() -> (camera: OrbitCamera, height: Double, aspect: Double)? {
        guard let vp = viewport, let cam = vp.camera else { return nil }
        let ds = vp.drawableSize
        guard ds.height > 0 else { return nil }
        let A = Double(ds.width / ds.height), vf = vp.viewFrame, tc = tan(cam.fovDegrees * Double.pi / 360)
        let tv = vf.viewTan(tc), o = vf.axisOffset(tc) + cam.shiftTan, ext = 1 + max(abs(o.x) / (tv * A), abs(o.y) / tv)
        var c = cam
        c.fovDegrees = atan(tv * ext) * 360 / Double.pi; c.shift = .zero
        return (c, Double(ds.height) * ext, A)
    }

    /// Cuts for a still or film frame `W` × `H` framed from `cam` in a view of aspect `A`: the still's own height over
    /// its vertical field, as StillJob frames it.
    func recutForStill(camera cam: OrbitCamera, width W: Int, height H: Int, viewAspect A: Double, done: @escaping () -> Void) {
        let tanV = StillFraming.tanFov(viewTanFov: tan(cam.fovDegrees * Double.pi / 360), viewAspect: A, renderAspect: Double(W) / Double(max(H, 1)))
        var c = cam
        c.fovDegrees = atan(tanV) * 360 / Double.pi
        recutFor(camera: c, height: Double(H), aspect: Double(W) / Double(max(H, 1)), still: true, done: done)
    }

    func recutForStill(camera cam: OrbitCamera, width W: Int, height H: Int, viewAspect A: Double) async {
        guard recut.base != nil, Prefs.viewCut else { return }
        await withCheckedContinuation { (k: CheckedContinuation<Void, Never>) in
            recutForStill(camera: cam, width: W, height: H, viewAspect: A) { k.resume() }
        }
    }

    /// Cuts the exact parts for `cam` seen `height` pixels tall (a still passes its own), then swaps them in; `done`
    /// runs on the main thread once the cut asked for is drawn (or none was needed).
    func recutFor(camera cam: OrbitCamera, height H: Double, aspect A: Double, still: Bool, done: (() -> Void)?) {
        guard let base = recut.base, let vp = viewport, let r = vp.renderer else { done?(); return }
        if recut.inFlight {
            recut.pending = (cam, H, A, still || (recut.pending?.still ?? false))
            if let done { recut.waiting.append(done) }
            return
        }
        if recut.cutter == nil {
            do { recut.cutter = try ViewCutter(bundle: AppPaths.centinaBundle) } catch { NSLog("Rendre: view cut: %@", "\(error)"); done?(); return }
        }
        guard let cutter = recut.cutter else { done?(); return }
        if Self.mutated("chordNotPixels") && recut.count > 0 { done?(); return }
        struct Ask { let pi: Int; let body: RecutBase.Body; let view: ViewCutter.View; let glass: Bool; let current: (chord: [Double], angle: [Double])?; let tris: Int }
        var asks: [Ask] = []
        for (pi, body) in base.exact.sorted(by: { $0.key < $1.key }) where pi < r.scene.partCount && !recutBlocked(pi) && !recut.refused.contains(body.key) {
            let view = recutView(pi, body, camera: cam, height: H, aspect: A)
            let glass = (effectiveRecord(pi)?.or("trans", 0) ?? 0) > 0
            asks.append(Ask(pi: pi, body: body, view: view, glass: glass, current: recut.drawn[pi],
                            tris: r.scene.paintCorners(part: pi).tris.count))
        }
        guard !asks.isEmpty else { done?(); return }
        recut.inFlight = true
        recut.running = recut.waiting + (done.map { [$0] } ?? [])
        recut.waiting = []
        let gen = recut.generation, px = Prefs.surfacePx, budget = still ? recutBudget : min(recutBudget, 2_000_000)
        let others = r.scene.triangleCount - asks.reduce(0) { $0 + $1.tris } + (Self.mutated("heavyMesh") ? 3_000_000 : 0)   // heavyMesh: a gate's stand-in for a mesh over the whole budget
        let snapPlacements = placements
        let everyFrame = Self.mutated("recutEveryFrame"), coarsens = Self.mutated("refineCoarsens")
        // room for the exact parts: what the rest of the scene leaves, at least a quarter of the budget (a heavy mesh
        // must not leave them nothing). A part whose import cut alone is over the budget cannot be made finer inside it.
        let room = max(budget / 4, budget - max(0, others))
let t0 = Date()
        recut.checks += 1; recut.cutId += 1
        let cutId = recut.cutId
        // the pill waits for a face that needs cutting; a check that finds none shows nothing
        func startPill() {
            recut.pill?.invalidate()
            recut.pill = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: false) { [weak self, weak vp] _ in
                MainActor.assumeIsolated { self?.recut.pillShown += 1; vp?.showProgress("Refining surfaces…", fraction: 1) }
            }
        }
        if Self.mutated("pillBeforeCheck") { startPill() }
        let box = Unchecked((asks, base)), pill = Unchecked(startPill)
        cutter.queue.async { [weak self] in
            let (asks, base) = box.value
            var cuts: [Int: ViewCutter.Cut] = [:], scale = 1.0, failure: String?
            // a part the cutter refuses keeps the cut it has; the others go on
            var refusedKeys: Set<String> = []
            func refuse(_ a: Ask, _ e: Error) { refusedKeys.insert(a.body.key); if failure == nil { failure = "part \(a.pi): \(e)" } }
            var tols: [Int: ViewCutter.Tolerance] = [:]
            if RecutState.scriptDelay > 0 { Thread.sleep(forTimeInterval: RecutState.scriptDelay) }
            for a in asks where a.current != nil || a.tris <= room {
                do {
                    let t = try cutter.tolerances(key: a.body.key, body: a.body.json, view: a.view, px: px, glass: a.glass, current: everyFrame ? nil : a.current?.chord)
                    if t.recut { tols[a.pi] = t }
                } catch { refuse(a, error) }
            }
            if !tols.isEmpty {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { if let self, self.recut.inFlight, self.recut.cutId == cutId, self.recut.pill == nil { pill.value() } }
                }
                if RecutState.scriptDelay > 0 { Thread.sleep(forTimeInterval: RecutState.scriptDelay) }
                let kept = asks.filter { tols[$0.pi] == nil }.reduce(0) { $0 + $1.tris }
                let wanted = asks.filter { tols[$0.pi] != nil }
                do {
                    if coarsens {   // red: the budget grows every chord together, past the import's
                        for a in wanted { cuts[a.pi] = try cutter.cut(key: a.body.key, body: a.body.json, tol: tols[a.pi]!, scale: 6889) }
                    } else {
                        let r = try cutter.fit(wanted.map { .init(key: $0.body.key, json: $0.body.json, tol: tols[$0.pi]!, tris: $0.tris, drawn: $0.current) },
                                               room: max(budget / 4, room - kept))
                        scale = r.scale
                        for (a, c) in zip(wanted, r.cuts) {
                            switch c {
                            case .cut(let c): cuts[a.pi] = c
                            case .keep: break
                            case .refused(let why): refusedKeys.insert(a.body.key); if failure == nil { failure = "part \(a.pi): \(why)" }
                            }
                        }
                    }
                } catch { failure = "\(error)" }
                cutter.keep(Set(asks.map(\.body.key)))
            }
            var lean: LeanPack?
            if !cuts.isEmpty {
                do { lean = try Self.recutPack(base, cuts: cuts, placements: snapPlacements) } catch { failure = "\(error)" }
            }
            let out = Unchecked((cuts, lean, refusedKeys))
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.recut.pill?.invalidate(); self.recut.pill = nil
                    let waitingHere = self.recut.running
                    self.recut.running = []
                    self.viewport?.showProgress(nil)
                    self.recut.inFlight = false
                    if let failure { NSLog("Rendre: view cut: %@", failure) }
                    var (cuts, lean, refusedKeys) = out.value
                    self.recut.refused.formUnion(refusedKeys)
                    var stale = false
                    if lean != nil {
                        if gen == self.recut.generation, !self.jobRunning || (still && self.stillJob == nil), self.paintStroke.isEmpty {
                            self.adoptRecut(cuts: cuts, lean: &lean!, scale: scale, seconds: Date().timeIntervalSince(t0), still: still)
                        } else { stale = true }
                    }
                    if let p = self.recut.pending {
                        self.recut.pending = nil
                        self.recut.waiting = waitingHere + self.recut.waiting
                        let w = self.recut.waiting
                        self.recut.waiting = []
                        self.recutFor(camera: p.cam, height: p.height, aspect: p.aspect, still: p.still) { w.forEach { $0() } }
                    } else {
                        if stale && !still { self.recutSoon() }
                        waitingHere.forEach { $0() }
                    }
                }
            }
        }
    }

    /// Part pi's camera in its mesh space: the eye and the frame's side planes (widened 15%, plus the plane behind the
    /// eye) taken back through its explode transform and placement.
    func recutView(_ pi: Int, _ body: RecutBase.Body, camera cam: OrbitCamera, height H: Double, aspect A: Double) -> ViewCutter.View {
        let tanV = tan(cam.fovDegrees * Double.pi / 360), focal = H / (2 * tanV)
        let b = cam.basis, e = cam.position
        let tV = tanV * 1.15, tH = tanV * A * 1.15
        let world: [(SIMD3<Double>, Double)] = [b.right + b.forward * tH, -b.right + b.forward * tH, b.up + b.forward * tV, -b.up + b.forward * tV, b.forward]
            .map { n in (n, -simd_dot(n, e)) }
        let M = (placements[pi] ?? matrix_identity_double4x4) * body.xf
        let X = viewport?.renderer?.scene.partTransform(pi).map(Explodre.matrix) ?? matrix_identity_double4x4
        let W = X * M, inv = W.inverse
        let q = inv * SIMD4(e, 1)
        let A3 = simd_double3x3(SIMD3(W.columns.0.x, W.columns.0.y, W.columns.0.z), SIMD3(W.columns.1.x, W.columns.1.y, W.columns.1.z),
                                SIMD3(W.columns.2.x, W.columns.2.y, W.columns.2.z))
        let t = SIMD3(W.columns.3.x, W.columns.3.y, W.columns.3.z)
        let planes = world.map { n, d in SIMD4(A3.transpose * n, simd_dot(n, t) + d) }
        let box = pi < partBoxes.count ? partBoxes[pi] : nil
        let near = box.map { simd_length($0.mx - $0.mn) * 0.002 } ?? 1e-3
        return ViewCutter.View(frame: body.frame, eye: SIMD3(q.x, q.y, q.z), focalPx: focal, near: near, frustum: Self.mutated("recutNoFrustum") ? [] : planes)
    }

    /// The load's scene with each cut part's cut in place of its mesh, every placement applied, packed.
    nonisolated static func recutPack(_ base: RecutBase, cuts: [Int: ViewCutter.Cut], placements: [Int: simd_double4x4]) throws -> LeanPack {
        var parts = base.doc.parts
        for (pi, k) in base.docIndex.enumerated() {
            let P = placements[pi] ?? matrix_identity_double4x4, L0 = (pi < base.placed.count ? base.placed[pi] : nil) ?? matrix_identity_double4x4
            if let c = cuts[pi], let f = base.exact[pi]?.frame {
                let s = Float(f[0]), t = SIMD3(Float(f[1]), Float(f[2]), Float(f[3]))
                var pos = c.positions
                var i = 0
                while i + 2 < pos.count { pos[i] = pos[i] * s + t.x; pos[i + 1] = pos[i + 1] * s + t.y; pos[i + 2] = pos[i + 2] * s + t.z; i += 3 }
                parts[k].mesh = RendreMesh(positions: RendreGeometry(values: pos), normals: RendreGeometry(values: c.normals))
                parts[k].nrmFlat = false
                let PX = P * (base.exact[pi]?.xf ?? matrix_identity_double4x4)
                parts[k].raw[Placement.key] = Placement.isIdentity(PX) ? nil : Placement.json(PX)
            } else {
                let d = P * L0.inverse
                parts[k].raw[Placement.key] = Placement.isIdentity(d) ? nil : Placement.json(d)
            }
        }
        let doc = base.doc.copy(parts: parts)
        Placement.bake(doc)
        return try LeanPack.build(document: doc, library: try SharedData.materials(in: AppPaths.shared))
    }

    /// A cut swapped in: the solve cut kept for whatever reads it, paint carried over (a mesh part's by triangle, an
    /// exact part's replayed from its log), the labels following.
    private func adoptRecut(cuts: [Int: ViewCutter.Cut], lean: inout LeanPack, scale: Double, seconds: Double, still: Bool) {
        guard let vp = viewport, let r = vp.renderer else { return }
        let sc = r.scene
        for pi in cuts.keys where sc.solveRest[pi] == nil { sc.solveRest[pi] = sc.drawnRestSoup(part: pi) }
        var keep: [Int: [Float]] = [:]
        if sc.paintActive, let F = try? sc.paintFloats() {
            for pi in 0 ..< sc.partCount where (cuts[pi] == nil || Self.mutated("paintByTriIndex")) && pi != sc.groundPart {
                let tris = sc.paintCorners(part: pi).tris
                guard tris.contains(where: { t in (0 ..< 3).contains { F[t * 12 + $0 * 4 + 3] > 0 } }) else { continue }
                var v = [Float](); v.reserveCapacity(tris.count * 12)
                for t in tris { v += Array(UnsafeBufferPointer(start: F + t * 12, count: 12)) }
                keep[pi] = v
            }
        }
        let ts = Date()
        defer { recut.swapSeconds = Date().timeIntervalSince(ts) }
        do { try sc.replaceGeometry(&lean) } catch { vp.flash("Couldn’t refine the surfaces: \(error)", seconds: 4); return }
        for (pi, c) in cuts { recut.drawn[pi] = (c.faceChord, c.faceAngle) }
        paintCache = [:]
        let logged = Self.mutated("paintByTriIndex") ? [] : recut.base?.exact.keys.filter { !(paintLogs[$0] ?? []).isEmpty } ?? []
        if !keep.isEmpty || !logged.isEmpty, let F = try? sc.paintFloats() {
            for (pi, v) in keep {
                let tris = sc.paintCorners(part: pi).tris
                for (k, t) in tris.enumerated() where k * 12 + 12 <= v.count { for i in 0 ..< 12 { F[t * 12 + i] = v[k * 12 + i] } }
            }
            for pi in logged { replayPaint(pi, F) }
        }
        recut.scale = scale; recut.count += 1; recut.seconds = seconds; recut.stillCut = still
        if scale > 1.0001 { vp.flash(String(format: "Surfaces at %.1f px to fit", Prefs.surfacePx * scale), seconds: 2.4) }
        labelsFollow()
        vp.materialChanged()
    }

    /// An exact part's paint, drawn again from its dab log on the triangles drawn now.
    func replayPaint(_ pi: Int, _ F: UnsafeMutablePointer<Float>) {
        guard let r = viewport?.renderer else { return }
        let at = r.scene.paintCorners(part: pi).tris
        let rest = r.scene.drawnRestSoup(part: pi)
        guard !at.isEmpty, rest.pos.count == at.count * 9 else { return }
        for t in at { for i in 0 ..< 12 { F[t * 12 + i] = 0 } }
        let idx = PaintIndex(tris: Array(0 ..< at.count), pos: rest.pos, nrm: rest.nrm)
        for op in paintLogs[pi] ?? [] { op.apply(idx, F, at: at, throughWalls: Self.mutated("paintThroughWalls")) }
    }

    /// A part painted before dab logs (a file from an earlier build) keeps the cut its paint was laid on.
    func recutBlocked(_ pi: Int) -> Bool { recutPaintBlocked.contains(pi) }

    /// A dab or Fill on an exact part, as it stands at rest, onto its log (the first of a stroke keeps the log before).
    func logPaint(_ pi: Int, _ op: PaintOp) {
        guard pi < partExact.count, partExact[pi], recut.base?.exact[pi] != nil else { return }
        if paintLogBefore[pi] == nil { paintLogBefore[pi] = paintLogs[pi] ?? [] }
        var o = op
        if let xf = viewport?.renderer?.scene.partTransform(pi) { o = o.placed(Explodre.matrix(xf).inverse) }
        paintLogs[pi, default: []].append(o)
    }

    /// `paintLog` on a part record: 14 floats per op, base64.
    nonisolated static func readPaintLog(_ j: JSON?) -> [PaintOp]? {
        guard let s = j?.string, let d = Data(base64Encoded: s), d.count % 56 == 0 else { return nil }
        let f = d.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        return stride(from: 0, to: f.count, by: 14).compactMap { PaintOp(f[$0 ..< $0 + 14]) }
    }

    static func paintLogJSON(_ ops: [PaintOp]) -> JSON? {
        guard !ops.isEmpty else { return nil }
        let f = ops.flatMap(\.floats)
        return .string(f.withUnsafeBytes { Data($0) }.base64EncodedString())
    }
}
