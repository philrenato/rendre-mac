import Foundation

extension Mesh {
    /// Binary when 84 + count·50 equals the file length (the web's test), ASCII otherwise.
    /// STL carries no up axis; it is read Z-up like 3DM: (x,y,z) → (x,z,-y). Normals in the file
    /// are ignored and `normals` stays empty (flat).
    public static func loadSTL(_ data: Data, name: String) throws -> Mesh {
        let n = data.count
        let positions: [Float] = try data.withUnsafeBytes { raw -> [Float] in
            guard let base = raw.baseAddress else { return [] }
            if n >= 84 {
                let c = Int(raw.loadUnaligned(fromByteOffset: 80, as: UInt32.self).littleEndian)
                if 84 + c * 50 == n { return binarySTL(base, count: c) }
            }
            return try asciiSTL(base.assumingMemoryBound(to: UInt8.self), count: n)
        }
        return Mesh(name: name, positions: positions)
    }

    static func binarySTL(_ base: UnsafeRawPointer, count c: Int) -> [Float] {
        [Float](unsafeUninitializedCapacity: c * 9) { out, initialized in
            var o = base + 84 + 12
            var w = 0
            for _ in 0..<c {
                for v in 0..<3 {
                    let x = o.loadUnaligned(fromByteOffset: v * 12, as: Float.self)
                    let y = o.loadUnaligned(fromByteOffset: v * 12 + 4, as: Float.self)
                    let z = o.loadUnaligned(fromByteOffset: v * 12 + 8, as: Float.self)
                    out[w] = x; out[w + 1] = z; out[w + 2] = -y
                    w += 3
                }
                o += 50
            }
            initialized = c * 9
        }
    }

    /// Every `vertex x y z` triple in file order, three per facet.
    static func asciiSTL(_ p: UnsafePointer<UInt8>, count n: Int) throws -> [Float] {
        var out: [Float] = []
        out.reserveCapacity(max(0, n / 250) * 9)   // ~250 bytes per facet in typical exporters
        var s = ByteScanner(p, count: n)
        while true {
            s.skipWhitespace()
            if s.atEnd { break }
            let t = s.i
            s.skipToken()
            if s.i == t { s.i += 1; continue }   // a control byte: neither space nor token
            // "vertex" = 76 65 72 74 65 78
            if s.i - t == 6, p[t] | 0x20 == 0x76, p[t + 1] | 0x20 == 0x65, p[t + 2] | 0x20 == 0x72,
               p[t + 3] | 0x20 == 0x74, p[t + 4] | 0x20 == 0x65, p[t + 5] | 0x20 == 0x78 {
                guard let x = s.float(), let y = s.float(), let z = s.float() else {
                    throw MeshImportError.malformed("STL vertex at byte \(t)")
                }
                out.append(x); out.append(z); out.append(-y)
            }
        }
        out.removeLast(out.count % 9)
        return out
    }
}
