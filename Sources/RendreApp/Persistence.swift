import AppKit
import RendreDoc

/// The working scenes kept on this Mac (the web's session restore, rendre.html's persistcore): every open window has a
/// store under Application Support/Rendre/Autosave/sessions/<id> (PersistCore: two snapshot slots and a checksummed
/// journal). A gesture journals the window's record, debounced: where its geometry comes from and its look (the live
/// state composed onto the source's skeleton, a few KB). A snapshot every two minutes compacts the journal. The geometry
/// is never written again per gesture: the boot object is named, a file the person opened is referenced by bookmark,
/// and a scene Rendre wrote itself (an import, a clear) is copied once into Autosave/blobs under its content hash.
///
/// A backup, never the way scenes are kept: saving is File › Save, and closing or quitting with edits asks to save.
/// Closing a window deletes its store, and a quit closes every window (after its review), so a store left at launch means Rendre stopped without quitting;
/// every one is reopened, edited state and all, with one line saying so, and with none File › New's default scene
/// opens. AppKit's window restoration is off (isRestorable false). A saved .rendre keeps its own file: its record
/// references it and carries only what changed since. Undo history is not kept. Script runs write nothing unless RENDRE_AUTOSAVE_DIR names a directory.
@MainActor
final class AutosaveSession {
    let id: String
    let core: PersistCore
    /// Where the geometry comes from (bundle, blob or bookmark); nil while a copy into blobs is in flight.
    var source: JSONObject?
    var latest: Data?
    var snapshotted: Data?
    /// The last append failed (said once until one succeeds).
    var failing = false
    var timer: Timer?

    init(id: String) throws {
        self.id = id
        core = try PersistCore(dir: Autosave.sessions.appendingPathComponent(id, isDirectory: true))
    }
}

@MainActor
enum Autosave {
    static var enabled: Bool { TestScript.path == nil && !MovieCommand.running || AppPaths.env("RENDRE_AUTOSAVE_DIR") != nil }
    static var root: URL {
        if let d = AppPaths.env("RENDRE_AUTOSAVE_DIR") { return URL(fileURLWithPath: d, isDirectory: true) }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Rendre/Autosave", isDirectory: true)
    }
    static var sessions: URL { root.appendingPathComponent("sessions", isDirectory: true) }
    static var blobs: URL { root.appendingPathComponent("blobs", isDirectory: true) }
    /// Stores whose record can't be read: moved here at launch, never deleted by Rendre.
    static var kept: URL { root.appendingPathComponent("kept", isDirectory: true) }
    /// A line for the first window that loads (a store that couldn't be reopened this launch).
    static var pendingNote: String?
    static let debounce = 0.7, snapshotInterval = 120.0
    private static var restoreNote = false

    /// Session directories that hold anything, newest last.
    static func storedSessions() -> [String] {
        guard enabled, let names = try? FileManager.default.contentsOfDirectory(at: sessions, includingPropertiesForKeys: [.contentModificationDateKey]) else { return [] }
        return names.filter { FileManager.default.fileExists(atPath: $0.appendingPathComponent("journal.bin").path) || FileManager.default.fileExists(atPath: $0.appendingPathComponent("ptr.json").path) }
            .sorted { ((try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
                    < ((try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) }
            .map(\.lastPathComponent)
    }

    /// Every store's latest record flushed to disk (a script standing in for a crash).
    static func flushAll() {
        for case let d as Document in NSDocumentController.shared.documents {
            d.autosaveNow()
            d.autosave?.core.flush()
        }
    }


    // MARK: launch

    /// Reopens every stored window; true when any was found.
    @discardableResult
    static func restoreAll(only: [String]? = nil) -> Bool {
        let ids = storedSessions().filter { only?.contains($0) ?? true }
        var any = false
        for id in ids {
            guard let core = try? PersistCore(dir: sessions.appendingPathComponent(id, isDirectory: true)) else { continue }
            let r = core.recover()
            // a store is the only copy of its edits: one that can't be read is kept aside, one whose file is missing
            // (a moved file, an unplugged drive) stays and is tried again at the next launch
            let drop = Document.mutated("dropUnrestorable")
            guard let rec = (r.journal.last ?? r.snapshot), case .object(let o)? = try? JSONCodec.parse(rec) else {
                if drop { try? FileManager.default.removeItem(at: core.dir); continue }
                try? FileManager.default.createDirectory(at: kept, withIntermediateDirectories: true)
                try? FileManager.default.moveItem(at: core.dir, to: kept.appendingPathComponent(id, isDirectory: true))
                pendingNote = "A backup from last time couldn’t be read; it’s kept in Rendre’s Autosave folder."
                continue
            }
            if restore(id: id, record: o, fallback: r.recoveredFromFallbackSlot) { any = true }
            else if drop { try? FileManager.default.removeItem(at: core.dir) }
            else {
                let name = o["file"]?.object?["path"]?.string ?? o["source"]?.object?["path"]?.string ?? o["source"]?.object?["name"]?.string
                pendingNote = "Unsaved work on \(name.map { ($0 as NSString).lastPathComponent } ?? "a scene") is kept, but its file is missing — put it back and relaunch."
            }
        }
        collectBlobs()
        return any
    }

    private static func restore(id: String, record o: JSONObject, fallback: Bool) -> Bool {
        guard let src = o["source"]?.object, let url = resolve(src) else { return false }
        let look = o["look"].map { JSONCodec.serialize($0) }
        let edited = o["edited"]?.bool ?? false
        let note = fallback ? "Recovered unsaved work (from the snapshot before the latest) — Rendre stopped without quitting."
                            : "Recovered unsaved work — Rendre stopped without quitting."
        func finish(_ d: Document) {
            d.autosave = try? AutosaveSession(id: id)
            d.pendingOverlay = look
            d.restoredEdited = edited
            if !restoreNote { restoreNote = true; d.restoreNote = note }
            d.makeWindowControllers(); d.showWindows()
        }
        if let fb = o["file"]?.object, let fileURL = resolve(fb), FileManager.default.fileExists(atPath: fileURL.path) {
            NSDocumentController.shared.openDocument(withContentsOf: fileURL, display: false) { doc, already, err in
                MainActor.assumeIsolated {
                    guard let d = doc as? Document, !already else {
                        if doc == nil { pendingNote = "Unsaved work on \(fileURL.lastPathComponent) is kept, but the file couldn’t be opened\(err.map { ": \($0.localizedDescription)" } ?? ".")" }
                        return
                    }
                    d.autosave = try? AutosaveSession(id: id)
                    // the look was composed over the record's source (an import or a swap since the last Save moves it
                    // off the file): the window saves to the file, its geometry comes from the source
                    if edited, url != fileURL, !Document.mutated("restoreOverFile") {
                        SourceStore.release(d.sourceURL)
                        d.sourceURL = url
                    }
                    // the file's batch is the newer one: a run splices every status into the file as it goes (r00000-460),
                    // so the same batch from the backup does not replace it
                    d.pendingOverlay = edited ? look.map { withFileBatch($0, from: fileURL) } : nil
                    d.restoredEdited = edited
                    if !restoreNote { restoreNote = true; d.restoreNote = note }
                    d.makeWindowControllers(); d.showWindows()
                }
            }
            return true
        }
        guard let d = try? NSDocumentController.shared.makeUntitledDocument(ofType: DocumentTypes.rendre) as? Document else { return false }
        d.sourceURL = url
        if let n = o["importedName"]?.string { d.setImportedName(n) }
        NSDocumentController.shared.addDocument(d)
        finish(d)
        return true
    }

    /// `look` with the file's own `batch` when the file carries a v2 batch (one a run kept current on disk).
    static func withFileBatch(_ look: Data, from file: URL) -> Data {
        guard !Document.mutated("batchV1"), let fb = BatchFile.read(file), fb.object?["v"]?.double ?? 0 >= 2,
              case .object(var root)? = try? JSONCodec.parse(look) else { return look }
        if var r = root["rendre"]?.object { r["batch"] = fb; root["rendre"] = .object(r) } else { root["batch"] = fb }
        return JSONCodec.serialize(.object(root))
    }

    /// A record's file reference: the bundle's boot object, a blob, or a bookmark (its last path when stale).
    static func resolve(_ s: JSONObject) -> URL? {
        switch s["kind"]?.string {
        case "bundle": return AppPaths.defaultObject
        case "blob":
            guard let n = s["name"]?.string else { return nil }
            let u = blobs.appendingPathComponent(n)
            return FileManager.default.fileExists(atPath: u.path) ? u : nil
        case "file":
            var stale = false
            if let b = s["bookmark"]?.string, let d = Data(base64Encoded: b),
               let u = try? URL(resolvingBookmarkData: d, options: [.withoutUI], relativeTo: nil, bookmarkDataIsStale: &stale) { return u }
            if let p = s["path"]?.string, FileManager.default.fileExists(atPath: p) { return URL(fileURLWithPath: p) }
            return nil
        default: return nil
        }
    }

    /// When this launch began (set in applicationWillFinishLaunching, before any file opens).
    static var launched = Date.distantFuture

    /// Blobs no stored record names any more, removed. One made this launch is kept: a file opened from Finder at launch
    /// (or reopened by restoreAll) owns its copy before its first record names it.
    static func collectBlobs() {
        let fm = FileManager.default
        guard var names = try? fm.contentsOfDirectory(atPath: blobs.path), !names.isEmpty else { return }
        if !Document.mutated("sweepFreshBlobs") {
            names = names.filter { n in
                let made = (try? blobs.appendingPathComponent(n).resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? .distantPast
                return made < launched
            }
        }
        var text = Data()
        for dir in [sessions, kept] {
            for id in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] {
                for f in ["slotA.bin", "slotB.bin", "journal.bin"] { if let d = try? Data(contentsOf: dir.appendingPathComponent(id).appendingPathComponent(f)) { text.append(d) } }
            }
        }
        for n in names where text.range(of: Data(n.utf8)) == nil { try? fm.removeItem(at: blobs.appendingPathComponent(n)) }
    }

    /// FNV-1a 64 over a file, mapped: the content hash a blob is named by.
    nonisolated static func contentHash(_ url: URL) -> String? {
        guard let d = try? Data(contentsOf: url, options: .alwaysMapped) else { return nil }
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        d.withUnsafeBytes { for b in $0 { h = (h ^ UInt64(b)) &* 0x100_0000_01b3 } }
        return String(h, radix: 16)
    }
}

extension Document {
    /// A scene Rendre wrote itself (its scene states, a restore), which goes into blobs; anything else the person chose.
    private func isOwnFile(_ u: URL) -> Bool {
        u.path.contains("/rendre-scenes-") || u.path.hasPrefix(Autosave.root.path) || u.path.hasPrefix(FileManager.default.temporaryDirectory.path)
    }

    /// The scene on the stage changed (a load finished): its source is named for the record, copied into blobs once
    /// when it is Rendre's own file, then the record is journaled.
    func autosaveSourceChanged() {
        guard Autosave.enabled, let u = sourceURL else { return }
        if autosave == nil { autosave = try? AutosaveSession(id: UUID().uuidString) }
        guard let s = autosave else { return }
        if let n = restoreNote ?? Autosave.pendingNote { restoreNote = nil; Autosave.pendingNote = nil; viewport?.flash(n, seconds: 6) }
        if restoredEdited { restoredEdited = false; updateChangeCount(.changeDone) }
        if u == AppPaths.defaultObject {
            var o = JSONObject(); o["kind"] = .string("bundle"); s.source = o
            autosaveSoon(); return
        }
        if !isOwnFile(u) || u.path.hasPrefix(Autosave.blobs.path) {
            var o = JSONObject()
            if u.path.hasPrefix(Autosave.blobs.path) {
                // a blob is named by its path under blobs (an owned source sits in its own src-<uuid> folder)
                o["kind"] = .string("blob"); o["name"] = .string(String(u.standardizedFileURL.path.dropFirst(Autosave.blobs.standardizedFileURL.path.count + 1)))
            }
            else {
                o["kind"] = .string("file"); o["path"] = .string(u.path)
                if let b = try? u.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) { o["bookmark"] = .string(b.base64EncodedString()) }
            }
            s.source = o
            autosaveSoon(); return
        }
        s.source = nil
        let blobs = Autosave.blobs
        DispatchQueue.global(qos: .utility).async {
            var name: String?
            if let h = Autosave.contentHash(u) {
                let n = h + "." + u.pathExtension, dst = blobs.appendingPathComponent(n)
                try? FileManager.default.createDirectory(at: blobs, withIntermediateDirectories: true)
                if FileManager.default.fileExists(atPath: dst.path) || (try? FileManager.default.copyItem(at: u, to: dst)) != nil { name = n }
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let name, self.sourceURL == u, let s = self.autosave else { return }
                    var o = JSONObject(); o["kind"] = .string("blob"); o["name"] = .string(name); s.source = o
                    self.autosaveSoon()
                }
            }
        }
    }

    /// A gesture: the record journals once the edits pause.
    func autosaveSoon() {
        guard Autosave.enabled, let s = autosave else { return }
        s.timer?.invalidate()
        s.timer = Timer.scheduledTimer(withTimeInterval: Autosave.debounce, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.autosaveNow() }
        }
    }

    /// The window's record (source, saved file, look) appended to its journal now; a snapshot when two minutes passed.
    func autosaveNow() {
        if let run = animRun, run.isPreview, !Self.mutated("saveWritesHeldFrame") { autosaveSoon(); return }   // the stage shows a frame, not the scene
        if movieRecording { autosaveSoon(); return }   // a movie's frame, likewise
        guard Autosave.enabled, !Self.mutated("autosaveOff"), let s = autosave, isReady, let src = s.source,
              let lookData = try? composedLook(floor: true), let base = try? RendreDocument.load(data: lookData) else { return }
        s.timer?.invalidate(); s.timer = nil
        if Self.mutated("versionOnAutosave"), hasHistoryFile, let f = fileURL { recordHistoryPoint(f) }   // red: the crash backup is no history point
        var o = JSONObject()
        o["v"] = .num(1)
        o["source"] = .object(src)
        if let f = fileURL {
            var fo = JSONObject(); fo["kind"] = .string("file"); fo["path"] = .string(f.path)
            if let b = try? f.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) { fo["bookmark"] = .string(b.base64EncodedString()) }
            o["file"] = .object(fo)
        }
        if let n = importedNameForAutosave { o["importedName"] = .string(n) }
        o["edited"] = .bool(isDocumentEdited)
        o["look"] = base.json()
        let rec = JSONCodec.serialize(.object(o))
        guard rec != s.latest else { return }
        // `latest` is what reached the disk: a failed append leaves it, and the same record is tried again
        s.core.append(rec) { ok in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { [weak self] in
                    guard let self, let s2 = self.autosave, s2 === s else { return }
                    if ok { s.latest = rec; s.failing = false; return }
                    if !s.failing { s.failing = true; self.viewport?.flash("Rendre can’t write its crash backup; it will keep trying.", seconds: 4) }
                    s.timer?.invalidate()
                    s.timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: false) { [weak self] _ in MainActor.assumeIsolated { self?.autosaveNow() } }
                }
            }
        }
        if s.snapshotted == nil || Date().timeIntervalSince(autosaveSnapshotAt ?? .distantPast) > Autosave.snapshotInterval {
            autosaveSnapshotAt = Date(); s.snapshotted = rec
            s.core.snapshotAsync(rec)
        }
    }

    /// The window closed (saved or declined, or quitting): its store goes. RENDRE_GATE_MUTATION closeKeepsStore leaves it
    /// (persist's red for quit).
    func autosaveClosed() {
        guard let s = autosave else { return }
        s.timer?.invalidate()
        if !Self.mutated("closeKeepsStore") { s.core.destroy() }
        autosave = nil
    }
}
