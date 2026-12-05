// USD (.usdz, .usda, .usdc, .usd) through Model I/O, which reads the binary Crate layer as well as the ASCII one (the
// web's parseUSDZParts reads ASCII only). One part per Mesh prim, in world space (MDLTransform.globalTransform at
// time 0), named by its Xform when that Xform holds this one mesh (Blender writes object → Xform, data → Mesh). A
// stage stated Z-up turns Y-up as STL does, (x, y, z) → (x, z, −y). Units: an ASCII root layer's metersPerUnit;
// a Crate layer's is not exposed by Model I/O, so the file is taken as carrying no unit.
import Foundation
import ModelIO

extension Mesh {
    static let usdExtensions: Set<String> = ["usdz", "usda", "usdc", "usd"]

    static func loadUSD(_ url: URL, name: String) throws -> Mesh {
        let asset = MDLAsset(url: url, vertexDescriptor: nil, bufferAllocator: nil)
        guard asset.count > 0 else { throw MeshImportError.malformed("not a readable USD stage") }
        let zUp = asset.upAxis.z > 0.5
        var positions: [Float] = [], normals: [Float] = [], parts: [MeshPart] = []
        func emit(_ m: MDLMesh) {
            guard let pa = m.vertexAttributeData(forAttributeNamed: MDLVertexAttributePosition, as: .float3) else { return }
            let na = m.vertexAttributeData(forAttributeNamed: MDLVertexAttributeNormal, as: .float3)
            let g = MDLTransform.globalTransform(with: m, atTime: 0)
            let nm = simd_float3x3(SIMD3(g.columns.0.x, g.columns.0.y, g.columns.0.z), SIMD3(g.columns.1.x, g.columns.1.y, g.columns.1.z),
                                   SIMD3(g.columns.2.x, g.columns.2.y, g.columns.2.z)).inverse.transpose
            let flip = nm.determinant < 0   // a mirroring transform turns the winding
            func vtx(_ i: Int) -> (SIMD3<Float>, SIMD3<Float>?) {
                let p = (pa.dataStart + i * pa.stride).assumingMemoryBound(to: Float.self)
                var w = g * SIMD4(p[0], p[1], p[2], 1)
                if zUp { w = SIMD4(w.x, w.z, -w.y, 1) }
                guard let na else { return (SIMD3(w.x, w.y, w.z), nil) }
                let q = (na.dataStart + i * na.stride).assumingMemoryBound(to: Float.self)
                var n = nm * SIMD3(q[0], q[1], q[2])
                if zUp { n = SIMD3(n.x, n.z, -n.y) }
                let l = (n * n).sum().squareRoot()
                return (SIMD3(w.x, w.y, w.z), l > 0 ? n / l : nil)
            }
            let first = positions.count / 9
            for case let s as MDLSubmesh in m.submeshes ?? [] where s.geometryType == .triangles {
                let ib = s.indexBuffer.map()
                let n = s.indexCount
                func index(_ k: Int) -> Int {
                    switch s.indexType {
                    case .uInt8: return Int(ib.bytes.load(fromByteOffset: k, as: UInt8.self))
                    case .uInt16: return Int(ib.bytes.load(fromByteOffset: k * 2, as: UInt16.self))
                    default: return Int(ib.bytes.load(fromByteOffset: k * 4, as: UInt32.self))
                    }
                }
                var t = 0
                while t + 2 < n {
                    var c = [index(t), index(t + 1), index(t + 2)]
                    t += 3
                    guard c.allSatisfy({ $0 >= 0 && $0 < m.vertexCount }) else { continue }
                    if flip { c.swapAt(1, 2) }
                    let v = c.map(vtx)
                    for (p, _) in v { positions += [p.x, p.y, p.z] }
                    if v.allSatisfy({ $0.1 != nil }) { for (_, q) in v { normals += [q!.x, q!.y, q!.z] } }
                    else {
                        let e = simd_cross3(v[1].0 - v[0].0, v[2].0 - v[0].0), l = (e * e).sum().squareRoot()
                        let f = l > 0 ? e / l : SIMD3<Float>(0, 1, 0)
                        for _ in 0 ..< 3 { normals += [f.x, f.y, f.z] }
                    }
                }
            }
            let count = positions.count / 9 - first
            guard count > 0 else { return }
            var partName = m.name
            if let p = m.parent, p.parent != nil, p.children.objects.filter({ $0 is MDLMesh }).count == 1, !p.name.isEmpty { partName = p.name }
            parts.append(MeshPart(name: partName.isEmpty ? "part \(parts.count + 1)" : partName, firstTriangle: first, triangleCount: count,
                                  material: usdMaterial(m)))
        }
        func walk(_ o: MDLObject) {
            if let m = o as? MDLMesh { emit(m) }
            for c in o.children.objects { walk(c) }
        }
        for i in 0 ..< asset.count { walk(asset.object(at: i)) }
        guard !positions.isEmpty else { throw MeshImportError.malformed("no triangle meshes in this USD stage") }
        var mesh = Mesh(name: name, positions: positions, normals: normals)
        mesh.parts = parts
        if let mpu = usdaMetersPerUnit(url) { mesh.metersPerUnit = mpu }
        return mesh
    }

    /// A Mesh prim's first primvars:displayColor (linear, as USD stores it) as a color alone. Model I/O hands every
    /// submesh a stand-in material of black whether or not the stage binds one, so bound materials are not read.
    static func usdMaterial(_ m: MDLMesh) -> MeshMaterial? {
        guard let ca = m.vertexAttributeData(forAttributeNamed: MDLVertexAttributeColor, as: .float3), m.vertexCount > 0 else { return nil }
        let q = ca.dataStart.assumingMemoryBound(to: Float.self)
        var out = MeshMaterial(baseColor: SIMD4(q[0], q[1], q[2], 1), metallic: 0, roughness: 0.5)
        out.source = "usd"; out.colorOnly = true
        return out
    }

    /// The root layer's `metersPerUnit = x` when that layer is ASCII (a .usda, or a .usdz whose first .usd* entry is).
    static func usdaMetersPerUnit(_ url: URL) -> Double? {
        guard let data = try? Data(contentsOf: url, options: .alwaysMapped) else { return nil }
        var text: Data? = data
        if url.pathExtension.lowercased() == "usdz" {
            guard let zip = try? ZipArchive(data), let root = zip.names.first(where: { $0.lowercased().range(of: #"\.usd[ac]?$"#, options: .regularExpression) != nil })
            else { return nil }
            text = try? zip.file(root)
        }
        guard let t = text, t.count >= 5, String(decoding: t.prefix(5), as: UTF8.self) == "#usda" else { return nil }
        let head = String(decoding: t.prefix(65_536), as: UTF8.self)
        guard let r = head.range(of: #"metersPerUnit\s*=\s*[-+0-9.eE]+"#, options: .regularExpression),
              let v = Double(head[r].split(separator: "=").last!.trimmingCharacters(in: .whitespaces)), v > 0 else { return nil }
        return v
    }
}
