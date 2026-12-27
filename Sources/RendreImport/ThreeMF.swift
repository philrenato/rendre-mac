// 3MF (parse3MFParts): the zip's model part (named by _rels/.rels, else 3D/3dmodel.model), each <object>'s mesh,
// one part per <build> item under its transform (every object untransformed when there is no build), the <model>'s
// unit (millimeter by the core spec when absent). Positions are taken as written, with no up-axis swap, as the web
// edition takes them. Components (objects made of objects) are not read, as the web's reader does not read them.
import Compression
import Foundation

extension Mesh {
    /// Millimeters per unit for 3MF's unit names (RT_SRC_MM).
    static let threeMFUnits: [String: Double] = ["micron": 0.001, "millimeter": 1, "centimeter": 10, "inch": 25.4, "foot": 304.8, "meter": 1000]

    static func load3MF(_ data: Data, name: String) throws -> Mesh {
        let zip = try ZipArchive(data)
        var modelPath = "3D/3dmodel.model"
        if let rels = try zip.file("_rels/.rels"), let t = RelsTarget.find(rels) { modelPath = t.hasPrefix("/") ? String(t.dropFirst()) : t }
        guard let xml = try zip.file(modelPath) ?? zip.file("3D/3dmodel.model") else { throw MeshImportError.malformed("no 3D/3dmodel.model inside this .3mf") }
        let model = ThreeMFModel()
        let p = XMLParser(data: xml)
        p.delegate = model
        guard p.parse() else { throw MeshImportError.malformed("3MF model XML: \(p.parserError.map { "\($0)" } ?? "unreadable")") }
        var positions: [Float] = [], parts: [MeshPart] = []
        func emit(_ id: String, _ m: [Double]?, _ partName: String) {
            guard let o = model.objects[id] else { return }
            let first = positions.count / 9
            positions.reserveCapacity(positions.count + o.tris.count * 9)
            for t in o.tris {
                for vi in t {
                    guard vi >= 0, vi < o.verts.count / 3 else { positions += [0, 0, 0]; continue }
                    var x = o.verts[vi * 3], y = o.verts[vi * 3 + 1], z = o.verts[vi * 3 + 2]
                    if let m {   // 3 row-vector axes and a translation (core spec §4.1.2)
                        (x, y, z) = (x * m[0] + y * m[3] + z * m[6] + m[9], x * m[1] + y * m[4] + z * m[7] + m[10], x * m[2] + y * m[5] + z * m[8] + m[11])
                    }
                    positions += [Float(x), Float(y), Float(z)]
                }
            }
            let n = positions.count / 9 - first
            if n > 0 { parts.append(MeshPart(name: partName, firstTriangle: first, triangleCount: n)) }
        }
        // an object placed many times costs its triangles each time: counted before any is written, to glTF's limits
        let placed = model.items.isEmpty ? model.order : model.items.map(\.object)
        guard placed.count <= maxParts else { throw MeshImportError.malformed("3MF: more than \(maxParts) parts") }
        var total = 0
        for id in placed {
            total += model.objects[id]?.tris.count ?? 0
            guard total <= maxTriangles else { throw MeshImportError.malformed("3MF: more than \(maxTriangles) triangles") }
        }
        if model.items.isEmpty {
            for (i, id) in model.order.enumerated() { emit(id, nil, "part \(i + 1)") }
        } else {
            for (i, it) in model.items.enumerated() { emit(it.object, it.transform, "part \(i + 1)") }
        }
        var mesh = Mesh(name: name, positions: positions)
        mesh.parts = parts
        mesh.normals = [Float](repeating: 0, count: positions.count)
        positions.withUnsafeBufferPointer { pb in
            mesh.normals.withUnsafeMutableBufferPointer { nb in fillFlatNormals(pb, nb, first: 0, count: positions.count / 9) }
        }
        mesh.metersPerUnit = (threeMFUnits[model.unit.lowercased()] ?? 1) / 1000
        return mesh
    }
}

/// The <model>: objects (id → vertices, triangles), their order, the build items, the unit.
private final class ThreeMFModel: NSObject, XMLParserDelegate {
    struct Object { var verts: [Double] = []; var tris: [[Int]] = [] }
    var objects: [String: Object] = [:], order: [String] = []
    var items: [(object: String, transform: [Double]?)] = []
    var unit = "millimeter"
    private var current: String?, inBuild = false

    func parser(_ p: XMLParser, didStartElement e: String, namespaceURI: String?, qualifiedName: String?, attributes a: [String: String]) {
        switch local(e) {
        case "model": if let u = a["unit"] { unit = u }
        case "object": if let id = a["id"] { current = id; objects[id] = Object(); order.append(id) }
        case "vertex":
            guard let id = current else { return }
            objects[id]!.verts += [Double(a["x"] ?? "") ?? 0, Double(a["y"] ?? "") ?? 0, Double(a["z"] ?? "") ?? 0]
        case "triangle":
            guard let id = current else { return }
            objects[id]!.tris.append([Int(a["v1"] ?? "") ?? -1, Int(a["v2"] ?? "") ?? -1, Int(a["v3"] ?? "") ?? -1])
        case "build": inBuild = true
        case "item":
            guard inBuild, let o = a["objectid"] else { return }
            let v = (a["transform"] ?? "").split(whereSeparator: \.isWhitespace).compactMap { Double($0) }
            items.append((o, v.count == 12 ? v : nil))
        default: break
        }
    }
    func parser(_ p: XMLParser, didEndElement e: String, namespaceURI: String?, qualifiedName: String?) {
        switch local(e) {
        case "object": current = nil
        case "build": inBuild = false
        default: break
        }
    }
    private func local(_ e: String) -> String { e.split(separator: ":").last.map(String.init) ?? e }
}

/// _rels/.rels: the target of the relationship whose type ends in 3dmodel.
private final class RelsTarget: NSObject, XMLParserDelegate {
    var target: String?
    static func find(_ d: Data) -> String? { let r = RelsTarget(); let p = XMLParser(data: d); p.delegate = r; p.parse(); return r.target }
    func parser(_ p: XMLParser, didStartElement e: String, namespaceURI: String?, qualifiedName: String?, attributes a: [String: String]) {
        if target == nil, e.hasSuffix("Relationship"), (a["Type"] ?? "").lowercased().hasSuffix("3dmodel") { target = a["Target"] }
    }
}

/// A zip read from its central directory: stored and deflated entries, every size and offset checked.
struct ZipArchive {
    private let data: Data
    private var entries: [String: (method: UInt16, size: Int, packed: Int, offset: Int)] = [:]
    /// Entry names in central-directory order.
    private(set) var names: [String] = []

    init(_ d: Data) throws {
        data = d
        let n = d.count
        guard n >= 22 else { throw MeshImportError.malformed("not a zip") }
        func u16(_ o: Int) -> Int { o + 2 <= n ? Int(d[d.startIndex + o]) | Int(d[d.startIndex + o + 1]) << 8 : -1 }
        func u32(_ o: Int) -> Int { o + 4 <= n ? u16(o) | u16(o + 2) << 16 : -1 }
        var eocd = -1
        for o in stride(from: n - 22, through: max(0, n - 22 - 65_535), by: -1) where u32(o) == 0x0605_4b50 { eocd = o; break }
        guard eocd >= 0 else { throw MeshImportError.malformed("not a zip (no end of central directory)") }
        let count = u16(eocd + 10)
        var o = u32(eocd + 16)
        for _ in 0 ..< max(0, count) {
            guard o >= 0, o + 46 <= n, u32(o) == 0x0201_4b50 else { throw MeshImportError.malformed("zip central directory") }
            let method = UInt16(u16(o + 10)), packed = u32(o + 20), size = u32(o + 24)
            let nameLen = u16(o + 28), extra = u16(o + 30), comment = u16(o + 32), local = u32(o + 42)
            guard o + 46 + nameLen <= n else { throw MeshImportError.malformed("zip entry name") }
            let name = String(decoding: d[(d.startIndex + o + 46) ..< (d.startIndex + o + 46 + nameLen)], as: UTF8.self)
            entries[name] = (method, size, packed, local); names.append(name)
            o += 46 + nameLen + extra + comment
        }
    }

    /// An entry's bytes, nil when the archive has no such entry.
    func file(_ name: String) throws -> Data? {
        guard let e = entries[name] ?? entries.first(where: { $0.key.lowercased() == name.lowercased() })?.value else { return nil }
        let n = data.count
        func u16(_ o: Int) -> Int { o + 2 <= n ? Int(data[data.startIndex + o]) | Int(data[data.startIndex + o + 1]) << 8 : -1 }
        guard e.offset >= 0, e.offset + 30 <= n, u16(e.offset) == 0x4b50 else { throw MeshImportError.malformed("zip local header") }
        let start = e.offset + 30 + u16(e.offset + 26) + u16(e.offset + 28)
        guard start >= 0, e.packed >= 0, start + e.packed <= n, e.size >= 0, e.size <= 1 << 31 else { throw MeshImportError.malformed("zip entry bounds") }
        let raw = data[(data.startIndex + start) ..< (data.startIndex + start + e.packed)]
        switch e.method {
        case 0: return Data(raw)
        case 8:
            if e.size == 0 { return Data() }
            var out = Data(count: e.size)
            let got = out.withUnsafeMutableBytes { ob in
                raw.withUnsafeBytes { ib in
                    compression_decode_buffer(ob.bindMemory(to: UInt8.self).baseAddress!, e.size, ib.bindMemory(to: UInt8.self).baseAddress!, e.packed, nil, COMPRESSION_ZLIB)
                }
            }
            guard got == e.size else { throw MeshImportError.malformed("zip entry \(name) did not inflate") }
            return out
        default: throw MeshImportError.malformed("zip method \(e.method)")
        }
    }
}
