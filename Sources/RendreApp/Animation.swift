import AppKit
import RendreDoc
import RendreScene
import RendreShared
import simd

/// The Shot move the animation's camera follows: a move's id and the Shots card's edits to it, kept as the file's
/// `anim.shot` writes them. A Shot is evaluated per frame (never baked to Film keys), framed for the aspect that renders.
struct AnimShot: Equatable {
    var id: String
    var dist = 1.0
    var w = 0.5
    var light = true
    var az: [Double]?, el: [Double]?, fov: [Double]?
    /// nil = the whole subject, else a part's uid.
    var targetUid: String?

    var json: JSONObject {
        var o = JSONObject()
        o["id"] = .string(id); o["dist"] = .num(dist); o["w"] = .num(w); o["light"] = .bool(light)
        var ov = JSONObject()
        for (k, v) in [("az", az), ("el", el), ("fov", fov)] { if let v { ov[k] = .array(v.map { .num($0) }) } }
        if ov.count > 0 { o["override"] = .object(ov) }
        var t = JSONObject()
        t["mode"] = .string(targetUid == nil ? "whole" : "part")
        if let u = targetUid { t["uid"] = .string(u) }
        o["target"] = .object(t)
        return o
    }

    /// rtAnimNormalize's shot: an id, Distance and Weight clamped, Light sweep on unless false, the override axes that
    /// are a pair of numbers, the target.
    init?(json s: JSONObject?) {
        guard let s, let id = s["id"]?.string else { return nil }
        self.id = id
        func clamp(_ v: Double?, _ lo: Double, _ hi: Double, _ d: Double) -> Double { v.flatMap { $0.isFinite ? min(hi, max(lo, $0)) : nil } ?? d }
        dist = clamp(s["dist"]?.double, 0.3, 2.2, 1)
        w = clamp(s["w"]?.double, 0, 1, 0.5)
        light = s["light"]?.bool ?? true
        if let ov = s["override"]?.object {
            func pair(_ k: String) -> [Double]? { ov[k]?.doubles.flatMap { $0.count == 2 && $0.allSatisfy(\.isFinite) ? $0 : nil } }
            az = pair("az"); el = pair("el"); fov = pair("fov")
        }
        if let t = s["target"]?.object, t["mode"]?.string == "part", let u = t["uid"]?.string { targetUid = u }
    }

    init(id: String, dist: Double = 1, w: Double = 0.5, light: Bool = true) { self.id = id; self.dist = dist; self.w = w; self.light = light }
}

/// The ANIMATION drawer's state (the web's rt.anim, ANIMATION.md): the camera's one source and the three switches. The
/// clock is the Film settings' (length, rate); Turntable's Ease and Cam Pan stay the Turntable's own.
struct TurnAim: Equatable { var target: SIMD3<Double>; var dist: Double }

struct AnimSettings: Equatable {
    /// Start, End, Zoom, Aim and Back and forth back at today's turn (Cam Pan and Ease stay).
    mutating func resetTurnSpan() { turnStart = nil; turnEnd = nil; turnZoom = 1; turnAim = nil; turnPingPong = false }
    enum Cam: String, CaseIterable { case still, shot, turn, film }
    var cam = Cam.still
    var shot: AnimShot?
    var explodre = false
    var motion = true
    var look = true
    var loop = false
    /// Channels keyed in scene seconds (AnimTracks): camera with roll, dome turn, parts moved, lights, emission, a part's material (medium density, base colour).
    var tracks: AnimTracks?
    /// Turntable's Ease and Cam Pan, which the turn camera takes from here.
    var turnEase = false, turnCamPan = false
    /// Turntable's Start and End (degrees; nil = from the view / start + 360), Zoom (1 = the fit), Aim (nil = the whole model;
    /// else the target and distance kept from the view) and Back and forth. File keys: turn.start, end, zoom, aim, aimTgt, aimDist, pingPong.
    var turnStart: Double?, turnEnd: Double?
    var turnZoom = 1.0
    var turnAim: TurnAim?
    var turnPingPong = false
    /// True until a switch is set by hand: a scene nobody switched follows its Film keys.
    var auto = true

    /// What an older file (or a scene nobody has switched anything in) meant: the keys' camera when there are keys, the
    /// explode wherever the keys carry it, every clip, the keys' lights and materials.
    static func infer(keys: [FilmKey], film: FilmSettings, turnEase: Bool = false, turnCamPan: Bool = false) -> AnimSettings {
        var a = AnimSettings()
        a.turnEase = turnEase; a.turnCamPan = turnCamPan
        a.cam = keys.isEmpty ? .still : .film
        a.explodre = keys.contains { $0.look.ex != nil }
        a.loop = film.loop
        return a
    }

    /// rtAnimNormalize: an unknown camera is the inferred one; a Shot camera with no valid shot is Still.
    init(json a: JSONObject?, keys: [FilmKey], film: FilmSettings, turnEase te: Bool = false, turnCamPan tp: Bool = false) {
        let d = Self.infer(keys: keys, film: film, turnEase: te, turnCamPan: tp)
        self = d
        guard let a else { return }
        auto = false
        if let c = a["cam"]?.string.flatMap(Cam.init(rawValue:)) { cam = c }
        explodre = a["explodre"]?.bool ?? d.explodre
        motion = a["motion"]?.bool ?? true
        look = a["look"]?.bool ?? true
        loop = a["loop"]?.bool ?? d.loop
        shot = AnimShot(json: a["shot"]?.object)
        if !Document.mutated("tracksNotRead") { tracks = AnimTracks(json: a["tracks"]?.object) }
        if cam == .shot && shot == nil { cam = .still }
        if cam == .film && keys.isEmpty { cam = .still }
        if let t = a["turn"]?.object {
            turnEase = t["ease"]?.bool ?? d.turnEase; turnCamPan = t["camPan"]?.bool ?? d.turnCamPan
            if !Document.mutated("turnSpanNotRead") {
                if let v = t["start"]?.double, v.isFinite { turnStart = v }
                if let v = t["end"]?.double, v.isFinite { turnEnd = v }
                if let v = t["zoom"]?.double, v.isFinite { turnZoom = min(4, max(0.25, v)) }
                if t["aim"]?.string == "view", let g = t["aimTgt"]?.array?.compactMap({ v -> Double? in if case .bool(let b) = v { return b ? 1 : 0 }; return v.double }), g.count == 3, g.allSatisfy(\.isFinite),
                   let dd = t["aimDist"]?.double, dd.isFinite, dd > 0 { turnAim = TurnAim(target: SIMD3(g[0], g[1], g[2]), dist: dd) }
                turnPingPong = t["pingPong"]?.bool ?? false
            }
        }
    }

    init() {}

    /// The block a file, a Batch item and a movie's metadata carry.
    var json: JSONObject {
        var o = JSONObject()
        o["v"] = .num(1)
        o["cam"] = .string(cam.rawValue)
        if let shot { o["shot"] = .object(shot.json) }
        var t = JSONObject(); t["ease"] = .bool(turnEase); t["camPan"] = .bool(turnCamPan)
        if let turnStart { t["start"] = .num(turnStart) }
        if let turnEnd { t["end"] = .num(turnEnd) }
        if turnZoom != 1 { t["zoom"] = .num(turnZoom) }
        if let a = turnAim { t["aim"] = .string("view"); t["aimTgt"] = .array([.num(a.target.x), .num(a.target.y), .num(a.target.z)]); t["aimDist"] = .num(a.dist) }
        if turnPingPong { t["pingPong"] = .bool(true) }
        o["turn"] = .object(t)
        o["explodre"] = .bool(explodre); o["motion"] = .bool(motion); o["look"] = .bool(look); o["loop"] = .bool(loop)
        if let tracks { o["tracks"] = .object(tracks.json) }
        return o
    }
}

/// Where the explode comes from in a run: decided once when the run begins.
enum AnimExplodeSource { case off, shot, keys, own }

/// A preview or a render's session: what the stage held when it began, the camera sources solved against it, and what
/// to put back. Everything a frame reads lives here, on the heap.
@MainActor
final class AnimRun {
    let anim: AnimSettings
    let keys: [FilmKey]
    let duration: Double
    let aspect: Double
    /// What the stage held when the run began; the user's own move of the camera while it is not playing replaces its camera (animViewMoved).
    var hold: BatchSnapshot
    var stand: RigStand?
    var exSrc = AnimExplodeSource.off
    var exEnd = 0.0
    var exHad = false
    var exFeel: Explodre.Feel?
    var shot: (P: ShotPreset, session: ShotSession)?
    var turn: TurntableSpin?
    var shotCard: ShotSession?
    /// What the tracks moved or recoloured, to put back: the rig as the run began, the parts moved.
    var lightsHold: [SceneLight]?
    var tracksMoved = false
    /// The held paint has been compared with the stage once.
    var paintChecked = false
    /// A preview's session (not a render's): what a person edits while it is held and nothing plays is theirs (animAbsorbEdits).
    var isPreview = false
    /// What the last frame put on the stage (and the lights after it), to tell a person's edit from the animation's own steps; whether that frame was a playing one.
    var lastApplied: BatchSnapshot?
    var lastLights: [SceneLight]?
    var lastStepPlaying = false
    /// The frames and rate the run is for (a batch film item's own, not the live Film card's): scene second of progress p.
    var frames = 2, fps = 24
    var span: Double { anim.loop ? duration : max(0, Double(frames) - 1) / Double(max(fps, 1)) }
    init(anim: AnimSettings, keys: [FilmKey], duration: Double, aspect: Double, hold: BatchSnapshot) {
        self.anim = anim; self.keys = keys; self.duration = duration; self.aspect = aspect; self.hold = hold
    }
}

extension Document {
    // MARK: the drawer's wiring

    func wireAnimation(_ vp: Viewport) {
        let c = vp.controls
        c.onAnimPlay = { [weak self] in self?.animTogglePlay() }
        c.onAnimStop = { [weak self] in self?.animStop() }
        c.onAnimScrub = { [weak self] p in self?.animScrub(p) }
        c.onAnimLength = { [weak self] v in guard let self else { return }; var f = self.film; f.duration = v; self.setFilm(f) }
        c.onAnimFps = { [weak self] v in guard let self else { return }; var f = self.film; f.fps = v; self.setFilm(f) }
        c.onAnimCam = { [weak self] cam in self?.animSetCamera(cam) }
        c.onAnimShot = { [weak self] id in self?.animPickShot(id) }
        c.onAnimSwitch = { [weak self] k, on in
            switch k {
            case "explodre": self?.animSetSwitch(explodre: on)
            case "motion": self?.animSetSwitch(motion: on)
            case "look": self?.animSetSwitch(look: on)
            default: self?.animSetSwitch(loop: on)
            }
        }
        c.onStillBatch = { [weak self] in self?.batchAddStill() }
        c.onAnimRender = { [weak self] in self?.openAnimRender() }
        c.onAnimBatch = { [weak self] in self?.batchAddAnim() }
        c.onAnimKey = { [weak self] in self?.animCaptureKey() }
        c.onTrack = { [weak self] act, v in
            guard let self else { return }
            switch act {
            case "camera": self.trackKeyCamera()
            case "ease": self.setCameraSmooth((v["smooth"] ?? 0) > 0)
            case "dome": self.trackKeyDome()
            case "part": self.trackKeyPart(turn: v["turn"] ?? 0, move: SIMD3(v["x"] ?? 0, v["y"] ?? 0, v["z"] ?? 0))
            case "colour": self.trackKeyColour()
            case "colours": self.chooseTrackColours()
            case "material": self.trackKeyMaterial()
            case "steep": self.trackSteep()
            case "clear": self.trackClear()
            case "roll": self.setCameraRoll(v["deg"] ?? 0, final: (v["final"] ?? 1) > 0)
            default: break
            }
        }
        animChanged()
    }

    // MARK: the switches

    /// The move moves listed in the picker and the Shots card: the presets, then the scene's saved moves.
    var animMoves: [ShotPreset] { ShotPreset.moves + customShots.filter { $0.kind != "still" } }
    func animShotPreset(_ id: String) -> ShotPreset? { animMoves.first { $0.id == id } }

    var animClipParts: Int { rigs.count }
    /// Two parts that can move are the least Explodre has to come apart.
    var animExplodePossible: Bool { ex.solved != nil || partBoxes.compactMap { $0 }.count >= 2 }
    var animKeysHaveEx: Bool { filmKeys.contains { $0.look.ex != nil } }

    /// Video labels on show whose picture changes while the film runs.
    var animVideoLabels: Int {
        if Self.mutated("videoLabelStill") { return 0 }
        let D = film.duration
        return labels.all.filter { L in
            guard !L.hidden, L.video != nil, let first = videoMoment(L, at: 0) else { return false }
            return (1 ... 16).contains { videoMoment(L, at: D * Double($0) / 16) != first }
        }.count
    }

    /// Does anything move: the camera has a source that moves, or a type that is on has something to play.
    var animDoesMove: Bool {
        let a = anim
        if a.cam == .shot, let s = a.shot, animShotPreset(s.id) != nil { return true }
        if a.cam == .turn { return true }
        if a.cam == .film && filmKeys.count >= 2 { return true }
        if a.motion && animClipParts > 0 { return true }
        if a.explodre && animExplodePossible { return true }
        if a.look && filmKeys.count >= 2 { return true }
        if a.tracks != nil { return true }
        if animVideoLabels > 0 { return true }
        return false
    }

    static func animFormatSeconds(_ d: Double) -> String { ((d * 10).rounded() / 10).formatted(.number.precision(.fractionLength(0 ... 1))) + " s" }

    /// "8 s · Orbit Loop + Explodre + Motion (1 part)".
    var animSummary: String {
        let a = anim
        var parts: [String] = []
        let nc = animClipParts, nk = filmKeys.count
        if a.cam == .shot, let s = a.shot, let P = animShotPreset(s.id) { parts.append(P.name) }
        else if a.cam == .turn { parts.append("Turntable") }
        else if a.cam == .film && nk >= 2 { parts.append("Film camera") }
        if a.explodre && animExplodePossible { parts.append("Explodre") }
        if a.motion && nc > 0 { parts.append("Motion (\(nc) part\(nc == 1 ? "" : "s"))") }
        if a.look && nk >= 2 { parts.append("Lights & materials") }
        if a.tracks != nil { parts.append("Tracks") }
        let nv = animVideoLabels
        if nv > 0 { parts.append(nv == 1 ? "Video label" : "\(nv) video labels") }
        return Self.animFormatSeconds(film.duration) + " · " + (parts.isEmpty ? "nothing moves yet" : parts.joined(separator: " + "))
    }

    /// The block a file, a Batch item and a movie's metadata carry.
    var animRecord: JSONObject { anim.json }

    /// A file's block (nil = infer from what the file has), after the keys and the clock: Turntable's Ease and Cam Pan
    /// take the file's.
    func animLoad(_ j: JSONObject?) {
        anim = AnimSettings(json: j, keys: filmKeys, film: film, turnEase: anim.turnEase, turnCamPan: anim.turnCamPan)
        animKeyN = filmKeys.count
        animChanged()
    }

    /// Keys come and go: a scene nobody has switched by hand follows them; a hand-set camera only loses Film keys when
    /// the keys are gone (rtAnimOnKeys).
    func animOnKeys() {
        let n = filmKeys.count, was = animKeyN
        animKeyN = n
        if anim.auto {
            let f = AnimSettings.infer(keys: filmKeys, film: film)
            if anim.cam != .shot && anim.cam != .turn { anim.cam = f.cam }
            anim.explodre = anim.explodre || f.explodre
        } else if n >= 2 && was < 2 && anim.cam == .still { anim.cam = .film }
        if n < 1 && anim.cam == .film { anim.cam = .still }
        animChanged()
    }

    /// The spin for a camera and the turn's own picks (Start, End, Zoom, Aim, Back and forth).
    func turnSpin(camera cam: OrbitCamera?, anim A: AnimSettings, aspect asp: Double) -> TurntableSpin? {
        guard let cam else { return nil }
        let aim = Self.mutated("turnAimIgnored") ? nil : A.turnAim.map { (target: $0.target, dist: $0.dist) }
        var s = TurntableSpin.frame(camera: cam, bounds: shotBounds(target: nil), aspect: asp, camPan: A.turnCamPan,
                                    ease: A.turnEase, fitFov: fitFov(aspect: asp)(cam.fovDegrees),
                                    startDeg: A.turnStart, endDeg: A.turnEnd, zoom: A.turnZoom, aim: aim, pingPong: A.turnPingPong)
        if Self.mutated("turntableTight") { s.radius *= 0.5 }
        return s
    }

    /// The user moved the camera while nothing plays: that is the new view, so a held preview session takes it (the spin
    /// follows it when Start is from the view) instead of snapping back to the camera it began with, and ■ Stop returns here.
    func animViewMoved() {
        guard let run = animRun, !animPlaying, !movieRecording, !Self.mutated("animHoldsFirstView"), let cam = viewport?.camera, run.hold.camera != cam else { return }
        run.hold.camera = cam
        if run.anim.cam == .turn { run.turn = turnSpin(camera: cam, anim: run.anim, aspect: run.aspect) }
        if run.shot != nil, var s = run.shot?.session {
            s.snap = cam
            s.origin = ShotRig.origin(camera: cam, bounds: shotBounds(target: s.target, atSpread: run.exSrc == .shot ? run.exEnd : nil), envRot: run.hold.env.rot)
            run.shot?.session = s
        }
    }

    /// A person edited the stage while a preview is held and nothing plays (a material, the studio, exposure, DOF, bloom, the style,
    /// a part moved or hidden, the background, a light): that is the new held state, so ■ Stop returns to it instead of to the
    /// state the session began with. The edit is told from the animation's own steps by comparing the stage with what the last frame
    /// put on it (`lastApplied`): a field that still equals it was set by the animation (its tracks, keys, spin, steep material) and
    /// is left alone; a field that differs was edited by the person and replaces the held one. While the animation plays it wins
    /// (the held value is re-applied at every frame); Stop returns to the person's value.
    func animAbsorbEdits(_ run: AnimRun) {
        guard run.isPreview, !Self.mutated("animHoldsEdits"), let last = run.lastApplied, let cur = currentSnapshot(light: true) else { return }
        func near(_ a: Double?, _ b: Double?) -> Bool { guard let a, let b else { return a == nil && b == nil }; return abs(a - b) <= 1e-6 * max(1, abs(a)) }
        if cur.env != last.env { run.hold.env = cur.env }
        for pi in 0 ..< min(cur.parts.count, last.parts.count, run.hold.parts.count) where cur.parts[pi] != last.parts[pi] { run.hold.parts[pi] = cur.parts[pi] }
        if let c = cur.visible, let l = last.visible, var h = run.hold.visible {
            for pi in 0 ..< min(c.count, l.count, h.count) where c[pi] != l[pi] { h[pi] = c[pi] }
            run.hold.visible = h
        }
        if let c = cur.bg, c != last.bg { run.hold.bg = c }
        if !stillSettings.transparent, let c = cur.floorVisible, c != last.floorVisible { run.hold.floorVisible = c }
        if !near(cur.exposure, last.exposure) { run.hold.exposure = cur.exposure }
        if let c = cur.dof, let l = last.dof, c.aperture != l.aperture || c.focusBias != l.focusBias || c.focusAbs != l.focusAbs { run.hold.dof = c }
        if cur.style != last.style { run.hold.style = cur.style }
        if let c = cur.lookRest, let l = last.lookRest {
            var h = run.hold.lookRest ?? c
            if c.bounces != l.bounces { h.bounces = c.bounces }
            if !near(c.bloom, l.bloom) { h.bloom = c.bloom }
            if !near(c.spread, l.spread) { h.spread = c.spread }
            if !near(c.aberration, l.aberration) { h.aberration = c.aberration }
            if !near(c.floorShadow, l.floorShadow) { h.floorShadow = c.floorShadow }
            if !near(c.dispersion, l.dispersion) { h.dispersion = c.dispersion }
            run.hold.lookRest = h
        }
        let id = matrix_identity_double4x4
        if let c = cur.placements {
            var h = run.hold.placements ?? [:]
            let l = last.placements ?? [:]
            for pi in Set(c.keys).union(l.keys) where (c[pi] ?? id) != (l[pi] ?? id) { h[pi] = c[pi] ?? id }
            run.hold.placements = h
        }
        if run.lightsHold != nil, let ll = run.lastLights, lights != ll { run.lightsHold = lights }
        run.lastApplied = cur
    }

    /// A switch was set by a person: the scene stops following its keys.
    func animTouch() { anim.auto = false }

    /// The camera's one source. A Shot with no move picked yet starts on Orbit Loop, a plain move that needs no setup.
    @discardableResult
    func animSetCamera(_ c: AnimSettings.Cam) -> Bool {
        animStop(); animTouch()
        if c == .shot && anim.shot == nil, let P = animShotPreset("helix_loop") ?? ShotPreset.moves.first {
            anim.shot = AnimShot(id: P.id, dist: P.dist ?? 1, w: P.w ?? 0.5)
        }
        if c == .film && filmKeys.count < 2 && anim.cam != .film { viewport?.flash("Capture two ◆ Film keys first.", seconds: 3); animChanged(); return false }
        if c != anim.cam {
            switch c {
            case .turn: anim.loop = turnSpin(camera: viewport?.camera, anim: anim, aspect: docAspect)?.loops ?? true
            case .shot: anim.loop = anim.shot.flatMap { animShotPreset($0.id) }?.loop ?? false
            case .film: anim.loop = film.loop
            case .still: break
            }
        }
        anim.cam = c
        animChanged()
        updateChangeCount(.changeDone)
        return true
    }

    /// The picker: a move becomes the camera.
    func animPickShot(_ id: String) {
        guard let P = animShotPreset(id) else { return }
        animStop(); animTouch()
        anim.shot = AnimShot(id: P.id, dist: P.dist ?? 1, w: P.w ?? 0.5, light: true)
        anim.shot?.targetUid = P.targetUid
        if P.exProfile != nil { anim.explodre = true }
        anim.loop = P.loop
        animSetCamera(.shot)
    }

    /// The Shots card's live move becomes the animation's shot: picked, then every edit keeps it current.
    func animShotRecord(_ s: ShotSession) -> AnimShot? {
        guard let id = s.presetId else { return nil }
        var o = AnimShot(id: id, dist: s.dist, w: s.w, light: s.light)
        o.az = s.az; o.el = s.el; o.fov = s.fov
        if let t = s.target, t < partNames.count { o.targetUid = (t < partUids.count ? partUids[t] : nil) ?? partNames[t] }
        return o
    }

    func animShotKeep() {
        guard let s = shotSession, s.mode == .move, let r = animShotRecord(s), animShotPreset(r.id) != nil, !animOwnShot else { return }
        anim.shot = r
        animChanged()
    }

    func animTakeShot(_ P: ShotPreset) {
        guard let s = shotSession, P.kind != "still", let r = animShotRecord(s) else { return }
        animTouch()
        anim.shot = r
        if P.exProfile != nil { anim.explodre = true }
        animSetCamera(.shot)
    }

    func animSetSwitch(explodre: Bool? = nil, motion: Bool? = nil, look: Bool? = nil, loop: Bool? = nil) {
        if loop == nil { animStop() }
        animTouch()
        if let explodre { anim.explodre = explodre }
        if let motion { anim.motion = motion }
        if let look { anim.look = look }
        if let loop { anim.loop = loop }
        animChanged()
        updateChangeCount(.changeDone)
    }

    /// Every view of the state: the drawer, the render card, the cards' own readouts.
    func animChanged() {
        viewport?.controls.syncAnimation(self)
        animRenderCard?.sync()
        filmCard?.sync()
    }

    // MARK: one frame

    /// Frame f of N renders at p = f / (loop ? N : N − 1).
    static func animP(frame f: Int, of n: Int, loop: Bool) -> Double { n < 2 ? 0 : Double(f) / Double(loop && !mutated("loopRepeatsFrame") ? n : n - 1) }

    /// The stage put in order for a run: every source solved against the stage as it stands, what it held remembered. nil
    /// when there is no scene.
    func animBegin(anim A: AnimSettings? = nil, keys: [FilmKey]? = nil, duration: Double? = nil, aspect: Double? = nil, frames: Int? = nil, fps: Int? = nil) async -> AnimRun? {
        await animEnding?.value
        guard let vp = viewport, vp.renderer != nil else { return nil }
        stopRigPlay(); stopTurntablePreview(); stopShotPreview()
        // the Shots card's live move puts the stage back first; animEnd brings it back while the card stays open
        var cardSession: ShotSession?
        if let s = shotSession, s.presetId != nil, s.mode == .move { cardSession = s; animOwnShot = true; restoreShotRoom(s) }
        guard let hold = currentSnapshot() else { animOwnShot = false; return nil }
        let A = A ?? anim, keys = keys ?? filmKeys, asp = aspect ?? docAspect
        let run = AnimRun(anim: A, keys: keys, duration: max(0.5, duration ?? film.duration), aspect: asp, hold: hold)
        run.frames = Self.mutated("batchTrackLiveClock") ? film.frames : (frames ?? film.frames)
        run.fps = Self.mutated("batchTrackLiveClock") ? film.fps : (fps ?? film.fps)
        run.shotCard = cardSession
        if let tr = A.tracks, tr.movesParts, !Self.mutated("anchorSkipped") { anchorLabels(onParts: tr.parts.flatMap(\.parts)) }
        run.stand = rigStand()
        run.exHad = ex.solved != nil
        run.exFeel = ex.motion.feel
        var preset: ShotPreset?
        if A.cam == .shot, let S = A.shot, var P = animShotPreset(S.id) {
            if let a = S.az { P.az = a }
            if let e = S.el { P.el = e }
            if let f = S.fov { P.fov = f }
            preset = P
        }
        if A.explodre && animExplodePossible {
            if A.cam == .shot, preset != nil { run.exSrc = .shot }
            else if keys.contains(where: { $0.look.ex != nil }) { run.exSrc = .keys }
            else { run.exSrc = .own }
            if run.exSrc != .keys {
                if exEnsureSolved() {
                    run.exEnd = ex.motion.spread > 0 ? ex.motion.spread : 1
                    if run.exSrc == .shot {
                        if !(ex.motion.spread > 0) { ex.motion.spread = 1; exApply() }
                        if let f = preset?.exFeel, let fe = Explodre.Feel(rawValue: f) { ex.motion.feel = fe }
                        ex.shotEnd = run.exEnd
                    }
                } else { run.exSrc = .off }
            }
        }
        if A.cam == .turn {
            run.turn = turnSpin(camera: hold.camera, anim: A, aspect: asp)
        }
        if let P = preset, let S = A.shot {
            var s = ShotSession(snap: hold.camera, envRot0: hold.env.rot)
            s.mode = .move; s.presetId = P.id; s.dist = S.dist; s.w = S.w; s.light = S.light; s.dur = run.duration
            s.target = S.targetUid.flatMap { u in partUids.firstIndex(of: u) ?? partNames.firstIndex(of: u) }
            s.origin = ShotRig.origin(camera: hold.camera, bounds: shotBounds(target: s.target, atSpread: run.exSrc == .shot ? run.exEnd : nil), envRot: hold.env.rot)
            run.shot = (P, s)
        }
        animStepLast = nil
        animKeepsExplode = run.exSrc != .off
        return run
    }

    /// One frame at progress p: Film keys' channels, the camera's source, the explode, the clips, the lights' clock.
    /// Preview, scrub and render all step here; a type that is off is never stepped.
    func animStep(_ run: AnimRun, p: Double) async {
        let A = run.anim
        // a scrub, or the first frame of a play after a pause: what the person changed since the last frame is the new held state
        if run.isPreview, !movieRecording, !animPlaying || !run.lastStepPlaying { animAbsorbEdits(run) }
        run.lastStepPlaying = animPlaying
        // video labels: the clock a render of this clip would show at p (frame f of N is at f / fps)
        if !movieRecording {
            setLabelTime(p * run.span)
        }
        var snap = run.hold
        // the label and Field clocks are the preview's (set above) or the recorder's own (set before this frame's pose): not the held ones
        if !Self.mutated("animStepResetsClocks") { snap.labelTime = nil; snap.volTime = nil }
        // the paint is read once per run: the held paint is what a frame would put back, and a frame changes none
        if run.paintChecked && !Self.mutated("animStepRecapturesPaint") { snap.paint = nil }
        run.paintChecked = true
        if !run.keys.isEmpty, A.cam == .film || A.look || run.exSrc == .keys, let look = filmLook(run.keys, at: p) {
            if A.cam == .film { snap.camera = look.camera }
            if A.look {
                snap.env = look.env; snap.parts = look.parts; snap.visible = look.visible; snap.floorVisible = look.floorVisible; snap.bg = look.bg
                snap.exposure = look.exposure; snap.dof = look.dof; snap.style = look.style
            }
            if run.exSrc == .keys { snap.ex = look.ex }
        }
        if A.cam == .shot, let sr = run.shot, let o = sr.session.origin {
            let a = run.aspect, s = sr.session
            snap.camera = ShotRig.eval(sr.P, t: p, origin: o, dist: s.dist, weight: s.w, duration: run.duration, aspect: a,
                                       floorY: groundY + OrbitCamera.floorEps, fitFov: fitFov(aspect: a))
            if let r = ShotRig.envRot(sr.P, t: p, origin: o, weight: s.w, duration: run.duration, coupled: s.light) { snap.env.rot = r }
            else if sr.P.light != nil, !s.light { snap.env.rot = o.envRot0 }
            if run.exSrc == .shot, let e = shotExplode(sr.P, s, t: p) { snap.ex = e }
            if sr.P.floor == "hide" { snap.floorVisible = false }
        } else if A.cam == .turn, let spin = run.turn {
            snap.camera = spin.camera(at: p)
        }
        if run.exSrc == .own {
            let u = p < 0.1 ? 0 : p < 0.45 ? (p - 0.1) / 0.35 : p < 0.6 ? 1 : p < 0.9 ? 1 - (p - 0.6) / 0.3 : 0
            snap.ex = ExplodreSnap(spread: run.exEnd * u * u * (3 - 2 * u), lift: ex.motion.lift, turn: ex.motion.gturn)
        }
        if run.exSrc == .off || run.exSrc == .keys && snap.ex == nil { snap.ex = exSnap }
        // tracks: keyed in scene seconds, over whatever the camera's source and the Film keys said
        let tracks = Self.mutated("tracksIgnored") ? nil : A.tracks
        let ts = trackSeconds(p: p, run: run)
        if let tr = tracks {
            if let c = tr.cameraLine(at: ts, loop: A.loop && !Self.mutated("easeLoopIgnored")) {
                var cam = snap.camera
                cam.position = SIMD3(c[1], c[2], c[3]); cam.target = SIMD3(c[4], c[5], c[6]); cam.fovDegrees = c[7]
                cam.roll = Self.mutated("rollIgnored") ? 0 : c[8]
                snap.camera = cam
            }
            if let e = tr.envLine(at: ts) {
                snap.env.rot = (e.rot.truncatingRemainder(dividingBy: 360) + 360).truncatingRemainder(dividingBy: 360)
                if let i = e.intensity { snap.env.intensity = i }
            }
            for et in tr.emis where et.part >= 0 && et.part < snap.parts.count {
                guard let k = AnimTracks.sample(et.keys, at: ts, width: 5), var rec = snap.parts[et.part].override ?? effectiveRecord(et.part) else { continue }
                rec.fields["emis"] = .array([.number(k[1]), .number(k[2]), .number(k[3])]); rec.fields["emisStr"] = .number(k[4])
                snap.parts[et.part].override = rec
            }
            // a part's material: the medium's density and the base colour, one row of material data, no geometry
            for mt in tr.mats where mt.part >= 0 && mt.part < snap.parts.count {
                guard let k = AnimTracks.sample(mt.keys, at: Self.mutated("matFrozen") ? 0 : ts, width: 5), let rec = snap.parts[mt.part].override ?? effectiveRecord(mt.part) else { continue }
                snap.parts[mt.part].override = AnimTracks.material(rec, key: k)
            }
            // red: a frame that rebuilds the structure over the same geometry, as a material change must never do
            if !tr.mats.isEmpty, Self.mutated("matRebuildsStage"), let r = viewport?.renderer { try? r.scene.place([0: matrix_identity_double4x4]) }
        }
        await applySnapshot(snap)
        if run.isPreview { run.lastApplied = snap }
        if let tr = tracks {
            if run.lightsHold == nil, !tr.lights.isEmpty { run.lightsHold = lights }
            var changed = false
            for lt in tr.lights where lt.light >= 0 && lt.light < lights.count {
                guard let k = AnimTracks.sample(lt.keys, at: ts, width: 5) else { continue }
                if lights[lt.light].color != [k[1], k[2], k[3]] || lights[lt.light].intensity != k[4] {
                    lights[lt.light].color = [k[1], k[2], k[3]]; lights[lt.light].intensity = k[4]; changed = true
                }
            }
            if changed { pushLights(trace: false) }
            if run.isPreview, run.lightsHold != nil { run.lastLights = lights }
            if tr.movesParts, run.exSrc == .off, let r = viewport?.renderer, let vp = viewport {
                let xfs = Self.mutated("tracksPartsStill") ? [:] : tr.partTransforms(at: ts)
                if xfs != (r.scene.moved?.current ?? [:]) {
                    do { try r.scene.setPartTransforms(xfs); run.tracksMoved = true; paintCache = [:]; vp.materialChanged() } catch { vp.flash("Tracks: \(error)", seconds: 4) }
                }
            }
        }
        // a frame's explode is exact: the stage's own change test passes over steps smaller than 1e-4
        if let e = snap.ex, ex.solved != nil, ex.motion.spread != e.spread || ex.motion.lift != e.lift || ex.motion.gturn != e.turn {
            ex.motion.spread = e.spread; ex.motion.lift = e.lift; ex.motion.gturn = e.turn
            exApply(); exSync()
        }
        if A.motion, !(A.cam == .turn && Self.mutated("turntableNoClips")) { rigFilmStep(at: p, duration: run.duration) }
        applyBreakupPhase(at: p, duration: run.duration)
        stepSpecks(u: p)
        animStepLast = p
    }

    /// The scene second the clock shows at progress p (frame f of N at f / fps).
    func trackSeconds(p: Double, run: AnimRun) -> Double {
        return p * run.span
    }

    /// The stage back the way animBegin found it.
    func animEnd(_ run: AnimRun) async {
        if !movieRecording { setLabelTime(0) }
        if run.tracksMoved, run.exSrc == .off, let r = viewport?.renderer, let vp = viewport {
            try? r.scene.setPartTransforms([:]); paintCache = [:]; vp.materialChanged()
        }
        if run.isPreview { animAbsorbEdits(run) }   // a person's last edit while held (nothing stepped since) is what the stage returns to
        if let l = run.lightsHold { lights = l; pushLights(trace: false) }
        await applySnapshot(run.hold)
        rigRestore(run.stand)
        if run.isPreview { autosaveSoon() }
        animKeepsExplode = false
        resetBreakupPhase()
        stepSpecks(u: 0)
        if ex.solved != nil, let f = run.exFeel, ex.motion.feel != f { ex.motion.feel = f; exApply() }
        ex.shotEnd = nil
        if ex.solved != nil, !run.exHad { exApply(); ex.solved = nil; exSync() }
        settled = viewport?.camera
        animStepLast = nil
        if let s = run.shotCard, shotSession != nil {
            // the card stays open on its move, with its edits and its place on the scrub
            animOwnShot = false
            let t = s.t
            selectShot(s.presetId ?? "")
            shotSession?.az = s.az; shotSession?.el = s.el; shotSession?.fov = s.fov; shotSession?.dist = s.dist; shotSession?.w = s.w
            shotSession?.light = s.light; shotSession?.target = s.target; shotSession?.t = t
            if var cur = shotSession, cur.presetId != nil {
                cur.origin = ShotRig.origin(camera: cur.snap, bounds: shotBounds(target: cur.target, atSpread: (ex.shotEnd ?? 0) > 0 ? ex.shotEnd : nil), envRot: cur.envRot0)
                shotSession = cur
            }
            applyShot(); shotsCard?.sync()
        }
        animOwnShot = false
    }

    // MARK: gate hooks

    /// Per frame of the last animation render: what the stage showed (animSignature), as the render stepped it.
    nonisolated(unsafe) static var lastAnimSignatures: [[String: Any]] = []

    /// The animation's block as Foundation values.
    var animRecordAny: [String: Any] {
        ((try? JSONSerialization.jsonObject(with: JSONCodec.serialize(.object(animRecord)))) as? [String: Any]) ?? [:]
    }

    /// What a frame shows, as numbers: the camera, the dome's turn, the explode's spread, each rigged part's sample and
    /// each part's material and visibility (hashed).
    func animSignature() -> [String: Any] {
        guard let vp = viewport, let r = vp.renderer, let c = vp.camera else { return [:] }
        var h: UInt64 = 1469598103934665603
        for i in 0 ..< r.scene.partCount {
            for b in "\(partMaterial(i))|\(isPartVisible(i))".utf8 { h = (h ^ UInt64(b)) &* 1099511628211 }
        }
        var moved: [Int: [Double]] = [:]
        for (i, x) in r.scene.moved?.current ?? [:] { moved[i] = [x.d.x, x.d.y, x.d.z, x.ang, x.ax?.x ?? 0, x.ax?.y ?? 0, x.ax?.z ?? 0] }
        return ["cam": [c.position.x, c.position.y, c.position.z, c.target.x, c.target.y, c.target.z, c.fovDegrees], "roll": c.roll,
                "moved": moved.keys.sorted().map { [Double($0)] + moved[$0]! },
                "lightColors": lights.map { $0.color + [$0.intensity] },
                "emis": (0 ..< r.scene.partCount).compactMap { i in effectiveRecord(i).flatMap { rec in rec.or("emisStr", 0) > 0 ? [Double(i), rec.or("emisStr", 0)] : nil } },
                "envRot": env.rot, "spread": exSnap?.spread ?? -1, "lift": exSnap?.lift ?? 0,
                "rig": rigs.keys.sorted().map { rigs[$0]!.shown ?? -1 }, "parts": String(h, radix: 16),
                "mats": (0 ..< r.scene.partCount).compactMap { i in effectiveRecord(i).flatMap { rec in rec.sub("medium").map { [Double(i), $0.num("densityScale", -1)] + (rec.vec("base") ?? []).prefix(3).map { MatRecord.number($0) ?? -1 } } } },
                "stage": [Double(sceneGeneration), Double(r.scene.accelBuilds)]]
    }

    // MARK: the clock

    /// ▶ Play / ❚❚ Pause: every type that is on plays together on the clock, once or round.
    func animTogglePlay() {
        if animPlaying { animPaused = true; animPlayGen += 1; animPlaying = false; filmPreviewing = false; syncAnimationUI(); return }
        guard !movieRecording, stillJob == nil, !batchRunning else { return }
        guard animDoesMove else {
            viewport?.flash("Nothing moves yet: pick a camera move or switch an animation type on.", seconds: 4.5)
            viewport?.controls.setAnimationOpen(true)
            return
        }
        animPlayGen += 1
        let gen = animPlayGen
        Task { await animPlay(gen) }
    }

    private func animPlay(_ gen: Int) async {
        if animRun == nil {
            guard let r = await animBeginPreview() else { return }
            _ = r
        }
        guard gen == animPlayGen, let run = animRun else { return }
        let D = run.duration
        if animP >= 1 { animP = 0 }
        animPlaying = true; animPaused = false; filmPreviewing = true
        syncAnimationUI()
        var t0 = CACurrentMediaTime() - animP * D
        while animPlaying, gen == animPlayGen {
            var p = (CACurrentMediaTime() - t0) / D
            if p >= 1 {
                if run.anim.loop { let n = p.rounded(.down); t0 += D * n; p -= n }
                else {
                    await animStep(run, p: 1); animP = 1; syncAnimationUI()
                    try? await Task.sleep(nanoseconds: 250_000_000)
                    if gen == animPlayGen { animStop() }
                    return
                }
            }
            animP = p
            await animStep(run, p: p)
            syncAnimationUI()
            try? await Task.sleep(nanoseconds: 33_000_000)
        }
    }

    /// A preview's session: begun on the first Play or scrub, held until ■ Stop.
    @discardableResult
    func animBeginPreview() async -> AnimRun? {
        if let r = animRun { return r }
        guard !movieRecording, stillJob == nil, !batchRunning, viewport?.renderer != nil else { return nil }
        guard let r = await animBegin() else { return nil }
        r.isPreview = true; r.lastApplied = r.hold
        animRun = r
        viewport?.safeAspect = docAspect
        syncAnimationUI()
        return r
    }

    /// The scrub: the frame at p, the session held.
    func animScrub(_ p: Double) {
        animPlayGen += 1
        animPlaying = false; filmPreviewing = false
        animP = min(1, max(0, p))
        let q = animP
        animScrubTask = Task { [weak self] in
            guard let self, let run = await self.animBeginPreview() else { return }
            if q == self.animP { await self.animStep(run, p: q) }
            self.syncAnimationUI()
        }
    }

    /// ■ Stop: the clock to the start and the stage back as the session found it.
    func animStop() {
        animPlayGen += 1
        animPlaying = false; filmPreviewing = false; animPaused = false
        animP = 0
        animScrubTask?.cancel(); animScrubTask = nil
        guard let run = animRun else { syncAnimationUI(); return }
        animRun = nil
        let prior = animEnding
        animEndBusy = true
        animEnding = Task { [weak self] in
            await prior?.value
            guard let self else { return }
            await self.animEnd(run)
            self.animEndBusy = false
            self.viewport?.safeAspect = self.docAspect
            self.syncAnimationUI()
        }
        syncAnimationUI()
    }

    func syncAnimationUI() {
        viewport?.controls.syncAnimationClock(playing: animPlaying, p: animP, duration: film.duration, session: animRun != nil)
        filmCard?.sync()
        turntableCard?.sync()
        shotsCard?.sync()
    }
}
