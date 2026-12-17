import Foundation
import RendreDoc
import RendreGPU
import RendreImport
import RendreScene

// rendre-cli render-rt <scene.rendre|mesh> --frames N --out x.png [--size WxH] [--bvh|--lean [--lean-chunk N]] [--seed S] [--raw f32.bin] [--time T] [--time-bvh]
//   Renders through the web's trace kernel with every input built in Swift (GeometryPack +
//   ShadingPack). Default intersection: Metal's intersector (kernels/native/trace_rt.metal);
//   --bvh runs the web BVH walk (kernels/msl/trace.metal) through the same harness; --lean runs
//   kernels/native/trace_lean.metal on LeanPack's indexed geometry (no BVH build); --lean-chunk sets
//   the triangles per primitive structure (NativeTrace.leanChunk(triangles:device:) by default).
//   A mesh file is placed as the web imports it (longest span 1.6, centered, on y = 0) with the
//   default material, studio environment and the web's framing. --seed offsets u.frame.
//   --time-bvh also times the BVH port alone. Prints pack/BVH, acceleration-structure and per-frame GPU times and resident bytes (decimal MB).

func leanTraceScene(_ g: LeanPack, _ s: ShadingPack) -> TraceScene {
    let t = TraceScene(width: s.width, height: s.height, tris: Data(), norms: Data(), partMats: s.anchoredPartMats(g.partMats), paint: Data(),
                       nodes: Data(), mats: s.matsData, envAux: s.envAuxData, decal: s.decalData, volInfo: s.volInfoData,
                       envTex: s.envTexData, envWidth: s.envWidth, envHeight: s.envHeight, decalTex: s.decalTexData,
                       sdfTex: s.sdfTexData, sdfSize: s.sdfSize, matTexLevels: s.matTexLevels,
                       matTexSize: ShadingPack.matTexSize, matTexLayers: s.matTexLayers, decalSize: (s.decalWidth, s.decalHeight))
    t.lean = LeanGeometry(positions: g.positions, normals: g.normals, indices: g.indices, uv: g.uv, ranges: g.ranges,
                          triangleCount: g.triangleCount)
    return t
}

func traceScene(_ g: GeometryPack, _ s: ShadingPack) -> TraceScene {
    TraceScene(width: s.width, height: s.height, tris: g.tris, norms: g.norms, partMats: s.anchoredPartMats(g.partMats), paint: g.paint,
               nodes: g.nodes, mats: s.matsData, envAux: s.envAuxData, decal: s.decalData, volInfo: s.volInfoData,
               envTex: s.envTexData, envWidth: s.envWidth, envHeight: s.envHeight, decalTex: s.decalTexData,
               sdfTex: s.sdfTexData, sdfSize: s.sdfSize, matTexLevels: s.matTexLevels,
               matTexSize: ShadingPack.matTexSize, matTexLayers: s.matTexLayers, decalSize: (s.decalWidth, s.decalHeight))
}

/// A one-part document holding an imported mesh, placed by the web's import normalization.
func meshDocument(_ url: URL) throws -> RendreDocument {
    let mesh = try Mesh.load(contentsOf: url)
    var parts = [ScenePart(name: mesh.name, positions: mesh.positions, normals: nil, base: defaultPartBase)]
    let span = ImportScale.span([mesh.positions])
    normalizeForImport(&parts)
    var root = JSONObject()
    root["parts"] = .array([])
    root["mm"] = ImportScale.record(span: span, unit: ImportScale.unit(fileName: url.lastPathComponent, stated: ImportScale.unit(of: mesh)))
    let doc = try RendreDocument(root: root)
    doc.parts = [RendrePart(name: mesh.name, mesh: RendreMesh(positions: RendreGeometry(values: parts[0].positions)), material: nil)]
    return doc
}

func dmb(_ b: Int) -> String { String(format: "%.1f MB", Double(b) / 1e6) }

func runRenderRT(_ args: [String]) throws {
    var input: String?, out: String?, raw: String?, frames = 16, w = 320, h = 200, mode = TraceIntersect.rt, seed = 0, timeBVH = false
    var shadeOpts = ShadingPack.Options()   // --time S: the scene clock (field media)
    var leanChunk: Int?
    var i = 0
    while i < args.count {
        let a = args[i]
        func next() -> String { i += 1; guard i < args.count else { usage() }; return args[i] }
        switch a {
        case "--frames": frames = max(1, Int(next()) ?? frames)
        case "--out": out = next()
        case "--raw": raw = next()   // the mean LINEAR rgb (Float32, w*h*3), for checks that cannot read tone-mapped bytes
        case "--bvh": mode = .bvh
        case "--lean": mode = .lean
        case "--lean-chunk": leanChunk = Int(next())
        case "--time-bvh": timeBVH = true
        case "--seed": seed = Int(next()) ?? 0
        case "--time": shadeOpts.volTime = Double(next()) ?? 0
        case "--size":
            let p = next().split(separator: "x").compactMap { Int($0) }
            guard p.count == 2, p[0] > 0, p[1] > 0 else { usage() }
            w = p[0]; h = p[1]
        default:
            if a.hasPrefix("--") || input != nil { usage() }
            input = a
        }
        i += 1
    }
    guard let input else { usage() }
    let url = URL(fileURLWithPath: input)
    var _shade: ShadingPack?
    let peak = FootprintPeak()
    let t0 = Date()
    let ext = url.pathExtension.lowercased()
    var doc: RendreDocument? = (ext == "rendre" || ext == "json") ? try loadFilled(url) : try meshDocument(url)
    let tLoad = Date().timeIntervalSince(t0)
    peak.sample()
    if timeBVH {   // the web BVH port alone, on the same triangles GeometryPack gathers
        var pos: [Float] = []
        for p in doc!.parts where p.src == "import" { pos += p.mesh?.positions.values ?? [] }
        let tb = Date()
        let bvh = BVH.build(positions: pos, triangleCount: pos.count / 9)
        print(String(format: "  BVH.build alone %.2f s, %d nodes", Date().timeIntervalSince(tb), bvh.nodeCount))
    }
    let t1 = Date()
    let ts: TraceScene, nT: Int
    var packLine: String
    if mode == .lean {
        var lp: LeanPack? = try LeanPack.build(document: doc!)
        let tPack = Date().timeIntervalSince(t1)
        peak.sample()
        let shade = try ShadingPack.build(document: doc!, width: w, height: h, options: shadeOpts)
        nT = lp!.triangleCount
        packLine = String(format: "LeanPack %.2f s (weld %.2f s: %d corners -> %d vertices, %.2fx; normals %@, uv %@)",
                          tPack, lp!.weldSeconds, lp!.cornerCount, lp!.vertexCount, Double(lp!.cornerCount) / Double(lp!.vertexCount),
                          dmb(lp!.normals.count), dmb(lp!.uv.count))
        ts = leanTraceScene(lp!, shade)
        lp = nil
        _shade = shade
    } else {
        var geom: GeometryPack? = try GeometryPack.build(document: doc!)
        let tPack = Date().timeIntervalSince(t1)
        peak.sample()
        let shade = try ShadingPack.build(document: doc!, width: w, height: h, options: shadeOpts)
        nT = geom!.triangleCount
        packLine = String(format: "GeometryPack (incl. BVH, %d nodes) %.2f s", geom!.nodeCount, tPack)
        ts = traceScene(geom!, shade)
        geom = nil   // the kernel's buffers are copies; the pack's bytes go with the TraceScene
        _shade = shade
    }
    doc = nil
    let shade = _shade!
    ts.numLights = shade.lights.count   // the kernel writes one layer per light

    let ctx = try GPUContext()
    let t2 = Date()
    let nt = try NativeTrace(ctx, scene: ts, mode: mode, leanChunk: leanChunk)
    let tSetup = Date().timeIntervalSince(t2)
    peak.sample()
    let uni = { (k: Int) in shade.uniforms(frame: UInt32(k + seed), spp: Float(k)) }
    _ = try nt.render(frames: 1, snapshots: [], uniform: uni)   // first-dispatch warmup
    let tFirst = Date().timeIntervalSince(t0)
    nt.resetAccum()
    let r = try nt.render(frames: frames, snapshots: [frames], uniform: uni)
    peak.sample()
    // each light's layer is added by its color × intensity, as the present pass does
    var sum = r.accum[frames]!
    if let layers = r.accumLights[frames] {
        for (l, light) in shade.lights.enumerated() {
            for c in 0 ..< 3 {
                let k = Float(light.color[c] * light.intensity)
                for i in 0 ..< w * h { sum[i * 4 + c] += layers[(l * w * h + i) * 4 + c] * k }
            }
        }
    }

    if let out {
        let exposure = uni(0).withUnsafeBytes { $0.load(fromByteOffset: 116, as: Float.self) }
        try writePNG(resolveAccum(sum, frames: frames, exposure: exposure), width: w, height: h,
                     depth: .eight, to: URL(fileURLWithPath: out))
    }
    if let raw {
        let a = sum
        var d = [Float](repeating: 0, count: w * h * 3)
        for i in 0 ..< w * h { let n = max(a[i * 4 + 3], 1); d[i * 3] = a[i * 4] / n; d[i * 3 + 1] = a[i * 4 + 1] / n; d[i * 3 + 2] = a[i * 4 + 2] / n }
        try d.withUnsafeBytes { Data($0) }.write(to: URL(fileURLWithPath: raw))
    }
    let nan = sum.reduce(0) { $0 + ($1.isFinite ? 0 : 1) }
    let res = nt.residentBytes
    let geomKeys = ["tris", "norms", "leanPos", "leanNrm", "leanIdx", "leanUV", "leanParts", "paintBuf", "nodes", "accel", "partMats"]
    let geomBytes = geomKeys.reduce(0) { $0 + (res[$1] ?? 0) }
    let total = res.values.reduce(0, +)
    print("\((input as NSString).lastPathComponent)  \(mode)  \(nT) tris  \(w)x\(h)  \(frames) frames  seed \(seed)")
    print(String(format: "  load %.2f s  %@  kernel setup %.2f s  load to first frame %.2f s", tLoad, packLine, tSetup, tFirst))
    if mode != .bvh {
        let a = nt.accelStats
        print(String(format: "  accel build+compact %.3f s wall (%.3f s GPU), %d range(s), %@%@ -> %@ compacted, scratch %@, filter bits %d",
                     a.buildSeconds, a.buildGPUSeconds, nt.accelRanges, dmb(a.sizeBytes), nt.accelRanges > 1 ? " largest" : "",
                     dmb(a.compactedBytes), dmb(a.scratchBytes), Int(nt.filterBits)))
    }
    print(String(format: "  trace %.3f ms/frame GPU (%.3f s for %d)  NaN/Inf %d", r.gpuSeconds * 1000 / Double(frames), r.gpuSeconds, frames, nan))
    print("  resident: geometry \(dmb(geomBytes)) [" + geomKeys.compactMap { k in res[k].map { "\(k) \(dmb($0))" } }.joined(separator: ", ")
          + "], all kernel resources \(dmb(total))")
    print("  phys_footprint now \(dmb(Int(processFootprintBytes()))) peak sampled \(dmb(Int(peak.peak)))")
}
