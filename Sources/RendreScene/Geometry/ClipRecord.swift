// An Alembic part in a scene file: the web edition's `clipRef`, beside its pos/nrm (the frame the file was saved in):
//   { file, N, fps, path: "a/b/c", settings:{ range, speed, offset, fit }, xform:{ s, cx, cz, by, dx, m? } }
// The samples are never embedded: the .abc is found again when the scene opens.
// A part with glTF shape keys has the same record, `kind: "morph"`, naming the .glb:
//   { kind:"morph", file, N, fps, path:"node/primitive", name, nV, targets, settings:{ …, clip, seq? }, xform }
// beside its `skin` record when it has bones too.
import Foundation
import RendreDoc
import RendreImport

public enum ClipRecord {
    public static let key = "clipRef"
    public static let morphKind = "morph"

    public static func isMorph(_ j: JSON?) -> Bool { j?.object?["kind"]?.string == morphKind }

    public static func encodeMorph(clip c: RigClip, file: String, settings s: RigSettings, xform: RigXform?) -> JSON {
        var o = JSONObject()
        o["kind"] = .string(morphKind)
        o["file"] = .string(file)
        o["N"] = .num(Double(c.N)); o["fps"] = .num(c.fps)
        o["path"] = .string(c.morphPath); o["name"] = .string(c.morphName)
        o["nV"] = .num(Double(c.geo.nV)); o["targets"] = .num(Double(c.geo.morph?.nT ?? 0))
        var st = JSONObject()
        st["range"] = .array(s.range.map { .num(Double($0)) })
        st["speed"] = .num(s.speed); st["offset"] = .num(s.offset); st["fit"] = .string(s.fit); st["clip"] = .num(Double(c.cur))
        if c.seqLay(s) != nil, let q = s.seq { st["seq"] = RigRecord.seqJSON(q) }
        o["settings"] = .object(st)
        if let x = xform { o["xform"] = xformJSON(x) }
        return .object(o)
    }

    static func xformJSON(_ x: RigXform) -> JSON {
        var xo = JSONObject()
        xo["s"] = .num(x.s); xo["cx"] = .num(x.cx); xo["cz"] = .num(x.cz); xo["by"] = .num(x.by); xo["dx"] = .num(x.dx)
        if let m = x.m { xo["m"] = .array(m.map { .num($0) }) }
        return .object(xo)
    }

    /// A morph record's saved clock, every number checked against the file's clips (the web's _morphSettings).
    public static func morphSettings(_ j: JSON?, clips: [RigClipInfo]) -> RigSettings {
        let s = j?.object?["settings"]?.object ?? JSONObject()
        func int(_ d: Double?) -> Int? { d.flatMap { $0.isFinite && abs($0) < 1e9 ? Int($0) : nil } }
        let ci = max(0, min(clips.count - 1, int(s["clip"]?.double) ?? 0)), N = clips.isEmpty ? 1 : clips[ci].N
        let rg = s["range"]?.array ?? []
        let r0 = max(0, min(N - 1, int(rg.first?.double) ?? 0))
        let r1 = max(r0, min(N - 1, (rg.count > 1 ? int(rg[1].double) : nil) ?? N - 1))
        let speed = s["speed"]?.double.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? 1
        let offset = s["offset"]?.double.flatMap { $0.isFinite ? $0 : nil } ?? 0
        let fit = ["once", "loop", "stretch"].contains(s["fit"]?.string ?? "") ? s["fit"]!.string! : "loop"
        let out = RigSettings(range: [r0, r1], speed: speed, offset: offset, fit: fit, clip: ci)
        if let q = SeqItem.clean(s["seq"]?.array.map({ $0.map(RigRecord.seqItem) }), clipCount: clips.count) { out.seq = q; out.clip = q[0].clip }
        return out
    }

    public struct Ref {
        public var file: String
        public var N: Int
        public var path: String
    }

    public static func ref(_ j: JSON?) -> Ref? {
        guard let o = j?.object else { return nil }
        let n = o["N"]?.double ?? 0
        return Ref(file: o["file"]?.string ?? "", N: n.isFinite && n > 0 && n < 1e9 ? Int(n) : 0, path: o["path"]?.string ?? "")
    }

    static func settingsJSON(_ s: RigSettings) -> JSON {
        var st = JSONObject()
        st["range"] = .array(s.range.map { .num(Double($0)) })
        st["speed"] = .num(s.speed); st["offset"] = .num(s.offset); st["fit"] = .string(s.fit)
        return .object(st)
    }

    /// `old`'s other fields stay.
    public static func encode(mesh: AlembicMesh, file: String, settings: RigSettings, xform: RigXform?, over old: JSON? = nil) -> JSON {
        var o = old?.object ?? JSONObject()
        o["file"] = .string(file)
        o["N"] = .num(Double(mesh.N))
        o["fps"] = .num(mesh.fps)
        o["path"] = .string(mesh.name)
        o["settings"] = settingsJSON(settings)
        if let x = xform { o["xform"] = xformJSON(x) }
        return .object(o)
    }

    public static func xform(_ j: JSON?) -> RigXform? {
        guard let x = j?.object?["xform"]?.object, let s = x["s"]?.double, let cx = x["cx"]?.double, let cz = x["cz"]?.double, let by = x["by"]?.double,
              [s, cx, cz, by].allSatisfy(\.isFinite) else { return nil }
        var xf = RigXform(s: s, cx: cx, cz: cz, by: by, dx: x["dx"]?.double.flatMap { $0.isFinite ? $0 : nil } ?? 0)
        if let m = x["m"]?.doubles, m.count == 12, m.allSatisfy(\.isFinite) { xf.m = m }
        return xf
    }

    /// The saved retime, clamped to the clip (the web's relink).
    public static func settings(_ j: JSON?, N: Int) -> RigSettings {
        let s = j?.object?["settings"]?.object ?? JSONObject()
        func int(_ d: Double?) -> Int? { d.flatMap { $0.isFinite && abs($0) < 1e9 ? Int($0) : nil } }
        let rg = s["range"]?.array ?? []
        let r0 = max(0, min(N - 1, int(rg.first?.double) ?? 0))
        let r1 = max(r0, min(N - 1, (rg.count > 1 ? int(rg[1].double) : nil) ?? N - 1))
        let speed = s["speed"]?.double.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? 1
        let offset = s["offset"]?.double.flatMap { $0.isFinite ? $0 : nil } ?? 0
        let fit = ["once", "loop", "stretch"].contains(s["fit"]?.string ?? "") ? s["fit"]!.string! : "once"
        return RigSettings(range: [r0, r1], speed: speed, offset: offset, fit: fit)
    }
}
