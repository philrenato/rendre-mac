// A STEP or IGES file read into parts through the OpenCascade helper (vendor/occt/rendre_occt_exact.cpp, built to
// rendre-occt and run as a subprocess, so a hostile file can only end the helper). The helper writes each distinct
// body once, as a prototype in the cutter's Brep mirror, and every occurrence in the assembly as a part with its
// placement; each prototype is cut once here and its soup placed for every occurrence. A refused cut takes the
// helper's BRepMesh mesh, or leaves the body out, and is named in `refused`.
import COpenNURBS
import Foundation
import JavaScriptCore
import simd

extension ExactImport {
    public static let cadExtensions: Set<String> = ["step", "stp", "iges", "igs"]

    /// `helper` is rendre-occt; `seconds` bounds its run. `mutations` (a gate's reds): instancesFlattened cuts every
    /// occurrence on its own; colorsDropped gives no part its file color; cadUpIgnored reads a Y-up file as Z-up;
    /// foldsRefused refuses a face whose pcurve loops cross.
    public static func readCAD(_ url: URL, exact: Bool = true, helper: URL, bundle: URL, chordScale: Double = 1, seconds: Double = 600,
                               mutations: Set<String> = []) throws -> Result {
        let text = try runHelper(helper, url, seconds: seconds)
        let cutter = try Cutter(bundle: bundle)
        cutter.refit = !mutations.contains("foldsRefused")
        let ctx = cutter.ctx
        guard let doc = ctx.objectForKeyedSubscript("JSON")?.invokeMethod("parse", withArguments: [text]), doc.isObject,
              let protos = doc.objectForKeyedSubscript("protos"), let parts = doc.objectForKeyedSubscript("parts") else {
            throw Failure.open("the STEP/IGES reader wrote nothing readable")
        }
        let np = Int(protos.objectForKeyedSubscript("length")?.toInt32() ?? 0)
        let nparts = Int(parts.objectForKeyedSubscript("length")?.toInt32() ?? 0)

        struct Made { var cut: Cut?; var pos: [Float]; var nrm: [Float]?; var reason: String? }
        var made = [Made?](repeating: nil, count: np)
        var cutCalls = 0
        func proto(_ i: Int) -> Made {
            if !mutations.contains("instancesFlattened"), let m = made[i] { return m }
            let p = protos.atIndex(i)!
            var m = Made(cut: nil, pos: [], nrm: nil, reason: nil)
            if exact { cutCalls += 1 }
            if !exact { m.pos = fallback(p.objectForKeyedSubscript("mesh")); made[i] = m; return m }
            switch cutter.cut(value: p.objectForKeyedSubscript("mirror")!, chordScale: chordScale) {
            case .success(let (c, pos, nrm)): m.cut = c; m.pos = pos; m.nrm = nrm
            case .failure(let why): m.reason = why.message; m.pos = fallback(p.objectForKeyedSubscript("mesh"))
            }
            made[i] = m
            return m
        }

        let yUp = !mutations.contains("cadUpIgnored") && writtenYUp(url)
        var out: [Part] = [], refused: [(String, String, Bool)] = []
        var tris: Int64 = 0
        for k in 0 ..< nparts {
            guard let q = parts.atIndex(k) else { continue }
            let name = q.objectForKeyedSubscript("name")?.toString() ?? "part \(k + 1)"
            let pi = Int(q.objectForKeyedSubscript("proto")?.toInt32() ?? -1)
            guard pi >= 0, pi < np else { continue }
            let raw = (q.objectForKeyedSubscript("xf")?.toArray() as? [NSNumber])?.map(\.doubleValue) ?? []
            let xf = yUp ? turnedUp(raw) : raw
            let m = proto(pi)
            if let r = m.reason { refused.append((name, r, !m.pos.isEmpty)) }
            guard !m.pos.isEmpty else { continue }
            let A = placement(xf)
            var part = Part(name: name, layer: parentPath(q.objectForKeyedSubscript("path")?.toString()), source: cn_source(),
                            sourceName: nil, positions: A.map { place(m.pos, $0) } ?? m.pos,
                            normals: m.nrm.map { n in A.map { placeNormals(n, $0) } ?? n }, exact: m.cut)
            part.placement = m.cut != nil && xf.count == 12 && A != nil ? xf : nil
            if !mutations.contains("colorsDropped"), let c = (q.objectForKeyedSubscript("color")?.toArray() as? [NSNumber])?.map(\.floatValue), c.count == 3 {
                var s = cn_source()
                s.from = 2; s.linear = 0; s.color_only = 1
                s.base = (c[0], c[1], c[2])
                part.source = s
            }
            tris += Int64(part.positions.count / 9)
            out.append(part)
        }
        var counts = cn_counts()
        counts.objects = Int32(nparts); counts.parts = Int32(out.count); counts.triangles = tris; counts.unit_mm = 1
        counts.skipped = Int32(nparts - out.count)
        var res = Result(parts: out, counts: counts, refused: refused, centina: cutter.centina)
        res.cad = CADReport(format: doc.objectForKeyedSubscript("format")?.toString() ?? "",
                            occt: doc.objectForKeyedSubscript("occt")?.toString() ?? "", prototypes: np,
                            cuts: cutCalls,
                            naked: (0 ..< np).map { Int(protos.atIndex($0)?.objectForKeyedSubscript("naked")?.toInt32() ?? 0) },
                            sewnFree: Int(doc.objectForKeyedSubscript("sewn")?.objectForKeyedSubscript("free")?.toInt32() ?? 0),
                            notes: (doc.objectForKeyedSubscript("notes")?.toArray() as? [String]) ?? [])
        return res
    }

    /// What the STEP/IGES read did beyond the parts: the prototypes and how many cuts were made, each prototype's naked
    /// edges (a sewn IGES shell's open seams are counted, not hidden), and the helper's notes.
    public struct CADReport: Sendable {
        public var format: String, occt: String
        public var prototypes: Int, cuts: Int
        public var naked: [Int]
        public var sewnFree: Int
        public var notes: [String]
    }

    static func runHelper(_ helper: URL, _ url: URL, seconds: Double) throws -> String {
        guard FileManager.default.isExecutableFile(atPath: helper.path) else { throw Failure.open("the STEP/IGES reader is missing (\(helper.lastPathComponent))") }
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("rendre-occt-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: out) }
        let p = Process()
        p.executableURL = helper
        p.arguments = [url.path, out.path]
        let err = Pipe()
        p.standardError = err
        p.standardOutput = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in done.signal() }
        do { try p.run() } catch { throw Failure.open("the STEP/IGES reader did not start: \(error.localizedDescription)") }
        let errData = Unchecked(Data())
        DispatchQueue.global().async { errData.value = err.fileHandleForReading.readDataToEndOfFile() }
        if done.wait(timeout: .now() + seconds) == .timedOut {
            p.terminate()
            throw Failure.open("the STEP/IGES reader took longer than \(Int(seconds)) s")
        }
        let why = String(decoding: errData.value, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        switch p.terminationReason {
        case .uncaughtSignal: throw Failure.open("the STEP/IGES reader crashed on this file")
        default: break
        }
        guard p.terminationStatus == 0 else { throw Failure.open(why.isEmpty ? "the STEP/IGES reader refused the file" : why) }
        guard let text = try? String(contentsOf: out, encoding: .utf8) else { throw Failure.open("the STEP/IGES reader wrote nothing") }
        return text
    }

    final class Unchecked<T>: @unchecked Sendable { var value: T; init(_ v: T) { value = v } }

    static func parentPath(_ p: String?) -> String? {
        guard let p, let i = p.lastIndex(of: "/") else { return nil }
        let s = String(p[..<i])
        return s.isEmpty ? nil : s
    }

    /// The helper's fallback mesh ({ p: Z-up xyz, i: triangles }) as Y-up soup.
    static func fallback(_ v: JSValue?) -> [Float] {
        guard let v, v.isObject, let p = v.objectForKeyedSubscript("p")?.toArray() as? [NSNumber],
              let ix = v.objectForKeyedSubscript("i")?.toArray() as? [NSNumber] else { return [] }
        let P = p.map(\.floatValue), I = ix.map(\.intValue)
        var out = [Float](); out.reserveCapacity(I.count * 3)
        for t in I where t * 3 + 2 < P.count { out += [P[t * 3], P[t * 3 + 2], -P[t * 3 + 1]] }
        return out.count % 9 == 0 ? out : []
    }

    /// Whether a STEP or IGES file was written Y-up: SolidWorks and Creo (Pro/ENGINEER) model Y-up and write their own
    /// coordinates; the others named in a header (Rhino, Fusion, Onshape, NX, CATIA) are Z-up. STEP: FILE_NAME's
    /// preprocessor and originating system; IGES: the global section.
    public static func writtenYUp(_ url: URL) -> Bool {
        guard let h = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? h.close() }
        let t = String(decoding: h.readData(ofLength: 65536), as: UTF8.self)
        let Y = try! NSRegularExpression(pattern: "solid\\s*works|swstep|\\bcreo\\b|pro/engineer", options: .caseInsensitive)
        func y(_ s: String) -> Bool { Y.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil }
        let head = t.range(of: "ENDSEC").map { String(t[..<$0.lowerBound]) } ?? t
        let fn = try! NSRegularExpression(pattern: "FILE_NAME\\s*\\(\\s*'(?:[^']|'')*'([\\s\\S]*?)\\)\\s*;")
        if let m = fn.firstMatch(in: head, range: NSRange(head.startIndex..., in: head)), let r = Range(m.range(at: 1), in: head) {
            return y(String(head[r]))
        }
        let g = t.split(whereSeparator: \.isNewline).filter { $0.count >= 73 && $0[$0.index($0.startIndex, offsetBy: 72)] == "G" }
            .map { String($0.prefix(72)) }.joined()
        return !g.isEmpty && y(g)
    }

    /// A raw placement of a Y-up file turned so its +Y lands on the Z-up reader's +Z: (x, y, z) → (x, −z, y) after it.
    static func turnedUp(_ x: [Double]) -> [Double] {
        let v = x.count == 12 ? x : [1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0]
        return stride(from: 0, to: 12, by: 3).flatMap { [v[$0], 0 - v[$0 + 2], v[$0 + 1]] }
    }

    /// An exact record moved along x after everything it places (Add to Scene sets a model down beside the one there):
    /// the mesh is xf · frame(body), so the move joins xf's translation; with no xf (the identity) the frame's is the
    /// same thing. Moving the frame under a rotating xf would turn the move with the occurrence and cut the part again
    /// somewhere else. `beforeXf` (a gate's red) is that old order.
    public static func shiftedAfterPlacement(frame f: [Double], xf: [Double]?, dx: Double, beforeXf: Bool = false) -> (frame: [Double], xf: [Double]?) {
        if !beforeXf, let x = xf, x.count == 12 { var y = x; y[9] += dx; return (f, y) }
        return ([f[0], f[1] + dx, f[2], f[3]], xf)
    }

    /// A placement (column-major 3×4, Z-up) as it acts on the Y-up soup: A = S·R·Sᵀ, b = S·t with S: (x, y, z) → (x, z, −y).
    /// nil for the identity.
    public static func placement(_ xf: [Double]) -> simd_double4x4? {
        guard xf.count == 12 else { return nil }
        let id: [Double] = [1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0]
        if zip(xf, id).allSatisfy({ abs($0 - $1) < 1e-12 }) { return nil }
        let R = simd_double3x3(SIMD3(xf[0], xf[1], xf[2]), SIMD3(xf[3], xf[4], xf[5]), SIMD3(xf[6], xf[7], xf[8]))
        let S = simd_double3x3(SIMD3(1, 0, 0), SIMD3(0, 0, -1), SIMD3(0, 1, 0))
        let A = S * R * S.transpose, b = S * SIMD3(xf[9], xf[10], xf[11])
        return simd_double4x4(SIMD4(A.columns.0, 0), SIMD4(A.columns.1, 0), SIMD4(A.columns.2, 0), SIMD4(b, 1))
    }

    static func place(_ pos: [Float], _ M: simd_double4x4) -> [Float] {
        var out = pos
        var i = 0
        while i + 2 < out.count {
            let q = M * SIMD4(Double(pos[i]), Double(pos[i + 1]), Double(pos[i + 2]), 1)
            out[i] = Float(q.x); out[i + 1] = Float(q.y); out[i + 2] = Float(q.z)
            i += 3
        }
        return out
    }

    static func placeNormals(_ nrm: [Float], _ M: simd_double4x4) -> [Float] {
        let A = simd_double3x3(SIMD3(M.columns.0.x, M.columns.0.y, M.columns.0.z), SIMD3(M.columns.1.x, M.columns.1.y, M.columns.1.z),
                               SIMD3(M.columns.2.x, M.columns.2.y, M.columns.2.z))
        let N = A.inverse.transpose
        var out = nrm
        var i = 0
        while i + 2 < out.count {
            let n = simd_normalize(N * SIMD3(Double(nrm[i]), Double(nrm[i + 1]), Double(nrm[i + 2])))
            out[i] = Float(n.x); out[i + 1] = Float(n.y); out[i + 2] = Float(n.z)
            i += 3
        }
        return out
    }
}
