import Foundation
import ImageIO
import RendreSuperimpute

/// Whole-frame Superimpute for a movie: each other computer renders whole frames, one picture a job, while this Mac renders the others.
/// The movie's recorder hands a frame out whenever a computer has room, and every finished picture comes back as a PNG. A computer that
/// is lost, stalls, refuses or sends a picture that is not the frame hands its frames back; nothing is retried on it.
final class FrameFarm: @unchecked Sendable {
    enum State: Equatable { case connecting, ready, failed(String), unused(String), done }

    struct Flight {
        var frame: Int
        var sent: Date
        var words: [UInt32]
    }

    /// One other computer in this movie.
    final class Remote: @unchecked Sendable {
        let computer: Computer
        var link: Link?
        var state = State.connecting
        var hello: [String: Any] = [:]
        /// The scene files this computer holds from this movie (by SHA-256).
        var known = Set<String>()
        var flights: [Int: Flight] = [:]
        /// Frames that stand in the film, their seconds, and frames given up on while still rendering here.
        var account = FarmAccount()
        var delivered: Int { account.delivered }
        /// The last frame or result back from it (or the first send).
        var lastActivity = Date()
        var bad = 0
        var bytesUp = 0, bytesIn = 0
        /// The worker's capability words.
        var caps = Set<String>()
        var adapter = ""
        let queue = DispatchQueue(label: "rendre.framefarm.send")
        init(_ c: Computer) { computer = c }
        var name: String { computer.name }
    }

    struct Arrived {
        var frame: Int
        var png: Data
        var remote: String
        /// Sending to delivery.
        var seconds: Double
    }

    let width: Int, height: Int, samples: Int
    /// Frames a computer may hold at once: one rendering and one waiting, so it never idles for the Mac's next hand-out.
    static let depth = 2
    private(set) var remotes: [Remote] = []
    private let lock = NSLock()
    private var arrived: [Arrived] = []
    private var lost: [(frame: Int, why: String)] = []
    private var over = false
    /// Called off the main thread when something lands or a computer changes state.
    var onChange: (() -> Void)?
    /// Slowest a frame may take on a computer before it is let go (FarmAccount.stallLimit); gates lower both floors.
    nonisolated(unsafe) static var stallFloorSeconds = FarmAccount.stallFloor
    nonisolated(unsafe) static var firstFrameFloorSeconds = FarmAccount.firstFrameFloor
    /// The Mac's own mean seconds a frame, once it has one: a computer's first frame is never given less than three times it.
    private var macMean = 0.0
    func setMacFrameSeconds(_ s: Double) { lock.lock(); macMean = s; lock.unlock() }

    init(computers: [Computer], width: Int, height: Int, samples: Int, identity: String?) {
        self.width = width; self.height = height; self.samples = samples
        for c in computers {
            let r = Remote(c)
            remotes.append(r)
            do {
                let loop = c.address == "loopback" ? AppPaths.env("RENDRE_SI_LOOPBACK_WORKER") : nil
                let link = try loop.map { try Link(c, executable: $0, arguments: ["superimpute-worker", "--proto", "\(Superimpute.proto)"]) }
                    ?? Link(c, identity: identity)
                r.link = link
                link.onFrame = { [weak self, weak r] f in guard let self, let r else { return }; self.handle(r, f) }
                link.onEnd = { [weak self, weak r] why in guard let self, let r else { return }; self.ended(r, why) }
            } catch { r.state = .failed("\(error)") }
        }
        Thread.detachNewThread { [weak self] in
            while let self, !self.isOver {
                for r in self.remotes {
                    self.lock.lock(); let st = r.state; let flights = r.flights
                    let limit = r.account.mean != nil ? max(Self.stallFloorSeconds, 3 * (r.account.mean ?? 0)) : max(Self.firstFrameFloorSeconds, 3 * self.macMean)
                    let idle = Date().timeIntervalSince(r.lastActivity); self.lock.unlock()
                    guard st == .ready || st == .connecting else { continue }
                    if let l = r.link, l.secondsSinceFrame > Superimpute.stallSeconds { l.close("it stopped answering for \(Int(Superimpute.stallSeconds)) s"); continue }
                    if !flights.isEmpty, idle > limit {
                        self.fail(r, "it returned no frame for \(Int(idle)) s")
                    }
                }
                Thread.sleep(forTimeInterval: 1)
            }
        }
    }

    private var isOver: Bool { lock.lock(); defer { lock.unlock() }; return over }

    // MARK: states

    private func set(_ r: Remote, _ s: State) { lock.lock(); r.state = s; lock.unlock(); onChange?() }

    /// Gives every frame `r` held back and stops using it.
    private func fail(_ r: Remote, _ why: String) {
        lock.lock()
        var already = false
        switch r.state { case .failed, .done, .unused: already = true; default: break }
        if !already { r.state = .failed(why) }
        let back = r.flights.keys.sorted()
        r.flights = [:]
        for f in back { lost.append((f, why)) }
        lock.unlock()
        r.link?.close(why)
        onChange?()
    }

    private func ended(_ r: Remote, _ why: String) {
        lock.lock(); let st = r.state; lock.unlock()
        switch st { case .done, .unused: return; default: break }
        fail(r, why)
    }

    /// Why a computer is not used for this movie, before any frame: the recorder says so in its row.
    func markUnused(_ why: String) {
        for r in remotes {
            lock.lock(); let st = r.state; lock.unlock()
            if case .failed = st { continue }
            r.link?.close("not used"); set(r, .unused(why))
        }
    }

    private func handle(_ r: Remote, _ f: Frame) {
        let m = f.message
        lock.lock(); let st = r.state; lock.unlock()
        switch st { case .done, .failed, .unused: return; default: break }
        lock.lock(); r.bytesIn += { if case .binary(_, let d) = f { return d.count }; return 0 }(); lock.unlock()
        switch f.type {
        case "hello":
            r.hello = m
            let release = SuperimputeRun.testRelease ?? (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "").replacingOccurrences(of: "r", with: "")
            if m["proto"] as? Int != Superimpute.proto { return fail(r, "it speaks Superimpute \(m["proto"] ?? "?"), this Mac \(Superimpute.proto)") }
            guard let theirs = m["r"] as? String, !theirs.isEmpty else { return fail(r, "it doesn't say which Rendre it runs") }
            if !release.isEmpty, theirs != release { return fail(r, "it runs Rendre r\(theirs), this Mac r\(release)") }
            if let busy = m["busy"] as? String { return fail(r, busy) }
            guard (m["caps"] as? [String] ?? []).contains("frame") else { return fail(r, "its Rendre doesn't make whole frames") }
            lock.lock(); r.caps = Set(m["caps"] as? [String] ?? []); r.adapter = m["adapter"] as? String ?? ""; r.lastActivity = Date(); lock.unlock()
            if let p = SuperimputeRun.testPretend { r.link?.send(["t": "test", "pretend": p]) }
            set(r, .ready)
        case "frame":
            guard case .binary(_, let png) = f, let id = m["id"] as? Int else { return }
            lock.lock(); let fl = r.flights.removeValue(forKey: id)
            // a frame the movie gave up on still shows the computer is working
            let wasForgotten = fl == nil && r.account.returned(id)
            if wasForgotten { r.lastActivity = Date() }
            lock.unlock()
            guard let fl else { return }
            if !Document.mutated("farmNoSizeCheck"), let why = Self.problem(png, width: width, height: height) { return reject(r, fl, why) }
            let theirs = (m["words"] as? [Any] ?? []).compactMap { ($0 as? NSNumber)?.uint32Value }
            let off = Document.mutated("farmNoSizeCheck") ? [] : SuperimputeRun.mismatched(fl.words, theirs)
            if !off.isEmpty {
                let vals = off.prefix(4).filter { $0 >= 0 && $0 < fl.words.count && $0 < theirs.count }
                    .map { "\($0): \(Float(bitPattern: fl.words[$0])) here, \(Float(bitPattern: theirs[$0])) there" }.joined(separator: "; ")
                return reject(r, fl, "it would render another picture: uniform words \(off.prefix(8).map(String.init).joined(separator: ", ")) differ (\(vals))", systematic: true)
            }
            lock.lock()
            let now = Date()
            let seconds = now.timeIntervalSince(max(fl.sent, r.lastActivity)); r.lastActivity = now
            if Document.mutated("farmCountsEarly") { r.account.accept(seconds: seconds) }
            arrived.append(Arrived(frame: id, png: png, remote: r.name, seconds: seconds))
            lock.unlock()
            onChange?()
        case "framefail":
            guard let id = m["id"] as? Int else { return }
            lock.lock(); let fl = r.flights.removeValue(forKey: id)
            if fl == nil, r.account.returned(id) { r.lastActivity = Date() }
            lock.unlock()
            if let fl { reject(r, fl, m["why"] as? String ?? "it could not render the frame", systematic: m["busy"] as? Bool == true) }
        case "bye":
            fail(r, m["why"] as? String ?? "it stopped")
        default: break
        }
    }

    /// A frame the computer returned that is not usable: it goes back to the recorder; a computer that does it twice (or says the
    /// pictures differ) is not used again.
    private func reject(_ r: Remote, _ fl: Flight, _ why: String, systematic: Bool = false) {
        lock.lock(); lost.append((fl.frame, why)); r.bad += 1; let bad = r.bad; lock.unlock()
        onChange?()
        if systematic || bad >= 2 { fail(r, why) }
    }

    /// A PNG of exactly the movie's size, or what is wrong with these bytes.
    static func problem(_ d: Data, width: Int, height: Int) -> String? {
        guard d.count > 33, d.prefix(8) == Data([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]) else { return "the frame it sent is not a PNG" }
        guard let src = CGImageSourceCreateWithData(d as CFData, nil), CGImageSourceGetCount(src) == 1,
              let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = p[kCGImagePropertyPixelWidth] as? Int, let h = p[kCGImagePropertyPixelHeight] as? Int else { return "the frame it sent can't be read" }
        guard w == width, h == height else { return "the frame it sent is \(w) × \(h), not \(width) × \(height)" }
        guard CGImageSourceCreateImageAtIndex(src, 0, nil) != nil else { return "the frame it sent can't be decoded" }
        return nil
    }

    // MARK: handing frames out

    /// A computer with room for another frame, the one holding the fewest.
    func idle(needs: Set<String> = []) -> Remote? {
        lock.lock(); defer { lock.unlock() }
        // a computer whose Rendre lacks what this frame asks of it keeps out, and its row says so
        for r in remotes where r.state == .ready {
            if let cap = needs.subtracting(r.caps).sorted().first { r.account.passedOver("its Rendre can't \(Superimpute.capWords[cap] ?? cap) yet") }
        }
        return remotes.filter { ($0.state == .ready && needs.isSubset(of: $0.caps) || Document.mutated("farmBlindDispatch")) && $0.account.held(flights: $0.flights.count) < Self.depth }.min { $0.account.held(flights: $0.flights.count) < $1.account.held(flights: $1.flights.count) }
    }

    /// Gates only: whether frame `f` has come back and not been collected.
    func hasArrived(_ f: Int) -> Bool { lock.lock(); defer { lock.unlock() }; return arrived.contains { $0.frame == f } }

    /// Frames that have come back and are not yet collected.
    var pendingArrivals: Int { lock.lock(); defer { lock.unlock() }; return arrived.count }

    func lastActivity(_ r: Remote) -> Date { lock.lock(); defer { lock.unlock() }; return r.lastActivity }

    /// Gates only: a fault now, on every computer ("exit" and "stall" and "busy" go to the worker; "drop" cuts the connection).
    func inject(_ kind: String) {
        for r in remotes {
            if kind == "drop" { r.link?.close("the connection dropped (gate)") } else { r.link?.send(["t": "test", "pretend": kind]) }
        }
    }

    /// Any computer still usable, or still connecting.
    var usable: Bool {
        lock.lock(); defer { lock.unlock() }
        return remotes.contains { $0.state == .ready || $0.state == .connecting }
    }

    /// Frames in flight, in the order they were sent.
    func inFlight() -> [(frame: Int, remote: String, sent: Date)] {
        lock.lock(); defer { lock.unlock() }
        return remotes.flatMap { r in r.flights.values.map { ($0.frame, r.name, $0.sent) } }.sorted { $0.sent < $1.sent }
    }

    /// Frame `f`, its scene file and camera, to `r`. The upload (if this computer lacks the scene) and the job go out in order on the
    /// computer's own queue, so the recorder never waits on the network.
    func send(_ r: Remote, frame f: Int, bundle: Data, hash: String, geometry: (data: Data, hash: String)? = nil, camera: [String: Any], viewAspect: Double, words: [UInt32], extra: [String: Any] = [:]) {
        lock.lock()
        // a computer lost while this frame's file was being made takes none: the frame goes straight back
        guard r.state == .ready || Document.mutated("farmBlindDispatch") else {
            lost.append((f, "it was lost before the frame could go"))
            lock.unlock()
            return
        }
        r.flights[f] = Flight(frame: f, sent: Date(), words: words)
        if r.flights.count == 1 { r.lastActivity = Date() }
        let upload = !r.known.contains(hash)
        r.known.insert(hash)
        if upload { r.bytesUp += bundle.count }
        r.account.handed()
        let uploadGeometry = geometry.map { !r.known.contains($0.hash) } ?? false
        if let g = geometry, uploadGeometry { r.known.insert(g.hash); r.bytesUp += g.data.count }
        lock.unlock()
        nonisolated(unsafe) let job: [String: Any] = ["t": "frame", "id": f, "doc": hash, "w": width, "h": height, "S": samples, "frameBase": Superimpute.frameBase,
                                  "transparent": false, "format": "png16", "viewAspect": viewAspect, "camera": camera]
            .merging(extra) { $1 }.merging(geometry.map { ["geom": $0.hash] } ?? [:]) { $1 }
        r.queue.async { [weak r] in
            guard let l = r?.link else { return }
            if upload { l.send(["t": "upload", "hash": hash], payload: bundle) }
            if uploadGeometry, let g = geometry { l.send(["t": "upload", "hash": g.hash], payload: g.data) }
            l.send(job)
        }
    }

    /// Frames that came back since the last call, and frames given back (a computer lost or a picture refused), with the reason.
    func collect() -> (arrived: [Arrived], lost: [(frame: Int, why: String)]) {
        lock.lock(); defer { lock.unlock() }
        defer { arrived = []; lost = [] }
        return (arrived, lost)
    }

    /// A frame the recorder rendered itself: a computer's result, if it arrives, is not wanted. The computer stays busy on it
    /// (it holds its place and shows it is alive when the result lands) until then.
    func forget(frame f: Int) {
        lock.lock()
        for r in remotes where r.flights[f] != nil {
            r.flights[f] = nil
            r.account.forget(f)
        }
        lock.unlock()
    }

    /// A frame the movie keeps, delivered by `a.remote`: counted once, here.
    func accept(_ a: Arrived) {
        guard !Document.mutated("farmCountsEarly") else { return }
        lock.lock()
        remotes.first { $0.name == a.remote }?.account.accept(seconds: a.seconds)
        lock.unlock()
    }

    /// The running mean seconds a computer takes for a frame (sent to delivered), or nil before its first.
    func meanSeconds(_ r: Remote) -> Double? {
        lock.lock(); defer { lock.unlock() }
        return r.account.mean
    }

    /// Ends the movie: every link is closed, whatever is still in flight is dropped.
    func finish() {
        lock.lock(); over = true; lock.unlock()
        for r in remotes {
            lock.lock(); if r.state == .ready || r.state == .connecting { r.state = .done }; lock.unlock()
            if let l = r.link, !l.closed { l.close("the movie is done") }
        }
    }

    // MARK: reporting

    /// A row per computer: name, fraction of the movie's frames it delivered, one word.
    func rows(total: Int) -> [(name: String, fraction: Double, word: String, failed: Bool)] {
        lock.lock(); defer { lock.unlock() }
        return remotes.map { r in
            let f = total > 0 ? Double(r.delivered) / Double(total) : 0
            switch r.state {
            case .connecting: return (r.name, 0, "connecting", false)
            case .ready:
                if let why = r.account.unused { return (r.name, 0, "not used: \(why)", true) }
                return (r.name, f, "\(r.delivered) frame\(r.delivered == 1 ? "" : "s")" + (r.flights.isEmpty ? "" : " · \(r.flights.count) on it"), false)
            case .done:
                if let why = r.account.unused { return (r.name, 0, "not used: \(why)", true) }
                return (r.name, f, "\(r.delivered) frame\(r.delivered == 1 ? "" : "s")", false)
            case .failed(let why): return (r.name, f, "stopped: \(why) (\(r.delivered) done)", true)
            case .unused(let why): return (r.name, 0, "not used: \(why)", true)
            }
        }
    }

    /// Why each computer that rendered nothing and did not fail rendered nothing.
    func idleReasons() -> [(name: String, why: String)] {
        lock.lock(); defer { lock.unlock() }
        return remotes.filter { $0.delivered == 0 }.map { r in (r.name, r.account.unused.map { "was not used: \($0)" } ?? (r.hello.isEmpty ? "had not answered when the movie finished" : "returned no frame before the movie finished")) }
    }

    /// Frames each computer delivered.
    func shares() -> [(name: String, frames: Int)] {
        lock.lock(); defer { lock.unlock() }
        return remotes.map { ($0.name, $0.delivered) }
    }

    func states() -> [String] { rows(total: 0).map { "\($0.name): \($0.word)" } }
    var bytesIn: Int { lock.lock(); defer { lock.unlock() }; return remotes.reduce(0) { $0 + $1.bytesIn } }
    var bytesUp: Int { lock.lock(); defer { lock.unlock() }; return remotes.reduce(0) { $0 + $1.bytesUp } }
}
