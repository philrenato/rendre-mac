import Foundation
import simd

extension Mesh {
    /// KHR_texture_transform is applied to a part's UVs at import; false reads the UVs as stored (a gate's red run).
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
        for b in GX.objs(json["buffers"]) {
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
    public static func sidecar(_ rel: String, in base: URL) -> URL? {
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
    /// before a read or an allocation: a malformed file throws, it never traps. An empty entry in a list reads as one that says
    /// nothing, and what names it is refused.
    static func gltfMesh(_ json: [String: Any], buffers: [Data], name: String, baseURL: URL?) throws -> Mesh {
        if let packed = GX.arr(json["extensionsRequired"]).compactMap({ $0 as? String })
            .first(where: { ["KHR_draco_mesh_compression", "EXT_meshopt_compression", "KHR_meshopt_compression"].contains($0) }) {
            throw MeshImportError.packed(packed.contains("draco") ? "Draco" : "meshopt")
        }
        let asset = GX.obj(json["asset"]), assetExtras = GX.obj(asset["extras"])
        let marked = GX.number(assetExtras["round_trip"]) == 1, own = marked || (asset["generator"] as? String)?.hasPrefix("RENDRE") == true
        var extras = GLTFExtras()
        extras.variants = GX.arr(GX.obj(GX.obj(json["extensions"])["KHR_materials_variants"])["variants"]).prefix(256).enumerated()
            .map { GX.name(GX.obj($1)["name"]) ?? "Variant \($0 + 1)" }
        extras.environment = marked ? GX.number(GX.obj(assetExtras["environment"])["intensity"]).map { min(10, max(0, $0)) } : nil
        let accessors = GX.objs(json["accessors"])
        let views = GX.objs(json["bufferViews"])
        let meshes = GX.objs(json["meshes"])
        let nodes = GX.objs(json["nodes"])
        let materials = GX.objs(json["materials"])
        let textures = GX.objs(json["textures"])
        let images = GX.objs(json["images"])
        let skins = GX.objs(json["skins"])
        let animations = GX.objs(json["animations"])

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

        var notes: [String] = []
        func leftOut(_ s: String) { if !notes.contains(s) { notes.append(s) } }
        /// The image a texture stands for: the plain one, else the WebP one (the system reads both).
        func source(_ ti: Int) -> Int? {
            int(textures[ti]["source"]) ?? int(GX.obj(GX.obj(textures[ti]["extensions"])["EXT_texture_webp"])["source"])
        }
        var read: [Int: MeshMaterial] = [:]
        func material(_ mi: Int?) -> MeshMaterial? {
            guard let mi, mi >= 0, mi < materials.count else { return nil }
            if let done = read[mi] { return done }
            let m = materials[mi]
            let pb = (m["pbrMetallicRoughness"] as? [String: Any]) ?? [:]
            var out = MeshMaterial(gltf: m, own: own, marked: marked)
            // a picture by texture slot, from a bufferView or a data: URI
            func picture(_ ref: Any?) -> (data: Data, mime: String, name: String?)? {
                guard let ti = int((ref as? [String: Any])?["index"]), ti >= 0, ti < textures.count else { return nil }
                guard let si = source(ti), si >= 0, si < images.count else {
                    leftOut(GX.obj(textures[ti]["extensions"])["KHR_texture_basisu"] != nil ? Self.ktx2LeftOut : Self.pictureLeftOut)
                    return nil
                }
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
                if mime == "image/ktx2" || data?.starts(with: [0xAB, 0x4B, 0x54, 0x58, 0x20, 0x32, 0x30, 0xBB]) == true { leftOut(Self.ktx2LeftOut); return nil }
                if data == nil { leftOut(Self.pictureLeftOut) }
                return data.map { ($0, mime, im["name"] as? String) }
            }
            if let p = picture(pb["baseColorTexture"]) { out.image = p.data; out.imageMime = p.mime; out.imageName = p.name ?? out.name ?? "texture"
                out.look?.picture = int(GX.obj(pb["baseColorTexture"])["index"]).flatMap(source) }
            if let p = picture(pb["metallicRoughnessTexture"]) { out.roughImage = p.data; out.roughMime = p.mime }
            if let p = picture(m["normalTexture"]) { out.normalImage = p.data; out.normalMime = p.mime }
            read[mi] = out
            return out
        }

        /// KHR_materials_variants: the material a primitive wears in each variant that names one.
        func variantMaterials(_ prim: [String: Any]) -> [Int: MeshMaterial] {
            guard !extras.variants.isEmpty else { return [:] }
            var by: [Int: MeshMaterial] = [:]
            for mp in GX.arr(GX.obj(GX.obj(prim["extensions"])["KHR_materials_variants"])["mappings"]) {
                guard let g = material(GX.index(GX.obj(mp)["material"])) else { continue }
                for v in GX.arr(GX.obj(mp)["variants"]).compactMap(GX.index) where v < extras.variants.count && by[v] == nil { by[v] = g }
            }
            return by
        }

        /// COLOR_0 at each triangle corner; empty when it is all white or cannot be read.
        func colors(_ attrs: [String: Any], vertices: Int, corners: Int, _ vertex: (Int) -> Int) -> [Float] {
            guard let ai = GX.index(attrs["COLOR_0"]), let A = try? readAccessor(ai), A.ncomp == 3 || A.ncomp == 4, A.count >= vertices else { return [] }
            // whole numbers without the flag are still fractions of their range
            let whole = (accessors[ai]["normalized"] as? Bool) != true, k: Float = [5121: 255, 5123: 65535][int(accessors[ai]["componentType"]) ?? 5126].flatMap { whole ? 1 / $0 : nil } ?? 1
            var out = [Float](repeating: 1, count: corners * 4), white = true
            for c in 0 ..< corners {
                let o = vertex(c) * A.ncomp
                for j in 0 ..< A.ncomp { let v = A.data[o + j] * k; out[c * 4 + j] = v > 0 ? min(1, v) : 0; if j < 3, !(out[c * 4 + j] > 0.996) { white = false } }
            }
            return white && !marked ? [] : out
        }

        /// KHR_texture_transform of a material's pictures, as uv' = offset + R(rotation) (scale * uv): the base color's,
        /// else the roughness map's, else the normal map's. The rendered pictures share one UV layout, so one transform
        /// serves them all, on the UV set that picture names.
        func uvTransform(_ mi: Int?) -> (set: Int, f: ((Float, Float) -> (Float, Float))?) {
            guard let mi, mi >= 0, mi < materials.count else { return (0, nil) }
            let m = materials[mi], pb = (m["pbrMetallicRoughness"] as? [String: Any]) ?? [:]
            let refs = [pb["baseColorTexture"], pb["metallicRoughnessTexture"], m["normalTexture"]].compactMap { $0 as? [String: Any] }
            guard let ref = refs.first else { return (0, nil) }
            let named = GX.index(ref["texCoord"]) ?? 0
            guard applyTextureTransform, let x = (ref["extensions"] as? [String: Any])?["KHR_texture_transform"] as? [String: Any] else { return (named, nil) }
            let set = GX.index(x["texCoord"]) ?? named
            let o = (x["offset"] as? [NSNumber])?.map(\.floatValue) ?? [0, 0]
            let s = (x["scale"] as? [NSNumber])?.map(\.floatValue) ?? [1, 1]
            let r = Float(num(x["rotation"]) ?? 0), c = cos(r), sn = sin(r)
            guard o.count >= 2, s.count >= 2 else { return (set, nil) }
            return (set, { u, v in
                let su = u * s[0], sv = v * s[1]
                return (o[0] + c * su + sn * sv, o[1] - sn * su + c * sv)
            })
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
            let q = SIMD4<Double>(Double(r[0]), Double(r[1]), Double(r[2]), Double(r[3])), l = simd_length(q)
            // a rotation of no length is no rotation
            var m = l > 0 && l.isFinite ? simd_float4x4(simd_quatf(vector: SIMD4<Float>(q / l))) : matrix_identity_float4x4
            m.columns.0 *= s[0]; m.columns.1 *= s[1]; m.columns.2 *= s[2]
            m.columns.3 = SIMD4(t[0], t[1], t[2], 1)
            return m
        }

        var pos: [Float] = [], nrm: [Float] = [], uv: [Float] = []
        var parts: [MeshPart] = []
        var partHasN: [Bool] = []
        var anyN = false
        // skinned primitives: one rig per skin, one clock shared by every skinned or morphing part of the file
        var rigs: [Int: Rig?] = [:]
        var rigSettings: RigSettings?
        let rigId = "r" + String((0 ..< 7).map { _ in "0123456789abcdefghijklmnopqrstuvwxyz".randomElement()! })

        func primitives(_ mesh: [String: Any]) -> [[String: Any]] { GX.objs(mesh["primitives"]) }

        // MARK: morph targets — each accessor and each mesh's targets are read once
        var once: [Int: Acc] = [:]
        func readOnce(_ a: Any?) throws -> Acc {
            guard let i = GX.index(a) else { throw bad("an accessor is missing") }
            if let had = once[i] { return had }
            let r = try readAccessor(i); once[i] = r; return r
        }
        typealias Anims = (spans: [(t0: Double, dur: Double)], clips: [RigClipInfo], channels: [Int: [Int: (sampler: [String: Any], t: [Float])]], moved: Set<Int>)
        var read_: Anims?
        func morphAnims() throws -> Anims {
            if let read_ { return read_ }
            var out: Anims = ([], [], [:], [])
            for (ai, a) in animations.enumerated() {
                var t0 = Double.infinity, t1 = -Double.infinity
                let samplers = GX.arr(a["samplers"])
                for c in GX.objs(a["channels"]) {
                    let target = GX.obj(c["target"])
                    guard let si = GX.index(c["sampler"]), si < samplers.count, let sm = samplers[si] as? [String: Any], let node = GX.index(target["node"]) else { continue }
                    let tin = try readOnce(sm["input"]).data
                    for x in tin {
                        guard x.isFinite else { throw bad("an animation time is not a number") }
                        t0 = min(t0, Double(x)); t1 = max(t1, Double(x))
                    }
                    if target["path"] as? String == "weights" { out.channels[node, default: [:]][ai] = (sm, tin) } else { out.moved.insert(node) }
                }
                if !(t1 >= t0) { t0 = 0; t1 = 0 }
                if t1 - t0 > Rig.maxSeconds { throw bad("an animation is longer than 24 hours") }
                var name = a["name"] as? String ?? ""
                if name.isEmpty { name = "clip \(ai + 1)" }
                out.spans.append((t0, t1 - t0))
                out.clips.append(RigClipInfo(name: name, dur: t1 - t0, N: Rig.clipN(t1 - t0)))
            }
            read_ = out
            return out
        }
        var cells = 0
        var deltas: [String: (nT: Int, dP: [Float], dN: [Float]?)?] = [:]
        /// A primitive's shape keys; nil for none, or past the limits (said in the import's notes).
        func deltasOf(_ key: String, _ prim: [String: Any], vertices nV: Int, normals: Bool) throws -> (nT: Int, dP: [Float], dN: [Float]?)? {
            if let had = deltas[key] { return had }
            var out: (nT: Int, dP: [Float], dN: [Float]?)?
            let targets = GX.arr(prim["targets"])
            if !targets.isEmpty {
                if targets.count > MorphData.maxTargets { leftOut("Left out: shape keys (more than \(MorphData.maxTargets) on one mesh).") }
                else if cells + targets.count * nV > MorphData.maxCells { leftOut("Left out: shape keys (too large: points times keys is past \(MorphData.maxCells / 1_000_000) million).") }
                else {
                    cells += targets.count * nV
                    let nT = targets.count
                    var dP = [Float](repeating: 0, count: nT * nV * 3)
                    var dN: [Float]? = normals && targets.contains { GX.obj($0)["NORMAL"] != nil } ? [Float](repeating: 0, count: nT * nV * 3) : nil
                    for (k, t) in targets.enumerated() {
                        guard let t = t as? [String: Any] else { throw bad("a shape key is broken") }
                        func values(_ a: Any) throws -> [Float] {
                            guard let i = GX.index(a), i < accessors.count, GX.index(accessors[i]["count"]) == nV else { throw bad("a shape key does not match its mesh") }
                            let A = try readAccessor(i)
                            guard A.ncomp == 3, A.count == nV else { throw bad("a shape key does not match its mesh") }
                            guard A.data.allSatisfy(\.isFinite) else { throw bad("a shape key is not a number") }
                            return A.data
                        }
                        if let a = t["POSITION"] { dP.replaceSubrange(k * nV * 3 ..< (k + 1) * nV * 3, with: try values(a)) }
                        if dN != nil, let a = t["NORMAL"] { let v = try values(a); dN!.replaceSubrange(k * nV * 3 ..< (k + 1) * nV * 3, with: v) }
                    }
                    out = (nT, dP, dN)
                }
            }
            deltas[key] = .some(out)
            return out
        }
        /// The shape keys of a primitive on a node: its default weights and each animation's weights channel. `live` when
        /// an animation drives them.
        func morphOf(_ ni: Int, _ node: [String: Any], _ mesh: [String: Any], _ key: String, _ prim: [String: Any], vertices: Int, normals: Bool) throws -> (data: MorphData, live: Bool)? {
            guard !GX.arr(prim["targets"]).isEmpty, let d = try deltasOf(key, prim, vertices: vertices, normals: normals) else { return nil }
            var def = [Float](repeating: 0, count: d.nT)
            if let given = node["weights"] ?? mesh["weights"] {
                guard let w = given as? [NSNumber], w.count == d.nT, w.allSatisfy({ $0.doubleValue.isFinite }) else { throw bad("its shape key weights do not match its shape keys") }
                def = w.map(\.floatValue)
            }
            let A = try morphAnims()
            var ch = [MorphChannel?](repeating: nil, count: A.spans.count)
            let by = A.channels[ni] ?? [:]
            for (ai, c) in by {
                let interp = c.sampler["interpolation"] as? String
                let mode = interp == "STEP" ? 1 : interp == "CUBICSPLINE" ? 2 : 0
                let O = try readOnce(c.sampler["output"])
                guard O.ncomp == 1, O.count == c.t.count * d.nT * (mode == 2 ? 3 : 1) else { throw bad("its shape key animation does not match its shape keys") }
                for i in c.t.indices.dropFirst() where c.t[i] < c.t[i - 1] { throw bad("its animation times run backwards") }
                guard O.data.allSatisfy(\.isFinite) else { throw bad("a shape key weight is not a number") }
                ch[ai] = MorphChannel(mode: mode, t: c.t, v: O.data)
            }
            return (MorphData(nT: d.nT, nV: vertices, dP: d.dP, dN: d.dN, def: def, spans: A.spans, ch: ch), !by.isEmpty)
        }
        var parentNode: [Int: Int] = [:]
        for (i, n) in nodes.enumerated() { for c in GX.arr(n["children"]).compactMap(GX.index) { parentNode[c] = i } }
        var placed: [Int: Int] = [:]
        /// Every weighted vertex names a joint the skin has; else the part comes in as the plain mesh it also is (as on Windows).
        func skinHolds(_ ji: Int, _ wi: Int, vertices: Int, joints: Int) throws -> Bool {
            let J = try readAccessor(ji), W = try readAccessor(wi)
            for v in 0 ..< vertices { for k in 0 ..< min(4, J.ncomp, W.ncomp) {
                let a = v * J.ncomp + k, b = v * W.ncomp + k
                if a < J.data.count, b < W.data.count, W.data[b] > 0, !(J.data[a] >= 0 && J.data[a] < Float(joints)) { return false }
            } }
            return true
        }
        func place(_ ni: Int, _ node: [String: Any], _ world: simd_float4x4) throws {
            let seen = placed[ni, default: 0]; placed[ni] = seen + 1
            if node["camera"] != nil { extras.addCamera(node, json, world) }
            if GX.obj(node["extensions"])["KHR_lights_punctual"] != nil { extras.addLight(node, json, world) }
            if let mi = int(node["mesh"]) {
                let mesh = meshes[mi], prims = primitives(mesh)
                let upper = simd_float3x3(SIMD3(world.columns.0.x, world.columns.0.y, world.columns.0.z),
                                          SIMD3(world.columns.1.x, world.columns.1.y, world.columns.1.z),
                                          SIMD3(world.columns.2.x, world.columns.2.y, world.columns.2.z))
                let nmat = upper.inverse.transpose
                for (pj, prim) in prims.enumerated() {
                    if let mode = int(prim["mode"]), mode != 4 { continue }
                    let attrs = (prim["attributes"] as? [String: Any]) ?? [:]
                    guard let pi = int(attrs["POSITION"]) else { continue }
                    var P = try readAccessor(pi)
                    guard P.ncomp == 3 else { throw bad("POSITION accessor \(pi) is not VEC3") }
                    var N = try int(attrs["NORMAL"]).map(readAccessor).flatMap { $0.ncomp == 3 ? $0 : nil }
                    let mpath = "\(ni)/\(pj)" + (seen > 0 ? "/\(seen)" : ""), mname = "\((node["name"] as? String) ?? (mesh["name"] as? String) ?? "mesh \(mi)")/\(pj)"
                    let mo = GX.arr(prim["targets"]).isEmpty ? nil
                        : try morphOf(ni, node, mesh, "\(mi)/\(pj)", prim, vertices: P.count, normals: N.map { $0.count >= P.count } ?? false)
                    var layout = uvTransform(int(prim["material"]))
                    if layout.set > 0, attrs["TEXCOORD_\(layout.set)"] == nil { layout = (0, nil) }   // without that set the first stands as stored
                    let TC = try int(attrs["TEXCOORD_\(layout.set)"]).map(readAccessor)
                    let xf = layout.f
                    // a skinned primitive: the skinned node's own transform is ignored (the joints place it); it lands in the
                    // first frame of its clip, and plays the file's animations
                    if let si = int(node["skin"]), si >= 0, si < skins.count, let ji = int(attrs["JOINTS_0"]), let wi = int(attrs["WEIGHTS_0"]) {
                        if rigs[si] == nil { rigs[si] = .some(try Rig.fromGltf(nodes: nodes, skin: skins[si], animations: animations) { try readAccessor($0).asTuple }) }
                        if let rig = rigs[si] ?? nil, try skinHolds(ji, wi, vertices: P.data.count / 3, joints: rig.joints.count) {
                            let idx = try int(prim["indices"]).map(readIndices)
                            let J = try readAccessor(ji), W = try readAccessor(wi)
                            let geo = RigGeo.make(P: P.data, N: N?.data, J: (J.data, J.ncomp), W: (W.data, W.ncomp), idx: idx)
                            for k in geo.jnt.indices where Int(geo.jnt[k]) >= rig.joints.count { geo.jnt[k] = 0 }   // unweighted, checked above; the posing still indexes by it
                            if geo.tri.count % 3 != 0 { geo.tri.removeLast(geo.tri.count % 3) }
                            guard geo.tri.allSatisfy({ Int($0) < geo.nV }) else { throw MeshImportError.malformed("index past POSITION count \(geo.nV)") }
                            if let mo {
                                if mo.live, !rig.anims.isEmpty { geo.morph = mo.data }
                                else { let M = mo.data.apply(mo.data.def.map(Double.init), geo.rest, geo.restN); geo.rest = M.P; geo.restN = M.N }
                            }
                            if rigSettings == nil, !rig.anims.isEmpty {
                                let c0 = rig.defaultClip, n0 = Rig.clipN(rig.anims[c0].dur)
                                rigSettings = RigSettings(range: [0, n0 - 1], speed: 1, offset: 0, fit: "loop", clip: c0)
                            }
                            let clip = RigClip(rig: rig, geo: geo, cur: rigSettings?.clip ?? 0, rigId: rigId)
                            if geo.morph != nil { clip.morphPath = mpath; clip.morphName = mname }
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
                            part.variants = variantMaterials(prim)
                            part.colors = colors(attrs, vertices: P.count, corners: geo.tri.count) { Int(geo.tri[$0]) }
                            if !rig.anims.isEmpty, let rigSettings { part.rig = RigAttachment(clip: clip, settings: rigSettings) }
                            parts.append(part)
                            partHasN.append(geo.restN != nil)
                            continue
                        }
                    }
                    let idx = try int(prim["indices"]).map(readIndices)
                    let nT = (idx?.count ?? P.count) / 3
                    let first = pos.count / 9
                    if let mo, !mo.live {
                        let M = mo.data.apply(mo.data.def.map(Double.init), P.data, N?.data)
                        P.data = M.P
                        if let n = M.N { N?.data = n }
                    }
                    if let mo, mo.live {
                        // shape keys an animation drives, and no skin: the part carries them, and lands in its clip's first frame
                        let A = try morphAnims()
                        if rigSettings == nil {
                            let c0 = Rig.idleClip(A.clips.map(\.name))
                            rigSettings = RigSettings(range: [0, A.clips[c0].N - 1], speed: 1, offset: 0, fit: "loop", clip: c0)
                        }
                        let settings = rigSettings!
                        var tri: [UInt32] = []
                        tri.reserveCapacity(nT * 3)
                        for k in 0 ..< nT * 3 {
                            let i = idx.map { $0[k] } ?? k
                            guard i >= 0, i < P.count else { throw MeshImportError.malformed("index \(i) past POSITION count \(P.count)") }
                            tri.append(UInt32(i))
                        }
                        let geo = RigGeo(nV: P.count, rest: Array(P.data.prefix(P.count * 3)), restN: N.flatMap { $0.count >= P.count ? Array($0.data.prefix(P.count * 3)) : nil }, tri: tri, jnt: [], wgt: [])
                        geo.morph = mo.data
                        let wm = [world.columns.0, world.columns.1, world.columns.2, world.columns.3].flatMap { [Double($0.x), Double($0.y), Double($0.z), Double($0.w)] }
                        let upper3 = simd_double3x3(SIMD3(wm[0], wm[1], wm[2]), SIMD3(wm[4], wm[5], wm[6]), SIMD3(wm[8], wm[9], wm[10]))
                        let nm = upper3.determinant == 0 ? simd_double3x3() : upper3.inverse.transpose
                        geo.world = (wm, [nm.columns.0.x, nm.columns.0.y, nm.columns.0.z, nm.columns.1.x, nm.columns.1.y, nm.columns.1.z, nm.columns.2.x, nm.columns.2.y, nm.columns.2.z])
                        let clip = RigClip(morphing: geo, clips: A.clips, cur: settings.clip, rigId: rigId)
                        clip.morphPath = mpath; clip.morphName = mname
                        let (rp, rn) = clip.meshAt(0)
                        pos += rp; nrm += rn
                        for c in tri {
                            let vi = Int(c)
                            if let TC, vi < TC.count, TC.ncomp >= 2 {
                                var (u, w) = (TC.data[vi * TC.ncomp], TC.data[vi * TC.ncomp + 1])
                                if let xf { (u, w) = xf(u, w) }
                                uv.append(u); uv.append(w)
                            } else { uv.append(0); uv.append(0) }
                        }
                        if N != nil { anyN = true }
                        var up = Optional(ni), been = Set<Int>()
                        while let a = up, been.insert(a).inserted {
                            if A.moved.contains(a) { leftOut("Left out: the moving of objects (their shape keys play)."); break }
                            up = parentNode[a]
                        }
                        let base = (node["name"] as? String) ?? (mesh["name"] as? String) ?? "mesh \(mi)"
                        var part = MeshPart(name: base + (prims.count > 1 ? " /\(pj + 1)" : ""),
                                            firstTriangle: first, triangleCount: nT, material: material(int(prim["material"])), hasUV: TC != nil)
                        part.variants = variantMaterials(prim)
                        part.colors = colors(attrs, vertices: P.count, corners: tri.count) { Int(tri[$0]) }
                        part.rig = RigAttachment(clip: clip, settings: settings)
                        parts.append(part)
                        partHasN.append(N != nil)
                        continue
                    }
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
                    var part = MeshPart(name: base + (prims.count > 1 ? " /\(pj + 1)" : ""),
                                        firstTriangle: first, triangleCount: nT, material: material(int(prim["material"])), hasUV: TC != nil)
                    part.variants = variantMaterials(prim)
                    part.colors = colors(attrs, vertices: P.count, corners: nT * 3) { c in idx.map { $0[c] } ?? c }
                    parts.append(part)
                    partHasN.append(N != nil)
                }
            }
        }

        let scenes = GX.objs(json["scenes"])
        let stand = try placements(nodes: nodes, list: scenes.isEmpty ? nil : scenes[max(0, min(int(json["scene"]) ?? 0, scenes.count - 1))]["nodes"] ?? [Any](), local: local)
        // what every place asks for, added up before any of it is made: a small file can name one mesh any number of times. What
        // the file gets wrong is left for the reading to report.
        var tris = 0, count = 0, zeros = 0, costs: [Int: (tris: Int, parts: Int, zeros: Int)] = [:]
        for s in stand {
            guard let v = nodes[s.node]["mesh"], !(v is NSNull) else { continue }
            guard let mi = GX.index(v), mi < meshes.count, meshes[mi]["primitives"] != nil else { throw bad("a mesh is missing") }
            if costs[mi] == nil {
                var c = (tris: 0, parts: 0, zeros: 0)
                for p in primitives(meshes[mi]) where (int(p["mode"]) ?? 4) == 4 {
                    guard let pi = int(GX.obj(p["attributes"])["POSITION"]), let L = try? layout(pi) else { continue }
                    let n = int(p["indices"]).map { (try? layout($0))?.count ?? 0 } ?? L.count
                    c.tris += n / 3; c.parts += 1; if L.src == nil { c.zeros += L.count * L.ncomp }
                }
                costs[mi] = c
            }
            let c = costs[mi]!
            tris += c.tris; count += c.parts; zeros += c.zeros
            if count > maxParts { throw bad("more than \(maxParts) parts") }
            if tris > maxTriangles { throw bad("more than \(maxTriangles) triangles") }
            if zeros > max(1 << 16, bufferBytes) { throw bad("accessors with no bufferView name more elements than the file holds") }
        }
        for s in stand { try place(s.node, nodes[s.node], s.world) }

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
        m.gltf = extras
        m.notes = notes
        return m
    }

    public static let pictureLeftOut = "A picture could not be read and was left out."
    static let ktx2LeftOut = "Its KTX2 pictures were left out."
    /// More than this is refused: the renderer's bindings end there, and parts without triangles still cost.
    static let maxTriangles = Int(Int32.max) / 48, maxParts = 1 << 20

    /// Every place a node stands in, with its world transform: a node several others share stands in each. `list`: the
    /// scene's nodes, nil for every node without a parent; one that also stands under another of the list is placed there alone. A
    /// loop has no place, and nodes that multiply without end are refused.
    private static func placements(nodes: [[String: Any]], list: Any?, local: ([String: Any]) -> simd_float4x4) throws -> [(node: Int, world: simd_float4x4)] {
        func bad(_ m: String) -> MeshImportError { .malformed("gltf: " + m) }
        func named(_ v: Any?) throws -> [Int] {
            try GX.arr(v).filter { !($0 is NSNull) }.map { e in
                guard let i = GX.index(e), i < nodes.count else { throw bad("a node is missing") }
                return i
            }
        }
        let kids = try nodes.map { try named($0["children"]) }, roots = try list.map { try named($0) }
        var child = [Bool](repeating: false, count: nodes.count)
        if roots == nil { for k in kids { for c in k { child[c] = true } } }
        let from = roots ?? nodes.indices.filter { !child[$0] }
        if roots == nil, from.isEmpty, !nodes.isEmpty { throw bad("its nodes form a loop") }
        // down from every root once: a node met again while still open is a loop
        var state = [UInt8](repeating: 0, count: nodes.count), under = [Bool](repeating: false, count: nodes.count)
        for r in from where state[r] == 0 {
            var open = [(node: r, next: 0)]; state[r] = 1
            while let (n, k) = open.last {
                guard k < kids[n].count else { state[n] = 2; open.removeLast(); continue }
                open[open.count - 1].next += 1
                let c = kids[n][k]; under[c] = true
                if state[c] == 1 { throw bad("its nodes form a loop") }
                if state[c] == 0 { state[c] = 1; open.append((c, 0)) }
            }
        }
        let most = max(50_000, nodes.count * 4)
        var out: [(node: Int, world: simd_float4x4)] = [], seen = Set<Int>()
        for r in from where !under[r] && seen.insert(r).inserted {
            var todo = [(r, matrix_identity_float4x4)]
            while let (n, parent) = todo.popLast() {
                let world = parent * local(nodes[n])
                out.append((n, world))
                if out.count + todo.count + kids[n].count > most { throw bad("its nodes repeat without end") }
                for c in kids[n].reversed() { todo.append((c, world)) }
            }
        }
        return out
    }
}
