import AppKit
import RendreDoc
import RendreScene
import RendreShared
import simd

/// What the queue tools read from a loaded scene, without its geometry.
struct QueueSeed: @unchecked Sendable {
    var partBoxes: [(mn: SIMD3<Double>, mx: SIMD3<Double>)?]
    var partUids: [String?]
    var partExcluded: [Bool]
    var partPlacements: [simd_double4x4?]
    var partRigs: [RigRecord.Loaded?]
    var clipsMissing: [Int: String]
    var partLinks: [String?]
    var partFrom: [String?]
    var partExact: [Bool]
    var recutBase: RecutBase?
    var partPaintLog: [Int: [PaintOp]]
    var partPaint: [Int: [Int: [Float]]]
    var importTriangles: Int
    var batch: JSON?
    var customShots: JSON?
    var looks: JSON?
    var mood: JSON?
    var exposure: Double?, bounces: Double?
    var dof: (aperture: Double, focusBias: Double, focusAbs: Double?)
    var keys: JSON?, keysActive: Bool, film: JSONObject?, anim: JSONObject?, frame: JSONObject?
    var explodre: JSONObject?
    var exAnswers: [(hinge: String?, hold: String?)]
    var partGroups: [String?], groupNames: [String: String]
    init(_ p: PreparedScene) {
        partGroups = p.partGroups; groupNames = p.groupNames
        explodre = p.explodre; exAnswers = p.partExAnswers
        partBoxes = p.partBoxes; partUids = p.partUids; partExcluded = p.partExcluded; importTriangles = p.importTriangles
        partPlacements = p.partPlacements; partRigs = p.partRigs; clipsMissing = p.clipsMissing; partLinks = p.partLinks; partPaint = p.partPaint; partFrom = p.partFrom; partExact = p.partExact; recutBase = p.recutBase; partPaintLog = p.partPaintLog
        batch = p.batch; customShots = p.customShots; looks = p.looks; mood = p.mood; exposure = p.lookExposure; bounces = p.bounces
        dof = (p.aperture, p.focusBias, p.focusAbs)
        keys = p.keys; keysActive = p.keysActive; film = p.film; anim = p.anim; frame = p.frame
    }
}

/// An open Shots dialog: the camera and dome rotation it opened on (closing puts them back), Moves or Stills, the
/// picked shot, its edits, the target, and a move's duration, weight, light sweep and scrub position.
struct ShotSession {
    enum Mode: String { case move, still }
    var snap: OrbitCamera
    var envRot0 = 0.0
    var mode = Mode.move
    var presetId: String?
    /// shot.override: only the axes the user moved.
    var az: [Double]?, el: [Double]?, fov: [Double]?
    var dist = 1.0
    /// nil = whole subject, else a part index.
    var target: Int?
    var origin: ShotRig.Origin?
    var dur = 5.0
    var w = 0.5
    var light = true
    /// The scrub's position, 0–1.
    var t = 0.0
    /// The Floor's visibility when the shot was picked (Explodre Void takes it away; leaving the shot puts it back).
    var floorVisible: Bool?
}

extension Document {
    // MARK: load and save

    func adoptQueue(_ q: QueueSeed) {
        partGroup = [:]
        for (i, g) in q.partGroups.enumerated() { if let g { partGroup[i] = g } }
        groupNames = q.groupNames; groupCollapsed = []; groupPick = []
        partBoxes = q.partBoxes; partUids = q.partUids; partExcluded = q.partExcluded; importTriangles = q.importTriangles
        placements = [:]
        for (i, m) in q.partPlacements.enumerated() { if let m { placements[i] = m } }
        adoptRigs(q.partRigs)
        clipsMissing = q.clipsMissing
        partLink = [:]; linkClip = nil
        for (i, l) in q.partLinks.enumerated() { if let l { partLink[i] = l } }
        partFrom = q.partFrom
        partExact = q.partExact
        adoptRecut(q.recutBase)
        paintLogs = q.partPaintLog
        recutPaintBlocked = Set(q.partPaint.keys.filter { pi in pi < q.partExact.count && q.partExact[pi] && q.partPaintLog[pi] == nil })
        adoptPaint(q.partPaint)
        lookExposure = q.exposure; lookBounces = q.bounces; lookDof = q.dof
        customShots = (q.customShots?.array ?? []).compactMap { j in
            (try? JSONSerialization.jsonObject(with: JSONCodec.serialize(j))) as? [String: Any]
        }.compactMap(ShotPreset.init(json:))
        looks = SavedLook.list(q.looks)
        refreshLooks()
        mood = Self.readMood(q.mood); preMood = nil
        refreshMoods()
        batchItems = []
        budgetHours = nil; budgetPriority = 0
        batchUid = nil; batchFolderRecord = nil; batchResumeOffer = false; batchSpliceWarned = false; batchShared = nil
        if let b = q.batch?.object {
            batchShared = b["shared"]   // Windows' table of the blobs its items share: carried through unread
            var seen = Set<String>()
            for j in b["items"]?.array ?? [] {
                guard let o = j.object else { continue }
                if var it = batchItem(fromFile: o, photos: b["photos"]?.array ?? []) {
                    if seen.contains(it.uid) { it.uid = BatchItem.newUid() }
                    seen.insert(it.uid)
                    batchItems.append(it)
                }
            }
            budgetPriority = b["priority"]?.double ?? 0
            if !Self.mutated("batchV1") {
                if let u = b["uid"]?.string, !u.isEmpty { batchUid = u }
                batchFolderRecord = BatchFolderRecord(json: b["folder"])
            }
            if let h = b["budgetHours"]?.double, h > 0 { applyBudget(hours: h) }
        }
        adoptFilm(keys: q.keys?.array ?? [], active: q.keysActive, film: q.film, anim: q.anim, frame: q.frame)
        // a file whose batch stopped part way: the drawer opens on one sentence and Finish
        if batchStarted && batchLeft > 0 && !Self.mutated("batchV1") {
            batchResumeOffer = true
            if let f = recordedBatchFolder() {
                for i in batchItems.indices where batchItems[i].status == .done {
                    if let o = batchItems[i].out, o.os ?? "mac" == "mac" { batchItems[i].resultURL = f.appendingPathComponent(o.name) }
                }
            }
            showTab(3)
        }
        batchDrawer?.refresh()
    }

    /// Any item finished, failed or caught rendering: the batch has run.
    var batchStarted: Bool { batchItems.contains { $0.status == .done || $0.status == .error || $0.interrupted || $0.error != nil } }
    /// Items not done.
    var batchLeft: Int { batchItems.filter { $0.status != .done }.count }

    /// "This batch stopped with 3 of 8 renders left." (the web's rtBatchResumeSentence)
    var batchResumeSentence: String {
        let n = batchItems.count, failed = batchItems.filter { $0.status == .error }.count
        return "This batch stopped with \(batchLeft) of \(n) render\(n == 1 ? "" : "s") left\(failed > 0 ? " (\(failed) failed)" : "")."
    }

    /// The batch as the file records it (r00000-460): every item with its uid, status, out, error and time; nil when
    /// the queue is empty. RENDRE_GATE_MUTATION batchV1 writes r459's (pending and held only, no state).
    func batchRecord() -> JSON? {
        let v1 = Self.mutated("batchV1")
        let keep = v1 ? batchItems.filter { $0.status == .pending || $0.status == .held } : batchItems
        guard !keep.isEmpty else { return nil }
        var b = JSONObject()
        if !v1 {
            if batchUid == nil { batchUid = "b" + randomHex(8) }
            b["v"] = .num(2)
            b["uid"] = .string(batchUid!)
        }
        b["budgetHours"] = budgetHours.map { .num($0) } ?? .null
        b["priority"] = .num(budgetPriority)
        if let sh = batchShared, !Self.mutated("batchSharedDropped") { b["shared"] = sh }
        if !v1 { b["folder"] = batchFolderRecord?.json ?? .null }
        // items that share a photo carry its number in `photos`, where each picture is written once
        var photos: [String] = []
        b["items"] = .array(keep.map { it in
            var o = fileRecord(it)
            if v1 { for k in ["uid", "status", "out", "error", "at"] { o[k] = nil } }
            if var post = o["post"]?.object, var ph = post["photo"]?.object, let url = ph["url"]?.string {
                let i = photos.firstIndex(of: url) ?? { photos.append(url); return photos.count - 1 }()
                ph["url"] = nil; ph["img"] = .num(Double(i))
                post["photo"] = .object(ph); o["post"] = .object(post)
            }
            return .object(o)
        })
        b["photos"] = photos.isEmpty ? nil : .array(photos.map { .string($0) })
        return .object(b)
    }

    /// Splices the queue into the file on disk (BatchFile), when the document has a .rendre there; awaited by a run
    /// so each status reaches the disk before the next step. An untitled scene has none (the autosave carries it).
    func batchSplice(crashHalfway: Bool = false) async {
        guard let job = batchSpliceJob(crashHalfway: crashHalfway) else { return }
        let r: Result<Date?, Error> = await withCheckedContinuation { c in BatchFile.queue.async { c.resume(returning: job()) } }
        batchSpliced(r)
    }

    /// A queue edit (add, remove, move, clear, retry): spliced in order, not awaited.
    func batchSpliceSoon() {
        guard let job = batchSpliceJob(crashHalfway: false) else { return }
        BatchFile.queue.async { let r = job(); DispatchQueue.main.async { MainActor.assumeIsolated { self.batchSpliced(r) } } }
    }

    /// The splice now, on this thread (a window closing mid-run).
    func batchSpliceNow() {
        guard let job = batchSpliceJob(crashHalfway: false) else { return }
        batchSpliced(BatchFile.queue.sync { job() })
    }

    private func batchSpliceJob(crashHalfway: Bool) -> (@Sendable () -> Result<Date?, Error>)? {
        guard let file = fileURL, fileType == DocumentTypes.rendre, !Self.mutated("batchV1") else { return nil }
        let b = Unchecked((batchRecord(), self as NSFilePresenter))
        return { Result { try BatchFile.splice(b.value.0, into: file, presenter: b.value.1, crashHalfway: crashHalfway) } }
    }

    private func batchSpliced(_ r: Result<Date?, Error>) {
        switch r {
        case .success(let d): if let d { fileModificationDate = d }
        case .failure(let e):
            guard !batchSpliceWarned else { return }
            batchSpliceWarned = true
            viewport?.flash("Batch couldn’t write its progress into \(fileURL?.lastPathComponent ?? "the scene file"): \(e). The file was left as it is.", seconds: 6)
        }
    }

    /// The folder the batch last rendered into, as this Mac can reach it: relative to the scene file first, then the
    /// path a Mac wrote; nil when neither is a folder here.
    func recordedBatchFolder() -> URL? {
        guard let r = batchFolderRecord else { return nil }
        func dir(_ u: URL) -> URL? {
            var d: ObjCBool = false
            return FileManager.default.fileExists(atPath: u.path, isDirectory: &d) && d.boolValue ? u : nil
        }
        if let rel = r.rel, !rel.isEmpty, let base = fileURL?.deletingLastPathComponent(),
           let u = dir(URL(fileURLWithPath: rel, isDirectory: true, relativeTo: base).standardizedFileURL) { return u }
        if r.os == "mac", let a = r.abs, a.hasPrefix("/"), let u = dir(URL(fileURLWithPath: a, isDirectory: true).standardizedFileURL) { return u }
        return nil
    }

    /// rendreSerializeFile's batch (every item with its state, the request before any budget) and customShots.
    func writeQueue(into doc: RendreDocument) {
        doc.batch = batchRecord()
        doc.customShots = customShots.isEmpty ? nil : docJSON(customShots.map(\.json))
        doc.scene["looks"] = looks.isEmpty ? nil : .array(looks.map(\.json))
        writeMood(into: doc)
        writeFilm(into: doc)
    }

    // MARK: framing

    var viewAspect: Double {
        guard let vp = viewport else { return 1 }
        return Double(vp.bounds.width) / Double(max(1, vp.bounds.height))
    }

    /// The vertical FOV a fit at render aspect `a` is solved with, so the subject fits the safe box.
    func fitFov(aspect a: Double) -> (Double) -> Double {
        let A = viewAspect
        return { ShotRig.boxFov(viewFov: $0, viewAspect: A, renderAspect: a) }
    }

    /// rtShotBounds: the target part when it is shown and has triangles, else every shown import not excluded from
    /// framing; the fallback box when none.
    /// Boxes are where the parts stand (an explode's transforms), or at `atSpread` when a shot frames the end of its move.
    func shotBounds(target: Int?, atSpread: Double? = nil) -> ShotBounds {
        let words = viewport?.renderer.map { r in (0 ..< r.scene.partCount).map { r.scene.partWord($0) } } ?? []
        func shown(_ i: Int) -> Bool { i < words.count ? words[i] & 0x8000_0000 == 0 : true }
        let at = Self.mutated("exFrameAssembled") && atSpread != nil ? 0 : atSpread
        if let t = target, t < partBoxes.count, shown(t), let b = exPartBox(t, atSpread: at), let u = ShotBounds.union([b]) { return u }
        let boxes = partBoxes.indices.compactMap { i -> (mn: SIMD3<Double>, mx: SIMD3<Double>)? in
            guard shown(i), !(i < partExcluded.count && partExcluded[i]) else { return nil }
            return exPartBox(i, atSpread: at)
        }
        return ShotBounds.union(boxes) ?? .fallback
    }

    var groundY: Double { viewport?.camera?.groundY ?? home?.groundY ?? 0 }

    // MARK: menu

    @objc func openShotsMenu(_ sender: Any?) { openShots() }
    @objc func openTurntableMenu(_ sender: Any?) { openTurntable() }
    @objc func addToBatchMenu(_ sender: Any?) { batchAddStill() }

    // MARK: Shots

    /// The tiles of the session's mode: the presets, then the scene's saved shots of that kind.
    var shotPresets: [ShotPreset] {
        shotSession?.mode == .move ? ShotPreset.moves + customShots.filter { $0.kind != "still" }
                                   : ShotPreset.stills + customShots.filter { $0.kind == "still" }
    }
    private var allShotPresets: [ShotPreset] { ShotPreset.moves + ShotPreset.stills + customShots }

    /// _rtShotActivePreset: the picked shot with the axes the session moved.
    func activeShot(_ session: ShotSession? = nil) -> ShotPreset? {
        guard let s = session ?? shotSession, let id = s.presetId, var P = allShotPresets.first(where: { $0.id == id }) else { return nil }
        if let a = s.az { P.az = a }
        if let e = s.el { P.el = e }
        if let f = s.fov { P.fov = f }
        return P
    }

    /// The aspect a session's fit is solved at: the document's one aspect.
    func shotAspect(_ s: ShotSession) -> Double { docAspect }

    func openShots() {
        guard let vp = viewport, vp.renderer != nil, stillJob == nil, !movieRecording, !animPlaying else { return }
        animStop()
        guard let cam = vp.camera else { return }
        if turntableCard != nil { closeTurntable() }
        if filmCard != nil { closeFilm() }
        if animRenderCard != nil { closeAnimRender() }
        if motionCard != nil { closeMotion() }
        if motionsCard != nil { closeMotions() }
        if shotSession != nil { closeShots() }
        var s = ShotSession(snap: cam, envRot0: env.rot)
        if vp.selectedPart >= 0 && vp.selectedPart < partBoxes.count { s.target = vp.selectedPart }
        shotSession = s
        let card = ShotsCard(document: self)
        shotsCard = card
        vp.showCard(card)
        vp.safeAspect = shotAspect(s)
        card.sync()
    }

    /// The Moves / Stills switch: the framing stays until a tile in the other grid is picked.
    func setShotMode(_ m: ShotSession.Mode) {
        guard var s = shotSession, s.mode != m else { return }
        stopShotPreview()
        s.mode = m
        shotSession = s
        viewport?.safeAspect = shotAspect(s)
        shotsCard?.rebuildTiles()
        shotsCard?.sync()
    }

    /// rtShotSelect: the camera and dome go back to where the dialog opened, the origin is solved there, the edits
    /// clear, duration and weight take the shot's own, and the shot lands at t = 0. A still's aspect becomes the
    /// render aspect.
    func selectShot(_ id: String) {
        guard var s = shotSession, let P = allShotPresets.first(where: { $0.id == id }) else { return }
        stopShotPreview()
        restoreShotRoom(s)
        s.presetId = id; s.az = nil; s.el = nil; s.fov = nil; s.dist = P.dist ?? 1; s.t = 0
        s.dur = film.duration; s.w = P.w ?? 0.5; s.light = true
        // a saved shot frames what it was saved on: its part by uid (then by name), or the whole subject
        if P.id.hasPrefix("custom_"), !Self.mutated("shotTargetIgnored") {
            s.target = P.targetUid.flatMap { u in partUids.firstIndex(of: u) ?? partNames.firstIndex(of: u) }
        }
        if P.exProfile != nil && ex.solved == nil && ex.armed == nil {
            // the solve runs off the main thread first; the pick then goes on as if it had been there
            shotSession = s
            exSolveAsync { [weak self] _ in self?.selectShot(id) }
            return
        }
        exArm(P)
        // the frame does not breathe: the fit is solved once, at the spread the move ends on
        ex.shotEnd = ex.solved != nil ? ex.motion.spread : nil
        s.origin = ShotRig.origin(camera: s.snap, bounds: shotBounds(target: s.target, atSpread: (ex.shotEnd ?? 0) > 0 ? ex.shotEnd : nil), envRot: s.envRot0)
        s.floorVisible = floorShown
        if P.floor == "hide" { exSetFloorVisible(false) }
        shotSession = s
        if P.kind == "still", let a = P.aspect { setRenderAspect(a) }
        applyShot()
        if P.kind != "still" { animTakeShot(P) }
        shotsCard?.sync()
    }

    func setShotTarget(_ t: Int?) {
        guard var s = shotSession else { return }
        s.target = t
        if s.presetId != nil { s.origin = ShotRig.origin(camera: s.snap, bounds: shotBounds(target: t, atSpread: (ex.shotEnd ?? 0) > 0 ? ex.shotEnd : nil), envRot: s.envRot0) }
        shotSession = s
        applyShot(); animShotKeep()
    }

    /// An axis slider moved: a still's two ends take the value together; a move's start (end 0) or end (end 1) alone.
    func setShotAxis(_ axis: String, _ v: Double, end: Int? = nil) {
        guard var s = shotSession, s.presetId != nil, let P = activeShot() else { return }
        func pair(_ cur: [Double]) -> [Double] { guard let e = end else { return [v, v] }; var p = cur; p[e] = v; return p }
        switch axis {
        case "az": s.az = pair(P.az)
        case "el": s.el = pair(P.el)
        default: let f0 = s.origin?.fov0 ?? s.snap.fovDegrees; s.fov = pair(P.fov ?? [f0, f0])
        }
        shotSession = s
        applyShot(); animShotKeep()
    }

    func setShotDistance(_ d: Double) {
        guard var s = shotSession else { return }
        s.dist = d; shotSession = s
        applyShot(); animShotKeep()
    }

    /// Shots' Duration is the clock's length.
    func setShotDuration(_ d: Double) { shotSession?.dur = d; var f = film; f.duration = min(240, max(2, d)); setFilm(f) }

    func setShotWeight(_ w: Double) {
        guard shotSession != nil else { return }
        shotSession?.w = w
        applyShot(); animShotKeep()
    }

    /// Light sweep: coupled ↔ off, for a shot that has one.
    func toggleShotLight() {
        guard let P = activeShot(), P.light != nil else { return }
        shotSession?.light.toggle()
        applyShot(); animShotKeep()
        shotsCard?.sync()
    }

    func scrubShot(_ t: Double) {
        guard shotSession != nil, shotPreviewTimer == nil else { return }
        shotSession?.t = t
        applyShot()
    }

    /// rtShotApply: the camera (and the dome, light-coupled) at the session's scrub position.
    func applyShot() {
        guard let s = shotSession, let o = s.origin, let P = activeShot(), let vp = viewport else { return }
        if s.mode == .still, let c = P.cam, !Self.mutated("viewDropsCamera") { vp.camera = c.camera(groundY: groundY); return }
        let a = shotAspect(s)
        vp.camera = ShotRig.eval(P, t: s.mode == .still ? 0 : s.t, origin: o, dist: s.dist, weight: s.w, duration: s.dur, aspect: a,
                                 floorY: groundY + OrbitCamera.floorEps, fitFov: fitFov(aspect: a))
        if let e = shotExplode(P, s, t: s.mode == .still ? 0 : s.t) { exApplySnap(e) }
        if s.mode == .move, let r = ShotRig.envRot(P, t: s.t, origin: o, weight: s.w, duration: s.dur, coupled: s.light), abs(env.rot - r) > 1e-3 {
            var e = env; e.rot = r; setEnv(e)
        } else if s.mode == .move, P.light != nil, !s.light, abs(env.rot - o.envRot0) > 1e-3 {
            var e = env; e.rot = o.envRot0; setEnv(e)
        }
    }

    /// Explodre riding a shot (rtShotApply): the amount the move ends on times the shot's factor, the lift on the same
    /// out-and-back, the turn on the camera's ease (a turn that unwinds reads as a mistake). nil without a solve.
    func shotExplode(_ P: ShotPreset, _ s: ShotSession, t: Double) -> ExplodreSnap? {
        guard ex.solved != nil, let end = ex.shotEnd, end > 0 else { return nil }
        let e = ShotRig.ease(t, P, s.w, duration: s.dur)
        let f = ShotRig.exFactor(P, e: e, isStill: s.mode == .still, tRaw: ShotRig.held(t, P, duration: s.dur))
        return ExplodreSnap(spread: end * f, lift: P.exLift.map { ShotRig.lerp($0[0], $0[1], f) } ?? 0,
                            turn: P.exTurn.map { ShotRig.lerp($0[0], $0[1], e) } ?? 0)
    }

    /// rtShotRestore: the camera and the dome's rotation the dialog opened on, the Floor, and the explode the shot found.
    func restoreShotRoom(_ s: ShotSession) {
        if let f = s.floorVisible { exSetFloorVisible(f); shotSession?.floorVisible = nil }
        if ex.solved != nil, let end = ex.shotEnd {
            ex.motion.spread = end; ex.motion.lift = 0; ex.motion.gturn = 0; exApply(); exSync()
        }
        ex.shotEnd = nil
        exDisarm()
        viewport?.camera = s.snap
        if abs(env.rot - s.envRot0) > 1e-9 { var e = env; e.rot = s.envRot0; setEnv(e) }
    }

    /// Closing without rendering puts the camera and the dome back.
    func closeShots() {
        stopShotPreview()
        if let s = shotSession { restoreShotRoom(s) }
        shotSession = nil; shotsCard = nil
        viewport?.showCard(nil)
        viewport?.safeAspect = stillSettings.aspect
    }

    var shotPreviewing: Bool { shotPreviewTimer != nil || (animPlaying && anim.cam == .shot) }

    /// ▶ Preview: the move plays as the animation's camera, with every other type that is on.
    func toggleShotPreview() {
        if animPlaying { animStop(); return }
        guard let s = shotSession, s.presetId != nil, s.mode == .move, !movieRecording else { return }
        animShotKeep()
        guard animSetCamera(.shot) else { return }
        animTogglePlay()
    }

    func stopShotPreview() {
        guard shotPreviewTimer != nil else { return }
        shotPreviewTimer?.invalidate(); shotPreviewTimer = nil
        shotsCard?.sync()
    }

    /// Render this still: the camera stays where the still put it (one undo step back), the dialog closes and the
    /// Render Still sheet opens.
    func renderShot() {
        guard !stageBusy, let s = shotSession, s.presetId != nil, let vp = viewport, let now = vp.camera else { return }
        if now != s.snap { registerCameraUndo(s.snap, actionName: "Shot"); settled = now }
        shotSession = nil; shotsCard = nil
        vp.showCard(nil)
        renderStill(nil)
    }

    /// Save as new shot: the active shot with its edits, named, scene-local (rt.customShots), of the session's kind.
    func saveShot(named name: String) {
        guard let P = activeShot(), let s = shotSession else { return }
        let id = "custom_" + String((0 ..< 7).map { _ in "0123456789abcdefghijklmnopqrstuvwxyz".randomElement()! })
        let still = s.mode == .still
        // the whole recipe with its edits (every channel), under a new id and name
        var e = P
        e.id = id; e.kind = still ? "still" : "move"; e.name = name; e.tags = still ? "custom still" : "custom move"; e.wantsPart = false
        if P.dolly != nil { e.rad = nil }
        e.w = s.w; e.dur = s.dur; e.dist = s.dist; e.targetUid = nil
        if Self.mutated("shotSaveDropsRecipe") {
            e = ShotPreset(id: id, kind: e.kind, name: name, tags: e.tags, az: P.az, el: P.el, fov: P.fov, rad: e.rad, dolly: P.dolly, aspect: P.aspect)
            e.w = s.w; e.dur = s.dur
        }
        if let t = s.target, t < partNames.count { e.targetUid = (t < partUids.count ? partUids[t] : nil) ?? partNames[t] }
        customShots.append(e)
        shotSession?.presetId = id
        updateChangeCount(.changeDone)
        shotsCard?.rebuildTiles()
        shotsCard?.sync()
        viewport?.flash("Saved “\(name)” — it rides in this scene’s .rendre file.", seconds: 4)
    }

    // MARK: Turntable

    func openTurntable() {
        guard let vp = viewport, vp.renderer != nil, stillJob == nil, !movieRecording, !animPlaying else { return }
        if shotSession != nil { closeShots() }
        if filmCard != nil { closeFilm() }
        if animRenderCard != nil { closeAnimRender() }
        if motionCard != nil { closeMotion() }
        if motionsCard != nil { closeMotions() }
        if turntableCard != nil { return }
        let card = TurntableCard(document: self)
        turntableCard = card
        vp.showCard(card)
        vp.safeAspect = docAspect
        card.sync()
    }

    func closeTurntable() {
        guard !movieRecording else { movieCancel = true; stillJob?.cancel(); return }
        turntableCard = nil
        viewport?.showCard(nil)
        viewport?.safeAspect = stillSettings.aspect
    }

    func setTurntable(_ t: TurntableSettings) {
        guard !movieRecording else { return }
        turntable = t
        turntableCard?.sync()
        animRenderCard?.sync()
    }

    /// Cam Pan / Ease on the Turntable card: the animation's turn camera takes them.
    func setTurnOptions(ease: Bool, camPan: Bool) {
        guard !movieRecording else { return }
        animStop(); animTouch()
        anim.turnEase = ease; anim.turnCamPan = camPan
        updateChangeCount(.changeDone)
        animChanged()
        turntableCard?.sync()
    }

    /// The camera the turn starts from: the user's own view (a held preview session keeps it while the stage shows a frame).
    var turnViewCamera: OrbitCamera? { animRun?.hold.camera ?? viewport?.camera }

    /// Start, End, Zoom, Aim and Back and forth: one undo step each. The spin follows live: the stage shows the first frame.
    func setTurnSpan(_ name: String, _ edit: (inout AnimSettings) -> Void) {
        guard !movieRecording else { return }
        let old = anim
        animStop(); animTouch()
        edit(&anim)
        if anim.cam == .turn { anim.loop = turnSpin(camera: turnViewCamera, anim: anim, aspect: docAspect)?.loops ?? anim.loop }
        guard anim != old else { turntableCard?.sync(); return }
        undoManager?.registerUndo(withTarget: self) { doc in
            MainActor.assumeIsolated { doc.setTurnSpan(name) { $0 = old } }
        }
        undoManager?.setActionName(name)
        updateChangeCount(.changeDone)
        animChanged()
        turntableCard?.sync()
        if anim.cam == .turn { animScrub(0) }
    }

    /// Set from view: Start and End back to the view's angle and a full turn; an Aim on the view takes the camera's target and distance again.
    func turnFromView() {
        guard let cam = turnViewCamera else { return }
        setTurnSpan("Turntable From View") { a in
            a.turnStart = nil; a.turnEnd = nil
            if a.turnAim != nil { a.turnAim = TurnAim(target: cam.target, dist: cam.distance) }
        }
    }

    func turnAimView(_ on: Bool) {
        let cam = turnViewCamera
        setTurnSpan("Turntable Aim") { a in a.turnAim = on ? cam.map { TurnAim(target: $0.target, dist: $0.distance) } : nil }
    }

    func turnResetSpan() { setTurnSpan("Reset Turntable") { $0.resetTurnSpan() } }

    func turntableSpin() -> TurntableSpin? { turnSpin(camera: viewport?.camera, anim: anim, aspect: docAspect) }

    /// The bare dev executable running a gate's job with no window (--link-run): it reads the mutations too.
    nonisolated(unsafe) static var cliGate = false

    /// A gate's red runs (script runs only), RENDRE_GATE_MUTATION as a comma list: turntableTight halves the spin's
    /// radius; filmEaseLinear plays every Film segment linearly; filmNoAlpha writes the transparent .mov as ProRes 422;
    /// aspectSplit gives Film its own aspect again (the cards and shot fits read it, a chosen aspect leaves it alone); aspectKeepFilm keeps a file's film
    /// aspect on open; keyDead makes ANIMATION › ◆ Key do nothing.
    /// Read off the main thread too (a still's band loop): it touches only the environment.
    nonisolated static func mutated(_ m: String) -> Bool {
        guard TestScript.path != nil || cliGate, let v = AppPaths.env("RENDRE_GATE_MUTATION") else { return false }
        return v.split(separator: ",").contains { $0 == Substring(m) }
    }

    var turntablePreviewing: Bool { animPlaying && anim.cam == .turn }

    /// ▶ Preview: the turn is the animation's camera and plays with every other type that is on.
    func toggleTurntablePreview() {
        if animPlaying { animStop(); return }
        guard !stageBusy, animSetCamera(.turn) else { return }
        animTogglePlay()
    }

    /// Kept for the callers that put every preview away.
    func stopTurntablePreview() {}

    /// What the render clock knows this scene by: its model's import name and triangle count.
    var clockScene: String { "\(importedName ?? "")|\(importTriangles)" }
    /// The stage's seconds per sample per megapixel at rest on this scene (nil before a frame at rest).
    var stageK: Double? { viewport?.restSecondsPerSampleMP }

    /// The estimate for a render of W×H at `spp`, `frames` times (a film when more than one), on this scene, on this Mac.
    func estimateSeconds(_ W: Int, _ H: Int, _ spp: Int, frames: Int = 1) -> Double {
        RenderClock.shared.estimate(RenderJob(W: W, H: H, spp: spp, frames: frames, film: frames > 1), scene: clockScene, stageK: stageK).seconds
    }

    /// A still's job as the clock prices it: the passes `st` asks for on this scene.
    func renderJob(_ st: StillSettings) -> RenderJob {
        let (W, H) = st.size
        let display = !st.format.isEXR, png = st.format == .png8 || st.format == .png16
        let hasFloor = (viewport?.renderer?.scene.groundPart ?? -1) >= 0 && !floorHiddenByScene
        return RenderJob(W: W, H: H, spp: st.samples, denoise: st.denoise, accurateShadow: display && st.shadowCatcher && st.shadowAccurate && hasFloor,
                         extras: display && (st.shadowCatcher || st.mattes),
                         envLayer: png && Prefs.embedAfterImage && Prefs.embedAfterImageEnv, cutout: st.transparent && !(display && st.shadowCatcher), catcher: display && st.shadowCatcher)
    }

    func stillEstimate(_ st: StillSettings) -> RenderClock.Estimate {
        RenderClock.shared.estimate(renderJob(st), scene: clockScene, stageK: stageK)
    }

    /// Runs a still job off the main thread; progress arrives on the main thread at most every 0.1 s.
    static func run(_ job: StillJob, progress: @escaping @MainActor (StillProgress) -> Void) async -> Result<StillResult, Error> {
        await withCheckedContinuation { (c: CheckedContinuation<Result<StillResult, Error>, Never>) in
            let last = LastReport()
            let cb = Unchecked(progress)
            DispatchQueue.global(qos: .userInitiated).async {
                let out = Result { try job.run { p in
                    let now = CACurrentMediaTime()
                    guard now - last.t > 0.1 else { return }
                    last.t = now
                    DispatchQueue.main.async { MainActor.assumeIsolated { cb.value(p) } }
                } }
                c.resume(returning: out)
            }
        }
    }

    // MARK: Batch

    func batchLabel(look: String? = nil) -> String {
        let bank = (try? SharedData.wordBank(in: AppPaths.shared)) ?? WordBank(adjectives: ["drifting"], nouns: ["nebula"])
        return FileNaming.base(importedName: importedName, tag: look, bank: bank)
    }

    /// Everything the preview draws from, taken as it stands: what a batch item stores and `applySnapshot` puts back.
    /// `Document.pictureState` lists every stored property of the document with where its state goes, and the `batchstate`
    /// gate fails on a property that is in neither the snapshot nor the list of those that do not change the picture.
    /// `light`: only what a person's edit can change (a held preview compares it, per scrub frame), without the paint, Filigrana and Explodre captures.
    func currentSnapshot(light: Bool = false) -> BatchSnapshot? {
        guard let vp = viewport, let cam = vp.camera, let r = vp.renderer else { return nil }
        var s = BatchSnapshot(camera: cam, viewSize: vp.bounds.size, env: env, parts: (0 ..< r.scene.partCount).map(partMaterial),
                              ex: exSnap, floorVisible: floorShown || stillSettings.transparent,
                              visible: (0 ..< r.scene.partCount).map { $0 == r.scene.groundPart || isPartVisible($0) }, bg: bgColor,
                              exposure: Double(r.lookWord(29)), dof: (r.aperture, r.focusBias, r.focusAbs), style: r.style)
        let l = look
        s.lookRest = LookRest(bounces: l.bounces, bloom: l.bloom, spread: l.spread, aberration: l.aberration, floorShadow: floorShadow,
                              dispersion: Double(r.lookWord(44)))
        s.exMode = ExplodreMode(feel: ex.motion.feel, order: ex.motion.order, pattern: ex.pattern)
        s.photo = photo
        s.labels = labels; s.labelTime = labelTime; s.volTime = volTime
        s.section = SectionSnap(on: sectionOn, axis: sectionAxis, slice: sectionSlice, sign: sectionSign)
        s.placements = placements
        var shown: [Int: Double] = [:]
        for (pi, rp) in rigs { if let f = rp.shown { shown[pi] = f } }
        s.rigShown = shown
        if animRun?.tracksMoved == true, let m = r.scene.moved?.current, !m.isEmpty { s.trackMoves = m }
        if light { return s }
        s.paint = capturePaint()
        s.fili = fili.map { FiliSwitches(on: $0.on, lines: $0.settings.lines, creaseDashes: $0.settings.creaseDashes, membrane: $0.settings.membrane, opacity: $0.settings.opacity) }
        s.mix = MixSnap(envelope: r.mixEnvelope, time: r.lightTime)
        s.exFine = captureExFine()
        s.volResume = volResume
        return s
    }

    /// The safe box's crop of the viewport's picture, 160 px on the long side.
    func batchThumb() -> NSImage? {
        guard let vp = viewport, let img = vp.blitSnapshot() else { return nil }
        let box = vp.safeBoxRect ?? CGRect(origin: .zero, size: vp.bounds.size)
        let sx = Double(img.width) / Double(vp.bounds.width), sy = Double(img.height) / Double(vp.bounds.height)
        let x0 = Int(box.minX * sx), w = max(1, Int(box.width * sx)), h = max(1, Int(box.height * sy))
        let y0 = Int(box.minY * sy)   // the snapshot's rows run down from the top, as the box's y does
        guard let prov = CGDataProvider(data: Data(img.bytes) as CFData),
              let full = CGImage(width: img.width, height: img.height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: img.width * 4,
                                 space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                                 provider: prov, decode: nil, shouldInterpolate: true, intent: .defaultIntent),
              let crop = full.cropping(to: CGRect(x: x0, y: y0, width: min(w, img.width - x0), height: min(h, img.height - y0))) else { return nil }
        let k = 160.0 / Double(max(crop.width, crop.height))
        let tw = max(1, Int(Double(crop.width) * k)), th = max(1, Int(Double(crop.height) * k))
        guard let ctx = CGContext(data: nil, width: tw, height: th, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(crop, in: CGRect(x: 0, y: 0, width: tw, height: th))
        return ctx.makeImage().map { NSImage(cgImage: $0, size: NSSize(width: tw / 2, height: th / 2)) }
    }

    /// + Add still (and the Render sheet's + Batch): the current view at the Render Still settings.
    func batchAddStill() {
        guard let snap = currentSnapshot() else { return }
        batchAddStill(snapshot: snap, label: batchLabel(), announce: true)
    }

    /// A still of `snap` at the Render Still settings, named `label`.
    func batchAddStill(snapshot snap: BatchSnapshot, label: String, announce: Bool) {
        let (W, H) = stillSettings.size
        var it = BatchItem(id: batchIdSeq, label: label, W: W, H: H, SPP: stillSettings.samples,
                           geomKey: (importedName ?? "", importTriangles))
        batchIdSeq += 1
        it.alpha = stillSettings.transparent; it.denoise = stillSettings.denoise
        if !Self.mutated("batchDropsStillOptions") {
            it.format = stillSettings.format; it.mattes = stillSettings.mattes
            it.catcher = (stillSettings.shadowCatcher, stillSettings.shadowAccurate, stillSettings.shadowStrength)
        }
        it.snapshot = snap
        it.lights = lights
        it.thumb = batchThumb()
        it.thumbDataURL = it.thumb.flatMap(imageDataURL)
        it.at = Date()
        batchItems.append(it)
        if let h = budgetHours { applyBudget(hours: h) }
        updateChangeCount(.changeDone)
        showTab(3)
        batchDrawer?.refresh()
        batchSpliceSoon()
        if announce { viewport?.flash("Added still to Batch.", seconds: 1.6) }
    }

    func batchJob(_ it: BatchItem) -> RenderJob {
        if it.kind == .film { return RenderJob(W: it.W, H: it.H, spp: it.SPP, frames: it.frames, film: true) }
        var st = StillSettings()
        st.width = it.W; st.height = it.H; st.aspect = Double(it.W) / Double(max(1, it.H)); st.longEdge = max(it.W, it.H)
        st.samples = it.SPP; st.denoise = it.denoise; st.format = it.format; st.mattes = it.mattes; st.transparent = it.alpha
        st.shadowCatcher = it.catcher.on; st.shadowAccurate = it.catcher.accurate
        return renderJob(st)
    }

    func batchItemEstimate(_ it: BatchItem) -> RenderClock.Estimate {
        RenderClock.shared.estimate(batchJob(it), scene: clockScene, stageK: batchStageK ?? stageK)
    }

    /// An item's seconds: what is left of the one rendering (its own progress), else its whole estimate.
    func batchItemSeconds(_ it: BatchItem) -> Double {
        guard it.status == .running, let live = batchLive, live.id == it.id else { return batchItemEstimate(it).seconds }
        let job = batchJob(it), el = Date().timeIntervalSince(live.start)
        if job.film, let m = movieProgress, m.done > movieResumed {
            if Self.mutated("batchEstimateConstantK") { return batchItemEstimate(it).seconds }
            return Date().timeIntervalSince(m.t0) / Double(m.done - movieResumed) * Double(max(0, m.of - m.done))
        }
        return RenderClock.shared.remaining(job, scene: clockScene, stageK: batchStageK ?? stageK, elapsed: el, traceLeft: live.traceLeft, inPost: live.inPost)
    }
    var batchPendingSeconds: Double { batchItems.filter { $0.status == .pending || $0.status == .running }.reduce(0) { $0 + batchItemSeconds($1) } }
    /// True when an item still to render is priced with nothing measured on this scene.
    var batchEstimateRough: Bool { batchItems.contains { ($0.status == .pending || $0.status == .running) && batchItemEstimate($0).rough } }

    /// The still in flight reported: its trace's own time left, or that it is past the trace.
    func stillProgressed(_ p: StillProgress, follower: Bool) {
        guard let live = batchLive else { return }
        batchLive?.inPost = follower || p.phase != .tracing
        batchLive?.traceLeft = follower ? nil : p.etaSeconds
        // the trace's progress fraction is scaled to leave room for the denoise (0.95) or the save (0.98)
        if !follower, p.phase == .tracing, let left = p.etaSeconds, let it = batchItems.first(where: { $0.id == live.id }) {
            let job = batchJob(it)
            RenderClock.shared.tracing(job, scene: clockScene, fraction: p.fraction / (job.denoise ? 0.95 : 0.98), left: left)
        }
    }

    func applyBudget(hours: Double) {
        budgetHours = hours
        BatchBudget.apply(&batchItems, hours: hours, priority: budgetPriority, sec: batchItemSeconds)
        batchDrawer?.refresh()
    }

    func clearBudget() {
        budgetHours = nil
        for i in batchItems.indices where batchItems[i].status == .pending {
            if let s = batchItems[i].origSPP { batchItems[i].SPP = s }
            if let wh = batchItems[i].origWH { (batchItems[i].W, batchItems[i].H) = wh }
        }
        batchDrawer?.refresh()
    }

    func batchRemove(_ id: Int) {
        guard let i = batchItems.firstIndex(where: { $0.id == id }), batchItems[i].status != .running else { return }
        batchItems.remove(at: i); updateChangeCount(.changeDone)
        if batchLeft == 0 { batchResumeOffer = false }
        batchDrawer?.refresh(); batchSpliceSoon()
    }

    func batchMove(_ id: Int, _ d: Int) {
        guard let i = batchItems.firstIndex(where: { $0.id == id }) else { return }
        let j = i + d
        guard j >= 0, j < batchItems.count, batchItems[i].status != .running, batchItems[j].status != .running else { return }
        batchItems.swapAt(i, j); updateChangeCount(.changeDone); batchDrawer?.refresh(); batchSpliceSoon()
    }

    /// A row's W, H or samples typed: editable while pending; the typed value is the new request.
    func batchSet(_ id: Int, W: Int? = nil, H: Int? = nil, SPP: Int? = nil) {
        guard let i = batchItems.firstIndex(where: { $0.id == id }), batchItems[i].status == .pending else { return }
        if let W { batchItems[i].W = max(64, W) }
        if let H { batchItems[i].H = max(64, H) }
        if let SPP { batchItems[i].SPP = max(1, SPP); batchItems[i].origSPP = batchItems[i].SPP }
        if W != nil || H != nil { batchItems[i].origWH = (batchItems[i].W, batchItems[i].H) }
        updateChangeCount(.changeDone)
        batchDrawer?.refresh()
        batchSpliceSoon()
    }

    func batchClearDone() {
        batchItems.removeAll { $0.status == .done || $0.status == .error || $0.status == .held }
        batchResumeOffer = false
        batchDrawer?.refresh()
        batchSpliceSoon()
    }

    /// A failed row's ↻: back to pending, to render on the next Start or Finish.
    func batchRetry(_ id: Int) {
        guard !batchRunning, let i = batchItems.firstIndex(where: { $0.id == id }), batchItems[i].status == .error else { return }
        batchItems[i].status = .pending; batchItems[i].error = nil; batchItems[i].at = Date()
        batchDrawer?.refresh()
        batchSpliceSoon()
    }

    /// ▶ Finish (a reopened batch that stopped part way): everything not done, in queue order, into the folder the batch
    /// last rendered into (asked for as Start asks when this Mac cannot reach it). A finished render whose file is
    /// still there and matches its record is kept; one missing is rendered again; one changed since is never
    /// overwritten (kept, with a note); one made on another computer is trusted.
    func batchFinishClicked() {
        guard !batchRunning, !batchStarting, batchLeft > 0, !stageBusy, let w = windowControllers.first?.window else { return }
        if let f = recordedBatchFolder() { batchFolder = f; batchStarting = true; Task { await batchFinish(in: f, recorded: true) }; return }
        if let f = Self.scriptBatchFolder { batchFolder = f; batchStarting = true; Task { await batchFinish(in: f, recorded: false) }; return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.canCreateDirectories = true
        panel.prompt = "Render Here"
        panel.message = "This batch’s folder isn’t here. Each render it has left is saved where you choose."
        if let f = batchFolder { panel.directoryURL = f }
        panel.beginSheetModal(for: w) { [weak self] resp in
            MainActor.assumeIsolated {
                guard resp == .OK, let url = panel.url, let self else { return }
                self.batchFolder = url
                self.batchStarting = true
                Task { await self.batchFinish(in: url, recorded: false) }
            }
        }
    }

    func batchFinish(in folder: URL, recorded: Bool) async {
        defer { batchStarting = false }
        guard !batchRunning else { return }
        batchResumeOffer = false
        var changed = false   // a status moved: the file is told before the run starts (a scene of gigabytes takes a minute to write)
        for i in batchItems.indices {
            switch batchItems[i].status {
            case .error:
                batchItems[i].status = .pending; batchItems[i].error = nil; batchItems[i].at = Date(); changed = true
            case .done:
                // made on another computer (or the folder was chosen now): its file is not here to check
                guard recorded, let o = batchItems[i].out, o.os ?? batchFolderRecord?.os ?? "mac" == "mac" else { continue }
                let u = folder.appendingPathComponent(o.name)
                if !FileManager.default.fileExists(atPath: u.path) {
                    batchItems[i].status = .pending; batchItems[i].out = nil; batchItems[i].resultURL = nil; batchItems[i].at = Date(); changed = true
                } else if let now = BatchFile.outRecord(u), now.bytes == o.bytes, now.sha256 == o.sha256 {
                    batchItems[i].resultURL = u
                } else {
                    batchItems[i].resultURL = u
                    batchItems[i].note = "changed since it rendered; kept"
                }
            default: break
            }
        }
        batchDrawer?.refresh()
        if changed { await batchSplice() }
        await batchRun()
    }

    /// A script run's answer to the batch's folder panel.
    nonisolated(unsafe) static var scriptBatchFolder: URL?

    /// ▶ Start batch: asks where the renders go, then works the list. While running the same button pauses/resumes.
    func batchStartClicked() {
        if batchRunning { batchPauseToggle(); return }
        guard batchItems.contains(where: { $0.status == .pending }), !stageBusy, !batchStarting, let w = windowControllers.first?.window else { return }
        if let f = Self.scriptBatchFolder { batchFolder = f; Task { await batchRun() }; return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.canCreateDirectories = true
        panel.prompt = "Render Here"
        panel.message = "Each finished render is saved here as it lands."
        if let f = batchFolder { panel.directoryURL = f }
        panel.beginSheetModal(for: w) { [weak self] resp in
            MainActor.assumeIsolated {
                guard resp == .OK, let url = panel.url, let self else { return }
                self.batchFolder = url
                Task { await self.batchRun() }
            }
        }
    }

    func batchPauseToggle() {
        guard batchRunning else { return }
        batchPaused.toggle()
        viewport?.setStillPause(batchPaused ? "Resume" : "Pause")
        batchDrawer?.refresh()
    }

    /// Stop: no further item starts; the one rendering stops and keeps what it has.
    func batchStop() {
        guard batchRunning else { return }
        batchStopping = batchItems.contains { $0.status == .running }
        batchRunning = false; batchPaused = false
        // a film item between frames has no still to cancel: the recorder stops at its next frame
        if batchItems.contains(where: { $0.status == .running && $0.kind == .film }) { movieCancel = true }
        stillJob?.cancel()
        batchDrawer?.refresh()
    }

    /// Puts a snapshot's look on the stage: camera, environment (waiting for its dome), every part's material.
    func applySnapshot(_ s: BatchSnapshot) async {
        if let f = s.fili { await applyFili(f, fromBatch: true) }   // a scene swap: first, since it starts the stage over from the document
        guard let vp = viewport, let r = vp.renderer else { return }
        vp.camera = s.camera
        if s.env != env { setEnv(s.env) }
        for pi in 0 ..< min(s.parts.count, r.scene.partCount) where partMaterial(pi) != s.parts[pi] { applyPart(pi, s.parts[pi]) }
        if let v = s.visible, !Self.mutated("snapVisibilityIgnored") {
            for pi in 0 ..< min(v.count, r.scene.partCount) where pi != r.scene.groundPart { showPart(pi, v[pi]) }
        }
        if let bg = s.bg, bg != bgColor { applyBackground(bg) }
        if s.photo != photo && !Self.mutated("batchDropsPhoto") { let old = photo; photo = s.photo; applyPhoto(from: old) }
        // Transparent background keeps the Floor out whatever the look recorded
        if let f = s.floorVisible { exSetFloorVisible(f && !stillSettings.transparent) }
        applyPlacements(s.placements)
        if Self.mutated("trackMovesBeforeExplodre") { applyTrackMoves(s.trackMoves) }
        if let sh = s.rigShown, !Self.mutated("batchDropsRig") {
            let want = sh.filter { rigs[$0.key] != nil && rigs[$0.key]?.shown != $0.value }
            if !want.isEmpty { _ = showRigFrames(want) }
        }
        exApplySnap(s.ex)
        if let m = s.exMode, !Self.mutated("batchDropsExMode"), ex.solved != nil, (m.feel, m.order, m.pattern) != (ex.motion.feel, ex.motion.order, ex.pattern) {
            ex.motion.feel = m.feel; ex.motion.order = m.order
            if ex.pattern != m.pattern { ex.pattern = m.pattern; exReSolve() } else { exApply(); exSync() }
        }
        if let f = s.exFine { applyExFine(f) }
        if !Self.mutated("trackMovesBeforeExplodre") { applyTrackMoves(s.trackMoves) }   // after Explodre: its own apply puts the parts where the solve has them
        var l = look
        if let e = s.exposure { l.exposure = e }
        if let d = s.dof { l.aperture = d.aperture; l.focusBias = d.focusBias; l.focusAbs = d.focusAbs }
        if let x = s.lookRest, !Self.mutated("batchDropsLookRest") {
            l.bounces = x.bounces; l.bloom = x.bloom; l.spread = x.spread; l.aberration = x.aberration
            if abs(floorShadow - x.floorShadow) > 1e-9, !Self.mutated("batchDropsFloorShadow") { r.setLookWord(189, Float(1 - x.floorShadow)); vp.remixChanged() }
            if Double(r.lookWord(44)) != x.dispersion, !Self.mutated("batchDropsDispersion") { r.setLookWord(44, Float(x.dispersion)); vp.materialChanged() }
        }
        l.style = s.style
        if l != look { setLook(l) }
        if let c = s.section, !Self.mutated("batchDropsSection"),
           c.on != sectionOn || (c.on && (c.axis != sectionAxis || c.slice != sectionSlice || c.sign != sectionSign)) {
            sectionOn = c.on; sectionAxis = c.axis; sectionSlice = c.slice; sectionSign = c.sign
            applySection()
        }
        if let c = s.paint { applyPaint(c) }
        if let m = s.mix, !Self.mutated("batchDropsMix"), m.envelope != r.mixEnvelope || m.time != r.lightTime {
            r.setLights(lights, bounds: lightBounds(), time: m.time)
            if let e = m.envelope { r.setMix(lights, envelope: e) }
            vp.materialChanged()
        }
        if let v = s.volResume, v != volResume, !Self.mutated("batchDropsVolResume") { volResume = v; if r.scene.fieldPart >= 0 { refreshVolume(); vp.materialChanged() } }
        if let L = s.labels, L != labels, !Self.mutated("batchDropsLabels") { applyLabels(L) }
        if let t = s.labelTime, !Self.mutated("batchDropsVideoTime") { setLabelTime(t) }
        if let t = s.volTime, !Self.mutated("batchDropsVolTime"), t != volTime { setVolTime(t) }
        let end = Date().addingTimeInterval(120)
        while !environmentSettled && Date() < end { try? await Task.sleep(nanoseconds: 20_000_000) }
    }

    /// The parts the Tracks moved, as the snapshot has them; a snapshot with none puts back parts an earlier item's tracks moved.
    func applyTrackMoves(_ want: [Int: Explodre.Xf]?) {
        guard !Self.mutated("batchDropsTrackMoves"), let vp = viewport, let r = vp.renderer else { return }
        guard want != nil || batchTrackMoved else { return }
        do { try r.scene.setPartTransforms(want ?? [:]) } catch { vp.flash("Tracks: \(error)", seconds: 4); return }
        batchTrackMoved = want != nil
        paintCache = [:]; vp.materialChanged()
    }

    static func xfJSON(_ x: Explodre.Xf) -> JSON {
        var o = JSONObject()
        o["d"] = .array([.num(x.d.x), .num(x.d.y), .num(x.d.z)]); o["piv"] = .array([.num(x.piv.x), .num(x.piv.y), .num(x.piv.z)]); o["ang"] = .num(x.ang)
        if let a = x.ax { o["ax"] = .array([.num(a.x), .num(a.y), .num(a.z)]) }
        return .object(o)
    }

    /// A file's camera roll: finite, within the Roll control's range (±45°), else none.
    nonisolated static func clampedRoll(_ v: Double?) -> Double {
        guard let v, v.isFinite else { return 0 }
        return Self.mutated("rollNotClamped") ? v : max(-45, min(45, v))
    }

    static func xfFromJSON(_ j: JSON) -> Explodre.Xf? {
        func v(_ k: String) -> SIMD3<Double>? { guard let d = j.object?[k]?.doubles, d.count == 3, d.allSatisfy(\.isFinite) else { return nil }; return SIMD3(d[0], d[1], d[2]) }
        guard let d = v("d"), let piv = v("piv"), let ang = j.object?["ang"]?.double, ang.isFinite else { return nil }
        return Explodre.Xf(d: d, ax: v("ax"), ang: ang, piv: piv, g: nil)
    }

    /// Each part to the placement the snapshot records (a part it does not name is where the file has it); no undo step.
    func applyPlacements(_ want: [Int: simd_double4x4]?) {
        guard let want, !Self.mutated("batchDropsPlacements"), let r = viewport?.renderer else { return }
        var deltas: [Int: simd_double4x4] = [:]
        for pi in 0 ..< r.scene.partCount where pi != r.scene.groundPart {
            let now = placements[pi] ?? matrix_identity_double4x4, target = want[pi] ?? matrix_identity_double4x4
            let d = target * now.inverse
            if !Placement.isIdentity(d) { deltas[pi] = d }
        }
        guard !deltas.isEmpty else { return }
        undoManager?.disableUndoRegistration()
        placeParts(deltas, actionName: "Move", betweenBatchItems: true)
        undoManager?.enableUndoRegistration()
    }

    func batchRun() async {
        guard !batchRunning, let folder = batchFolder, let vp = viewport, let workspace = currentSnapshot() else { return }
        let workspaceLights = lights
        batchRunning = true; batchStarting = false; batchPaused = false; batchStopping = false; batchResumeOffer = false
        // an item caught rendering goes back to the name it was rendering to only in the folder it was rendering in
        let recorded = recordedBatchFolder()?.standardizedFileURL.path == folder.standardizedFileURL.path
        batchFolderRecord = BatchFolderRecord(abs: folder.standardizedFileURL.path,
                                              rel: fileURL.flatMap { BatchFile.relative(folder, from: $0.deletingLastPathComponent()) }, os: "mac")
        batchDrawer?.refresh()
        let transparentWas = stillSettings.transparent
        let order = batchItems.filter { $0.status == .pending }.map(\.id)
        // the stage is held while the batch runs: its rate at rest now stands for this scene until the batch ends
        batchStageK = stageK
        if let first = batchItems.first(where: { $0.status == .pending }), batchItemEstimate(first).source == .stage, !Self.mutated("batchEstimateConstantK") {
            await batchProbe(first)
        }
        for i in batchItems.indices where batchItems[i].status == .pending { batchItems[i].estimateAtStart = batchItemSeconds(batchItems[i]) }
        let ticker = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.batchDrawer?.refreshEstimates() } }
        defer { ticker.invalidate(); batchLive = nil; batchStageK = nil }
        let total = order.count
        var idx = 0
        vp.setStillPause("Pause")
        stopRigPlay()   // a clip playing would move the pose between items
        for id in order {
            guard batchRunning else { break }
            while batchPaused && batchRunning {
                vp.showStill("Batch paused · item \(idx + 1)/\(total) next", fraction: Double(idx) / Double(total), stop: "Stop")
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            guard batchRunning, let i = batchItems.firstIndex(where: { $0.id == id }), batchItems[i].status == .pending,
                  let snap = batchItems[i].snapshot else { continue }
            idx += 1
            // the name it renders to is chosen and on disk (status rendering) before a sample is traced
            let url = batchPlannedURL(i, folder: folder, recorded: recorded)
            batchItems[i].estimateAtItemStart = batchItemSeconds(batchItems[i])
            batchItems[i].startedAt = Date()
            batchItems[i].status = .running
            batchItems[i].interrupted = false; batchItems[i].error = nil
            batchItems[i].out = BatchOut(name: url.lastPathComponent, os: "mac"); batchItems[i].at = Date()
            batchItems[i].renders += 1
            batchRenderCount += 1
            let nth = batchRenderCount
            BatchTest.log("render", batchItems[i].uid, url.lastPathComponent)
            batchLive = BatchLive(id: id, start: Date())
            batchDrawer?.refresh()
            await batchSplice()
            if BatchTest.armed("start", nth) { BatchTest.crash("start") }
            applyBatchLights(batchItems[i].lights ?? [])
            await applySnapshot(snap)
            // a Stop while the look went up (no still running to cancel yet) stops before the item renders
            guard batchRunning || Self.mutated("batchStopLost") else {
                if let j = batchItems.firstIndex(where: { $0.id == id }) { batchItems[j].status = .pending; batchItems[j].out = nil; batchItems[j].at = Date() }
                await batchSplice()
                break
            }
            let it = batchItems[i]
            if it.kind == .film {
                await batchRunFilm(it, url: url, nth: nth, idx: idx, total: total)
                batchDrawer?.refresh()
                continue
            }
            var st = StillSettings()
            st.width = it.W; st.height = it.H; st.aspect = Double(it.W) / Double(it.H); st.longEdge = max(it.W, it.H)
            st.samples = it.SPP; st.denoise = it.denoise; st.transparent = it.alpha; st.format = it.format
            st.shadowCatcher = it.catcher.on; st.shadowAccurate = it.catcher.accurate; st.shadowStrength = it.catcher.strength; st.mattes = it.mattes
            let label = String(it.label[nameTailAt(it.label)...]).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
            if BatchTest.armed("midwrite", nth) { RowFile.crashBeforeRename = url }
            let res: Result<StillResult, Error>
            if BatchTest.gpuFailAt == nth {
                res = .failure(GPUStop(error: NSError(domain: "MTLCommandBufferErrorDomain", code: 2, userInfo: [
                    NSLocalizedDescriptionKey: "Discarded (victim of GPU error/recovery) (test)"])))
            } else {
                res = await withCheckedContinuation { c in
                    startStill(st, to: url, viewAspect: snap.viewAspect, hudPrefix: "Batch \(idx)/\(total) · \(label)", announce: false, remember: false,
                               livePreview: true) { c.resume(returning: $0) }
                }
            }
            RowFile.crashBeforeRename = nil
            guard let j = batchItems.firstIndex(where: { $0.id == id }) else { continue }
            if let t = batchItems[j].startedAt { batchItems[j].seconds = Date().timeIntervalSince(t) }
            if case .success(let out) = res {
                batchItems[j].times = ["trace": out.traceSeconds, "denoise": out.denoiseSeconds, "write": out.writeSeconds, "still": out.totalSeconds,
                                       "setup": (batchItems[j].seconds ?? 0) - out.totalSeconds]
                if out.saved, !out.stopped, let t = batchItems[j].seconds {
                    RenderClock.shared.learnItem(batchJob(batchItems[j]), scene: clockScene, itemSeconds: t, inner: out.totalSeconds)
                }
            }
            batchLive = nil
            switch res {
            case .success(let out) where out.saved:
                if BatchTest.armed("written", nth) { BatchTest.crash("written") }
                batchItems[j].status = .done; batchItems[j].resultURL = out.url
                if let n = out.note { batchItems[j].note = n }
                batchItems[j].out = BatchFile.outRecord(out.url) ?? BatchOut(name: out.url.lastPathComponent, os: "mac")
            case .success:
                batchItems[j].status = .pending; batchItems[j].out = nil
            case .failure(let e):
                batchItems[j].status = .error; batchItems[j].error = "\(e)"; batchItems[j].out = nil
            }
            batchItems[j].at = Date()
            batchDrawer?.refresh()
            await batchSplice(crashHalfway: BatchTest.armed("splice", nth))
        }
        let wasStopped = !batchRunning
        applyBatchLights(workspaceLights)
        await applySnapshot(workspace)
        stillSettings.transparent = transparentWas
        applyTransparency()
        settled = vp.camera
        batchRunning = false; batchPaused = false; batchStopping = false
        vp.setStillPause(nil)
        vp.showStill(nil)
        batchDrawer?.refresh()
        // a film stopped part way can go on from here
        if wasStopped, let j = FilmRegistry.all().first(where: { j in j.kind == "batch" && j.superseded != true && j.scene == filmSceneID && batchItems.contains { $0.uid == j.item } }) { filmOffer(j.id) }
        let finished = batchItems.filter { $0.status == .done }.count
        let failed = batchItems.filter { $0.status == .error }.count
        let plural = finished == 1 ? "render" : "renders"
        if wasStopped { vp.flash(finished > 0 ? "Batch stopped — \(finished) \(plural) kept in \(folder.lastPathComponent)." : "Batch stopped.", seconds: 4) }
        else if finished > 0 { vp.flash("Batch finished — \(finished) \(plural) in \(folder.lastPathComponent)\(failed > 0 ? " (\(failed) failed)" : "").", seconds: 5) }
        else { vp.flash("Batch finished — nothing rendered\(failed > 0 ? " (\(failed) failed)" : "").", seconds: 4) }
    }

    /// A film item: its own keys and timeline through the movie recorder, framed for the stage it was added on,
    /// transparent when Transparent background is on at run time (_rtAlpha). Saved as label.mp4 / .mov / -frames.
    private func batchRunFilm(_ it: BatchItem, url: URL, nth: Int, idx: Int, total: Int) async {
        guard let snap = it.snapshot else { return }
        let alpha = stillSettings.transparent, fmt = turntable.alphaFormat
        let label = String(it.label[nameTailAt(it.label)...]).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        var f = FilmSettings(); f.duration = it.filmDur; f.fps = it.filmFps; f.aspect = it.filmAspect; f.loop = it.filmLoop
        var spec = MovieSpec(title: "Film", W: it.W, H: it.H, fps: it.filmFps, frames: f.frames, samples: it.SPP, alpha: alpha, alphaFormat: fmt,
                             viewAspect: snap.viewAspect, hudPrefix: "Batch \(idx)/\(total) · \(label) · ")
        spec.loop = batchItemAnim(it).loop
        spec.denoise = it.filmDenoise
        spec.blur = Self.mutated("batchUsesLiveBlur") ? film.blur : it.filmBlur
        spec.hasTracks = batchItemAnim(it).tracks != nil
        spec.volumeClock = true
        spec.batchItem = it.uid
        let rec = fileRecord(it)
        spec.itemRecord = ["filmDur", "filmFps", "filmAspect", "filmLoop", "filmDenoise", "filmBlur", "filmKeys", "motion", "anim", "rendreSnap", "post", "lightsSnap"]
            .map { k in rec[k].map { k + String(decoding: JSONCodec.serialize($0), as: UTF8.self) } ?? "" }.joined()
        let keys = it.filmKeys
        f.longEdge = max(it.W, it.H); f.samples = it.SPP
        if Prefs.embedMovieRecipe, keys.count >= 2 { let f0 = f; spec.recipe = { [weak self] in self?.movieRecipe(keys: keys, film: f0) } }
        let dur = it.filmDur
        // the clips play as the film was added with them; the live Motion settings and poses come back after
        stopRigPlay()
        let stand = rigStand(), liveMotion = rigs.isEmpty ? nil : motionStates()
        if let m = it.motion { applyMotionStates(m) }
        let run = await animBegin(anim: batchItemAnim(it), keys: keys, duration: dur, aspect: it.filmAspect, frames: f.frames, fps: it.filmFps)
        guard let run else { return }
        let out = await recordMovie(spec, to: url) { [weak self, weak vp = viewport] p in
            guard let self else { return nil }
            await self.animStep(run, p: p)
            if TestScript.path != nil, !self.posingMoment { Self.lastBatchTrackSeconds.append(self.trackSeconds(p: p, run: run)); Self.lastBatchMats.append(self.animSignature()["mats"] as? [[Double]] ?? []) }
            return vp?.camera
        }
        await animEnd(run)
        resetBreakupPhase()
        if let liveMotion { applyMotionStates(liveMotion) }
        rigRestore(stand)
        guard let j = batchItems.firstIndex(where: { $0.id == it.id }) else { return }
        if let t = batchItems[j].startedAt { batchItems[j].seconds = Date().timeIntervalSince(t) }
        batchItems[j].times = ["movie": out.seconds, "encode": out.encodeSeconds, "trace": out.traceSeconds, "frames": Double(out.frames)]
        if out.failure == nil, out.frames == out.planned, let t = batchItems[j].seconds {
            RenderClock.shared.learnItem(batchJob(batchItems[j]), scene: clockScene, itemSeconds: t, inner: out.seconds)
        }
        batchLive = nil
        // Done only with a whole movie on disk. One stopped part way waits, so Finish goes on from its pieces; without pieces to go on
        // from it is done and says how far it got
        let uid = batchItems[j].uid
        let goesOn = out.frames < out.planned && !Self.mutated("batchShortIsDone")
            && FilmRegistry.all().contains { $0.kind == "batch" && $0.item == uid && $0.scene == filmSceneID && $0.superseded != true }
        if let e = out.failure, !(out.frames > 0 && Self.mutated("movieDoneOnFailure")) {
            batchItems[j].status = .error; batchItems[j].out = nil
            batchItems[j].error = out.frames > 0 ? "\(e) (\(out.frames) of \(out.planned) frames rendered; nothing was written)" : e
        }
        else if out.frames == 0 { batchItems[j].status = .pending; batchItems[j].out = nil }
        else if goesOn {
            // in the file it is a render caught part way, so the batch opens again on Finish
            batchItems[j].status = .pending; batchItems[j].interrupted = true; batchItems[j].resultURL = nil
            batchItems[j].out = BatchFile.outRecord(out.url) ?? BatchOut(name: out.url.lastPathComponent, os: "mac")
        }
        else {
            if BatchTest.armed("written", nth) { BatchTest.crash("written") }
            batchItems[j].status = .done; batchItems[j].resultURL = out.url; batchItems[j].error = out.frames < out.planned ? "stopped: \(out.frames) of \(out.planned) frames" : nil
            batchItems[j].out = BatchFile.outRecord(out.url) ?? BatchOut(name: out.url.lastPathComponent, os: "mac")
        }
        batchItems[j].at = Date()
        await batchSplice(crashHalfway: BatchTest.armed("splice", nth))
    }

    /// Where item `i` renders, chosen as Start chooses (`<label>.<ext>`, else the first free `-2`, `-3`, …). An item
    /// caught rendering when a run stopped goes back to its own name in the folder it was rendering in: whatever is
    /// there and its partial files go to the Trash first (never deleted); if the Trash refuses, they are left and the
    /// item takes a free name, with a note.
    func batchPlannedURL(_ i: Int, folder: URL, recorded: Bool) -> URL {
        let it = batchItems[i]
        let ext: String
        if it.kind == .film {
            ext = !stillSettings.transparent ? ".mp4" : turntable.alphaFormat == .mov ? ".mov" : "-frames"
        } else { ext = "." + it.format.ext }
        if it.kind == .film, let u = filmBatchName(it.uid, ext: ext, in: folder) { return u }
        if it.interrupted, recorded, let name = it.out?.name {
            let u = folder.appendingPathComponent(name)
            var refused = false
            for f in [u] + BatchFile.partials(of: name, in: folder) where FileManager.default.fileExists(atPath: f.path) {
                do { try FileManager.default.trashItem(at: f, resultingItemURL: nil); BatchTest.log("trash", it.uid, f.lastPathComponent) }
                catch { refused = true }
            }
            if !refused, !FileManager.default.fileExists(atPath: u.path) { return u }
            batchItems[i].note = "its unfinished file couldn’t go to the Trash; it was left and this render took a free name"
        }
        var url = folder.appendingPathComponent(it.label + ext)
        var n = 2
        while FileManager.default.fileExists(atPath: url.path) { url = folder.appendingPathComponent("\(it.label)-\(n)\(ext)"); n += 1 }
        return url
    }

    /// Start's probe, when nothing has rendered on this scene: the scene as the stage holds it, from the first item's
    /// camera, traced quietly at that item's shape (up to 1280 px on the long side) for about two seconds of samples,
    /// nothing saved; its trace rate stands for the scene's until the first item measures its own.
    private func batchProbe(_ it: BatchItem) async {
        guard let vp = viewport, let r = vp.renderer, let cam = vp.camera, stillJob == nil, let sk = batchStageK, sk > 0 else { return }
        let job = batchJob(it), f = min(1, 1280 / Double(max(job.W, job.H)))
        var st = StillSettings()
        let W = max(64, Int(Double(job.W) * f)), H = max(64, Int(Double(job.H) * f))
        st.width = W; st.height = H; st.aspect = Double(W) / Double(H); st.longEdge = max(W, H)
        st.samples = max(2, min(16, Int(2 / (sk * RenderClock.shared.machine.stageRatio * Double(W * H) / 1e6))))
        // the trace's kind is what the stage holds now: the Floor in, or out
        let g = r.scene.groundPart, floorIn = g >= 0 && g < r.scene.renderPartCount && r.scene.partWord(g) & 0x8000_0000 == 0
        st.denoise = false; st.format = .png8
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rendre-probe-\(UUID().uuidString.prefix(8)).png")
        let probe = StillJob(renderer: r, camera: it.snapshot?.camera ?? cam, viewAspect: it.snapshot?.viewAspect ?? viewAspect, settings: st, url: url)
        stillJob = probe
        vp.showStill("Batch · timing this scene…", fraction: 0, stop: nil)
        let out = await Self.run(probe) { _ in }
        stillJob = nil
        try? FileManager.default.removeItem(at: url)
        if case .success(let res) = out, res.saved, !res.stopped, res.traceSeconds > 0 {
            RenderClock.shared.probed(scene: clockScene, variant: floorIn ? nil : "cutout", k: res.traceSeconds / (Double(res.samples) * Double(W * H) / 1e6))
        }
    }

    func batchRevealFolder() {
        let done = batchItems.compactMap(\.resultURL)
        if !done.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(done) }
    }

    // MARK: batch records in the file

    /// rtFilmSnap's fields this edition sets, plus look.cam's cw × ch (the stage the safe box was drawn on).
    func rendreSnapRecord(_ s: BatchSnapshot) -> JSONObject {
        let lib = Swatches.shared.catalog?.library
        var o = JSONObject()
        let c = s.camera
        o["cam"] = docJSON(["pos": [c.position.x, c.position.y, c.position.z], "tgt": [c.target.x, c.target.y, c.target.z], "fov": c.fovDegrees,
                            "cw": Double(s.viewSize.width), "ch": Double(s.viewSize.height)] as [String: Any])
        if c.shift != .zero, case .object(var co) = o["cam"]! { co["shift"] = Self.shiftJSON(c.shift); o["cam"] = .object(co) }
        if c.roll != 0, !Self.mutated("batchRollNotSaved"), case .object(var co) = o["cam"]! { co["roll"] = .num(c.roll); o["cam"] = .object(co) }
        o["env"] = docJSON(["slug": s.env.slug, "rot": s.env.rot, "intensity": s.env.intensity, "height": s.env.height, "visible": s.env.visible] as [String: Any])
        if let e = s.exposure ?? lookExposure { o["exposure"] = .num(e) }
        if let b = lookBounces { o["bounces"] = .num(b) }
        let dof = s.dof ?? lookDof
        o["dof"] = docJSON(["aperture": dof.aperture, "focusBias": dof.focusBias] as [String: Any])
        if case .object(var d) = o["dof"]! { d["focusAbs"] = dof.focusAbs.map { .num($0) } ?? .null; o["dof"] = .object(d) }
        let words = viewport?.renderer.map { r in (0 ..< r.scene.partCount).map { r.scene.partWord($0) } } ?? []
        o["parts"] = .array(s.parts.enumerated().map { pi, pm in
            var p = JSONObject()
            p["name"] = .string(pi < partNames.count ? partNames[pi] : "part")
            let nm = (lib.flatMap { pm.libRow < $0.materials.count ? $0.materials[pm.libRow].name : nil }) ?? (pm.libRow < matRows.count ? matRows[pm.libRow].string("name") : nil)
            p["mat"] = nm.map { .string($0) } ?? .null
            p["matIdx"] = .num(Double(pm.libRow))
            p["visible"] = .bool(pi == viewport?.renderer?.scene.groundPart ? (s.floorVisible ?? true)
                                 : s.visible.map { pi < $0.count ? $0[pi] : true } ?? (pi < words.count ? words[pi] & 0x8000_0000 == 0 : true))
            if let ov = pm.override { p["matOverride"] = .object(jsonObject(ov.fields)) }
            return .object(p)
        })
        if let bg = s.bg { o["bgColor"] = .array(bg.map { .num($0) }) }
        if !s.style.isNeutral { o["style"] = s.style.json }
        if let e = s.ex { o["exSpread"] = .num(e.spread); if e.lift != 0 { o["exLift"] = .num(e.lift) }; if e.turn != 0 { o["exTurn"] = .num(e.turn) } }
        // the rest of the picture's state: Mac keys the web reads past
        if let x = s.lookRest { o["bounces"] = .num(Double(x.bounces)); o["bloom"] = .num(x.bloom); o["bloomSpread"] = .num(x.spread); o["aberration"] = .num(x.aberration)
            o["floorShadow"] = .num(x.floorShadow); o["dispersion"] = .num(x.dispersion) }
        if let m = s.exMode { o["exFeel"] = .string(m.feel.rawValue); o["exOrder"] = .string(m.order.rawValue); o["exPattern"] = .string(m.pattern.rawValue) }
        if let L = s.labels, !Self.mutated("batchLabelsNotSaved") {
            var lo = JSONObject()
            lo["parts"] = .array(L.parts.map { .array($0.map(\.json)) }); lo["world"] = .array(L.world.map(\.json))
            o["labels"] = .object(lo)
        }
        if let t = s.labelTime { o["labelTime"] = .num(t) }
        if let t = s.volTime { o["volTime"] = .num(t) }
        // always written when the snapshot has paint state (even none): a file without the key is an older one, left as it stands
        if let c = s.paint, c.tris.isEmpty && c.logs.isEmpty { o["paint"] = .object(JSONObject()) }
        if let c = s.paint, !c.tris.isEmpty || !c.logs.isEmpty {
            var po = JSONObject()
            po["tris"] = .string(c.tris.withUnsafeBytes { Data($0) }.base64EncodedString())
            po["rgba"] = .string(c.rgba.withUnsafeBytes { Data($0) }.base64EncodedString())
            var lo = JSONObject()
            for pi in c.logs.keys.sorted() { if let j = Self.paintLogJSON(c.logs[pi] ?? []) { lo[String(pi)] = j } }
            po["logs"] = .object(lo)
            o["paint"] = .object(po)
        }
        if let f = s.fili { o["fili"] = docJSON(["on": f.on, "lines": f.lines, "creaseDashes": f.creaseDashes, "membrane": f.membrane, "opacity": f.opacity] as [String: Any]) }
        if let m = s.mix { var mo = JSONObject(); mo["time"] = .num(m.time); if let e = m.envelope { mo["envelope"] = .num(e) }; o["mix"] = .object(mo) }
        if let f = s.exFine {
            var fo = JSONObject()
            fo["turns"] = .object(jsonObject(pairs: f.turns.keys.sorted().map { (String($0), JSON.num(f.turns[$0]!)) }))
            fo["aims"] = .object(jsonObject(pairs: f.aims.keys.sorted().map { (String($0), docJSON(["dir": [f.aims[$0]!.dir.x, f.aims[$0]!.dir.y, f.aims[$0]!.dir.z], "own": f.aims[$0]!.own] as [String: Any])) }))
            fo["opens"] = .object(jsonObject(pairs: f.opens.keys.sorted().map { (String($0), JSON.string(f.opens[$0]!)) }))
            fo["holds"] = .object(jsonObject(pairs: f.holds.keys.sorted().map { (String($0), JSON.string(f.holds[$0]!)) }))
            o["exFine"] = .object(fo)
        }
        if let v = s.volResume, !v.isEmpty { var vo = JSONObject(); for k in v.keys.sorted() { vo[k] = .num(v[k]!) }; o["volResume"] = .object(vo) }
        if let c = s.section { o["section"] = docJSON(["on": c.on, "axis": c.axis, "slice": c.slice, "sign": c.sign] as [String: Any]) }
        if let pl = s.placements {
            var po = JSONObject()
            for pi in pl.keys.sorted() { po[String(pi)] = Placement.json(pl[pi]!) }
            o["placements"] = .object(po)
        }
        if let sh = s.rigShown {
            var ro = JSONObject()
            for pi in sh.keys.sorted() { ro[String(pi)] = .num(sh[pi]!) }
            o["rigShown"] = .object(ro)
        }
        if let tm = s.trackMoves, !tm.isEmpty { o["trackMoves"] = .object(jsonObject(pairs: tm.keys.sorted().map { (String($0), Self.xfJSON(tm[$0]!)) })) }
        return o
    }

    func fileRecord(_ it: BatchItem) -> JSONObject {
        var o = it.raw
        o["type"] = .string(it.kind.rawValue)
        o["label"] = .string(it.label)
        let (W, H) = it.requestedWH
        o["W"] = .num(Double(W)); o["H"] = .num(Double(H)); o["SPP"] = .num(Double(it.requestedSPP))
        o["frames"] = .num(Double(it.frames))
        if it.kind == .film {
            o["filmDur"] = .num(it.filmDur); o["filmFps"] = .num(Double(it.filmFps)); o["filmAspect"] = .num(it.filmAspect)
            if it.filmLoop { o["filmLoop"] = .bool(true) }
            if it.filmDenoise { o["filmDenoise"] = .bool(true) }
            if it.filmBlur > 0 { o["filmBlur"] = .num(it.filmBlur) }
            o["filmKeys"] = .array(it.filmKeys.map { .object(filmKeyRecord($0)) })
            o["motion"] = it.motion.map { .array($0.map { $0.map(RigRecord.motionJSON) ?? .null }) }
            if let a = it.anim { o["anim"] = .object(a.json) }
        } else {
            var opts = o["opts"]?.object ?? JSONObject()
            opts["alpha"] = .bool(it.alpha); opts["denoise"] = .bool(it.denoise)
            // Mac-only keys (the web reads past them); written only when not the defaults
            opts["format"] = it.format == .png8 ? nil : .string(it.format.rawValue)
            var c = JSONObject(); c["accurate"] = .bool(it.catcher.accurate); c["strength"] = .num(it.catcher.strength)
            opts["shadowCatcher"] = it.catcher.on ? .object(c) : nil
            opts["mattes"] = it.mattes ? .bool(true) : nil
            o["opts"] = .object(opts)
        }
        if o["rendreSnap"] == nil, let s = it.snapshot { o["rendreSnap"] = .object(rendreSnapRecord(s)) }
        // the photo rides the item's `post` block, where the web reads it
        if let s = it.snapshot {
            var post = o["post"]?.object ?? JSONObject()
            post["photo"] = s.photo.map { .object($0.json) }
            o["post"] = post.count == 0 ? nil : .object(post)
        }
        if let ls = it.lights { o["lightsSnap"] = LightRig.json(ls) }
        o["geomKey"] = docJSON(["name": it.geomKey.name, "tris": it.geomKey.tris] as [String: Any])
        if let t = it.thumbDataURL { o["thumb"] = .string(t) }
        // the durable state (r00000-460)
        o["uid"] = .string(it.uid)
        o["status"] = .string(it.fileStatus)
        let keepsOut = it.status == .done || it.status == .running || it.interrupted
        o["out"] = keepsOut ? it.out?.json : nil
        o["error"] = (it.status == .error || it.status == .held) ? it.error.map { .string($0) } : nil
        o["at"] = it.at.map { .string(BatchFile.iso.string(from: $0)) }
        return o
    }

    /// rtBatchRestore for one record: pending with a fresh id, held when its model is not the stage's; the look is
    /// rebuilt from rendreSnap (each part by index when the name agrees, else by name; its swatch by name).
    func batchItem(fromFile o: JSONObject, photos: [JSON] = []) -> BatchItem? {
        let kind = BatchItem.Kind(rawValue: o["type"]?.string ?? "still") ?? .still
        let edge = 1 ... StillSettings.maxLongEdge
        let W = o["W"]?.int(in: edge) ?? 1920, H = o["H"]?.int(in: edge) ?? 1080, spp = o["SPP"]?.int(in: 1 ... 1 << 20) ?? 256
        let gk = o["geomKey"]?.object
        var it = BatchItem(id: batchIdSeq, label: o["label"]?.string ?? batchLabel(), W: W, H: H, SPP: spp,
                           geomKey: (gk?["name"]?.string ?? "", gk?["tris"]?.int(in: 0 ... Int(Int32.max)) ?? 0))
        batchIdSeq += 1
        it.raw = o
        it.kind = kind
        it.lights = LightRig.lights(o["lightsSnap"])
        it.origWH = (W, H); it.origSPP = spp
        if kind == .film {
            it.frames = o["frames"]?.int(in: 1 ... 12000) ?? 2
            it.filmDur = o["filmDur"]?.double ?? 8; it.filmFps = o["filmFps"]?.int(in: 1 ... 240) ?? 24; it.filmAspect = o["filmAspect"]?.double ?? 1.7778
            it.filmLoop = o["filmLoop"]?.bool ?? false
            it.filmDenoise = o["filmDenoise"]?.bool ?? false
            it.filmBlur = FilmSettings.shutter(o["filmBlur"]?.double)
            it.raw["filmKeys"] = nil
            it.motion = o["motion"]?.array.map { $0.map { RigRecord.motionState($0) } }
            it.raw["motion"] = nil
        }
        it.alpha = o["opts"]?.object?["alpha"]?.bool ?? false
        it.denoise = o["opts"]?.object?["denoise"]?.bool ?? true
        if let opts = o["opts"]?.object {
            it.format = opts["format"]?.string.flatMap(StillFormat.init(rawValue:)) ?? .png8
            if let c = opts["shadowCatcher"]?.object { it.catcher = (true, c["accurate"]?.bool ?? false, c["strength"]?.double ?? 1.6) }
            it.mattes = opts["mattes"]?.bool ?? false
        }
        it.thumbDataURL = o["thumb"]?.string
        it.thumb = it.thumbDataURL.flatMap(imageFromDataURL)
        // the durable state (r00000-460): a file from before it carries none, and every item is still to render
        if !Self.mutated("batchV1") {
            if let u = o["uid"]?.string, u.count >= 2, u.count <= 64 { it.uid = u }
            it.at = BatchFile.date(o["at"]?.string)
            it.out = BatchOut(json: o["out"])
            switch o["status"]?.string {
            case "done": it.status = .done
            case "failed": it.status = .error; it.error = o["error"]?.string ?? "failed"; it.out = nil
            case "rendering": it.interrupted = it.out != nil
            default: it.out = nil
            }
        }
        let done = it.status == .done
        if !BatchItem.geomMatches(it.geomKey, name: importedName, tris: importTriangles) {
            if !done { it.status = .held }
            return it
        }
        it.snapshot = snapshot(fromRecord: Self.snapRecord(o["rendreSnap"]?.object, post: Self.mutated("postNotRead") ? nil : o["post"]?.object))
        // the picture back into the item's own record, so it no longer depends on its number in this file
        if var post = o["post"]?.object, var ph = post["photo"]?.object {
            if ph["url"] == nil, let i = ph["img"]?.int(in: 0 ... max(0, photos.count - 1)), i < photos.count { ph["url"] = photos[i] }
            ph["img"] = nil
            post["photo"] = .object(ph)
            it.raw["post"] = .object(post)
            it.snapshot?.photo = PhotoRecord(json: .object(ph))
        }
        if kind == .film {
            it.filmKeys = (o["filmKeys"]?.array ?? []).compactMap { $0.object.flatMap(filmKey(fromRecord:)) }
            it.anim = o["anim"]?.object.map { AnimSettings(json: $0, keys: it.filmKeys, film: { var f = FilmSettings(); f.loop = it.filmLoop; return f }()) }
            it.raw["anim"] = nil
        }
        return it
    }

    /// The web saves a batch item's roll, moved parts, bloom, aberration, floor shadow and background in the item's own `post` block as well
    /// as in the snapshot (`rendreSnap`, the form both editions write); a snapshot that lacks one takes it from `post`.
    static func snapRecord(_ rs: JSONObject?, post: JSONObject?) -> JSONObject? {
        guard let post else { return rs }
        var r = rs ?? JSONObject()
        if let roll = post["roll"]?.double, roll.isFinite {
            var c = r["cam"]?.object ?? JSONObject()
            if c["roll"] == nil { c["roll"] = .num(roll); r["cam"] = .object(c) }
        }
        if r["trackMoves"] == nil, let t = post["trkXf"]?.object { r["trackMoves"] = .object(t) }
        if r["bloom"] == nil, let b = post["bloom"]?.object {
            if let i = b["intensity"]?.double { r["bloom"] = .num(i) }
            if r["bloomSpread"] == nil, let sp = b["spread"]?.double { r["bloomSpread"] = .num(sp) }
        }
        if r["aberration"] == nil, let a = post["ca"]?.object?["amount"]?.double { r["aberration"] = .num(a) }
        if r["floorShadow"] == nil, let v = post["floorShadow"]?.double { r["floorShadow"] = .num(v) }
        if r["bgColor"] == nil, let bg = post["bg"], bg.doubles != nil { r["bgColor"] = bg }
        return r
    }

    func snapshot(fromRecord rs: JSONObject?) -> BatchSnapshot? {
        guard let vp = viewport, let r = vp.renderer, let cur = vp.camera else { return nil }
        var cam = cur
        var size = vp.bounds.size
        if let c = rs?["cam"]?.object {
            if let p = c["pos"]?.doubles, p.count == 3 { cam.position = SIMD3(p[0], p[1], p[2]) }
            if let t = c["tgt"]?.doubles, t.count == 3 { cam.target = SIMD3(t[0], t[1], t[2]) }
            if let f = c["fov"]?.double { cam.fovDegrees = f }
            cam.shift = Self.shift(fromJSON: c["shift"])
            cam.roll = Self.clampedRoll(c["roll"]?.double)
            if let w = c["cw"]?.double, let h = c["ch"]?.double, w > 0, h > 0 { size = CGSize(width: w, height: h) }
        }
        var e = env
        if let o = rs?["env"]?.object {
            if let s = o["slug"]?.string, s != e.slug { e.slug = s; e.hdriRecipe = nil }
            if let v = o["rot"]?.double { e.rot = v }
            if let v = o["intensity"]?.double { e.intensity = v }
            if let v = o["height"]?.double { e.height = v }
            if let v = o["visible"]?.bool { e.visible = v }
        }
        let rp = rs?["parts"]?.array?.compactMap(\.object) ?? []
        var parts: [PartMaterial] = [], visible: [Bool] = []
        for pi in 0 ..< r.scene.partCount {
            var pm = partMaterial(pi)
            let name = pi < partNames.count ? partNames[pi] : ""
            let pd = (pi < rp.count && rp[pi]["name"]?.string == name) ? rp[pi] : rp.first { $0["name"]?.string == name }
            visible.append(pi == r.scene.groundPart || (pd?["visible"]?.bool ?? isPartVisible(pi)))
            if let pd {
                let ov = pd["matOverride"]?.object.map { o in MatRecord(fields: Dictionary(uniqueKeysWithValues: o.entries.map { ($0, shadingValue($1)) })) }
                if let n = pd["mat"]?.string, let mi = Swatches.shared.catalog?.index(named: n) {
                    pm = PartMaterial(libRow: mi, override: ov, sceneRecord: nil, assigned: mi)
                } else { pm.override = ov }
            }
            parts.append(pm)
        }
        var snap = BatchSnapshot(camera: cam, viewSize: size, env: e, parts: parts, visible: visible)
        if let bg = rs?["bgColor"]?.doubles, bg.count >= 3 { snap.bg = bg }
        if let sp = rs?["exSpread"]?.double { snap.ex = ExplodreSnap(spread: sp, lift: rs?["exLift"]?.double ?? 0, turn: rs?["exTurn"]?.double ?? 0) }
        if r.scene.groundPart >= 0, let fl = rp.first(where: { $0["name"]?.string == "Floor" })?["visible"]?.bool { snap.floorVisible = fl }
        if !Self.mutated("keyDropsLook") {
            if let e = rs?["exposure"]?.double, e > 0 { snap.exposure = e }
            if let d = rs?["dof"]?.object { snap.dof = (d["aperture"]?.double ?? 0, d["focusBias"]?.double ?? 0, d["focusAbs"]?.double) }
            snap.style = ImageStyle(json: rs?["style"])
        }
        if let rs {
            if rs["bloom"]?.double != nil {
                snap.lookRest = LookRest(bounces: rs["bounces"]?.int(in: 0 ... 64) ?? look.bounces, bloom: rs["bloom"]?.double ?? 0,
                                         spread: rs["bloomSpread"]?.double ?? 0.5, aberration: rs["aberration"]?.double ?? 0,
                                         floorShadow: rs["floorShadow"]?.double ?? floorShadow, dispersion: rs["dispersion"]?.double ?? Double(r.lookWord(44)))
            }
            if let f = rs["exFeel"]?.string.flatMap(Explodre.Feel.init(rawValue:)), let o = rs["exOrder"]?.string.flatMap(Explodre.Order.init(rawValue:)),
               let p = rs["exPattern"]?.string.flatMap(Explodre.Pattern.init(rawValue:)) { snap.exMode = ExplodreMode(feel: f, order: o, pattern: p) }
            if let lo = rs["labels"]?.object {
                var L = LabelState()
                L.parts = (lo["parts"]?.array ?? []).map { ($0.array ?? []).compactMap { Label(json: $0) } }
                L.world = (lo["world"]?.array ?? []).compactMap { Label(json: $0) }
                snap.labels = L
            }
            snap.labelTime = rs["labelTime"]?.double.flatMap { $0.isFinite ? $0 : nil }
            snap.volTime = rs["volTime"]?.double.flatMap { $0.isFinite ? $0 : nil }
            var bp = BatchPaint()
            if Self.mutated("batchOldFileWipes") { snap.paint = bp }
            if let po = rs["paint"]?.object {
                if let t = po["tris"]?.string.flatMap({ Data(base64Encoded: $0) }), let f = po["rgba"]?.string.flatMap({ Data(base64Encoded: $0) }), t.count % 4 == 0, f.count % 4 == 0 {
                    bp.tris = t.withUnsafeBytes { Array($0.bindMemory(to: UInt32.self)) }; bp.rgba = f.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
                    if bp.rgba.count != bp.tris.count * 12 { bp = BatchPaint() }
                }
                for (k, v) in po["logs"]?.object?.entries ?? [] { if let pi = Int(k), let ops = Self.readPaintLog(v) { bp.logs[pi] = ops } }
            }
            if rs["paint"]?.object != nil { snap.paint = bp }
            if let fo = rs["fili"]?.object, let on = fo["on"]?.bool {
                snap.fili = FiliSwitches(on: on, lines: fo["lines"]?.bool ?? true, creaseDashes: fo["creaseDashes"]?.bool ?? true, membrane: fo["membrane"]?.bool ?? false, opacity: fo["opacity"]?.double ?? 1)
            }
            if let mo = rs["mix"]?.object, let t = mo["time"]?.double { snap.mix = MixSnap(envelope: mo["envelope"]?.double, time: t) }
            var ef = ExplodreFine()
            for (k, v) in rs["exFine"]?.object?["turns"]?.object?.entries ?? [] { if let pi = Int(k), let t = v.double { ef.turns[pi] = t } }
            for (k, v) in rs["exFine"]?.object?["aims"]?.object?.entries ?? [] {
                if let pi = Int(k), let d = v.object?["dir"]?.doubles, d.count == 3, let own = v.object?["own"]?.double { ef.aims[pi] = AimSnap(dir: SIMD3(d[0], d[1], d[2]), own: own) }
            }
            for (k, v) in rs["exFine"]?.object?["opens"]?.object?.entries ?? [] { if let pi = Int(k), let t = v.string { ef.opens[pi] = t } }
            for (k, v) in rs["exFine"]?.object?["holds"]?.object?.entries ?? [] { if let pi = Int(k), let t = v.string { ef.holds[pi] = t } }
            if rs["exFine"] != nil || Self.mutated("batchOldFileWipes") { snap.exFine = ef }
            if let vo = rs["volResume"]?.object { var v: [String: Double] = [:]; for (k, x) in vo.entries { if let d = x.double { v[k] = d } }; snap.volResume = v }
            if let c = rs["section"]?.object, let on = c["on"]?.bool {
                snap.section = SectionSnap(on: on, axis: c["axis"]?.int(in: 0 ... 2) ?? 1, slice: c["slice"]?.double ?? 0, sign: c["sign"]?.double ?? 1)
            }
            if let po = rs["placements"]?.object {
                var pl: [Int: simd_double4x4] = [:]
                for (k, v) in po.entries { if let pi = Int(k), let m = Placement.matrix(v) { pl[pi] = m } }
                snap.placements = pl
            }
            if let ro = rs["rigShown"]?.object {
                var sh: [Int: Double] = [:]
                for (k, v) in ro.entries { if let pi = Int(k), let f = v.double { sh[pi] = f } }
                snap.rigShown = sh
            }
            if let to = rs["trackMoves"]?.object {
                var tm: [Int: Explodre.Xf] = [:]
                for (k, v) in to.entries { if let pi = Int(k), let x = Self.xfFromJSON(v) { tm[pi] = x } }
                if !tm.isEmpty { snap.trackMoves = tm }
            }
        }
        return snap
    }
}

/// A JSON object from key/value pairs, in the order given.
func jsonObject(pairs: [(String, JSON)]) -> JSONObject {
    var o = JSONObject()
    for (k, v) in pairs { o[k] = v }
    return o
}
