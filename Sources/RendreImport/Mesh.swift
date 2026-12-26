import Foundation

/// A triangle soup in file units. `positions` and `normals` hold 9 floats per triangle
/// (three vertices × xyz), the web edition's tri layout. `normals` is empty for a flat-shaded
/// mesh (STL), where the face normal is derived from the positions.
public struct Mesh: Sendable {
    public var name: String
    public var positions: [Float]
    public var normals: [Float]
    /// Contiguous triangle ranges, one per OBJ group/object or glTF primitive, in file order.
    /// Empty means one part covering every triangle.
    public var parts: [MeshPart] = []
    /// Texture coordinates, 6 floats per triangle (three corners × uv, v reading down from the image's top), for the
    /// parts whose `hasUV` is set; empty when no part carries them.
    public var uv: [Float] = []
    /// Meters per file unit when the format fixes it (glTF: 1). Nil when the file carries no unit.
    public var metersPerUnit: Double? = nil
    /// A glTF's variants, cameras and lights.
    public var gltf: GLTFExtras?
    /// What was left out of the model, a sentence each.
    public var notes: [String] = []
    public var triangleCount: Int { positions.count / 9 }

    public init(name: String, positions: [Float], normals: [Float] = []) {
        self.name = name
        self.positions = positions
        self.normals = normals
    }

    public func bounds() -> (min: SIMD3<Float>, max: SIMD3<Float>) {
        var lo = SIMD3<Float>(repeating: .infinity), hi = SIMD3<Float>(repeating: -.infinity)
        positions.withUnsafeBufferPointer { p in
            var i = 0
            let n = p.count
            while i + 2 < n {
                let v = SIMD3<Float>(p[i], p[i + 1], p[i + 2])
                lo = pointwiseMin(lo, v); hi = pointwiseMax(hi, v)
                i += 3
            }
        }
        return (lo, hi)
    }
}

/// glTF metallic-roughness factors, linear, as the file stores them. Defaults follow the spec.
public struct MeshMaterial: Sendable, Equatable {
    public var name: String?
    public var baseColor: SIMD4<Float> = SIMD4(1, 1, 1, 1)
    public var metallic: Float = 1
    public var roughness: Float = 1
    /// The base-color picture's bytes (a GLB bufferView or a data: URI) and its name.
    public var image: Data?
    public var imageMime: String?
    public var imageName: String?
    /// metallicRoughnessTexture (green rough, blue metal) and normalTexture, the same way.
    public var roughImage: Data?, roughMime: String?
    public var normalImage: Data?, normalMime: String?
    /// Where a non-glTF material came from ("mtl", "usd"); nil for glTF's own. `baseColor` is linear either way.
    public var source: String?
    /// 1 − dissolve (an .mtl's d or Tr).
    public var transparency: Float = 0
    /// Only a color is known: metal and roughness are the defaults, not the file's.
    public var colorOnly = false
    /// The rest of a glTF material: glass, coat, sheen, grain, glow, opacity.
    public var look: GLTFLook?
    public init(name: String? = nil, baseColor: SIMD4<Float> = SIMD4(1, 1, 1, 1), metallic: Float = 1, roughness: Float = 1) {
        self.name = name; self.baseColor = baseColor; self.metallic = metallic; self.roughness = roughness
    }
}

public struct MeshPart: Sendable {
    public var name: String
    public var firstTriangle: Int
    public var triangleCount: Int
    public var material: MeshMaterial?
    /// The part's triangles carry texture coordinates in the mesh's `uv`.
    public var hasUV = false
    /// The part is a skinned primitive: its triangles are the first frame of its clip, and this plays the rest.
    public var rig: RigAttachment?
    /// A glTF's COLOR_0 at each corner, linear r, g, b, a; empty without one (or all white).
    public var colors: [Float] = []
    /// The material each of the file's variants puts on the part, by variant index.
    public var variants: [Int: MeshMaterial] = [:]
    public init(name: String, firstTriangle: Int, triangleCount: Int, material: MeshMaterial? = nil, hasUV: Bool = false) {
        self.name = name; self.firstTriangle = firstTriangle; self.triangleCount = triangleCount; self.material = material; self.hasUV = hasUV
    }
}

public enum MeshImportError: Error, CustomStringConvertible {
    case unsupported(String)
    case malformed(String)
    case empty(String)
    /// Its meshes need a decoder Rendre does not carry (Draco, meshopt).
    case packed(String)
    public var description: String {
        switch self {
        case .unsupported(let s): return "unsupported: \(s)"
        case .malformed(let s): return "malformed: \(s)"
        case .empty(let s): return "no mesh found in \(s)"
        case .packed(let s): return "its meshes are compressed (\(s)); export it without compression"
        }
    }
}

extension Mesh {
    /// Loads STL (binary/ASCII), OBJ, GLB, glTF, 3MF or USD by extension. Axis conventions match the web
    /// edition: STL is read Z-up and swapped (x,y,z) → (x,z,-y); OBJ and glTF are taken as Y-up.
    public static func load(contentsOf url: URL) throws -> Mesh {
        let ext = url.pathExtension.lowercased()
        let base = url.deletingPathExtension().lastPathComponent
        let name = base.isEmpty ? "import" : base
        if usdExtensions.contains(ext) {
            let mesh = try loadUSD(url, name: name)
            if mesh.triangleCount == 0 { throw MeshImportError.empty(url.lastPathComponent) }
            return mesh
        }
        let data = try Data(contentsOf: url, options: .alwaysMapped)
        let mesh: Mesh
        switch ext {
        case "stl": mesh = try loadSTL(data, name: name)
        case "obj": mesh = try loadOBJ(data, name: name, baseURL: url.deletingLastPathComponent())
        case "glb": mesh = try loadGLB(data, name: name)
        case "gltf": mesh = try loadGLTF(data, name: name, baseURL: url.deletingLastPathComponent())
        case "3mf": mesh = try load3MF(data, name: name)
        default: throw MeshImportError.unsupported(ext)
        }
        if mesh.triangleCount == 0 { throw MeshImportError.empty(url.lastPathComponent) }
        return mesh
    }

    /// Flat normals for triangles [first, first+count) written into `normals` (sized 9 per tri).
    static func fillFlatNormals(_ pos: UnsafeBufferPointer<Float>, _ nrm: UnsafeMutableBufferPointer<Float>, first: Int, count: Int) {
        for t in first..<(first + count) {
            let o = t * 9
            let a = SIMD3<Float>(pos[o], pos[o + 1], pos[o + 2])
            let b = SIMD3<Float>(pos[o + 3], pos[o + 4], pos[o + 5])
            let c = SIMD3<Float>(pos[o + 6], pos[o + 7], pos[o + 8])
            var n = simd_cross3(b - a, c - a)
            let l = (n * n).sum().squareRoot()
            n = l > 0 ? n / l : SIMD3(0, 1, 0)
            for v in 0..<3 { nrm[o + v * 3] = n.x; nrm[o + v * 3 + 1] = n.y; nrm[o + v * 3 + 2] = n.z }
        }
    }
}

@inline(__always) func simd_cross3(_ a: SIMD3<Float>, _ b: SIMD3<Float>) -> SIMD3<Float> {
    SIMD3(a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x)
}
