// A rig in a scene file: a part's `skin` record, beside its pos/nrm (which hold the pose the file was saved in).
//   { v:1, fps, rigId, file, settings:{ range, speed, offset, fit, clip, seq? }, xform:{ s, cx, cz, by, dx, m? },
//     wriggler? (kept as the file holds it),
//     geo:{ nV, rest, restN?, tri, jnt, wgt },
//     rig:{ parent[], names[], T[], R[], S[], joints[], ibm, anims:[{ name, t0, dur, ch:[{ n, path, step?, t, v }] }] } }
// rest, restN, tri, jnt, wgt, ibm and each channel's t and v are float32 arrays written as part geometry is (base64,
// little-endian); tri and jnt are whole numbers held exactly in float32 (below 2^24). The small arrays (parent, T, R,
// S, joints) are plain numbers. A record that does not hold together loads as a static part. settings.seq, when there
// are two or more chips, is [{ clip, reps, sec?, blend }] and its first chip's clip is settings.clip.
import Foundation
import simd
import RendreDoc
import RendreImport

public enum RigRecord {
    public static let key = "skin"
    /// A look's record of the sample on the stage when it was written (never in a saved file).
    public static let shownKey = "_shown"

    public struct Loaded {
        public var clip: RigClip
        public var settings: RigSettings
        public var xform: RigXform?
        public var file: String?
        public init(clip: RigClip, settings: RigSettings, xform: RigXform?, file: String?) {
            self.clip = clip; self.settings = settings; self.xform = xform; self.file = file
        }
    }

    static func b64(_ a: [Float]) -> JSON {
        .string(a.withUnsafeBytes { Data($0) }.base64EncodedString())
    }

    static func floats(_ j: JSON?) -> [Float]? {
        switch j {
        case .string(let s)?:
            guard let d = Data(base64Encoded: s), d.count % 4 == 0 else { return nil }
            var v = [Float](repeating: 0, count: d.count / 4)
            v.withUnsafeMutableBytes { dst in d.withUnsafeBytes { dst.copyMemory(from: $0) } }
            return v
        case .array(let a)?: return a.map { Float($0.double ?? .nan) }
        default: return nil
        }
    }

    static func nums(_ a: [Float]) -> JSON { .array(a.map { .num(Double($0)) }) }

    /// _rigRecordOut. `geometry: false` leaves out the bulk (geo and rig), for the record's light copy.
    public static func encode(clip c: RigClip, settings s: RigSettings, xform: RigXform?, file: String?, geometry: Bool = true) -> JSON {
        var o = JSONObject()
        o["v"] = .num(1)
        o["fps"] = .num(c.fps)
        if let id = c.rigId, !id.isEmpty { o["rigId"] = .string(id) }
        if let f = file, !f.isEmpty { o["file"] = .string(f) }
        var st = JSONObject()
        st["range"] = .array(s.range.map { .num(Double($0)) })
        st["speed"] = .num(s.speed); st["offset"] = .num(s.offset); st["fit"] = .string(s.fit); st["clip"] = .num(Double(c.cur))
        if c.seqLay(s) != nil, let q = s.seq { st["seq"] = seqJSON(q) }
        o["settings"] = .object(st)
        if let x = xform {
            var xo = JSONObject()
            xo["s"] = .num(x.s); xo["cx"] = .num(x.cx); xo["cz"] = .num(x.cz); xo["by"] = .num(x.by); xo["dx"] = .num(x.dx)
            if let m = x.m { xo["m"] = .array(m.map { .num($0) }) }
            o["xform"] = .object(xo)
        }
        guard geometry else { return .object(o) }
        let g = c.geo, r = c.rig
        var go = JSONObject()
        // a rig with shape keys saves its rest pose under the file's own weights, so it stands right without the file
        var rest = g.rest, restN = g.restN
        if let mo = g.morph { let M = mo.apply(mo.def.map(Double.init), g.rest, g.restN); rest = M.P; restN = M.N }
        go["nV"] = .num(Double(g.nV)); go["rest"] = b64(rest)
        if let n = restN { go["restN"] = b64(n) }
        go["tri"] = b64(g.tri.map { Float($0) }); go["jnt"] = b64(g.jnt.map { Float($0) }); go["wgt"] = b64(g.wgt)
        o["geo"] = .object(go)
        var ro = JSONObject()
        ro["parent"] = .array(r.parent.map { .num(Double($0)) })
        ro["names"] = .array(r.names.map { .string($0) })
        ro["T"] = nums(r.T); ro["R"] = nums(r.R); ro["S"] = nums(r.S)
        ro["joints"] = .array(r.joints.map { .num(Double($0)) })
        ro["ibm"] = b64(r.ibm)
        ro["anims"] = .array(r.anims.map { a in
            var ao = JSONObject()
            ao["name"] = .string(a.name); ao["t0"] = .num(a.t0); ao["dur"] = .num(a.dur)
            ao["ch"] = .array(a.ch.map { h in
                var ho = JSONObject()
                ho["n"] = .num(Double(h.n)); ho["path"] = .num(Double(h.path))
                if h.step { ho["step"] = .bool(true) }
                ho["t"] = b64(h.t); ho["v"] = b64(h.v)
                return .object(ho)
            })
            return .object(ao)
        })
        o["rig"] = .object(ro)
        return .object(o)
    }

    static func seqJSON(_ q: [SeqItem]) -> JSON {
        .array(q.map { it in
            var io = JSONObject()
            io["clip"] = .num(Double(it.clip)); io["reps"] = .num(it.reps)
            if let sec = it.sec, sec > 0 { io["sec"] = .num(sec) }
            io["blend"] = .num(it.blend)
            return .object(io)
        })
    }

    /// A queued film's record of a rig's motion (item.motion[i]): { v: the settings, cur: the chosen clip }.
    public static func motionJSON(_ m: MotionState) -> JSON {
        var v = JSONObject()
        v["range"] = .array(m.range.map { .num(Double($0)) })
        v["speed"] = .num(m.speed); v["offset"] = .num(m.offset); v["fit"] = .string(m.fit); v["clip"] = .num(Double(m.clip))
        if let q = m.seq, q.count >= 2 { v["seq"] = seqJSON(q) }
        var o = JSONObject()
        o["v"] = .object(v); o["cur"] = .num(Double(m.cur))
        return .object(o)
    }

    /// The record read back; nil when it holds no settings.
    public static func motionState(_ j: JSON?) -> MotionState? {
        guard let o = j?.object, let v = o["v"]?.object else { return nil }
        func int(_ x: JSON?) -> Int { let d = jsNum(x); return d.isFinite && abs(d) < 2e9 ? Int(d) : 0 }
        let rg = v["range"]?.array ?? []
        let range = [max(0, int(rg.first)), max(0, rg.count > 1 ? int(rg[1]) : 0)]
        let speed = jsNum(v["speed"]), offset = jsNum(v["offset"])
        let fit = ["once", "loop", "stretch"].contains(v["fit"]?.string ?? "") ? v["fit"]!.string! : "loop"
        let seq = v["seq"]?.array.map { $0.map(seqItem) }
        return MotionState(range: range, speed: speed.isFinite && speed > 0 ? speed : 1, offset: offset.isFinite ? offset : 0, fit: fit, clip: int(v["clip"]), seq: seq, cur: int(o["cur"]))
    }

    /// A JavaScript `+x` on a saved value: a number as it is, null 0, a numeric string its value, anything else not a number.
    static func jsNum(_ j: JSON?) -> Double {
        guard let j else { return .nan }
        if let d = j.double { return d }
        if j.isNull { return 0 }
        if let t = j.string?.trimmingCharacters(in: .whitespaces) { return t.isEmpty ? 0 : (Double(t) ?? .nan) }
        return .nan
    }

    /// One saved chip as _seqClean reads it: a missing or odd entry is an empty one.
    static func seqItem(_ j: JSON) -> SeqItem {
        let o = j.object ?? JSONObject()
        let c = jsNum(o["clip"])
        let sec = jsNum(o["sec"])
        return SeqItem(clip: c.isFinite && abs(c) < 2e9 ? Int(c) : 0, reps: jsNum(o["reps"]), sec: sec.isFinite ? sec : nil, blend: jsNum(o["blend"]))
    }

    /// _rigFromRecord: nil when the record does not hold together.
    public static func decode(_ j: JSON?) -> Loaded? {
        guard let rec = j?.object, rec["v"]?.double == 1, let g = rec["geo"]?.object, let r = rec["rig"]?.object else { return nil }
        func int(_ d: Double?) -> Int { guard let d, d.isFinite, abs(d) < 9e15 else { return 0 }; return Int(d) }
        let nV = int(g["nV"]?.double)
        guard nV > 0, let rest = floats(g["rest"]), rest.count == nV * 3 else { return nil }
        let restN = g["restN"].flatMap { $0.isNull ? nil : floats($0) }
        if g["restN"] != nil, !(g["restN"]?.isNull ?? true), restN == nil { return nil }
        if let restN, restN.count != nV * 3 { return nil }
        guard let triF = floats(g["tri"]), !triF.isEmpty, triF.count % 3 == 0, let jntF = floats(g["jnt"]), jntF.count == nV * 4,
              let wgt = floats(g["wgt"]), wgt.count == nV * 4 else { return nil }
        func whole(_ f: Float) -> Int { f.isFinite && abs(f) < 1e9 ? Int(f) : Int.max }
        // a value outside the integer type reads as one past every vertex or joint: the record is refused below
        let tri = triF.map { UInt32(clamping: whole($0)) }, jnt = jntF.map { UInt16(clamping: whole($0)) }
        for t in tri where Int(t) >= nV { return nil }
        let parent = (r["parent"]?.array ?? []).map { Int32(truncatingIfNeeded: int($0.double)) }
        let n = parent.count
        for i in 0 ..< n where Int(parent[i]) >= i || parent[i] < -1 { return nil }   // parents come before children
        let T = (r["T"]?.array ?? []).map { Float($0.double ?? .nan) }, R = (r["R"]?.array ?? []).map { Float($0.double ?? .nan) }, S = (r["S"]?.array ?? []).map { Float($0.double ?? .nan) }
        let joints = (r["joints"]?.array ?? []).map { Int32(truncatingIfNeeded: int($0.double)) }
        guard let ibm = floats(r["ibm"]) else { return nil }
        guard n > 0, T.count == n * 3, R.count == n * 4, S.count == n * 3, !joints.isEmpty, ibm.count == joints.count * 16 else { return nil }
        for jv in joints where jv < 0 || Int(jv) >= n { return nil }
        for jj in jnt where Int(jj) >= joints.count { return nil }
        var anims: [RigAnim] = []
        for (ai, aj) in (r["anims"]?.array ?? []).enumerated() {
            let a = aj.object ?? JSONObject()
            var ch: [RigChannel] = []
            for hj in a["ch"]?.array ?? [] {
                guard let h = hj.object, let t = floats(h["t"]), let v = floats(h["v"]) else { continue }
                let nn = int(h["n"]?.double), path = int(h["path"]?.double)
                guard nn >= 0, nn < n, path >= 0, path <= 2, v.count == t.count * (path == 1 ? 4 : 3) else { continue }
                ch.append(RigChannel(n: nn, path: path, step: h["step"]?.bool ?? false, t: t, v: v))
            }
            var name = a["name"]?.string ?? ""
            if name.isEmpty { name = "clip \(ai + 1)" }
            anims.append(RigAnim(name: name, t0: a["t0"]?.double ?? 0, dur: max(0, a["dur"]?.double ?? 0), ch: ch))
        }
        guard !anims.isEmpty else { return nil }
        let rig = Rig(parent: parent, T: T, R: R, S: S, names: (r["names"]?.array ?? []).map { $0.string ?? "" }, joints: joints, ibm: ibm, anims: anims)
        let geo = RigGeo(nV: nV, rest: rest, restN: restN, tri: tri, jnt: jnt, wgt: wgt)
        let s = rec["settings"]?.object ?? JSONObject()
        let ci = max(0, min(anims.count - 1, int(s["clip"]?.double)))
        let clip = RigClip(rig: rig, geo: geo, cur: ci, rigId: rec["rigId"]?.string)
        if let f = rec["fps"]?.double, f.isFinite, f > 0 { clip.fps = f }
        let N = clip.N
        let rg = s["range"]?.array
        let r0 = max(0, min(N - 1, int(rg?.first?.double)))
        let r1 = max(r0, min(N - 1, (rg != nil && rg!.count > 1 && !(rg![1].isNull)) ? int(rg![1].double) : N - 1))
        let speed = s["speed"]?.double.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? 1
        let offset = s["offset"]?.double.flatMap { $0.isFinite ? $0 : nil } ?? 0
        let fit = ["once", "loop", "stretch"].contains(s["fit"]?.string ?? "") ? s["fit"]!.string! : "loop"
        let settings = RigSettings(range: [r0, r1], speed: speed, offset: offset, fit: fit, clip: ci)
        if let q = SeqItem.clean(s["seq"]?.array.map({ $0.map(seqItem) }), clipCount: anims.count) {
            settings.seq = q; settings.clip = q[0].clip; clip.choose(q[0].clip)
            settings.range = [0, clip.N - 1]
        }
        var xform: RigXform?
        if let x = rec["xform"]?.object, let xs = x["s"]?.double, let cx = x["cx"]?.double, let cz = x["cz"]?.double, let by = x["by"]?.double,
           [xs, cx, cz, by].allSatisfy(\.isFinite) {
            var xf = RigXform(s: xs, cx: cx, cz: cz, by: by, dx: x["dx"]?.double.flatMap { $0.isFinite ? $0 : nil } ?? 0)
            if let m = x["m"]?.doubles, m.count == 12, m.allSatisfy(\.isFinite) { xf.m = m }
            xform = xf
        }
        return Loaded(clip: clip, settings: settings, xform: xform, file: rec["file"]?.string)
    }

    /// A scene's parts without their skin records: a still's recipe carries the pose the still shows.
    public static func dropped(_ sc: JSONObject) -> JSONObject {
        guard case .array(let parts)? = sc["parts"], parts.contains(where: { $0.object?[key] != nil }) else { return sc }
        var out = sc
        out["parts"] = .array(parts.map { j in guard case .object(var o) = j else { return j }; drop(&o); return .object(o) })
        return out
    }

    /// A part's skin record taken out, and with it the clipRef that only says where its shape keys are.
    public static func drop(_ o: inout JSONObject) {
        if o[key] != nil, ClipRecord.isMorph(o[ClipRecord.key]) { o[ClipRecord.key] = nil }
        o[key] = nil
    }

    /// A record's frame at sample `fIdx`, placed by its own xform: what the saved pos and nrm hold.
    public static func pose(_ j: JSON, at fIdx: Double) -> (pos: [Float], nrm: [Float])? {
        guard let r = decode(j) else { return nil }
        return r.clip.placedMesh(fIdx, r.xform, seq: r.settings)
    }

    /// A record with the edit `m` (a 4x4, column-major) laid onto its placement: xform.m becomes m * (the old m), as the
    /// web composes a stage edit (_rigEditCompose). A record without a placement is left as it is.
    public static func composed(_ j: JSON?, edit m: simd_double4x4) -> JSON? {
        guard var o = j?.object, var x = o["xform"]?.object else { return j }
        let old = x["m"]?.doubles.flatMap { $0.count == 12 ? $0 : nil } ?? [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0]
        var out = [Double](repeating: 0, count: 12)
        for r in 0 ..< 3 {
            for c in 0 ..< 4 {
                out[r * 4 + c] = m[0][r] * old[c] + m[1][r] * old[4 + c] + m[2][r] * old[8 + c] + (c == 3 ? m[3][r] : 0)
            }
        }
        x["m"] = .array(out.map { .num($0) })
        o["xform"] = .object(x)
        return .object(o)
    }

    /// The record with its bulk (geo, rig) left out: what a skeleton keeps of a part's rig.
    public static func light(_ j: JSON?) -> JSON? {
        guard var o = j?.object else { return nil }
        o["geo"] = nil; o["rig"] = nil
        return .object(o)
    }

    /// A light record's choices (settings, xform, fps, file) laid onto a full record: the look over its source.
    public static func merged(look: JSON?, onto base: JSON?) -> JSON? {
        guard var b = base?.object else { return base }
        guard let l = look?.object else { return base }
        for k in ["fps", "file", "settings", "xform"] { if let v = l[k] { b[k] = v } else { b[k] = nil } }
        return .object(b)
    }
}
