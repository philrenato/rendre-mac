import Foundation
import simd
import RendreDoc
import RendreImport
import RendreExact

/// One renderable part: world-space triangles (9 floats each), optional per-vertex normals,
/// and the linear base color the first-light kernel shades with.
struct ScenePart {
    var name: String
    var positions: [Float]
    var normals: [Float]?
    var base: SIMD3<Float>
}

struct SceneCamera {
    var position: SIMD3<Float>
    var target: SIMD3<Float>
    var fovDegrees: Float   // vertical, as three.js PerspectiveCamera.fov
}

struct LoadedScene {
    var parts: [ScenePart]
    var camera: SceneCamera
    var cameraFromFile: Bool
    var groundY: Float
    var groundBase: SIMD3<Float>?
}

/// The web's import default material base and floor ('Studio Floor').
let defaultPartBase = SIMD3<Float>(0.8, 0.8, 0.8)
let studioFloorBase = SIMD3<Float>(0.215, 0.215, 0.222)

/// Web import normalization: longest span → rt.maxDim (1.6), centered in x/z, bottom on y = 0.
func normalizeForImport(_ parts: inout [ScenePart], maxDim: Float = 1.6) {
    var mn = SIMD3<Float>(repeating: .infinity), mx = SIMD3<Float>(repeating: -.infinity)
    for p in parts {
        p.positions.withUnsafeBufferPointer { a in
            var i = 0
            while i + 2 < a.count {
                let v = SIMD3(a[i], a[i + 1], a[i + 2])
                mn = simd_min(mn, v); mx = simd_max(mx, v); i += 3
            }
        }
    }
    let span = max(mx.x - mn.x, mx.y - mn.y, mx.z - mn.z, 1e-9)
    let s = maxDim / span
    let cx = (mn.x + mx.x) / 2, cz = (mn.z + mx.z) / 2, by = mn.y
    for k in parts.indices {
        parts[k].positions.withUnsafeMutableBufferPointer { a in
            var i = 0
            while i + 2 < a.count {
                a[i] = (a[i] - cx) * s; a[i + 1] = (a[i + 1] - by) * s; a[i + 2] = (a[i + 2] - cz) * s
                i += 3
            }
        }
    }
}

/// rtFrameScene: bounding-box center, span = max extent (floor 0.4), camera at
/// center + span·frameFit·(0.62, 0.45, 0.78) with frameFit 1.9, fov 42.
func webDefaultFraming(_ parts: [ScenePart]) -> SceneCamera {
    var mn = SIMD3<Float>(repeating: .infinity), mx = SIMD3<Float>(repeating: -.infinity)
    var any = false
    for p in parts where !p.positions.isEmpty {
        any = true
        p.positions.withUnsafeBufferPointer { a in
            var i = 0
            while i + 2 < a.count {
                let v = SIMD3(a[i], a[i + 1], a[i + 2])
                mn = simd_min(mn, v); mx = simd_max(mx, v); i += 3
            }
        }
    }
    if !any { mn = SIMD3(-1, 0, -1); mx = SIMD3(1, 1, 1) }
    let c = (mn + mx) / 2
    let e = mx - mn
    let span = max(e.x, e.y, e.z, 0.4)
    let dist = span * 1.9
    return SceneCamera(position: c + dist * SIMD3(0.62, 0.45, 0.78), target: c, fovDegrees: 42)
}

private func baseColor(_ mat: JSONObject?) -> SIMD3<Float>? {
    guard let b = mat?["base"]?.doubles, b.count >= 3 else { return nil }
    return SIMD3(Float(b[0]), Float(b[1]), Float(b[2]))
}

/// A .rendre with its surfaces-only parts cut back (ExactFill).
func loadFilled(_ url: URL) throws -> RendreDocument {
    let doc = try RendreDocument.load(url: url)
    if doc.parts.contains(where: ExactFill.needs) {
        guard let b = centinaBundle() else { throw CocoaError(.fileReadNoSuchFile, userInfo: [NSLocalizedDescriptionKey: "parts saved as surfaces need centina/centina_exact.js"]) }
        let lost = try ExactFill.fill(doc, bundle: b)
        if !lost.isEmpty { FileHandle.standardError.write(Data("\(lost.joined(separator: ", ")) did not cut from their surfaces: empty\n".utf8)) }
    }
    return doc
}

func loadScene(_ url: URL) throws -> LoadedScene {
    let ext = url.pathExtension.lowercased()
    if ext == "rendre" || ext == "json" {
        let doc = try loadFilled(url)
        var parts: [ScenePart] = []
        var groundBase: SIMD3<Float>? = nil
        for p in doc.parts {
            if p.isGround {
                if p.visible { groundBase = baseColor(p.effectiveMaterial) ?? studioFloorBase }
                continue
            }
            guard p.visible, let m = p.mesh, m.triangleCount > 0 else { continue }
            let n: [Float]? = (!p.nrmFlat && m.normals?.values.count == m.positions.values.count) ? m.normals!.values : nil
            parts.append(ScenePart(name: p.name ?? "part", positions: m.positions.values, normals: n,
                                   base: baseColor(p.effectiveMaterial) ?? defaultPartBase))
        }
        let groundY = Float(doc.look?["groundY"]?.double ?? 0)
        if let cam = doc.camera, let pos = cam.position, let tgt = cam.target {
            let camera = SceneCamera(position: SIMD3<Float>(pos), target: SIMD3<Float>(tgt),
                                     fovDegrees: Float(cam.fovDegrees ?? 42))
            return LoadedScene(parts: parts, camera: camera, cameraFromFile: true, groundY: groundY, groundBase: groundBase)
        }
        return LoadedScene(parts: parts, camera: webDefaultFraming(parts), cameraFromFile: false,
                           groundY: groundY, groundBase: groundBase)
    }
    var mesh = try Mesh.load(contentsOf: url)
    var parts: [ScenePart] = []
    let ranges = mesh.parts.isEmpty ? [MeshPart(name: mesh.name, firstTriangle: 0, triangleCount: mesh.triangleCount)] : mesh.parts
    let hasN = mesh.normals.count == mesh.positions.count
    if ranges.count == 1 {
        // Moved out of the Mesh so normalization mutates the one copy in place.
        let pos = mesh.positions, nrm = mesh.normals
        mesh.positions = []; mesh.normals = []
        parts.append(ScenePart(name: ranges[0].name, positions: pos, normals: hasN ? nrm : nil,
                               base: ranges[0].material.map { SIMD3($0.baseColor.x, $0.baseColor.y, $0.baseColor.z) } ?? defaultPartBase))
    } else {
        for r in ranges where r.triangleCount > 0 {
            let a = r.firstTriangle * 9, b = a + r.triangleCount * 9
            parts.append(ScenePart(name: r.name, positions: Array(mesh.positions[a..<b]),
                                   normals: hasN ? Array(mesh.normals[a..<b]) : nil,
                                   base: r.material.map { SIMD3($0.baseColor.x, $0.baseColor.y, $0.baseColor.z) } ?? defaultPartBase))
        }
    }
    normalizeForImport(&parts)
    return LoadedScene(parts: parts, camera: webDefaultFraming(parts), cameraFromFile: false,
                       groundY: 0, groundBase: studioFloorBase)
}

/// The cutter bundle: RENDRE_CENTINA, else centina/centina_exact.js above this executable (the repo's build), else the
/// installed app's.
func centinaBundle() -> URL? {
    let fm = FileManager.default
    if let e = ProcessInfo.processInfo.environment["RENDRE_CENTINA"], fm.fileExists(atPath: e) { return URL(fileURLWithPath: e) }
    var d = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().deletingLastPathComponent()
    for _ in 0 ..< 5 {
        let u = d.appendingPathComponent("centina/centina_exact.js")
        if fm.fileExists(atPath: u.path) { return u }
        d = d.deletingLastPathComponent()
    }
    let app = URL(fileURLWithPath: "/Applications/Rendre.app/Contents/Resources/centina/centina_exact.js")
    return fm.fileExists(atPath: app.path) ? app : nil
}
