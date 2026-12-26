// The .rendre document. A file is either a modeler scene with a `rendre` key (what the web's
// Save writes) or the bare object rendreSerializeFile() returns. Every typed field reads and
// writes the raw JSON tree in place, so keys this model does not know survive a save.
// Geometry is decoded once on load; it is re-encoded only when changed, in the encoding it
// arrived in (base64 of little-endian float32, or a plain number array).
import Foundation

public enum RendreDocError: Error, CustomStringConvertible {
    case notAnObject
    case noScene
    case badGeometry(part: String, field: String)
    case badIndex(part: String, reason: String)
    public var description: String {
        switch self {
        case .notAnObject: return "file is not a JSON object"
        case .noScene: return "file has neither a `rendre` object nor `parts`"
        case .badGeometry(let p, let f): return "part \(p): \(f) is not float32 geometry"
        case .badIndex(let p, let r): return "part \(p): \(r)"
        }
    }
}

// MARK: geometry

public struct RendreGeometry: Sendable {
    public enum Encoding: Sendable { case base64, array, indexObject }
    public var values: [Float] { didSet { dirty = true } }
    public let encoding: Encoding
    public private(set) var dirty = false

    public init(values: [Float], encoding: Encoding = .base64) {
        self.values = values; self.encoding = encoding; self.dirty = true
    }

    static func decode(_ j: JSON) -> RendreGeometry? {
        switch j {
        case .string(let s):
            guard let d = Data(base64Encoded: s), d.count % 4 == 0 else { return nil }
            var v = [Float](repeating: 0, count: d.count / 4)
            v.withUnsafeMutableBytes { dst in d.withUnsafeBytes { dst.copyMemory(from: $0) } }
            #if _endian(big)
            v = v.map { Float(bitPattern: $0.bitPattern.byteSwapped) }
            #endif
            return RendreGeometry(clean: v, .base64)
        case .array(let a):
            var v = [Float](); v.reserveCapacity(a.count)
            for e in a { guard let d = e.double else { return nil }; v.append(Float(d)) }
            return RendreGeometry(clean: v, .array)
        case .object(let o):
            // JSON.stringify of a Float32Array: {"0":x,"1":y,...}
            var v = [Float](repeating: 0, count: o.count)
            for (k, e) in o.entries {
                guard let i = Int(k), i >= 0, i < v.count, let d = e.double else { return nil }
                v[i] = Float(d)
            }
            return RendreGeometry(clean: v, .indexObject)
        default: return nil
        }
    }

    private init(clean: [Float], _ e: Encoding) { values = clean; encoding = e; dirty = false }

    func encode() -> JSON {
        switch encoding {
        case .base64:
            let d = values.withUnsafeBytes { Data($0) }
            return .string(d.base64EncodedString())
        case .array:
            return .array(values.map { .num(Double($0)) })
        case .indexObject:
            var o = JSONObject()
            for (i, f) in values.enumerated() { o[String(i)] = .num(Double(f)) }
            return .object(o)
        }
    }
}

public struct RendreMesh: Sendable {
    /// 9 floats per triangle, unindexed.
    public var positions: RendreGeometry
    /// Per-corner normals; nil when the file sets nrmFlat (normals derive from positions).
    public var normals: RendreGeometry?
    /// 6 floats per triangle.
    public var uv: RendreGeometry?

    public var triangleCount: Int { positions.values.count / 9 }

    public init(positions: RendreGeometry, normals: RendreGeometry? = nil, uv: RendreGeometry? = nil) {
        self.positions = positions; self.normals = normals; self.uv = uv
    }

    /// A triangle with a coordinate that is not a finite number can't be drawn, and its bounds would reach every camera, light
    /// and panel: it collapses onto a point of the part, keeping the count.
    public mutating func dropNonFinite() {
        let spoiled = positions.values.withUnsafeBufferPointer { p in
            var s: Float = 0
            for x in p { s += x * 0 }
            return s != 0 || s.isNaN
        }
        guard spoiled else { return }
        var p = positions.values, at: [Float] = [0, 0, 0], broken: [Int] = [], found = false
        for t in stride(from: 0, to: p.count, by: 9) {
            if !p[t ..< min(t + 9, p.count)].allSatisfy(\.isFinite) { broken.append(t) }
            else if !found, t + 9 <= p.count { at = Array(p[t ..< t + 3]); found = true }
        }
        for t in broken { for k in t ..< min(t + 9, p.count) { p[k] = at[(k - t) % 3] } }
        positions.values = p
        if var n = normals?.values, n.contains(where: { !$0.isFinite }) {
            for k in n.indices where !n[k].isFinite { n[k] = k % 3 == 1 ? 1 : 0 }
            normals?.values = n
        }
    }

    /// Stored normals, or flat face normals when the file carries none.
    public var resolvedNormals: [Float] {
        if let n = normals?.values, n.count == positions.values.count { return n }
        let p = positions.values
        var n = [Float](repeating: 0, count: p.count)
        var t = 0
        while t + 9 <= p.count {
            let ax = p[t+3]-p[t], ay = p[t+4]-p[t+1], az = p[t+5]-p[t+2]
            let bx = p[t+6]-p[t], by = p[t+7]-p[t+1], bz = p[t+8]-p[t+2]
            var cx = ay*bz-az*by, cy = az*bx-ax*bz, cz = ax*by-ay*bx
            let l = (cx*cx+cy*cy+cz*cz).squareRoot()
            if l > 0 { cx /= l; cy /= l; cz /= l }
            for k in 0..<3 { n[t+3*k] = cx; n[t+3*k+1] = cy; n[t+3*k+2] = cz }
            t += 9
        }
        return n
    }
}

// MARK: part

public struct RendrePart: Sendable {
    public var raw: JSONObject
    public var mesh: RendreMesh?

    public init(raw: JSONObject) throws { try self.init(raw: raw, room: GenThreads.maxTriangles) }

    /// `room`: the triangles threads may still add to the scene this part is read into, after the parts before it.
    init(raw: JSONObject, room: Int) throws {
        self.raw = raw
        let label = raw["name"]?.string ?? "?"
        if raw["pos"] == nil || raw["pos"]?.isNull == true, let m = try GenThreads.mesh(raw, label: label, room: room) {
            mesh = m; mesh?.dropNonFinite()
            for k in ["gen", "curves", "fibers", "idx"] { self.raw[k] = nil }
            if (raw["src"]?.string ?? "").isEmpty { self.raw["src"] = .string("import") }
            return
        }
        if raw["pos"] == nil || raw["pos"]?.isNull == true, let ij = raw["idx"], !ij.isNull {
            throw RendreDocError.badIndex(part: label, reason: "it has shared-vertex triangles and no positions")
        }
        if let pj = raw["pos"], !pj.isNull {
            guard let pos = RendreGeometry.decode(pj) else { throw RendreDocError.badGeometry(part: label, field: "pos") }
            var m = RendreMesh(positions: pos)
            if let nj = raw["nrm"], !nj.isNull {
                guard let n = RendreGeometry.decode(nj) else { throw RendreDocError.badGeometry(part: label, field: "nrm") }
                m.normals = n
            }
            if let uj = raw["uv"], !uj.isNull {
                guard let u = RendreGeometry.decode(uj) else { throw RendreDocError.badGeometry(part: label, field: "uv") }
                m.uv = u
            }
            if let ij = raw["idx"], !ij.isNull {
                m = try RendrePart.unindexed(m, ij, label: label)
                self.raw["idx"] = nil
            }
            mesh = m; mesh?.dropNonFinite()
            // base64 geometry is held once, as floats: its string goes (it writes back byte for byte from them), its
            // key stays where it was, as null, so the file keeps its order
            if ProcessInfo.processInfo.environment["RENDRE_KEEP_GEOMETRY_TEXT"] == nil {
                if m.positions.encoding == .base64 { self.raw["pos"] = .null }
                if m.normals?.encoding == .base64 { self.raw["nrm"] = .null }
                if m.uv?.encoding == .base64 { self.raw["uv"] = .null }
            }
        }
    }

    /// SHARED VERTICES: `idx` (base64 little-endian UInt32, or a number array; three per triangle) beside per-vertex
    /// pos/nrm/uv, expanded to the per-corner soup every other path holds. The expanded geometry is dirty, so a save
    /// writes the soup and no `idx`. What cannot expand exactly refuses the part in words: an index past the vertex count,
    /// indices that are not whole uint32 triangles, positions missing or not whole xyz triples.
    static func unindexed(_ m: RendreMesh, _ ij: JSON, label: String) throws -> RendreMesh {
        var idx = [UInt32]()
        switch ij {
        case .string(let s):
            guard let d = Data(base64Encoded: s), d.count % 4 == 0 else { throw RendreDocError.badIndex(part: label, reason: "idx is not uint32 indices") }
            idx = [UInt32](repeating: 0, count: d.count / 4)
            idx.withUnsafeMutableBytes { dst in d.withUnsafeBytes { dst.copyMemory(from: $0) } }
            #if _endian(big)
            idx = idx.map { $0.byteSwapped }
            #endif
        case .array(let a):
            idx.reserveCapacity(a.count)
            for e in a { guard let v = e.double, v >= 0, v < 4294967296, v == v.rounded() else { throw RendreDocError.badIndex(part: label, reason: "idx is not uint32 indices") }; idx.append(UInt32(v)) }
        default: throw RendreDocError.badIndex(part: label, reason: "idx is not uint32 indices")
        }
        guard idx.count % 3 == 0 else { throw RendreDocError.badIndex(part: label, reason: "its shared-vertex triangles do not divide into threes") }
        let P = m.positions.values, nv = P.count / 3
        guard P.count % 3 == 0 else { throw RendreDocError.badIndex(part: label, reason: "its positions are not whole xyz triples") }
        let N = m.normals.flatMap { $0.values.count == nv * 3 ? $0.values : nil }
        let U = m.uv.flatMap { $0.values.count == nv * 2 ? $0.values : nil }
        var pos = [Float](repeating: 0, count: idx.count * 3)
        var nrm = N.map { _ in [Float](repeating: 0, count: idx.count * 3) }
        var uv = U.map { _ in [Float](repeating: 0, count: idx.count * 2) }
        for (c, iv) in idx.enumerated() {
            let v = Int(iv)
            guard v < nv else { throw RendreDocError.badIndex(part: label, reason: "a triangle names vertex \(v) of \(nv)") }
            pos[3*c] = P[3*v]; pos[3*c+1] = P[3*v+1]; pos[3*c+2] = P[3*v+2]
            if let N { nrm![3*c] = N[3*v]; nrm![3*c+1] = N[3*v+1]; nrm![3*c+2] = N[3*v+2] }
            if let U { uv![2*c] = U[2*v]; uv![2*c+1] = U[2*v+1] }
        }
        return RendreMesh(positions: RendreGeometry(values: pos), normals: nrm.map { RendreGeometry(values: $0) }, uv: uv.map { RendreGeometry(values: $0) })
    }

    public init(name: String, mesh: RendreMesh, material: JSONObject?) {
        raw = JSONObject()
        raw["name"] = .string(name)
        raw["visible"] = .bool(true)
        raw["ground"] = .bool(false)
        raw["mat"] = material.map { .object($0) } ?? .null
        raw["src"] = .string("import")
        self.mesh = mesh
    }

    /// The raw object with changed geometry written back.
    var serialized: JSONObject {
        var o = raw
        if let m = mesh {
            func stale(_ k: String) -> Bool { o[k] == nil || o[k]?.isNull == true }
            if m.positions.dirty || stale("pos") { o["pos"] = m.positions.encode() }
            if let n = m.normals { if n.dirty || stale("nrm") { o["nrm"] = n.encode() } } else { o["nrm"] = nil }
            if let u = m.uv { if u.dirty || stale("uv") { o["uv"] = u.encode() } } else { o["uv"] = nil }
        } else {
            o["pos"] = nil; o["nrm"] = nil; o["uv"] = nil
        }
        return o
    }

    public var name: String? { get { raw["name"]?.string } set { raw["name"] = newValue.map { .string($0) } } }
    public var uid: String? { get { raw["uid"]?.string } set { raw["uid"] = newValue.map { .string($0) } } }
    /// Absent means visible (rtApplyFile: `p.visible !== false`).
    public var visible: Bool { get { raw["visible"]?.bool ?? true } set { raw["visible"] = .bool(newValue) } }
    public var isGround: Bool { get { raw["ground"]?.bool ?? false } set { raw["ground"] = .bool(newValue) } }
    /// 'import' | 'ground' | 'sculpt' | 'grow'. Only 'import' parts carry geometry.
    public var src: String? { get { raw["src"]?.string } set { raw["src"] = newValue.map { .string($0) } } }
    /// The Rhino object id the part was read from (a .3dm's cn_part_id); Update matches parts by it first.
    public var rid: String? {
        get { raw["rid"]?.string.flatMap { $0.isEmpty ? nil : $0 } }
        set { raw["rid"] = newValue.flatMap { $0.isEmpty ? nil : .string($0) } }
    }
    public var nrmFlat: Bool { get { raw["nrmFlat"]?.bool ?? false } set { raw["nrmFlat"] = newValue ? .bool(true) : nil } }
    /// The library swatch the part started from, by value.
    public var material: JSONObject? { get { raw["mat"]?.object } set { raw["mat"] = newValue.map { .object($0) } ?? .null } }
    /// Document-level edit of the material; wins over `material` when present.
    public var matOverride: JSONObject? { get { raw["matOverride"]?.object } set { raw["matOverride"] = newValue.map { .object($0) } } }
    public var effectiveMaterial: JSONObject? { matOverride ?? material }
    /// Groups are keyed by any JSON scalar the web wrote (string or number).
    public var groupId: JSON? { get { raw["groupId"] } set { raw["groupId"] = newValue } }
    public var matLink: JSON? { get { raw["matLink"] } set { raw["matLink"] = newValue } }
    public var excludeFromFraming: Bool { get { raw["excludeFromFraming"]?.bool ?? false } set { raw["excludeFromFraming"] = newValue ? .bool(true) : nil } }
    /// Explodre's per-part answers, which no solve re-derives: Opens ("on" swing, "off" slide) and held/moved ("stay",
    /// "move"); absent = the solve decides. The web keeps the pair together on every part list.
    public var exHinge: String? { get { raw["exHinge"]?.string } set { raw["exHinge"] = newValue.map { .string($0) } } }
    public var exHold: String? { get { raw["exHold"]?.string } set { raw["exHold"] = newValue.map { .string($0) } } }
}

// MARK: scene-level records

public struct RendreEnvironment: Sendable {
    public var raw: JSONObject
    public init(raw: JSONObject = JSONObject()) { self.raw = raw }
    public var slug: String? { get { raw["slug"]?.string } set { raw["slug"] = newValue.map { .string($0) } } }
    /// Degrees.
    public var rot: Double? { get { raw["rot"]?.double } set { raw["rot"] = newValue.map { .num($0) } } }
    public var intensity: Double? { get { raw["intensity"]?.double } set { raw["intensity"] = newValue.map { .num($0) } } }
    public var visible: Bool? { get { raw["visible"]?.bool } set { raw["visible"] = newValue.map { .bool($0) } } }
    public var height: Double? { get { raw["height"]?.double } set { raw["height"] = newValue.map { .num($0) } } }
    public var hdriRecipe: JSON? { get { raw["hdriRecipe"] } set { raw["hdriRecipe"] = newValue } }
}

/// A light an imported file brings, in stage units (`power` stays candela, or lux for a sun).
public struct ImportedLight: Sendable, Equatable {
    public var sun: Bool, pos: SIMD3<Double>, dir: SIMD3<Double>, color: [Double], power: Double
    /// The disk's radius when the file states one, else 0.
    public var radius: Double
    public var off: Bool
    public init(sun: Bool, pos: SIMD3<Double>, dir: SIMD3<Double>, color: [Double], power: Double, radius: Double, off: Bool) {
        self.sun = sun; self.pos = pos; self.dir = dir; self.color = color; self.power = power; self.radius = radius; self.off = off
    }
}

/// look.cam — in the normalized stage space (longest span 1.6); fov in DEGREES.
public struct RendreCamera: Sendable {
    public var raw: JSONObject
    public init(raw: JSONObject = JSONObject()) { self.raw = raw }
    private func v3(_ k: String) -> SIMD3<Double>? {
        guard let a = raw[k]?.doubles, a.count == 3 else { return nil }
        return SIMD3(a[0], a[1], a[2])
    }
    private mutating func setV3(_ k: String, _ v: SIMD3<Double>?) {
        raw[k] = v.map { .array([.num($0.x), .num($0.y), .num($0.z)]) }
    }
    public var position: SIMD3<Double>? { get { v3("pos") } set { setV3("pos", newValue) } }
    public var target: SIMD3<Double>? { get { v3("tgt") } set { setV3("tgt", newValue) } }
    public var fovDegrees: Double? { get { raw["fov"]?.double } set { raw["fov"] = newValue.map { .num($0) } } }
    /// Lens shift [x, y] in frame heights (+x frames to the right, +y up); absent is [0, 0] and a zero shift is not written.
    public var shift: SIMD2<Double> {
        get { guard let a = raw["shift"]?.doubles, a.count == 2, a[0].isFinite, a[1].isFinite else { return .zero }; return SIMD2(a[0], a[1]) }
        set { raw["shift"] = newValue == .zero ? nil : .array([.num(Self.round4(newValue.x)), .num(Self.round4(newValue.y))]) }
    }
    public static func round4(_ v: Double) -> Double { (v * 10000).rounded() / 10000 }
    /// Canvas size the camera was saved at (cw×ch) and its CSS client size (ccw×cch).
    public var canvasSize: (w: Double, h: Double)? {
        guard let w = raw["cw"]?.double, let h = raw["ch"]?.double else { return nil }; return (w, h)
    }
}

public struct RendreFilm: Sendable {
    public var raw: JSONObject
    public init(raw: JSONObject = JSONObject()) { self.raw = raw }
    public var duration: Double? { get { raw["dur"]?.double } set { raw["dur"] = newValue.map { .num($0) } } }
    public var fps: Double? { get { raw["fps"]?.double } set { raw["fps"] = newValue.map { .num($0) } } }
    public var width: Double? { get { raw["W"]?.double } set { raw["W"] = newValue.map { .num($0) } } }
    public var spp: Double? { get { raw["SPP"]?.double } set { raw["SPP"] = newValue.map { .num($0) } } }
    public var aspect: Double? { get { raw["aspect"]?.double } set { raw["aspect"] = newValue.map { .num($0) } } }
    public var animateBreakup: Bool? { get { raw["animateBreakup"]?.bool } set { raw["animateBreakup"] = newValue.map { .bool($0) } } }
}

// MARK: document

public final class RendreDocument: @unchecked Sendable {
    /// The whole file as read. Scene edits go through `scene` and `parts`.
    public private(set) var root: JSONObject
    /// True when the scene sits under a top-level `rendre` key.
    public let wrapped: Bool
    /// The rendreSerializeFile() object, minus `parts` (held in `parts`).
    public var scene: JSONObject
    public var parts: [RendrePart]

    public init(root: JSONObject) throws {
        if let r = root["rendre"]?.object {
            wrapped = true; scene = r
        } else if root["parts"] != nil {
            wrapped = false; scene = root
        } else { throw RendreDocError.noScene }
        var room = GenThreads.maxTriangles
        parts = try (scene["parts"]?.array ?? []).map { j in
            guard let o = j.object else { throw RendreDocError.notAnObject }
            let p = try RendrePart(raw: o, room: room)
            room -= p.mesh?.triangleCount ?? 0
            return p
        }
        // a file's exact bodies, each once under its hash, back on the parts whose records name them
        if let store = scene["exactBodies"]?.object {
            for k in parts.indices {
                guard var e = parts[k].raw["exact"]?.object, e["body"] == nil, let h = e["hash"]?.string, let b = store[h] else { continue }
                e["body"] = b
                parts[k].raw["exact"] = .object(e)
            }
            scene["exactBodies"] = nil
        }
        // the parts live in `parts` alone (json() writes them back in place): the parsed array, with every part's
        // geometry text, is let go; `root` keeps only what wraps the scene
        if scene["parts"] != nil { scene["parts"] = .array([]) }
        var r = root
        if wrapped { r["rendre"] = .null } else { r = JSONObject() }
        self.root = r
    }

    private init(root: JSONObject, wrapped: Bool, scene: JSONObject, parts: [RendrePart]) {
        self.root = root; self.wrapped = wrapped; self.scene = scene; self.parts = parts
    }

    /// The same scene over other parts (the arrays are shared until written).
    public func copy(parts: [RendrePart]) -> RendreDocument {
        let d = RendreDocument(root: root, wrapped: wrapped, scene: scene, parts: parts)
        d.importNote = importNote
        d.importFrame = importFrame
        d.importLights = importLights; d.importEnvironment = importEnvironment
        return d
    }

    public static func load(url: URL) throws -> RendreDocument {
        let data = try Data(contentsOf: url, options: .alwaysMapped)
        return try load(data: data)
    }

    /// A file's bytes, plain JSON or gzipped (RendreGzip.threshold).
    public static func load(data: Data) throws -> RendreDocument {
        let json = RendreGzip.isGzip(data) ? try RendreGzip.decompress(data) : data
        guard case .object(let o) = try JSONCodec.parse(json) else { throw RendreDocError.notAnObject }
        return try RendreDocument(root: o)
    }

    /// The file's JSON with every typed edit and changed mesh written back.
    public func json() -> JSON {
        var s = scene
        if s["parts"] != nil || !parts.isEmpty { s["parts"] = .array(parts.map { .object($0.serialized) }) }
        if wrapped { var r = root; r["rendre"] = .object(s); return .object(r) }
        return .object(s)
    }

    public func data() -> Data { JSONCodec.serialize(json()) }

    /// The file as written to disk: each exact body once under its record's hash (`exactBodies`, put back by the
    /// reader), and a part `surfacesOnly` passes as its surfaces alone (posFromExact: a reader cuts its mesh back).
    public func fileData(surfacesOnly: (RendrePart) -> Bool, bodiesOnce: Bool = true) -> Data {
        var s = scene, store = JSONObject()
        var out: [JSON] = []
        out.reserveCapacity(parts.count)
        for p in parts {
            guard var e = p.raw["exact"]?.object, let b = e["body"], let h = e["hash"]?.string else { out.append(.object(p.serialized)); continue }
            var q = p
            if surfacesOnly(p) { q.mesh = nil }
            var o = q.serialized
            if q.mesh == nil { o["nrmFlat"] = nil; o["posFromExact"] = .bool(true) }
            // a second body under a hash already stored (the hash is 32 bits) stays in its own record
            if bodiesOnce, store[h] == nil || store[h] == b {
                if store[h] == nil { store[h] = b }
                e["body"] = nil
                o["exact"] = .object(e)
            }
            out.append(.object(o))
        }
        if s["parts"] != nil || !parts.isEmpty { s["parts"] = .array(out) }
        if store.count > 0 { s["exactBodies"] = .object(store) }
        if wrapped { var r = root; r["rendre"] = .object(s); return JSONCodec.serialize(.object(r)) }
        return JSONCodec.serialize(.object(s))
    }

    public func save(url: URL) throws {
        try data().write(to: url, options: .atomic)
    }

    private func record(_ k: String) -> JSONObject? { scene[k]?.object }

    public var environment: RendreEnvironment? {
        get { record("env").map(RendreEnvironment.init(raw:)) }
        set { scene["env"] = newValue.map { .object($0.raw) } }
    }

    public var camera: RendreCamera? {
        get { scene["look"]?.object?["cam"]?.object.map(RendreCamera.init(raw:)) }
        set {
            var look = scene["look"]?.object ?? JSONObject()
            look["cam"] = newValue.map { .object($0.raw) } ?? .null
            scene["look"] = .object(look)
        }
    }

    public var film: RendreFilm? {
        get { record("film").map(RendreFilm.init(raw:)) }
        set { scene["film"] = newValue.map { .object($0.raw) } }
    }

    /// Exposure, denoise, bloom, ca, aperture, focus, groundY, bgColor — raw.
    public var look: JSONObject? { get { record("look") } set { scene["look"] = newValue.map { .object($0) } } }
    public var bounces: Double? { get { scene["bounces"]?.double } set { scene["bounces"] = newValue.map { .num($0) } } }
    /// mm.perUnit: real millimeters per stage unit.
    public var mmPerUnit: Double? { scene["mm"]?.object?["perUnit"]?.double }
    /// A reader's line about what it could not take as asked (the exact .3dm path's refusals); never saved.
    public var importNote: String?
    /// The import's placement, never saved: [s, cx, by, cz], normalized = (p − c) · s in the Y-up file frame.
    public var importFrame: [Double]?
    /// The lights an imported file holds, on the stage, never saved: the rig is made from them where the model lands.
    public var importLights: [ImportedLight] = []
    /// The studio's strength under those lights.
    public var importEnvironment: Double?
    /// What Save, Save Image and Batch name their output after (rendreSerializeFile `importedName`).
    public var importedName: String? { get { scene["importedName"]?.string } set { scene["importedName"] = newValue.map { .string($0) } } }
    /// rtApplyFile's reading: `importedName`, else an older file's first imported part's name.
    public var effectiveImportedName: String? {
        if let n = importedName, !n.isEmpty { return n }
        return parts.first { $0.src == "import" && !($0.name ?? "").isEmpty }?.name
    }

    // Kept raw: each embeds its own scene snapshots.
    public var batch: JSON? { get { scene["batch"] } set { scene["batch"] = newValue } }
    public var customShots: JSON? { get { scene["customShots"] } set { scene["customShots"] = newValue } }
    public var lights: JSON? { get { scene["lights"] } set { scene["lights"] = newValue } }
    public var keys: JSON? { get { scene["keys"] } set { scene["keys"] = newValue } }

    public var totalTriangles: Int { parts.reduce(0) { $0 + ($1.mesh?.triangleCount ?? 0) } }
}
