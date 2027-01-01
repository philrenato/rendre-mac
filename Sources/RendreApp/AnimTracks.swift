import Foundation
import RendreDoc
import RendreScene
import RendreShared
import simd

/// Tracks: channels keyed in scene seconds (frame f of a render is at f / fps), the file's `anim.tracks`. Each channel is
/// a list of keys sorted by time; between two keys a value is the straight line, before the first and after the last it
/// is held. The camera's path can be smooth instead (`cameraEase`, SmoothKeys). A track set carries the camera (position, aim, field of view, roll), the dome (turn, intensity), parts
/// moved as rigid bodies (a turn about an axis through a pivot, then a move), rig lights (colour, intensity) and parts'
/// emission (colour, glow) and parts' material (a medium's density, the base colour). Stage units throughout (the file's `mm.perUnit` says what one is).
struct AnimTracks: Equatable {
    /// One part set's motion: keys [t, degrees, dx, dy, dz].
    struct PartTrack: Equatable {
        var parts: [Int]
        var pivot: SIMD3<Double>
        var axis: SIMD3<Double>
        var keys: [[Double]]
    }
    /// One rig light's colour and intensity: keys [t, r, g, b, intensity].
    struct LightTrack: Equatable { var light: Int; var keys: [[Double]] }
    /// One part's emission: keys [t, r, g, b, strength] written over the part's own material copy.
    struct EmisTrack: Equatable { var part: Int; var keys: [[Double]] }
    /// One part's material: keys [t, densityScale, r, g, b] written over the part's own material copy. densityScale reaches only a
    /// part whose material is a medium (sigmaT = -ln(base) * densityScale); the base colour reaches every part.
    struct MatTrack: Equatable { var part: Int; var keys: [[Double]] }

    /// keys [t, px, py, pz, tx, ty, tz, fov, roll]; roll in degrees.
    var camera: [[Double]] = []
    /// The camera's path through its keys: straight lines, or smooth (the file's `cameraEase: "smooth"`; absent is straight).
    var cameraSmooth = false
    /// keys [t, rot degrees, intensity] (an intensity under 0 leaves the dome's own).
    var env: [[Double]] = []
    var parts: [PartTrack] = []
    var lights: [LightTrack] = []
    var emis: [EmisTrack] = []
    var mats: [MatTrack] = []

    var isEmpty: Bool { camera.isEmpty && env.isEmpty && parts.isEmpty && lights.isEmpty && emis.isEmpty && mats.isEmpty }
    var movesParts: Bool { !parts.isEmpty }

    /// The key lines at `t`: straight between the two around it, held outside them.
    static func sample(_ keys: [[Double]], at t: Double, width: Int) -> [Double]? {
        guard let first = keys.first, first.count >= width else { return nil }
        if t <= first[0] || keys.count == 1 { return Array(first.prefix(width)) }
        guard let last = keys.last, last.count >= width else { return nil }
        if t >= last[0] { return Array(last.prefix(width)) }
        var lo = 0, hi = keys.count - 1
        while hi - lo > 1 { let m = (lo + hi) / 2; if keys[m][0] <= t { lo = m } else { hi = m } }
        let a = keys[lo], b = keys[hi]
        guard a.count >= width, b.count >= width else { return nil }
        let u = (t - a[0]) / max(b[0] - a[0], 1e-9)
        return (0 ..< width).map { a[$0] + (b[$0] - a[$0]) * u }
    }

    /// `loop`: the animation loops, so a smooth path whose first and last keys hold the same camera closes on itself.
    func cameraLine(at t: Double, loop: Bool) -> [Double]? {
        cameraSmooth ? SmoothKeys.sample(camera, at: t, width: 9, loop: loop) : Self.sample(camera, at: t, width: 9)
    }
    func envLine(at t: Double) -> (rot: Double, intensity: Double?)? {
        guard let s = Self.sample(env, at: t, width: 2) else { return nil }
        let i = Self.sample(env, at: t, width: 3).map { $0[2] }
        return (s[1], i.flatMap { $0 >= 0 ? $0 : nil })
    }

    /// A material record with a mat key's values written: the base colour, and a medium's densityScale (a record with no medium keeps none).
    static func material(_ rec: MatRecord, key k: [Double]) -> MatRecord {
        var r = rec
        r.fields["base"] = .array([.number(k[2]), .number(k[3]), .number(k[4])])
        if var md = rec.sub("medium")?.fields { md["densityScale"] = .number(k[1]); r.fields["medium"] = .object(md) }
        return r
    }

    /// Every moved part's transform at `t`: one per part (a part in two tracks takes the last).
    func partTransforms(at t: Double) -> [Int: Explodre.Xf] {
        var out: [Int: Explodre.Xf] = [:]
        for tr in parts {
            guard let s = Self.sample(tr.keys, at: t, width: 5) else { continue }
            let ang = s[1] * Double.pi / 180, d = SIMD3(s[2], s[3], s[4])
            let ax = simd_length(tr.axis) > 1e-12 ? simd_normalize(tr.axis) : nil
            if ang == 0 && simd_length(d) == 0 { continue }
            let x = Explodre.Xf(d: d, ax: ax, ang: ax == nil ? 0 : ang, piv: tr.pivot, g: nil)
            for p in tr.parts { out[p] = x }
        }
        return out
    }

    // MARK: file

    init() {}

    /// A part or light index from a file number: a whole, non-negative value that fits an Int (anything else drops its track).
    private static func index(_ d: Double) -> Int? { d.isFinite && d >= 0 && d < 1e9 ? Int(exactly: d) : nil }

    init?(json o: JSONObject?) {
        guard let o else { return nil }
        func table(_ v: JSON?, _ width: Int) -> [[Double]] {
            let rows: [[Double]] = (v?.array ?? []).compactMap { $0.doubles }
            return rows.filter { $0.count >= width }.sorted { $0[0] < $1[0] }
        }
        func vec(_ v: JSON?) -> SIMD3<Double>? {
            guard let d = v?.doubles, d.count == 3 else { return nil }
            return SIMD3<Double>(d[0], d[1], d[2])
        }
        // a key without its roll (8 numbers) is a camera key with roll 0
        camera = table(o["camera"], 8).map { $0.count == 8 ? $0 + [0] : $0 }
        env = table(o["env"], 2)
        cameraSmooth = o["cameraEase"]?.string == "smooth"
        for p in o["parts"]?.array ?? [] {
            guard let po = p.object, let raw = po["parts"]?.doubles, let piv = vec(po["pivot"]), let ax = vec(po["axis"]) else { continue }
            let ids = raw.compactMap { Self.index($0) }
            guard !ids.isEmpty, ids.count == raw.count else { continue }
            parts.append(PartTrack(parts: ids, pivot: piv, axis: ax, keys: table(po["keys"], 5)))
        }
        for p in o["lights"]?.array ?? [] {
            guard let po = p.object, let i = po["light"]?.double.flatMap(Self.index) else { continue }
            lights.append(LightTrack(light: i, keys: table(po["keys"], 5)))
        }
        for p in o["emis"]?.array ?? [] {
            guard let po = p.object, let i = po["part"]?.double.flatMap(Self.index) else { continue }
            emis.append(EmisTrack(part: i, keys: table(po["keys"], 5)))
        }
        for p in o["mats"]?.array ?? [] {
            guard let po = p.object, let i = po["part"]?.double.flatMap(Self.index) else { continue }
            mats.append(MatTrack(part: i, keys: table(po["keys"], 5)))
        }
        if isEmpty { return nil }
    }

    var json: JSONObject {
        func table(_ k: [[Double]]) -> JSON { .array(k.map { .array($0.map { .num($0) }) }) }
        func vec(_ v: SIMD3<Double>) -> JSON { .array([.num(v.x), .num(v.y), .num(v.z)]) }
        var o = JSONObject()
        if !camera.isEmpty { o["camera"] = table(camera) }
        if cameraSmooth && !camera.isEmpty { o["cameraEase"] = .string("smooth") }
        if !env.isEmpty { o["env"] = table(env) }
        if !parts.isEmpty {
            o["parts"] = .array(parts.map { p in
                var r = JSONObject()
                r["parts"] = .array(p.parts.map { .num(Double($0)) }); r["pivot"] = vec(p.pivot); r["axis"] = vec(p.axis); r["keys"] = table(p.keys)
                return .object(r)
            })
        }
        if !lights.isEmpty { o["lights"] = .array(lights.map { l in var r = JSONObject(); r["light"] = .num(Double(l.light)); r["keys"] = table(l.keys); return .object(r) }) }
        if !emis.isEmpty { o["emis"] = .array(emis.map { e in var r = JSONObject(); r["part"] = .num(Double(e.part)); r["keys"] = table(e.keys); return .object(r) }) }
        if !mats.isEmpty { o["mats"] = .array(mats.map { e in var r = JSONObject(); r["part"] = .num(Double(e.part)); r["keys"] = table(e.keys); return .object(r) }) }
        return o
    }
}
