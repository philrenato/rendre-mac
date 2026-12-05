// A .3dm read into parts, with every Brep, Extrusion and surface cut from its exact surfaces by
// centina/centina_exact.js (the bundle the web edition runs too) in an in-process JavaScriptCore
// context. COpenNURBS hands each Brep over as the bundle's mirror text (cn_part_mirror), so both
// editions cut the same exchange body with the same code. A refused cut falls back to the file's
// render mesh, or leaves the object out, and is named in `refused`.
//
// JavaScriptCore compiles only with com.apple.security.cs.allow-jit on the process (Rendre.entitlements;
// without it the interpreter runs about 25x slower). A context is made per read (12 ms) and used from
// the reading thread only.
import COpenNURBS
import Foundation
import JavaScriptCore

public enum ExactImport {
    /// One object of the file as a part: triangle soup, Y-up, file units.
    public struct Part: Sendable {
        public var name: String
        public var layer: String?
        public var source: cn_source
        public var sourceName: String?
        /// 9 floats per triangle each.
        public var positions: [Float]
        public var normals: [Float]?
        /// Set when the triangles were cut from the exact surfaces.
        public var exact: Cut?
        /// A STEP/IGES occurrence of a shared body: its placement (column-major 3×4, file units, Z-up), already applied
        /// to `positions`; `exact` is the body's cut before it.
        public var placement: [Double]? = nil
        /// The Rhino object's id (cn_part_id); nil when the file has none (STEP, IGES, a nil id).
        public var rid: String? = nil
        /// The layer's full path, "Parent::Child" (cn_part_layer_path); nil without a layer.
        public var layerPath: String? = nil
    }

    /// One exact cut, as the bundle's cut() returns it.
    public struct Cut: Sendable {
        /// The exchange body (Centina kernel/exchange.mjs), as the bundle's JSON.stringify wrote it.
        public var bodyJSON: String
        public var chord: Double, angle: Double
        public var triangles: Int
        /// FNV-1a of the float32 soup (positions, then normals), 8 hex digits: equal across editions when the cuts are.
        public var hash: String
        public var nakedEdges: Int
        public var maxChord: Double, maxAngleDeg: Double
        /// The cut's shared positions, xyz, file units, Z-up (the parity script compares these).
        public var sharedPositions: [Double]
    }

    public struct Result: Sendable {
        public var parts: [Part]
        public var counts: cn_counts
        /// Objects whose exact cut was refused: their name and the reason; `kept` when the render mesh stood in.
        public var refused: [(name: String, reason: String, kept: Bool)]
        public var centina: String
        /// Set by readCAD.
        public var cad: CADReport? = nil
    }

    public enum Failure: Error, CustomStringConvertible {
        case open(String)
        case bundle(String)
        /// The cutter refused this body at these tolerances.
        case cut(String)
        public var description: String {
            switch self {
            case .open(let m): return m
            case .cut(let m): return m
            case .bundle(let m): return "the exact cutter did not load: \(m)"
            }
        }
    }

    /// `exact` off reads the render meshes only (cn_open). `mutations` (a gate's reds): blocksUnplaced reads block definitions where they are stored; exactReadsRenderMesh takes the
    /// render mesh wherever one exists; layerColorDropped gives an exact part no source color. `chordScale` multiplies
    /// the solve chord.
    public static func read(_ url: URL, exact: Bool, bundle: URL, chordScale: Double = 1, mutations: Set<String> = []) throws -> Result {
        var err = [CChar](repeating: 0, count: 256)
        guard let f = cn_open_ex(url.path, (exact ? Int32(CN_EXACT) : 0) | (mutations.contains("blocksUnplaced") ? Int32(CN_NO_BLOCKS) : 0), &err, Int32(err.count)) else {
            throw Failure.open(String(decoding: err.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self))
        }
        defer { cn_close(f) }
        let c = cn_get_counts(f)
        let cutter = exact ? try Cutter(bundle: bundle) : nil
        var parts: [Part] = [], refused: [(String, String, Bool)] = []
        for p in 0 ..< c.parts {
            let name = cn_part_name(f, p).flatMap { String(validatingCString: $0) } ?? "object \(p + 1)"
            let layer = cn_part_layer(f, p).flatMap { String(validatingCString: $0) }.flatMap { $0.isEmpty ? nil : $0 }
            let sn = cn_part_source_name(f, p).flatMap { String(validatingCString: $0) }.flatMap { $0.isEmpty ? nil : $0 }
            let mesh = soup(f, p)
            var part = Part(name: name, layer: layer, source: cn_part_source(f, p), sourceName: sn,
                            positions: mesh?.pos ?? [], normals: mesh?.nrm, exact: nil)
            part.layerPath = cn_part_layer_path(f, p).flatMap { String(validatingCString: $0) }.flatMap { $0.isEmpty ? nil : $0 }
            part.rid = cn_part_id(f, p).flatMap { String(validatingCString: $0) }.flatMap { $0.isEmpty ? nil : $0 }
            let mirror = cn_part_mirror(f, p).flatMap { String(validatingCString: $0) } ?? ""
            if let cutter, !mirror.isEmpty, !(mutations.contains("exactReadsRenderMesh") && mesh != nil) {
                switch cutter.cut(mirror, chordScale: chordScale) {
                case .success(let (cut, pos, nrm)):
                    part.positions = pos; part.normals = nrm; part.exact = cut
                    if mutations.contains("layerColorDropped") { part.source = cn_source(); part.sourceName = nil }
                case .failure(let why):
                    refused.append((name, why.message, mesh != nil))
                }
            }
            if !part.positions.isEmpty { parts.append(part) }
        }
        return Result(parts: parts, counts: c, refused: refused, centina: cutter?.centina ?? "")
    }

    /// G2 as the bundle's measure() takes it, per object with a Brep form: its name and the report as JSON text
    /// ({ ok, chord, angle, tol, worstChord, worstAngle, samples } or { ok: false, reason }).
    public static func measure(_ url: URL, bundle: URL, samples: Int = 20000) throws -> [(name: String, report: String)] {
        var err = [CChar](repeating: 0, count: 256)
        guard let f = cn_open_ex(url.path, Int32(CN_EXACT), &err, Int32(err.count)) else {
            throw Failure.open(String(decoding: err.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self))
        }
        defer { cn_close(f) }
        let cutter = try Cutter(bundle: bundle)
        var out: [(String, String)] = []
        for p in 0 ..< cn_get_counts(f).parts {
            guard let m = cn_part_mirror(f, p).flatMap({ String(validatingCString: $0) }), !m.isEmpty else { continue }
            let name = cn_part_name(f, p).flatMap { String(validatingCString: $0) } ?? ""
            let opts = JSValue(newObjectIn: cutter.ctx)!
            opts.setObject(samples, forKeyedSubscript: "samples" as NSString)
            let r = cutter.api.invokeMethod("measureText", withArguments: [m, opts])
            let j = cutter.ctx.objectForKeyedSubscript("JSON")?.invokeMethod("stringify", withArguments: [r as Any])?.toString() ?? "{}"
            out.append((name, j))
        }
        return out
    }

    /// cn_part_positions/indices expanded to triangle soup, with cn_part_normals; nil without triangles.
    static func soup(_ f: OpaquePointer, _ p: Int32) -> (pos: [Float], nrm: [Float]?)? {
        let nv = Int(cn_part_vertex_count(f, p)), nt = Int(cn_part_triangle_count(f, p))
        guard nt > 0, let pp = cn_part_positions(f, p), let ip = cn_part_indices(f, p) else { return nil }
        var pos = [Float](repeating: 0, count: nt * 9)
        for t in 0 ..< nt * 3 {
            let v = Int(ip[t]); guard v < nv else { continue }
            pos[t * 3] = pp[v * 3]; pos[t * 3 + 1] = pp[v * 3 + 1]; pos[t * 3 + 2] = pp[v * 3 + 2]
        }
        let nrm = cn_part_normals(f, p).map { Array(UnsafeBufferPointer(start: $0, count: nt * 9)) }
        return (pos, nrm)
    }

    struct Refusal: Error { let message: String }

    /// The bundle in a JSContext.
    final class Cutter {
        nonisolated(unsafe) private static var sourceCache: [URL: String] = [:]
        private static let lock = NSLock()
        let ctx: JSContext
        let api: JSValue
        let centina: String
        private var exception: String?
        /// false: a face whose pcurve loops cross is refused rather than cut again from its 3-D points (a gate's red).
        var refit = true

        init(bundle: URL) throws {
            let text: String
            Self.lock.lock()
            if let t = Self.sourceCache[bundle] { text = t; Self.lock.unlock() } else {
                Self.lock.unlock()
                guard let t = try? String(contentsOf: bundle, encoding: .utf8) else { throw Failure.bundle("no \(bundle.lastPathComponent)") }
                Self.lock.lock(); Self.sourceCache[bundle] = t; Self.lock.unlock()
                text = t
            }
            guard let ctx = JSContext() else { throw Failure.bundle("no JavaScript context") }
            self.ctx = ctx
            ctx.evaluateScript(text + "\n;globalThis.RendreExact = RendreExact;", withSourceURL: bundle)
            if let e = ctx.exception { throw Failure.bundle(e.toString() ?? "evaluation failed") }
            guard let api = ctx.objectForKeyedSubscript("RendreExact"), api.isObject else { throw Failure.bundle("no RendreExact") }
            self.api = api
            centina = api.objectForKeyedSubscript("centina")?.objectForKeyedSubscript("label")?.toString() ?? ""
            ctx.exceptionHandler = { [weak self] _, e in self?.exception = e?.toString() ?? "exception" }
        }

        func cut(_ mirror: String, chordScale: Double) -> Swift.Result<(Cut, [Float], [Float]), Refusal> {
            run("cutText", mirror, chordScale: chordScale)
        }

        /// A mirror already in this context (a value of a parsed file), cut without a round trip through text.
        func cut(value mirror: JSValue, chordScale: Double) -> Swift.Result<(Cut, [Float], [Float]), Refusal> {
            run("cut", mirror, chordScale: chordScale)
        }

        private func run(_ method: String, _ mirror: Any, chordScale: Double) -> Swift.Result<(Cut, [Float], [Float]), Refusal> {
            exception = nil
            let opts = JSValue(newObjectIn: ctx)!
            opts.setObject(chordScale, forKeyedSubscript: "chordScale" as NSString)
            if !refit { opts.setObject(false, forKeyedSubscript: "refit" as NSString) }
            guard let r = api.invokeMethod(method, withArguments: [mirror, opts]), exception == nil else {
                return .failure(Refusal(message: exception ?? "the cutter threw"))
            }
            guard r.objectForKeyedSubscript("ok")?.toBool() == true else {
                return .failure(Refusal(message: r.objectForKeyedSubscript("reason")?.toString() ?? "refused"))
            }
            guard let pos: [Float] = floats(r.objectForKeyedSubscript("pos")), let nrm: [Float] = floats(r.objectForKeyedSubscript("nrm")),
                  let shared: [Double] = floats(r.objectForKeyedSubscript("positions")), pos.count == nrm.count, pos.count % 9 == 0,
                  let json = ctx.objectForKeyedSubscript("JSON")?.invokeMethod("stringify", withArguments: [r.objectForKeyedSubscript("body")!])?.toString()
            else { return .failure(Refusal(message: "the cut came back unreadable")) }
            func d(_ k: String) -> Double { r.objectForKeyedSubscript(k)?.toDouble() ?? .nan }
            let cut = Cut(bodyJSON: json, chord: d("chord"), angle: d("angle"), triangles: pos.count / 9,
                          hash: r.objectForKeyedSubscript("hash")?.toString() ?? "", nakedEdges: Int(d("nakedEdges")),
                          maxChord: d("maxChord"), maxAngleDeg: d("maxAngleDeg"), sharedPositions: shared)
            return .success((cut, pos, nrm))
        }

        /// A Float32Array or Float64Array's elements, copied.
        private func floats<T: BinaryFloatingPoint>(_ v: JSValue?) -> [T]? {
            guard let v, let o = JSValueToObject(ctx.jsGlobalContextRef, v.jsValueRef, nil) else { return nil }
            let type = JSValueGetTypedArrayType(ctx.jsGlobalContextRef, v.jsValueRef, nil)
            let want: JSTypedArrayType = MemoryLayout<T>.size == 4 ? kJSTypedArrayTypeFloat32Array : kJSTypedArrayTypeFloat64Array
            guard type == want, let p = JSObjectGetTypedArrayBytesPtr(ctx.jsGlobalContextRef, o, nil) else { return nil }
            let n = JSObjectGetTypedArrayByteLength(ctx.jsGlobalContextRef, o, nil) / MemoryLayout<T>.size
            return Array(UnsafeBufferPointer(start: p.assumingMemoryBound(to: T.self), count: n))
        }
    }
}
