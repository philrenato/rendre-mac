import Foundation
import RendreSuperimpute

/// Superimpute's coordinator for one still: this Mac traces from a shared pool of sample indices and each other computer draws
/// chunks sized to about two seconds of its own measured rate; their raw rows are added before each band's guides (StillJob.split).
/// Every computer's state is kept for the progress rows and the end line; nothing falls back silently.
final class SuperimputeRun: @unchecked Sendable {
    enum State: Equatable { case connecting, sending, preparing, tracing, done, failed(String), unused(String) }

    /// One other computer in this still.
    final class Remote: @unchecked Sendable {
        let computer: Computer
        var link: Link?
        var state = State.connecting
        var hello: [String: Any] = [:]
        var granted: [Int: Int] = [:]
        var progress: [Int: Int] = [:]
        var rows: [Int: RawBand] = [:]
        var closed = Set<Int>()
        var chunk = 2
        var rateAt: (t: Date, band: Int, samples: Int)?
        var traced = 0
        var bytesIn = 0, bytesUp = 0
        var words: [UInt32] = []
        var wordsOff: [Int] = []
        /// The handshake's outcome: nil until the worker answered the job.
        var agreed: Bool?
        /// Uploads sent and not yet answered "stored".
        var uploading = 0
        /// The job as sent to this computer (with zstd when its hello offers it).
        var job: [String: Any]?
        var started = Date(), finished: Date?
        /// When it last showed work (ready, progress or rows): a worker that answers but holds chunks and traces nothing is stalled.
        var lastWork = Date()
        init(_ c: Computer) { computer = c }
        var name: String { computer.name }
    }

    let pool: SamplePool
    let samples: Int, bands: Int, width: Int
    let layout: StillLayout
    let words: [UInt32], lights: Int, blocks: Int
    private(set) var remotes: [Remote] = []
    let lock = NSLock()
    let started = Date()
    var localSamples = 0, localSeconds = 0.0
    private var localAt: Date?
    private var localChunk = 2
    private var cancelled = false
    /// Called (off the main thread) whenever a computer's state or progress changes.
    var onChange: (() -> Void)?

    /// Words that may differ between two machines' sample-0 blocks: u.frame, u.spp, u.rowOff, and the band words each edition sets
    /// on its own (the Mac's off-axis cut, Windows' band slot).
    static let perMachineWords: Set<Int> = UniformWords.perMachine
    /// Gates only: a fault the worker is asked to pretend right after its hello ("busy", "battery"), and a release this Mac claims.
    nonisolated(unsafe) static var testPretend: String?
    nonisolated(unsafe) static var testRelease: String?

    init(computers: [Computer], samples S: Int, width: Int, height H: Int, handshake hs: (layout: StillLayout, words: [UInt32], lights: Int, blocks: Int),
         bundle: Data, geometry: Data? = nil, job: [String: Any], identity: String?) {
        Self.traceStart = Date()
        samples = S; self.width = width; layout = hs.layout; words = hs.words; lights = hs.lights; blocks = hs.blocks
        bands = (H + hs.layout.rows - 1) / max(1, hs.layout.rows)
        pool = SamplePool(samples: S, bands: bands)
        let hash = Superimpute.sha256(bundle)
        var files = [hash: bundle]
        var job = job
        if let geometry { let h = Superimpute.sha256(geometry); files[h] = geometry; job["geom"] = h }
        job["t"] = "job"; job["doc"] = hash; job["S"] = S; job["frameBase"] = Superimpute.frameBase
        job["layout"] = ["rows": hs.layout.rows, "apron": hs.layout.apron]
        for c in computers {
            let r = Remote(c)
            remotes.append(r)
            if hs.blocks != 1 { r.state = .unused("this scene's Filigrana opacity traces two accumulations, which only this Mac does"); continue }
            do {
                // gates only: "loopback" runs the worker program named by RENDRE_SI_LOOPBACK_WORKER on this Mac over pipes, no SSH: a
                // test of the protocol and the fault paths, never a substitute for a real computer
                let loop = c.address == "loopback" ? AppPaths.env("RENDRE_SI_LOOPBACK_WORKER") : nil
                let link = try loop.map { try Link(c, executable: $0, arguments: ["superimpute-worker", "--proto", "\(Superimpute.proto)"]) }
                    ?? Link(c, identity: identity)
                r.link = link
                link.onFrame = { [weak self, weak r] f in guard let self, let r else { return }; self.handle(r, f, files: files, job: job) }
                link.onEnd = { [weak self, weak r] why in guard let self, let r else { return }; self.ended(r, why) }
            } catch { r.state = .failed("\(error)") }
        }
        // a computer that says nothing for 20 s has stalled: it is let go and its chunks come back
        Thread.detachNewThread { [weak self] in
            while let self, !self.isOver {
                for r in self.remotes where self.active(r) {
                    if let l = r.link, l.secondsSinceFrame > Superimpute.stallSeconds { l.close("it stopped answering for \(Int(Superimpute.stallSeconds)) s") }
                    // its "alive" keeps coming while its tracer is wedged: chunks held and no work shown is a stall too
                    self.lock.lock(); let tracing = r.state == .tracing, idle = Date().timeIntervalSince(r.lastWork); self.lock.unlock()
                    if tracing, idle > Self.workStallSeconds, self.pool.leasedTotal(r.name) > 0 {
                        self.fail(r, "it traced nothing for \(Int(Self.workStallSeconds)) s")
                    }
                }
                Thread.sleep(forTimeInterval: 1)
            }
        }
    }

    /// How long a computer may hold chunks without showing progress before it is let go (its first chunk includes warming up).
    static let workStallSeconds = 60.0

    private var isOver: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
    private func active(_ r: Remote) -> Bool { lock.lock(); defer { lock.unlock() }; switch r.state { case .done, .failed, .unused: return false; default: return true } }

    private func set(_ r: Remote, _ s: State) { lock.lock(); r.state = s; lock.unlock(); onChange?() }

    private func fail(_ r: Remote, _ why: String) {
        lock.lock()
        let wasOver: Bool = { if case .done = r.state { return true }; if case .failed = r.state { return true }; return false }()
        if !wasOver { r.state = .failed(why); r.finished = Date() }
        // nothing it sends from now on counts: its chunks go back to the pool and are traced here
        r.granted = [:]
        lock.unlock()
        pool.release(r.name)
        r.link?.close(why)
        onChange?()
    }

    private func ended(_ r: Remote, _ why: String) {
        lock.lock(); let st = r.state; lock.unlock()
        if case .done = st { return }
        if case .unused = st { return }
        fail(r, why)
    }

    private func handle(_ r: Remote, _ f: Frame, files: [String: Data], job: [String: Any]) {
        let m = f.message
        Self.trace(r, "<- \(f.type) \(Self.brief(m))")
        // a computer that is done, failed or unused is heard no more (rows already in the pipe would double samples traced here)
        guard active(r) else { return }
        lock.lock(); r.bytesIn += { if case .binary(_, let d) = f { return d.count }; return 0 }(); lock.unlock()
        switch f.type {
        case "hello":
            r.hello = m
            let release = Self.testRelease ?? (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "").replacingOccurrences(of: "r", with: "")
            if m["proto"] as? Int != Superimpute.proto { return fail(r, "it speaks Superimpute \(m["proto"] ?? "?"), this Mac \(Superimpute.proto)") }
            guard let theirs = m["r"] as? String, !theirs.isEmpty else { return fail(r, "it doesn't say which Rendre it runs") }
            if !release.isEmpty, theirs != release { return fail(r, "it runs Rendre r\(theirs), this Mac r\(release)") }
            if let busy = m["busy"] as? String { return fail(r, busy) }
            if (job["camera"] as? [String: Any])?["shift"] != nil, !(m["caps"] as? [String] ?? []).contains("shift") {
                return fail(r, "its Rendre can't \(Superimpute.capWords["shift"]!) yet")
            }
            if job["moved"] != nil, !(m["caps"] as? [String] ?? []).contains("moved") { return fail(r, "its Rendre can't \(Superimpute.capWords["moved"]!) yet") }
            if job["geom"] != nil, !(m["caps"] as? [String] ?? []).contains("geom") { return fail(r, "its Rendre can't \(Superimpute.capWords["geom"]!) yet") }
            set(r, .sending)
            if let p = Self.testPretend { r.link?.send(["t": "test", "pretend": p]) }
            r.link?.send(["t": "have", "files": files.map { ["hash": $0.key, "bytes": $0.value.count] as [String: Any] }])
        case "missing":
            let hashes = m["hashes"] as? [String] ?? []
            var job = job
            job["zstd"] = (r.hello["caps"] as? [String] ?? []).contains("zstd")
            r.job = job
            let send = hashes.filter { files[$0] != nil }
            lock.lock(); r.uploading = send.count; lock.unlock()
            if hashes.isEmpty { r.link?.send(job) } else {
                for h in send { let d = files[h]!; lock.lock(); r.bytesUp += d.count; lock.unlock(); r.link?.send(["t": "upload", "hash": h], payload: d) }
            }
        case "stored":
            lock.lock(); r.uploading -= 1; let more = r.uploading > 0; lock.unlock()
            if more { return }
            set(r, .preparing)
            r.link?.send(r.job ?? job)
        case "refuse":
            lock.lock(); if r.state == .preparing { r.agreed = false }; lock.unlock()
            fail(r, m["why"] as? String ?? "it refused")
        case "ready":
            let theirs = (m["words"] as? [Any] ?? []).compactMap { ($0 as? NSNumber)?.uint32Value }
            r.words = theirs
            let off = Self.mismatched(words, theirs)
            r.wordsOff = off
            lock.lock(); r.agreed = off.isEmpty; lock.unlock()
            if !off.isEmpty {
                let older = theirs.count < words.count && off.contains { $0 >= theirs.count }
                return fail(r, "it would render another picture: uniform words \(off.prefix(8).map(String.init).joined(separator: ", ")) differ"
                            + (older ? " (its Rendre is older: it traces 8 lights at most)" : ""))
            }
            if (m["lights"] as? Int) != lights { return fail(r, "it would trace \(m["lights"] ?? "?") light layers, this Mac \(lights)") }
            if let theirBands = m["bands"] as? Int, theirBands != bands { return fail(r, "it would trace \(theirBands) bands, this Mac \(bands)") }
            lock.lock(); r.lastWork = Date(); lock.unlock()
            set(r, .tracing)
        case "claim":
            // a claim says its queue ran dry: everything granted in the band is traced. Its last "progress" is up to a second old
            // (and none comes while it waits), so counting queued chunks from that would find chunks still waiting and grant nothing
            guard let b = m["band"] as? Int else { return }
            let leased = pool.leasedCount(r.name, band: b)
            lock.lock()
            let now = Date()
            r.progress[b] = max(r.progress[b] ?? 0, leased)
            r.lastWork = now
            if let a = r.rateAt, a.band == b, leased > a.samples, now.timeIntervalSince(a.t) > 0.3 {
                let rate = Double(leased - a.samples) / now.timeIntervalSince(a.t)
                r.chunk = max(1, min(256, Int((rate * 2).rounded())))
                r.rateAt = (now, b, leased)
            } else if r.rateAt?.band != b { r.rateAt = (now, b, leased) }
            lock.unlock()
            topUp(r, band: b)
        case "progress":
            guard let b = m["band"] as? Int, let s = m["samples"] as? Int else { return }
            lock.lock()
            r.progress[b] = s
            let now = Date()
            r.lastWork = now
            if let a = r.rateAt, a.band == b, s > a.samples, now.timeIntervalSince(a.t) > 0.5 {
                let rate = Double(s - a.samples) / now.timeIntervalSince(a.t)
                r.chunk = max(1, min(256, Int((rate * 2).rounded())))
                r.rateAt = (now, b, s)
            } else if r.rateAt?.band != b { r.rateAt = (now, b, s) }
            lock.unlock()
            topUp(r, band: b)
            onChange?()
        case "rows":
            guard case .binary(_, let data) = f else { return }
            do {
                let band = try Frame.rows(m, data, width: width)
                lock.lock(); let g = r.granted[band.band] ?? 0, again = r.rows[band.band] != nil; lock.unlock()
                guard band.band < bands, !again else { return fail(r, "it sent band \(band.band + 1) \(again ? "twice" : "of \(bands)")") }
                guard band.samples == g else { return fail(r, "its rows for band \(band.band + 1) hold \(band.samples) samples; it was granted \(g)") }
                lock.lock(); r.rows[band.band] = band; r.traced += band.samples; r.lastWork = Date(); lock.unlock()
                pool.complete(r.name, band: band.band)
                onChange?()
            } catch { fail(r, "\(error)") }
        case "done":
            lock.lock(); r.state = .done; r.finished = Date(); lock.unlock()
            // anything still leased to it (granted after its last rows) comes back to this Mac
            pool.release(r.name)
            r.link?.close("done")
            onChange?()
        case "bye":
            fail(r, m["why"] as? String ?? "it stopped")
        default: break
        }
    }

    /// RENDRE_SI_TRACE=<file>: every frame to or from another computer, with seconds since the still began (to find where a worker's
    /// time goes). Off unless asked for.
    nonisolated(unsafe) static var traceStart = Date()
    static func trace(_ r: Remote, _ line: String) {
        guard let path = AppPaths.env("RENDRE_SI_TRACE") else { return }
        let l = String(format: "%7.2f %@ %@\n", Date().timeIntervalSince(traceStart), r.name, line)
        if let h = FileHandle(forWritingAtPath: path) { h.seekToEndOfFile(); h.write(Data(l.utf8)); try? h.close() }
        else { try? Data(l.utf8).write(to: URL(fileURLWithPath: path)) }
    }
    static func brief(_ m: [String: Any]) -> String {
        m.filter { !["words", "lights"].contains($0.key) }.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: " ").prefix(200).description
    }

    /// Words that differ beyond the last bits of a float (two compilers' camera bases differ there), the per-machine words aside.
    static func mismatched(_ a: [UInt32], _ b: [UInt32]) -> [Int] { UniformWords.mismatched(a, b) }

    /// Keeps about two chunks of `band` queued on `r`; closes the band once the pool has nothing left in it.
    private func topUp(_ r: Remote, band b: Int) {
        lock.lock()
        guard case .tracing = r.state, !r.closed.contains(b), r.rows[b] == nil else { lock.unlock(); return }
        let chunk = r.chunk
        let queued = pool.leasedCount(r.name, band: b) - (r.progress[b] ?? 0)
        lock.unlock()
        var have = queued
        while have < 2 * chunk, let got = pool.take(r.name, band: b, count: chunk, local: false) {
            lock.lock(); r.granted[b, default: 0] += got.count; lock.unlock()
            Self.trace(r, "-> grant band=\(b) \(got.lowerBound)..<\(got.upperBound)")
            r.link?.send(["t": "grant", "band": b, "ranges": [[got.lowerBound, got.upperBound]]])
            have += got.count
        }
        if pool.freeCount(band: b) == 0 {
            lock.lock(); let first = r.closed.insert(b).inserted; lock.unlock()
            if first { r.link?.send(["t": "close", "band": b]) }
        }
    }

    /// This Mac's sample source: chunks of about two seconds of its own rate, index 0 first in each band; when the pool is empty it
    /// waits while another computer still holds chunks of the band (if that computer goes away, they come back here).
    final class Local: StillSampleSource {
        weak var run: SuperimputeRun?
        init(_ r: SuperimputeRun) { run = r }
        /// Stop: the run ends, so a wait on another computer's chunks returns at once.
        func cancel() { run?.finish() }
        func next(band b: Int) -> Range<Int>? {
            guard let run else { return nil }
            let now = Date()
            if let at = run.localAt, let last = run.lastLocal {
                let dt = now.timeIntervalSince(at)
                if dt > 0.05 { run.localChunk = max(1, min(256, Int((Double(last) / dt * 2).rounded()))) }
                run.localSeconds += dt
            }
            while true {
                if run.isOver { return nil }
                if let r = run.pool.take("local", band: b, count: run.localChunk, local: true) {
                    run.localAt = Date(); run.lastLocal = r.count; run.localSamples += r.count
                    for x in run.remotes { run.topUp(x, band: b) }
                    return r
                }
                run.localAt = nil
                for x in run.remotes { run.topUp(x, band: b) }
                if run.pool.outstanding(band: b, except: "local") == 0 { return nil }
                run.pool.wait(0.25)
            }
        }
    }
    private var lastLocal: Int?

    lazy var local = Local(self)

    /// The split StillJob traces with.
    func split() -> StillSplit { StillSplit(layout: layout, samples: local, sink: nil, external: self) }

    /// Stops every link; the still's own Stop, or its end.
    func finish() {
        lock.lock(); cancelled = true
        // a computer the still did not wait for did not fail: its row says it was late, not that it stopped
        for r in remotes where !Document.mutated("lateReadsStopped") {
            switch r.state {
            case .connecting, .sending, .preparing: r.state = .unused("it was not ready in time")
            case .tracing: r.state = .done
            case .done, .failed, .unused: break
            }
        }
        lock.unlock()
        pool.poke()
        for r in remotes { if let l = r.link, !l.closed { l.close("this Mac finished the still") } }
        lock.lock()
        for r in remotes where r.finished == nil { r.finished = Date() }
        lock.unlock()
    }

    /// A row per computer: its name, how far it is, one state word or the reason it stopped.
    func lines() -> [(name: String, fraction: Double, word: String, failed: Bool)] {
        lock.lock(); defer { lock.unlock() }
        let total = Double(samples * bands)
        var out: [(String, Double, String, Bool)] = [("This Mac", total > 0 ? Double(localSamples) / total : 0, "tracing", false)]
        for r in remotes {
            let done = Double(r.rows.values.reduce(0) { $0 + $1.samples } + r.progress.filter { r.rows[$0.key] == nil }.values.reduce(0, +))
            let f = total > 0 ? min(1, done / total) : 0
            switch r.state {
            case .connecting: out.append((r.name, 0, "connecting", false))
            case .sending: out.append((r.name, 0, "sending the scene", false))
            case .preparing: out.append((r.name, 0, "preparing", false))
            case .tracing: out.append((r.name, f, "tracing", false))
            case .done: out.append((r.name, f, "done", false))
            case .failed(let why): out.append((r.name, f, "stopped: \(why)", true))
            case .unused(let why): out.append((r.name, 0, "not used: \(why)", true))
            }
        }
        return out
    }

    /// Each computer's share of the samples this still traced, this Mac's included.
    func shares() -> [(name: String, samples: Int)] {
        lock.lock(); defer { lock.unlock() }
        let remoteTotal = remotes.reduce(0) { $0 + $1.traced }
        return [("This Mac", samples * bands - remoteTotal)] + remotes.map { ($0.name, $0.traced) }
    }

    func remote(_ name: String) -> Remote? { remotes.first { $0.name == name } }
    var bytesIn: Int { lock.lock(); defer { lock.unlock() }; return remotes.reduce(0) { $0 + $1.bytesIn } }
    var bytesUp: Int { lock.lock(); defer { lock.unlock() }; return remotes.reduce(0) { $0 + $1.bytesUp } }
}

extension SuperimputeRun: StillExternalRows {
    func begin(_ h: RawRowsHeader) throws {
        guard h.rows == layout.rows, h.apron == layout.apron, h.samples == samples else {
            throw SuperimputeError("the still laid itself out in bands of \(h.rows) rows, apron \(h.apron), after the other computers were told \(layout.rows) and \(layout.apron)")
        }
    }
    func take(band: Int) throws -> [RawBand] {
        lock.lock(); defer { lock.unlock() }
        return remotes.compactMap { $0.rows[band] }
    }
}

/// What a Superimpute still did, for its end line and the gates.
struct SuperimputeSummary {
    var line: String
    var shares: [(name: String, samples: Int)]
    var states: [String]
    var bytesIn = 0, bytesUp = 0
    var aloneSeconds = 0.0, seconds = 0.0
    var wordsOff: [String: [Int]] = [:]
    /// Each other computer's handshake: "agreed", "refused" or "not reached".
    var handshake: [String: String] = [:]
}

extension Document {
    /// "Rendered in 4 min 12 s with Studio PC (it traced 41%). This Mac alone: about 7 min.", or what stopped and why.
    nonisolated static func superimputeSummary(_ run: SuperimputeRun, _ out: Result<StillResult, Error>) -> SuperimputeSummary {
        let shares = run.shares(), total = max(1, shares.reduce(0) { $0 + $1.samples })
        let lines = run.lines()
        var s = SuperimputeSummary(line: "", shares: shares, states: lines.map { "\($0.name): \($0.word)" }, bytesIn: run.bytesIn, bytesUp: run.bytesUp)
        for r in run.remotes where !r.wordsOff.isEmpty { s.wordsOff[r.name] = r.wordsOff }
        for r in run.remotes { s.handshake[r.name] = r.agreed.map { $0 ? "agreed" : "refused" } ?? "not reached" }
        guard case .success(let res) = out, res.saved else { s.line = "Render stopped — nothing saved"; return s }
        s.seconds = res.totalSeconds
        // this Mac alone: the rate it traced at (its samples over the time it spent tracing them, not the time it waited for another
        // computer's rows) over every sample, plus the rest of the still (denoise, writing); no claim when that is too little to go on
        run.lock.lock(); let ownN = run.localSamples, ownT = run.localSeconds; run.lock.unlock()
        let alone = SuperimputeEstimate.aloneSeconds(totalSamples: run.samples * run.bands, ownSamples: ownN, ownTracingSeconds: ownT,
                                                     otherSeconds: res.totalSeconds - res.traceSeconds)
        s.aloneSeconds = alone ?? 0
        let helped = shares.dropFirst().filter { $0.samples > 0 }
        let failed = lines.dropFirst().filter(\.failed)
        if helped.isEmpty {
            let why = failed.map { "\($0.name) \($0.word)" }
            s.line = "Rendered in \(duration(res.totalSeconds)) on this Mac alone" + (why.isEmpty ? "." : ": " + why.joined(separator: "; ") + ".")
            return s
        }
        // a share that rounds to 0% says "under 1%": it did trace, and "0%" reads as if it hadn't
        let who = helped.map { h -> String in
            let pct = Int((Double(h.samples) / Double(total) * 100).rounded())
            return "\(h.name) (it traced \(pct < 1 ? "under 1" : String(pct))%)"
        }.joined(separator: " and ")
        s.line = "Rendered in \(duration(res.totalSeconds)) with \(who)." + (alone.map { " This Mac alone: about \(duration($0))." } ?? "")
        if !failed.isEmpty { s.line += " " + failed.map { "\($0.name) \($0.word); this Mac traced its samples." }.joined(separator: " ") }
        return s
    }
}
