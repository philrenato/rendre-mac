// An Alembic clip (.abc, the Ogawa kind): a mesh whose shape is written out sample by sample. The web edition's reader
// and its numbers (rendre.html parseAlembicClipAll, _clipMeshAt, alembicSmoothNormals): every PolyMesh in the archive,
// its own transform chain (the first stored matrix) laid on each sample's points, winding reversed, smooth normals
// within 45 degrees, straight-line blending between two samples that have the same number of points.
//
// The file is mapped, never expanded: opening reads each sample once to check it, and a frame decodes the one or two
// samples it needs. A file is not to be trusted: every offset, count and index is checked, and anything that does not
// hold together is refused in words.
import Foundation

public struct AlembicError: Error, CustomStringConvertible, Sendable {
    public let description: String
    init(_ d: String) { description = d }
    static let damaged = AlembicError("This Alembic file is cut off or damaged. Export it again.")
}

/// What Rendre opens of a clip.
public struct AlembicLimits: Sendable {
    public var fileBytes = 4 << 30
    /// All meshes together, at their largest sample.
    public var triangles = 3_000_000
    /// Points (and face corners' indices) of one mesh in one sample.
    public var points = 6_000_000, indices = 18_000_000
    public var samples = 100_000, meshes = 512, objects = 10_000
    public init() {}
}

/// One PolyMesh of an archive. Samples stay in the file; `frame` decodes what it is asked for.
public final class AlembicMesh: @unchecked Sendable {
    struct Span: Hashable { var at: Int; var n: Int }   // a sample's payload, after its 16-byte key
    let data: Data
    public let path: [String]
    public let fps: Double
    /// Samples of the points.
    public let N: Int
    /// The most triangles any sample has.
    public private(set) var maxTriangles = 0
    let p: [Span], fi: [Span], fc: [Span]
    /// Column-major 4x4; nil when it is the identity.
    let world: [Double]?
    private let lock = NSLock()
    private var adjacency: (key: [Span], tri: [UInt32], start: [Int], list: [Int32], most: Int)?

    init(data: Data, path: [String], fps: Double, p: [Span], fi: [Span], fc: [Span], world: [Double]?) {
        self.data = data; self.path = path; self.fps = fps; self.p = p; self.fi = fi; self.fc = fc; self.world = world; N = p.count
    }

    public var name: String { path.joined(separator: "/") }

    private func words<T: BitwiseCopyable>(_ s: Span, _ type: T.Type) -> [T] {
        let n = s.n / 4
        if n == 0 { return [] }   // an empty sample; an empty array has no storage to copy into
        return [T](unsafeUninitializedCapacity: n) { out, count in
            data.withUnsafeBytes { src in _ = memcpy(out.baseAddress!, src.baseAddress! + s.at, n * 4) }
            count = n
        }
    }

    /// A sample's points in the stage's space of the file (its transform laid on).
    func points(_ i: Int) -> [Float] {
        var P = words(p[max(0, min(N - 1, i))], Float.self)
        guard let m = world else { return P }
        var k = 0
        while k + 2 < P.count {
            let x = Double(P[k]), y = Double(P[k + 1]), z = Double(P[k + 2])
            P[k] = Float(m[0] * x + m[4] * y + m[8] * z + m[12])
            P[k + 1] = Float(m[1] * x + m[5] * y + m[9] * z + m[13])
            P[k + 2] = Float(m[2] * x + m[6] * y + m[10] * z + m[14])
            k += 3
        }
        return P
    }

    private func spans(_ i: Int) -> (fi: Span, fc: Span) { (fi[max(0, min(fi.count - 1, i))], fc[max(0, min(fc.count - 1, i))]) }

    /// What the checks have read of a file: every payload once, however many samples point at it, and no more bytes in
    /// all than about four times the file (payloads laid over one another are not a clip).
    struct Checked {
        var budget: Int
        var points: [Span: [[Double]]] = [:]
        var indices: [Span: (min: Int32, max: Int32)] = [:]
        var counts: [Span: (used: Int, tris: Int)] = [:]
        init(fileBytes: Int) { budget = fileBytes * 4 + (1 << 20) }
        mutating func read(_ s: Span) throws {
            budget -= s.n
            guard budget >= 0 else { throw AlembicError.damaged }
        }
    }

    /// Reads every sample once: counts, indices and coordinates. Throws on the first that does not hold together.
    func check(_ limits: AlembicLimits, _ done: inout Checked) throws {
        let transform = world ?? []
        for i in 0 ..< N {
            let (a, b) = spans(i)
            guard p[i].n % 12 == 0, a.n % 4 == 0, b.n % 4 == 0 else { throw AlembicError.damaged }
            let nV = p[i].n / 12
            guard nV <= limits.points, a.n / 4 <= limits.indices, b.n / 4 <= limits.indices else {
                throw AlembicError("This Alembic clip is too big: one mesh has more than \(limits.points) points. Export it with fewer.")
            }
            let sum: (used: Int, tris: Int)
            if let c = done.counts[b] { sum = c } else {
                try done.read(b)
                var used = 0, tris = 0
                for c in words(b, Int32.self) {
                    guard c >= 0, c <= limits.indices else { throw AlembicError.damaged }
                    used += Int(c); tris += max(0, Int(c) - 2)
                }
                sum = (used, tris); done.counts[b] = sum
            }
            guard sum.used <= a.n / 4 else { throw AlembicError.damaged }
            guard sum.tris <= limits.triangles else {
                throw AlembicError("This Alembic clip is too big: more than \(limits.triangles) triangles in one sample. Export it with fewer.")
            }
            let range: (min: Int32, max: Int32)
            if let r = done.indices[a] { range = r } else {
                try done.read(a)
                var lo = Int32.max, hi = Int32.min
                for v in words(a, Int32.self) { lo = min(lo, v); hi = max(hi, v) }
                range = (lo, hi); done.indices[a] = range
            }
            guard a.n == 0 || (range.min >= 0 && Int(range.max) < nV) else { throw AlembicError.damaged }
            if !(done.points[p[i]]?.contains(transform) ?? false) {
                try done.read(p[i])
                for v in points(i) where !(abs(v) < 1e18) { throw AlembicError.damaged }
                done.points[p[i], default: []].append(transform)
            }
            maxTriangles = max(maxTriangles, sum.tris)
        }
    }

    /// The flat per-triangle points and normals at a (possibly fractional) sample index, in file space. `blend` off, or
    /// two samples whose point counts differ, holds the nearer sample.
    public func frame(_ fIdx: Double, blend: Bool) -> (pos: [Float], nrm: [Float]) {
        let f = fIdx.isFinite ? max(0, min(Double(N - 1), fIdx)) : 0
        let lo = Int(f.rounded(.down)), hi = min(N - 1, lo + 1), frac = f - Double(lo)
        var si = lo
        var P: [Float]
        if blend, hi != lo, frac > 1e-6, p[lo].n == p[hi].n {
            P = points(lo)
            let Q = points(hi)
            for i in 0 ..< P.count { P[i] = Float(Double(P[i]) + (Double(Q[i]) - Double(P[i])) * frac) }
        } else {
            si = max(0, min(N - 1, Int((f + 0.5).rounded(.down))))
            P = points(si)
        }
        let t = table(si)
        let nTri = t.tri.count / 3
        var pos = [Float](repeating: 0, count: nTri * 9)
        for c in 0 ..< nTri * 3 {
            let v = Int(t.tri[c]) * 3
            // a blend keeps the first sample's faces; a second sample of as many points holds every index they name
            if v + 2 < P.count { pos[c * 3] = P[v]; pos[c * 3 + 1] = P[v + 1]; pos[c * 3 + 2] = P[v + 2] }
        }
        return (pos, Self.smooth(pos, t.tri, t.start, t.list, most: t.most))
    }

    /// The faces of sample `i` fanned into triangles (winding reversed: Alembic is clockwise), and which triangles sit
    /// at each point. Kept for the last faces asked for: a deforming clip shares them across every sample.
    private func table(_ i: Int) -> (key: [Span], tri: [UInt32], start: [Int], list: [Int32], most: Int) {
        let (a, b) = spans(i)
        lock.lock(); defer { lock.unlock() }
        if let c = adjacency, c.key == [a, b] { return c }
        let idx = words(a, Int32.self), counts = words(b, Int32.self)
        var tri: [UInt32] = []
        tri.reserveCapacity(counts.reduce(0) { $0 + max(0, Int($1) - 2) } * 3)
        var fi = 0
        for c in counts {
            if c > 2 {
                for k in 0 ..< Int(c) - 2 { tri.append(UInt32(idx[fi])); tri.append(UInt32(idx[fi + k + 2])); tri.append(UInt32(idx[fi + k + 1])) }
            }
            fi += Int(c)
        }
        let nV = Int(tri.max() ?? 0) + (tri.isEmpty ? 0 : 1)
        var start = [Int](repeating: 0, count: nV + 1)
        for v in tri { start[Int(v) + 1] += 1 }
        for v in 0 ..< nV { start[v + 1] += start[v] }
        var fill = start, list = [Int32](repeating: 0, count: tri.count)
        for (c, v) in tri.enumerated() { list[fill[Int(v)]] = Int32(c / 3); fill[Int(v)] += 1 }
        var cost = 0
        for v in 0 ..< nV { let d = start[v + 1] - start[v]; if d <= Self.mostAtAPoint { cost += d * d } }
        let out = (key: [a, b], tri: tri, start: start, list: list, most: cost > 500_000_000 ? 256 : Self.mostAtAPoint)
        adjacency = out
        return out
    }

    static let mostAtAPoint = 4096

    /// alembicSmoothNormals: each corner takes the area-weighted sum of the triangles around its point that lie within
    /// 45 degrees of its own.
    static func smooth(_ pos: [Float], _ tri: [UInt32], _ start: [Int], _ list: [Int32], most: Int) -> [Float] {
        let nTri = pos.count / 9
        var fn = [Float](repeating: 0, count: nTri * 3), fu = fn
        for t in 0 ..< nTri {
            let i = t * 9
            let ux = Double(pos[i + 3]) - Double(pos[i]), uy = Double(pos[i + 4]) - Double(pos[i + 1]), uz = Double(pos[i + 5]) - Double(pos[i + 2])
            let vx = Double(pos[i + 6]) - Double(pos[i]), vy = Double(pos[i + 7]) - Double(pos[i + 1]), vz = Double(pos[i + 8]) - Double(pos[i + 2])
            let nx = uy * vz - uz * vy, ny = uz * vx - ux * vz, nz = ux * vy - uy * vx
            var l = v8hypot(nx, ny, nz); if l == 0 { l = 1 }
            fn[t * 3] = Float(nx); fn[t * 3 + 1] = Float(ny); fn[t * 3 + 2] = Float(nz)
            fu[t * 3] = Float(nx / l); fu[t * 3 + 1] = Float(ny / l); fu[t * 3 + 2] = Float(nz / l)
        }
        let cosT = cos(45 * Double.pi / 180)
        var n = [Float](repeating: 0, count: pos.count)
        for t in 0 ..< nTri {
            let ax = Double(fu[t * 3]), ay = Double(fu[t * 3 + 1]), az = Double(fu[t * 3 + 2])
            for k in 0 ..< 3 {
                let v = Int(tri[t * 3 + k])
                var sx = 0.0, sy = 0.0, sz = 0.0
                if start[v + 1] - start[v] > most { let o = t * 9 + k * 3; n[o] = Float(ax); n[o + 1] = Float(ay); n[o + 2] = Float(az); continue }
                for j in start[v] ..< start[v + 1] {
                    let u = Int(list[j]) * 3
                    if Double(fu[u]) * ax + Double(fu[u + 1]) * ay + Double(fu[u + 2]) * az < cosT { continue }
                    sx += Double(fn[u]); sy += Double(fn[u + 1]); sz += Double(fn[u + 2])
                }
                let l = v8hypot(sx, sy, sz), o = t * 9 + k * 3
                if l > 0 { n[o] = Float(sx / l); n[o + 1] = Float(sy / l); n[o + 2] = Float(sz / l) }
                else { n[o] = Float(ax); n[o + 1] = Float(ay); n[o + 2] = Float(az) }
            }
        }
        return n
    }
}

/// A mesh of a clip as the stage plays it.
public final class AlembicTrack: @unchecked Sendable {
    public let mesh: AlembicMesh
    /// The scene's film.interpolateParts (on unless it says otherwise).
    public var blend: Bool
    public init(_ mesh: AlembicMesh, blend: Bool = true) { self.mesh = mesh; self.blend = blend }
}

public enum Alembic {
    /// Every PolyMesh of the file, in tree order, each sample read once and checked.
    public static func read(_ data: Data, limits: AlembicLimits = AlembicLimits()) throws -> [AlembicMesh] {
        guard data.count <= limits.fileBytes else {
            throw AlembicError("This Alembic file is over \(limits.fileBytes >> 30) GB, more than Rendre opens. Export a shorter or lighter clip.")
        }
        var r = Reader(data: data.startIndex == 0 ? data : Data(data), limits: limits)
        return try r.meshes()
    }

    struct Property {
        var kind: Int, pod: Int, extent: Int, n: Int
        var constant: Bool, firstLast: Bool, ts: Int
        var child: UInt64
    }

    struct Reader {
        let data: Data
        let limits: AlembicLimits
        var objects = 0, budget = 8_000_000
        var samplings: [(tpc: Double, per: Int)] = []
        var found: [AlembicMesh] = []
        static let dataBit: UInt64 = 1 << 63

        func u8(_ at: Int) throws -> Int {
            guard at >= 0, at < data.count else { throw AlembicError.damaged }
            return Int(data[at])
        }
        func word<T: FixedWidthInteger>(_ at: Int, _: T.Type) throws -> T {
            guard at >= 0, at <= data.count - MemoryLayout<T>.size else { throw AlembicError.damaged }
            return T(littleEndian: data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: at, as: T.self) })
        }
        func f64(_ at: Int) throws -> Double { Double(bitPattern: try word(at, UInt64.self)) }

        /// A group's children, unread.
        mutating func group(_ child: UInt64) throws -> [UInt64] {
            guard child & Self.dataBit == 0 else { throw AlembicError.damaged }
            if child == 0 { return [] }
            guard child < UInt64(data.count) else { throw AlembicError.damaged }
            let at = Int(child), n = try word(at, UInt64.self)
            guard n <= UInt64(max(0, data.count - at - 8) / 8), Int(n) <= budget else { throw AlembicError.damaged }
            budget -= Int(n)
            return try (0 ..< Int(n)).map { try word(at + 8 + 8 * $0, UInt64.self) }
        }

        /// A data child's bytes, as a range of the file.
        func bytes(_ child: UInt64) throws -> Range<Int> {
            guard child & Self.dataBit != 0 else { throw AlembicError.damaged }
            let o = child & ~Self.dataBit
            if o == 0 { return 0 ..< 0 }
            guard o < UInt64(data.count) else { throw AlembicError.damaged }
            let at = Int(o), n = try word(at, UInt64.self)
            guard n <= UInt64(max(0, data.count - at - 8)) else { throw AlembicError.damaged }
            return at + 8 ..< at + 8 + Int(n)
        }

        func text(_ at: Int, _ n: Int, end: Int) throws -> String {
            guard n >= 0, n <= 4096, at + n <= end else { throw AlembicError.damaged }
            return String(decoding: data[at ..< at + n], as: UTF8.self)
        }

        /// A compound property's members by name.
        mutating func compound(_ child: UInt64) throws -> [String: Property] {
            let kids = try group(child)
            var out: [String: Property] = [:]
            guard let last = kids.last else { return out }
            let h = try bytes(last)
            var at = h.lowerBound, i = 0
            while at < h.upperBound {
                guard i < kids.count - 1 else { throw AlembicError.damaged }
                let info = try word(at, UInt32.self); at += 4
                let hint = Int(info >> 2) & 3
                guard hint < 3 else { throw AlembicError.damaged }
                func count() throws -> Int {
                    let v: Int
                    switch hint {
                    case 0: v = try u8(at)
                    case 1: v = Int(try word(at, UInt16.self))
                    default: v = Int(try word(at, UInt32.self))
                    }
                    at += 1 << hint
                    guard at <= h.upperBound else { throw AlembicError.damaged }
                    return v
                }
                var p = Property(kind: Int(info & 3), pod: Int(info >> 4) & 15, extent: Int(info >> 12) & 255, n: 1,
                                 constant: info & 0x800 != 0, firstLast: info & 0x200 != 0, ts: 0, child: kids[i])
                if p.kind != 0 {
                    p.n = try count()
                    if p.firstLast { _ = try count(); _ = try count() }
                    if info & 0x100 != 0 { p.ts = try count() }
                }
                let nl = try count()
                let name = try text(at, nl, end: h.upperBound); at += nl
                if (info >> 20) & 255 == 255 { let ml = try count(); guard at + ml <= h.upperBound else { throw AlembicError.damaged }; at += ml }
                out[name] = p
                i += 1
            }
            return out
        }

        /// An object: its properties' group and its child objects by name.
        mutating func object(_ child: UInt64) throws -> (props: UInt64, children: [(String, UInt64)]) {
            objects += 1
            guard objects <= limits.objects else { throw AlembicError.damaged }
            let kids = try group(child)
            guard let props = kids.first else { throw AlembicError.damaged }
            var children: [(String, UInt64)] = []
            if kids.count > 2 {
                let h = try bytes(kids[kids.count - 1])
                var at = h.lowerBound
                for i in 1 ..< kids.count - 1 {
                    let nl = Int(try word(at, UInt32.self)); at += 4
                    let name = try text(at, nl, end: h.upperBound); at += nl
                    let meta = try u8(at); at += 1
                    if meta == 255 { let ml = Int(try word(at, UInt32.self)); at += 4; guard ml <= h.upperBound - at else { throw AlembicError.damaged }; at += ml }
                    children.append((name, kids[i]))
                }
            }
            return (props, children)
        }

        /// The first stored matrix of an Xform's values (nil: not one the reader takes), as the web reads it.
        mutating func matrix(_ xform: Property) throws -> [Double]? {
            guard xform.kind == 0, let vals = try compound(xform.child)[".vals"] else { return nil }
            guard let first = try group(vals.child).first, first & Self.dataBit != 0 else { return nil }
            let r = try bytes(first)
            guard r.count >= 16 + 128 else { return nil }
            let m = try (0 ..< 16).map { try f64(r.lowerBound + 16 + $0 * 8) }
            guard m.allSatisfy({ abs($0) < 1e18 }) else { throw AlembicError.damaged }
            return m
        }

        /// An array property's samples.
        mutating func samples(_ p: Property, _ name: String, pod: Int, extent: Int) throws -> [AlembicMesh.Span] {
            if p.firstLast { throw AlembicError("This Alembic file leaves out repeated samples, which Rendre doesn’t read yet. Export it writing every sample.") }
            guard p.kind == 2 || p.kind == 3, p.pod == pod, p.extent == extent else {
                throw AlembicError("This Alembic file stores \(name) in a form Rendre doesn’t read.")
            }
            guard p.n >= 1 else { throw AlembicError.damaged }
            guard p.n <= limits.samples else { throw AlembicError("This Alembic clip has more than \(limits.samples) samples, more than Rendre plays.") }
            let kids = try group(p.child)
            func span(_ i: Int) throws -> AlembicMesh.Span {
                guard i * 2 < kids.count else { throw AlembicError.damaged }
                let r = try bytes(kids[i * 2])
                if r.isEmpty { return AlembicMesh.Span(at: 0, n: 0) }
                guard r.count >= 16 else { throw AlembicError.damaged }
                return AlembicMesh.Span(at: r.lowerBound + 16, n: r.count - 16)
            }
            if p.constant { return [AlembicMesh.Span](repeating: try span(0), count: p.n) }
            return try (0 ..< p.n).map(span)
        }

        mutating func walk(_ child: UInt64, _ path: [String], _ parent: [Double], _ depth: Int) throws {
            guard depth <= 64 else { throw AlembicError.damaged }
            let o = try object(child)
            let props = try compound(o.props)
            var world = parent
            if let x = props[".xform"], let m = try matrix(x) {
                var r = [Double](repeating: 0, count: 16)
                for col in 0 ..< 4 { for row in 0 ..< 4 { var s = 0.0; for k in 0 ..< 4 { s += parent[k * 4 + row] * m[col * 4 + k] }; r[col * 4 + row] = s } }
                world = r
            }
            if let g = props[".geom"], g.kind == 0 {
                let geom = try compound(g.child)
                if let P = geom["P"], let fi = geom[".faceIndices"], let fc = geom[".faceCounts"] {
                    let p = try samples(P, "points", pod: 10, extent: 3)
                    let a = try samples(fi, "face indices", pod: 6, extent: 1)
                    let b = try samples(fc, "face counts", pod: 6, extent: 1)
                    var fps = 24.0
                    if samplings.indices.contains(P.ts), samplings[P.ts].per == 1, samplings[P.ts].tpc > 1e-4, samplings[P.ts].tpc < 1e4 { fps = 1 / samplings[P.ts].tpc }
                    let identity: [Double] = [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1]
                    let wx = zip(world, identity).allSatisfy { abs($0 - $1) < 1e-9 } ? nil : world
                    guard found.count < limits.meshes else { throw AlembicError("This Alembic file holds more than \(limits.meshes) meshes, more than Rendre opens.") }
                    found.append(AlembicMesh(data: data, path: path, fps: fps, p: p, fi: a, fc: b, world: wx))
                }
            }
            for (i, c) in o.children.enumerated() where c.1 & Self.dataBit == 0 {
                try walk(c.1, path + [c.0.isEmpty ? "#\(i)" : c.0], world, depth + 1)
            }
        }

        mutating func meshes() throws -> [AlembicMesh] {
            if data.starts(with: [0x89, 0x48, 0x44, 0x46]) { throw AlembicError("This is the old HDF5 kind of Alembic. Export it again with Ogawa chosen.") }
            guard data.count >= 16, data.starts(with: Array("Ogawa".utf8)) else { throw AlembicError("This isn’t an Alembic file.") }
            guard data[5] == 0xff else { throw AlembicError("This Alembic file wasn’t finished being written. Export it again.") }
            guard data[6] == 0, data[7] == 1 else { throw AlembicError("This is a version of Alembic Rendre doesn’t read.") }
            let root = try group(try word(8, UInt64.self))
            guard root.count >= 5 else { throw AlembicError.damaged }
            let ts = try bytes(root[4])
            var at = ts.lowerBound
            while at < ts.upperBound {
                guard at + 16 <= ts.upperBound, samplings.count < 1024 else { throw AlembicError.damaged }
                let tpc = try f64(at + 4), per = Int(try word(at + 12, UInt32.self))
                at += 16
                guard per <= (ts.upperBound - at) / 8 else { throw AlembicError.damaged }
                at += per * 8
                samplings.append((tpc, per))
            }
            let top = try object(root[2])
            let identity: [Double] = [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1]
            for (i, c) in top.children.enumerated() where c.1 & Self.dataBit == 0 {
                try walk(c.1, [c.0.isEmpty ? "#\(i)" : c.0], identity, 1)
            }
            guard !found.isEmpty else { throw AlembicError("No mesh found in this Alembic file.") }
            var total = 0, done = AlembicMesh.Checked(fileBytes: data.count)
            for m in found {
                try m.check(limits, &done)
                total += m.maxTriangles
                guard total <= limits.triangles else { throw AlembicError("This Alembic clip is too big: more than \(limits.triangles) triangles in one sample. Export it with fewer.") }
            }
            return found
        }
    }
}
