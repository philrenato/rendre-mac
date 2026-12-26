// The Light Rig: analytic disk lights placed around the subject, traced into one accumulation layer each
// (accumLights) and mixed by color × intensity in the present pass (lightMix). Records, defaults and packing as
// rendre.html writes them: rt.lights entries, rtUploadLights (the uniform block's lights array), rtUploadLightMix,
// rtFillUniforms' lightK and rtLightsFit.
import Foundation
import simd
import RendreDoc

/// A light's gobo (rt.lights[i].breakup). Keys the record carries beyond these ride along in `raw`.
public struct LightBreakup: Equatable, Sendable {
    public var on = false
    public var kind = "blinds"
    public var scaleU = 9.0, scaleV = 9.0
    /// Radians.
    public var rot = 0.0
    public var contrast = 1.0, softness = 0.25
    /// Per second of film time (folded into the uniform at upload: rtUploadLights(t)).
    public var driftU = 0.0, driftV = 0.0, spin = 0.0
    public var seed = 0.0
    public var proj = "cookie"
    /// _scaleTouched: the user set the scale; a shape change keeps it.
    public var scaleTouched = false
    public var raw = JSONObject()

    public init() {}

    /// RT_BREAKUP_KIND: the kernel's numeric sentinel per shape (0 = off).
    public static let kinds: [(id: String, title: String, code: Double)] = [
        ("blinds", "Blinds", 1), ("foliage", "Foliage", 2), ("caustics", "Caustics", 3), ("water", "Water", 7),
        ("window", "Window", 4), ("clouds", "Clouds", 5), ("iris", "Iris", 6),
    ]
    /// RT_BREAKUP_DEFAULT_SCALE.
    public static let defaultScale: [String: Double] = ["blinds": 9, "foliage": 7, "caustics": 6, "window": 8, "clouds": 5, "iris": 5, "water": 4]
    public static func code(_ kind: String) -> Double { kinds.first { $0.id == kind }?.code ?? 0 }

    public init(json o: JSONObject) {
        raw = o
        on = o["on"]?.bool ?? false
        kind = o["kind"]?.string ?? "blinds"
        scaleU = o["scaleU"]?.double ?? 1; scaleV = o["scaleV"]?.double ?? 1
        rot = o["rot"]?.double ?? 0; contrast = o["contrast"]?.double ?? 1; softness = o["softness"]?.double ?? 0.25
        driftU = o["driftU"]?.double ?? 0; driftV = o["driftV"]?.double ?? 0; spin = o["spin"]?.double ?? 0
        seed = o["seed"]?.double ?? 0
        proj = o["proj"]?.string ?? "cookie"
        scaleTouched = o["_scaleTouched"]?.bool ?? false
    }

    public var json: JSONObject {
        var o = raw
        o["on"] = .bool(on); o["kind"] = .string(kind)
        o["scaleU"] = .num(scaleU); o["scaleV"] = .num(scaleV); o["rot"] = .num(rot)
        o["contrast"] = .num(contrast); o["softness"] = .num(softness)
        o["driftU"] = .num(driftU); o["driftV"] = .num(driftV); o["spin"] = .num(spin)
        o["seed"] = .num(seed); o["proj"] = .string(proj)
        if scaleTouched { o["_scaleTouched"] = .bool(true) }
        return o
    }

    public var moves: Bool { driftU != 0 || driftV != 0 || spin != 0 }
}

/// One rig light (rt.lights[i]): spherical placement around the subject's bounds (degrees; dist and radius in bounds
/// radii), color and intensity (applied in the present pass only), on/off, an optional breakup.
public struct SceneLight: Equatable, Sendable {
    public var on = true
    public var az = 0.0, el = 30.0, dist = 2.4, radius = 0.5
    public var color: [Double] = [1, 1, 1]
    public var intensity = 1.5
    public var breakup: LightBreakup?
    /// The uid of the part the disk is turned toward (the file's `aim: {mode: "part", uid}`); nil, and no key, the subject.
    public var aim: String?
    /// The record as read, so keys this edition does not model (audioReact, …) are written back.
    public var raw = JSONObject()
    /// An emitter light (EmitterLights): a glowing part's fitted face. Not a record of the file; nil for every rig light.
    public var emit: EmitFace?

    public init() {}

    public init(az: Double, el: Double, dist: Double, radius: Double, color: [Double], intensity: Double) {
        self.az = az; self.el = el; self.dist = dist; self.radius = radius; self.color = color; self.intensity = intensity
    }

    public init(json o: JSONObject) {
        raw = o
        on = o["on"]?.bool != false
        az = o["az"]?.double ?? 0; el = o["el"]?.double ?? 30; dist = o["dist"]?.double ?? 2.4; radius = o["radius"]?.double ?? 0.5
        if let c = o["color"]?.doubles, c.count >= 3 { color = Array(c.prefix(3)) }
        intensity = o["intensity"]?.double ?? 0
        if let b = o["breakup"]?.object { breakup = LightBreakup(json: b) }
        // another mode's record stays in `raw`, unread
        if let a = o["aim"]?.object, a["mode"]?.string == "part", let u = a["uid"]?.string { aim = u; raw["aim"] = nil }
    }

    /// rtLightApplyPreset / rtLightAdd's record order: on, az, el, dist, radius, color, intensity, then breakup.
    public var json: JSONObject {
        var o = raw
        o["on"] = .bool(on); o["az"] = .num(az); o["el"] = .num(el); o["dist"] = .num(dist); o["radius"] = .num(radius)
        o["color"] = .array(color.map { .num($0) }); o["intensity"] = .num(intensity)
        if let b = breakup { o["breakup"] = .object(b.json) }
        if let u = aim { var a = JSONObject(); a["mode"] = .string("part"); a["uid"] = .string(u); o["aim"] = .object(a) }
        return o
    }

    /// Points the disk at the part `uid`; nil, at the subject again.
    public mutating func aim(at uid: String?) { aim = uid; raw["aim"] = nil }

    var breakupActive: Bool { breakup.map { $0.on && !$0.kind.isEmpty && $0.kind != "none" } ?? false }
}

public enum LightRig {
    /// RT_LIGHT_SCALE: a unit intensity's radiance in the mix (presets author 0.05–3.2).
    public static let lightScale = 200.0
    /// The kernel samples and the present pass composites at most this many (u.lights and u.lights2 hold 8 each, lightAcc 16).
    public static let kernelMax = 16
    /// rtLightAdd's cap: + Add light stops here.
    public static let addMax = 16
    /// rtLightAdd's new light.
    public static var added: SceneLight { SceneLight(az: 0, el: 30, dist: 2.4, radius: 0.5, color: [1, 1, 1], intensity: 1.5) }
    /// The environment intensity rtLightAdd sets when it places the first light of a rig.
    public static let firstAddEnvDim = 0.3

    public static func lights(_ j: JSON?) -> [SceneLight] { (j?.array ?? []).compactMap { $0.object.map(SceneLight.init(json:)) } }
    public static func json(_ ls: [SceneLight]) -> JSON? { ls.isEmpty ? nil : .array(ls.map { .object($0.json) }) }

    /// V8's Math.hypot: the largest magnitude scales a compensated sum of squares.
    public static func hypot(_ v: [Double]) -> Double {
        var mx = 0.0
        for x in v { if x.isInfinite { return .infinity }; mx = max(mx, abs(x)) }
        if mx == 0 { return 0 }
        var sum = 0.0, comp = 0.0
        for x in v {
            let n = abs(x) / mx, s = n * n - comp, p = sum + s
            comp = (p - sum) - s; sum = p
        }
        return sum.squareRoot() * mx
    }

    /// rtShotBounds({mode:'whole'}): the box over visible imports that are not excluded from framing (nor named
    /// "Soil"); c its center, r half its diagonal (the rig places and sizes its lights in it, so it follows the model's size).
    public struct Bounds: Equatable, Sendable {
        public var c: SIMD3<Double>
        public var r: Double
        public init(c: SIMD3<Double>, r: Double) { self.c = c; self.r = r }
        public init(mn: SIMD3<Double>, mx: SIMD3<Double>) {
            c = SIMD3((mn.x + mx.x) / 2, (mn.y + mx.y) / 2, (mn.z + mx.z) / 2)
            r = max(1e-3, 0.5 * LightRig.hypot([mx.x - mn.x, mx.y - mn.y, mx.z - mn.z]))
        }
        public static let fallback = Bounds(mn: SIMD3(-0.6, 0, -0.6), mx: SIMD3(0.6, 1, 0.6))
        /// rtCoveMin: the cove's smallest radius, a fixed multiple of the product's bounding radius (the torch, r 0.8186,
        /// keeps 40), so the sweep and the patterns lights throw on it hold at any size (u.stage.x).
        public var coveMin: Double { 40 / 0.8186 * r }

        public static func union(_ boxes: [(mn: SIMD3<Double>, mx: SIMD3<Double>)]) -> Bounds {
            guard let f = boxes.first else { return .fallback }
            var mn = f.mn, mx = f.mx
            for b in boxes.dropFirst() { mn = simd_min(mn, b.mn); mx = simd_max(mx, b.mx) }
            return Bounds(mn: mn, mx: mx)
        }

        public static func of(_ doc: RendreDocument) -> Bounds {
            var boxes: [(mn: SIMD3<Double>, mx: SIMD3<Double>)] = []
            for p in doc.parts where p.src == "import" && p.visible && !p.excludeFromFraming && p.name != "Soil" {
                guard let v = p.mesh?.positions.values, v.count >= 3 else { continue }
                var mn = SIMD3<Double>(repeating: .infinity), mx = SIMD3<Double>(repeating: -.infinity)
                var i = 0
                while i + 2 < v.count { let q = SIMD3(Double(v[i]), Double(v[i + 1]), Double(v[i + 2])); mn = simd_min(mn, q); mx = simd_max(mx, q); i += 3 }
                boxes.append((mn, mx))
            }
            return union(boxes)
        }
    }

    /// rtLightWorldPos.
    public static func worldPos(_ l: SceneLight, _ b: Bounds) -> SIMD3<Double> {
        let az = l.az * Double.pi / 180, el = l.el * Double.pi / 180, d = l.dist * b.r
        let dir = SIMD3(cos(el) * sin(az), sin(el), cos(el) * cos(az))
        return SIMD3(b.c.x + dir.x * d, b.c.y + dir.y * d, b.c.z + dir.z * d)
    }

    /// The disk's radius in scene units: the smallest scales with a model under 0.25 across.
    public static func diskRadius(_ l: SceneLight, _ b: Bounds) -> Double { max(0.02 * min(1, b.r / 0.25), l.radius * b.r) }

    /// Where the light shines (rtLightGeom's pos): with a floor at `floorY`, a disk that would reach below it is lifted
    /// until its rim clears it by 5% of the bounds' radius.
    public static func shownPos(_ l: SceneLight, _ b: Bounds, floorY: Double?) -> SIMD3<Double> {
        var pos = worldPos(l, b)
        let rad = diskRadius(l, b)
        if let fy = floorY, pos.y - rad < fy + 0.05 * b.r { pos.y = fy + 0.05 * b.r + rad }
        return pos
    }

    /// rtLightSetWorldPos: the az, el and dist that put the light at `p` (its radius untouched).
    public static func setWorldPos(_ l: inout SceneLight, _ p: SIMD3<Double>, _ b: Bounds) {
        let v = p - b.c, d = max(simd_length(v), 1e-6), u = v / d
        l.dist = max(0.05, d / (b.r == 0 ? 1 : b.r))
        l.el = asin(max(-1, min(1, u.y))) * 180 / .pi
        l.az = atan2(u.x, u.z) * 180 / .pi
    }

    /// The environment a file's lights are seen against when it states none.
    public static let importEnvDim = 0.25
    /// A file's lights as the rig, each by what it gives at the model's center: E = candela / distance², or a sun's lux; a
    /// rig disk gives intensity · lightScale · π(radius/dist)². Lights that all state their size come back as they were;
    /// any other file's units are its app's own, so they are scaled together until they add up to a studio rig. The
    /// brightest are kept when there are more than the rig holds, and lights that give nothing are no rig. `mm`: millimeters per stage unit.
    public static func imported(_ ls: [ImportedLight], _ b: Bounds, mm: Double) -> [SceneLight] {
        guard !ls.isEmpty else { return [] }
        let m = mm / 1000, exact = ls.allSatisfy { $0.radius > 0 }
        var rig = ls.map { s -> (l: SceneLight, e: Double, lum: Double, r: Double) in
            let p = s.sun ? b.c - s.dir * (3 * b.r) : s.pos
            let d = max(0.05 * b.r, simd_length(p - b.c)) * m
            var l = SceneLight(az: 0, el: 30, dist: 2.4, radius: 0.5, color: s.color, intensity: 0)
            l.on = !s.off
            setWorldPos(&l, p, b)
            return (l, s.sun ? s.power : s.power / (d * d), s.color.max() ?? 1, s.radius / b.r)
        }
        if rig.count > addMax {
            let best = rig.indices.sorted { a, b in
                let x = rig[a].e * rig[a].lum, y = rig[b].e * rig[b].lum
                return x == y ? a < b : x > y
            }.prefix(addMax).sorted()
            rig = best.map { rig[$0] }
        }
        let sum = rig.reduce(0) { $0 + $1.e * $1.lum }, k = exact || !(sum > 0) ? 1 : 12 / sum
        guard exact || sum > 0 else { return [] }
        return rig.map { x in
            var l = x.l
            if exact { l.radius = x.r } else { l.dist = min(6, max(1, l.dist)); l.radius = 0.1 * l.dist }
            let q = l.radius / l.dist
            l.intensity = x.e * k / (lightScale * .pi * q * q)
            return l
        }
    }

    /// The mirror direction of a view ray `d` about a unit normal `n` (rtHighlightReflect): where a light must lie, seen
    /// from the surface, for its specular highlight to show along `d`.
    public static func reflect(_ d: SIMD3<Double>, _ n: SIMD3<Double>) -> SIMD3<Double> {
        simd_normalize(d - 2 * simd_dot(d, n) * n)
    }

    /// rtHighlightPlace: the light moved along the ray from the clicked point `p` in direction `r` to where that ray leaves
    /// the sphere it sits on now (its distance from the bounds' center kept); a point outside that sphere keeps the
    /// light's distance from the point instead. Radius, color and intensity are untouched.
    public static func placeHighlight(_ l: inout SceneLight, at p: SIMD3<Double>, toward r: SIMD3<Double>, _ b: Bounds) {
        let D = l.dist * b.r, v = p - b.c
        let h = simd_dot(v, r), c0 = simd_dot(v, v) - D * D, disc = h * h - c0
        var s = disc >= 0 ? -h + disc.squareRoot() : -1
        if !(s > 1e-6) { s = D }
        setWorldPos(&l, p + r * s, b)
    }

    /// Where the disk at `pos` is turned to: its aimed part's center (`aims`, by uid), else the subject's. A part no
    /// longer in the scene reads as the subject, and so does one sitting on the light, which gives no direction.
    public static func target(_ l: SceneLight, from pos: SIMD3<Double>, _ b: Bounds, aims: [String: SIMD3<Double>]) -> SIMD3<Double> {
        guard let at = l.aim.flatMap({ aims[$0] }), simd_length(at - pos) >= 1e-6 * b.r else { return b.c }
        return at
    }

    /// The centers of the parts `lights` aim at, as `doc` holds them.
    public static func aimPoints(_ lights: [SceneLight], _ doc: RendreDocument) -> [String: SIMD3<Double>] {
        let wanted = Set(lights.compactMap(\.aim))
        var out: [String: SIMD3<Double>] = [:]
        guard !wanted.isEmpty else { return out }
        for p in doc.parts where p.src == "import" {
            guard let u = p.raw["uid"].flatMap({ $0.string ?? $0.int(in: Int.min ... Int.max).map { String($0) } }), wanted.contains(u),
                  let v = p.mesh?.positions.values, v.count >= 9 else { continue }
            var mn = SIMD3<Double>(repeating: .infinity), mx = SIMD3<Double>(repeating: -.infinity)
            for i in stride(from: 0, to: v.count - 2, by: 3) { let q = SIMD3(Double(v[i]), Double(v[i + 1]), Double(v[i + 2])); mn = simd_min(mn, q); mx = simd_max(mx, q) }
            out[u] = (mn + mx) / 2
        }
        return out
    }

    /// rtUploadLights(t): 8 lights × 4 vec4 (pos+radius, normal+kind, scaleU/scaleV/rot/contrast, softness/phaseU/
    /// phaseV/seed), the U floats 48…175. `t` is film seconds; drift and spin are folded in here, never in the kernel.
    /// A disk under the floor lights nothing and shows through it as a hot patch, so it is placed at shownPos.
    public static func uniformBlock(_ lights: [SceneLight], bounds b: Bounds, time t: Double = 0, floorY: Double? = nil,
                                    aims: [String: SIMD3<Double>] = [:]) -> [Float] {
        var f = [Float](repeating: 0, count: kernelMax * 16)
        for i in 0 ..< min(lights.count, kernelMax) {
            let l = lights[i], o = i * 16
            if let e = l.emit {
                f[o] = e.pos.x; f[o + 1] = e.pos.y; f[o + 2] = e.pos.z; f[o + 3] = e.radius
                f[o + 4] = e.nrm.x; f[o + 5] = e.nrm.y; f[o + 6] = e.nrm.z; f[o + 7] = -1
                f[o + 8] = e.t.x; f[o + 9] = e.t.y; f[o + 10] = e.t.z; f[o + 11] = e.hu
                f[o + 12] = e.hv; f[o + 13] = Float(e.part); f[o + 14] = e.rect ? 1 : 0; f[o + 15] = 0
                continue
            }
            let pos = shownPos(l, b, floorY: floorY), rad = diskRadius(l, b)
            let at = target(l, from: pos, b, aims: aims)
            let n = SIMD3(at.x - pos.x, at.y - pos.y, at.z - pos.z)
            var nl = hypot([n.x, n.y, n.z]); if nl == 0 { nl = 1 }
            let bu = l.breakup
            f[o] = Float(pos.x); f[o + 1] = Float(pos.y); f[o + 2] = Float(pos.z); f[o + 3] = Float(rad)
            f[o + 4] = Float(n.x / nl); f[o + 5] = Float(n.y / nl); f[o + 6] = Float(n.z / nl)
            f[o + 7] = l.breakupActive ? Float(LightBreakup.code(bu!.kind)) : 0
            f[o + 8] = Float(bu?.scaleU ?? 1); f[o + 9] = Float(bu?.scaleV ?? 1)
            f[o + 10] = Float((bu?.rot ?? 0) + (bu?.spin ?? 0) * t); f[o + 11] = Float(bu?.contrast ?? 1)
            f[o + 12] = Float(bu?.softness ?? 0.25); f[o + 13] = Float((bu?.driftU ?? 0) * t); f[o + 14] = Float((bu?.driftV ?? 0) * t)
            f[o + 15] = Float(bu?.seed ?? 0)
        }
        return f
    }

    /// rtFillUniforms' lightK (U floats 180…187): luminance(color) × intensity × RT_LIGHT_SCALE, 0 when off — the
    /// light's weight in a white floor's lit share.
    public static func lightK(_ lights: [SceneLight]) -> [Float] {
        (0 ..< kernelMax).map { i in
            guard i < lights.count, lights[i].on else { return 0 }
            let c = lights[i].color
            return Float((0.2126 * c[0] + 0.7152 * c[1] + 0.0722 * c[2]) * lights[i].intensity * lightScale)
        }
    }

    /// rtUploadLightMix: color × intensity × RT_LIGHT_SCALE per light (rgb, 0), 0 when off; at least one vec4.
    /// With `envelope` (a track's loudness at this frame's time) an audio-reactive light's intensity follows it.
    public static func mix(_ lights: [SceneLight], envelope: Double? = nil) -> [Float] {
        var f = [Float](repeating: 0, count: max(lights.count, 1) * 4)
        for (i, l) in lights.enumerated() {
            var intensity = l.intensity
            if let e = envelope, l.audioReact.on { let s = l.audioReact.strength; intensity *= (1 - s) + s * e }
            let k = l.on ? intensity * lightScale : 0
            f[i * 4] = Float(l.color[0] * k); f[i * 4 + 1] = Float(l.color[1] * k); f[i * 4 + 2] = Float(l.color[2] * k)
        }
        return f
    }

    /// rtLightsFit: how many lights' w·h·16 B layers fit under `limit` bytes (the web passes one binding's
    /// maxStorageBufferBindingSize; at least one light is always kept).
    public static func fit(width w: Int, height h: Int, count n: Int, limit: Int) -> Int {
        var want = max(n, 1)
        while want > 1 && w * h * want * 16 > limit { want -= 1 }
        return min(n, want)
    }

    /// Writes the rig's words into a uniform block: lights (48…175 and 192…319), numLights (43), lightK (180…187 and 320…327),
    /// stage.z (190) the emitter lights in the rig.
    public static func write(_ lights: [SceneLight], active: Int, bounds b: Bounds, time t: Double = 0, aims: [String: SIMD3<Double>] = [:],
                             into u: inout [UInt32]) {
        let floorY: Double? = u[32] != UInt32.max ? Double(Float(bitPattern: u[23])) : nil
        let block = uniformBlock(lights, bounds: b, time: t, floorY: floorY, aims: aims)
        for i in 0 ..< 128 { u[48 + i] = block[i].bitPattern }
        for i in 0 ..< 128 { u[192 + i] = block[128 + i].bitPattern }
        u[43] = Float(active).bitPattern
        let k = lightK(lights)
        for i in 0 ..< kernelMax { u[i < 8 ? 180 + i : 320 + (i - 8)] = k[i].bitPattern }
        u[188] = Float(b.coveMin).bitPattern
        u[190] = Float(min(lights.prefix(kernelMax).filter { $0.emit != nil }.count, active)).bitPattern
    }
}

/// A track's loudness over time (rt.audioBake): decoded once into an RMS envelope, 20 buckets a second, normalized to
/// its own peak so a quiet track still pulses full range. A light with audioReact on scales its intensity by
/// (1 − strength) + strength · envelope(t), wherever time drives the stage (Film, Batch films, Turntable).
public struct AudioBake: Equatable, Sendable {
    public var name: String
    public var envelope: [Float]
    public var bucketsPerSec: Double
    public var duration: Double

    public init(name: String, envelope: [Float], bucketsPerSec: Double, duration: Double) {
        self.name = name; self.envelope = envelope; self.bucketsPerSec = bucketsPerSec; self.duration = duration
    }

    /// rtDecodeAudioBake's analysis of mono samples at `rate` Hz.
    public init(name: String, mono: [Float], rate: Double) {
        let duration = rate > 0 ? Double(mono.count) / rate : 0, per = 20.0
        let n = max(1, min(4000, Int((duration * per).rounded())))
        let spb = max(1, mono.count / n)
        var env = [Float](repeating: 0, count: n)
        for b in 0 ..< n {
            let s0 = b * spb, s1 = min(mono.count, s0 + spb)
            var sum = 0.0
            if s0 < s1 { for i in s0 ..< s1 { sum += Double(mono[i]) * Double(mono[i]) } }
            env[b] = Float((sum / Double(max(1, s1 - s0))).squareRoot())
        }
        let peak = env.max() ?? 0
        if peak > 1e-6 { for b in 0 ..< n { env[b] = min(1, env[b] / peak) } }
        // past 200 s the 4000 buckets each hold more than 1/20 s: the rate is the buckets over the track
        self.init(name: name, envelope: env, bucketsPerSec: duration > 0 ? Double(n) / duration : per, duration: duration)
    }

    public init?(json: JSON?) {
        guard let o = json?.object, let e = o["envelope"]?.doubles, !e.isEmpty else { return nil }
        let duration = max(0, o["duration"]?.double ?? 0)
        var per = max(1e-3, o["bucketsPerSec"]?.double ?? 20)
        // a bake that names more buckets than it holds (the web's past 200 s) is read across its whole track
        if duration > 0, Double(e.count) < duration * per - 1 { per = Double(e.count) / duration }
        self.init(name: o["name"]?.string ?? "track", envelope: e.map { Float(max(0, min(1, $0.isFinite ? $0 : 0))) },
                  bucketsPerSec: per, duration: duration)
    }

    public var json: JSON {
        var o = JSONObject()
        o["name"] = .string(name); o["envelope"] = .array(envelope.map { .num(Double($0)) })
        o["bucketsPerSec"] = .num(bucketsPerSec); o["duration"] = .num(duration)
        return .object(o)
    }

    /// _rtAudioEnvAt: the envelope at `t` seconds, looped over the track, linear between buckets.
    public func at(_ t: Double) -> Double {
        guard !envelope.isEmpty else { return 0 }
        let tt = duration > 0 ? (t.truncatingRemainder(dividingBy: duration) + duration).truncatingRemainder(dividingBy: duration) : 0
        let f = tt * bucketsPerSec, i0 = (Int(clamping: f.rounded(.down), in: 0 ... Int.max) ?? 0) % envelope.count, i1 = (i0 + 1) % envelope.count, fr = f - f.rounded(.down)
        return Double(envelope[i0]) * (1 - fr) + Double(envelope[i1]) * fr
    }
}

extension SceneLight {
    /// rt.lights[i].audioReact: {on, strength}, kept in the record.
    public var audioReact: (on: Bool, strength: Double) {
        get { let o = raw["audioReact"]?.object; return (o?["on"]?.bool ?? false, o?["strength"]?.double ?? 1) }
        set { var o = JSONObject(); o["on"] = .bool(newValue.on); o["strength"] = .num(newValue.strength); raw["audioReact"] = .object(o) }
    }
}
