import Foundation
import Metal
import RendreDoc
import RendreGPU

// Check 2: does a second launch pay the kernel compile again? Per GPU (the one Rendre draws with first), the launch kernel
// Rendre compiles (trace_lean where ray tracing exists, else trace) is timed four ways:
//   cold      this process, a source no run has seen (a fresh comment at the end)
//   relaunch  a new process, the same source (what opening Rendre again costs with only the system's shader cache)
//   archive   the pipelines saved to a binary archive file, then a new process that loads them from it and nothing else
// and one picture is rendered with the archive's pipeline, to set beside the cold one.

/// The child process: `--child compile|archive --registry ID --source PATH [--archive PATH]`, one JSON line on stdout.
func runChild() -> Never {
    var o: [String: Any] = ["ok": false]
    func finish() -> Never {
        let d = (try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys])) ?? Data("{}".utf8)
        print("CHILD " + String(decoding: d, as: UTF8.self)); fflush(stdout); exit(0)
    }
    guard let what = argValue("--child"), let reg = argValue("--registry").flatMap({ UInt64($0) }),
          let srcPath = argValue("--source"), let src = try? String(contentsOfFile: srcPath, encoding: .utf8),
          let dev = MTLCopyAllDevices().first(where: { $0.registryID == reg }),
          let ctx = try? GPUContext(device: dev, requireRaytracing: false) else { o["error"] = "bad child arguments"; finish() }
    do {
        let t = Date()
        let lib = try ctx.makeLibrary(source: src, label: "child")
        o["librarySeconds"] = Date().timeIntervalSince(t)
        var ps: [String: Double] = [:]
        var archive: MTLBinaryArchive?
        if what == "archive" {
            guard let ap = argValue("--archive") else { o["error"] = "no archive"; finish() }
            let ad = MTLBinaryArchiveDescriptor(); ad.url = URL(fileURLWithPath: ap)
            let t0 = Date()
            archive = try dev.makeBinaryArchive(descriptor: ad)
            o["archiveLoadSeconds"] = Date().timeIntervalSince(t0)
        }
        for e in ["trace", "aovMain"] {
            guard let f = lib.makeFunction(name: e) else { throw GPUError.missingFunction(e) }
            let p0 = Date()
            if let archive {
                let d = MTLComputePipelineDescriptor(); d.computeFunction = f; d.binaryArchives = [archive]
                _ = try dev.makeComputePipelineState(descriptor: d, options: [.failOnBinaryArchiveMiss], reflection: nil)
            } else {
                _ = try dev.makeComputePipelineState(function: f)
            }
            ps[e] = Date().timeIntervalSince(p0)
        }
        o["pipelineSeconds"] = ps
        o["totalSeconds"] = (o["librarySeconds"] as? Double ?? 0) + ps.values.reduce(0, +) + (o["archiveLoadSeconds"] as? Double ?? 0)
        o["ok"] = true
    } catch { o["error"] = Machine.scrub("\(error)") }
    finish()
}

extension CheckRun {
    /// Runs this kit's own executable as a child and waits for its line; Skip and the compile limit end it.
    func child(_ childArgs: [String], label: String) -> [String: Any] {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: Bundle.main.executablePath ?? CommandLine.arguments[0])
        p.arguments = childArgs
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = Pipe()
        let start = Date()
        do { try p.run() } catch { return ["ok": false, "error": "could not start: \(error)"] }
        var beat = 0.0
        while p.isRunning {
            Thread.sleep(forTimeInterval: 0.25)
            let el = Date().timeIntervalSince(start)
            if rep.takeSkip() { p.terminate(); return ["ok": false, "skipped": true, "error": "skipped after \(Int(el)) s"] }
            if el > opt.compileLimit { p.terminate(); return ["ok": false, "timedOut": true, "error": "gave up after \(Int(el)) s"] }
            if el - beat >= 15 { beat = el; rep.say("  still compiling (\(label))… \(Int(el)) s (the Skip button moves on)") }
        }
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        guard let line = out.split(separator: "\n").last(where: { $0.hasPrefix("CHILD ") }),
              let j = try? JSONSerialization.jsonObject(with: Data(line.dropFirst(6).utf8)) as? [String: Any] else {
            return ["ok": false, "error": "the child process ended without a result (status \(p.terminationStatus))"]
        }
        var r = j; r["wallSeconds"] = Date().timeIntervalSince(start)
        return r
    }

    func runCache() -> [String: Any] {
        let fm = FileManager.default
        let images = opt.outDir.appendingPathComponent("images")
        try? fm.createDirectory(at: images, withIntermediateDirectories: true)
        let work = fm.temporaryDirectory.appendingPathComponent("RendreCheckCache-\(UUID().uuidString)", isDirectory: true)
        try? fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }
        setenv("RENDRE_SHARED_DIR", res.shared.path, 1)
        KernelPaths.directory = res.kernels
        report["kit"] = ["version": 2, "started": ISO8601DateFormatter().string(from: Date())]
        rep.say("Rendre Intel check 2: does a second launch compile again? About 10 to 20 minutes; this window shows what it is doing.")

        step("Reading this Mac")
        let machine = Machine.info()
        report["machine"] = machine
        let devices = MTLCopyAllDevices()
        report["devices"] = devices.enumerated().map { Machine.device($0.element, index: $0.offset) }
        rep.say("\(machine["model"] ?? "?"), \(machine["cpu"] ?? "?"), macOS \(machine["macOS"] ?? "?"), running as \(machine["slice"] ?? "?")")
        // the GPU Rendre draws with goes first: its numbers matter most if the run is stopped early
        let pref = GPUContext.preferredDevice()?.registryID
        let testable = devices.enumerated().filter { !$0.element.isHeadless && (opt.onlyDevice == nil || opt.onlyDevice == $0.offset) }
            .sorted { ($0.element.registryID == pref ? 0 : 1, $0.offset) < ($1.element.registryID == pref ? 0 : 1, $1.offset) }
        total = 1 + 1 + testable.count * 5
        done = 0

        step("Loading the test scene")
        let scene = checkScenes.first { $0.name == "object" }!
        let doc = try? scene.load(res)
        if doc == nil { problem("the object scene did not load") }

        var gpus: [[String: Any]] = []
        for (index, d) in testable {
            if rep.isCancelled { break }
            var g: [String: Any] = ["gpu": index, "name": d.name, "drawsWith": d.registryID == pref]
            rep.say("— GPU \(index): \(d.name)\(d.registryID == pref ? " (the one Rendre draws with)" : "")")
            guard let ctx = try? GPUContext(device: d, requireRaytracing: false) else { problem("no queue on \(d.name)"); continue }
            let lean = ctx.rayTracingAvailable
            let url = lean ? traceLeanKernelURL : traceKernelURL
            g["kernel"] = lean ? "rt-lean" : "bvh"; g["sizeOptimized"] = ctx.profile.sizeOptimized
            guard let base = try? String(contentsOf: url, encoding: .utf8) else { problem("kernel file \(url.lastPathComponent) missing"); continue }
            let src = cold(base)
            let srcURL = work.appendingPathComponent("gpu\(index).metal")
            let arcURL = work.appendingPathComponent("gpu\(index).metallib")
            do { try src.write(to: srcURL, atomically: true, encoding: .utf8) } catch { problem("could not write the kernel: \(error)"); continue }
            let reg = String(d.registryID)

            step("GPU \(index): first compile (\(g["kernel"]!))")
            let c = compile(ctx, source: src, label: "first compile", entries: ["trace", "aovMain"])
            g["cold"] = c.json
            rep.say(c.ok ? "  compiled in \(String(format: "%.1f", c.total)) s" : "  not compiled: \(c.error ?? "?")")
            if !c.ok { problem("GPU \(index) first compile: \(c.error ?? "?")"); gpus.append(g); continue }

            step("GPU \(index): the same kernel in a new process (a second launch)")
            let re = child(["--child", "compile", "--registry", reg, "--source", srcURL.path], label: "second launch")
            g["relaunch"] = re
            rep.say(re["ok"] as? Bool == true ? "  second launch: \(String(format: "%.1f", re["totalSeconds"] as? Double ?? 0)) s" : "  second launch: \(re["error"] ?? "?")")

            step("GPU \(index): saving the pipelines to an archive")
            var a: [String: Any] = ["ok": false]
            var archive: MTLBinaryArchive?
            do {
                let lib = try ctx.makeLibrary(source: src, label: "archive")
                let arc = try d.makeBinaryArchive(descriptor: MTLBinaryArchiveDescriptor())
                var add: [String: Double] = [:]
                for e in ["trace", "aovMain"] {
                    let pd = MTLComputePipelineDescriptor(); pd.computeFunction = lib.makeFunction(name: e)
                    let t = Date()
                    try arc.addComputePipelineFunctions(descriptor: pd)
                    add[e] = Date().timeIntervalSince(t)
                }
                a["addSeconds"] = add
                let t = Date()
                try arc.serialize(to: arcURL)
                a["serializeSeconds"] = Date().timeIntervalSince(t)
                a["bytes"] = (try? fm.attributesOfItem(atPath: arcURL.path)[.size] as? Int) ?? 0
                a["ok"] = true
                archive = arc
            } catch { a["error"] = Machine.scrub("\(error)") }
            g["archiveSave"] = a
            rep.say(a["ok"] as? Bool == true
                    ? "  archive saved, \(((a["bytes"] as? Int) ?? 0) / 1_000_000) MB, added in \(String(format: "%.1f", (a["addSeconds"] as? [String: Double])?.values.reduce(0, +) ?? 0)) s"
                    : "  archive not saved: \(a["error"] ?? "?")")

            step("GPU \(index): a new process loading the archive")
            if archive != nil {
                let ar = child(["--child", "archive", "--registry", reg, "--source", srcURL.path, "--archive", arcURL.path], label: "from the archive")
                g["fromArchive"] = ar
                rep.say(ar["ok"] as? Bool == true ? "  from the archive: \(String(format: "%.1f", ar["totalSeconds"] as? Double ?? 0)) s" : "  from the archive: \(ar["error"] ?? "?")")
            } else { g["fromArchive"] = ["ok": false, "error": "no archive"] }

            step("GPU \(index): pictures, first compile and archive")
            if let doc, let archive {
                let mode: TraceIntersect = lean ? .lean : .bvh
                var r1 = render(ctx, variant: "cold", mode: mode, compiled: c, scene: scene, doc: doc, images: images)
                r1["gpu"] = index
                var c2 = c
                do {
                    let lib = try ctx.makeLibrary(source: src, label: "from archive")
                    let pd = MTLComputePipelineDescriptor(); pd.computeFunction = lib.makeFunction(name: "trace"); pd.binaryArchives = [archive]
                    c2.pipeline = try d.makeComputePipelineState(descriptor: pd, options: [.failOnBinaryArchiveMiss], reflection: nil)
                    var r2 = render(ctx, variant: "archive", mode: mode, compiled: c2, scene: scene, doc: doc, images: images)
                    r2["gpu"] = index
                    g["renders"] = [r1, r2]
                    if let m1 = r1["meanLinear"] as? Double, let m2 = r2["meanLinear"] as? Double {
                        rep.say("  pictures: mean \(String(format: "%.4f", m1)) first compile, \(String(format: "%.4f", m2)) from the archive; \(String(format: "%.1f", r1["gpuMsPerFrame"] as? Double ?? 0)) / \(String(format: "%.1f", r2["gpuMsPerFrame"] as? Double ?? 0)) ms a frame")
                    }
                } catch { g["renders"] = [r1]; problem("GPU \(index) archive pipeline: \(error)") }
            }
            gpus.append(g)
        }
        report["cache"] = gpus
        report["problems"] = issues
        report["elapsedSeconds"] = Date().timeIntervalSince(t0)
        (report["kit"] as? [String: Any]).map { var k = $0; k["finished"] = ISO8601DateFormatter().string(from: Date()); report["kit"] = k }
        return report
    }
}
