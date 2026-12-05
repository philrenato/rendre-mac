import Foundation
import Metal
import COIDN
import RendreDenoise
import RendreDoc
import RendreExact
import RendreGPU
import RendreScene

/// Where the run's lines go (the window, stdout, log.txt), and the one flag the Skip button sets.
final class Reporter: @unchecked Sendable {
    private let lock = NSLock()
    private let started = Date()
    private let logURL: URL
    private var skip = false
    private var cancelled = false
    var onLine: (String) -> Void = { print($0); fflush(stdout) }
    var onProgress: (Int, Int, String) -> Void = { _, _, _ in }

    init(log: URL) { logURL = log; FileManager.default.createFile(atPath: log.path, contents: nil) }

    func say(_ s: String) {
        let t = Machine.scrub(s)
        lock.lock()
        let stamp = String(format: "%5.0fs  ", Date().timeIntervalSince(started))
        if let h = try? FileHandle(forWritingTo: logURL) { h.seekToEndOfFile(); h.write(Data((stamp + t + "\n").utf8)); try? h.close() }
        lock.unlock()
        onLine(t)
    }
    func progress(_ done: Int, _ total: Int, _ title: String) { onProgress(done, total, title) }

    func requestSkip() { lock.lock(); skip = true; lock.unlock() }
    func takeSkip() -> Bool { lock.lock(); defer { lock.unlock() }; let s = skip; skip = false; return s }
    func cancel() { lock.lock(); cancelled = true; skip = true; lock.unlock() }
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
}

struct CheckOptions {
    var outDir: URL
    var scenes: Set<String> = ["object", "meter", "torch", "heavy"]
    var onlyDevice: Int?
    /// Seconds a single kernel compile may take before the run moves on without it.
    var compileLimit: Double = 1500
}

/// What one timed compile came to.
struct Compiled {
    var ok = false, timedOut = false, skipped = false
    var libSeconds = 0.0
    var pipelineSeconds: [String: Double] = [:]
    var error: String?
    var pipeline: MTLComputePipelineState?
    var aov: MTLComputePipelineState?
    var slots: TraceSlots?

    var total: Double { libSeconds + pipelineSeconds.values.reduce(0, +) }
    var json: [String: Any] {
        var o: [String: Any] = ["ok": ok, "timedOut": timedOut, "skipped": skipped, "librarySeconds": libSeconds,
                                "pipelineSeconds": pipelineSeconds, "totalSeconds": total]
        if let e = error { o["error"] = Machine.scrub(e) }
        return o
    }
}

final class CheckRun: @unchecked Sendable {
    let res: CheckResources
    let opt: CheckOptions
    let rep: Reporter
    var report: [String: Any] = [:]
    var issues: [String] = []
    var done = 0
    var total = 1
    /// The first object render's colors (linear float3), the frame the denoiser is given.
    private var denoiseInput: (color: [Float], w: Int, h: Int)?
    let t0 = Date()

    init(resources: CheckResources, options: CheckOptions, reporter: Reporter) { res = resources; opt = options; rep = reporter }

    func step(_ title: String) { done += 1; rep.progress(done, total, title); rep.say(title) }
    func problem(_ s: String) { issues.append(Machine.scrub(s)); rep.say("Problem: " + Machine.scrub(s)) }

    // MARK: compile

    /// The kernel source with a comment no earlier run has compiled: the front end always runs. The GPU compiler keeps its own
    /// cache between runs of this app, so a second run on the same Mac may time faster than the first.
    func cold(_ src: String) -> String { src + "\n// check \(UUID().uuidString)\n" }

    func compile(_ ctx: GPUContext, source: String, label: String, entries: [String]) -> Compiled {
        var out = Compiled()
        let box = Box<Compiled>(out)
        let sem = DispatchSemaphore(value: 0)
        let start = Date()
        DispatchQueue.global(qos: .userInitiated).async {
            var c = Compiled()
            do {
                let t = Date()
                let lib = try ctx.makeLibrary(source: source, label: label)
                c.libSeconds = Date().timeIntervalSince(t)
                for e in entries {
                    let p0 = Date()
                    let p = try ctx.makePipeline(lib, function: e)
                    c.pipelineSeconds[e] = Date().timeIntervalSince(p0)
                    if e == "trace" { c.pipeline = p } else if e == "aovMain" { c.aov = p }
                }
                c.slots = try TraceSlots(msl: source)
                c.ok = true
            } catch { c.error = "\(error)" }
            box.set(c)
            sem.signal()
        }
        var beat = 0.0
        while true {
            if sem.wait(timeout: .now() + 2) == .success { break }
            let el = Date().timeIntervalSince(start)
            if rep.takeSkip() { out.skipped = true; out.error = "skipped after \(Int(el)) s"; return out }
            if el > opt.compileLimit { out.timedOut = true; out.error = "gave up after \(Int(el)) s"; return out }
            if el - beat >= 15 { beat = el; rep.say("  still compiling \(label)… \(Int(el)) s (the Skip button moves on)") }
        }
        out = box.get()
        return out
    }

    // MARK: renders

    func render(_ ctx: GPUContext, variant: String, mode: TraceIntersect, compiled: Compiled, scene: CheckScene, doc: RendreDocument,
                        images: URL, paint: Bool = false) -> [String: Any] {
        var o: [String: Any] = ["variant": variant, "scene": scene.name, "width": scene.width, "height": scene.height, "frames": scene.frames]
        do {
            let before = processFootprintBytes()
            var ps = try pack(doc, mode: mode, scene: scene, shared: res.shared)
            o["triangles"] = ps.triangles
            if paint { ps.trace.paint = Features.paintData(triangles: ps.triangles); o["paint"] = true }
            o["hasRegionBox"] = Features.hasRegionBox(compiled.slots)
            o["packSeconds"] = ps.packSeconds
            let t1 = Date()
            let shade = ps.shade
            let nt = try NativeTrace(ctx, scene: ps.trace, mode: mode, leanChunk: mode == .lean ? Int.max : nil,
                                     prebuilt: (compiled.pipeline!, compiled.slots!))
            ps.trace = TraceScene(width: 1, height: 1, tris: Data(), norms: Data(), partMats: Data(), paint: Data(), nodes: Data(), mats: Data(),
                                  envAux: Data(), decal: Data(), volInfo: Data(), envTex: Data(), envWidth: 1, envHeight: 1, decalTex: Data(),
                                  sdfTex: Data(), matTexLevels: [], matTexSize: 1)
            o["setupSeconds"] = Date().timeIntervalSince(t1)   // upload, and the acceleration structure on the ray tracing path
            if mode != .bvh { o["accelBuildSeconds"] = nt.accelStats.buildSeconds; o["accelBytes"] = nt.accelStats.compactedBytes }
            o["residentBytes"] = nt.residentBytes.values.reduce(0, +)
            let uni = { (k: Int) in shade.uniforms(frame: UInt32(k), spp: Float(k)) }
            _ = try nt.render(frames: 1, snapshots: [], perCommandBuffer: 1, uniform: uni)
            nt.resetAccum()
            let w0 = Date()
            let r = try nt.render(frames: scene.frames, snapshots: [], perCommandBuffer: 1, uniform: uni)
            o["wallSeconds"] = Date().timeIntervalSince(w0)
            o["gpuMsPerFrame"] = r.gpuSeconds * 1000 / Double(scene.frames)
            let acc = r.accum[scene.frames]!
            let exposure = uni(0).withUnsafeBytes { $0.load(fromByteOffset: 116, as: Float.self) }
            let lin = resolveAccum(acc, frames: scene.frames, exposure: exposure)
            var nan = 0, sum = 0.0
            for i in stride(from: 0, to: lin.count, by: 4) {
                for c in 0 ..< 3 { let v = lin[i + c]; if !v.isFinite { nan += 1 } else { sum += Double(v) } }
            }
            o["nanCount"] = nan
            if denoiseInput == nil && scene.name == "object" && nan == 0 {
                var c3 = [Float](); c3.reserveCapacity(scene.width * scene.height * 3)
                for i in stride(from: 0, to: lin.count, by: 4) { c3.append(lin[i]); c3.append(lin[i + 1]); c3.append(lin[i + 2]) }
                denoiseInput = (c3, scene.width, scene.height)
            }
            o["meanLinear"] = sum / Double(max(1, lin.count / 4 * 3))
            let name = "\(ctxTag(ctx))_\(variant)_\(scene.name)\(paint ? "_paint" : "").png"
            try writePNG(lin.map { $0.isFinite ? $0 : 0 }, width: scene.width, height: scene.height, depth: .eight, to: images.appendingPathComponent(name))
            o["image"] = "images/" + name
            o["footprintBytes"] = processFootprintBytes()
            o["footprintGrowthBytes"] = Int64(processFootprintBytes()) - Int64(before)
            o["deviceAllocatedBytes"] = ctx.device.currentAllocatedSize
            o["ok"] = true
            // a frame the first dispatch wrote and the rest did not would show as no samples
            o["samplesPerPixel"] = Double(acc[3])
            if let fp = r.accum[scene.frames], fp.count >= 4 { o["centerSamples"] = Double(fp[(scene.height / 2 * scene.width + scene.width / 2) * 4 + 3]) }
        } catch {
            o["ok"] = false; o["error"] = Machine.scrub("\(error)")
            problem("\(variant) \(scene.name): \(error)")
        }
        return o
    }

    private func ctxTag(_ ctx: GPUContext) -> String {
        "gpu" + String(ctx.caps.registryID % 10000)
    }

    // MARK: the run

    func run() -> [String: Any] {
        let fm = FileManager.default
        let images = opt.outDir.appendingPathComponent("images")
        try? fm.createDirectory(at: images, withIntermediateDirectories: true)
        setenv("RENDRE_SHARED_DIR", res.shared.path, 1)
        KernelPaths.directory = res.kernels
        report["kit"] = ["version": 1, "started": ISO8601DateFormatter().string(from: Date())]
        rep.say("Rendre Intel check. About \(opt.onlyDevice == nil ? "10 to 40" : "5 to 20") minutes; this window shows what it is doing.")

        step("Reading this Mac")
        let machine = Machine.info()
        report["machine"] = machine
        report["displayAdapters"] = Machine.displayAdapters()
        let devices = MTLCopyAllDevices()
        var djson: [[String: Any]] = []
        for (i, d) in devices.enumerated() { djson.append(Machine.device(d, index: i)) }
        report["devices"] = djson
        rep.say("\(machine["model"] ?? "?"), \(machine["cpu"] ?? "?"), macOS \(machine["macOS"] ?? "?"), running as \(machine["slice"] ?? "?")")
        for d in djson {
            rep.say("GPU \(d["index"] ?? 0): \(d["name"] ?? "?"), \(d["hasUnifiedMemory"] as? Bool == true ? "shared" : "own") memory, ray tracing \(d["supportsRaytracing"] as? Bool == true ? "yes" : "no")\(d["headless"] as? Bool == true ? ", no display (not tested)" : "")")
        }
        let testable = devices.enumerated().filter { !$0.element.isHeadless && (opt.onlyDevice == nil || opt.onlyDevice == $0.offset) }
        let scenes = checkScenes.filter { opt.scenes.contains($0.name) && $0.isAvailable(res) }
        // steps: the machine, per GPU (3 kernels, scenes x kernels), the denoiser, CAD
        total = 1 + testable.count * (3 + 3 * (scenes.count + 1)) + 3 + 2
        done = 0 // the first step above counted itself

        var docs: [String: RendreDocument] = [:]
        step("Loading the test scenes")
        for s in scenes {
            do { docs[s.name] = try s.load(res) } catch { problem("scene \(s.name) did not load: \(error)") }
        }

        var results: [[String: Any]] = []
        var renders: [[String: Any]] = []
        for (index, d) in testable {
            if rep.isCancelled { break }
            rep.say("— GPU \(index): \(d.name)")
            // BVH kernel, size-optimized (the portable form), then ray tracing if the GPU has it, then the default-optimized BVH kernel
            var plan: [(String, TraceIntersect, CompileProfile, URL)] = [
                ("bvh-size", .bvh, CompileProfile(sizeOptimized: true), traceKernelURL),
            ]
            let probe = (try? GPUContext(device: d, requireRaytracing: false))
            if let probe, probe.rayTracingAvailable { plan.append(("rt-lean", .lean, probe.profile, traceLeanKernelURL)) }
            plan.append(("bvh-default", .bvh, CompileProfile(), traceKernelURL))
            var firstCompile = 0.0
            for (variant, mode, profile, url) in plan {
                if rep.isCancelled { break }
                step("GPU \(index): compiling the \(variant) kernel")
                guard let ctx = try? GPUContext(device: d, requireRaytracing: false, profile: profile) else { problem("no queue on \(d.name)"); continue }
                if variant == "bvh-default" && firstCompile > 600 {
                    rep.say("  skipped: the first kernel took \(Int(firstCompile)) s")
                    results.append(["gpu": index, "variant": variant, "skippedBecauseSlow": true]); continue
                }
                guard let src = try? String(contentsOf: url, encoding: .utf8) else { problem("kernel file \(url.lastPathComponent) missing"); continue }
                let c = compile(ctx, source: cold(src), label: variant, entries: ["trace", "aovMain"])
                if firstCompile == 0 { firstCompile = c.total }
                var j = c.json
                j["gpu"] = index; j["variant"] = variant; j["languageFamily"] = d.supportsFamily(.metal3) ? "3.1" : "2.4"
                j["sizeOptimized"] = profile.sizeOptimized
                rep.say(c.ok ? "  compiled in \(String(format: "%.1f", c.total)) s" : "  not compiled: \(c.error ?? "?")")
                if !c.ok { problem("GPU \(index) \(variant) kernel: \(c.error ?? "?")") }
                results.append(j)
                for s in scenes {
                    step("GPU \(index): \(variant), scene \(s.name)")
                    guard c.ok, let doc = docs[s.name] else {
                        renders.append(["gpu": index, "variant": variant, "scene": s.name, "ok": false, "error": c.ok ? "scene missing" : "kernel not compiled"]); continue
                    }
                    if rep.isCancelled { break }
                    var o = render(ctx, variant: variant, mode: mode, compiled: c, scene: s, doc: doc, images: images)
                    o["gpu"] = index
                    if o["ok"] as? Bool == true {
                        rep.say("  \(s.name): \(String(format: "%.1f", o["gpuMsPerFrame"] as? Double ?? 0)) ms a frame, \(o["triangles"] ?? 0) triangles, \(Int((o["residentBytes"] as? Int ?? 0) / 1_000_000)) MB resident on the GPU")
                    }
                    renders.append(o)
                }
                // paint: the object again with every triangle painted red; the picture must change and stay finite
                if c.ok, let doc = docs["object"], let s = scenes.first(where: { $0.name == "object" }) {
                    step("GPU \(index): \(variant), painted")
                    var o = render(ctx, variant: variant + "+paint", mode: mode, compiled: c, scene: s, doc: doc, images: images, paint: true)
                    o["gpu"] = index
                    renders.append(o)
                }
                // pad the skipped steps of a variant that did not compile
                if !c.ok { done += 0 }
            }
            if let probe { results.append(metalDenoiserCheck(probe, gpu: index)) }
        }
        report["compile"] = results
        report["renders"] = renders
        step("Features")
        var feats: [String: Any] = [:]
        if let d = testable.first?.element, let heavy = docs["heavy"] ?? (try? heavyDocument()) {
            feats["moveParts"] = Features.moveCost(heavy, shared: res.shared, device: d, ray: d.supportsRaytracing && !GPUOverrides.noRT)
            rep.say("  moving parts: \(feats["moveParts"] ?? "")")
        }
        feats["wrigglerWebGL"] = Features.webGL()
        rep.say("  Wriggler's web view: \(feats["wrigglerWebGL"] ?? "")")
        report["features"] = feats

        step("Denoiser")
        report["denoise"] = denoiseCheck(denoiseInput)
        step("CAD import")
        report["cad"] = cadCheck()

        report["problems"] = issues
        report["elapsedSeconds"] = Date().timeIntervalSince(t0)
        (report["kit"] as? [String: Any]).map { var k = $0; k["finished"] = ISO8601DateFormatter().string(from: Date()); report["kit"] = k }
        return report
    }

    // MARK: denoiser, CAD

    private func metalDenoiserCheck(_ ctx: GPUContext, gpu: Int) -> [String: Any] {
        var o: [String: Any] = ["gpu": gpu, "variant": "oidn-metal-device"]
        do { _ = try MetalDenoiser(queue: ctx.queue); o["ok"] = true } catch { o["ok"] = false; o["error"] = Machine.scrub("\(error)") }
        return o
    }

    private func denoiseCheck(_ input: (color: [Float], w: Int, h: Int)?) -> [String: Any] {
        var o: [String: Any] = [:]
        // the first object render, 16 samples a pixel, is the noisy frame the denoiser cleans
        var color: [Float] = [], w = 320, h = 200
        if let input { color = input.color; w = input.w; h = input.h; o["input"] = "object render" }
        else {
            // a synthetic noisy gradient keeps the denoiser itself testable when no GPU frame exists
            color = (0 ..< w * h * 3).map { i in Float((i / 3) % w) / Float(w) * 0.5 + Float.random(in: -0.3 ... 0.3) }
            o["input"] = "synthetic"
        }
        for (name, type) in [("cpu", OIDN_DEVICE_TYPE_CPU), ("metal", OIDN_DEVICE_TYPE_METAL)] {
            var r: [String: Any] = [:]
            do {
                let t0 = Date()
                let d = try Denoiser(type: type)
                r["deviceSeconds"] = Date().timeIntervalSince(t0)
                let t1 = Date()
                let out = try d.denoise(color: color, albedo: nil, normal: nil, width: w, height: h)
                r["seconds"] = Date().timeIntervalSince(t1)
                var nan = 0
                for v in out where !v.isFinite { nan += 1 }
                r["nanCount"] = nan
                r["ok"] = nan == 0
                let mean = out.reduce(0.0) { $0 + Double($1) } / Double(out.count)
                r["meanOut"] = mean
            } catch { r["ok"] = false; r["error"] = Machine.scrub("\(error)") }
            o[name] = r
            rep.say("  denoiser \(name): \((r["ok"] as? Bool) == true ? "works, \(String(format: "%.2f", r["seconds"] as? Double ?? 0)) s" : "no (\(r["error"] ?? "?"))")")
        }
        o["width"] = w; o["height"] = h
        return o
    }

    private func cadCheck() -> [String: Any] {
        var o: [String: Any] = [:]
        // .3dm
        var r3: [String: Any] = ["file": res.rhino.lastPathComponent]
        do {
            let t = Date()
            let r = try ExactImport.read(res.rhino, exact: true, bundle: res.centina)
            r3["seconds"] = Date().timeIntervalSince(t)
            r3["parts"] = r.parts.count
            r3["triangles"] = r.parts.reduce(0) { $0 + $1.positions.count / 9 }
            r3["exactParts"] = r.parts.filter { $0.exact != nil }.count
            r3["refused"] = r.refused.count
            r3["ok"] = r.parts.count > 0
        } catch { r3["ok"] = false; r3["error"] = Machine.scrub("\(error)"); problem("3dm import: \(error)") }
        o["3dm"] = r3
        rep.say("  .3dm: \((r3["ok"] as? Bool) == true ? "\(r3["parts"] ?? 0) parts, \(r3["triangles"] ?? 0) triangles in \(String(format: "%.1f", r3["seconds"] as? Double ?? 0)) s" : "failed: \(r3["error"] ?? "?")")")
        step("STEP import")
        var rs: [String: Any] = ["file": res.step.lastPathComponent]
        do {
            let t = Date()
            let r = try ExactImport.readCAD(res.step, exact: true, helper: res.occtHelper, bundle: res.centina, seconds: 300)
            rs["seconds"] = Date().timeIntervalSince(t)
            rs["parts"] = r.parts.count
            rs["triangles"] = r.parts.reduce(0) { $0 + $1.positions.count / 9 }
            rs["exactParts"] = r.parts.filter { $0.exact != nil }.count
            if let c = r.cad { rs["occt"] = c.occt; rs["format"] = c.format }
            rs["ok"] = r.parts.count > 0
        } catch { rs["ok"] = false; rs["error"] = Machine.scrub("\(error)"); problem("STEP import: \(error)") }
        o["step"] = rs
        rep.say("  STEP: \((rs["ok"] as? Bool) == true ? "\(rs["parts"] ?? 0) parts, \(rs["triangles"] ?? 0) triangles in \(String(format: "%.1f", rs["seconds"] as? Double ?? 0)) s" : "failed: \(rs["error"] ?? "?")")")
        return o
    }
}

final class Box<T>: @unchecked Sendable {
    private var v: T
    private let l = NSLock()
    init(_ v: T) { self.v = v }
    func set(_ n: T) { l.lock(); v = n; l.unlock() }
    func get() -> T { l.lock(); defer { l.unlock() }; return v }
}
