import Foundation
import Metal
import RendreGPU

func runReplay(_ args: [String]) throws {
    var dir: String?, png: String?, frames: Int?, math: KernelMath = .relaxed
    var i = 0
    while i < args.count {
        let a = args[i]
        func next() -> String { i += 1; guard i < args.count else { usage() }; return args[i] }
        switch a {
        case "--frames": frames = Int(next())
        case "--png": png = next()
        case "--fast-math": math = .fast
        case "--safe-math": math = .safe
        default: if a.hasPrefix("--") || dir != nil { usage() }; dir = a
        }
        i += 1
    }
    guard let dir else { usage() }
    let cap = try TraceCapture(dir: URL(fileURLWithPath: dir))
    let n = min(frames ?? cap.frames, cap.frames)
    let snaps = cap.snapshots.filter { $0 <= n }
    guard !snaps.isEmpty else { throw GPUError.allocation("no web snapshot at or below \(n) frames (have \(cap.snapshots))") }
    let ctx = try GPUContext()
    let r = try replayTrace(cap, frames: n, snapshots: snaps, ctx: ctx, mathMode: math)
    let webId = try cap.webIdBuf()
    print("\(cap.width)x\(cap.height), \(n) frames, gpu \(String(format: "%.3f", r.gpuSeconds)) s, math \(math.name)")
    for f in snaps {
        var s = compareAccum(web: try cap.webAccum(f), native: r.accum[f]!, width: cap.width, height: cap.height, frames: f)
        s.idMismatch = zip(webId, r.idBuf).reduce(0) { $0 + ($1.0 == $1.1 ? 0 : 1) }
        print("  \(s)")
        if cap.numLights > 0, let nat = r.accumLights[f] {
            let web = try cap.webAccumLights(f), np = cap.width * cap.height * 4
            for l in 0 ..< cap.numLights {
                let t = compareAccum(web: Array(web[l * np ..< (l + 1) * np]), native: Array(nat[l * np ..< (l + 1) * np]),
                                     width: cap.width, height: cap.height, frames: f)
                print("    light \(l): \(t)")
            }
        }
    }
    if let png, let f = snaps.max() {
        let out = URL(fileURLWithPath: png)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let exposure = cap.uniform(0).withUnsafeBytes { $0.load(fromByteOffset: 116, as: Float.self) }
        let web = try cap.webAccum(f), nat = r.accum[f]!
        try writePNG(resolveAccum(web, frames: f, exposure: exposure), width: cap.width, height: cap.height, depth: .eight, to: out.appendingPathComponent("parity_web.png"))
        try writePNG(resolveAccum(nat, frames: f, exposure: exposure), width: cap.width, height: cap.height, depth: .eight, to: out.appendingPathComponent("parity_native.png"))
        // |Δ| per channel ×100, so a 1% difference of a unit-radiance pixel shows full scale
        var diff = [Float](repeating: 1, count: web.count)
        for k in stride(from: 0, to: web.count, by: 4) { for c in 0 ..< 3 { diff[k + c] = abs(nat[k + c] - web[k + c]) / Float(f) * 100 } }
        try writePNG(diff, width: cap.width, height: cap.height, depth: .eight, to: out.appendingPathComponent("parity_diff.png"), dither: false)
    }
}
