import Foundation
import simd
import RendreDoc
import RendreExact
import RendreGPU
import RendreImport
import RendreScene
import RendreShared

/// The fixed scenes the check renders and the files it reads, from the app's Resources.
struct CheckResources: Sendable {
    let root: URL
    var kernels: URL { root.appendingPathComponent("kernels") }
    var shared: URL { root.appendingPathComponent("shared") }
    var centina: URL { root.appendingPathComponent("centina/centina_exact.js") }
    var object: URL { root.appendingPathComponent("default_object.glb") }
    var meter: URL { root.appendingPathComponent("scenes/scene_meter.rendre") }
    var torch: URL { root.appendingPathComponent("scenes/scene_torch.rendre") }
    var rhino: URL { root.appendingPathComponent("cad/exact_five_solids.3dm") }
    var step: URL { root.appendingPathComponent("cad/block_ap214.step") }
    var occtHelper: URL { root.deletingLastPathComponent().appendingPathComponent("Helpers/rendre-occt") }

    /// The app bundle's Resources, or (running from a build folder) $RENDRE_CHECK_RESOURCES.
    static func locate() -> CheckResources {
        if let e = ProcessInfo.processInfo.environment["RENDRE_CHECK_RESOURCES"] { return CheckResources(root: URL(fileURLWithPath: e)) }
        return CheckResources(root: Bundle.main.resourceURL ?? URL(fileURLWithPath: "."))
    }
}

/// One scene the renders use: its name, size and the number of frames traced.
struct CheckScene: Sendable {
    var name: String
    var width: Int, height: Int, frames: Int
    var load: @Sendable (CheckResources) throws -> RendreDocument
    /// The bundled file the scene reads, when it reads one; a scene whose file is not in the bundle is left out.
    var file: (@Sendable (CheckResources) -> URL)? = nil
    func isAvailable(_ r: CheckResources) -> Bool { file.map { FileManager.default.fileExists(atPath: $0(r).path) } ?? true }
}

let defaultPartBase = SIMD3<Float>(0.8, 0.8, 0.8)

/// A one-part document holding the bundled object, placed by the web's import normalization (longest span 1.6, centered, on y = 0).
func objectDocument(_ url: URL) throws -> RendreDocument {
    let mesh = try Mesh.load(contentsOf: url)
    var pos = mesh.positions
    var mn = SIMD3<Float>(repeating: .infinity), mx = SIMD3<Float>(repeating: -.infinity)
    var i = 0
    while i + 2 < pos.count { let v = SIMD3(pos[i], pos[i + 1], pos[i + 2]); mn = simd_min(mn, v); mx = simd_max(mx, v); i += 3 }
    let span = ImportScale.span([pos])
    let ext = max(mx.x - mn.x, mx.y - mn.y, mx.z - mn.z, 1e-9)
    let s = 1.6 / ext
    let cx = (mn.x + mx.x) / 2, cz = (mn.z + mx.z) / 2, by = mn.y
    i = 0
    while i + 2 < pos.count { pos[i] = (pos[i] - cx) * s; pos[i + 1] = (pos[i + 1] - by) * s; pos[i + 2] = (pos[i + 2] - cz) * s; i += 3 }
    var root = JSONObject()
    root["parts"] = .array([])
    root["mm"] = ImportScale.record(span: span, unit: ImportScale.unit(fileName: url.lastPathComponent, stated: ImportScale.unit(of: mesh)))
    let doc = try RendreDocument(root: root)
    doc.parts = [RendrePart(name: mesh.name, mesh: RendreMesh(positions: RendreGeometry(values: pos)), material: nil)]
    return doc
}

/// A .rendre with its surfaces-only parts cut back.
func filledDocument(_ url: URL, bundle: URL) throws -> RendreDocument {
    let doc = try RendreDocument.load(url: url)
    if doc.parts.contains(where: ExactFill.needs) { _ = try ExactFill.fill(doc, bundle: bundle) }
    return doc
}

/// An icosphere of about 1.3 million triangles with a bumpy surface: the memory and build-time test no bundled scene is big enough for.
func heavyDocument() throws -> RendreDocument {
    var tris: [[SIMD3<Float>]] = []
    let t = Float((1 + 5.0.squareRoot()) / 2)
    let v: [SIMD3<Float>] = [[-1, t, 0], [1, t, 0], [-1, -t, 0], [1, -t, 0], [0, -1, t], [0, 1, t], [0, -1, -t], [0, 1, -t], [t, 0, -1], [t, 0, 1], [-t, 0, -1], [-t, 0, 1]]
        .map { simd_normalize($0) }
    let f: [[Int]] = [[0, 11, 5], [0, 5, 1], [0, 1, 7], [0, 7, 10], [0, 10, 11], [1, 5, 9], [5, 11, 4], [11, 10, 2], [10, 7, 6], [7, 1, 8],
                      [3, 9, 4], [3, 4, 2], [3, 2, 6], [3, 6, 8], [3, 8, 9], [4, 9, 5], [2, 4, 11], [6, 2, 10], [8, 6, 7], [9, 8, 1]]
    for q in f { tris.append([v[q[0]], v[q[1]], v[q[2]]]) }
    for _ in 0 ..< 8 {
        var next: [[SIMD3<Float>]] = []
        next.reserveCapacity(tris.count * 4)
        for q in tris {
            let a = simd_normalize(q[0] + q[1]), b = simd_normalize(q[1] + q[2]), c = simd_normalize(q[2] + q[0])
            next += [[q[0], a, c], [a, q[1], b], [c, b, q[2]], [a, b, c]]
        }
        tris = next
    }
    var pos = [Float](); pos.reserveCapacity(tris.count * 9)
    for q in tris {
        for p in q {
            let r = 0.8 * (1 + 0.04 * sin(7 * p.x) * sin(9 * p.y) * sin(5 * p.z))
            let w = p * r + SIMD3<Float>(0, 0.8, 0)
            pos += [w.x, w.y, w.z]
        }
    }
    var root = JSONObject()
    root["parts"] = .array([])
    root["mm"] = ImportScale.record(span: 1.6, unit: ImportScale.unit(fileName: "default_object.glb", stated: nil))
    let doc = try RendreDocument(root: root)
    doc.parts = [RendrePart(name: "heavy", mesh: RendreMesh(positions: RendreGeometry(values: pos)), material: nil)]
    return doc
}

let checkScenes: [CheckScene] = [
    CheckScene(name: "object", width: 640, height: 400, frames: 16, load: { try objectDocument($0.object) }, file: { $0.object }),
    CheckScene(name: "meter", width: 640, height: 400, frames: 16, load: { try filledDocument($0.meter, bundle: $0.centina) }, file: { $0.meter }),
    CheckScene(name: "torch", width: 480, height: 300, frames: 4, load: { try filledDocument($0.torch, bundle: $0.centina) }, file: { $0.torch }),
    CheckScene(name: "heavy", width: 320, height: 200, frames: 4, load: { _ in try heavyDocument() }),
]

/// A scene packed for one intersection path.
struct PackedScene {
    var trace: TraceScene
    var shade: ShadingPack
    var triangles: Int
    var packSeconds: Double
}

func pack(_ doc: RendreDocument, mode: TraceIntersect, scene: CheckScene, shared: URL) throws -> PackedScene {
    let t0 = Date()
    let shade = try ShadingPack.build(document: doc, sharedDirectory: shared, width: scene.width, height: scene.height)
    if mode == .lean {
        let g = try LeanPack.build(document: doc, library: SharedData.materials(in: shared))
        let t = TraceScene(width: shade.width, height: shade.height, tris: Data(), norms: Data(), partMats: shade.anchoredPartMats(g.partMats), paint: Data(),
                           nodes: Data(), mats: shade.matsData, envAux: shade.envAuxData, decal: shade.decalData, volInfo: shade.volInfoData,
                           envTex: shade.envTexData, envWidth: shade.envWidth, envHeight: shade.envHeight, decalTex: shade.decalTexData,
                           sdfTex: shade.sdfTexData, sdfSize: shade.sdfSize, matTexLevels: shade.matTexLevels,
                           matTexSize: ShadingPack.matTexSize, matTexLayers: shade.matTexLayers, decalSize: (shade.decalWidth, shade.decalHeight))
        t.lean = LeanGeometry(positions: g.positions, normals: g.normals, indices: g.indices, uv: g.uv, ranges: g.ranges, triangleCount: g.triangleCount)
        return PackedScene(trace: t, shade: shade, triangles: g.triangleCount, packSeconds: Date().timeIntervalSince(t0))
    }
    let g = try GeometryPack.build(document: doc, library: SharedData.materials(in: shared))
    let t = TraceScene(width: shade.width, height: shade.height, tris: g.tris, norms: g.norms, partMats: shade.anchoredPartMats(g.partMats), paint: g.paint,
                       nodes: g.nodes, mats: shade.matsData, envAux: shade.envAuxData, decal: shade.decalData, volInfo: shade.volInfoData,
                       envTex: shade.envTexData, envWidth: shade.envWidth, envHeight: shade.envHeight, decalTex: shade.decalTexData,
                       sdfTex: shade.sdfTexData, sdfSize: shade.sdfSize, matTexLevels: shade.matTexLevels,
                       matTexSize: ShadingPack.matTexSize, matTexLayers: shade.matTexLayers, decalSize: (shade.decalWidth, shade.decalHeight))
    return PackedScene(trace: t, shade: shade, triangles: g.triangleCount, packSeconds: Date().timeIntervalSince(t0))
}
