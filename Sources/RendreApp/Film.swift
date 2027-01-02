import Foundation
import RendreDoc
import RendreScene
import RendreShared
import simd

/// The Film dialog's picks (rt.film): duration (keys spread evenly across it), frame rate, frame size as the long
/// edge, aspect, samples per frame. animateBreakup rides the file for the Light Rig's Breakup.
struct FilmSettings: Equatable {
    var duration = 8.0
    var fps = 24
    var longEdge = 1280
    var aspect = StillSettings.savedAspect
    var samples = 64
    var animateBreakup = false
    /// A seamless loop (a looping shot baked alone): the last key equals the first, and the frames are 0…N−1 of N, so
    /// the first pose is never shown twice.
    var loop = false
    /// Each frame cleaned with OIDN as a still is, on whichever computer renders it.
    var denoise = false
    /// Motion blur: the shutter as a part of a frame's time, 0 (off) to 1. The file's `blur`; absent is off.
    var blur = 0.0

    static let durationRange = 2.0 ... 240.0
    static let rates: [(fps: Int, tip: String)] = [(12, "animatic"), (24, "cinematic"), (30, "broadcast"), (60, "smooth")]
    static let sizes = TurntableSettings.sizes
    static let aspects: [(value: Double, label: String, tip: String)] = [
        (1.7778, "16:9", "landscape · YouTube"), (0.5625, "9:16", "vertical · Reels / TikTok / Stories"), (1, "1:1", "square · in-feed"),
        (0.8, "4:5", "portrait · Instagram / Amazon"),
    ]
    /// The stills' quality words (Draft · Studio · Final), one vocabulary for every sample count.
    static let sampleCounts: [(n: Int, tip: String)] = [(64, "Preview · fastest"), (256, "Draft quality"), (512, "Studio quality"),
                                                        (1024, "Final quality"), (2048, "Past Final · slow")]
    /// ▶ Preview's samples per frame (rt.film.prevSpp) and the most it waits for them.
    static let previewSamples = 4, previewSeconds = 1.1

    static func shutter(_ v: Double?) -> Double { v.map { $0.isFinite ? min(1, max(0, $0)) : 0 } ?? 0 }

    var size: (w: Int, h: Int) { StillSettings.dims(longEdge, aspect) }
    /// Frames in the clip: round(dur × fps), at least 2, at most 12000 (rtFilmRenderVideo's cap).
    var frames: Int { min(12000, max(2, Int((duration * Double(fps)).rounded()))) }

    /// rendreSerializeFile's `film`.
    var record: JSONObject {
        var o = JSONObject()
        o["dur"] = .num(duration); o["fps"] = .num(Double(fps)); o["W"] = .num(Double(longEdge)); o["SPP"] = .num(Double(samples))
        o["aspect"] = .num(aspect); o["animateBreakup"] = .bool(animateBreakup)
        if loop { o["loop"] = .bool(true) }
        if denoise && !Document.mutated("denoiseNotSaved") { o["denoise"] = .bool(true) }
        if blur > 0 && !Document.mutated("blurNotSaved") { o["blur"] = .num(blur) }
        return o
    }

    /// _rtFilmApply: a value matching no pill is kept (and lights nothing); duration clamps to 2–240.
    mutating func apply(_ o: JSONObject) {
        if let d = o["dur"]?.double, d > 0 { duration = min(240, max(2, d.rounded())) }
        if let f = o["fps"]?.double, f > 0 { fps = Int(clamping: f.rounded(), in: 1 ... 240) ?? fps }
        if let w = o["W"]?.double, w > 0 { longEdge = Int(clamping: w.rounded(), in: 1 ... StillSettings.maxLongEdge) ?? longEdge }
        if let s = o["SPP"]?.double, s > 0 { samples = Int(clamping: s.rounded(), in: 1 ... 1 << 20) ?? samples }
        if let a = o["aspect"]?.double, a > 0 { aspect = a }
        animateBreakup = o["animateBreakup"]?.bool ?? false
        loop = o["loop"]?.bool ?? false
        denoise = o["denoise"]?.bool ?? false
        blur = Self.shutter(o["blur"]?.double)
    }
}

/// A key's own outgoing segment easing (k.easeMode): the span from this key to the next.
enum FilmEase: String, CaseIterable {
    case ease, linear, easeIn, easeOut
    /// _rtEaseCurve.
    func curve(_ t: Double) -> Double {
        switch self {
        case .linear: t
        case .easeIn: t * t
        case .easeOut: t * (2 - t)
        case .ease: t * t * (3 - 2 * t)
        }
    }
    /// The chip's label; a click cycles ease → linear → ease in → ease out.
    var glyph: String { ["∿ ease", "→ linear", "↗ ease in", "↘ ease out"][Self.allCases.firstIndex(of: self)!] }
    var next: FilmEase { Self.allCases[(Self.allCases.firstIndex(of: self)! + 1) % Self.allCases.count] }
}

/// One Film key (a kf.keys entry): the look captured (rtFilmSnap) and its outgoing ease. `raw` holds the key's
/// other fields as a file carried them (the web modeler's serialize() state), written back unchanged.
struct FilmKey {
    var look: BatchSnapshot
    var ease: FilmEase = .ease
    var raw = JSONObject()
}

/// The keys' timeline: where p falls between them and the look in between (rtFilmRendreAt, rtFilmApplyRendre).
enum FilmTrack {
    /// The two keys around p and the raw fraction between them: keys sit at i/(N−1); at or past either end the
    /// end key alone (its discrete state must be reachable on the last frame).
    static func segment(count n: Int, at p: Double) -> (a: Int, b: Int, t: Double)? {
        guard n > 0 else { return nil }
        if n == 1 { return (0, 0, 0) }
        if p <= 0 { return (0, 0, 0) }
        if p >= 1 { return (n - 1, n - 1, 0) }
        for i in 1 ..< n {
            let f = Double(i) / Double(n - 1)
            if p <= f {
                let f0 = Double(i - 1) / Double(n - 1)
                return (i - 1, i, (p - f0) / max(f - f0, 1e-9))
            }
        }
        return (n - 1, n - 1, 0)
    }

    static func lerp(_ a: Double, _ b: Double, _ t: Double) -> Double { a + (b - a) * t }

    /// The look at p. Continuous channels lerp on the segment's eased t: camera position, aim and FOV (the eye held
    /// at the floor), the dome's rotation the short way round, its intensity and height. Discrete ones hold the
    /// segment's first key: the studio, flat/surround, each part's swatch. A part's edited copy blends field by
    /// field (prefs.filmInterpolateParts, on by default on the web).
    static func look(_ keys: [FilmKey], at p: Double, floorY: Double) -> BatchSnapshot? {
        guard let s = segment(count: keys.count, at: p) else { return nil }
        let A = keys[s.a].look, B = keys[s.b].look
        let t = keys[s.a].ease.curve(s.t)
        var out = A
        let ca = A.camera, cb = B.camera
        var cam = ca
        cam.position = ca.position + (cb.position - ca.position) * t
        cam.target = ca.target + (cb.target - ca.target) * t
        cam.fovDegrees = lerp(ca.fovDegrees, cb.fovDegrees, t)
        if ca.shift != cb.shift { cam.shift = ca.shift + (cb.shift - ca.shift) * t }
        if cam.position.y < floorY { cam.position.y = floorY }
        out.camera = cam
        var dr = B.env.rot - A.env.rot
        if dr > 180 { dr -= 360 }
        if dr < -180 { dr += 360 }
        out.env.rot = (A.env.rot + dr * t + 360).truncatingRemainder(dividingBy: 360)
        out.env.intensity = lerp(A.env.intensity, B.env.intensity, t)
        out.env.height = lerp(A.env.height, B.env.height, t)
        if A.ex != nil || B.ex != nil {
            let a = A.ex ?? ExplodreSnap(spread: 0, lift: 0, turn: 0), b = B.ex ?? ExplodreSnap(spread: 0, lift: 0, turn: 0)
            out.ex = ExplodreSnap(spread: lerp(a.spread, b.spread, t), lift: lerp(a.lift, b.lift, t), turn: lerp(a.turn, b.turn, t))
        }
        if let a = A.exposure, let b = B.exposure { out.exposure = lerp(a, b, t) }
        out.style = ImageStyle.lerp(A.style, B.style, t)
        if let a = A.dof, let b = B.dof {
            let fa: Double? = a.focusAbs.flatMap { x in b.focusAbs.map { lerp(x, $0, t) } } ?? a.focusAbs
            out.dof = (lerp(a.aperture, b.aperture, t), lerp(a.focusBias, b.focusBias, t), fa)
        }
        for i in out.parts.indices where i < B.parts.count {
            out.parts[i].override = lerpOverride(A.parts[i].override, B.parts[i].override, t)
        }
        return out
    }

    /// _lerpMatOverride: numbers and equal-length number arrays lerp, nested objects recurse, anything else snaps
    /// at the midpoint; a side with no copy at all snaps too.
    static func lerpOverride(_ a: MatRecord?, _ b: MatRecord?, _ t: Double) -> MatRecord? {
        guard let a, let b else { return t < 0.5 ? (a ?? b) : (b ?? a) }
        if a == b { return a }
        return MatRecord(fields: lerpFields(a.fields, b.fields, t))
    }

    private static func lerpFields(_ a: [String: JSONValue], _ b: [String: JSONValue], _ t: Double) -> [String: JSONValue] {
        var out: [String: JSONValue] = [:]
        for k in Set(a.keys).union(b.keys) {
            let av = a[k], bv = b[k]
            switch (av, bv) {
            case (.number(let x)?, .number(let y)?): out[k] = .number(lerp(x, y, t))
            case (.array(let x)?, .array(let y)?) where x.count == y.count && x.allSatisfy(\.isNumber) && y.allSatisfy(\.isNumber):
                out[k] = .array(zip(x, y).map { .number(lerp($0.0.numberValue, $0.1.numberValue, t)) })
            case (.object(let x)?, .object(let y)?): out[k] = .object(lerpFields(x, y, t))
            default: out[k] = t < 0.5 ? av : bv
            }
        }
        return out
    }
}

private extension JSONValue {
    var isNumber: Bool { if case .number = self { return true }; return false }
    var numberValue: Double { if case .number(let n) = self { return n }; return 0 }
}
