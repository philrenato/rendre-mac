import AppKit
import CryptoKit
import RendreDoc
import RendreImport
import RendreScene
import RendreShared

/// A film that is not finished: where it was going, where its pieces are, and what it was made from. Kept as one small
/// file per film in Application Support/Rendre/Films, so it outlives a crash and works for a scene never saved (the
/// batch keeps its own record in the scene file, r460; a film's pieces are on this Mac's disks only).
struct FilmJob: Codable {
    struct Stamp: Codable, Equatable { var bytes: Int; var modified: Date }

    var id: String
    /// "film" (Film, Turntable, Render animation), "batch" or "command".
    var kind: String
    var item: String?
    var dest: String
    var work: String
    var bookmark: Data?
    /// The playable movie of the finished part beside the output, while it renders.
    var unfinished: String?
    var release: String
    var fingerprint: String
    var scene: String
    var frames: Int, fps: Int
    var alpha: Bool
    var alphaFormat: String
    /// The stage's shape the film was framed for: a film goes on with it whatever the window is now.
    var viewAspect: Double?
    var created: Date
    /// The output as a stopped run left it (the finished part under the chosen name).
    var placed: Stamp?
    /// How many frames that output holds.
    var placedFrames: Int?
    /// A batch item began again without these pieces (another release or settings): they are only kept.
    var superseded: Bool?
    var pid: Int32
    /// When that process began: after a restart another program can have its number.
    var started: Double?

    /// A work folder is one we made: hidden, named .film. Nothing else in a record is trusted to be cleared out.
    static func ourWork(_ u: URL) -> Bool { (u.lastPathComponent.hasPrefix(".") && u.pathExtension == "film") || Document.mutated("filmTrustsRecord") }
    /// A stopped run left more frames under the name than `frames` (a piece was damaged since): that file stays.
    func placedHolds(_ frames: Int) -> Bool {
        guard let p = placed, let n = placedFrames, !Document.mutated("filmShorterReplaces") else { return false }
        return n >= frames && FilmJob.stamp(here) == p
    }
    /// The work folder, followed when it was moved or renamed.
    var workURL: URL {
        var stale = false
        if let b = bookmark, let u = try? URL(resolvingBookmarkData: b, options: [.withoutUI, .withoutMounting], bookmarkDataIsStale: &stale),
           FileManager.default.fileExists(atPath: u.path), Self.ourWork(u) { return u }
        let u = URL(fileURLWithPath: work, isDirectory: true)
        return Self.ourWork(u) ? u : URL(fileURLWithPath: "/dev/null/no-film", isDirectory: true)
    }
    var destURL: URL { URL(fileURLWithPath: dest) }
    /// The output's folder: the one chosen, or, when that has been renamed or moved, the one the pieces are now in.
    var folder: URL {
        let d = destURL.deletingLastPathComponent()
        if FileManager.default.fileExists(atPath: d.path) || Document.mutated("filmDestStays") { return d }
        let w = workURL
        return FileManager.default.fileExists(atPath: w.path) ? w.deletingLastPathComponent() : d
    }
    var here: URL { folder.appendingPathComponent(destURL.lastPathComponent) }
    /// The playable movie beside the output: a bare name of the kind we give it, or nothing.
    var unfinishedURL: URL? {
        guard let n = unfinished, Document.mutated("filmTrustsRecord") || (n == (n as NSString).lastPathComponent && n.contains("(unfinished)")) else { return nil }
        return folder.appendingPathComponent(n)
    }
    /// Another process is rendering it now.
    var busyElsewhere: Bool {
        guard pid != 0, pid != getpid(), let now = Self.processStart(pid) else { return false }
        return now == started || Document.mutated("filmTrustsPid")
    }

    static func processStart(_ pid: Int32) -> Double? {
        var info = kinfo_proc(), size = MemoryLayout<kinfo_proc>.stride, mib = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let t = info.kp_proc.p_starttime
        return Double(t.tv_sec) + Double(t.tv_usec) / 1e6
    }
    /// Its disk is not connected.
    var diskMissing: Bool {
        let c = URL(fileURLWithPath: work).pathComponents
        return c.count > 2 && c[1] == "Volumes" && !FileManager.default.fileExists(atPath: "/Volumes/" + c[2]) && !FileManager.default.fileExists(atPath: workURL.path)
    }

    static func stamp(_ u: URL) -> Stamp? {
        guard let a = try? FileManager.default.attributesOfItem(atPath: u.path), let m = a[.modificationDate] as? Date else { return nil }
        return Stamp(bytes: (a[.size] as? Int) ?? 0, modified: m)
    }

    /// The name to finish under: the one chosen, unless something else has been put there since.
    var target: URL {
        let u = here
        guard let now = Self.stamp(u), now != placed, now.modified > created.addingTimeInterval(1) else { return u }
        return Self.free(u)
    }

    static func free(_ u: URL, taken: Set<String> = []) -> URL {
        let dir = u.deletingLastPathComponent(), stem = u.deletingPathExtension().lastPathComponent
        let ext = u.pathExtension.isEmpty ? "" : "." + u.pathExtension
        var v = u, n = 2
        while FileManager.default.fileExists(atPath: v.path) || taken.contains(v.path) { v = dir.appendingPathComponent("\(stem)-\(n)\(ext)"); n += 1 }
        return v
    }
}

@MainActor
enum FilmRegistry {
    /// Films this process is rendering or keeping right now.
    static var active: Set<String> = []

    /// A script run keeps films only where RENDRE_FILMS_DIR says.
    static var dir: URL? {
        if let p = AppPaths.env("RENDRE_FILMS_DIR") { return URL(fileURLWithPath: p, isDirectory: true) }
        if TestScript.path != nil { return nil }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?.appendingPathComponent("Rendre/Films", isDirectory: true)
    }

    static func save(_ j: FilmJob) {
        guard let d = dir, let data = try? JSONEncoder().encode(j) else { return }
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        try? data.write(to: d.appendingPathComponent(j.id + ".json"), options: .atomic)
    }

    /// Newest first.
    static func all() -> [FilmJob] {
        guard let d = dir else { return [] }
        return ((try? FileManager.default.contentsOfDirectory(atPath: d.path)) ?? []).filter { $0.hasSuffix(".json") }
            .compactMap { n in (try? Data(contentsOf: d.appendingPathComponent(n))).flatMap { try? JSONDecoder().decode(FilmJob.self, from: $0) }
                // the id names the record's own file and nothing outside this folder
                .flatMap { $0.id + ".json" == n && $0.id.allSatisfy(\.isHexDigit) ? $0 : nil } }
            .sorted { $0.created > $1.created }
    }

    static func job(_ id: String) -> FilmJob? { all().first { $0.id == id } }

    /// The record, its pieces and its unfinished movie are all removed.
    static func discard(_ j: FilmJob) {
        FilmChunks.removeWork(j.workURL)
        if let u = j.unfinishedURL { removeUnfinished(u) }
        if let d = dir { try? FileManager.default.removeItem(at: d.appendingPathComponent(j.id + ".json")) }
    }

    /// The movie, or our frames and then the folder if nothing else was put in it.
    static func removeUnfinished(_ u: URL) {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: u.path, isDirectory: &isDir) else { return }
        if !isDir.boolValue { try? fm.removeItem(at: u); return }
        for n in (try? fm.contentsOfDirectory(atPath: u.path)) ?? [] where (n.hasPrefix("frame_") && n.hasSuffix(".png")) || n == ".DS_Store" {
            try? fm.removeItem(at: u.appendingPathComponent(n))
        }
        rmdir(u.path)
    }
}

/// A window's unfinished-film state: the film Resume was pressed for and the offer on the stage.
@MainActor
final class FilmKeepState {
    var resumeID: String?
    var offer: NSView?
    var offerJob: String?
    var label: NSTextField?
    var resumeButton: NSButton?
    var keepButton: NSButton?
    var monitor: Any?
    var onResume: (() -> Void)?
    var onKeep: (() -> Void)?
    /// The last movie that went on from pieces: how many frames they held.
    var lastResumed = 0
    /// Offers asked for and still reading their pieces; only the latest is shown.
    var looking = 0
    var asked = 0

    @objc func resume(_ sender: Any?) { let f = onResume; close(); f?() }
    @objc func keep(_ sender: Any?) { let f = onKeep; close(); f?() }

    func close() {
        offer?.removeFromSuperview()
        offer = nil; offerJob = nil; label = nil; resumeButton = nil; keepButton = nil; onResume = nil; onKeep = nil
        if let m = monitor { NSEvent.removeMonitor(m); monitor = nil }
    }
}

/// One movie's pieces, from recordMovie's start to its end.
@MainActor
struct FilmRun {
    /// The refusal of a Resume on a scene, settings or release that are not the film's.
    static let changed = "the scene changed since this film stopped"

    let chunks: FilmChunks
    var job: FilmJob
    /// Kept in the registry, so it can be resumed.
    let recorded: Bool
    /// The name this run renders to, and whether it goes on from a record.
    let url: URL
    var fromRecord = false
}

extension Document {
    static var rendreRelease: String {
        if let r = AppPaths.env("RENDRE_GATE_RELEASE") { return r }
        let i = Bundle.main.infoDictionary ?? [:]
        return "\(i["CFBundleShortVersionString"] as? String ?? "dev") (\(i["CFBundleVersion"] as? String ?? "0"))"
    }

    /// Scene, settings and release as one hash. The scene is what Save would write, numbers to six figures, without
    /// the thumbnail, the batch and the saved lists; a batch item's film is its own record, not the window's film.
    func filmFingerprint(_ m: MovieSpec) -> String {
        var skip: Set<String> = ["thumb", "batch", "looks", "customShots", "_srcOrder"]
        if m.batchItem != nil { skip.formUnion(["keys", "keysActive", "film", "anim"]) }
        var h = SHA256()
        func put(_ s: String) { h.update(data: Data(s.utf8)) }
        // a part's swatch is written one way just after import (none, and where to find it) and another once the scene
        // has been reopened, so the swatch each part actually wears is hashed below instead
        // the stage's camera is no part of a film that brings its own (Film keys, a camera track; a Shot starts at the stage's
        // azimuth and lens, so it counts there). A batch item's camera is in its own record.
        let ownCamera = !Self.mutated("filmStageCamera") && (m.batchItem != nil || (anim.cam == .film && filmKeys.count >= 2) || !(anim.tracks?.camera.isEmpty ?? true))
        func walk(_ j: JSON, _ depth: Int) {
            switch j {
            case .null: put("n")
            case .bool(let b): put(b ? "t" : "f")
            case .number(let d, _): put(String(format: "%.6g,", d))
            case .string(let s): put("\"\(s.utf8.count):"); put(s)
            case .array(let a): put("["); for x in a { walk(x, depth + 1) }; put("]")
            case .object(let o):
                // a clip or rig part's points are whatever sample the stage happens to show; the record says what moves
                let moving = depth == 2 && (o[ClipRecord.key] != nil || o[RigRecord.key] != nil) && !Self.mutated("filmPoseCounts")
                put("{")
                for k in o.keys.sorted() where (depth > 2 || !skip.contains(k)) && !(depth == 2 && (k == "mat" || k == "matFrom")) {
                    if moving && (k == "pos" || k == "nrm" || k == "uv" || k == "nrmFlat") { continue }
                    if k == RigRecord.shownKey && !Self.mutated("filmPoseCounts") { continue }
                    if depth == 1 && k == "cam" && ownCamera { put("shift="); walk(o[k]!.object?["shift"] ?? .null, depth + 1); continue }
                    put(k); put("="); walk(o[k]!, depth + 1)
                }
                put("}")
            }
        }
        if let data = try? data(ofType: DocumentTypes.rendre), let j = try? JSONCodec.parse(data) { walk(j, 0) } else { put(UUID().uuidString) }
        for row in libRows where row < matRows.count { walk(.object(jsonObject(matRows[row].fields)), 3) }
        put("|\(Self.rendreRelease)|\(m.W)x\(m.H)@\(m.fps) \(m.frames) \(m.samples) \(m.alpha) \(m.alphaFormat.rawValue) \(m.loop) \(m.denoise) \(m.volumeClock) \(m.first) \(m.total ?? m.frames)")
        // each Alembic or shape-key part's file as it is now, and the ones not found: a new export with the same counts, or a
        // file that has gone, is another film
        if !Self.mutated("filmClipAnyFile") {
            let beside = [fileURL, sourceURL].compactMap { $0?.deletingLastPathComponent() }
            let morphs = !Self.mutated("filmMorphFileUnread")
            let named = rigs.values.filter { $0.clip.track != nil || (morphs && $0.clip.geo.morph != nil) }.compactMap(\.file) + (morphs ? Array(clipsMissing.values) : [])
            for name in Set(named).sorted() {
                let a = ClipStore.locate(name, beside: beside).flatMap { try? FileManager.default.attributesOfItem(atPath: $0.resolvingSymlinksInPath().path) }
                put("|\(name) \(a?[.size] as? Int ?? -1) \((a?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)")
            }
        }
        if m.blur > 0 && !Self.mutated("blurNotFingerprinted") { put("|blur \(m.blur)") }
        put("|\(Prefs.dispersionAdvanced) \(Prefs.surfacePx) \(Prefs.viewCut) \(m.itemRecord)")
        return h.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// What tells a window's scene apart without composing it: its saved file, else what was imported.
    var filmSceneID: String {
        if let u = fileURL { return u.resolvingSymlinksInPath().path }
        return "\(importedName ?? "")|\(importTriangles)|\(partNames.joined(separator: ","))"
    }

    /// Reads the pieces off the main thread (a long film of slow frames is thousands of them).
    private func scan(_ p: FilmChunks, limit: Int) async {
        if Self.mutated("filmScanOnMain") { p.scan(limit: limit); return }
        let box = Unchecked(p)
        try? await Self.encode { box.value.scan(limit: limit) }
    }

    /// The pieces this movie goes into: those of the film Resume was pressed for (or of the same batch item or
    /// command), else new ones beside the output. Throws FilmRun.changed when a Resume is not the same film.
    func filmBegin(_ m: MovieSpec, to chosen: URL, make: @escaping (URL) throws -> MovieSink) async throws -> FilmRun {
        let fm = FileManager.default
        var url = chosen
        let toFolder = m.alpha && m.alphaFormat == .frames
        let ext = !m.alpha ? "mp4" : "mov"
        let chunk = AppPaths.env("RENDRE_FILM_CHUNK").flatMap(Int.init) ?? m.fps * 10
        let recorded = FilmRegistry.dir != nil
        let fp = recorded ? filmFingerprint(m) : ""
        let kind = m.batchItem != nil ? "batch" : m.command ? "command" : "film"
        let here = filmSceneID
        /// Nothing is rendered that could not be written at the end.
        func canWrite(_ dir: URL) throws {
            if Self.mutated("filmWritesLast") { return }
            let probe = dir.appendingPathComponent(".rendre-\(randomHex(6))")
            guard fm.createFile(atPath: probe.path, contents: Data()) else { throw MovieError("can’t write to \(dir.lastPathComponent)") }
            try? fm.removeItem(at: probe)
        }
        let previous: FilmJob? = !recorded ? nil : FilmRegistry.all().first { j in
            guard j.kind == kind, !j.busyElsewhere, !FilmRegistry.active.contains(j.id) else { return false }
            switch kind {
            case "batch": return j.item == m.batchItem && (j.scene == here || Self.mutated("filmBatchAnyScene")) && j.superseded != true
            case "command": return j.here.path == url.path
            default: return j.id == filmKeep.resumeID
            }
        }
        if kind == "film", filmKeep.resumeID != nil {
            guard let j = previous, j.fingerprint == fp || Self.mutated("resumeIgnoresFingerprint") else { throw MovieError(FilmRun.changed) }
        }
        if let j = previous, j.fingerprint == fp || Self.mutated("resumeIgnoresFingerprint"), fm.fileExists(atPath: j.workURL.path) {
            try canWrite(url.deletingLastPathComponent())
            FilmRegistry.active.insert(j.id)
            var taken = false
            defer { if !taken { FilmRegistry.active.remove(j.id) } }
            let pieces = try FilmChunks(work: j.workURL, ext: ext, fps: m.fps, frames: toFolder, chunkFrames: chunk,
                                        unfinished: j.unfinishedURL.map { url.deletingLastPathComponent().appendingPathComponent($0.lastPathComponent) }, make: make)
            await scan(pieces, limit: m.frames)
            if let why = pieces.unreadable { throw MovieError(why) }
            pieces.prune()
            var job = j
            job.pid = getpid(); job.started = FilmJob.processStart(getpid())
            // a batch may have been moved to another folder since: the record follows
            if job.dest != url.path {
                if let u = job.unfinishedURL, u.deletingLastPathComponent().path != url.deletingLastPathComponent().path { FilmRegistry.removeUnfinished(u) }
                job.dest = url.path
            }
            taken = true; FilmRegistry.save(job)
            return FilmRun(chunks: pieces, job: job, recorded: true, url: url, fromRecord: !Self.mutated("filmZeroOverwrites"))
        }
        // a batch item that can't go on from what it has leaves it as it is, to be kept, and takes a name of its own
        if kind == "batch", var j = previous {
            if Self.mutated("filmBatchDiscards") { FilmRegistry.discard(j) } else { j.superseded = true; FilmRegistry.save(j) }
        }
        if kind == "batch" {
            let taken = Set(FilmRegistry.all().map { $0.here.path })
            if taken.contains(url.path) { url = FilmJob.free(url, taken: taken) }
        }
        try canWrite(url.deletingLastPathComponent())
        let id = randomHex(6)
        let dir = url.deletingLastPathComponent(), stem = url.deletingPathExtension().lastPathComponent
        let work = dir.appendingPathComponent(".\(stem)-\(id).film", isDirectory: true)
        var visible = dir.appendingPathComponent("\(stem) (unfinished)" + (url.pathExtension.isEmpty ? "" : "." + url.pathExtension))
        visible = FilmJob.free(visible)
        let pieces = try FilmChunks(work: work, ext: ext, fps: m.fps, frames: toFolder, chunkFrames: chunk, unfinished: visible, make: make)
        let job = FilmJob(id: id, kind: kind, item: m.batchItem, dest: url.path, work: work.path,
                          bookmark: try? work.bookmarkData(), unfinished: visible.lastPathComponent, release: Self.rendreRelease, fingerprint: fp,
                          scene: here, frames: m.frames, fps: m.fps, alpha: m.alpha, alphaFormat: m.alphaFormat.rawValue,
                          viewAspect: m.viewAspect, created: Date(), placed: nil, pid: getpid(), started: FilmJob.processStart(getpid()))
        FilmRegistry.active.insert(id)
        if recorded {
            // Keep after a crash puts the recipe in without the scene having to be the same
            if !m.alpha, let r = m.recipe?() { try? r.write(to: work.appendingPathComponent("recipe.gz"), options: .atomic) }
            FilmRegistry.save(job)
        }
        return FilmRun(chunks: pieces, job: job, recorded: recorded, url: url)
    }

    /// The movie ended. A whole one takes the pieces away with it; a stopped or failed one keeps them.
    func filmEnd(_ run: FilmRun, finished: Bool, whole: Bool, at url: URL) {
        var job = run.job
        FilmRegistry.active.remove(job.id)
        if run.recorded, !whole, run.chunks.count > 0 {
            job.pid = 0
            if finished {
                // the longer file left standing keeps its own count
                job.placedFrames = job.placedHolds(run.chunks.count) ? job.placedFrames : run.chunks.count
                job.placed = FilmJob.stamp(url); job.dest = url.path
            }
            // the finished part stands under the chosen name once a run could put it there
            if finished, let u = job.unfinishedURL { FilmRegistry.removeUnfinished(u) }
            FilmRegistry.save(job)
            return
        }
        FilmRegistry.discard(job)
        guard finished, whole else { return }
        // older films of this batch item, or going to this name, are replaced by the whole one now there
        for j in FilmRegistry.all() where !j.busyElsewhere && !FilmRegistry.active.contains(j.id) {
            if job.kind == "batch" ? j.kind == "batch" && j.item == job.item && j.scene == job.scene : j.kind != "batch" && j.here.path == url.path { FilmRegistry.discard(j) }
        }
    }

    // MARK: the offer

    /// Once the scene is on the stage: the newest unfinished film of it, offered where a render's progress shows.
    func filmOfferSoon() {
        guard FilmRegistry.dir != nil else { return }
        Task { [weak self] in
            for _ in 0 ..< 1200 {
                try? await Task.sleep(nanoseconds: 100_000_000)
                guard let s = self, !s.closed else { return }
                if s.isReady && s.environmentSettled && s.imports == 0 { s.filmOffer(); return }
            }
        }
    }

    /// Frames the pieces hold, and records with nothing to offer (no frame finished) cleared away.
    private func filmDone(_ j: FilmJob) async -> Int? {
        if j.busyElsewhere || FilmRegistry.active.contains(j.id) || j.diskMissing { return nil }
        let toFolder = j.alpha && j.alphaFormat == TurntableSettings.AlphaFormat.frames.rawValue
        guard FileManager.default.fileExists(atPath: j.workURL.path),
              let p = try? FilmChunks(work: j.workURL, ext: j.alpha ? "mov" : "mp4", fps: j.fps, frames: toFolder, chunkFrames: 1, unfinished: nil, make: { _ in throw MovieError("unused") })
        else { return nil }
        await scan(p, limit: j.frames)
        // forgotten only when the folder was read and holds nothing
        if p.unreadable == nil, p.empty { FilmRegistry.discard(j); return nil }
        // nothing whole but something there (the first piece damaged): still offered, at 0:00, so it does not stay
        // unseen for ever; Resume renders it all again and Keep lets it go
        return p.count
    }

    /// Offers the film `only`, or the newest unfinished one of this scene: one to go on with, or a batch item's older
    /// pieces to keep.
    func filmOffer(_ only: String? = nil) {
        guard viewport != nil, isReady, !jobRunning else { return }
        let here = filmSceneID
        filmKeep.asked += 1; filmKeep.looking += 1
        let mine = filmKeep.asked
        let jobs = FilmRegistry.all().filter { j in
            if let only { return j.id == only }
            return j.scene == here && (j.kind == "film" || (j.kind == "batch" && j.superseded == true && !batchRunning))
        }
        Task {
            defer { filmKeep.looking -= 1 }
            for j in jobs {
                guard let done = await filmDone(j) else { continue }
                guard mine == filmKeep.asked, let vp = viewport, !jobRunning else { return }
                func clock(_ n: Int) -> String { let s = n / max(j.fps, 1); return String(format: "%d:%02d", s / 60, s % 60) }
                showFilmOffer(j, "Film stopped at \(clock(done)) of \(clock(j.frames))", resume: !(j.kind == "batch" && j.superseded == true), in: vp)
                return
            }
        }
    }

    private func showFilmOffer(_ j: FilmJob, _ text: String, resume: Bool, in vp: Viewport) {
        let k = filmKeep
        k.close()
        let panel = GlassPanel(frame: .zero, role: .hud, cornerRadius: 10)
        let label = NSTextField(labelWithString: text)
        label.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        label.lineBreakMode = .byTruncatingMiddle
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        func button(_ title: String, _ id: String, _ action: Selector, _ tipText: String) -> NSButton {
            let b = NSButton(title: title, target: k, action: action)
            b.bezelStyle = .rounded; b.controlSize = .small; b.toolTip = tipText
            b.identifier = NSUserInterfaceItemIdentifier(id)
            return b
        }
        let go = button("Resume", "film.resume", #selector(FilmKeepState.resume(_:)), "Render the rest")
        let keep = button("Keep", "film.keep", #selector(FilmKeepState.keep(_:)), "Keep the finished part")
        let row = NSStackView(views: resume ? [label, go, keep] : [label, keep])
        row.spacing = 10
        row.translatesAutoresizingMaskIntoConstraints = false
        panel.translatesAutoresizingMaskIntoConstraints = false
        panel.addSubview(row)
        vp.addSubview(panel)
        NSLayoutConstraint.activate([
            panel.centerXAnchor.constraint(equalTo: vp.centerXAnchor),
            panel.bottomAnchor.constraint(equalTo: vp.bottomAnchor, constant: -14),
            panel.widthAnchor.constraint(lessThanOrEqualTo: vp.widthAnchor, constant: -16),
            row.leadingAnchor.constraint(equalTo: panel.leadingAnchor, constant: 14),
            row.trailingAnchor.constraint(equalTo: panel.trailingAnchor, constant: -12),
            row.topAnchor.constraint(equalTo: panel.topAnchor, constant: 9),
            row.bottomAnchor.constraint(equalTo: panel.bottomAnchor, constant: -9),
        ])
        k.offer = panel; k.offerJob = j.id; k.label = label; k.resumeButton = resume ? go : nil; k.keepButton = keep
        k.onResume = { [weak self] in self?.filmResume(j.id) }
        k.onKeep = { [weak self] in self?.filmKeepFinished(j.id) }
        // the person doing anything else in the window takes it away; the film stays, and is offered at the next opening
        k.monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .scrollWheel, .keyDown]) { [weak k, weak panel] e in
            MainActor.assumeIsolated {
                if let k, let panel, e.window === panel.window, e.type == .keyDown || !panel.bounds.contains(panel.convert(e.locationInWindow, from: nil)) { k.close() }
            }
            return e
        }
        let edits = lookGeneration
        Task { [weak self, weak panel] in
            while let s = self, let panel, s.filmKeep.offer === panel {
                if s.jobRunning || s.lookGeneration != edits || s.viewport?.card.map({ !($0 is FilmCard) && !($0 is RenderAnimCard) && !($0 is TurntableCard) }) == true { s.filmKeep.close(); return }
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        }
    }

    func filmResume(_ id: String) {
        guard let vp = viewport, !stageBusy, let j = FilmRegistry.job(id) else { return }
        guard !j.diskMissing, FileManager.default.fileExists(atPath: j.workURL.path) else { vp.flash("Connect the disk to finish this film.", seconds: 6); return }
        if j.kind == "batch" { batchResumeFilm(j); return }
        animStop()
        let transparentWas = stillSettings.transparent, formatWas = turntable.alphaFormat
        stillSettings.transparent = j.alpha
        turntable.alphaFormat = TurntableSettings.AlphaFormat(rawValue: j.alphaFormat) ?? formatWas
        applyTransparency()
        filmKeep.resumeID = id
        Task {
            await animEnding?.value
            lastFilm = nil
            if animDoesMove { await recordAnim(to: j.here) }
            let refused = lastFilm?.failure == FilmRun.changed || !animDoesMove
            filmKeep.resumeID = nil
            stillSettings.transparent = transparentWas; turntable.alphaFormat = formatWas
            applyTransparency()
            if refused, let vp = viewport { showFilmOffer(j, "Scene or settings changed since this film stopped", resume: false, in: vp) }
        }
    }

    /// A stopped batch film: its item goes back to pending and the batch runs on into the same folder.
    private func batchResumeFilm(_ j: FilmJob) {
        guard !batchRunning, let i = batchItems.firstIndex(where: { $0.uid == j.item }) else { viewport?.flash("That film is no longer in the batch.", seconds: 4); return }
        batchItems[i].status = .pending; batchItems[i].error = nil; batchItems[i].out = nil; batchItems[i].resultURL = nil; batchItems[i].at = Date()
        batchFolder = j.folder
        batchDrawer?.refresh()
        Task { await batchSplice(); await batchRun() }
    }

    /// Where a batch film with pieces goes on: the name it was rendering to, while that folder is the batch's and the
    /// kind of file is still the one asked for.
    func filmBatchName(_ uid: String, ext: String, in folder: URL) -> URL? {
        let here = filmSceneID
        return FilmRegistry.all().first { j in
            j.kind == "batch" && j.item == uid && j.scene == here && j.superseded != true
                && j.folder.standardizedFileURL.path == folder.standardizedFileURL.path
                && ("." + j.destURL.pathExtension == ext || (j.destURL.pathExtension.isEmpty && ext == "-frames") || Self.mutated("filmBatchNameAnyExt"))
        }?.target
    }

    /// The finished part takes the chosen name (a stopped run may already have put it there) and the pieces go.
    func filmKeepFinished(_ id: String) {
        guard let j = FilmRegistry.job(id), !FilmRegistry.active.contains(id) else { return }
        guard !j.diskMissing, FileManager.default.fileExists(atPath: j.workURL.path) else { viewport?.flash("Connect the disk to keep this film.", seconds: 6); return }
        let toFolder = j.alpha && j.alphaFormat == TurntableSettings.AlphaFormat.frames.rawValue
        FilmRegistry.active.insert(id)
        Task {
            defer { FilmRegistry.active.remove(id) }
            var stage: URL?
            do {
                let pieces = try FilmChunks(work: j.workURL, ext: j.alpha ? "mov" : "mp4", fps: j.fps, frames: toFolder, chunkFrames: 1, unfinished: nil, make: { _ in throw MovieError("unused") })
                await scan(pieces, limit: j.frames)
                if let why = pieces.unreadable { throw MovieError(why) }
                if pieces.count == 0 { FilmRegistry.discard(j); viewport?.flash("Nothing of that film was whole.", seconds: 4); return }
                // what a stopped run left under the name is all there is only when it holds as many frames as the pieces
                if let p = j.placed, j.placedHolds(pieces.count) || j.placedFrames == pieces.count || Self.mutated("filmPlacedTrusted"), FilmJob.stamp(j.here) == p {
                    FilmRegistry.discard(j); viewport?.flash("Kept \(j.here.lastPathComponent)", seconds: 4); return
                }
                var target = j.target
                // a stopped run's own shorter part is replaced, not set beside
                if let p = j.placed, FilmJob.stamp(j.here) == p { target = j.here }
                if toFolder { target = Self.framesTarget(target) }
                let part = target.deletingLastPathComponent().appendingPathComponent(".\(target.deletingPathExtension().lastPathComponent)-\(randomHex(4)).partial" + (target.pathExtension.isEmpty ? "" : "." + target.pathExtension))
                stage = part
                let recipe = j.workURL.appendingPathComponent("recipe.gz")
                let box = Unchecked(pieces)
                try await Self.encode {
                    if Document.mutated("keepNoJoin") { return }
                    try box.value.writeOut(to: part)
                    if let r = try? Data(contentsOf: recipe) { try MovieRecipe.inject(try Data(contentsOf: part, options: .alwaysMapped), payload: r).write(to: part, options: .atomic) }
                }
                if toFolder {
                    try movieFramesReadme(frames: pieces.count, width: 0, height: 0, fps: j.fps, samples: 0)
                        .replacingOccurrences(of: ", 0x0,", with: ",").replacingOccurrences(of: ", 0 samples each", with: "")
                        .write(to: part.appendingPathComponent("README.txt"), atomically: true, encoding: .utf8)
                }
                try Self.swapIn(part, at: target)
                FilmRegistry.discard(j)
                viewport?.flash("Kept \(target.lastPathComponent)", seconds: 4)
            } catch {
                if let stage { try? FileManager.default.removeItem(at: stage) }
                viewport?.flash("Couldn’t keep the film: \(error)", seconds: 6)
            }
        }
    }

    /// A folder of frames replaces only a folder that holds nothing else; otherwise it goes under a free name.
    static func framesTarget(_ u: URL) -> URL {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: u.path, isDirectory: &isDir), !mutated("filmFolderReplaced") else { return u }
        let ours = isDir.boolValue && ((try? fm.contentsOfDirectory(atPath: u.path)) ?? ["?"]).allSatisfy { ($0.hasPrefix("frame_") && $0.hasSuffix(".png")) || $0 == "README.txt" || $0 == ".DS_Store" }
        return ours ? u : FilmJob.free(u)
    }
}
