import AppKit
import RendreDoc
import RendreShared

/// `Rendre --movie scene.rendre --out film.mov|film.mp4|folder/ [--fps N] [--size WxH] [--spp N] [--denoise] [--blur 0…1] [--from F] [--to F]`
/// (rendre-cli movie runs it): the scene's animation through recordMovie, with no window shown. It is its own process,
/// reads none of the person's preferences and writes none, and keeps no autosave, so a Rendre that is open is not
/// touched. The same command run again goes on from the pieces a stopped one left.
@MainActor
enum MovieCommand {
    nonisolated(unsafe) static var running = false
    static var size: (w: Int, h: Int)?
    static var from = 0
    static var to: Int?

    static let usage = "usage: rendre-cli movie scene.rendre --out film.mov|film.mp4|folder/ [--fps N] [--size WxH] [--spp N] [--denoise] [--blur 0..1] [--from F] [--to F]"

    struct Args {
        var scene = "", out = ""
        var fps: Int?, size: (w: Int, h: Int)?, spp: Int?, to: Int?
        var from = 0, denoise = false
        var blur: Double?
    }

    nonisolated static func say(_ s: String) { FileHandle.standardError.write(Data((s + "\n").utf8)) }

    nonisolated static func progress(_ done: Int, _ of: Int) { if running { say("frame \(done)/\(of)") } }

    static func parse(_ argv: [String]) -> Args? {
        var a = Args(), i = 0
        while i < argv.count {
            let k = argv[i]
            func value() -> String? { i += 1; return i < argv.count ? argv[i] : nil }
            func int(_ lo: Int, _ hi: Int) -> Int? { value().flatMap(Int.init).flatMap { (lo ... hi).contains($0) ? $0 : nil } }
            switch k {
            case "--out": guard let v = value() else { return nil }; a.out = v
            case "--fps": guard let v = int(1, 240) else { return nil }; a.fps = v
            case "--spp": guard let v = int(1, 1 << 20) else { return nil }; a.spp = v
            case "--from": guard let v = int(0, 1 << 20) else { return nil }; a.from = v
            case "--to": guard let v = int(0, 1 << 20) else { return nil }; a.to = v
            case "--denoise": a.denoise = true
            case "--blur": guard let v = value().flatMap(Double.init), (0 ... 1).contains(v) else { return nil }; a.blur = v
            case "--size":
                let p = (value() ?? "").split(separator: "x").compactMap { Int($0) }
                guard p.count == 2, p.allSatisfy({ (16 ... StillSettings.maxLongEdge).contains($0) && $0 % 2 == 0 }) else { return nil }
                a.size = (p[0], p[1])
            default:
                guard !k.hasPrefix("-"), a.scene.isEmpty else { return nil }
                a.scene = k
            }
            i += 1
        }
        return a.scene.isEmpty || a.out.isEmpty ? nil : a
    }

    /// Exit 0 only when the file is whole; 1 when it is not, 2 for a command that can't be read.
    static func main(_ argv: [String]) -> Never {
        guard let a = parse(argv) else { say(usage); exit(2) }
        running = true
        // a gate, with its own records folder, may also set its mutations
        if AppPaths.env("RENDRE_FILMS_DIR") != nil { Document.cliGate = true }
        UserDefaults.standard.setVolatileDomain(["ApplePersistenceIgnoreState": true], forName: UserDefaults.argumentDomain)
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        _ = DocController()
        Task { @MainActor in
            do { try await run(a); exit(0) } catch { say("rendre: \((error as? MovieError)?.description ?? "\(error)")"); exit(1) }
        }
        app.run()
        exit(1)
    }

    private static func run(_ a: Args) async throws {
        let scene = URL(fileURLWithPath: a.scene), out = URL(fileURLWithPath: a.out)
        guard FileManager.default.fileExists(atPath: scene.path), DocumentTypes.isOpenable(scene),
              let type = DocumentTypes.byExtension[scene.pathExtension.lowercased()] else { throw MovieError("can't open \(a.scene)") }
        let ext = out.pathExtension.lowercased()
        let folder = a.out.hasSuffix("/") || ext.isEmpty
        guard folder || ext == "mp4" || ext == "mov" else { throw MovieError("--out is a .mov, a .mp4 or a folder/") }
        // a folder is replaced whole, so only one this command could have written is
        if folder, let names = try? FileManager.default.contentsOfDirectory(atPath: out.path),
           names.contains(where: { !($0.hasPrefix("frame_") && $0.hasSuffix(".png")) && $0 != "README.txt" && $0 != ".DS_Store" }) {
            throw MovieError("\(a.out) holds other files")
        }
        guard FileManager.default.fileExists(atPath: out.deletingLastPathComponent().path) else { throw MovieError("no folder to write \(a.out) into") }
        let d = try Document(contentsOf: scene, ofType: type)
        d.makeWindowControllers()
        d.windowControllers.first?.window?.layoutIfNeeded()
        let start = Date()
        var still = 0
        while still < 5 {
            if let why = d.loadFailure { throw MovieError(why) }
            if Date().timeIntervalSince(start) > 600 { throw MovieError("the scene did not load") }
            try await Task.sleep(nanoseconds: 100_000_000)
            still = d.isReady && d.environmentSettled && d.imports == 0 && d.imageLoads == 0 ? still + 1 : 0
        }
        if !Document.mutated("filmClipSilent"), let clip = d.clipsMissing.values.sorted().first { throw MovieError("\(clip) was not found") }
        var f = d.film
        if let v = a.fps { f.fps = v }
        if let v = a.spp { f.samples = v }
        if a.denoise { f.denoise = true }
        if let v = a.blur { f.blur = v }
        if let s = a.size { f.aspect = Double(s.w) / Double(s.h); f.longEdge = max(s.w, s.h) }
        d.setFilm(f)
        size = a.size
        d.stillSettings.transparent = folder || ext == "mov"
        d.turntable.alphaFormat = folder ? .frames : .mov
        d.applyTransparency()
        guard d.animDoesMove else { throw MovieError("nothing in this scene moves") }
        let total = d.film.frames
        from = a.from; to = a.to
        guard from < total, (to ?? total - 1) >= from, (to ?? total - 1) < total else { throw MovieError("--from and --to are frames 0 to \(total - 1)") }
        if let p = AppPaths.env("RENDRE_MOVIE_FRAMES") { Document.scriptFrameDir = URL(fileURLWithPath: p, isDirectory: true); try FileManager.default.createDirectory(atPath: p, withIntermediateDirectories: true) }
        say("\(out.lastPathComponent): \((to ?? total - 1) - from + 1) frames, \((size ?? d.film.size).w)x\((size ?? d.film.size).h), \(d.film.fps) fps, \(d.film.samples) samples")
        if d.film.blur > 0 && MotionBlur.count(samples: d.film.samples) < 2 { say("no motion blur: it needs at least \(2 * MotionBlur.leastSamples) samples") }
        await d.recordAnim(to: folder ? URL(fileURLWithPath: out.path, isDirectory: false) : out)
        guard let o = d.lastFilm else { throw MovieError("the movie did not start") }
        if let e = o.failure { throw MovieError(e) }
        guard !o.stopped, o.frames == o.planned else { throw MovieError("stopped at \(o.frames) of \(o.planned) frames") }
        if let why = o.blurRefused { say("no motion blur: \(why)") }
        say("done: \(o.url.path)")
    }
}
