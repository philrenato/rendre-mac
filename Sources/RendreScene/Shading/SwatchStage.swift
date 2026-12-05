// The one staging every drawer swatch is rendered in: a sphere 1.6 across (the span an import is
// normalized to, which the pattern scales are calibrated against) resting on the floor, the built-in
// studio environment, and the web's framing direction (rtFrameScene's 0.62 / 0.45 / 0.78), at a
// distance where the silhouette's radius is 0.46 of the frame, as paintSwatch's R = S·0.46.
import Foundation
import CryptoKit
import RendreDoc
import RendreShared

public enum SwatchStage {
    public static let pixels = 96
    public static let samples = 96
    public static let radius = 0.8
    public static let center = SIMD3<Double>(0, 0.8, 0)
    public static let fovDegrees = 30.0
    /// Silhouette radius over half the frame height.
    public static let fill = 0.92
    static let rings = 48, segments = 96

    public static var cameraPosition: SIMD3<Double> {
        let d = SIMD3<Double>(0.62, 0.45, 0.78)
        let dir = d / (d * d).sum().squareRoot()
        let theta = atan(fill * tan(fovDegrees * .pi / 360))
        return center + dir * (radius / sin(theta))
    }

    /// The silhouette in pixels: center and radius (the camera looks at the sphere's center, so it is a circle).
    public static var silhouette: (cx: Double, cy: Double, r: Double) {
        let s = Double(pixels)
        return (s / 2, s / 2, fill * s / 2)
    }

    /// The staging as a document whose one import part wears `material` (nil: the default row).
    public static func document(material: [String: JSONValue]? = nil) throws -> RendreDocument {
        var pos: [Float] = [], nrm: [Float] = [], uv: [Float] = []
        pos.reserveCapacity(rings * segments * 18); nrm.reserveCapacity(rings * segments * 18); uv.reserveCapacity(rings * segments * 12)
        func vtx(_ i: Int, _ j: Int) -> SIMD3<Double> {
            let th = Double(i) / Double(rings) * .pi, ph = Double(j) / Double(segments) * 2 * .pi
            return SIMD3(sin(th) * cos(ph), cos(th), sin(th) * sin(ph))
        }
        // UVs run once around (u) and pole to pole (v), so a pictured material's preview shows its picture
        func put(_ i: Int, _ j: Int) {
            let n = vtx(i, j), p = center + n * radius
            pos += [Float(p.x), Float(p.y), Float(p.z)]; nrm += [Float(n.x), Float(n.y), Float(n.z)]
            uv += [Float(j) / Float(segments), 1 - Float(i) / Float(rings)]
        }
        for i in 0 ..< rings {
            for j in 0 ..< segments {
                if i > 0 { put(i, j); put(i, j + 1); put(i + 1, j) }           // outward winding seen from outside
                if i < rings - 1 { put(i + 1, j); put(i, j + 1); put(i + 1, j + 1) }
            }
        }
        var root = JSONObject()
        root["v"] = .num(1)
        root["parts"] = .array([])
        let doc = try RendreDocument(root: root)
        var part = RendrePart(name: "swatch", mesh: RendreMesh(positions: RendreGeometry(values: pos), normals: RendreGeometry(values: nrm), uv: RendreGeometry(values: uv)),
                              material: material.map(jsonObject))
        part.nrmFlat = false
        doc.parts = [part]
        var cam = RendreCamera()
        cam.position = cameraPosition; cam.target = center; cam.fovDegrees = fovDegrees
        doc.camera = cam
        return doc
    }

    /// SHA-256 of the staging, the kernels' source and the material record (library fields, `group` dropped),
    /// as 32 hex digits: a change to any of them names a new file. A row that splits light (`splitsLight`) traces
    /// differently under Preferences › Advanced dispersion (u[44]), so its key names the mode it was traced in; every
    /// other row traces the same in both modes and keeps one key.
    public static func key(material m: Material, kernelDigest: String, dispersionAdvanced: Bool = false) -> String {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        let body = (try? enc.encode(m.fields.filter { $0.key != "group" })) ?? Data()
        var h = SHA256()
        h.update(data: Data("swatch-v1 \(pixels) \(samples) \(radius) \(fovDegrees) \(fill) \(rings)x\(segments) studio \(kernelDigest)\n".utf8))
        if splitsLight(m) { h.update(data: Data("dispersion \(dispersionAdvanced ? "advanced" : "basic")\n".utf8)) }
        h.update(data: body)
        return h.finalize().prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// A row with spectral dispersion (an Abbe number or a dispersion amount, as MaterialPack packs it): the only rows
    /// u[44] changes.
    public static func splitsLight(_ m: Material) -> Bool {
        func num(_ k: String) -> Double { if case .number(let v)? = m.fields[k] { return v }; return 0 }
        return num("abbe") > 0 || num("dispersion") > 0
    }

    public static func digest(_ sources: [Data]) -> String {
        var h = SHA256()
        for s in sources { h.update(data: s) }
        return h.finalize().prefix(8).map { String(format: "%02x", $0) }.joined()
    }
}

/// RendreShared's value type as RendreDoc's JSON (the inverse of shadingValue).
func jsonValue(_ v: JSONValue) -> JSON {
    switch v {
    case .null: return .null
    case .bool(let b): return .bool(b)
    case .number(let n): return .num(n)
    case .string(let s): return .string(s)
    case .array(let a): return .array(a.map(jsonValue))
    case .object(let o):
        var r = JSONObject()
        for k in o.keys.sorted() { r[k] = jsonValue(o[k]!) }
        return .object(r)
    }
}

public func jsonObject(_ o: [String: JSONValue]) -> JSONObject {
    var r = JSONObject()
    for k in o.keys.sorted() { r[k] = jsonValue(o[k]!) }
    return r
}

extension Material {
    /// The record rendreSerializeFile writes as a part's `mat` for a library swatch: the rtMats entry
    /// (its fields, without this edition's `group` provenance key) with isLibrary.
    public var savedRecord: JSONObject {
        var f = fields.filter { $0.key != "group" }
        f["isLibrary"] = .bool(true)
        return jsonObject(f)
    }
}
