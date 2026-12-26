import Foundation
import simd

/// A shot recipe (the web's SHOT_PRESETS / STILL_PRESETS entry, and rt.customShots): azimuth, elevation and
/// FOV as [start, end] pairs in degrees, `rad` or `dolly` as a multiple of the snug fit distance. A still is a
/// move whose ends are equal. Optional channels are the moves' (boom, truck, float, ease shape).
struct ShotPreset: Equatable {
    var id: String
    var kind: String = "still"
    var name: String
    var tags: String
    var az: [Double]
    var el: [Double]
    var fov: [Double]?
    var rad: Double?
    var dolly: [Double]?
    var aspect: Double?
    var wantsPart = false
    var w: Double?
    var dur: Double?
    var boom: [Double]?
    var truck: Double?
    var dz: Double?
    var ov = false, lin = false, loop = false
    var antic: Double?
    var flo: (amp: Double, freq: Double)?
    /// "counter": the studio rotates with the camera's sweep, so a highlight crawls across the surface.
    var light: String?
    /// A custom shot's saved target: nil = whole subject, else a part uid.
    var targetUid: String?
    /// Explodre shots: the out-and-back profile, the global lift (assembly extents) and turn (degrees) as [start, end],
    /// the Feel set on selection, and "hide" to take the floor away.
    var exProfile: String?, exLift: [Double]?, exTurn: [Double]?, exFeel: String?, floor: String?
    /// A custom shot's Distance ×, picked up on selection (1 when absent).
    var dist: Double?
    /// A saved camera view (CAMERA › Views): the exact camera, put back as it was rather than solved from the framing.
    var cam: CameraView?
    /// A saved view that holds the camera while it is the one picked (`lock` in the file, only when on).
    var lock = false
    /// "gltf": a view an imported file brought; the next fresh import takes its place.
    var from: String?

    static func == (a: ShotPreset, b: ShotPreset) -> Bool { a.id == b.id && a.az == b.az && a.el == b.el && a.fov == b.fov && a.rad == b.rad && a.dolly == b.dolly }

    /// SHOT_PRESETS, verbatim.
    static let moves: [ShotPreset] = {
        func m(_ id: String, _ name: String, _ tags: String, az: [Double], el: [Double], fov: [Double]? = nil, rad: Double? = nil, dolly: [Double]? = nil,
               w: Double, dur: Double, _ f: (inout ShotPreset) -> Void = { _ in }) -> ShotPreset {
            var P = ShotPreset(id: id, kind: "move", name: name, tags: tags, az: az, el: el, fov: fov, rad: rad, dolly: dolly)
            P.w = w; P.dur = dur; f(&P)
            return P
        }
        return [
            m("exploded_reveal", "Explodre Reveal", "exploded · apart · unexplode", az: [-30, 60], el: [10, 22], fov: [42, 34], rad: 1.9, w: 0.5, dur: 9) {
                $0.exProfile = "outback"; $0.exLift = [0, 0.30]; $0.exTurn = [0, 150]; $0.exFeel = "loose" },
            m("exploded_void", "Explodre Void", "exploded · no floor · infinite", az: [-40, 55], el: [6, 16], fov: [40, 34], rad: 2.0, w: 0.45, dur: 9) {
                $0.exProfile = "outback"; $0.exLift = [0, 0.22]; $0.exTurn = [0, 170]; $0.floor = "hide"; $0.exFeel = "loose" },
            m("hero_settle", "Hero Settle", "silhouette · form", az: [-35, 35], el: [18, 14], fov: [38, 35], rad: 1.5, w: 0.5, dur: 5) { $0.ov = true; $0.antic = 0.06 },
            m("specular_sweep", "Specular Sweep", "gloss · gem fire · polish", az: [-25, 25], el: [20, 20], rad: 1.4, w: 0.35, dur: 7) { $0.light = "counter" },
            m("profile_parallax", "Profile Parallax", "silhouette · depth", az: [-8, 8], el: [14, 14], fov: [34, 34], rad: 1.7, w: 0.55, dur: 6) { $0.truck = 1.6 },
            m("macro_push", "Macro Push", "craft · detail", az: [0, 0], el: [16, 12], fov: [36, 28], dolly: [1.8, 0.85], w: 0.4, dur: 5),
            m("pullback", "Pull-Back Reveal", "detail → whole", az: [0, 14], el: [12, 18], fov: [30, 40], dolly: [0.85, 2.0], w: 0.5, dur: 6),
            m("boom_reveal", "Boom Reveal", "scale · stature", az: [0, 0], el: [4, 22], fov: [40, 36], rad: 1.8, w: 0.75, dur: 6) { $0.boom = [-0.6, 0.9]; $0.ov = true },
            m("helix_orbit", "Helix Orbit", "all-around form", az: [0, 360], el: [8, 34], rad: 1.5, w: 0.5, dur: 8) { $0.lin = true },
            m("dollyzoom", "Dolly-Zoom", "presence · drama", az: [0, 0], el: [14, 14], fov: [36, 36], dolly: [1.3, 2.2], w: 0.7, dur: 5) { $0.dz = 0.7 },
            m("breathing_idle", "Breathing Idle", "a still that breathes", az: [-2, 2], el: [16, 16], rad: 1.5, w: 0.5, dur: 8) { $0.light = "counter"; $0.flo = (0.015, 0.25) },
            m("approach", "Approach", "ergonomics · use-angle", az: [20, 0], el: [30, 12], fov: [42, 38], dolly: [2.0, 1.1], w: 0.6, dur: 5) { $0.ov = true },
            m("hero_float", "Hero Float", "hover + slow turn · the feed hero", az: [0, 360], el: [16, 16], rad: 1.5, w: 0.5, dur: 8) { $0.lin = true; $0.loop = true; $0.light = "counter"; $0.flo = (0.02, 1) },
            m("helix_loop", "Orbit Loop", "seamless · feed loop", az: [0, 360], el: [18, 18], rad: 1.5, w: 0.5, dur: 8) { $0.lin = true; $0.loop = true },
        ]
    }()

    /// STILL_PRESETS, verbatim.
    static let stills: [ShotPreset] = [
        ShotPreset(id: "still_ecom_hero", name: "E-comm Hero", tags: "¾ · tight · the listing shot", az: [32, 32], el: [14, 14], fov: [32, 32], rad: 1.5, aspect: 1.0),
        ShotPreset(id: "still_front", name: "Front Elevation", tags: "straight-on · spec sheet", az: [0, 0], el: [6, 6], fov: [28, 28], rad: 1.7, aspect: 0.8),
        ShotPreset(id: "still_side", name: "Side Elevation", tags: "profile · silhouette", az: [90, 90], el: [6, 6], fov: [28, 28], rad: 1.7, aspect: 0.8),
        ShotPreset(id: "still_back", name: "Back", tags: "rear elevation", az: [180, 180], el: [6, 6], fov: [28, 28], rad: 1.7, aspect: 0.8),
        ShotPreset(id: "still_top", name: "Top / Flat Lay", tags: "straight down · lay-flat", az: [0, 0], el: [84, 84], fov: [34, 34], rad: 1.6, aspect: 1.0),
        ShotPreset(id: "still_detail", name: "Detail Callout", tags: "target a part · tight fov", az: [25, 25], el: [12, 12], fov: [20, 20], rad: 1.2, aspect: 1.0, wantsPart: true),
        ShotPreset(id: "still_lifestyle", name: "Lifestyle Context", tags: "wide · pairs with Background image + Shadow-catcher", az: [18, 18], el: [10, 10], fov: [50, 50], rad: 2.4, aspect: 1.7778),
    ]

    /// An rt.customShots entry (Save as new shot): id, kind, name, tags, az, el, w, dur, target {mode, uid}, fov,
    /// dolly or rad, aspect, and every move channel under the preset's own key (boom, truck, dz, ov, lin, loop, antic,
    /// flo {amp, freq}, light, the ex* fields, floor, dist), so a saved Hero Float or Explodre Reveal comes back whole.
    /// A reader that knows only the first set plays the shot's camera path.
    init?(json o: [String: Any]) {
        guard let id = o["id"] as? String, let name = o["name"] as? String,
              let az = o["az"] as? [Double], az.count == 2, let el = o["el"] as? [Double], el.count == 2 else { return nil }
        self.id = id; self.name = name
        kind = o["kind"] as? String ?? "move"
        tags = o["tags"] as? String ?? ""
        self.az = az; self.el = el
        if let f = o["fov"] as? [Double], f.count == 2 { fov = f }
        if let d = o["dolly"] as? [Double], d.count == 2 { dolly = d }
        rad = o["rad"] as? Double
        aspect = o["aspect"] as? Double
        w = o["w"] as? Double; dur = o["dur"] as? Double
        if let t = o["target"] as? [String: Any], t["mode"] as? String == "part" { targetUid = t["uid"] as? String }
        func pair(_ k: String) -> [Double]? { (o[k] as? [Double]).flatMap { $0.count == 2 ? $0 : nil } }
        boom = pair("boom"); truck = o["truck"] as? Double; dz = o["dz"] as? Double
        ov = o["ov"] as? Bool ?? false; lin = o["lin"] as? Bool ?? false; loop = o["loop"] as? Bool ?? false
        antic = o["antic"] as? Double
        if let f = o["flo"] as? [String: Any], let a = f["amp"] as? Double, let q = f["freq"] as? Double { flo = (a, q) }
        light = o["light"] as? String
        exProfile = o["exProfile"] as? String; exLift = pair("exLift"); exTurn = pair("exTurn"); exFeel = o["exFeel"] as? String
        floor = o["floor"] as? String
        dist = (o["dist"] as? Double).flatMap { $0 > 0 ? $0 : nil }
        cam = (o["cam"] as? [String: Any]).flatMap(CameraView.init(json:))
        from = o["from"] as? String
        lock = o["lock"] as? Bool ?? false
    }

    init(id: String, kind: String = "still", name: String, tags: String, az: [Double], el: [Double], fov: [Double]? = nil,
         rad: Double? = nil, dolly: [Double]? = nil, aspect: Double? = nil, wantsPart: Bool = false) {
        self.id = id; self.kind = kind; self.name = name; self.tags = tags; self.az = az; self.el = el
        self.fov = fov; self.rad = rad; self.dolly = dolly; self.aspect = aspect; self.wantsPart = wantsPart
    }

    /// A saved view: a still that keeps the exact camera.
    static func view(_ name: String, _ cam: CameraView) -> ShotPreset {
        let id = "custom_" + String((0 ..< 7).map { _ in "0123456789abcdefghijklmnopqrstuvwxyz".randomElement()! })
        var e = ShotPreset(id: id, kind: "still", name: name, tags: "camera view", az: [0, 0], el: [cam.elevation, cam.elevation], fov: [cam.fov, cam.fov])
        if !Document.mutated("viewDropsCamera") { e.cam = cam }
        return e
    }

    var json: [String: Any] {
        var o: [String: Any] = ["id": id, "kind": kind, "name": name, "tags": tags, "az": az, "el": el,
                                "w": w ?? 0.5, "dur": dur ?? 5,
                                "target": targetUid.map { ["mode": "part", "uid": $0] } ?? ["mode": "whole"]]
        if let fov { o["fov"] = fov }
        if let dolly { o["dolly"] = dolly } else if let rad { o["rad"] = rad }
        if let aspect { o["aspect"] = aspect }
        if let boom { o["boom"] = boom }
        if let truck { o["truck"] = truck }
        if let dz { o["dz"] = dz }
        if ov { o["ov"] = true }
        if lin { o["lin"] = true }
        if loop { o["loop"] = true }
        if let antic { o["antic"] = antic }
        if let flo { o["flo"] = ["amp": flo.amp, "freq": flo.freq] }
        if let light { o["light"] = light }
        if let exProfile { o["exProfile"] = exProfile }
        if let exLift { o["exLift"] = exLift }
        if let exTurn { o["exTurn"] = exTurn }
        if let exFeel { o["exFeel"] = exFeel }
        if let floor { o["floor"] = floor }
        if let dist, dist != 1 { o["dist"] = dist }
        if let cam { o["cam"] = cam.json }
        if let from { o["from"] = from }
        if lock && !Document.mutated("lockNotSaved") { o["lock"] = true }
        return o
    }
}

/// The exact camera a saved view keeps: eye, target, vertical field of view in degrees, lens shift in frame heights.
struct CameraView: Equatable {
    var pos: SIMD3<Double>, tgt: SIMD3<Double>, fov: Double, shift: SIMD2<Double>

    init(pos: SIMD3<Double>, tgt: SIMD3<Double>, fov: Double) { self.pos = pos; self.tgt = tgt; self.fov = fov; shift = .zero }

    init(_ c: OrbitCamera) { pos = c.position; tgt = c.target; fov = c.fovDegrees; shift = c.shift }

    init?(json o: [String: Any]) {
        guard let p = o["pos"] as? [Double], p.count == 3, let t = o["tgt"] as? [Double], t.count == 3,
              let f = o["fov"] as? Double, f > 0, f < 180 else { return nil }
        pos = SIMD3(p[0], p[1], p[2]); tgt = SIMD3(t[0], t[1], t[2]); fov = f
        let sh = o["shift"] as? [Double] ?? [0, 0]
        shift = sh.count == 2 ? SIMD2(sh[0], sh[1]) : .zero
    }

    var json: [String: Any] { ["pos": [pos.x, pos.y, pos.z], "tgt": [tgt.x, tgt.y, tgt.z], "fov": fov, "shift": [shift.x, shift.y]] }

    func camera(groundY: Double) -> OrbitCamera {
        var c = OrbitCamera(position: pos, target: tgt, fovDegrees: fov, groundY: groundY)
        c.shift = shift
        return c
    }

    /// Degrees above the target, for a reader that plays the view as a plain still.
    var elevation: Double {
        let d = pos - tgt, h = (d.x * d.x + d.z * d.z).squareRoot()
        return atan2(d.y, max(h, 1e-9)) * 180 / .pi
    }
}

/// Axis-aligned bounds: center and per-axis half-extents (rtShotBounds).
struct ShotBounds: Equatable {
    var c: SIMD3<Double>
    var half: SIMD3<Double>
    /// Half the diagonal, at least 0.25 (the web's legacy scalar, read by boom/truck/float).
    var r: Double { max(0.25, simd_length(half)) }
    /// rtShotBounds' fallback when nothing is framable.
    static let fallback = ShotBounds(c: SIMD3(0, 0.5, 0), half: SIMD3(0.6, 0.5, 0.6))

    static func union(_ boxes: [(mn: SIMD3<Double>, mx: SIMD3<Double>)]) -> ShotBounds? {
        guard let f = boxes.first else { return nil }
        var mn = f.mn, mx = f.mx
        for b in boxes.dropFirst() { mn = simd_min(mn, b.mn); mx = simd_max(mx, b.mx) }
        return ShotBounds(c: (mn + mx) / 2, half: (mx - mn) / 2)
    }
}

enum ShotRig {
    static func lerp(_ a: Double, _ b: Double, _ t: Double) -> Double { a + (b - a) * t }

    /// The vertical FOV whose frustum is what the safe box shows: Rendre for Mac's still frames the box exactly
    /// (StillFraming), so a fit solved at the render aspect must use the box's vertical half-angle.
    static func boxFov(viewFov: Double, viewAspect A: Double, renderAspect a: Double) -> Double {
        2 * atan(StillFraming.tanFov(viewTanFov: tan(viewFov * .pi / 360), viewAspect: A, renderAspect: a)) * 180 / .pi
    }

    /// _rtFitDistance: the smallest distance at which every corner of the box (centered on the aim point) sits
    /// inside a frame of vertical FOV `fovDeg` and `aspect`, the camera at azimuth `az` (from +Z toward +X) and
    /// elevation `el`, radians.
    static func fitDistance(_ half: SIMD3<Double>, az: Double, el: Double, fovDeg: Double, aspect: Double) -> Double {
        let dir = SIMD3(cos(el) * sin(az), sin(el), cos(el) * cos(az))
        var right = simd_cross(dir, SIMD3<Double>(0, 1, 0))
        if simd_length(right) < 1e-6 { right = SIMD3(1, 0, 0) }
        right = simd_normalize(right)
        var up = simd_cross(right, dir)
        up = simd_length(up) > 0 ? simd_normalize(up) : up
        let halfW = abs(half.x * right.x) + abs(half.y * right.y) + abs(half.z * right.z)
        let halfH = abs(half.x * up.x) + abs(half.y * up.y) + abs(half.z * up.z)
        let vHalf = fovDeg / 2 * .pi / 180, hHalf = atan(tan(vHalf) * aspect)
        let distV = halfH / max(tan(vHalf), 1e-6), distH = halfW / max(tan(hHalf), 1e-6)
        let tanH = max(tan(vHalf), 1e-6), asp = aspect > 0 ? aspect : 1
        var r = max(distV, distH, 0.05)
        for c in 0 ..< 8 {
            let p = SIMD3(c & 1 != 0 ? half.x : -half.x, c & 2 != 0 ? half.y : -half.y, c & 4 != 0 ? half.z : -half.z)
            let depth = simd_dot(p, dir)
            r = max(r, abs(simd_dot(p, up)) / tanH + depth, abs(simd_dot(p, right)) / (tanH * asp) + depth)
        }
        return max(r, 0.05)
    }

    /// _rtShotExFactor: how far apart the product is at raw time `tRaw` — a still holds the end; out-and-back spends
    /// 68% of the move coming apart and 32% going back, on its own ease, independent of the camera's.
    static func exFactor(_ P: ShotPreset, e: Double, isStill: Bool, tRaw: Double) -> Double {
        if isStill { return 1 }
        guard P.exProfile == "outback" else { return e }
        let u = tRaw, s = u <= 0.68 ? u / 0.68 : max(0, 1 - (u - 0.68) / 0.32)
        return s * s * (3 - 2 * s)
    }

    /// The hold a move rests on its last pose for: 0.5 s (a quarter of a short move at most); a loop never holds.
    static func holdSeconds(_ P: ShotPreset, duration: Double) -> Double {
        P.loop || P.kind == "still" || duration <= 0 ? 0 : min(0.5, duration * 0.25)
    }
    /// Raw time with the hold taken off the end: the move lands at 1 − hold/duration and stays.
    static func held(_ t: Double, _ P: ShotPreset, duration: Double) -> Double {
        let h = holdSeconds(P, duration: duration)
        return h > 0 ? min(1, max(0, t) * duration / (duration - h)) : t
    }

    /// shotEase: weight → a damped-spring remap of t that lands on 1 (and holds there for the last holdSeconds).
    static func ease(_ u0: Double, _ P: ShotPreset, _ w: Double, duration: Double = 0) -> Double {
        let u = min(max(held(u0, P, duration: duration), 0), 1)
        if P.loop { return u }
        var e: Double, e1: Double
        if P.lin { e = u; e1 = 1 }
        else if P.ov {
            let a = lerp(10, 5.2, w), b = lerp(7, 4.2, w)
            func f(_ x: Double) -> Double { 1 - exp(-a * x) * (cos(b * x) + (a / b) * sin(b * x)) }
            e = f(u); e1 = f(1)
        } else {
            let a = lerp(11, 5.8, w)
            func f(_ x: Double) -> Double { 1 - exp(-a * x) * (1 + a * x) }
            e = f(u); e1 = f(1)
        }
        e /= e1
        if let an = P.antic { e -= an * sin(.pi * min(u * 4, 1)) * pow(1 - u, 2) }
        return e
    }

    /// Where a shot starts: the subject's bounds and the camera's azimuth about them (rtShotOrigin).
    /// The camera's lens shift rides the whole move unchanged.
    struct Origin { var bounds: ShotBounds; var az0: Double; var fov0: Double; var envRot0 = 0.0; var shift: SIMD2<Double> = .zero }

    static func origin(camera: OrbitCamera, bounds b: ShotBounds, envRot: Double = 0) -> Origin {
        Origin(bounds: b, az0: atan2(camera.position.x - b.c.x, camera.position.z - b.c.z) * 180 / .pi, fov0: camera.fovDegrees, envRot0: envRot,
               shift: camera.shift)
    }

    /// Light sweep (counterSweep): the dome turns by the camera's own azimuth change, so the relative angle sweeps
    /// at twice the move and a highlight crawls the surface. nil when the shot is not coupled.
    static func envRot(_ P: ShotPreset, t: Double, origin o: Origin, weight: Double, duration: Double, coupled: Bool) -> Double? {
        guard P.light == "counter", coupled else { return nil }
        let d = lerp(P.az[0], P.az[1], ease(t, P, weight, duration: duration)) - P.az[0]
        return ((o.envRot0 + d).truncatingRemainder(dividingBy: 360) + 360).truncatingRemainder(dividingBy: 360)
    }

    /// rtShotEval: the camera at normalized time t. `fitFov` maps the lens FOV to the one the fit is solved at
    /// (boxFov). `floorY` clamps the finished eye height.
    static func eval(_ P: ShotPreset, t: Double, origin o: Origin, dist: Double, weight: Double, duration: Double,
                     aspect: Double, floorY: Double, fitFov: (Double) -> Double) -> OrbitCamera {
        let e = ease(t, P, weight, duration: duration)
        let az = (o.az0 + lerp(P.az[0], P.az[1], e)) * .pi / 180
        let el = lerp(P.el[0], P.el[1], e) * .pi / 180
        var fov = P.fov.map { lerp($0[0], $0[1], e) } ?? o.fov0
        let b = o.bounds
        let fit = fitDistance(b.half, az: az, el: el, fovDeg: fitFov(fov), aspect: aspect)
        let rad = (P.dolly.map { lerp($0[0], $0[1], e) } ?? (P.rad ?? 1.3)) * dist * fit
        if let dz = P.dz, let d = P.dolly {
            let f0 = P.fov?[0] ?? o.fov0
            let d0 = d[0] * dist * fitDistance(b.half, az: az, el: el, fovDeg: fitFov(f0), aspect: aspect)
            let solved = 2 * atan(tan(fov * .pi / 360) * d0 / max(rad, 1e-6)) * 180 / .pi
            fov = lerp(fov, solved, dz)
        }
        let cy = b.c.y + (P.boom.map { lerp($0[0], $0[1], e) * b.r } ?? 0)
        var eye = SIMD3(b.c.x + rad * cos(el) * sin(az), cy + rad * sin(el), b.c.z + rad * cos(el) * cos(az))
        var tgt = SIMD3(b.c.x, cy, b.c.z)
        if let tr = P.truck {
            let s = (e - 0.5) * tr * b.r, d = SIMD3(cos(az), 0, -sin(az)) * s
            eye += d; tgt += d
        }
        if let fl = P.flo {
            let ph = 2 * .pi * fl.freq * duration * t
            eye += SIMD3(fl.amp * b.r * sin(ph), fl.amp * b.r * 0.7 * sin(ph * 1.31 + 1.7), fl.amp * b.r * sin(ph * 0.83 + 3.1))
        }
        if eye.y < floorY { eye.y = floorY }
        return OrbitCamera(position: eye, target: tgt, fovDegrees: fov, groundY: floorY - OrbitCamera.floorEps, shift: o.shift)
    }
}

/// The turntable's spin (the web's turn state, turnFrame and turnStepAt): one full turn about the subject's
/// center at a radius that frames the worst pose around the turn and through Cam Pan's swing.
struct TurntableSpin: Equatable {
    var target: SIMD3<Double>
    var az0: Double
    var el: Double
    var radius: Double
    var fovDegrees: Double
    var groundY: Double
    var ease: Bool
    var camPan: Bool
    /// The camera's lens shift, held through the turn.
    var shift: SIMD2<Double> = .zero
    /// Cam Pan's elevation clipped by the floor somewhere in the turn.
    var floorClip: Bool
    /// The turn's angle, signed (End − Start); a full turn is 2π. Ping-pong goes there and back.
    var sweep = 2 * Double.pi
    var pingPong = false
    static let camPanDeg = 15.0

    /// A seamless loop: back and forth, or a whole number of turns.
    var loops: Bool { Self.loops(sweep: sweep, pingPong: pingPong) }
    static func loops(sweep: Double, pingPong: Bool) -> Bool {
        if pingPong { return true }
        let t = abs(sweep) / (2 * .pi)
        return t >= 0.999 && abs(t - t.rounded()) < 1e-6
    }

    static func floorElMin(targetY: Double, radius: Double, groundY: Double) -> Double {
        asin(max(-1, min(1, (groundY + OrbitCamera.floorEps - targetY) / max(radius, 1e-6))))
    }

    /// turnFrame: starts from where the camera stands; `fitFov` is the box FOV the fit is solved at.
    /// `startDeg`/`endDeg`: nil = the view's own angle / start + 360. `zoom` 1 = the fit distance (or the aim's own);
    /// `aim` keeps a saved target and distance in place of the whole model's centre and fit.
    static func frame(camera: OrbitCamera, bounds b: ShotBounds, aspect: Double, camPan: Bool, ease: Bool, fitFov: Double,
                      startDeg: Double? = nil, endDeg: Double? = nil, zoom: Double = 1,
                      aim: (target: SIMD3<Double>, dist: Double)? = nil, pingPong: Bool = false) -> TurntableSpin {
        let tgt = aim?.target ?? b.c
        let off = camera.position - tgt, d = simd_length(off)
        var el: Double, az0: Double
        if d > 1e-6 { el = asin(max(-1, min(1, off.y / d))); az0 = atan2(off.z, off.x) } else { el = 18 * .pi / 180; az0 = 0 }
        if let s = startDeg { az0 = s * .pi / 180 }
        var sweep = 2 * Double.pi
        if let e = endDeg { sweep = e * .pi / 180 - az0 }
        let pan = camPanDeg * .pi / 180
        let z = max(zoom, 0.05)
        var radius: Double
        if let a = aim { radius = max(a.dist / z, 0.05) }
        else {
            // the worst pose around the turn wins (a whole lap at most); a part turn also samples its end
            let full = abs(sweep) >= 2 * .pi - 1e-9
            let span = full ? (sweep < 0 ? -2 * .pi : 2 * .pi) : sweep
            var r = 0.0
            for i in 0 ..< (full ? 72 : 73) {
                let q = Double(i) / 72
                let az = az0 + q * span, e = el + (camPan ? sin(q * 2 * .pi) * pan : 0)
                r = max(r, ShotRig.fitDistance(b.half, az: .pi / 2 - az, el: e, fovDeg: fitFov, aspect: aspect))
            }
            radius = max(r * 1.12 / z, 0.05)
        }
        let elMin = floorElMin(targetY: tgt.y, radius: radius, groundY: camera.groundY)
        el = max(el, elMin)
        return TurntableSpin(target: tgt, az0: az0, el: el, radius: radius, fovDegrees: camera.fovDegrees, groundY: camera.groundY,
                             ease: ease, camPan: camPan, shift: camera.shift, floorClip: camPan && el - pan < elMin - 1e-4,
                             sweep: sweep, pingPong: pingPong)
    }

    /// turnStepAt: the camera at normalized progress p.
    func camera(at p0: Double) -> OrbitCamera {
        var p = min(max(p0, 0), 1)
        if pingPong { p = p < 0.5 ? 2 * p : 2 - 2 * p }
        var e = p
        if ease { e = e < 0.5 ? 2 * e * e : 1 - pow(-2 * e + 2, 2) / 2 }
        let az = az0 + e * sweep
        let el = max(self.el + (camPan ? sin(e * 2 * .pi) * Self.camPanDeg * .pi / 180 : 0),
                     Self.floorElMin(targetY: target.y, radius: radius, groundY: groundY))
        let ce = cos(el) * radius
        return OrbitCamera(position: target + SIMD3(cos(az) * ce, sin(el) * radius, sin(az) * ce), target: target,
                           fovDegrees: fovDegrees, groundY: groundY, shift: shift)
    }
}
