import AppKit
import Metal
import RendreDoc
import simd

/// Preferences › System benchmark (the web's Rendre Twist, rtBenchmarkRun): a fixed twisted bar in a gray coated
/// material on the studio (rot 35°, background off, 4 bounces) traced 256 samples at 1280 × 720, the live stages held.
/// Score = refMs / your ms, so 1.00 is this edition's reference machine and a bigger number is faster.
@MainActor
enum Benchmark {
    nonisolated static let width = 1280, height = 720, samples = 256
    /// The trace time measured on the Mac this edition was built on (the machine the web calibrated its 9000 ms on).
    static let refMs = 2230.0
    static let key = "benchmark"
    private(set) static var running = false

    struct Result { var score: Double, ms: Double, build: String, date: Date }
    static var stored: Result? {
        guard let d = UserDefaults.standard.dictionary(forKey: key), let s = d["score"] as? Double, let ms = d["ms"] as? Double else { return nil }
        return Result(score: s, ms: ms, build: d["build"] as? String ?? "", date: d["date"] as? Date ?? Date())
    }
    static func text(_ r: Result?) -> String {
        guard let r else { return "not yet benchmarked" }
        return String(format: "%.2f× · %d ms · %@ · %@", r.score, Int(r.ms.rounded()), r.build,
                      DateFormatter.localizedString(from: r.date, dateStyle: .short, timeStyle: .none))
    }
    static var build: String { (Bundle.main.infoDictionary?["CFBundleVersion"] as? String) ?? "dev" }

    /// The twisted tube (_rtTwistMesh): 48 rings of 20 around a 1.5-long axis, 2¼ turns, flat normals.
    nonisolated static func twist() -> (pos: [Float], nrm: [Float]) {
        let rings = 48, segs = 20, length = 1.5, radius = 0.24, turns = 2.25
        let ring: [[SIMD3<Double>]] = (0 ... rings).map { i in
            let u = Double(i) / Double(rings), y = (u - 0.5) * length, tw = turns * 2 * .pi * u
            return (0 ..< segs).map { j in let a = Double(j) / Double(segs) * 2 * .pi + tw; return SIMD3(cos(a) * radius, y, sin(a) * radius) }
        }
        var pos: [Float] = [], nrm: [Float] = []
        func tri(_ a: SIMD3<Double>, _ b: SIMD3<Double>, _ c: SIMD3<Double>) {
            var n = simd_cross(b - a, c - a); let l = simd_length(n); n = l > 0 ? n / l : SIMD3(0, 1, 0)
            for p in [a, b, c] { pos += [Float(p.x), Float(p.y), Float(p.z)]; nrm += [Float(n.x), Float(n.y), Float(n.z)] }
        }
        for i in 0 ..< rings { for j in 0 ..< segs {
            let j2 = (j + 1) % segs
            tri(ring[i][j], ring[i][j2], ring[i + 1][j]); tri(ring[i][j2], ring[i + 1][j2], ring[i + 1][j])
        } }
        return (pos, nrm)
    }

    nonisolated static func document() throws -> RendreDocument {
        let m = twist()
        var root = JSONObject()
        root["v"] = .num(1); root["parts"] = .array([])
        let doc = try RendreDocument(root: root)
        var mat = JSONObject()
        mat["name"] = .string("Rendre Twist Bench")
        mat["base"] = .array([.num(0.55), .num(0.55), .num(0.58)]); mat["emis"] = .array([.num(0), .num(0), .num(0)])
        for (k, v) in [("metallic", 0.0), ("rough", 0.35), ("ior", 1.5), ("trans", 0), ("alpha", 1), ("coat", 0.25), ("coatRough", 0.08),
                       ("sheen", 0), ("emisStr", 0), ("aniso", 0), ("sss", 0), ("dispersion", 0), ("absorb", 1), ("bump", 0)] { mat[k] = .num(v) }
        doc.parts = [RendrePart(name: "Rendre Twist", mesh: RendreMesh(positions: RendreGeometry(values: m.pos), normals: RendreGeometry(values: m.nrm)), material: mat)]
        var env = RendreEnvironment()
        env.slug = "studio"; env.rot = 35; env.intensity = 1; env.visible = false; env.height = 0
        doc.environment = env
        doc.bounces = 4
        return doc
    }

    /// Runs off the main thread; `done` gets the result or the reason it failed.
    static func run(_ done: @escaping @MainActor (Result?, String?) -> Void) {
        guard !running else { return }
        running = true
        Viewport.held = true
        let built = build
        DispatchQueue.global(qos: .userInitiated).async {
            let out: (Double?, String?)
            do {
                var prep = try PreparedScene.prepare(document: try document())
                let k = try Kernels.shared()
                let gs = try GPUScene(k, scene: &prep)
                let lr = LiveRenderer(k, scene: gs, prepared: prep)
                lr.setBounces(4)
                _ = lr.ensureTargets(width: width, height: height)
                // the bar framed whole at the stage's fov, from a little above
                let fov = 42.0, d = 0.95 / tan(fov * .pi / 360) * 1.15
                let cam = OrbitCamera(position: SIMD3(0, d * 0.22, d), target: .zero, fovDegrees: fov, groundY: prep.groundY)
                func batch(_ from: Int, _ n: Int) {
                    guard let cb = k.ctx.queue.makeCommandBuffer() else { return }
                    for s in from ..< from + n { lr.encodeTrace(cb, lr.uniform(camera: cam, frame: UInt32(s), spp: Float(s))) }
                    cb.commit(); cb.waitUntilCompleted()
                }
                batch(0, 1)   // first dispatch (pipeline warm-up, residency) is not timed
                let t0 = CACurrentMediaTime()
                var s = 0
                while s < samples { let n = min(8, samples - s); batch(s, n); s += n }
                out = ((CACurrentMediaTime() - t0) * 1000, nil)
            } catch { out = (nil, "\(error)") }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    running = false
                    Viewport.held = false
                    AppDelegate.refreshStages()
                    guard let ms = out.0 else { done(nil, out.1 ?? "the render failed"); return }
                    let r = Result(score: refMs / ms, ms: ms, build: built, date: Date())
                    if TestScript.path == nil {
                        UserDefaults.standard.set(["score": r.score, "ms": r.ms, "build": r.build, "date": r.date] as [String: Any], forKey: key)
                    }
                    done(r, nil)
                }
            }
        }
    }
}
