import Foundation

extension Mesh {
    /// Streaming OBJ read over the mapped bytes: `v`, `vn`, `vt`, `f` (n-gons fan-triangulated from the
    /// first corner, negative indices relative), `g`/`o` start a new part. Taken Y-up, as the web.
    /// A part keeps its `vn` normals only when every corner names one; otherwise it gets flat
    /// normals. A mesh with no `vn` anywhere has empty `normals`. A part carries `vt` texture coordinates when every
    /// corner names one, v turned over (1 - v) so it reads down from the image's top, as the web's objGroupToPart.
    /// `usemtl` names the material a part's first face is drawn with; `mtllib` files beside `baseURL` give it
    /// (Kd, Ks, Ns, d/Tr, Pr/Pm, map_Kd).
    public static func loadOBJ(_ data: Data, name: String, baseURL: URL? = nil) throws -> Mesh {
        var verts: [Float] = [], vns: [Float] = [], vts: [Float] = []
        var pos: [Float] = [], nrm: [Float] = [], uv: [Float] = []
        var parts: [MeshPart] = []
        var partHasAllN: [Bool] = []
        var partMtl: [String?] = [], mtlLibs: [String] = [], curUse: String?, curFirstMtl: String?
        var curName = "model", curStart = 0, curAllN = true, curAllT = true
        var anyN = false
        var corners: [(Int, Int, Int)] = []

        func closePart() {
            let count = pos.count / 9 - curStart
            if count > 0 {
                if let last = parts.last, last.name == curName, last.firstTriangle + last.triangleCount == curStart {
                    parts[parts.count - 1].triangleCount += count
                    parts[parts.count - 1].hasUV = parts[parts.count - 1].hasUV && curAllT
                    partHasAllN[partHasAllN.count - 1] = partHasAllN[partHasAllN.count - 1] && curAllN
                } else {
                    parts.append(MeshPart(name: curName, firstTriangle: curStart, triangleCount: count, hasUV: curAllT && !vts.isEmpty))
                    partHasAllN.append(curAllN)
                    partMtl.append(curFirstMtl)
                }
            }
            curStart = pos.count / 9; curAllN = true; curAllT = true; curFirstMtl = nil
        }

        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let b = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            let n = raw.count
            verts.reserveCapacity(n / 40)
            var s = ByteScanner(b, count: n)
            while !s.atEnd {
                s.skipSpaces()
                if s.atEnd { break }
                let c0 = b[s.i]
                let c1: UInt8 = s.i + 1 < n ? b[s.i + 1] : 0x0A
                if c0 == 0x76 /* v */ && (c1 == 0x20 || c1 == 0x09) {
                    s.i += 1
                    let x = s.float() ?? 0, y = s.float() ?? 0, z = s.float() ?? 0
                    verts.append(x); verts.append(y); verts.append(z)
                } else if c0 == 0x76 && c1 == 0x6E /* vn */ {
                    s.i += 2
                    let x = s.float() ?? 0, y = s.float() ?? 0, z = s.float() ?? 0
                    vns.append(x); vns.append(y); vns.append(z)
                } else if c0 == 0x76 && c1 == 0x74 /* vt */ {
                    s.i += 2
                    let u = s.float() ?? 0, v = s.float() ?? 0
                    vts.append(u); vts.append(Float(1 - Double(v)))
                } else if c0 == 0x66 /* f */ && (c1 == 0x20 || c1 == 0x09) {
                    s.i += 1
                    corners.removeAll(keepingCapacity: true)
                    let nv = verts.count / 3, nn = vns.count / 3, nt = vts.count / 2
                    while true {
                        s.skipSpaces()
                        if s.atEnd || b[s.i] == 0x0A || b[s.i] == 0x23 { break }
                        let at = s.i
                        var vi = s.int(), ni = 0, ti = 0
                        if s.i < n, b[s.i] == 0x2F {
                            s.i += 1
                            if s.i < n, b[s.i] != 0x2F { ti = s.int() }
                            if s.i < n, b[s.i] == 0x2F { s.i += 1; ni = s.int() }
                        }
                        s.skipToken()
                        // a control byte is neither space nor token: step over it, or the line never ends
                        if s.i == at { s.i += 1; continue }
                        if vi < 0 { vi = nv + vi + 1 }
                        if ni < 0 { ni = nn + ni + 1 }
                        if ti < 0 { ti = nt + ti + 1 }
                        corners.append((vi, ni, ti))
                    }
                    if corners.count >= 3 {
                        if pos.count / 9 == curStart { curFirstMtl = curUse }
                        let emit = { (c: (Int, Int, Int)) in
                            let v = c.0 - 1
                            if v >= 0 && v < nv {
                                pos.append(verts[v * 3]); pos.append(verts[v * 3 + 1]); pos.append(verts[v * 3 + 2])
                            } else { pos.append(0); pos.append(0); pos.append(0) }
                            let k = c.1 - 1
                            if k >= 0 && k < nn {
                                nrm.append(vns[k * 3]); nrm.append(vns[k * 3 + 1]); nrm.append(vns[k * 3 + 2])
                                anyN = true
                            } else { nrm.append(0); nrm.append(0); nrm.append(0); curAllN = false }
                            let t = c.2 - 1
                            if c.2 != 0 && t >= 0 && t < nt { uv.append(vts[t * 2]); uv.append(vts[t * 2 + 1]) }
                            else { uv.append(0); uv.append(0); if c.2 == 0 { curAllT = false } }
                        }
                        for k in 2..<corners.count { emit(corners[0]); emit(corners[k - 1]); emit(corners[k]) }
                    }
                } else if c0 == 0x75 || c0 == 0x6D /* usemtl, mtllib */ {
                    let t = s.i
                    var e = t
                    while e < n, b[e] != 0x0A, b[e] != 0x0D { e += 1 }
                    let line = String(decoding: UnsafeBufferPointer(start: b + t, count: e - t), as: UTF8.self)
                    for (kw, isUse) in [("usemtl", true), ("mtllib", false)] where line.hasPrefix(kw + " ") || line.hasPrefix(kw + "\t") {
                        let v = line.dropFirst(kw.count).trimmingCharacters(in: .whitespaces)
                        if isUse { curUse = v.isEmpty ? nil : v } else if !v.isEmpty { mtlLibs.append(v) }
                    }
                } else if (c0 == 0x67 || c0 == 0x6F) && (c1 == 0x20 || c1 == 0x09) /* g, o */ {
                    s.i += 1
                    s.skipSpaces()
                    let t = s.i
                    while s.i < n, b[s.i] != 0x0A, b[s.i] != 0x0D { s.i += 1 }
                    var e = s.i
                    while e > t, b[e - 1] == 0x20 || b[e - 1] == 0x09 { e -= 1 }
                    if e > t {
                        closePart()
                        curName = String(decoding: UnsafeBufferPointer(start: b + t, count: e - t), as: UTF8.self)
                    }
                }
                s.skipLine()
            }
        }
        closePart()
        if !anyN {
            nrm = []
        } else {
            pos.withUnsafeBufferPointer { pb in
                nrm.withUnsafeMutableBufferPointer { nb in
                    for (k, part) in parts.enumerated() where !partHasAllN[k] {
                        fillFlatNormals(pb, nb, first: part.firstTriangle, count: part.triangleCount)
                    }
                }
            }
        }
        var m = Mesh(name: name, positions: pos, normals: nrm)
        if let baseURL, !mtlLibs.isEmpty, partMtl.contains(where: { $0 != nil }) {
            var lib: [String: MeshMaterial] = [:]
            for f in mtlLibs { guard let u = sidecar(f, in: baseURL) else { continue }; for (k, v) in readMTL(u, root: baseURL) where lib[k] == nil { lib[k] = v } }
            for k in parts.indices where k < partMtl.count { if let n = partMtl[k] { parts[k].material = lib[n] } }
        }
        m.parts = parts
        if parts.contains(where: \.hasUV) { m.uv = uv }
        return m
    }
}

extension Mesh {
    /// An .mtl's materials by name. Kd is read as sRGB; roughness is Pr, else 1 when Ks is black, else 1 − √(Ns / 1000)
    /// (Blender's writer: Ns = (1 − rough)² · 1000), else unknown; metal is Pm; transparency is 1 − d (or Tr). map_Kd's picture is read beside
    /// the .mtl. A material with neither Kd nor map_Kd is left out.
    static func readMTL(_ url: URL, root: URL) -> [String: MeshMaterial] {
        guard let text = (try? String(contentsOf: url, encoding: .utf8)) ?? (try? String(contentsOf: url, encoding: .isoLatin1)) else { return [:] }
        var out: [String: MeshMaterial] = [:]
        struct Acc { var kd: [Float]?; var ks: [Float]?; var ns: Float?; var pr: Float?; var pm: Float?; var d: Float?; var tr: Float?; var map: String? }
        var cur: String?, acc = Acc()
        func lin(_ c: Float) -> Float { c <= 0.04045 ? c / 12.92 : Float(pow((Double(c) + 0.055) / 1.055, 2.4)) }
        func close() {
            guard let n = cur, acc.kd != nil || acc.map != nil else { return }
            let kd = acc.kd ?? [1, 1, 1]
            var m = MeshMaterial(name: n, baseColor: SIMD4(lin(kd[0]), lin(kd[1]), lin(kd[2]), 1), metallic: acc.pm ?? 0, roughness: 0.5)
            m.source = "mtl"
            if let pr = acc.pr { m.roughness = min(1, max(0.02, pr)) }
            else if let ks = acc.ks, ks.allSatisfy({ $0 <= 0 }) { m.roughness = 1 }
            else if let ns = acc.ns { m.roughness = min(1, max(0.02, 1 - Float((Double(min(1000, max(0, ns))) / 1000).squareRoot()))) }
            m.colorOnly = acc.pr == nil && acc.ns == nil && acc.ks == nil && acc.pm == nil
            let dissolve = acc.d ?? acc.tr.map { 1 - $0 } ?? 1
            m.transparency = min(1, max(0, 1 - dissolve))
            if let p = acc.map {
                let folder = url.deletingLastPathComponent().standardizedFileURL.path
                let rootPath = root.standardizedFileURL.path
                let under = folder == rootPath ? "" : String(folder.dropFirst(rootPath.count + 1)) + "/"
                if let u = sidecar(under + p, in: root), let img = try? Data(contentsOf: u) {
                    m.image = img; m.imageName = u.lastPathComponent
                    m.imageMime = ["jpg": "image/jpeg", "jpeg": "image/jpeg", "png": "image/png", "webp": "image/webp"][u.pathExtension.lowercased()]
                }
            }
            out[n] = m
        }
        for raw in text.split(omittingEmptySubsequences: true, whereSeparator: { $0 == "\n" || $0 == "\r" || $0 == "\r\n" }) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            let tok = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            guard let k = tok.first else { continue }
            let nums = tok.dropFirst().compactMap { Float($0) }
            switch k {
            case "newmtl": close(); cur = tok.dropFirst().joined(separator: " "); acc = Acc()
            case "Kd": if nums.count >= 3 { acc.kd = Array(nums.prefix(3)) }
            case "Ks": if nums.count >= 3 { acc.ks = Array(nums.prefix(3)) }
            case "Ns": acc.ns = nums.first
            case "Pr": acc.pr = nums.first
            case "Pm": acc.pm = nums.first
            case "d": acc.d = nums.first
            case "Tr": acc.tr = nums.first
            case "map_Kd": if tok.count > 1 { acc.map = tok.last }
            default: break
            }
        }
        close()
        return out
    }
}

extension Mesh {
    /// The files beside an OBJ that its materials read: each mtllib, and the map_Kd pictures those name, as relative
    /// paths inside its folder (none that climb out of it).
    public static func objResources(_ url: URL) -> [String] {
        guard let data = try? Data(contentsOf: url, options: .alwaysMapped) else { return [] }
        // the reader's own rule: a link that leads out of the folder is not beside the model
        let base = url.deletingLastPathComponent()
        func inside(_ p: String) -> Bool { !p.split(separator: "/").contains("..") && sidecar(p, in: base) != nil }
        var out: [String] = []
        let text = String(decoding: data, as: UTF8.self)
        for line in text.split(whereSeparator: { $0 == "\n" || $0 == "\r" || $0 == "\r\n" }) where line.hasPrefix("mtllib") {
            let f = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
            guard !f.isEmpty, inside(f), !out.contains(f) else { continue }
            out.append(f)
            let mtl = url.deletingLastPathComponent().appendingPathComponent(f)
            guard let t = try? String(contentsOf: mtl, encoding: .utf8) else { continue }
            for l in t.split(whereSeparator: { $0 == "\n" || $0 == "\r" || $0 == "\r\n" }) {
                let tok = l.trimmingCharacters(in: .whitespaces).split(whereSeparator: { $0 == " " || $0 == "\t" })
                guard tok.first == "map_Kd", let last = tok.last.map(String.init), tok.count > 1 else { continue }
                let pic = (f as NSString).deletingLastPathComponent.isEmpty ? last : (f as NSString).deletingLastPathComponent + "/" + last
                if inside(pic), !out.contains(pic) { out.append(pic) }
            }
        }
        return out
    }
}
