import Foundation
import simd

extension Mesh {
    /// KHR_texture_transform is applied to TEXCOORD_0 at import; false reads the UVs as stored (a gate's red run).
    nonisolated(unsafe) public static var applyTextureTransform = true

    /// GLB: 12-byte header, JSON chunk, optional BIN chunk. The BIN chunk is read in place from
    /// the mapped file.
    public static func loadGLB(_ data: Data, name: String) throws -> Mesh {
        guard data.count >= 20 else { throw MeshImportError.malformed("GLB shorter than its header") }
        func u32(_ o: Int) -> UInt32 { data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: o, as: UInt32.self).littleEndian } }
        guard u32(0) == 0x4654_6C67 else { throw MeshImportError.malformed("not a .glb") }
        let len = min(Int(u32(8)), data.count)
        var off = 12
        var json: [String: Any]?
        var bin: Range<Int>?
        while off + 8 <= len {
            let clen = Int(u32(off)), ctype = u32(off + 4)
            let r = (off + 8)..<min(off + 8 + clen, len)
            if ctype == 0x4E4F_534A {
                json = try JSONSerialization.jsonObject(with: data.subdata(in: r)) as? [String: Any]
            } else if ctype == 0x004E_4942, bin == nil {
                bin = r
            }
            off += 8 + ((clen + 3) & ~3)
        }
        guard let json else { throw MeshImportError.malformed("glb: no JSON chunk") }
        let buffers: [Data] = bin.map { [data.subdata(in: $0)] } ?? []
        return try gltfMesh(json, buffers: buffers, name: name, baseURL: nil)
    }

    /// glTF JSON with buffers as base64 data: URIs or files beside it.
    public static func loadGLTF(_ data: Data, name: String, baseURL: URL) throws -> Mesh {
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw MeshImportError.malformed("gltf: top level is not an object")
        }
        var buffers: [Data] = []
        for b in (json["buffers"] as? [[String: Any]]) ?? [] {
            guard let uri = b["uri"] as? String else { buffers.append(Data()); continue }
            if uri.hasPrefix("data:") {
                guard let comma = uri.firstIndex(of: ","), let d = Data(base64Encoded: String(uri[uri.index(after: comma)...])) else {
                    throw MeshImportError.malformed("gltf: bad data URI")
                }
                buffers.append(d)
            } else {
                guard let u = resource(uri, baseURL) else { throw MeshImportError.malformed("gltf: buffer uri \(uri) is not a relative path") }
                do { buffers.append(try Data(contentsOf: u, options: .alwaysMapped)) }
                catch { throw MeshImportError.malformed("gltf: buffer \(u.lastPathComponent) is missing beside the file") }
            }
        }
        return try gltfMesh(json, buffers: buffers, name: name, baseURL: baseURL)
    }

    /// A relative uri (percent-encoded) in the .gltf's folder or below it; nil for a scheme, an absolute path, or one that leaves.
    static func resource(_ uri: String, _ base: URL) -> URL? {
        let path = uri.removingPercentEncoding ?? uri
        guard !path.contains("://") else { return nil }
        return sidecar(path, in: base)
    }

    /// A file a model names, inside the model's folder or below it, by name and by where a link really leads; else nil.
    /// The name comes from the file, and what a scene reads can leave the machine when the scene is saved and shared.
    static func sidecar(_ rel: String, in base: URL) -> URL? {
        guard !rel.isEmpty, !rel.hasPrefix("/"), !rel.hasPrefix("~"), !rel.contains("\0") else { return nil }
        let root = base.standardizedFileURL.resolvingSymlinksInPath().path
        let u = base.appendingPathComponent(rel).standardizedFileURL
        let real = u.resolvingSymlinksInPath().path
        guard real == root || real.hasPrefix(root.hasSuffix("/") ? root : root + "/") else { return nil }
        return u
    }

    /// Scene nodes walked with world transforms; every triangle primitive (mode 4) of every mesh
    /// node becomes one part. Indexed and non-indexed; normals by the inverse-transpose and
    /// renormalized; primitives without NORMAL get flat normals when any primitive has them.
    /// No axis swap (glTF is Y-up), no winding change under a mirroring transform (as the web).
    /// Every index, count, offset and size read from the file is checked (non-negative, in range, overflow-checked)
    /// before a read or an allocation: a malformed file throws, it never traps.
    static func gltfMesh(_ json: [String: Any], buffers: [Data], name: String, baseURL: URL?) throws -> Mesh {
        let accessors = (json["accessors"] as? [[String: Any]]) ?? []
        let views = (json["bufferViews"] as? [[String: Any]]) ?? []
        let meshes = (json["meshes"] as? [[String: Any]]) ?? []
        let nodes = (json["nodes"] as? [[String: Any]]) ?? []
        let materials = (json["materials"] as? [[String: Any]]) ?? []
        let textures = (json["textures"] as? [[String: Any]]) ?? []
        let images = (json["images"] as? [[String: Any]]) ?? []
        let skins = (json["skins"] as? [[String: Any]]) ?? []
        let animations = (json["animations"] as? [[String: Any]]) ?? []

        func num(_ a: Any?) -> Double? { (a as? NSNumber)?.doubleValue }
        func int(_ a: Any?) -> Int? { (a as? NSNumber)?.intValue }

        struct Acc { var data: [Float]; var count: Int; var ncomp: Int; var asTuple: (data: [Float], count: Int, ncomp: Int) { (data, count, ncomp) } }
        func bad(_ m: String) -> MeshImportError { .malformed("gltf: " + m) }
        /// Sum and product that throw instead of overflowing.
        func add(_ a: Int, _ b: Int) throws -> Int { let (r, o) = a.addingReportingOverflow(b); if o { throw bad("size overflows") }; return r }
        func mul(_ a: Int, _ b: Int) throws -> Int { let (r, o) = a.multipliedReportingOverflow(by: b); if o { throw bad("size overflows") }; return r }
        func nonNeg(_ v: Int?, _ what: String) throws -> Int? { if let v, v < 0 { throw bad("negative \(what)") }; return v }
        let bufferBytes = buffers.reduce(0) { $0 + $1.count }
        let csizes: [Int: Int] = [5120: 1, 5121: 1, 5122: 2, 5123: 2, 5125: 4, 5126: 4]
        let ncomps: [String: Int] = ["SCALAR": 1, "VEC2": 2, "VEC3": 3, "VEC4": 4, "MAT2": 4, "MAT3": 9, "MAT4": 16]
        /// A bufferView's bytes as (buffer, first byte, length, stride), checked against its buffer.
        func view(_ i: Int) throws -> (buf: Int, start: Int, len: Int, stride: Int?) {
            guard i >= 0, i < views.count else { throw bad("bufferView \(i) out of range") }
            let bv = views[i]
            let bi = try nonNeg(int(bv["buffer"]), "buffer") ?? 0
            guard bi < buffers.count else { throw bad("buffer \(bi) out of range") }
            let o = try nonNeg(int(bv["byteOffset"]), "byteOffset") ?? 0, n = try nonNeg(int(bv["byteLength"]), "byteLength") ?? 0
            guard try add(o, n) <= buffers[bi].count else { throw bad("bufferView \(i) runs past its buffer") }
            return (bi, o, n, try nonNeg(int(bv["byteStride"]), "byteStride"))
        }
        /// One value of component type `ct` at byte `p` (the caller has checked the bytes are there).
        func load(_ raw: UnsafeRawBufferPointer, _ ct: Int, _ p: Int, _ normalized: Bool) -> Float {
            switch ct {
            case 5126: return raw.loadUnaligned(fromByteOffset: p, as: Float.self)
            case 5125: return Float(raw.loadUnaligned(fromByteOffset: p, as: UInt32.self))
            case 5123: let v = Float(raw.loadUnaligned(fromByteOffset: p, as: UInt16.self)); return normalized ? v / 65535 : v
            case 5122: let v = Float(raw.loadUnaligned(fromByteOffset: p, as: Int16.self)); return normalized ? max(v / 32767, -1) : v
            case 5121: let v = Float(raw[p]); return normalized ? v / 255 : v
            default: let v = Float(Int8(bitPattern: raw[p])); return normalized ? max(v / 127, -1) : v
            }
        }
        /// An accessor's layout: its view's bytes, the first byte, the stride and the element shape, all checked.
        func layout(_ ai: Int) throws -> (a: [String: Any], ct: Int, csize: Int, ncomp: Int, count: Int, src: (buf: Int, start: Int, stride: Int)?) {
            guard ai >= 0, ai < accessors.count else { throw bad("accessor \(ai) out of range") }
            let a = accessors[ai]
            let ct = int(a["componentType"]) ?? 5126
            guard let csize = csizes[ct] else { throw bad("accessor \(ai) has component type \(ct)") }
            guard let ncomp = ncomps[a["type"] as? String ?? ""] else { throw bad("accessor \(ai) has type \(a["type"] ?? "none")") }
            let count = try nonNeg(int(a["count"]), "count") ?? 0
            guard try mul(count, ncomp) <= 400_000_000 else { throw bad("accessor \(ai) is larger than Rendre reads") }
            guard let bvi = int(a["bufferView"]) else {
                // zero-filled (sparse or not): no bytes back it, so its size is held to the file's
                guard count * ncomp <= max(1 << 16, bufferBytes) else { throw bad("accessor \(ai) has no bufferView and \(count) elements") }
                return (a, ct, csize, ncomp, count, nil)
            }
            let v = try view(bvi)
            let elem = csize * ncomp
            let stride = v.stride ?? elem
            guard stride >= elem else { throw bad("accessor \(ai) has a stride shorter than its element") }
            let start = try add(v.start, try nonNeg(int(a["byteOffset"]), "byteOffset") ?? 0)
            let end = count == 0 ? start : try add(try add(start, try mul(count - 1, stride)), elem)
            guard end <= v.start + v.len else { throw bad("accessor \(ai) runs past its bufferView") }
            return (a, ct, csize, ncomp, count, (v.buf, start, stride))
        }
        func readAccessor(_ ai: Int) throws -> Acc {
            let L = try layout(ai)
            let normalized = (L.a["normalized"] as? Bool) ?? false
            var out = [Float](repeating: 0, count: L.count * L.ncomp)
            if let src = L.src {
                buffers[src.buf].withUnsafeBytes { raw in
                    out.withUnsafeMutableBufferPointer { o in
                        for i in 0..<L.count {
                            let row = src.start + i * src.stride
                            for c in 0..<L.ncomp { o[i * L.ncomp + c] = load(raw, L.ct, row + c * L.csize, normalized) }
                        }
                    }
                }
            }
            if let sp = L.a["sparse"] as? [String: Any], let ix = sp["indices"] as? [String: Any], let vx = sp["values"] as? [String: Any] {
                let n = try nonNeg(int(sp["count"]), "sparse count") ?? 0
                guard n <= L.count else { throw bad("accessor \(ai) has more sparse entries than elements") }
                let ict = int(ix["componentType"]) ?? 5125
                guard [5121, 5123, 5125].contains(ict), let isz = csizes[ict] else { throw bad("sparse index type \(ict)") }
                let iv = try view(try nonNeg(int(ix["bufferView"]), "bufferView") ?? -1), vv = try view(try nonNeg(int(vx["bufferView"]), "bufferView") ?? -1)
                let i0 = try add(iv.start, try nonNeg(int(ix["byteOffset"]), "byteOffset") ?? 0)
                let v0 = try add(vv.start, try nonNeg(int(vx["byteOffset"]), "byteOffset") ?? 0)
                guard try add(i0, try mul(n, isz)) <= iv.start + iv.len,
                      try add(v0, try mul(try mul(n, L.ncomp), L.csize)) <= vv.start + vv.len else { throw bad("accessor \(ai)'s sparse data runs past its bufferView") }
                for k in 0..<n {
                    let target = buffers[iv.buf].withUnsafeBytes { Int(load($0, ict, i0 + k * isz, false)) }
                    guard target >= 0, target < L.count else { continue }
                    for c in 0..<L.ncomp {
                        out[target * L.ncomp + c] = buffers[vv.buf].withUnsafeBytes { load($0, L.ct, v0 + (k * L.ncomp + c) * L.csize, normalized) }
                    }
                }
            }
            return Acc(data: out, count: L.count, ncomp: L.ncomp)
        }
        /// An index accessor read as integers (a Float holds whole numbers only to 2^24).
        func readIndices(_ ai: Int) throws -> [Int] {
            let L = try layout(ai)
            guard L.ncomp == 1, [5121, 5123, 5125].contains(L.ct) else { throw bad("indices accessor \(ai) is not unsigned scalars") }
            guard let src = L.src else { return [Int](repeating: 0, count: L.count) }
            return buffers[src.buf].withUnsafeBytes { raw in
                (0..<L.count).map { i in
                    let p = src.start + i * src.stride
                    switch L.ct {
                    case 5125: return Int(raw.loadUnaligned(fromByteOffset: p, as: UInt32.self))
                    case 5123: return Int(raw.loadUnaligned(fromByteOffset: p, as: UInt16.self))
                    default: return Int(raw[p])
                    }
                }
            }
        }

        func material(_ mi: Int?) -> MeshMaterial? {
            guard let mi, mi >= 0, mi < materials.count else { return nil }
            let m = materials[mi]
            let pb = (m["pbrMetallicRoughness"] as? [String: Any]) ?? [:]
            var out = MeshMaterial(name: m["name"] as? String)
            if let f = pb["baseColorFactor"] as? [NSNumber], f.count >= 4 {
                out.baseColor = SIMD4(f[0].floatValue, f[1].floatValue, f[2].floatValue, f[3].floatValue)
            }
            if let v = num(pb["metallicFactor"]) { out.metallic = Float(v) }
            if let v = num(pb["roughnessFactor"]) { out.roughness = Float(v) }
            // a picture by texture slot, from a bufferView or a data: URI
            func picture(_ ref: Any?) -> (data: Data, mime: String, name: String?)? {
                guard let ti = int((ref as? [String: Any])?["index"]), ti >= 0, ti < textures.count,
                      let si = int(textures[ti]["source"]), si >= 0, si < images.count else { return nil }
                let im = images[si]
                var data: Data?, mime = im["mimeType"] as? String ?? "image/png"
                if let bvi = int(im["bufferView"]) {
                    if let v = try? view(bvi) { data = buffers[v.buf].subdata(in: v.start ..< v.start + v.len) }
                } else if let uri = im["uri"] as? String, uri.hasPrefix("data:"), let comma = uri.firstIndex(of: ",") {
                    data = Data(base64Encoded: String(uri[uri.index(after: comma)...]), options: .ignoreUnknownCharacters)
                    let head = uri[uri.index(uri.startIndex, offsetBy: 5) ..< comma]
                    mime = head.split(separator: ";").first.map(String.init) ?? "image/png"
                } else if let uri = im["uri"] as? String, let base = baseURL, let u = resource(uri, base) {
                    // a picture file beside the .gltf
                    data = try? Data(contentsOf: u)
                    if im["mimeType"] == nil { mime = ["jpg": "image/jpeg", "jpeg": "image/jpeg", "webp": "image/webp"][u.pathExtension.lowercased()] ?? "image/png" }
                }
                return data.map { ($0, mime, im["name"] as? String) }
            }
            if let p = picture(pb["baseColorTexture"]) { out.image = p.data; out.imageMime = p.mime; out.imageName = p.name ?? out.name ?? "texture" }
            if let p = picture(pb["metallicRoughnessTexture"]) { out.roughImage = p.data; out.roughMime = p.mime }
            if let p = picture(m["normalTexture"]) { out.normalImage = p.data; out.normalMime = p.mime }
            return out
        }

        /// KHR_texture_transform of a material's pictures, as uv' = offset + R(rotation) (scale * uv): the base color's,
        /// else the roughness map's, else the normal map's. The rendered pictures share one UV layout, so one transform
        /// serves them all; a transform naming another texCoord set is not ours to apply.
        func uvTransform(_ mi: Int?) -> ((Float, Float) -> (Float, Float))? {
            guard applyTextureTransform, let mi, mi >= 0, mi < materials.count else { return nil }
            let m = materials[mi], pb = (m["pbrMetallicRoughness"] as? [String: Any]) ?? [:]
            let refs = [pb["baseColorTexture"], pb["metallicRoughnessTexture"], m["normalTexture"]].compactMap { $0 as? [String: Any] }
            guard let ref = refs.first, let x = (ref["extensions"] as? [String: Any])?["KHR_texture_transform"] as? [String: Any] else { return nil }
            if (int(x["texCoord"]) ?? int(ref["texCoord"]) ?? 0) != 0 { return nil }
            let o = (x["offset"] as? [NSNumber])?.map(\.floatValue) ?? [0, 0]
            let s = (x["scale"] as? [NSNumber])?.map(\.floatValue) ?? [1, 1]
            let r = Float(num(x["rotation"]) ?? 0), c = cos(r), sn = sin(r)
            guard o.count >= 2, s.count >= 2 else { return nil }
            return { u, v in
                let su = u * s[0], sv = v * s[1]
                return (o[0] + c * su + sn * sv, o[1] - sn * su + c * sv)
            }
        }

        func local(_ node: [String: Any]) -> simd_float4x4 {
            if let m = node["matrix"] as? [NSNumber], m.count == 16 {
                let f = m.map { $0.floatValue }
                return simd_float4x4(columns: (SIMD4(f[0], f[1], f[2], f[3]), SIMD4(f[4], f[5], f[6], f[7]),
                                               SIMD4(f[8], f[9], f[10], f[11]), SIMD4(f[12], f[13], f[14], f[15])))
            }
            func vec(_ k: String, _ n: Int, _ d: [Float]) -> [Float] {
                guard let a = node[k] as? [NSNumber], a.count == n else { return d }
                let f = a.map(\.floatValue)
                return f.allSatisfy(\.isFinite) ? f : d
            }
            let t = vec("translation", 3, [0, 0, 0]), r = vec("rotation", 4, [0, 0, 0, 1]), s = vec("scale", 3, [1, 1, 1])
            let q = simd_quatf(ix: r[0], iy: r[1], iz: r[2], r: r[3])
            var m = simd_float4x4(simd_normalize(q))
            m.columns.0 *= s[0]; m.columns.1 *= s[1]; m.columns.2 *= s[2]
            m.columns.3 = SIMD4(t[0], t[1], t[2], 1)
            return m
        }

        var pos: [Float] = [], nrm: [Float] = [], uv: [Float] = []
        var parts: [MeshPart] = []
        var partHasN: [Bool] = []
        var anyN = false
        // skinned primitives: one rig per skin, one clock shared by every skinned part of the file
        var rigs: [Int: Rig?] = [:]
        var rigSettings: RigSettings?
        let rigId = "r" + String((0 ..< 7).map { _ in "0123456789abcdefghijklmnopqrstuvwxyz".randomElement()! })

        // A node has one parent (the node graph is a forest): each is walked once, so shared or cyclic children
        // cannot multiply the walk.
        var walked = [Bool](repeating: false, count: nodes.count)
        func walk(_ ni: Int, _ parent: simd_float4x4, _ depth: Int) throws {
            guard ni >= 0, ni < nodes.count, depth < 256, !walked[ni] else { return }
            walked[ni] = true
            let node = nodes[ni]
            let world = parent * local(node)
            if let mi = int(node["mesh"]), mi >= 0, mi < meshes.count {
                let mesh = meshes[mi]
                let prims = (mesh["primitives"] as? [[String: Any]]) ?? []
                let upper = simd_float3x3(SIMD3(world.columns.0.x, world.columns.0.y, world.columns.0.z),
                                          SIMD3(world.columns.1.x, world.columns.1.y, world.columns.1.z),
                                          SIMD3(world.columns.2.x, world.columns.2.y, world.columns.2.z))
                let nmat = upper.inverse.transpose
                for (pj, prim) in prims.enumerated() {
                    if let mode = int(prim["mode"]), mode != 4 { continue }
                    let attrs = (prim["attributes"] as? [String: Any]) ?? [:]
                    guard let pi = int(attrs["POSITION"]) else { continue }
                    let P = try readAccessor(pi)
                    guard P.ncomp == 3 else { throw bad("POSITION accessor \(pi) is not VEC3") }
                    let N = try int(attrs["NORMAL"]).map(readAccessor).flatMap { $0.ncomp == 3 ? $0 : nil }
                    let TC = try int(attrs["TEXCOORD_0"]).map(readAccessor)
                    let xf = TC == nil ? nil : uvTransform(int(prim["material"]))
                    // a skinned primitive: the skinned node's own transform is ignored (the joints place it); it lands in the
                    // first frame of its clip, and plays the file's animations
                    if let si = int(node["skin"]), si >= 0, si < skins.count, let ji = int(attrs["JOINTS_0"]), let wi = int(attrs["WEIGHTS_0"]) {
                        if rigs[si] == nil { rigs[si] = .some(try Rig.fromGltf(nodes: nodes, skin: skins[si], animations: animations) { try readAccessor($0).asTuple }) }
                        if let rig = rigs[si] ?? nil {
                            let idx = try int(prim["indices"]).map(readIndices)
                            let J = try readAccessor(ji), W = try readAccessor(wi)
                            var geo = RigGeo.make(P: P.data, N: N?.data, J: (J.data, J.ncomp), W: (W.data, W.ncomp), idx: idx)
                            if geo.tri.count % 3 != 0 { geo.tri.removeLast(geo.tri.count % 3) }
                            guard geo.tri.allSatisfy({ Int($0) < geo.nV }) else { throw MeshImportError.malformed("index past POSITION count \(geo.nV)") }
                            if rigSettings == nil, !rig.anims.isEmpty {
                                let c0 = rig.defaultClip, n0 = Rig.clipN(rig.anims[c0].dur)
                                rigSettings = RigSettings(range: [0, n0 - 1], speed: 1, offset: 0, fit: "loop", clip: c0)
                            }
                            let clip = RigClip(rig: rig, geo: geo, cur: rigSettings?.clip ?? 0, rigId: rigId)
                            let (rp, rn) = clip.meshAt(0)   // the part lands in the first frame of its clip (the rest pose when the file has none)
                            let nT = geo.tri.count / 3
                            let first = pos.count / 9
                            pos += rp; nrm += rn.isEmpty ? [Float](repeating: 0, count: rp.count) : rn
                            for k in 0 ..< nT * 3 {
                                if let TC, TC.ncomp >= 2 {
                                    let vi = Int(geo.tri[k])
                                    var (u, w) = (TC.data[vi * TC.ncomp], TC.data[vi * TC.ncomp + 1])
                                    if let xf { (u, w) = xf(u, w) }
                                    uv.append(u); uv.append(w)
                                } else { uv.append(0); uv.append(0) }
                            }
                            if geo.restN != nil { anyN = true }
                            let base = (node["name"] as? String) ?? (mesh["name"] as? String) ?? "mesh \(mi)"
                            var part = MeshPart(name: base + (prims.count > 1 ? " /\(pj + 1)" : ""),
                                                firstTriangle: first, triangleCount: nT, material: material(int(prim["material"])), hasUV: TC != nil)
                            if !rig.anims.isEmpty, let rigSettings { part.rig = RigAttachment(clip: clip, settings: rigSettings) }
                            parts.append(part)
                            partHasN.append(geo.restN != nil)
                            continue
                        }
                    }
                    let idx = try int(prim["indices"]).map(readIndices)
                    let nT = (idx?.count ?? P.count) / 3
                    let first = pos.count / 9
                    pos.reserveCapacity(pos.count + nT * 9)
                    nrm.reserveCapacity(nrm.count + nT * 9)
                    for t in 0..<nT {
                        for v in 0..<3 {
                            let k = t * 3 + v
                            let vi = idx.map { $0[k] } ?? k
                            guard vi < P.count else { throw MeshImportError.malformed("index \(vi) past POSITION count \(P.count)") }
                            let p = world * SIMD4(P.data[vi * 3], P.data[vi * 3 + 1], P.data[vi * 3 + 2], 1)
                            pos.append(p.x); pos.append(p.y); pos.append(p.z)
                            if let N, vi < N.count {
                                var n = nmat * SIMD3(N.data[vi * 3], N.data[vi * 3 + 1], N.data[vi * 3 + 2])
                                let l = simd_length(n); if l > 0 { n /= l }
                                nrm.append(n.x); nrm.append(n.y); nrm.append(n.z)
                            } else { nrm.append(0); nrm.append(0); nrm.append(0) }
                            if let TC, vi < TC.count, TC.ncomp >= 2 {
                                var (u, w) = (TC.data[vi * TC.ncomp], TC.data[vi * TC.ncomp + 1])
                                if let xf { (u, w) = xf(u, w) }
                                uv.append(u); uv.append(w)
                            }
                            else { uv.append(0); uv.append(0) }
                        }
                    }
                    if N != nil { anyN = true }
                    let base = (node["name"] as? String) ?? (mesh["name"] as? String) ?? "mesh \(mi)"
                    parts.append(MeshPart(name: base + (prims.count > 1 ? " /\(pj + 1)" : ""),
                                          firstTriangle: first, triangleCount: nT, material: material(int(prim["material"])), hasUV: TC != nil))
                    partHasN.append(N != nil)
                }
            }
            for c in (node["children"] as? [NSNumber]) ?? [] { try walk(c.intValue, world, depth + 1) }
        }

        let scenes = (json["scenes"] as? [[String: Any]]) ?? []
        let roots: [Int]
        if !scenes.isEmpty {
            let si = max(0, min(int(json["scene"]) ?? 0, scenes.count - 1))
            roots = ((scenes[si]["nodes"] as? [NSNumber]) ?? []).map { $0.intValue }
        } else {
            var child = [Bool](repeating: false, count: nodes.count)
            for n in nodes { for c in (n["children"] as? [NSNumber]) ?? [] where c.intValue >= 0 && c.intValue < nodes.count { child[c.intValue] = true } }
            roots = (0..<nodes.count).filter { !child[$0] }
        }
        for r in roots { try walk(r, matrix_identity_float4x4, 0) }

        if !anyN { nrm = [] } else {
            pos.withUnsafeBufferPointer { pb in
                nrm.withUnsafeMutableBufferPointer { nb in
                    for (k, p) in parts.enumerated() where !partHasN[k] {
                        fillFlatNormals(pb, nb, first: p.firstTriangle, count: p.triangleCount)
                    }
                }
            }
        }
        var m = Mesh(name: name, positions: pos, normals: nrm)
        m.parts = parts
        if parts.contains(where: \.hasUV) { m.uv = uv }
        m.metersPerUnit = 1
        return m
    }
}
