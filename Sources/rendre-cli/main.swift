import Foundation
import RendreGPU

// rendre-cli render <file.rendre|.stl|.obj|.glb|.gltf> --out x.png [--size WxH] [--spp N]
//                   [--seed S] [--bounces N] [--raw out.bin]
// rendre-cli replay <capture dir> [--frames N] [--png <dir>] [--safe-math|--fast-math]
//   replays a captured web trace dispatch through kernels/msl/trace.metal and compares
//   the accumulation with the web's per 16×16 tile; --png writes parity_web/native/diff.png.
//   Math mode defaults to relaxed, the mode whose output matches Chrome's (measured, GateParity).
// rendre-cli render-rt <scene.rendre|mesh> --frames N --out x.png [--size WxH] [--bvh] [--seed S]
//   the web trace kernel on Swift-built inputs; Metal intersector by default (RenderRT.swift).
// --raw writes the mean linear RGBA (Float32, w·h·4) followed by the primary-hit mask
// (UInt8, w·h: 0 miss, 1 floor, 2 part), little-endian, for gates.

func usage() -> Never {
    FileHandle.standardError.write("usage: rendre-cli render <file> --out x.png [--size 960x600] [--spp N] [--seed S] [--bounces N] [--raw x.bin]\n       rendre-cli movie scene.rendre --out film.mov|film.mp4|folder/ [--fps N] [--size WxH] [--spp N] [--denoise] [--from F] [--to F]\n".data(using: .utf8)!)
    exit(2)
}

/// `rendre-cli movie scene.rendre --out film.mov|film.mp4|folder/ …`: films live in the app, so this runs the app's program
/// with no window (RENDRE_APP, else Rendre.app beside this program, else the installed one).
func runMovie(_ args: [String]) -> Never {
    let fm = FileManager.default, inside = "Contents/MacOS/Rendre"
    let here = URL(fileURLWithPath: Bundle.main.executablePath ?? CommandLine.arguments[0]).resolvingSymlinksInPath().deletingLastPathComponent()
    let named: String? = ProcessInfo.processInfo.environment["RENDRE_APP"].map { $0.hasSuffix(".app") ? $0 + "/" + inside : $0 }
    let places: [String] = [named,
                  here.appendingPathComponent("Rendre.app/" + inside).path, here.appendingPathComponent("Rendre").path,
                  "/Applications/Rendre.app/" + inside, NSHomeDirectory() + "/Applications/Rendre.app/" + inside].compactMap { $0 }
    guard let app = places.first(where: { fm.isExecutableFile(atPath: $0) }) else {
        FileHandle.standardError.write(Data("rendre-cli: Rendre.app not found (set RENDRE_APP)\n".utf8))
        exit(1)
    }
    let argv = ([app, "--movie"] + args).map { strdup($0) } + [nil]
    execv(app, argv)
    FileHandle.standardError.write(Data("rendre-cli: could not run \(app)\n".utf8))
    exit(1)
}

func mb(_ b: UInt64) -> String { String(format: "%.0f MB", Double(b) / 1_048_576) }

func runRender(_ args: [String]) throws {
    var input: String?
    var out: String?
    var raw: String?
    var o = RenderOptions()
    var i = 0
    while i < args.count {
        let a = args[i]
        func next() -> String { i += 1; guard i < args.count else { usage() }; return args[i] }
        switch a {
        case "--out": out = next()
        case "--raw": raw = next()
        case "--spp": o.spp = max(1, Int(next()) ?? o.spp)
        case "--seed": o.seed = UInt32(next()) ?? o.seed
        case "--bounces": o.bounces = UInt32(next()) ?? o.bounces
        case "--size":
            let p = next().split(separator: "x").compactMap { Int($0) }
            guard p.count == 2, p[0] > 0, p[1] > 0 else { usage() }
            o.width = p[0]; o.height = p[1]
        default:
            if a.hasPrefix("--") || input != nil { usage() }
            input = a
        }
        i += 1
    }
    guard let input, out != nil || raw != nil else { usage() }

    let peak = FootprintPeak()
    let t0 = Date()
    var scene = try loadScene(URL(fileURLWithPath: input))
    let loadSeconds = Date().timeIntervalSince(t0)
    peak.sample()
    let tris = scene.parts.reduce(0) { $0 + $1.positions.count / 9 }
    let r = try renderFirstLight(&scene, o, footprint: peak)

    if let out {
        try writePNG(r.rgba, width: r.width, height: r.height, depth: .eight, to: URL(fileURLWithPath: out))
    }
    if let raw {
        var d = Data(capacity: r.rgba.count * 4 + r.mask.count)
        r.rgba.withUnsafeBytes { d.append(contentsOf: $0) }
        d.append(contentsOf: r.mask)
        try d.write(to: URL(fileURLWithPath: raw))
    }
    peak.sample()
    let total = Date().timeIntervalSince(t0)
    let subject = r.mask.reduce(0) { $0 + ($1 == 2 ? 1 : 0) }
    print(String(format: "%@  parts=%d tris=%d %dx%d spp=%d cam=%@  load %.2fs  accel %.2fs  trace %.2fs (gpu %.2fs)  total %.2fs  subject %.1f%%  phys_footprint now %@ peak %@",
                 (input as NSString).lastPathComponent, scene.parts.count, tris, r.width, r.height, o.spp,
                 scene.cameraFromFile ? "file" : "web-frame", loadSeconds, r.buildSeconds, r.traceSeconds, r.traceGPUSeconds,
                 total, 100 * Double(subject) / Double(r.mask.count), mb(processFootprintBytes()), mb(peak.peak)))
}

let argv = Array(CommandLine.arguments.dropFirst())
if let k = ProcessInfo.processInfo.environment["RENDRE_KERNELS"] { KernelPaths.directory = URL(fileURLWithPath: k) }   // checks compare two kernel folders with one tool
if argv.first == "movie" { runMovie(Array(argv.dropFirst())) }
guard ["render", "replay", "render-rt"].contains(argv.first ?? "") else { usage() }
do {
    switch argv.first {
    case "replay": try runReplay(Array(argv.dropFirst()))
    case "render-rt": try runRenderRT(Array(argv.dropFirst()))
    default: try runRender(Array(argv.dropFirst()))
    }
} catch {
    FileHandle.standardError.write("rendre-cli: \(error)\n".data(using: .utf8)!)
    exit(1)
}
