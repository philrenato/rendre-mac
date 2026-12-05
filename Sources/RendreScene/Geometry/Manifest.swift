import Foundation
import simd

/// The export manifest (rtBuildManifest): triangle count, the mm bounding box, the signed-tetrahedron volume, a
/// per-part closed 2-manifold check over positions welded at 1e-4 units (the zero-area triangles a weld makes are
/// dropped, so a duplicated vertex never reads as an open edge), and the weight at a manufacturing density.
public enum Manifest {
    public struct Material: Sendable { public let key: String, label: String, density: Double }
    /// g/cm³ (RT_MANIFEST_MATERIALS).
    public static let materials: [Material] = [
        .init(key: "pla", label: "PLA plastic", density: 1.24), .init(key: "abs", label: "ABS plastic", density: 1.04),
        .init(key: "nylon", label: "Nylon (SLS)", density: 1.01), .init(key: "resin", label: "Resin (SLA)", density: 1.15),
        .init(key: "aluminum", label: "Aluminum", density: 2.70), .init(key: "brass", label: "Brass", density: 8.50),
        .init(key: "bronze", label: "Bronze", density: 8.80), .init(key: "steel", label: "Stainless steel", density: 8.00),
        .init(key: "titanium", label: "Titanium", density: 4.51), .init(key: "silver", label: "Sterling silver", density: 10.36),
        .init(key: "gold14", label: "14k gold", density: 13.07), .init(key: "gold18", label: "18k gold", density: 15.58),
        .init(key: "gold24", label: "24k gold (fine)", density: 19.32),
    ]

    public struct Closure: Sendable { public let boundary: Int, nonManifold: Int; public var closed: Bool { boundary == 0 && nonManifold == 0 } }
    public struct Report: Sendable {
        public let text: String, triangles: Int, volumeCm3: Double, grams: Double, watertight: Bool
        public let open: [(name: String, closure: Closure)]
    }

    /// Every undirected edge of the welded mesh shared by exactly two faces.
    public static func closure(_ p: [Float]) -> Closure {
        struct K: Hashable { let x, y, z: Int64 }
        var ids: [K: Int32] = [:]
        func id(_ o: Int) -> Int32 {
            let k = K(x: Int64((Double(p[o]) * 1e4).rounded()), y: Int64((Double(p[o + 1]) * 1e4).rounded()), z: Int64((Double(p[o + 2]) * 1e4).rounded()))
            if let i = ids[k] { return i }
            let i = Int32(ids.count); ids[k] = i; return i
        }
        var edges: [Int64: Int32] = [:]
        var t = 0
        while t + 8 < p.count {
            let f = [id(t), id(t + 3), id(t + 6)]
            t += 9
            if f[0] == f[1] || f[1] == f[2] || f[0] == f[2] { continue }
            for i in 0 ..< 3 {
                let a = f[i], b = f[(i + 1) % 3]
                edges[Int64(min(a, b)) << 32 | Int64(max(a, b)), default: 0] += 1
            }
        }
        var boundary = 0, non = 0
        for v in edges.values { if v == 1 { boundary += 1 } else if v != 2 { non += 1 } }
        return Closure(boundary: boundary, nonManifold: non)
    }

    /// |Σ a·(b×c)| / 6 in mm³, as cm³.
    public static func volumeCm3(_ p: [Float], mmPerUnit M: Double) -> Double {
        var v = 0.0, t = 0
        while t + 8 < p.count {
            let a = SIMD3(Double(p[t]), Double(p[t + 1]), Double(p[t + 2])) * M
            let b = SIMD3(Double(p[t + 3]), Double(p[t + 4]), Double(p[t + 5])) * M
            let c = SIMD3(Double(p[t + 6]), Double(p[t + 7]), Double(p[t + 8])) * M
            v += a.x * (b.y * c.z - b.z * c.y) - a.y * (b.x * c.z - b.z * c.x) + a.z * (b.x * c.y - b.y * c.x)
            t += 9
        }
        return abs(v / 6) / 1000
    }

    public static func build(parts: [(name: String, positions: [Float])], mmPerUnit M: Double, scale: String, material: Material,
                             date: Date = Date()) -> Report? {
        guard !parts.isEmpty else { return nil }
        var tris = 0, vol = 0.0, open: [(String, Closure)] = []
        var lo = SIMD3<Double>(repeating: .infinity), hi = -lo
        for p in parts {
            tris += p.positions.count / 9
            vol += volumeCm3(p.positions, mmPerUnit: M)
            let c = closure(p.positions)
            if !c.closed { open.append((p.name, c)) }
            var i = 0
            while i + 2 < p.positions.count {
                let q = SIMD3(Double(p.positions[i]), Double(p.positions[i + 1]), Double(p.positions[i + 2])); lo = simd_min(lo, q); hi = simd_max(hi, q); i += 3
            }
        }
        let grams = vol * material.density
        func issues(_ c: Closure) -> String {
            var b: [String] = []
            if c.boundary > 0 { b.append("\(c.boundary) open edge\(c.boundary == 1 ? "" : "s")") }
            if c.nonManifold > 0 { b.append("\(c.nonManifold) edge\(c.nonManifold == 1 ? "" : "s") shared by more than two faces") }
            return b.joined(separator: " and ")
        }
        let wt = open.isEmpty ? "✓ closed 2-manifold — ready to slice / cast"
            : "⚠ \(open.count) of \(parts.count) part(s) not closed (\(open.map { "\($0.0): \(issues($0.1))" }.joined(separator: "; "))) — repair before manufacture"
        let s = (hi - lo) * M
        let nf = NumberFormatter(); nf.numberStyle = .decimal
        let day = ISO8601DateFormatter.string(from: date, timeZone: .current, formatOptions: [.withFullDate])
        let text = [
            "Rendre — export manifest",
            "=========================",
            "exported    " + day,
            "parts       \(parts.count)",
            "mesh        \(nf.string(from: NSNumber(value: tris)) ?? "\(tris)") triangles",
            "watertight  " + wt,
            "dimensions  " + String(format: "%.1f × %.1f × %.1f mm", s.x, s.y, s.z),
            "scale       " + scale,
            "volume      " + String(format: "%.3f cm³", vol),
            "material    \(material.label) · " + String(format: grams < 10 ? "%.2f" : "%.1f", grams) + " g (density " + String(format: "%g", material.density) + " g/cm³)",
            "",
            "made with Rendre · renato.design — a sketch/render tool; verify dimensions and",
            "closure with your slicer/CAM software before manufacture.",
            "",
        ].joined(separator: "\n")
        return Report(text: text, triangles: tris, volumeCm3: vol, grams: grams, watertight: open.isEmpty, open: open.map { ($0.0, $0.1) })
    }
}
