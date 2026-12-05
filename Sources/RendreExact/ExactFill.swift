// Saved import parts that carry their exact surfaces and no mesh (posFromExact) get their import cut back: each
// distinct body cut once at its record's chord and angle (the bundle's solveCut, as the web's _rtExactFill), placed
// through each part's frame and exact.xf, the bodies spread over a few cutters. A cut that comes back with another
// hash (a newer cutter) replaces the record's; a part whose body no longer cuts stays, empty, and is named.
import Foundation
import RendreDoc
import simd

public enum ExactFill {
    /// A part saved as its surfaces alone.
    public static func needs(_ p: RendrePart) -> Bool {
        guard p.mesh == nil, p.src == "import", let e = p.raw["exact"]?.object, e["body"]?.object != nil,
              e["hash"]?.string != nil, let f = e["frame"]?.doubles, f.count == 4 else { return false }
        return true
    }

    /// The record's map from its cut to the part's points: y = A · (s·x + t), A from `xf` (identity without one).
    static func placing(_ e: JSONObject) -> (s: Double, t: SIMD3<Double>, A: simd_double4x4)? {
        guard let f = e["frame"]?.doubles, f.count == 4 else { return nil }
        var A = matrix_identity_double4x4
        if let x = e["xf"]?.doubles, x.count == 12 {
            A = simd_double4x4(SIMD4(x[0], x[1], x[2], 0), SIMD4(x[3], x[4], x[5], 0), SIMD4(x[6], x[7], x[8], 0), SIMD4(x[9], x[10], x[11], 1))
        }
        return (f[0], SIMD3(f[1], f[2], f[3]), A)
    }

    /// Two vertices of the cut before its placement (the first and the middle one): `probe`, six numbers.
    public static func probe(cut pos: [Float]) -> JSON? {
        let n = pos.count / 3
        guard n > 0 else { return nil }
        let m = (n / 2) * 3
        return .array([pos[0], pos[1], pos[2], pos[m], pos[m + 1], pos[m + 2]].map { .num(Double($0)) })
    }

    /// The probe of a mesh known to be its record's cut (an import), read back through the placement.
    public static func probe(mesh pos: [Float], record e: JSONObject) -> JSON? {
        guard let (s, t, A) = placing(e), s != 0, pos.count >= 3 else { return nil }
        let Ai = A.inverse
        func back(_ i: Int) -> [Double] {
            let q = Ai * SIMD4(Double(pos[i]), Double(pos[i + 1]), Double(pos[i + 2]), 1)
            let x = (SIMD3(q.x, q.y, q.z) - t) / s
            return [x.x, x.y, x.z]
        }
        return .array((back(0) + back(((pos.count / 3) / 2) * 3)).map { .num($0) })
    }

    /// Whether the part's points stand where its record puts its cut: the probe's two vertices, placed, on the
    /// mesh's first and middle vertices.
    public static func standsAtCut(_ p: RendrePart) -> Bool {
        guard let e = p.raw["exact"]?.object, let pr = e["probe"]?.doubles, pr.count == 6, let (s, t, A) = placing(e),
              let pos = p.mesh?.positions.values, pos.count >= 3 else { return false }
        let m = ((pos.count / 3) / 2) * 3
        for (k, i) in [(0, 0), (3, m)] {
            let q = A * SIMD4(SIMD3(pr[k], pr[k + 1], pr[k + 2]) * s + t, 1)
            let d = SIMD3(Double(pos[i]), Double(pos[i + 1]), Double(pos[i + 2])) - SIMD3(q.x, q.y, q.z)
            if simd_length(d) > 1e-4 * (1 + simd_length(SIMD3(q.x, q.y, q.z))) { return false }
        }
        return true
    }

    /// Fills `doc`'s surfaces-only parts in place; the names of the parts left out.
    @discardableResult
    public static func fill(_ doc: RendreDocument, bundle: URL, threads: Int = 0) throws -> [String] {
        let idx = doc.parts.indices.filter { needs(doc.parts[$0]) }
        guard !idx.isEmpty else { return [] }
        struct Job { let key: String; let json: String; let chord: Double; let angle: Double }
        var jobs: [Job] = [], jobOf: [Int: Int] = [:], seen: [String: Int] = [:]
        for k in idx {
            let e = doc.parts[k].raw["exact"]!.object!
            let h = e["hash"]!.string!, c = e["chord"]?.double ?? 0, a = e["angle"]?.double ?? 15
            let id = "\(h)|\(c)|\(a)"
            if let j = seen[id] { jobOf[k] = j; continue }
            seen[id] = jobs.count; jobOf[k] = jobs.count
            jobs.append(Job(key: h, json: String(decoding: JSONCodec.serialize(e["body"]!), as: UTF8.self), chord: c, angle: a))
        }
        let sink = Sink(count: jobs.count)
        let n = max(1, min(jobs.count, threads > 0 ? threads : max(1, ProcessInfo.processInfo.activeProcessorCount - 1), 8))
        let box = UncheckedBox(value: jobs)
        DispatchQueue.concurrentPerform(iterations: n) { lane in
            let cutter: ViewCutter
            do { cutter = try ViewCutter(bundle: bundle) } catch { sink.fail(error); return }
            for j in stride(from: lane, to: box.value.count, by: n) {
                let job = box.value[j]
                sink.put(j, try? cutter.solve(key: job.key, body: job.json, chord: job.chord, angle: job.angle))
            }
        }
        var results = sink.results
        if results.contains(where: { $0 == nil }), let cutter = try? ViewCutter(bundle: bundle) {
            for j in results.indices where results[j] == nil {
                let job = jobs[j]
                results[j] = try? cutter.solve(key: job.key, body: job.json, chord: job.chord, angle: job.angle)
            }
        }
        let mut = ProcessInfo.processInfo.environment["RENDRE_GATE_MUTATION"] ?? ""
        if mut.contains("fillRefusesFirst"), !results.isEmpty { results[0] = nil }
        if let e = sink.opened, results.allSatisfy({ $0 == nil }) { throw e }
        var parts = doc.parts, lost: [String] = [], drop = Set<Int>()
        for k in idx {
            // a body that does not cut stays: no triangles, its surfaces and posFromExact kept for the next save
            guard let r = results[jobOf[k]!] else {
                lost.append(parts[k].name ?? "a part")
                parts[k].mesh = RendreMesh(positions: RendreGeometry(values: []), normals: RendreGeometry(values: []))
                if mut.contains("fillDropsLost") { drop.insert(k) }
                continue
            }
            var e = parts[k].raw["exact"]!.object!
            let f = e["frame"]!.doubles!, s = f[0], t = SIMD3(f[1], f[2], f[3])
            var A = matrix_identity_double4x4
            if let x = e["xf"]?.doubles, x.count == 12 {
                A = simd_double4x4(SIMD4(x[0], x[1], x[2], 0), SIMD4(x[3], x[4], x[5], 0), SIMD4(x[6], x[7], x[8], 0), SIMD4(x[9], x[10], x[11], 1))
            }
            let L = simd_double3x3(SIMD3(A.columns.0.x, A.columns.0.y, A.columns.0.z), SIMD3(A.columns.1.x, A.columns.1.y, A.columns.1.z),
                                   SIMD3(A.columns.2.x, A.columns.2.y, A.columns.2.z))
            let N = L.inverse.transpose
            var pos = r.positions, nrm = r.normals
            var i = 0
            while i + 2 < pos.count {
                let m = SIMD3(Double(pos[i]), Double(pos[i + 1]), Double(pos[i + 2])) * s + t
                let q = A * SIMD4(m, 1)
                pos[i] = Float(q.x); pos[i + 1] = Float(q.y); pos[i + 2] = Float(q.z)
                let v = N * SIMD3(Double(nrm[i]), Double(nrm[i + 1]), Double(nrm[i + 2])), l = simd_length(v)
                if l > 0 { nrm[i] = Float(v.x / l); nrm[i + 1] = Float(v.y / l); nrm[i + 2] = Float(v.z / l) }
                i += 3
            }
            parts[k].mesh = RendreMesh(positions: RendreGeometry(values: pos), normals: RendreGeometry(values: nrm))
            parts[k].nrmFlat = false
            parts[k].raw["posFromExact"] = nil
            if r.hash != e["hash"]?.string { e["hash"] = .string(r.hash); e["tris"] = .num(Double(pos.count / 9)) }
            e["probe"] = probe(cut: r.positions)
            parts[k].raw["exact"] = .object(e)
        }
        doc.parts = drop.isEmpty ? parts : parts.indices.filter { !drop.contains($0) }.map { parts[$0] }
        if !lost.isEmpty {
            let line = "\(lost.joined(separator: ", ")) did not cut from \(lost.count == 1 ? "its" : "their") surfaces: shown empty, kept in the file."
            doc.importNote = doc.importNote.map { $0 + " " + line } ?? line
        }
        return lost
    }

    /// The .rendre at `url` with its surfaces-only parts filled, the last few kept by path, size and date so the
    /// document's own re-reads of its source cut nothing again.
    public static func load(url: URL, bundle: URL) throws -> RendreDocument {
        let doc = try RendreDocument.load(url: url)
        guard doc.parts.contains(where: needs) else { return doc }
        let a = try? FileManager.default.attributesOfItem(atPath: url.path)
        let key = "\(url.standardizedFileURL.path)|\((a?[.size] as? Int) ?? -1)|\(((a?[.modificationDate] as? Date)?.timeIntervalSince1970) ?? 0)"
        cacheLock.lock()
        if let hit = cache.first(where: { $0.key == key }) { cacheLock.unlock(); return hit.doc.copy(parts: hit.doc.parts) }
        cacheLock.unlock()
        try fill(doc, bundle: bundle)
        cacheLock.lock()
        cache.removeAll { $0.key == key }
        cache.append((key, doc.copy(parts: doc.parts)))
        if cache.count > 3 { cache.removeFirst() }
        cacheLock.unlock()
        return doc
    }

    nonisolated(unsafe) private static var cache: [(key: String, doc: RendreDocument)] = []
    private static let cacheLock = NSLock()
}

private struct UncheckedBox<T>: @unchecked Sendable { let value: T }

private final class Sink: @unchecked Sendable {
    typealias Out = (positions: [Float], normals: [Float], hash: String)
    private let lock = NSLock()
    private(set) var results: [Out?]
    private(set) var opened: Error?
    init(count: Int) { results = Array(repeating: nil, count: count) }
    func put(_ j: Int, _ r: Out?) { lock.lock(); results[j] = r; lock.unlock() }
    func fail(_ e: Error) { lock.lock(); opened = e; lock.unlock() }
}
