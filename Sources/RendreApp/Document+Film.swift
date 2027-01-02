import AppKit
import AVFoundation
import RendreDoc
import RendreScene
import RendreShared
import simd

/// One movie render: frame size, rate, count and samples, the transparent output and its wrapper, the stage shape
/// the safe box frames, and the words its progress line leads with.
struct MovieSpec {
    var title: String
    var W: Int, H: Int, fps: Int, frames: Int, samples: Int
    var alpha: Bool
    var alphaFormat: TurntableSettings.AlphaFormat
    var viewAspect: Double
    /// Film: each frame steps the field media's clock to its time in seconds (rtVolSetTime(f / fps)).
    var volumeClock = false
    var hudPrefix = ""
    /// A loop's frames sit at f/N, so frame N−1 steps into frame 0 exactly as any frame steps into the next.
    var loop = false
    /// Each frame denoised as a still is.
    var denoise = false
    /// Motion blur: the shutter as a part of a frame's time, 0 off.
    var blur = 0.0
    /// The animation this movie plays has tracks (stepped only on this computer).
    var hasTracks = false
    /// The gzip'd recipe an opaque movie carries (Recipe in movies), built when the movie is done.
    var recipe: (() -> Data?)?
    /// A batch film: its item's uid and what the item renders (its pieces are found by these).
    var batchItem: String?
    var itemRecord = ""
    /// Asked for by the movie command: the same command goes on from its pieces.
    var command = false
    /// A part of a longer movie (the movie command's --from and --to): frame i here is frame `first + i` of `total`.
    var first = 0
    var total: Int?
}

/// What a movie render left: its file or folder, frames written of those planned, how it ended, and what it wrote.
struct MovieOutcome {
    var url: URL
    var frames: Int, planned: Int
    var failure: String?
    var stopped: Bool
    var seconds: Double
    /// Seconds spent encoding and writing the movie (inside `seconds`).
    var encodeSeconds: Double
    /// The frames' trace seconds, summed.
    var traceSeconds = 0.0
    /// The render info's `output`: video, alpha-mov or png-sequence.
    var output: String
    var codec: String
    var bitrate: Int?
    var bytes: Int
    /// What other computers did for this movie, when any were asked to.
    var farm: FarmSummary?
    /// Why a film asked for motion blur was rendered without it.
    var blurRefused: String?
}

extension Document {
    // MARK: the movie recorder (Turntable, Film, Batch films)

    /// Per frame of the last movie: the camera it was rendered from (gate output).
    nonisolated(unsafe) static var lastMovieCameras: [OrbitCamera] = []
    /// Per frame of the last movie: the frame each video label showed (gate output).
    nonisolated(unsafe) static var lastMovieLabelFrames: [Int: [Int]] = [:]
    /// The last movie's frame farm summary (gates and the end line).
    nonisolated(unsafe) static var lastFarm: FarmSummary?
    /// Gates and measures: the moments each frame of the last movie was made of, and the seconds spent posing.
    nonisolated(unsafe) static var lastMovieMoments: [Int] = []
    nonisolated(unsafe) static var lastMoviePoseSeconds = 0.0
    /// Gates only: the farm of the movie in progress, and a folder every frame is copied to as it lands (named with who rendered it).
    nonisolated(unsafe) static var liveFarm: FrameFarm?
    nonisolated(unsafe) static var scriptFrameDir: URL?

    /// rtFilmRenderVideo's frame loop: every frame a full offline render (StillJob, no denoise) of the room `pose`
    /// puts up at p ∈ [0, 1], the viewport following, progress over the stage. Opaque → H.264 .mp4; transparent →
    /// ProRes 4444 with alpha in a .mov, or the PNG frames in a folder with a README. Each frame goes into the
    /// movie as it lands; Stop keeps the frames done. The movie (or the frames' folder) is written beside `url` under a
    /// hidden name and takes its place only once finished and readable, so a failure leaves what was there untouched.
    /// The movie is made in pieces (FilmChunks): what is finished survives a crash, and Resume goes on from it.
    func recordMovie(_ m: MovieSpec, to chosen: URL, pose: (Double) async -> OrbitCamera?) async -> MovieOutcome {
        let N = m.frames
        let output = !m.alpha ? "video" : m.alphaFormat == .mov ? "alpha-mov" : "png-sequence"
        let codec = !m.alpha ? "avc1 (H.264, every frame a key frame)" : m.alphaFormat == .mov ? "ap4h (ProRes 4444, straight alpha)" : "png (RGBA, lossless) frames in a folder"
        var url = chosen
        var res = MovieOutcome(url: url, frames: 0, planned: N, failure: nil, stopped: false, seconds: 0, encodeSeconds: 0, output: output, codec: codec, bitrate: nil, bytes: 0)
        guard let vp = viewport, let r = vp.renderer, !movieRecording, stillJob == nil else { res.failure = "busy"; return res }
        if !batchRunning { autosaveNow() }   // the backup holds the scene as it was before the frames are posed
        movieRecording = true; movieCancel = false
        applyTransparency()
        let fm = FileManager.default
        let toFolder = m.alpha && m.alphaFormat == .frames
        var run: FilmRun?
        do {
            let W = m.W, H = m.H, fps = m.fps, alpha = m.alpha, plane = !Self.mutated("filmNoAlpha")
            run = try await filmBegin(m, to: url) { u in
                if !alpha { return try MP4Sink(url: u, width: W, height: H, fps: fps) }
                return try ProResSink(url: u, width: W, height: H, fps: fps, alpha: plane)
            }
        } catch {
            movieRecording = false
            res.failure = (error as? MovieError)?.description ?? "\(error)"
            return res
        }
        url = run!.url
        let stage = Self.mutated("movieWritesInPlace") ? url
            : url.deletingLastPathComponent().appendingPathComponent(".\(url.deletingPathExtension().lastPathComponent)-\(UUID().uuidString.prefix(8)).partial" + (url.pathExtension.isEmpty ? "" : "." + url.pathExtension), isDirectory: toFolder)
        if stage == url, toFolder { try? fm.removeItem(at: url) }
        // a film goes on framed as it began
        var m = m
        if let v = run!.job.viewAspect { m.viewAspect = v }
        let chunks = run!.chunks
        let resumed = chunks.resumed
        filmKeep.lastResumed = resumed
        // the encoder's input files wait among the pieces, so what a crash leaves of them goes with the pieces
        let frameDir = chunks.work.appendingPathComponent("scratch", isDirectory: true)
        var finished = false
        var written = url
        var sink: MovieSink?
        var cams: [Int: OrbitCamera] = [:]
        // the frames that have landed (a file ready for the encoder), the next to encode, and the order work is handed out in
        let tally = FarmTally()
        var ready: [Int: URL] = [:]
        var nextWrite = 0, nextNew = 0
        var redo: [Int] = []
        var takenBack = Set<Int>()
        var givenBack: [String] = []
        var macFrames = 0, macSeconds = 0.0
        var frozen: OrbitCamera?
        var first: (data: Data, hash: String, geometry: (data: Data, hash: String)?)?
        Self.lastMovieCameras = []
        Self.lastMovieLabelFrames = [:]
        let t0 = Date()
        // motion blur: a frame is several moments, each posed in turn; where the scene can't be blurred the film says so
        let blurWhy = m.blur > 0 ? motionBlurBlocker() : nil
        let momentCount = m.blur > 0 && blurWhy == nil && !Self.mutated("blurIgnored") ? motionBlurMoments(m.samples) : 1
        Self.lastMovieMoments = []
        Self.lastMoviePoseSeconds = 0
        for f in 0 ..< resumed { tally.seed(f) }
        nextWrite = resumed; nextNew = resumed
        movieProgress = (resumed, N, t0); movieResumed = resumed
        defer { movieProgress = nil; movieResumed = 0 }
        // video labels follow the movie's own clock: frame f is at f / fps, and the live clock comes back afterwards
        let liveLabelTime = labelTime
        defer { setLabelTime(liveLabelTime) }
        let head = m.hudPrefix + "\(m.title) \(m.W) × \(m.H)"
        // whole-frame Superimpute: other computers render some of the frames while this Mac renders the rest
        let helpers = N >= 2 && !Self.mutated("farmOff") ? frameFarmComputers() : []
        var farmMade: FrameFarm?
        if !helpers.isEmpty {
            let key = fm.homeDirectoryForCurrentUser.appendingPathComponent(".ssh/id_ed25519").path
            let f = FrameFarm(computers: helpers, width: m.W, height: m.H, samples: m.samples, identity: fm.fileExists(atPath: key) ? key : nil)
            if let why = frameFarmBlocker(m) { f.markUnused(why) }
            farmMade = f
            Self.lastFarm = nil; Self.liveFarm = f
            let v = Unchecked(vp), tl = tally
            f.onChange = { [weak f] in
                guard let f else { return }
                DispatchQueue.main.async { MainActor.assumeIsolated {
                    if v.value.stillText != nil { v.value.showMachines([("This Mac", Double(tl.mac) / Double(N), "\(tl.mac) frame\(tl.mac == 1 ? "" : "s")", false)] + f.rows(total: N)) }
                } }
            }
        }
        let farm = farmMade
        defer { if !Self.mutated("farmKeepsLinks") { farm?.finish() }; Self.liveFarm = nil }
        func line(_ partial: Double) -> (String, Double) {
            let landed = tally.landed + (farm?.pendingArrivals ?? 0)
            let eta = tally.eta(landed: landed, of: N) ?? estimateSeconds(m.W, m.H, m.samples, frames: N - landed)
            return ("\(head) · \(Int(Double(landed) / Double(N) * 100))% · frame \(min(landed + 1, N))/\(N) · ~\(Document.duration(eta)) left",
                    (Double(landed) + partial) / Double(N))
        }
        /// Takes what other computers returned (a file each, in the frame's place), then hands the encoder every frame that is next.
        func drain(waiting: Bool = false) async throws {
            if let farm {
                let (arrived, lost) = farm.collect()
                for a in arrived where !tally.has(a.frame) {
                    farm.accept(a)
                    let fu = frameDir.appendingPathComponent(String(format: "frame_%04d.png", a.frame))
                    try a.png.write(to: fu)
                    if let d = Self.scriptFrameDir { try? DeepPixels.writePNG8(a.png, frame: m.first + a.frame, to: d.appendingPathComponent(String(format: "frame_%04d_remote.png", a.frame))) }
                    ready[a.frame] = fu
                    tally.land(a.frame, remote: true)
                    movieProgress = (tally.landed, N, t0)
                }
                for l in lost where !tally.has(l.frame) {
                    givenBack.append("frame \(l.frame + 1): \(l.why)")
                    if !redo.contains(l.frame), !Self.mutated("farmLostDropped") { redo.append(l.frame) }
                }
            }
            while let fu = ready[nextWrite] {
                if let sink {
                    let e0 = Date()
                    let box = Unchecked(sink)
                    let n = m.first + nextWrite   // its number in the whole film: the dither follows it
                    try await Self.encode { try box.value.append(png: fu, frame: n) }
                    res.encodeSeconds += Date().timeIntervalSince(e0)
                    try? fm.removeItem(at: fu)
                }
                if let c = cams[nextWrite] { Self.lastMovieCameras.append(c) }
                ready[nextWrite] = nil
                nextWrite += 1
                if m.command { MovieCommand.progress(nextWrite, N) }
            }
        }
        do {
            try fm.createDirectory(at: frameDir, withIntermediateDirectories: true)
            sink = chunks
            var st = StillSettings()
            st.width = m.W; st.height = m.H; st.aspect = Double(m.W) / Double(m.H); st.longEdge = max(m.W, m.H)
            st.samples = m.samples; st.denoise = m.denoise && !Self.mutated("filmDenoiseIgnored"); st.transparent = m.alpha; st.format = .png16   // 16 bits to the sink; 8 bits are made on this Mac, once
            vp.showStill("\(head) · preparing · \(m.samples) samples…", fraction: 0, stop: "Stop")
            if let farm { vp.machineLinesSeen = []; vp.showMachines([("This Mac", 0, "0 frames", false)] + farm.rows(total: N)) }
            while nextWrite < N {
                if movieCancel { break }
                try await drain()
                if nextWrite >= N { break }
                // the next frame: one given back first, then a new one; with none left, a frame still on another computer that this Mac
                // takes for itself when that computer will not have it back sooner than this Mac could render it
                var f: Int?, fresh = false
                while let g = redo.first { redo.removeFirst(); if !tally.has(g) { f = g; break } }
                if f == nil, nextNew < N { f = nextNew; nextNew += 1; fresh = true }
                if f == nil {
                    let flights = farm?.inFlight().filter { !tally.has($0.frame) && !takenBack.contains($0.frame) } ?? []
                    if let farm, !flights.isEmpty {
                        let macMean = macFrames > 0 ? macSeconds / Double(macFrames) : 0
                        let c = flights[flights.count - 1]
                        let ahead = flights.filter { $0.remote == c.remote }.count
                        let remote = farm.remotes.first { $0.name == c.remote }
                        let mean = remote.flatMap { farm.meanSeconds($0) } ?? max(macMean * 3, 1)
                        let since = Date().timeIntervalSince(max(c.sent, remote.map { farm.lastActivity($0) } ?? c.sent))
                        // frames queued ahead of it, then what is left of the one being rendered: overdue counts as half again as long
                        let remaining = Double(ahead - 1) * mean + max(mean - since, 0.5 * since)
                        if !Self.mutated("farmNoTakeBack"), macFrames == 0 || remaining > 0.7 * macMean || Self.mutated("farmEagerTakeBack") {
                            f = c.frame; takenBack.insert(c.frame)
                            givenBack.append("frame \(c.frame + 1): this Mac took it back (\(c.remote) would have needed about \(Int(max(remaining, 0))) s more)")
                        }
                    }
                    if f == nil {
                        // nothing in flight and nothing handed back, yet a frame is missing: it is rendered here
                        if (farm?.inFlight().isEmpty ?? true), farm?.pendingArrivals ?? 0 == 0, redo.isEmpty, tally.landed < N, nextNew >= N,
                           let missing = (0 ..< N).first(where: { !tally.has($0) }) {
                            if Self.mutated("farmLostDropped") { throw MovieError("frame \(missing + 1) never arrived") }
                            givenBack.append("frame \(missing + 1): it was not on any computer; rendered here")
                            redo.append(missing)
                            continue
                        }
                        try await Task.sleep(nanoseconds: 100_000_000)
                        continue
                    }
                }
                guard let f else { continue }
                // the clock is the frame's number in the whole film, whichever piece it lands in (red: each piece off by one more)
                let at = m.first + (Self.mutated("filmChunkClock") ? f + f / chunks.chunkFrames : f)
                let T = m.total ?? N
                if m.volumeClock { setVolTime(Double(at) / Double(max(m.fps, 1))) }
                if !Self.mutated("videoClockIgnored") { setLabelTime(Double(at) / Double(max(m.fps, 1))) }
                if TestScript.path != nil { Self.lastMovieLabelFrames[f] = (labelPacked?.key ?? "").split(separator: ",").compactMap { $0.split(separator: "#").last.flatMap { Int($0.split(separator: "|")[0]) } } }
                let denom = m.loop && !Self.mutated("loopRepeatsFrame") ? T : T - 1
                let own = T < 2 ? 0 : Double(at) / Double(denom)
                let posing = Date()
                guard var cam = await pose(own) else { throw MovieError("the frame's pose could not be set") }
                if movieCancel { break }
                cams[f] = cam
                let fu = frameDir.appendingPathComponent(String(format: "frame_%04d.png", f))
                // a new frame goes to another computer that has room, as the stage stands now
                // what this frame asks of the other computer beyond a plain one
                let moved = m.hasTracks ? farmMovedRows() : nil
                var needs: Set<String> = []
                if cam.shift != .zero { needs.insert("shift") }
                if moved != nil { needs.insert("moved") }
                if st.denoise { needs.insert("denoise") }
                // exact surfaces are cut to this frame's view before anyone traces it: another computer is sent the cut
                if !Self.mutated("filmOnViewCut") { await recutForStill(camera: cam, width: m.W, height: m.H, viewAspect: m.viewAspect) }
                if movieCancel { break }
                // the shutter's moments, then the frame's own time again: the stage ends where an unblurred frame leaves it
                var moments: [StillJob] = []
                if momentCount > 1 && T > 1 {
                    func clocks(_ p: Double) {
                        let t = p * Double(denom) / Double(max(m.fps, 1))
                        if m.volumeClock { setVolTime(t) }
                        if !Self.mutated("videoClockIgnored") { setLabelTime(t) }
                    }
                    posingMoment = true
                    for j in 0 ..< momentCount where !movieCancel {
                        let p = MotionBlur.progress(frame: at, moment: j, of: momentCount, blur: m.blur, denom: denom, loop: m.loop)
                        clocks(p)
                        guard let c = await pose(p) else { posingMoment = false; throw MovieError("a moment's pose could not be set") }
                        moments.append(StillJob(renderer: r, camera: c, viewAspect: m.viewAspect, settings: st, url: fu))
                    }
                    clocks(own)
                    guard let back = await pose(own) else { posingMoment = false; throw MovieError("the frame's pose could not be set") }
                    posingMoment = false
                    cam = back; cams[f] = back
                    if movieCancel { break }
                }
                Self.lastMoviePoseSeconds += Date().timeIntervalSince(posing)
                if !recut.drawn.isEmpty { needs.insert("geom") }
                if fresh, let farm, let rem = farm.idle(needs: needs), !Self.mutated("farmOff") {
                    do {
                        let b: (data: Data, hash: String, geometry: (data: Data, hash: String)?)
                        if frozen == nil { frozen = cam }
                        // depth of field reads the scene file's own camera distance (focus and aperture follow it), so a scene with it on sends each
                        // frame's camera in its file; otherwise the file is the same every frame and goes once
                        if Self.mutated("farmStaleBundle"), let first { b = first } else { b = try frameFarmBundle(camera: r.aperture > 0 ? cam : frozen!); if r.aperture == 0 { first = first ?? b } }
                        let hs = try StillJob(renderer: r, camera: cam, viewAspect: m.viewAspect, settings: st, url: fu).handshake()
                        var extra: [String: Any] = ["transparent": st.transparent, "denoise": st.denoise, "format": st.format == .png16 ? "png16" : "png8"]
                        if let moved { extra["moved"] = moved }
                        farm.send(rem, frame: f, bundle: b.data, hash: b.hash, geometry: b.geometry, camera: Self.cameraJSON(cam), viewAspect: m.viewAspect, words: hs.words, extra: extra)
                        tally.sent(f)
                        continue
                    } catch { givenBack.append("frame \(f + 1): its scene file could not be made (\(error)); rendered here") }
                }
                let job = StillJob(renderer: r, camera: cam, viewAspect: m.viewAspect, settings: st, url: fu)
                // a frame in whose shutter nothing moves is the unblurred frame
                if !moments.isEmpty, !moments.allSatisfy({ job.sameMoment(as: $0, width: m.W, height: m.H) }) { job.moments = moments }
                Self.lastMovieMoments.append(max(1, job.moments.count))
                if !Self.mutated("livePreviewOff") {
                    let v = Unchecked(vp)
                    job.preview = { img in DispatchQueue.main.async { MainActor.assumeIsolated { if v.value.stillText != nil { v.value.showStillPreview(img) } } } }
                }
                stillJob = job
                let (l0, p0) = line(0)
                vp.showStill(l0, fraction: p0, stop: "Stop")
                let fa = farm, tl = tally
                let started = Date()
                let out = await Self.run(job) { [weak vp] p in
                    let (txt, frac) = line(p.phase == .tracing ? p.fraction : 1)
                    vp?.showStill(txt, fraction: frac, stop: "Stop")
                    if let fa { vp?.showMachines([("This Mac", Double(tl.mac) / Double(N), "frame \(f + 1)", false)] + fa.rows(total: N)) }
                }
                stillJob = nil
                let o = try out.get()
                res.traceSeconds += o.traceSeconds
                if o.stopped || !o.saved { try? fm.removeItem(at: fu); break }
                macFrames += 1; macSeconds += Date().timeIntervalSince(started)
                farm?.setMacFrameSeconds(macSeconds / Double(macFrames))
                // gates (farmEagerTakeBack): let the other computer's copy of a taken-back frame arrive first, so both copies are in hand
                if Self.mutated("farmEagerTakeBack"), takenBack.contains(f), let farm {
                    let until = Date().addingTimeInterval(20)
                    while !farm.hasArrived(f), Date() < until, !movieCancel { try await Task.sleep(nanoseconds: 100_000_000) }
                }
                if tally.has(f) { try? fm.removeItem(at: fu); continue }    // another computer's copy of this frame landed first
                farm?.forget(frame: f)
                if let d = Self.scriptFrameDir { try? DeepPixels.writePNG8(Data(contentsOf: fu), frame: m.first + f, to: d.appendingPathComponent(String(format: "frame_%04d_mac.png", f))) }
                ready[f] = fu
                tally.land(f, remote: false)
                movieProgress = (tally.landed, N, t0)
            }
            try await drain()
            let done = nextWrite
            if done == 0 { throw MovieError("no frames rendered") }
            vp.showStill("\(m.hudPrefix)\(m.title) · writing \(url.lastPathComponent)…", fraction: 1, stop: nil)
            let e0 = Date()
            if sink != nil {
                if Self.mutated("movieFinishFails") { throw MovieError("the encoder failed while finishing (gate)") }
                let box = Unchecked(chunks), out = stage
                try await Self.encode { try box.value.finish(); try box.value.writeOut(to: out) }
                if !m.alpha, let r = m.recipe?() {
                    // the movie read mapped and rewritten off the main thread (a long film is hundreds of MB)
                    let at = stage
                    try await Self.encode { try MovieRecipe.inject(try Data(contentsOf: at, options: .alwaysMapped), payload: r).write(to: at, options: .atomic) }
                }
                // finished means a movie that opens with a video track that lasts
                if !toFolder {
                    let asset = AVURLAsset(url: stage)
                    let tracks = try await asset.loadTracks(withMediaType: .video), length = try await asset.load(.duration)
                    guard !tracks.isEmpty, length.seconds > 0 else { throw MovieError("the movie did not finish writing") }
                } else {
                    try movieFramesReadme(frames: done, width: m.W, height: m.H, fps: m.fps, samples: m.samples)
                        .write(to: stage.appendingPathComponent("README.txt"), atomically: true, encoding: .utf8)
                }
            }
            res.encodeSeconds += Date().timeIntervalSince(e0)
            if stage != url {
                written = run!.fromRecord ? run!.job.target : url
                if toFolder { written = Self.framesTarget(written) }
                if done < N, run!.fromRecord, run!.job.placedHolds(done) { try? fm.removeItem(at: stage) } else { try Self.swapIn(stage, at: written) }
                res.url = written
            }
            finished = true
        } catch {
            res.failure = "\(error)"
            sink?.cancel()
        }
        if !finished && stage != url { try? fm.removeItem(at: stage) }
        vp.showStillPreview(nil)
        try? fm.removeItem(at: frameDir)
        res.stopped = movieCancel || nextWrite < N
        filmEnd(run!, finished: finished, whole: finished && nextWrite >= N, at: written)
        stillJob = nil
        movieRecording = false
        vp.showStill(nil)
        vp.showMachines([])
        res.frames = nextWrite
        res.blurRefused = blurWhy
        res.seconds = Date().timeIntervalSince(t0)
        res.bytes = Self.byteCount(written)
        if !m.alpha && res.frames > 0 { res.bitrate = res.bytes * 8 * m.fps / res.frames }   // what the movie came to
        if let farm {
            if !Self.mutated("farmKeepsLinks") { farm.finish() }
            let s = Self.farmSummary(farm, macFrames: macFrames, macLanded: tally.mac, macSeconds: macSeconds, frames: N - resumed, seconds: res.seconds, otherSeconds: res.seconds - res.traceSeconds,
                                     givenBack: givenBack)
            res.farm = s; Self.lastFarm = s
        }
        if finished, resumed == 0, !res.stopped, res.farm?.shares.dropFirst().contains(where: { $0.frames > 0 }) != true {
            RenderClock.shared.learnFilm(RenderJob(W: m.W, H: m.H, spp: m.samples, frames: N, film: true), scene: clockScene, frames: nextWrite,
                                         traceSeconds: res.traceSeconds, movieSeconds: res.seconds)
        }
        return res
    }

    /// The movie encoder's queue: a frame's append (which waits while the encoder is busy) and the finish run here, so
    /// the window and Stop stay live.
    nonisolated static let encodeQueue = DispatchQueue(label: "rendre.movie.encode")

    nonisolated static func encode(_ work: @escaping @Sendable () throws -> Void) async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            encodeQueue.async { do { try work(); c.resume() } catch { c.resume(throwing: error) } }
        }
    }

    /// `stage` takes `url`'s place: a file's in one step; a folder (or a file where that can't be done) is moved aside first and removed only once the new one is in.
    nonisolated static func swapIn(_ stage: URL, at url: URL) throws {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { try fm.moveItem(at: stage, to: url); return }
        // a file is replaced in one step, so a kill here leaves nothing behind
        if !isDir.boolValue, !mutated("swapAside"), Darwin.rename(stage.path, url.path) == 0 { return }
        let aside = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent)-\(UUID().uuidString.prefix(8)).old")
        try fm.moveItem(at: url, to: aside)
        do { try fm.moveItem(at: stage, to: url) } catch { try? fm.moveItem(at: aside, to: url); throw error }
        try? fm.removeItem(at: aside)
    }

    /// A file's size, or every file's in a folder.
    static func byteCount(_ url: URL) -> Int {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return 0 }
        if !isDir.boolValue { return (try? fm.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0 }
        return (fm.enumerator(atPath: url.path)?.allObjects as? [String] ?? []).reduce(0) { s, n in
            s + ((try? fm.attributesOfItem(atPath: url.appendingPathComponent(n).path)[.size] as? Int) ?? 0)
        }
    }

    /// Bytes per pixel per frame of a transparent PNG frame (RT_ALPHA_BYTES_PER_PX, measured on the web's default
    /// scene) and of a ProRes 4444 frame: 1.29× the PNG frames it was made from.
    static let pngBytesPerPixel = 0.22, proResBytesPerPixel = 0.28

    /// _rtMovieOutLabel for a transparent output: the wrapper and a size estimate.
    static func alphaOutLabel(_ f: TurntableSettings.AlphaFormat, _ W: Int, _ H: Int, _ N: Int) -> String {
        let est = Double(W * H * N) * (f == .mov ? proResBytesPerPixel : pngBytesPerPixel)
        let size = est >= 1e9 ? String(format: "%.1f GB", est / 1e9) : est >= 1e6 ? "\(Int(est / 1e6)) MB" : "\(Int(est / 1e3)) KB"
        return (f == .mov ? ".mov · transparent" : "PNG frames · transparent") + " · ~\(size)"
    }

    static func megabytes(_ b: Int) -> String { b < 1_000_000 ? "\(b / 1000) KB" : String(format: "%.1f MB", Double(b) / 1e6) }

    // MARK: Film card

    @objc func openFilmMenu(_ sender: Any?) { openFilm() }

    func openFilm(note: String? = nil) {
        guard let vp = viewport, vp.renderer != nil, stillJob == nil else { return }
        if shotSession != nil { closeShots() }
        if turntableCard != nil { closeTurntable() }
        if animRenderCard != nil { closeAnimRender() }
        if motionCard != nil { closeMotion() }
        if motionsCard != nil { closeMotions() }
        if let note { filmNote = note }
        if filmCard == nil {
            let card = FilmCard(document: self)
            filmCard = card
            vp.showCard(card)
        }
        vp.safeAspect = docAspect
        filmCard?.sync()
    }

    /// Closing while a render or preview runs stops it and keeps the card; closing idle leaves the shot-bake flow.
    func closeFilm() {
        if movieRecording || filmPreviewing { movieCancel = true; stillJob?.cancel(); return }
        filmCard = nil
        viewport?.showCard(nil)
        viewport?.safeAspect = stillSettings.aspect
    }

    func setFilm(_ f: FilmSettings) {
        guard !movieRecording, !animPlaying else { return }
        if abs(f.aspect - film.aspect) > 1e-9 { setRenderAspect(f.aspect) }
        film = f
        viewport?.safeAspect = docAspect
        updateChangeCount(.changeDone)
        filmChanged()
    }

    /// Every view of the keys: the card, the stage's key count, Shots' key count.
    func filmChanged() {
        if filmCur >= filmKeys.count { filmCur = filmKeys.count - 1 }
        animOnKeys()
        filmCard?.sync()
        animRenderCard?.sync()
        turntableCard?.sync()
        shotsCard?.sync()
    }

    // MARK: keys

    /// rtFilmKeyCapture: the look on the stage becomes the last key, eased by default; navigation lands on it.
    func captureFilmKey() {
        guard !movieRecording, !animPlaying, animRun == nil, let snap = currentSnapshot() else { return }
        var raw = filmKeys.first?.raw ?? JSONObject()
        raw["_on"] = .bool(true)
        filmKeys.append(FilmKey(look: snap, ease: .ease, raw: raw))
        film.loop = false
        filmCur = filmKeys.count - 1
        if filmKeys.count >= 2 { filmKeysActive = true }
        updateChangeCount(.changeDone)
        filmChanged()
        viewport?.flash("◆ film key \(filmKeys.count)" + (anim.cam != .film ? " — its lights and materials play with Lighting; pick Film keys in ANIMATION for its camera." : " — move the camera, relight, swap a material, then capture another."), seconds: 5)
    }

    /// ANIMATION › ◆ Key: the same capture as the Film card's ◆ Capture; a held preview or a running render says why it waits.
    func animCaptureKey() {
        if Self.mutated("keyDead") { return }
        guard !movieRecording, !animPlaying, animRun == nil else { viewport?.flash("◆ Key waits: stop the preview first.", seconds: 3); return }
        captureFilmKey()
    }

    func clearFilmKeys() {
        guard !filmKeys.isEmpty, !movieRecording, !animPlaying else { return }
        filmKeys = []; filmKeysActive = false; filmCur = -1
        film.loop = false
        updateChangeCount(.changeDone)
        filmChanged()
        viewport?.flash("All keyframes cleared.", seconds: 3)
    }

    /// rtFilmDeleteCurrentKey: the key the nav shows (the last when none), then the nav lands on its neighbor.
    func deleteFilmKey(at i: Int? = nil) {
        guard !filmKeys.isEmpty, !movieRecording, !animPlaying else { return }
        let idx = i ?? (filmCur < 0 ? filmKeys.count - 1 : filmCur)
        guard idx >= 0, idx < filmKeys.count else { return }
        filmKeys.remove(at: idx)
        film.loop = false
        filmCur = filmKeys.isEmpty ? -1 : min(idx, filmKeys.count - 1)
        if filmKeys.count < 2 { filmKeysActive = false }
        updateChangeCount(.changeDone)
        if filmCur >= 0 { jumpFilmKey(filmCur) } else { filmChanged() }
        viewport?.flash("Key deleted — \(filmKeys.count) remaining.", seconds: 2.5)
    }

    /// rtFilmKeyJump + rtFilmApplyKeySnapshot: the stage shows exactly what that key captured.
    func jumpFilmKey(_ i: Int) {
        guard !filmKeys.isEmpty, !movieRecording, !animPlaying else { return }
        let idx = max(0, min(filmKeys.count - 1, i))
        filmCur = idx
        let look = filmKeys[idx].look
        Task {
            await applySnapshot(look)
            settled = viewport?.camera
        }
        filmChanged()
    }

    func stepFilmKey(_ d: Int) {
        guard !filmKeys.isEmpty else { return }
        jumpFilmKey((filmCur < 0 ? filmKeys.count - 1 : filmCur) + d)
    }

    /// rtFilmKeyReorder: a key's place in the list is its time.
    func reorderFilmKey(_ from: Int, _ to: Int) {
        let n = filmKeys.count
        guard from != to, from >= 0, to >= 0, from < n, to < n, !movieRecording, !animPlaying else { return }
        let k = filmKeys.remove(at: from)
        film.loop = false
        filmKeys.insert(k, at: to)
        if filmCur == from { filmCur = to } else if from < filmCur && to >= filmCur { filmCur -= 1 } else if from > filmCur && to <= filmCur { filmCur += 1 }
        updateChangeCount(.changeDone)
        filmChanged()
        viewport?.flash("Key reordered.", seconds: 1.6)
    }

    /// rtFilmSegCycleEase: segment i (key i to key i+1) takes the next ease.
    func cycleFilmEase(_ i: Int) {
        guard i >= 0, i < filmKeys.count - 1, !movieRecording, !animPlaying else { return }
        filmKeys[i].ease = filmKeys[i].ease.next
        updateChangeCount(.changeDone)
        filmChanged()
    }

    /// The look at p on the timeline (rtFilmStep).
    func filmLook(_ keys: [FilmKey], at p: Double) -> BatchSnapshot? {
        let keys = Self.mutated("filmEaseLinear") ? keys.map { var k = $0; k.ease = .linear; return k } : keys
        return FilmTrack.look(keys, at: p, floorY: groundY + OrbitCamera.floorEps)
    }

    /// The look at p; with no keys the camera and the room hold as they stand (a clip alone moves).
    func filmLookHolding(_ keys: [FilmKey], at p: Double, hold: BatchSnapshot) -> BatchSnapshot? {
        keys.isEmpty ? hold : filmLook(keys, at: p)
    }

    // MARK: preview

    /// ▶ Preview (menu, card): the animation's clock plays, every type that is on.
    func toggleFilmPreview() { animTogglePlay() }

    /// A script run's answers to the animation's save panels.
    nonisolated(unsafe) static var scriptFilmURL: URL?
    nonisolated(unsafe) static var scriptFilmInfoURL: URL?

    func filmOutcomeLine(_ o: MovieOutcome) -> String {
        if let e = o.failure { return "video render failed: \(e)" }
        let what = o.output == "alpha-mov" ? "TRANSPARENT ProRes 4444 movie" : o.output == "png-sequence" ? "transparent PNG frames" : "H.264"
        // a clip whose file was not found stood still through the film
        let missing = Self.mutated("filmClipSilent") ? nil : clipsMissing.values.sorted().first
        return "\(o.stopped ? "stopped" : "done") — \(o.frames) frames → \(o.url.lastPathComponent) (\(Self.megabytes(o.bytes)) · \(what))" + (missing.map { " · \($0) wasn’t found, its part stood still" } ?? "") + (o.farm.map { " · " + $0.line } ?? "") + (o.blurRefused.map { " · no motion blur: " + $0 } ?? "")
    }

    /// The render info (rtFilmRenderVideo's meta): what was rendered, at what settings, in which studio.
    func renderInfo(_ o: MovieOutcome, settings f: FilmSettings, keyCount: Int, animation a: AnimSettings? = nil) -> [String: Any] {
        var animationInfo = ((try? JSONSerialization.jsonObject(with: JSONCodec.serialize(.object((a ?? anim).json)))) as? [String: Any]) ?? [:]
        animationInfo["summary"] = animSummary
        let info = Bundle.main.infoDictionary ?? [:]
        let ver = (info["CFBundleShortVersionString"] as? String).map { "Rendre for Mac " + $0 } ?? "Rendre for Mac (development build)"
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let e = env
        var envInfo = envProvenance(e.slug)
        envInfo["rotation"] = e.rot; envInfo["intensity"] = e.intensity; envInfo["height"] = e.height; envInfo["visible"] = e.visible
        let tris = viewport?.renderer?.scene.triangleCount ?? 0
        let iso = ISO8601DateFormatter(); iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return [
            "rendreVersion": ver, "video": o.url.lastPathComponent, "cancelled": o.stopped,
            "output": o.output, "transparentBackground": o.output != "video",
            "shadowCatcher": NSNull(),
            "framesRendered": o.frames, "framesPlanned": o.planned, "fps": f.fps, "spp": f.samples, "durationRequestedSec": f.duration,
            "width": f.size.w, "height": f.size.h, "aspect": f.aspect,
            "codec": o.codec, "bitrateBps": o.bitrate.map { $0 as Any } ?? NSNull(),
            "keyframeCount": keyCount, "environment": envInfo,
            "animation": animationInfo,
            "exposure": lookExposure.map { $0 as Any } ?? NSNull(), "bounces": lookBounces.map { $0 as Any } ?? NSNull(),
            "sceneTriCount": tris, "partCount": partNames.count,
            "renderElapsedSec": (o.seconds * 10).rounded() / 10,
            "userAgent": "\(ver) · macOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion)",
            "timestamp": iso.string(from: Date()),
        ]
    }

    /// rtEnvProvenance: the studio's name, where its image lives and its license.
    func envProvenance(_ slug: String) -> [String: Any] {
        let u = AppPaths.shared.appendingPathComponent("environments.json")
        let o = (try? Data(contentsOf: u)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        let entry = (o["environments"] as? [[String: Any]] ?? []).first { $0["slug"] as? String == slug }
        guard let entry else {
            return ["slug": slug, "name": "(user-supplied image)", "url": NSNull(),
                    "license": "user-supplied — its license is the user’s to know; Rendre never redistributes it"]
        }
        let name = entry["name"] as? String ?? slug
        let cc0 = ((o["provenance"] as? [String: Any])?["cc0"] as? [String: Any])?["entries"] as? [[String: Any]] ?? []
        if let c = cc0.first(where: { $0["slug"] as? String == slug }), let ph = c["polyhaven_id"] as? String {
            return ["slug": slug, "name": name, "url": "https://renato.design/rendre-app/env/\(slug).hdr", "license": "CC0 1.0 (Poly Haven) — https://polyhaven.com/a/\(ph)"]
        }
        return ["slug": slug, "name": name, "url": slug == "studio" ? NSNull() : "https://renato.design/rendre-app/env/\(slug).hdr" as Any,
                "license": "original procedural work by Phil Renato, used here in Rendre — attribution appreciated, not required"]
    }

    /// ↓ Save render info (.json): the last film's info, named after it.
    func saveFilmInfo() {
        guard let info = filmInfo, let w = windowControllers.first?.window,
              let data = try? JSONSerialization.data(withJSONObject: info.json, options: [.prettyPrinted, .sortedKeys]) else { return }
        if let u = Self.scriptFilmInfoURL { try? data.write(to: u); return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = info.name
        panel.allowedContentTypes = [.json]
        panel.beginSheetModal(for: w) { resp in
            guard resp == .OK, let url = panel.url else { return }
            do { try data.write(to: url) } catch { MainActor.assumeIsolated { _ = NSAlert(error: error).runModal() } }
        }
    }

    // MARK: motion blur

    /// What this window's scene holds that a blurred film can't draw yet, in words; nil when it can.
    func motionBlurBlocker() -> String? {
        guard let r = viewport?.renderer, !Self.mutated("blurNoBlocker") else { return nil }
        if r.photoShown { return "not with a photo behind the model" }
        if r.scene.accumBlocks != 1 || r.scene.filiLines != nil { return "not with Filigrana lines or opacity" }
        return nil
    }

    /// Moments per frame at `samples`. Moving meshes keep a copy per moment, so a heavy scene gets fewer (the copies
    /// within a quarter of what the GPU may hold).
    func motionBlurMoments(_ samples: Int) -> Int {
        var m = MotionBlur.count(samples: samples)
        let moves = !rigs.isEmpty || anim.tracks?.movesParts == true || ex.solved != nil
        if moves, let r = viewport?.renderer {
            let each = max(1, r.scene.triangleCount) * 250
            let room = Double(r.k.ctx.device.recommendedMaxWorkingSetSize) * 0.25
            m = max(1, min(m, Int(room / Double(each))))
        }
        return m
    }

    // MARK: recipe in movies

    /// rtBuildMovieRecipe: the scene as Save writes it (its keys taken out) under `base.rendre`, the film's settings,
    /// and lean keys (camera, studio, exposure, bounces, depth of field, each part's look). Over ~3 MB of base64 the
    /// imported geometry is left out (`_geomStripped`). Built as the web builds it: after the last frame, before the
    /// room is put back.
    func movieRecipe(keys: [FilmKey], film f: FilmSettings) -> Data? {
        guard let data = try? data(ofType: DocumentTypes.rendre), case .object(let root)? = try? JSONCodec.parse(data) else { return nil }
        var scene = root["rendre"]?.object ?? root
        scene["keys"] = nil; scene["keysActive"] = nil
        var base = keys.first?.raw ?? JSONObject()
        base["_on"] = nil
        if base["forms"] == nil { base["forms"] = .array([]) }
        if base["v"] == nil { base["v"] = .num(1) }
        base["rendre"] = .object(scene)
        var film = f.record
        film["interpolateParts"] = .bool(true)
        let lean: [JSON] = keys.map { k in
            var r = rendreSnapRecord(k.look)
            r["cam"] = r["cam"].flatMap { c -> JSON? in guard case .object(var o) = c else { return c }; o["cw"] = nil; o["ch"] = nil; return .object(o) }
            var o = JSONObject(); o["easeMode"] = .string(k.ease.rawValue); o["rendre"] = .object(r)
            return .object(o)
        }
        let ver = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String).map { "Rendre for Mac " + $0 } ?? "Rendre for Mac"
        let df = DateFormatter(); df.dateFormat = "yyyy-MM-dd"; df.locale = Locale(identifier: "en_US_POSIX")
        var p = JSONObject()
        p["app"] = .string("Rendre"); p["ver"] = .string(ver); p["when"] = .string(df.string(from: Date()))
        p["type"] = .string("rendre-film-recipe"); p["schemaVer"] = .num(1)
        if case .object(let sc)? = base["rendre"] { base["rendre"] = .object(ExactRecord.dropped(sc)) }   // the mesh rides; the exact record is the .rendre's
        p["base"] = .object(base); p["film"] = .object(film); p["keys"] = .array(lean); p["geomAnimatedStripped"] = .bool(false)
        guard var gz = try? MovieRecipe.gzip(JSONCodec.serialize(.object(p))) else { return nil }
        if gz.count * 4 / 3 > 3_000_000, case .object(var b)? = p["base"], case .object(var sc)? = b["rendre"], case .array(let parts)? = sc["parts"] {
            sc["parts"] = .array(parts.map { j in
                guard case .object(var o) = j, o["src"]?.string == "import" else { return j }
                o["pos"] = .string(""); o["nrm"] = .string(""); RigRecord.drop(&o); return .object(o)
            })
            b["rendre"] = .object(sc); p["base"] = .object(b); p["_geomStripped"] = .bool(true)
            gz = (try? MovieRecipe.gzip(JSONCodec.serialize(.object(p)))) ?? gz
        }
        return gz
    }

    // MARK: file

    /// A key's file record (_rtFilmKeysForFile): its other fields, the look as rtFilmSnap writes it (no geometry:
    /// this edition never moves a mesh), its ease. A key made here carries `forms` and `v`, which the web's
    /// keyframe code reads on every key.
    func filmKeyRecord(_ k: FilmKey) -> JSONObject {
        var o = k.raw
        if o["forms"] == nil { o["forms"] = .array([]) }
        if o["v"] == nil { o["v"] = .num(1) }
        if o["_on"] == nil { o["_on"] = .bool(true) }
        o["rendre"] = .object(rendreSnapRecord(k.look))
        o["easeMode"] = .string(k.ease.rawValue)
        return o
    }

    func filmKey(fromRecord o: JSONObject) -> FilmKey? {
        guard let look = snapshot(fromRecord: o["rendre"]?.object) else { return nil }
        var raw = o
        raw["rendre"] = nil; raw["easeMode"] = nil; raw["_msig"] = nil
        return FilmKey(look: look, ease: FilmEase(rawValue: o["easeMode"]?.string ?? "ease") ?? .ease, raw: raw)
    }

    /// kfLoad + _rtFilmApply on a scene load: always resets, so a scene without keys inherits none.
    func adoptFilm(keys: [JSON], active: Bool, film f: JSONObject?, anim a: JSONObject? = nil, frame: JSONObject? = nil) {
        filmKeys = keys.compactMap { $0.object.flatMap(filmKey(fromRecord:)) }
        filmKeysActive = active && filmKeys.count >= 2
        filmCur = -1
        film = FilmSettings()
        if let f { film.apply(f) }
        // the last file's own shape leaves with it, unless another was chosen since
        if let k = fileFrame {
            if stillSettings.aspect == k.asked.aspect { stillSettings.setAspect(k.own.aspect) }
            if stillSettings.longEdge == k.asked.long { stillSettings.setLongEdge(k.own.long) }
            fileFrame = nil
        }
        // one aspect: a file written with it carries it under both keys; an older file's film aspect is dropped for the still's
        // a scene with a photo names the photo's shape and size in its frame
        if let a = f?["stillAspect"]?.double, a > 0, abs(a - (f?["aspect"]?.double ?? a)) < 1e-9, photo == nil || frame == nil { stillSettings.aspect = a }
        // a file made by another of our apps names its own picture shape: this window's, never the one new windows start from
        else if let a = frame?["aspect"]?.double, a > 0.05, a < 20 {
            let v = frame?["long"]?.double ?? 0, long = v >= 1 ? Int(min(max(v, 64), 8192)) : 2000
            fileFrame = ((a, long), (stillSettings.aspect, stillSettings.longEdge))
            stillSettings.setAspect(a)
            stillSettings.setLongEdge(long)
        }
        if !Self.mutated("aspectKeepFilm") { film.aspect = stillSettings.aspect }
        viewport?.safeAspect = docAspect
        filmInfo = nil; filmNote = ""
        animStop()
        animLoad(a)
        filmChanged()
    }

    func writeFilm(into doc: RendreDocument) {
        doc.keys = filmKeys.isEmpty ? nil : .array(filmKeys.map { .object(filmKeyRecord($0)) })
        doc.scene["keysActive"] = filmKeys.isEmpty ? nil : .bool(filmKeysActive)
        var rec = film.record
        rec["aspect"] = .num(stillSettings.aspect); rec["stillAspect"] = .num(stillSettings.aspect)
        doc.film = RendreFilm(raw: rec)
        // the film record carries the shape from here on; a kept look.frame would undo a later choice when the file reopens
        if doc.look?["frame"] != nil { doc.look?["frame"] = nil }
        doc.scene["anim"] = .object(animRecord)
    }
}

/// Which frames of a movie have landed (rendered here or returned by another computer), and when, for the progress line and its estimate.
final class FarmTally: @unchecked Sendable {
    private let lock = NSLock()
    private var done = Set<Int>()
    private var times: [Date] = []
    private var macCount = 0
    private let start = Date()
    var landed: Int { lock.lock(); defer { lock.unlock() }; return done.count }
    var mac: Int { lock.lock(); defer { lock.unlock() }; return macCount }
    func has(_ f: Int) -> Bool { lock.lock(); defer { lock.unlock() }; return done.contains(f) }
    func sent(_ f: Int) {}
    /// A frame an earlier run finished: landed, but not part of this run's pace.
    func seed(_ f: Int) { lock.lock(); defer { lock.unlock() }; done.insert(f) }
    func land(_ f: Int, remote: Bool) {
        lock.lock(); defer { lock.unlock() }
        guard done.insert(f).inserted else { return }
        times.append(Date())
        if !remote { macCount += 1 }
    }
    /// Seconds left from the pace of the last few landings of both computers together; nil before three have landed.
    func eta(landed: Int, of n: Int) -> Double? {
        lock.lock(); defer { lock.unlock() }
        guard times.count >= 3 else { return nil }
        let k = min(times.count, 8)
        let from = times.count > k ? times[times.count - k - 1] : start
        let per = Date().timeIntervalSince(from) / Double(k)
        return per * Double(max(0, n - landed))
    }
}
