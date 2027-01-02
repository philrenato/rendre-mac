import AppKit
import ImageIO
import UniformTypeIdentifiers
import Metal
import simd
import RendreDoc
import RendreExact
import RendreScene
import RendreGPU
import RendreSuperimpute

/// RENDRE_TEST_SCRIPT names a JSON file: {"result": path, "actions": [{"op": ...}, ...]}. The app
/// runs the actions in order on launch through the same calls its menus and drop target make, writes
/// one record per action to `result`, then exits. Ops:
///   historyState · revertTo {item: opened|saved|v0|v1…} (File › Revert To)
///   new · open {path} · close · saveAs {path} · saveImage {path, samples} · revert · drop {path}
///   orbit {dx, dy} · probeSavePanel · probeImagePanel (open the menu's panel, record its proposed name, cancel)
///   idmap {path} (idBuf as little-endian uint32, part + 1 per pixel) · select {atPart: rank} (clicks the pixel
///   nearest the centroid of the rank-th largest part on screen, 0 = largest, Floor excluded) · selectEmpty
///   applyMaterial {name} (the drawer's click path) · dropMaterial {name, atPart} (the viewport's drop path)
///   undo · redo · search {text} · waitSwatch {name} · selectFloor (clicks a Floor pixel)
///   waitVisibleSwatches · windowShot {path, samples}
///   showTab {name: environment|materials} · setEnvironment {name: slug or name} (the drawer's click path)
///   dragEnv {field: rot|height|intensity, values: [...]} (live values, released on the last) · typeEnv {field, text}
///   toggleBehind · waitEnvThumbs · cycleEnvironments {samples} (clicks every studio in drawer order; records the
///   dome size and the presented image's mean per studio)
///   Synthesized input, delivered through NSWindow.sendEvent at the control's place in the window (each is a
///   press, moves and a release unless noted): realClickTab {name} · realSelect {atPart} (a click in the viewport) ·
///   realSwatchClick {name} · realSwatchDrag {name, atPart} · realEnvClick {name} · realOrbit {dx, dy, steps} ·
///   realSliderDrag {field, to, steps} · realSliderScroll {field, ticks} (scroll-wheel events over the slider) ·
///   realTooltips {on} (clicks the Preferences checkbox until it reads `on`) · tooltipCensus (toolTip counts on
///   the nav column, the visible swatches, the studio tiles and the edge tabs) · realDoubleClickPart {atPart} ·
///   realSwatchDoubleClick {name} · realEditorSliderDrag {field, to (a value), steps} · realEditorType {field, text}
///   (a click at the field's right end, backspaces, the text and Return as key events) · realEditorReset ·
///   editorRecord (the editor's record, its visible sliders, its kind and the rows the kind shows) · editorKind {kind} (the Kind
///   menu picked) · drawerKinds {filter} (the drawer's kind headers and swatches) · waitPreview {path} (the next editor preview render, saved as a PNG)
///   renderStill {path, longEdge, aspect, samples, denoise, transparent, format, ids, traced, aov, viewportIds,
///   guideFault: unsigned|network|crush, bandPixels} (Document.startStill; records the result) · stillSheet {path, sheetShot, progressShot,
///   progressShotAt} (the stage's Render button → sheet → Render… → save panel → progress over the stage, an orbit during it) ·
///   stopStill {path, longEdge, samples, after} (presses the stage's Stop)
///   waitScene (a scene change's reload) · menu {path: "Menu/Item", probe, lenient} (validated and sent along the document
///   window's responder chain; probe only records title, key and state) · menuAudit (every menu item, its target and
///   validation) · helpSearch {text} · helpOpen {topic, search, shot} · helpState · helpPress {index | (Show Me), hold, shot}
///   · helpExcerpts · tooltipAudit · partsState · abState {path} (the A / B overlay
///   drawn to a PNG) · waitAB {phase} · abDrag {to} · key {code} · chrome (title bar wordmark and build, the panel's rows)
///   · press {control} (a click with no settling delay) · lensDrag {atPart | x, y} · lensState · lensIds {path} · lensSlide {to}
///   · realEnvDrag {name, toLens | x, y} · realSwatchDrag {name, toLens} (onto the lens)
///   · autosaveState · autosaveCrash (stopping without quitting) · quit (Rendre › Quit, then answer) · autosaveLaunch (the launch path: restore, else File › New)
///   · closeWindow {answer} (the close button; the save sheet's buttons recorded, `answer` pressed)
///   · lensFrame (the lens at nine places in the stage area: panel rect, outline crossings and kind)
///   · exState (Explodre: solve, motion, transforms, panel, words, rest bytes, subject extent) · exFrame {ts} (an open shot
///   scrubbed to each t: extent in the safe box and the explode channel) · exAim {part, dx, dy, select} (a click on the
///   part, then a drag from it: camera, selection, the part's center on the stage before and after)
///   · about {do: open|state|licenses|licensesState|text|close|prefs} (About Rendre and its licenses window; TestScript+About.swift)
///   · wriggler {do: open|wait|eval|close|state, …} (the Wriggler link and its window's page; TestScript+Wriggler.swift)
///   · drawerScroll {to: bottom|top} (wheel ticks over the materials grid) · drawerSwatches {wait} (shown cells, blank ones)
/// Script windows ignore the pointer and keep their size, so nothing outside the script moves the scene.
/// Every restart resets the frame counter in a script run (Viewport.resetSeedOnRestart), so renders compare bit for bit.
/// saveImage also writes `<path>.viewport.bgra`: the present image drawn by the viewport's blit at
/// drawable size, the bytes the window shows.
@MainActor
final class TestScript {
    /// Help Viewer was not running when helpBook opened the book, so the run quits it afterwards.
    static var startedHelpViewer = false
    nonisolated static var path: String? {
        let p = AppPaths.env("RENDRE_TEST_SCRIPT") ?? ""
        return p.isEmpty ? nil : p
    }

    var current: Document? { didSet { RevertMenuSource.shared.scriptDocument = current } }
    /// The stored Show tooltips value before the script ran; restored on exit.
    private let tooltipsAtStart = UserDefaults.standard.object(forKey: Prefs.tooltipsKey)
    private var steps: [[String: Any]] = []
    private var resultPath = ""

    /// A script run stays out of the way: every window sits just above the desktop, under every other app's windows
    /// (screencapture -l reads a covered window's own contents), and App Nap is held off so a covered viewport keeps
    /// tracing. RENDRE_SCRIPT_SHOW=1 leaves the windows at their own levels.
    nonisolated(unsafe) private static var noNap: NSObjectProtocol?
    static func keepBehind() {
        guard AppPaths.env("RENDRE_SCRIPT_SHOW") != "1" else { return }
        noNap = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical], reason: "script run")
        let behind = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 1)
        NotificationCenter.default.addObserver(forName: NSWindow.didUpdateNotification, object: nil, queue: .main) { n in
            nonisolated(unsafe) let sent = n.object   // delivered on the main queue
            MainActor.assumeIsolated {
                if let w = sent as? NSWindow, w.level != behind { w.level = behind }
            }
        }
    }

    static func run(_ path: String) {
        let t = TestScript()
        Viewport.resetSeedOnRestart = true
        installPressedButtons()
        Task { @MainActor in await t.execute(path) }
    }

    private func execute(_ path: String) async {
        resultPath = path + ".result.json"
        var allOK = true
        do {
            let data = try Data(contentsOf: URL(fileURLWithPath: path))
            guard let o = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw TestError("script is not an object") }
            if let r = o["result"] as? String { resultPath = r }
            Viewport.sampleCap = o["sampleCap"] as? Int
            for a in o["actions"] as? [[String: Any]] ?? [] {
                var rec: [String: Any] = ["op": a["op"] as? String ?? "?"]
                do {
                    let stepStart = Date()
                    try await perform(a, &rec)
                    rec["ms"] = Date().timeIntervalSince(stepStart) * 1000
                    // a picture being read off the main thread lands before the next step looks
                    if let d = current, d.imageLoads > 0 || d.imports > 0 { try await waitUntil(120, "the picture or import to land") { d.imageLoads == 0 && d.imports == 0 } }
                    rec["ok"] = true
                } catch where a["mayFail"] as? Bool == true {
                    // a red step: its failure is the result, and the script goes on
                    rec["ok"] = true; rec["failed"] = true; rec["error"] = "\(error)"
                } catch {
                    rec["ok"] = false; rec["error"] = "\(error)"; allOK = false
                }
                if let d = current { rec["doc"] = describe(d) }
                rec["documents"] = NSDocumentController.shared.documents.count
                steps.append(rec)
                if rec["ok"] as? Bool != true { break }
            }
        } catch {
            steps.append(["op": "script", "ok": false, "error": "\(error)"]); allOK = false
        }
        if let v = tooltipsAtStart { UserDefaults.standard.set(v, forKey: Prefs.tooltipsKey) } else { UserDefaults.standard.removeObject(forKey: Prefs.tooltipsKey) }
        writeResult(ok: allOK, steps)
        exit(allOK ? 0 : 1)
    }

    private func writeResult(ok: Bool, _ s: [[String: Any]]) {
        if let d = try? JSONSerialization.data(withJSONObject: ["ok": ok, "steps": s] as [String: Any], options: [.prettyPrinted, .sortedKeys]) {
            try? d.write(to: URL(fileURLWithPath: resultPath))
        }
    }

    struct TestError: Error, CustomStringConvertible { let description: String; init(_ s: String) { description = s } }

    func doc() throws -> Document {
        guard let d = current else { throw TestError("no current document") }
        return d
    }

    private func str2(_ a: [String: Any], _ k: String) throws -> String {
        guard let v = a[k] as? String else { throw TestError("missing \(k)") }
        return v
    }

    private func url(_ a: [String: Any]) throws -> URL {
        guard let p = a["path"] as? String else { throw TestError("missing path") }
        return URL(fileURLWithPath: p)
    }

    /// Drives the viewport by hand as well as by its display link, so frames advance with the
    /// display asleep or the window occluded.
    func waitUntil(_ seconds: Double, _ what: String, _ cond: () -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while !cond() {
            if Date() > end { throw TestError("timed out waiting for \(what)") }
            current?.viewport?.draw()
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    func ready(_ d: Document) async throws {
        for w in d.windowControllers.compactMap(\.window) { w.ignoresMouseEvents = true; w.styleMask.remove(.resizable) }
        try await Task.sleep(nanoseconds: 50_000_000)
        try await waitUntil(180, "the scene to load") { d.isReady || d.loadFailure != nil }
        if let m = d.loadFailure { d.loadFailure = nil; throw TestError("could not open: \(m)") }
    }

    /// The part a `looks` hide took from under the lens.
    private var lensHiddenPart = -1

    private func perform(_ a: [String: Any], _ rec: inout [String: Any]) async throws {
        switch a["op"] as? String {
        case "open":
            let u = try url(a)
            guard FileManager.default.fileExists(atPath: u.path) else { throw TestError("no file at \(u.path)") }
            let d: Document = try await withCheckedThrowingContinuation { c in
                NSDocumentController.shared.openDocument(withContentsOf: u, display: true) { doc, _, err in
                    if let doc = doc as? Document { c.resume(returning: doc) } else { c.resume(throwing: err ?? TestError("open failed")) }
                }
            }
            current = d
            try await ready(d)
            rec["flash"] = d.viewport?.flashShown ?? ""
            rec["parts"] = d.partNames
        case "new":
            let before = Set(NSDocumentController.shared.documents.map { ObjectIdentifier($0) })
            NSDocumentController.shared.newDocument(nil)
            var made: Document?
            try await waitUntil(30, "the new document") {
                made = NSDocumentController.shared.documents.first { !before.contains(ObjectIdentifier($0)) } as? Document
                return made != nil
            }
            current = made
            try await ready(made!)
        case "autosaveState":
            // the window's store: its id, whether the directory exists, the stored sessions, its source record
            let d = try doc()
            d.autosaveNow(); d.autosave?.core.flush()
            rec["session"] = d.autosave?.id ?? ""
            rec["stored"] = Autosave.storedSessions()
            rec["source"] = d.autosave?.source.map { o in Dictionary(uniqueKeysWithValues: o.entries.compactMap { k, v in v.string.map { (k, $0) } }) } ?? [:]
            rec["sourceURL"] = d.sourceURL?.path ?? ""
        case "replaceFile":
            // a file changed behind Rendre's back: removed, or replaced by `with`
            let u = try url(a)
            try? FileManager.default.removeItem(at: u)
            if let w = a["with"] as? String { try FileManager.default.copyItem(at: URL(fileURLWithPath: w), to: u) }
        case "importNow":
            // Import of `path` (append, or replace with "replace": true), waited until the merged scene shows
            let d = try doc(), u = try url(a)
            d.importFile(u, mode: a["mode"] as? String == "update" ? .update : a["replace"] as? Bool == true ? .replace : .append)
            try await waitUntil(120, "the import") { d.imports == 0 && d.sourceURL?.path.contains("/rendre-scenes-") == true }
            try await ready(d)
            // the import's undo group closes with its event, as a menu choice's does
            closeUndoGroup()
            try await waitUntil(5, "the import marked edited") { d.isDocumentEdited }
            // the crash backup names the merged scene once its copy into blobs lands
            if Autosave.enabled { try await waitUntil(30, "the record source") { d.autosave?.source != nil } }
            rec["parts"] = d.partNames
            rec["triangles"] = d.viewport?.renderer?.scene.triangleCount ?? -1
            rec["flash"] = d.viewport?.flashText ?? ""
        case "linkSend":
            // a .rendrelink opened as Finder opens one (NSDocumentController), waited until it is applied or refused; the
            // window it landed in becomes the script's document
            let u = try url(a), applied0 = LinkRouter.applied, refused0 = LinkRouter.refused
            let docs0 = NSDocumentController.shared.documents.count
            NSDocumentController.shared.openDocument(withContentsOf: u, display: true) { _, _, _ in }
            try await waitUntil(a["seconds"] as? Double ?? 180, "the send") { LinkRouter.applied > applied0 || LinkRouter.refused > refused0 }
            try await linkSettled(&rec, docs0: docs0, refused: LinkRouter.refused > refused0)
        case "linkWait":
            // a send that came with the launch (argv or an open event): waited until one is applied or refused
            try await waitUntil(a["seconds"] as? Double ?? 180, "the launch's send") { LinkRouter.applied > 0 || LinkRouter.refused > 0 }
            try await linkSettled(&rec, docs0: 0, refused: LinkRouter.refused > 0)
        case "linkDuringStill":
            // a still started, a send opened while it renders (it waits, said in one sentence), the still finished, then
            // the send applied
            let d = try doc(), u = try url(a), out = try str2(a, "still")
            var st = d.stillSettings
            st.longEdge = a["longEdge"] as? Int ?? 960; st.samples = a["samples"] as? Int ?? 256; st.denoise = false
            var outcome: Result<StillResult, Error>?
            d.startStill(st, to: URL(fileURLWithPath: out), debug: StillDebug()) { outcome = $0 }
            try await waitUntil(30, "the still to start") { d.jobRunning }
            let applied0 = LinkRouter.applied, parts0 = d.partNames
            NSDocumentController.shared.openDocument(withContentsOf: u, display: true) { _, _, _ in }
            try await Task.sleep(nanoseconds: 1_500_000_000)
            rec["waitingFlash"] = d.viewport?.flashShown ?? ""
            rec["pendingWhileRendering"] = d.pendingLink != nil
            rec["appliedWhileRendering"] = LinkRouter.applied > applied0 || d.partNames != parts0
            rec["stillRunning"] = d.jobRunning
            try await waitUntil(900, "the still") { outcome != nil }
            rec["still"] = (try? outcome!.get()) != nil
            try await waitUntil(120, "the send after the still") { LinkRouter.applied > applied0 }
            try await linkSettled(&rec, docs0: NSDocumentController.shared.documents.count, refused: false)
        case "linkState":
            rec["docs"] = NSDocumentController.shared.documents.count
            rec["linkIds"] = NSDocumentController.shared.documents.compactMap { ($0 as? Document)?.linkId }
            rec["applied"] = LinkRouter.applied; rec["refused"] = LinkRouter.refused; rec["lastRefusal"] = LinkRouter.lastRefusal ?? ""
            if let d = current { rec["parts"] = d.partNames; rec["fileURL"] = d.fileURL?.path ?? ""; rec["message"] = d.sceneMessage ?? d.lastSceneMessage ?? "" }
        case "imageRace":
            // two pictures put on the largest part at once (`slow` first, a large file, then `fast`), or `slow` then a
            // swap to `scene` while it is read; reports the picture the part wears once every read is done
            let d = try doc()
            let pi = try await partPoint(d, rank: 0).0
            d.applyImage(URL(fileURLWithPath: try str2(a, "slow")), to: pi)
            if let sc = a["scene"] as? String {
                d.commitSwap(to: URL(fileURLWithPath: sc), back: try d.currentSceneFile(), actionName: "Load Scene", message: nil)
            } else {
                d.applyImage(URL(fileURLWithPath: try str2(a, "fast")), to: pi)
            }
            try await waitUntil(120, "the reads") { d.imageLoads == 0 }
            try await ready(d)
            let tid = d.effectiveRecord(pi)?.sub("tex")?.string("id")
            rec["image"] = d.textures.first { $0.id == tid }?.name ?? ""
            rec["textures"] = d.textures.map(\.name)
        case "importWithEdit":
            // Import of `path` (append), and while it is read the dome turned 90° (one undo step); reports the dome after
            let d = try doc(), u = try url(a)
            d.importFile(u, mode: .append)
            var e = d.env; e.rot = (e.rot + 90).truncatingRemainder(dividingBy: 360)
            d.envEdited(e, final: true)
            closeUndoGroup()
            rec["rotAsked"] = e.rot
            try await waitUntil(120, "the import") { d.imports == 0 && d.sourceURL?.path.contains("/rendre-scenes-") == true }
            try await ready(d)
            rec["rotAfter"] = d.env.rot
            rec["parts"] = d.partNames
        case "animDrawer":
            // the ANIMATION drawer open or shut as asked (the click toggles a remembered state)
            let d = try doc()
            // a scene still loading puts the film's settings back to the file's: the drawer is driven once the scene is up
            try await waitUntil(120, "the scene to load") { d.isReady && d.imports == 0 }
            d.viewport?.controls.setAnimationOpen(a["open"] as? Bool ?? true)
            try await Task.sleep(nanoseconds: 600_000_000)   // the drawer lays out before a control in it is driven
        case "paintCount":
            rec["paint"] = (try doc()).capturePaint().map { $0.tris.count + $0.logs.count } ?? 0
        case "batchTrackSeconds":
            rec["seconds"] = Document.lastBatchTrackSeconds; rec["mats"] = Document.lastBatchMats
        case "batchAddAnim":
            let d = try doc()
            d.batchAddAnim()
        case "setFilmDenoise":
            let d = try doc()
            d.setFilmDenoise(a["on"] as? Bool ?? true)
        case "batchAddStill":
            // + Batch from Render Still with these options (`format`, `mattes`, `longEdge`, `samples`)
            let d = try doc()
            var st = d.stillSettings
            if let f = (a["format"] as? String).flatMap(StillFormat.init(rawValue:)) { st.format = f }
            st.mattes = a["mattes"] as? Bool ?? false
            if let v = a["longEdge"] as? Int { st.longEdge = v }
            if let v = a["aspect"] as? Double { st.aspect = v }
            if let v = a["samples"] as? Int { st.samples = v }
            if let v = a["denoise"] as? Bool { st.denoise = v }
            if let v = a["transparent"] as? Bool { st.transparent = v }
            if let v = a["catcher"] as? Bool { st.shadowCatcher = v }
            if let v = a["accurate"] as? Bool { st.shadowAccurate = v }
            d.stillSettings = st
            // `label`: the item's name, as a scene named so would give it (two items of one name collide into -2)
            if let l = a["label"] as? String, let snap = d.currentSnapshot() { d.batchAddStill(snapshot: snap, label: l, announce: true) }
            else { d.batchAddStill() }
        case "jobsOffered":
            // what a person can start now: Render Still, a contact sheet, Start Batch (menu validation), and whether a
            // contact sheet asked for anyway starts
            let d = try doc()
            func ok(_ sel: Selector) -> Bool { let m = NSMenuItem(title: "", action: sel, keyEquivalent: ""); return d.validateUserInterfaceItem(m) }
            rec["renderStill"] = ok(#selector(Document.renderStill(_:)))
            rec["contactSheet"] = ok(#selector(Document.contactSheetStudios(_:)))
            rec["startBatch"] = ok(#selector(Document.startBatchMenu(_:)))
            Document.scriptContactURL = FileManager.default.temporaryDirectory.appendingPathComponent("rendre-jobs-sheet.png")
            Document.contactSamples = 4
            d.contactSheetStudios(nil)
            try await Task.sleep(nanoseconds: 300_000_000)
            rec["contactStarted"] = d.contactRunning
            try await waitUntil(600, "a contact sheet asked for anyway") { !d.contactRunning }
            Document.scriptContactURL = nil; Document.contactSamples = nil
        case "exact3dm":
            // Preferences › Exact surfaces in this run (never the user's)
            if let on = a["on"] as? Bool { Prefs.scriptExact3dm = on }
            rec["on"] = Prefs.exact3dm
        case "viewCut":
            // the view cut in this run (off under a script until asked for), and Surface accuracy
            if let on = a["on"] as? Bool { Prefs.scriptViewCut = on }
            if let px = a["px"] as? Double { Prefs.scriptSurfacePx = px }
            rec["on"] = Prefs.viewCut; rec["px"] = Prefs.surfacePx
        case "setBackground":
            // the background colour as the double-click's colour well sets it
            let d = try doc()
            guard let c = a["rgb"] as? [Double], c.count == 3 else { throw TestError("setBackground needs rgb") }
            d.backgroundEdited(c)
            try await Task.sleep(nanoseconds: 600_000_000)
            try await afterEdit(d, &rec)
        case "pipelineCache":
            // the binary-archive cache of compiled pipelines for the GPU Rendre draws with (nil counts where it is off)
            if let dev = GPUContext.preferredDevice(), let c = PipelineCache.forDevice(dev) {
                rec["on"] = true; rec["hits"] = c.hits; rec["misses"] = c.misses; rec["failures"] = c.failures; rec["file"] = c.fileURL.path
            } else { rec["on"] = false }
        case "recutStats":
            // checks that reached the cutter, times "Refining surfaces…" was shown; `delay` sets the cutter's pause, `reset` zeroes
            let d = try doc()
            if let v = a["delay"] as? Double { RecutState.scriptDelay = v }
            if a["reset"] as? Bool == true { d.recut.checks = 0; d.recut.pillShown = 0 }
            rec["checks"] = d.recut.checks; rec["pillShown"] = d.recut.pillShown; rec["count"] = d.recut.count; rec["inFlight"] = d.recut.inFlight
        case "waitRecut":
            // until `count` cuts have been swapped in and none is under way (or `quiet` seconds pass with none, when
            // asked: a camera move inside the hysteresis cuts nothing)
            let d = try doc(), n = a["count"] as? Int ?? 1
            if let q = a["quiet"] as? Double {
                try await Task.sleep(nanoseconds: UInt64(q * 1e9))
                try await waitUntil(120, "the view cut to finish") { !d.recut.inFlight && d.recut.timer?.isValid != true }
            } else {
                let limit = a["seconds"] as? Double ?? 120
                if a["soft"] as? Bool == true {
                    let t0 = Date()
                    while !(d.recut.count >= n && !d.recut.inFlight) && Date().timeIntervalSince(t0) < limit { try await Task.sleep(nanoseconds: 100_000_000) }
                    rec["inFlight"] = d.recut.inFlight
                } else { try await waitUntil(limit, "\(n) view cuts") { d.recut.count >= n && !d.recut.inFlight } }
            }
            rec["count"] = d.recut.count; rec["seconds"] = d.recut.seconds; rec["swapSeconds"] = d.recut.swapSeconds; rec["scale"] = d.recut.scale
            rec["stillCut"] = d.recut.stillCut
        case "exactState":
            // per exact part: triangles drawn, whether a view cut is drawn, its finest chord, and (measure) the drawn
            // cut's worst sample as the camera sees it, in pixels
            let d = try doc()
            guard let vp = d.viewport, let r = vp.renderer, vp.camera != nil else { throw TestError("no renderer") }
            guard let base = d.recut.base else { rec["parts"] = [[String: Any]](); rec["count"] = 0; rec["triangles"] = r.scene.triangleCount; break }
            if d.recut.cutter == nil { d.recut.cutter = try ViewCutter(bundle: AppPaths.centinaBundle) }
            let cutter = d.recut.cutter!
            let measure = a["measure"] as? Bool ?? false
            // measured as the cut is asked: the view's own field and height
            guard let ask = d.recutAsk() else { throw TestError("no view") }
            let ds = vp.drawableSize
            var parts: [[String: Any]] = []
            for (pi, body) in base.exact.sorted(by: { $0.key < $1.key }) {
                var o: [String: Any] = ["part": pi, "name": pi < d.partNames.count ? d.partNames[pi] : "",
                                        "tris": r.scene.paintCorners(part: pi).tris.count, "viewCut": d.recut.drawn[pi] != nil, "hash": body.key]
                let drawn = d.recut.drawn[pi] ?? (Array(repeating: body.chord, count: body.faces), Array(repeating: 15, count: body.faces))
                o["minChord"] = drawn.chord.min() ?? 0
                o["coarsest"] = (drawn.chord.max() ?? 0) / body.chord   // over 1: coarser than the import's cut
                if measure {
                    let view = d.recutView(pi, body, camera: ask.camera, height: ask.height, aspect: ask.aspect)
                    let m = try cutter.queue.sync { try cutter.measure(key: body.key, body: body.json, view: view, drawn: drawn) }
                    o["worstPx"] = m.worstPx; o["worstChord"] = m.worstChord; o["samples"] = m.samples; o["measuredTris"] = m.triangles
                }
                parts.append(o)
            }
            rec["parts"] = parts
            rec["triangles"] = r.scene.triangleCount; rec["count"] = d.recut.count; rec["scale"] = d.recut.scale; rec["seconds"] = d.recut.seconds
            rec["height"] = Double(ds.height)
        case "templates":
            // the rules imports apply in this run (never the user's), as [{match, mat}]
            if let r = a["rules"] as? [[String: String]] {
                MaterialTemplates.script = r.compactMap { d in d["match"].flatMap { m in d["mat"].map { MaterialTemplates.Rule(match: m, material: $0) } } }
            }
            rec["rules"] = MaterialTemplates.rules.map { ["match": $0.match, "mat": $0.material] }
        case "saveTemplate":
            // Save These as a Template on the window's scene; the rules after
            let d = try doc()
            rec["wrote"] = TemplatesSection.saveTemplate(from: d)
            rec["rules"] = MaterialTemplates.rules.map { ["match": $0.match, "mat": $0.material] }
        case "partMaterials":
            // per import: its name, the material's name and fields, whether it is an edited copy, and where it came from
            let d = try doc()
            guard let r = d.viewport?.renderer else { throw TestError("no scene") }
            rec["parts"] = (0 ..< r.scene.partCount).filter { $0 != r.scene.groundPart }.map { pi -> [String: Any] in
                let m = d.effectiveRecord(pi)
                return ["name": pi < d.partNames.count ? d.partNames[pi] : "", "material": m?.string("name") ?? "",
                        "base": (m?.vec("base") ?? []).map { MatRecord.at([$0], 0) }, "metallic": m?.num("metallic", 0) ?? 0, "rough": m?.num("rough", 0.5) ?? 0.5,
                        "trans": m?.num("trans", 0) ?? 0, "edited": d.partMaterial(pi).override != nil, "from": d.materialFrom(pi) ?? "",
                        "exact": pi < d.partExact.count && d.partExact[pi]]
            }
        case "selection":
            // the selection set (Document+Selection): the selected parts, the primary, the raw set
            let d = try doc()
            rec["selection"] = d.selection(); rec["primary"] = d.viewport?.selectedPart ?? -1; rec["picked"] = d.groupPick.sorted()
        case "partsMaterials":
            // every part's look: library row, the assignment Save writes, an override, its link (nil: none)
            let d = try doc()
            let n = d.viewport?.renderer?.scene.partCount ?? 0
            rec["parts"] = (0 ..< n).map { pi -> [String: Any] in
                let pm = d.partMaterial(pi)
                return ["libRow": pm.libRow, "assigned": pm.assigned ?? -1, "override": pm.override != nil, "link": d.partLink[pi] ?? "",
                        "phantom": d.effectiveRecord(pi)?.num("phantom", 0) ?? 0, "visible": d.isPartVisible(pi)]
            }
            rec["undoName"] = d.undoManager?.undoActionName ?? ""
        case "chooserState":
            // the Separate / Linked chooser: showing, its line, its note, the remembered and the focused choice, inside the window
            let d = try doc()
            guard let c = d.chooser, let t = d.chooserTarget else { rec["showing"] = false; break }
            rec["showing"] = c.superview != nil
            rec["title"] = c.title.stringValue; rec["note"] = c.note?.stringValue ?? ""
            rec["preferred"] = c.preferred == .linked ? "linked" : "separate"; rec["focused"] = c.focused == .linked ? "linked" : "separate"
            rec["parts"] = t.parts; rec["material"] = t.material
            rec["firstResponder"] = c.window?.firstResponder === c
            if let cv = c.window?.contentView { rec["inside"] = cv.bounds.contains(c.convert(c.bounds, to: cv)) }
        case "chooserPress":
            // a real click on the chooser's Separate or Linked button
            let d = try doc(), w = try window(d)
            guard let c = d.chooser else { throw TestError("no chooser showing") }
            let b = a["mode"] as? String == "linked" ? c.linked : c.separate
            try await press(w, [b.convert(NSPoint(x: b.bounds.midX, y: b.bounds.midY), to: nil)])
            try await Task.sleep(nanoseconds: 200_000_000)
            closeUndoGroup()
        case "materialState":
            // part `part`'s look: its row (and whether this window has that row, and whether it is a scene's own), the
            // record it wears, as JSON
            let d = try doc(), pi = a["part"] as? Int ?? 0
            let pm = d.partMaterial(pi), libCount = Swatches.shared.catalog?.library.materials.count ?? 0
            rec["libRow"] = pm.libRow; rec["rowHere"] = pm.libRow >= 0 && pm.libRow < d.matRows.count; rec["sceneRow"] = pm.libRow >= libCount
            let enc = JSONEncoder(); enc.outputFormatting = .sortedKeys
            if let m = d.effectiveRecord(pi), let j = try? enc.encode(m.fields), let t = String(data: j, encoding: .utf8) { rec["record"] = t }
        case "copySceneMaterial":
            // Copy Material on the first part wearing its scene's own row (as it is, no override); its record as JSON
            let d = try doc(), libCount = Swatches.shared.catalog?.library.materials.count ?? 0
            guard let pi = (0 ..< max(0, (d.viewport?.renderer?.scene.partCount ?? 1) - 1)).first(where: { d.partMaterial($0).libRow >= libCount && d.partMaterial($0).override == nil })
            else { throw TestError("no part wears a scene row") }
            d.copyMaterial(pi)
            let enc = JSONEncoder(); enc.outputFormatting = .sortedKeys
            rec["part"] = pi
            if let m = d.effectiveRecord(pi), let j = try? enc.encode(m.fields), let t = String(data: j, encoding: .utf8) { rec["record"] = t }
        case "pasteMaterial":
            let d = try doc()
            d.pasteMaterial(a["part"] as? Int ?? 0)
            closeUndoGroup()
        case "copyMaterial":
            // the part menu's Copy Material on part `part` (-1: the Floor)
            let d = try doc()
            guard let r = d.viewport?.renderer else { throw TestError("no scene") }
            let pi = a["part"] as? Int ?? 0
            d.copyMaterial(pi < 0 ? r.scene.groundPart : pi)
        case "resetPartMaterial":
            let d = try doc()
            d.resetPartMaterial(a["part"] as? Int ?? 0)
            closeUndoGroup()
        case "floorState":
            // every part's row as the document names it and as the GPU reads it (its partMats word and that row's
            // floats), the record the document says it wears, and the white-floor flag
            let d = try doc()
            guard let r = d.viewport?.renderer else { throw TestError("no scene") }
            rec["groundPart"] = r.scene.groundPart
            rec["floorCanWhite"] = d.floorCanWhite
            rec["parts"] = (0 ..< r.scene.partCount).map { pi -> [String: Any] in
                let pm = d.partMaterial(pi), w = Int(r.scene.partWord(pi) & 0x7fff_ffff), m = d.effectiveRecord(pi)
                return ["libRow": pm.libRow, "override": pm.override != nil, "gpuRow": w,
                        "gpu": r.scene.materialRow(w).map { Double($0) },
                        "base": (m?.vec("base") ?? []).map { MatRecord.at([$0], 0) }, "name": m?.string("name") ?? "",
                        "cat": pi >= 0 && pm.libRow < d.matRows.count ? (d.matRows[pm.libRow].string("cat") ?? "") : ""]
            }
        case "reloadFreesScene":
            // a reload starts: the scene on the stage is let go at once (nothing else holds it while the next one builds)
            let d = try doc()
            weak let old = d.viewport?.renderer?.scene
            rec["hadScene"] = old != nil
            d.load()
            rec["oldFreed"] = old == nil
            try await ready(d)
        case "exBurst":
            // Explodre open, then four Pattern changes at once (each asks for a solve); then a solve started and a load of
            // `path` begun at once. Reports the most solves at once, the pattern the solve landed with, and whether
            // the loaded scene (no explode record) came up with a solve
            let d = try doc()
            d.exOpen(true)
            try await waitUntil(120, "the first solve") { !d.ex.solving }
            Document.exInFlightMost = Document.exInFlight
            for p in [Explodre.Pattern.outward, .along, .apart, .outward] { d.exSetPattern(p) }
            try await waitUntil(240, "the solves") { !d.ex.solving && Document.exInFlight == 0 }
            rec["most"] = Document.exInFlightMost
            rec["pattern"] = d.ex.pattern.rawValue; rec["solved"] = d.ex.solved != nil
            d.exSetPattern(.along)
            d.commitSwap(to: try url(a), back: try d.currentSceneFile(), actionName: "Load Scene", message: nil)
            try await ready(d)
            try await waitUntil(240, "the old solve") { Document.exInFlight == 0 }
            rec["solvedAfterLoad"] = d.ex.solved != nil
        case "sweepBlobs":
            // the launch's blob sweep, run now (before the window's first record names its source copy)
            Autosave.collectBlobs()
            let d = try doc()
            rec["sourceURL"] = d.sourceURL?.path ?? ""
            rec["sourceExists"] = d.sourceURL.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
        case "autosaveCrash":
            // Rendre stopping without quitting: what the journal holds is on disk, the run then ends without closing anything
            Autosave.flushAll()
            rec["stored"] = Autosave.storedSessions()
        case "quit":
            // Rendre › Quit: the save sheet on the edited window, its buttons, then `answer`. While the quit waits on the
            // sheet the main queue does not drain, so a timer in every run-loop mode reads and answers it; quitting
            // ends the run, so the result is written before the answer and the gate reads what is left on disk.
            let d = try doc(), w = try window(d)
            let want = a["answer"] as? String ?? "Don’t Save"
            var r = rec
            r["stored"] = Autosave.storedSessions()
            let t = Timer(timeInterval: 0.1, target: QuitSheetWatch(window: w, answer: want, rec: r, prior: steps, write: { self.writeResult(ok: $0, $1) }),
                          selector: #selector(QuitSheetWatch.tick(_:)), userInfo: nil, repeats: true)
            RunLoop.main.add(t, forMode: .common)
            RunLoop.main.add(t, forMode: .modalPanel)
            NSApp.terminate(nil)
            try await Task.sleep(nanoseconds: 10_000_000_000)
            throw TestError("still running 10 s after \(want)")
        case "autosaveLaunch":
            // the launch path: every store reopened (restoreAll), else what an untitled launch opens (File › New)
            let before = Set(NSDocumentController.shared.documents.map { ObjectIdentifier($0) })
            let found = Autosave.restoreAll()
            rec["restored"] = found
            if found {
                var made: Document?
                try await waitUntil(30, "the restored window") {
                    made = NSDocumentController.shared.documents.first { !before.contains(ObjectIdentifier($0)) } as? Document
                    return made != nil
                }
                current = made
            } else {
                NSDocumentController.shared.newDocument(nil)
                try await waitUntil(30, "the new document") {
                    current = NSDocumentController.shared.documents.first { !before.contains(ObjectIdentifier($0)) } as? Document
                    return current != nil
                }
            }
            try await ready(current!)
            try await waitUntil(10, "the record source") { current?.autosave?.source != nil }
            rec["sourceURL"] = current?.sourceURL?.path ?? ""
            rec["flash"] = current?.viewport?.flashShown ?? ""
            rec["parts"] = current?.partNames ?? []
            rec["triangles"] = current?.viewport?.renderer?.scene.triangleCount ?? -1
        case "restoreAskLaunch", "restoreAskPress", "restoreAskState":
            // crash restore asks first (RestoreAsk): launch = the launch decision (nothing opens), press = the card's real button, state = what is shown
            let before = Set(NSDocumentController.shared.documents.map { ObjectIdentifier($0) })
            if a["op"] as? String == "restoreAskLaunch" { rec["asked"] = RestoreAsk.launch() }
            if a["op"] as? String == "restoreAskPress" {
                let want = a["button"] as? String ?? "Reopen"
                guard let b = RestoreAsk.button(want) else { throw TestError("no \(want) button on the card") }
                b.performClick(nil)
                if want == "Reopen" {
                    try await waitUntil(30, "the reopened window") { NSDocumentController.shared.documents.contains { !before.contains(ObjectIdentifier($0)) } }
                    current = NSDocumentController.shared.documents.first { !before.contains(ObjectIdentifier($0)) } as? Document
                    try await ready(current!)
                    rec["flash"] = current?.viewport?.flashShown ?? ""
                    rec["edited"] = current?.isDocumentEdited ?? false
                    rec["parts"] = current?.partNames ?? []
                } else { try await Task.sleep(nanoseconds: 300_000_000) }
            }
            rec["cardShown"] = RestoreAsk.panel?.isVisible ?? false
            rec["cardButtons"] = { () -> [String] in
                @MainActor func bs(_ v: NSView) -> [String] { ((v as? NSButton).map { [$0.title] } ?? []) + v.subviews.flatMap(bs) }
                return RestoreAsk.panel?.contentView.map(bs) ?? []
            }()
            rec["listed"] = RestoreAsk.items.map { ["name": $0.name, "size": $0.size] as [String: Any] }
            rec["documents"] = NSDocumentController.shared.documents.count
            rec["stored"] = Autosave.storedSessions()
            rec["available"] = RestoreAsk.available()
        case "closeWindow":
            // the window's close button pressed (performClose): the save sheet, its message and buttons, then `answer`
            let d = try doc(), w = try window(d)
            w.performClose(nil)
            try await waitUntil(5, "the save sheet or the close") { w.attachedSheet != nil || !w.isVisible }
            if let sh = w.attachedSheet {
                func buttons(_ v: NSView) -> [NSButton] { ((v as? NSButton).map { [$0] } ?? []) + v.subviews.flatMap(buttons) }
                func texts(_ v: NSView) -> [String] { ((v as? NSTextField).map { [$0.stringValue] } ?? []) + v.subviews.flatMap(texts) }
                let bs = sh.contentView.map(buttons) ?? []
                rec["sheet"] = true
                rec["buttons"] = bs.map(\.title).filter { !$0.isEmpty }
                rec["texts"] = sh.contentView.map(texts) ?? []
                let want = a["answer"] as? String ?? "Don’t Save"
                guard let b = bs.first(where: { $0.title == want || $0.title.replacingOccurrences(of: "'", with: "’") == want }) else { throw TestError("no \(want) button: \(bs.map(\.title))") }
                b.performClick(nil)
                try await waitUntil(10, "the sheet to finish") { w.attachedSheet == nil }
                try await Task.sleep(nanoseconds: 300_000_000)
            } else { rec["sheet"] = false }
            rec["windowOpen"] = w.isVisible
            rec["stored"] = Autosave.storedSessions()
            if !w.isVisible { current = NSDocumentController.shared.documents.last as? Document }
        case "close":
            try doc().close()
            current = NSDocumentController.shared.documents.last as? Document
        case "saveAs":
            let d = try doc(), u = try url(a)
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                d.save(to: u, ofType: DocumentTypes.rendre, for: .saveAsOperation) { err in
                    if let err { c.resume(throwing: err) } else { c.resume() }
                }
            }
        case "waitVersion":
            // Save as New Version finished: the window's file and whether anything is unsaved
            let d = try doc()
            try await waitUntil(60, "the new version") { !d.savingVersion }
            rec["file"] = d.fileURL?.lastPathComponent ?? ""; rec["edited"] = d.isDocumentEdited
        case "versionPair", "versionFrom", "trashFile", "hdrWrite":
            try await filesStep(a, &rec)
        case "swapAndSave":
            // a scene swap starts loading `path`; a Save at once, then one once it shows
            let d = try doc(), u = try url(a)
            guard let o = a["out"] as? String else { throw TestError("missing out") }
            let out = URL(fileURLWithPath: o)
            d.commitSwap(to: u, back: try d.currentSceneFile(), actionName: "Load Scene", message: nil)
            rec["loadingAtSave"] = !d.isReady
            let early: Error? = await withCheckedContinuation { c in
                d.save(to: out.deletingPathExtension().appendingPathExtension("early.rendre"), ofType: DocumentTypes.rendre, for: .saveAsOperation) { c.resume(returning: $0) }
            }
            rec["earlyRefused"] = early != nil
            try await ready(d)
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                d.save(to: out, ofType: DocumentTypes.rendre, for: .saveAsOperation) { err in
                    if let err { c.resume(throwing: err) } else { c.resume() }
                }
            }
        case "orbit":
            let d = try doc()
            guard let vp = d.viewport, var c = vp.camera else { throw TestError("no camera") }
            c.orbit(dx: a["dx"] as? Double ?? 60, dy: a["dy"] as? Double ?? 0, height: Double(max(vp.bounds.height, 1)))
            vp.camera = c
            d.cameraSettled()
            // A gesture ends inside an event, and the undo group it opened closes when that event's
            // pass ends; one posted event gives this call the same close.
            if let e = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0,
                                          windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0) {
                NSApp.postEvent(e, atStart: false)
            }
            try await Task.sleep(nanoseconds: 100_000_000)
            rec["edited"] = d.isDocumentEdited
            rec["undoGroupOpen"] = (d.undoManager?.groupingLevel ?? 0) > 0
        case "historyState":
            // File › Revert To as opened: each row's id, title and enabled (as the menu bar validates it), the saves
            // kept for this file, the opened copy, whether the last revert asked, the version count
            let d = try doc()
            guard let m = MainMenu.item(id: "file.revert")?.submenu else { throw TestError("no File › Revert To") }
            m.delegate?.menuNeedsUpdate?(m)
            let w = d.windowControllers.first?.window
            rec["rows"] = m.items.filter { !$0.isSeparatorItem }.map { it -> [String: Any] in
                ["id": it.identifier?.rawValue ?? "", "title": it.title, "enabled": menuTarget(it, w).1]
            }
            rec["versions"] = d.historyVersions.count
            rec["openedCopy"] = d.openedCopy != nil
            rec["asked"] = d.revertAsked
            rec["otherVersionsOnDisk"] = d.fileURL.map { (NSFileVersion.otherVersionsOfItem(at: $0) ?? []).count } ?? -1
        case "revertTo":
            // a row of File › Revert To by its id suffix: opened · saved · v0 (newest save) · v1 …
            let d = try doc()
            guard let m = MainMenu.item(id: "file.revert")?.submenu, let w = d.windowControllers.first?.window else { throw TestError("no File › Revert To") }
            m.delegate?.menuNeedsUpdate?(m)
            let id = "file.revert." + (a["item"] as? String ?? "")
            guard let it = m.items.first(where: { $0.identifier?.rawValue == id }) else { throw TestError("no row \(id)") }
            let (t, en) = menuTarget(it, w)
            rec["enabled"] = en
            guard en, let t, let act = it.action else { throw TestError("\(it.title) is disabled") }
            NSApp.sendAction(act, to: t, from: it)
            try await ready(d)
            rec["edited"] = d.isDocumentEdited
            rec["asked"] = d.revertAsked
        case "revertMenuShot":
            // File › Revert To's rows open over the document window (its own popup, targets set to the document), captured
            // to `path` once drawn: the window is placed mid-screen first, so the capture holds this app's pixels
            let d = try doc(), w = try window(d)
            guard let m = MainMenu.item(id: "file.revert")?.submenu, let cv = w.contentView else { throw TestError("no File › Revert To") }
            w.setFrame(NSRect(x: 160, y: 140, width: 1100, height: 760), display: true)
            w.makeKeyAndOrderFront(nil)
            try await Task.sleep(nanoseconds: 700_000_000)
            m.delegate?.menuNeedsUpdate?(m)
            m.autoenablesItems = false
            for it in m.items where !it.isSeparatorItem { it.target = d; it.isEnabled = d.validateUserInterfaceItem(it) }
            defer { m.autoenablesItems = true }
            let at = NSPoint(x: cv.bounds.midX - 120, y: cv.bounds.midY + 80)
            let scr = w.convertToScreen(cv.convert(NSRect(origin: at, size: .zero), to: nil)).origin
            let H = NSScreen.screens.first?.frame.height ?? 0
            let shot = a["path"] as? String ?? ""
            final class Hold: @unchecked Sendable { let m: NSMenu; init(_ m: NSMenu) { self.m = m } }
            let hold = Hold(m)
            let t = Timer(timeInterval: 1.0, repeats: false) { _ in
                MainActor.assumeIsolated {
                    let m = hold.m
                    let r = NSRect(x: scr.x - 30, y: H - scr.y - 20, width: m.size.width + 60, height: m.size.height + 50)
                    let pr = Process()
                    pr.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                    pr.arguments = ["-x", "-R\(Int(r.minX)),\(Int(r.minY)),\(Int(r.width)),\(Int(r.height))", shot]
                    if (try? pr.run()) != nil { pr.waitUntilExit() }
                    m.cancelTracking()
                }
            }
            RunLoop.main.add(t, forMode: .common)
            m.popUp(positioning: nil, at: at, in: cv)
            for it in m.items { it.target = nil }
            rec["shot"] = shot
        case "revert":
            let d = try doc()
            guard let u = d.fileURL, let t = d.fileType else { throw TestError("document has no file to revert to") }
            try d.revert(toContentsOf: u, ofType: t)
            try await ready(d)
            rec["edited"] = d.isDocumentEdited
        case "saveImage":
            let d = try doc(), u = try url(a)
            guard let vp = d.viewport else { throw TestError("no viewport") }
            let n = a["samples"] as? Int ?? 32
            try await waitUntil(180, "\(n) samples") {
                vp.spp >= n && !vp.isMoving && vp.isFullResolution && d.volumeBaking == nil && !vp.presentPending
                    && (vp.lens.map { $0.spp >= min(n, vp.lensLimit) } ?? true)
            }
            vp.isPaused = true
            defer { vp.isPaused = false }
            guard let img = vp.currentImage() else { throw TestError("no image") }
            try Document.writeImage(img, to: u)
            guard let shot = vp.blitSnapshot() else { throw TestError("no viewport snapshot") }
            try Data(shot.bytes).write(to: URL(fileURLWithPath: u.path + ".viewport.bgra"))
            rec["image"] = ["width": img.width, "height": img.height]
            rec["viewport"] = ["width": shot.width, "height": shot.height]
            rec["spp"] = vp.spp
        case "drop":
            let d = try doc(), u = try url(a)
            guard let vp = d.viewport else { throw TestError("no viewport") }
            let before = Set(NSDocumentController.shared.documents.map { ObjectIdentifier($0) })
            let pb = NSPasteboard(name: NSPasteboard.Name("design.renato.rendre.test-drop"))
            pb.clearContents()
            pb.writeObjects([u as NSURL])
            let retouch = AfterImageRetouch.open.count
            guard vp.openDropped(pb) else { throw TestError("the drop was refused") }
            // the file lands on this stage (a scene reload), or a window opens (a retouch window, a sheet asks first)
            try await Task.sleep(nanoseconds: 100_000_000)
            var opened: Document?
            try await waitUntil(60, "the dropped file to land") {
                opened = NSDocumentController.shared.documents.first { !before.contains(ObjectIdentifier($0)) } as? Document
                return opened != nil || d.windowControllers.first?.window?.attachedSheet != nil || AfterImageRetouch.open.count > retouch || (d.isReady && d.imports == 0)
            }
            if let opened { current = opened; try await ready(opened) }
            if let vp = current?.viewport, current?.isReady == true { try await waitUntil(60, "a frame at rest") { vp.hasFrame && !vp.isMoving } }
            rec["inPlace"] = opened == nil
            rec["sheet"] = d.windowControllers.first?.window?.attachedSheet != nil
            rec["retouchOpened"] = AfterImageRetouch.open.count > retouch
            rec["replacedTarget"] = !NSDocumentController.shared.documents.contains { $0 === d }
        case "idmap":
            let d = try doc(), u = try url(a)
            guard let vp = d.viewport, let r = vp.renderer else { throw TestError("no viewport") }
            try await waitUntil(60, "a frame at rest") { vp.hasFrame && !vp.isMoving }
            let ids = r.idSnapshot()
            try ids.withUnsafeBytes { try Data($0).write(to: u) }
            rec["width"] = r.width; rec["height"] = r.height
        case "select":
            let d = try doc()
            guard let vp = d.viewport else { throw TestError("no viewport") }
            let (pi, pt) = try await partPoint(d, rank: a["atPart"] as? Int ?? 0, part: a["part"] as? Int)
            vp.clickSelect(at: pt)
            rec["target"] = pi; rec["selected"] = vp.selectedPart
        case "selectEmpty":
            // a plain click on a pixel no part covers (not the Floor either): nothing selected, the set cleared
            let d = try doc()
            guard let vp = d.viewport, let r = vp.renderer else { throw TestError("no viewport") }
            try await waitUntil(60, "a frame at rest") { vp.hasFrame && !vp.isMoving }
            let ids = r.idSnapshot()
            guard let k = ids.indices.first(where: { ids[$0] == 0 && $0 % r.width > 8 && $0 / r.width > 8 }), let pt = vp.point(atPixel: k % r.width, k / r.width) else { throw TestError("no empty pixel") }
            vp.clickSelect(at: pt)
            rec["selected"] = vp.selectedPart; rec["selection"] = d.selection()
        case "selectFloor":
            let d = try doc()
            guard let vp = d.viewport, let r = vp.renderer else { throw TestError("no viewport") }
            try await waitUntil(60, "a frame at rest") { vp.hasFrame && !vp.isMoving }
            let ids = r.idSnapshot()
            guard let k = ids.firstIndex(of: UInt32(r.scene.groundPart + 1)), let pt = vp.point(atPixel: k % r.width, k / r.width) else { throw TestError("no empty pixel") }
            vp.clickSelect(at: pt)
            rec["selected"] = vp.selectedPart
            rec["groundPart"] = r.scene.groundPart
        case "applyMaterial":
            let d = try doc()
            guard d.viewport != nil, let dr = d.drawer else { throw TestError("no window") }
            let mi = try material(a)
            dr.swatchClicked(mi)
            try await afterEdit(d, &rec)
            rec["material"] = mi
        case "dropMaterial":
            let d = try doc()
            guard let vp = d.viewport else { throw TestError("no viewport") }
            let mi = try material(a)
            let (pi, pt) = try await partPoint(d, rank: a["atPart"] as? Int ?? 0)
            let pb = NSPasteboard(name: NSPasteboard.Name("design.renato.rendre.test-material"))
            pb.clearContents()
            pb.setString(String(mi), forType: Viewport.materialType)
            guard vp.dropMaterial(pb, at: pt) else { throw TestError("the drop found no part") }
            try await afterEdit(d, &rec)
            rec["material"] = mi; rec["target"] = pi; rec["selected"] = vp.selectedPart; rec["selection"] = d.selection()
            // clearAfter: then a plain click on empty stage (r462 keeps the selection across a drop on another part)
            if a["clearAfter"] as? Bool == true { d.selOne(-1); rec["selectedAfterClear"] = vp.selectedPart }
        case "undo", "redo":
            let d = try doc()
            guard let um = d.undoManager else { throw TestError("no undo manager") }
            if a["op"] as? String == "undo" { um.undo() } else { um.redo() }
            try await afterEdit(d, &rec, closeGroup: false)
        case "search":
            let d = try doc()
            guard let dr = d.drawer else { throw TestError("no drawer") }
            dr.reload(filter: a["text"] as? String ?? "")
            let names = Swatches.shared.catalog?.library.materials.map(\.name) ?? []
            rec["shown"] = dr.shownMaterials.map { names[$0] }
            dr.reload(filter: "")
        case "waitSwatch":
            let mi = try material(a)
            guard let f = Swatches.shared.file(mi) else { throw TestError("no swatch key") }
            Swatches.shared.prioritize(mi)
            try await waitUntil(120, "the swatch of \(a["name"] ?? "")") { FileManager.default.fileExists(atPath: f.path) }
            rec["file"] = f.path
            rec["gpuMs"] = Swatches.shared.gpuMs
        case "waitVisibleSwatches":
            let d = try doc()
            guard let dr = d.drawer else { throw TestError("no drawer") }
            try await waitUntil(300, "the visible swatches") { dr.visibleMissing == 0 }
        case "drawerScroll":
            // mouse-wheel line ticks over the materials drawer's grid until it reaches `to` (bottom | top)
            let d = try doc(), w = try window(d)
            d.showTab(1)
            guard let dr = d.drawer else { throw TestError("no drawer") }
            try await waitUntil(5, "the drawer on screen") { !dr.isHiddenOrHasHiddenAncestor && dr.window != nil }
            let sv = dr.scrollView, down = (a["to"] as? String ?? "bottom") != "top"
            func atEnd() -> Bool {
                let b = sv.contentView.bounds, h = sv.documentView?.frame.height ?? 0
                return down ? b.maxY >= h - 1 : b.minY <= 1
            }
            let p = center(sv)
            let H = NSScreen.screens.first?.frame.height ?? 0
            var n = 0
            while !atEnd() && n < 2000 {
                guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: down ? -10 : 10, wheel2: 0, wheel3: 0) else { break }
                cg.location = CGPoint(x: p.x, y: H - p.y)   // see dragEvent
                if let e = NSEvent(cgEvent: cg) { w.sendEvent(e) }
                n += 1
                try await Task.sleep(nanoseconds: 4_000_000)
            }
            rec["events"] = n; rec["atEnd"] = atEnd()
            rec["offset"] = sv.contentView.bounds.minY; rec["height"] = sv.documentView?.frame.height ?? 0
        case "drawerSwatches":
            // the cells shown in the drawer's clip and which of them draw a blank sphere; `wait` seconds for none blank
            let d = try doc()
            guard let dr = d.drawer else { throw TestError("no drawer") }
            let names = Swatches.shared.catalog?.library.materials.map(\.name) ?? []
            let t0 = Date()
            if let s = a["wait"] as? Double {
                try? await waitUntil(s, "every shown swatch") { let p = dr.shownSwatchPictures(); return !p.isEmpty && !p.contains { $0.blank } }
            }
            let p = dr.shownSwatchPictures()
            rec["shown"] = p.map { names[$0.material] }
            rec["blank"] = p.filter(\.blank).map { names[$0.material] }
            rec["seconds"] = Date().timeIntervalSince(t0)
            rec["imagesHeld"] = Swatches.shared.heldImages
        case "windowShot":
            // screencapture of this window (title bar and drawer included); needs Screen Recording access
            let d = try doc(), u = try url(a)
            guard let w = d.windowControllers.first?.window, let vp = d.viewport else { throw TestError("no window") }
            let n = a["samples"] as? Int ?? 64
            try await waitUntil(180, "\(n) samples") {
                vp.spp >= n && !vp.isMoving && vp.isFullResolution && !vp.presentPending && (vp.lens.map { $0.spp >= min(n, vp.lensLimit) } ?? true)
            }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            p.arguments = ["-x", "-o", "-l\(w.windowNumber)", u.path]
            try p.run(); p.waitUntilExit()
            rec["status"] = Int(p.terminationStatus)
            rec["bytes"] = (try? FileManager.default.attributesOfItem(atPath: u.path)[.size] as? Int) ?? 0
        case "showTab":
            let d = try doc()
            let n = a["name"] as? String ?? ""
            guard let i = ["environment": 0, "materials": 1, "editor": 2, "batch": 3][n] else { throw TestError("no tab \(n)") }
            d.showTab(i)
            rec["envHidden"] = d.envDrawer?.isHidden; rec["materialsHidden"] = d.drawer?.isHidden
        case "setEnvironment":
            let d = try doc()
            guard let ed = d.envDrawer, let e = EnvLibrary.shared.find(a["name"] as? String ?? "") else { throw TestError("no environment \(a["name"] ?? "")") }
            ed.studioClicked(e.slug)
            try await waitUntil(60, "the environment upload") { d.environmentSettled }
            try await afterEdit(d, &rec)
        case "dragEnv":
            let d = try doc()
            guard let ed = d.envDrawer else { throw TestError("no drawer") }
            ed.drag(a["field"] as? String ?? "", to: a["values"] as? [Double] ?? [])
            try await afterEdit(d, &rec)
        case "typeEnv":
            let d = try doc()
            guard let ed = d.envDrawer else { throw TestError("no drawer") }
            ed.type(a["field"] as? String ?? "", a["text"] as? String ?? "")
            try await afterEdit(d, &rec)
        case "toggleBehind":
            let d = try doc()
            guard let ed = d.envDrawer else { throw TestError("no drawer") }
            ed.clickBehind()
            try await afterEdit(d, &rec)
        case "waitEnvThumbs":
            let d = try doc()
            guard let ed = d.envDrawer else { throw TestError("no drawer") }
            try await waitUntil(60, "the environment thumbnails") { ed.missingThumbnails.isEmpty }
            rec["count"] = ed.shownSlugs.count
        case "cycleEnvironments":
            let d = try doc()
            guard let vp = d.viewport, let ed = d.envDrawer else { throw TestError("no window") }
            let n = a["samples"] as? Int ?? 4
            var out: [[String: Any]] = []
            for slug in ed.shownSlugs {
                ed.studioClicked(slug)
                try await waitUntil(60, "\(slug) to upload") { d.environmentSettled }
                try await waitUntil(60, "\(slug) at \(n) samples") { vp.spp >= n && !vp.isMoving && vp.lastApplyMs != nil }
                guard let r = vp.renderer, let shot = vp.blitSnapshot(), let t = r.scene.tex["envTex"] else { throw TestError("no frame for \(slug)") }
                var sum = [0.0, 0.0, 0.0], finite = true
                for k in stride(from: 0, to: shot.bytes.count, by: 4) { sum[0] += Double(shot.bytes[k + 2]); sum[1] += Double(shot.bytes[k + 1]); sum[2] += Double(shot.bytes[k]) }
                let px = Double(max(1, shot.bytes.count / 4))
                // 32×20 block means: a picture fingerprint
                var blocks = [Double](repeating: 0, count: 32 * 20 * 3), cnt = [Double](repeating: 0, count: 32 * 20)
                for y in 0 ..< shot.height { for x in 0 ..< shot.width {
                    let bi = (y * 20 / shot.height) * 32 + x * 32 / shot.width, k = (y * shot.width + x) * 4
                    blocks[bi * 3] += Double(shot.bytes[k + 2]); blocks[bi * 3 + 1] += Double(shot.bytes[k + 1]); blocks[bi * 3 + 2] += Double(shot.bytes[k]); cnt[bi] += 1
                } }
                for i in blocks.indices { blocks[i] /= max(1, cnt[i / 3]) }
                if sum.contains(where: { !$0.isFinite }) { finite = false }
                out.append(["slug": slug, "env": d.env.slug, "texW": t.width, "texH": t.height, "cdfW": d.uploadedEnv?.cw ?? -1, "cdfH": d.uploadedEnv?.ch ?? -1,
                            "auxBytes": r.scene.logical["envAux"] ?? -1, "mean": sum.map { $0 / px }, "blocks": blocks, "finite": finite, "applyMs": vp.lastApplyMs ?? -1,
                            "active": ed.envState.slug == slug])
            }
            rec["environments"] = out
            rec["packMs"] = EnvLibrary.shared.packMs
        case "realClickTab":
            let d = try doc(), w = try window(d)
            guard let i = ["environment": 0, "materials": 1, "editor": 2][a["name"] as? String ?? ""], let tabs = d.tabs?.tabViews, i < tabs.count else { throw TestError("no tab") }
            try await press(w, [center(tabs[i])])
            rec["envHidden"] = d.envDrawer?.isHidden; rec["materialsHidden"] = d.drawer?.isHidden; rec["editorHidden"] = d.editor?.isHidden
        case "realSelect":
            let d = try doc(), w = try window(d)
            guard let vp = d.viewport else { throw TestError("no viewport") }
            var (pi, pt) = try await partPoint(d, rank: a["atPart"] as? Int ?? 0, aside: a["aside"] as? Bool ?? false, part: a["part"] as? Int)
            // avoidCard: the largest part whose point no stage card covers
            if a["avoidCard"] as? Bool == true, let cf = vp.card?.frame {
                var k = 0
                while cf.contains(pt) { k += 1; (pi, pt) = try await partPoint(d, rank: k) }
                rec["hit"] = hitName(w, vp.convert(pt, to: nil)); rec["cardCovers"] = cf.contains(pt)
            }
            // mods: "shift" or "command" held through the press (the selection set's ⇧/⌘-click)
            Self.scriptMods = a["mods"] as? String == "shift" ? .shift : a["mods"] as? String == "command" ? .command : []
            defer { Self.scriptMods = [] }
            try await press(w, [vp.convert(pt, to: nil)])
            rec["target"] = pi; rec["selected"] = vp.selectedPart; rec["selection"] = d.selection()
            rec["frac"] = [Double(pt.x / max(vp.bounds.width, 1)), Double(1 - pt.y / max(vp.bounds.height, 1))]
        case "realDoubleClickPart":
            let d = try doc(), w = try window(d)
            guard let vp = d.viewport else { throw TestError("no viewport") }
            let (pi, pt) = try await partPoint(d, rank: a["atPart"] as? Int ?? 0)
            let p = vp.convert(pt, to: nil)
            for n in 1 ... 2 {
                w.sendEvent(mouseEvent(.leftMouseDown, w, p, clicks: n))
                w.sendEvent(mouseEvent(.leftMouseUp, w, p, clicks: n))
            }
            try await Task.sleep(nanoseconds: 100_000_000)
            rec["target"] = pi; rec["selected"] = vp.selectedPart; rec["editorPart"] = d.editorPart
            rec["editorHidden"] = d.editor?.isHidden; rec["hit"] = hitName(w, p)
        case "realSwatchDoubleClick":
            let d = try doc(), w = try window(d)
            guard let dr = d.drawer, !dr.isHidden else { throw TestError("the materials drawer is not showing") }
            let mi = try material(a)
            guard let v = dr.swatchView(mi) else { throw TestError("no swatch view") }
            let p = center(v, y: 0.25)
            if a["posted"] as? Bool == true {
                // through the app's queue, as the hardware's would come: local event monitors (the chooser's) see them
                for n in 1 ... 2 {
                    NSApp.postEvent(mouseEvent(.leftMouseDown, w, p, clicks: n), atStart: false)
                    NSApp.postEvent(mouseEvent(.leftMouseUp, w, p, clicks: n), atStart: false)
                }
                try await Task.sleep(nanoseconds: 600_000_000)
            } else {
                for n in 1 ... 2 {
                    w.sendEvent(mouseEvent(.leftMouseDown, w, p, clicks: n))
                    w.sendEvent(mouseEvent(.leftMouseUp, w, p, clicks: n))
                }
            }
            if d.chooser != nil { rec["chooser"] = true } else { try await afterEdit(d, &rec) }
            rec["material"] = mi; rec["editorPart"] = d.editorPart; rec["editorHidden"] = d.editor?.isHidden
        case "realEditorSliderDrag":
            let d = try doc(), w = try window(d)
            guard let ed = d.editor, !ed.isHidden, let row = ed.sliders[a["field"] as? String ?? ""], !row.isHidden else { throw TestError("no editor slider showing") }
            let sl = row.slider
            row.scrollToVisible(row.bounds)
            let to = row.toPos(a["to"] as? Double ?? 0).rounded(), n = max(1, a["steps"] as? Int ?? 6)
            let from = sl.doubleValue
            w.makeKey()
            if try await dragKnob(sl, w, (0 ... n).map { from + (to - from) * Double($0) / Double(n) }) { rec["hooked"] = true }
            try await afterEdit(d, &rec)
            rec["slider"] = sl.doubleValue; rec["value"] = row.value; rec["field"] = row.field.stringValue
        case "realEditorType":
            let d = try doc(), w = try window(d)
            guard let ed = d.editor, !ed.isHidden, let row = ed.sliders[a["field"] as? String ?? ""], !row.isHidden else { throw TestError("no editor field showing") }
            row.scrollToVisible(row.bounds)
            w.makeKey()
            let f = row.field, b = f.bounds
            try await press(w, [f.convert(NSPoint(x: b.maxX - 3, y: b.midY), to: nil)])
            guard f.currentEditor() != nil else { throw TestError("the click did not focus the field") }
            func key(_ c: String, _ code: UInt16) {
                for t in [NSEvent.EventType.keyDown, .keyUp] {
                    if let e = NSEvent.keyEvent(with: t, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                windowNumber: w.windowNumber, context: nil, characters: c, charactersIgnoringModifiers: c,
                                                isARepeat: false, keyCode: code) { w.sendEvent(e) }
                }
            }
            for _ in 0 ..< 12 { key("\u{7f}", 51) }
            for ch in (a["text"] as? String ?? "") { key(String(ch), 0) }
            // named keys, plain (no modifiers): down, up, space, return
            for k in a["keys"] as? [String] ?? [] {
                switch k {
                case "down": key("\u{F701}", 125)
                case "up": key("\u{F700}", 126)
                case "space": key(" ", 49)
                case "return": key("\r", 36)
                default: throw TestError("no key \(k)")
                }
                try await Task.sleep(nanoseconds: 120_000_000)
            }
            rec["firstResponder"] = w.firstResponder.map { String(describing: type(of: $0)) } ?? ""
            rec["editorPart"] = d.editorPart; rec["selected"] = d.viewport?.selectedPart ?? -1
            key("\r", 36)
            try await afterEdit(d, &rec)
            rec["value"] = row.value; rec["field"] = f.stringValue; rec["slider"] = row.slider.doubleValue
        case "realEditorReset":
            let d = try doc(), w = try window(d)
            guard let ed = d.editor, !ed.isHidden, !ed.resetButton.isHidden else { throw TestError("no Reset showing") }
            try await press(w, [center(ed.resetButton)])
            try await afterEdit(d, &rec)
            rec["resetHidden"] = ed.resetButton.isHidden
        case "editorRecord":
            let d = try doc()
            guard let ed = d.editor else { throw TestError("no editor") }
            let enc = JSONEncoder(); enc.outputFormatting = [.sortedKeys]
            rec["record"] = (try? JSONSerialization.jsonObject(with: enc.encode(ed.record.fields))) ?? [:]
            rec["visibleSliders"] = ed.visibleSliderKeys
            rec["kind"] = ed.kind(ed.record); rec["kindRows"] = ed.visibleKindRows
            rec["kindMenu"] = ed.kindRow?.popup.titleOfSelectedItem ?? ""
            rec["editorPart"] = d.editorPart; rec["groundPart"] = d.viewport?.renderer?.scene.groundPart ?? -1
            rec["resetHidden"] = ed.resetButton.isHidden
            rec["pattern"] = ed.patternRow?.popup.titleOfSelectedItem ?? ""; rec["patternHidden"] = ed.patternRow?.isHidden ?? true
            rec["headers"] = ed.visibleHeaders
        case "editorPattern":
            // the Pattern menu, picked as a click picks it (None, Marble, Woven, Grain, Grid, Mottle, 3D print)
            let d = try doc()
            guard let ed = d.editor, let row = ed.patternRow, !row.isHidden, let k = a["pattern"] as? String, row.popup.item(withTitle: k) != nil
            else { throw TestError("no Pattern menu showing") }
            row.popup.selectItem(withTitle: k)
            if let act = row.popup.action { NSApp.sendAction(act, to: row.popup.target, from: row.popup) }
            try await afterEdit(d, &rec)
            rec["pattern"] = row.popup.titleOfSelectedItem ?? ""; rec["headers"] = ed.visibleHeaders
        case "editorKind":
            // the Kind menu, picked as a click picks it
            let d = try doc()
            guard let ed = d.editor, let pop = ed.kindRow?.popup, let k = a["kind"] as? String, pop.item(withTitle: k) != nil else { throw TestError("no Kind menu") }
            pop.selectItem(withTitle: k)
            if let act = pop.action { NSApp.sendAction(act, to: pop.target, from: pop) }
            try await afterEdit(d, &rec)
            rec["kind"] = ed.kind(ed.record); rec["kindRows"] = ed.visibleKindRows
        case "drawerKinds":
            // the drawer's kind headers in order and how many swatches it holds, unfiltered
            let d = try doc()
            guard let dr = d.drawer else { throw TestError("no drawer") }
            dr.reload(filter: (a["filter"] as? String) ?? "")
            rec["kinds"] = dr.shownKinds; rec["count"] = dr.shownMaterials.count
            rec["names"] = dr.shownMaterials.compactMap { Swatches.shared.catalog?.library.materials[$0].name }
            dr.reload(filter: dr.searchField.stringValue)
        case "imageState":
            // the editor's Image rows and the document's texture library
            let d = try doc()
            guard let ed = d.editor, let ir = ed.imageRow, let mr = ed.mappingRow else { throw TestError("no editor") }
            rec["choose"] = ir.choose.title; rec["clearShown"] = !ir.clear.isHidden; rec["thumb"] = !ir.thumb.isHidden && ir.thumb.image != nil
            rec["mappingShown"] = !mr.isHidden; rec["segment"] = mr.seg.selectedSegment; rec["uvEnabled"] = mr.seg.isEnabled(forSegment: 0)
            rec["flipEnabled"] = mr.flip.isEnabled; rec["flipOn"] = mr.flip.state == .on
            rec["repeatShown"] = !(ed.sliders["texScale"]?.isHidden ?? true)
            for (k, row) in [("rough", ed.roughMapRow), ("normal", ed.normalMapRow)] {
                rec[k + "Shown"] = !(row?.isHidden ?? true); rec[k + "Choose"] = row?.choose.title ?? ""
            }
            rec["library"] = d.textures.map(\.name)
            if let t = ed.record.sub("tex") {
                rec["tex"] = ["id": t.string("id") ?? "", "scale": t.num("scale", 1), "mode": t.string("mode") ?? "", "flip": MatRecord.truthy(t["flip"]),
                              "rough": t.string("rough") ?? "", "normal": t.string("normal") ?? "", "metal": MatRecord.truthy(t["metal"])]
            }
        case "volumeState":
            // the bound field (volInfo as uploaded, sdfTex's size) and the scene clock
            let d = try doc()
            rec["bakeProgressAtCall"] = d.viewport?.progressFraction ?? -1
            try await waitUntil(120, "the volume bake") { d.volumeBaking == nil }
            if let seen = d.volumeBakeSeen { rec["bakeOffMain"] = seen.offMain; rec["bakeShown"] = seen.shown }
            guard let r = d.viewport?.renderer, let b = r.scene.buf["volInfo"] else { throw TestError("no renderer") }
            rec["volInfo"] = (0 ..< 64).map { Double(b.contents().load(fromByteOffset: $0 * 4, as: Float.self)) }
            rec["fieldPart"] = r.scene.fieldPart
            if let t = r.scene.tex["sdfTex"] {
                rec["sdfSize"] = [t.width, t.height, t.depth]
                var f = [Float](repeating: 0, count: t.width * t.height * t.depth)
                try? f.withUnsafeMutableBytes { try GPUStorage.read(t, region: MTLRegionMake3D(0, 0, 0, t.width, t.height, t.depth), into: $0.baseAddress!, bytesPerRow: t.width * 4) }
                rec["sdfSum"] = f.reduce(0.0) { $0 + Double($1) }; rec["sdfInside"] = f.filter { $0 < 0 }.count
            }
            rec["volTime"] = d.volTime; rec["layerSel"] = d.editor?.layerSel ?? -1
            rec["fieldShown"] = !(d.editor?.sliders["medDissolve"]?.isHiddenOrHasHiddenAncestor ?? true)
            if let n = d.editor.flatMap({ Self.view(id: "vol.budget", in: $0) }) as? NSTextField { rec["budget"] = n.stringValue }
        case "regionDrag":
            // a real drag on the stage from (x0, y0) to (x1, y1), fractions of the view with y from the top
            let d = try doc(), w = try window(d)
            guard let vp = d.viewport else { throw TestError("no viewport") }
            try await waitUntil(60, "a frame at rest") { vp.hasFrame && !vp.isMoving && vp.isFullResolution }
            let b = vp.bounds
            func pt(_ x: Double, _ y: Double) -> NSPoint { vp.convert(NSPoint(x: b.width * x, y: b.height * (1 - y)), to: nil) }
            let x0 = a["x0"] as? Double ?? 0.3, y0 = a["y0"] as? Double ?? 0.3, x1 = a["x1"] as? Double ?? 0.6, y1 = a["y1"] as? Double ?? 0.6
            w.makeKey()
            try await press(w, (0 ... 8).map { i in let t = Double(i) / 8; return pt(x0 + (x1 - x0) * t, y0 + (y1 - y0) * t) })
            try await Task.sleep(nanoseconds: 100_000_000)
            fallthrough
        case "regionState":
            let d = try doc()
            guard let vp = d.viewport else { throw TestError("no viewport") }
            if let g = vp.region { rec["region"] = [g.x0, g.y0, g.x1, g.y1] }
            rec["armed"] = vp.regionArmed; rec["outsideSpp"] = vp.outsideSpp; rec["spp"] = vp.spp
            rec["trace"] = [vp.renderer?.width ?? 0, vp.renderer?.height ?? 0]
        case "labelTime":
            // the scene clock video labels follow, then the frame each drawn video label shows and the picture bound
            let d = try doc()
            d.setLabelTime(a["t"] as? Double ?? 0)
            rec["labelTime"] = d.labelTime
            var frames: [Int] = []
            for L in d.labels.all where !L.hidden { if let v = L.video { frames.append(d.labelVideos.frameIndex(v, at: d.labelTime) ?? -1) } }
            rec["videoFrames"] = frames
            rec["packedKey"] = d.labelPacked?.key ?? ""
            rec["atlas"] = [d.labelPacked?.width ?? 0, d.labelPacked?.height ?? 0]
            // rgba of the first drawn label's picture at (u, v) in 0...1, v down
            if let pk = d.labelPacked, pk.params.count >= 24, pk.params[0] >= 1, let pts = a["points"] as? [[Double]] {
                let r = pk.params[20 ..< 24].map { Double($0) }, W = pk.width, H = pk.height
                rec["px"] = pts.map { q -> [Int] in
                    let x = min(W - 1, max(0, Int((r[0] + (r[2] - r[0]) * q[0]) * Double(W)))), y = min(H - 1, max(0, Int((r[1] + (r[3] - r[1]) * q[1]) * Double(H))))
                    let o = (y * W + x) * 4
                    return o + 3 < pk.atlas.count ? (0 ..< 4).map { Int(pk.atlas[o + $0]) } : [-1, -1, -1, -1]
                }
            }
        case "cameraToLabel":
            // the camera on the selected label's centre along its normal, `dist` label widths away, looking at it (gates)
            let d = try doc()
            guard let vp = d.viewport, var c = vp.camera, let L = d.selectedLabel, let sel = d.labelSel else { throw TestError("no label") }
            let S = d.shownLabel(L, part: sel.part), k = a["dist"] as? Double ?? 1.5
            c.target = S.center; c.position = S.center + simd_normalize(S.normal) * (S.size * k); c.fovDegrees = a["fov"] as? Double ?? 30
            vp.camera = c
            try await Task.sleep(nanoseconds: 100_000_000)
        case "labelChapter":
            let d = try doc()
            d.jumpToChapter(a["index"] as? Int ?? 0)
            fallthrough
        case "videoState":
            let d = try doc()
            if let L = d.selectedLabel, let v = L.video {
                rec["mode"] = v.mode.rawValue; rec["keys"] = v.keys.map { [$0.t, $0.v] }; rec["time"] = v.time; rec["offset"] = v.offset; rec["rate"] = v.rate
                rec["moment"] = d.videoMoment(L) ?? -1
                rec["chapters"] = d.labelVideos.chapters(v.src).map { "\($0.name)@\($0.t)" }
            }
            if let r = d.editor?.labelRow { rec["momentField"] = r.moment.textField.stringValue; rec["frameField"] = r.frameField.stringValue; rec["modeSegment"] = r.mode.selectedSegment }
        case "labelReach":
            // the selected label's reach along its normal (no control: Click to place sets 1), one undo step
            let d = try doc()
            d.editLabel(actionName: "Label") { $0.depth = a["depth"] as? Double ?? 1 }
            fallthrough
        case "farmBlockers":
            // why another computer is not used for this scene's stills and frames (empty: it may be)
            let d = try doc()
            rec["labelFarm"] = d.labelFarmBlocker() ?? ""
            rec["lightFarm"] = d.lightFarmBlocker() ?? ""
            rec["lights"] = d.lights.count
            var spec = MovieSpec(title: "farm", W: 64, H: 64, fps: 12, frames: 4, samples: 1, alpha: false, alphaFormat: d.turntable.alphaFormat, viewAspect: 1)
            spec.denoise = d.film.denoise
            spec.blur = d.film.blur
            spec.hasTracks = d.anim.tracks != nil
            rec["movieFarm"] = d.frameFarmBlocker(spec) ?? ""
            spec.hasTracks = false
            rec["movieFarmNoTracks"] = d.frameFarmBlocker(spec) ?? ""
        case "labelState":
            // the document's labels and the editor's LABELS panel; the selected label's outline as drawn and as its record
            // projects through the live camera (view points, x y each)
            let d = try doc()
            guard let lr = d.editor?.labelRow else { throw TestError("no editor") }
            rec["parts"] = d.labels.parts.map { $0.map { JSONCodec.serialize($0.json) }.map { String(decoding: $0, as: UTF8.self) } }
            rec["world"] = d.labels.world.map { String(decoding: JSONCodec.serialize($0.json), as: UTF8.self) }
            rec["counts"] = d.labels.parts.map(\.count)
            rec["images"] = d.labelImages.byHash.mapValues { [$0.w, $0.h] }
            if let s = d.labelSel { rec["sel"] = [s.part, s.k] }
            if let L = d.selectedLabel {
                rec["proj"] = L.proj.rawValue; rec["finish"] = L.finish.rawValue; rec["size"] = L.size; rec["opacity"] = L.opacity; rec["rot"] = L.rot
                rec["center"] = [L.center.x, L.center.y, L.center.z]; rec["normal"] = [L.normal.x, L.normal.y, L.normal.z]
            }
            rec["panelShown"] = lr.panelShown; rec["projSegment"] = lr.proj.selectedSegment; rec["finishSegment"] = lr.finish.selectedSegment
            rec["sizeField"] = lr.size.textField.stringValue; rec["opacityField"] = lr.opacity.textField.stringValue
            rec["rotationField"] = lr.rotation.textField.stringValue
            rec["armed"] = d.labelPick; rec["pickTitle"] = lr.pick.title
            rec["pixels"] = d.selectedLabel?.pixels ?? -1; rec["stripe"] = d.selectedLabel?.stripe ?? -1
            rec["emissive"] = d.selectedLabel?.emissive ?? -1; rec["round"] = d.selectedLabel?.round ?? false
            rec["videoOffset"] = d.selectedLabel?.video?.offset ?? 0; rec["videoLoop"] = d.selectedLabel?.video?.loop ?? false
            rec["glowField"] = lr.glow.textField.stringValue; rec["offsetField"] = lr.offset.textField.stringValue
            rec["videoShown"] = !lr.offset.isHidden
            rec["editorPart"] = d.editorPart; rec["names"] = d.partNames
            rec["packed"] = (d.labelPacked?.params ?? []).prefix(4 + 24 * max(1, d.labels.all.count)).map { Double($0) }
            rec["atlas"] = [d.labelPacked?.width ?? 0, d.labelPacked?.height ?? 0]
            rec["rows"] = d.viewport?.parts.labelRows.map { [$0.entry.part, $0.entry.k] } ?? []
            if let vp = d.viewport {
                rec["outline"] = vp.decalOutlinePoints.flatMap { [Double($0.x), Double($0.y)] }
                rec["baked"] = (d.selectedLabel.flatMap { L in d.labelSel.map { d.shownLabel(L, part: $0.part) } }?.outline ?? []).compactMap(vp.viewPoint).flatMap { [Double($0.x), Double($0.y)] }
                // every label's outline in pixels of the trace (y down), for checking a still against it
                if let r = vp.renderer, vp.bounds.width > 0 {
                    rec["trace"] = [r.width, r.height]
                    let sx = Double(r.width) / Double(vp.bounds.width), sy = Double(r.height) / Double(vp.bounds.height)
                    var all: [[Double]] = []
                    for (pi, ls) in d.shownLabels().enumerated() {
                        let b = pi < d.partBoxes.count ? d.partBoxes[pi] : nil, whole = b.map { simd_length($0.mx - $0.mn) } ?? 1
                        for L in ls { all.append([Double(pi)] + (L.volume(whole: whole) ?? []).compactMap(vp.viewPoint).flatMap { [Double($0.x) * sx, (Double(vp.bounds.height) - Double($0.y)) * sy] }) }
                    }
                    rec["outlinesPx"] = all
                }
            }
        case "waitPreview":
            let n = Swatches.shared.previewCount
            try await waitUntil(60, "the editor preview") { Swatches.shared.previewCount > n || (n > 0 && current?.editor?.preview.image === Swatches.shared.previewImage) }
            rec["previewCount"] = Swatches.shared.previewCount
            rec["shown"] = current?.editor?.preview.image != nil && current?.editor?.preview.image === Swatches.shared.previewImage
            if let path = a["path"] as? String, let im = Swatches.shared.previewImage,
               let cg = im.cgImage(forProposedRect: nil, context: nil, hints: nil),
               let dst = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, UTType.png.identifier as CFString, 1, nil) {
                CGImageDestinationAddImage(dst, cg, nil)
                rec["saved"] = CGImageDestinationFinalize(dst)
            }
        case "realSwatchClick":
            let d = try doc(), w = try window(d)
            guard let dr = d.drawer, !dr.isHidden else { throw TestError("the materials drawer is not showing") }
            let mi = try material(a)
            guard let v = dr.swatchView(mi) else { throw TestError("no swatch view") }
            let p = center(v, y: 0.25)   // the sphere, in the cell's upper half
            rec["hit"] = hitName(w, p)
            try await press(w, [p])
            try await afterEdit(d, &rec)
            rec["material"] = mi
        case "realSwatchDrag":
            // A drag session is driven by the window server from the hardware pointer, which a script must not
            // move; the source runs on real events up to the point it would start the session (SwatchView.dragHook
            // takes the item instead), and the viewport's NSDraggingDestination methods receive that item's
            // pasteboard as AppKit would hand it over during the session.
            let d = try doc(), w = try window(d)
            guard let dr = d.drawer, !dr.isHidden, let vp = d.viewport else { throw TestError("the materials drawer is not showing") }
            let mi = try material(a)
            let toLens = a["toLens"] as? Bool == true
            var (pi, pt) = (-1, NSPoint.zero)
            if toLens { guard let l = vp.lens else { throw TestError("no lens open") }; pt = l.center }
            else if a["toEmpty"] as? Bool == true {
                // a pixel no part covers (not the Floor either): the empty stage
                guard let r = vp.renderer else { throw TestError("no renderer") }
                try await waitUntil(60, "a frame at rest") { vp.hasFrame && !vp.isMoving }
                let ids = r.idSnapshot()
                guard let k = ids.indices.first(where: { ids[$0] == 0 && $0 % r.width > 8 && $0 / r.width > 8 }), let q = vp.point(atPixel: k % r.width, k / r.width) else { throw TestError("no empty pixel") }
                pt = q
            }
            else { (pi, pt) = try await partPoint(d, rank: a["atPart"] as? Int ?? 0, part: a["part"] as? Int) }
            guard let v = dr.swatchView(mi) else { throw TestError("no swatch view") }
            var item: NSDraggingItem?
            SwatchView.dragHook = { item = $0 }
            defer { SwatchView.dragHook = nil }
            let p0 = center(v, y: 0.25)
            Self.pressedButtons = 1
            w.sendEvent(mouseEvent(.leftMouseDown, w, p0))
            for k in 1 ... 3 { w.sendEvent(dragEvent(w, NSPoint(x: p0.x - 4 * Double(k), y: p0.y), dx: -4, dy: 0)) }
            guard let item, let writer = item.item as? NSPasteboardWriting else { Self.pressedButtons = 0; throw TestError("the swatch started no drag") }
            let pb = NSPasteboard(name: NSPasteboard.Name("design.renato.rendre.test-drag"))
            pb.clearContents()
            pb.writeObjects([writer])
            let target = vp.convert(pt, to: nil)
            let info = ScriptDraggingInfo(pasteboard: pb, window: w, source: v)
            var ops: [UInt] = []
            for k in 0 ... 4 {
                let f = Double(k) / 4
                info.location = NSPoint(x: p0.x + (target.x - p0.x) * f, y: p0.y + (target.y - p0.y) * f)
                guard vp.frame.contains(vp.superview!.convert(info.location, from: nil)) else { continue }
                ops.append((ops.isEmpty ? vp.draggingEntered(info) : vp.draggingUpdated(info)).rawValue)
            }
            rec["selectedDuringDrag"] = vp.selectedPart
            let accepted = vp.performDragOperation(info)
            w.sendEvent(mouseEvent(.leftMouseUp, w, target))
            Self.pressedButtons = 0
            guard accepted else { throw TestError("the viewport refused the drop") }
            if toLens {
                try await waitUntil(10, "the lens to take the material") { vp.lens?.material == mi }
                closeUndoGroup()
                rec["edited"] = d.isDocumentEdited
            } else if d.chooser != nil { rec["chooser"] = true }   // two or more selected: nothing applied until it is answered
            else { try await afterEdit(d, &rec) }
            rec["material"] = mi; rec["target"] = pi; rec["selected"] = vp.selectedPart; rec["dragOps"] = ops; rec["selection"] = d.selection()
            rec["dragFrame"] = [item.draggingFrame.width, item.draggingFrame.height]
        case "realEnvClick":
            let d = try doc(), w = try window(d)
            guard let ed = d.envDrawer, !ed.isHidden, let e = EnvLibrary.shared.find(a["name"] as? String ?? ""), let v = ed.tile(e.slug) else {
                throw TestError("no studio tile \(a["name"] ?? "") showing")
            }
            v.scrollToVisible(v.bounds)
            let p = center(v, y: 0.25)   // the thumbnail band
            rec["hit"] = hitName(w, p)
            try await press(w, [p])
            try await waitUntil(60, "the environment upload") { d.environmentSettled }
            try await afterEdit(d, &rec)
            rec["flash"] = d.viewport?.flashText
        case "realOrbit":
            let d = try doc(), w = try window(d)
            guard let vp = d.viewport else { throw TestError("no viewport") }
            let n = max(2, a["steps"] as? Int ?? 8)
            let dx = a["dx"] as? Double ?? 120, dy = a["dy"] as? Double ?? 0
            let p0 = vp.convert(NSPoint(x: vp.bounds.midX - dx / 2, y: vp.bounds.midY + dy / 2), to: nil)
            try await press(w, (0 ... n).map { NSPoint(x: p0.x + dx * Double($0) / Double(n), y: p0.y - dy * Double($0) / Double(n)) })
            try await afterEdit(d, &rec)
        case "realSliderDrag":
            let d = try doc(), w = try window(d)
            guard let ed = d.envDrawer, !ed.isHidden, let sl = ed.sliderControl(a["field"] as? String ?? "") else { throw TestError("no slider showing") }
            sl.scrollToVisible(sl.bounds)
            let to = a["to"] as? Double ?? 0, n = max(1, a["steps"] as? Int ?? 6)
            let from = sl.doubleValue
            w.makeKey()
            if try await dragKnob(sl, w, (0 ... n).map { from + (to - from) * Double($0) / Double(n) }) { rec["hooked"] = true }
            try await afterEdit(d, &rec)
            rec["slider"] = sl.doubleValue
        case "realSliderScroll":
            let d = try doc(), w = try window(d)
            guard let ed = d.envDrawer, !ed.isHidden, let sl = ed.sliderControl(a["field"] as? String ?? "") else { throw TestError("no slider showing") }
            sl.scrollToVisible(sl.bounds)
            let p = center(sl)
            let H = NSScreen.screens.first?.frame.height ?? 0
            let ticks = a["ticks"] as? Int ?? 6
            // a trackpad gesture (began, changed…, ended) then plain mouse-wheel line ticks
            for k in 0 ..< ticks + 4 {
                let precise = k < ticks
                guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: precise ? .pixel : .line, wheelCount: 2, wheel1: 6, wheel2: 4, wheel3: 0) else { continue }
                cg.location = CGPoint(x: p.x, y: H - p.y)   // see dragEvent
                cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: precise ? 1 : 0)
                if precise { cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: k == 0 ? 1 : k == ticks - 1 ? 4 : 2) }
                if let e = NSEvent(cgEvent: cg) { w.sendEvent(e) }
                try await Task.sleep(nanoseconds: 16_000_000)
            }
            try await afterEdit(d, &rec)
            rec["slider"] = sl.doubleValue
        case "realTooltips":
            let want = a["on"] as? Bool ?? true
            (NSApp.delegate as? AppDelegate)?.showPreferences(nil)
            guard let pw = NSApp.windows.first(where: { $0.title == "Preferences" }), let box = findCheckbox(pw.contentView) else { throw TestError("no Preferences checkbox") }
            pw.ignoresMouseEvents = true
            if (box.state == .on) != want { try await press(pw, [center(box)]) }
            try await Task.sleep(nanoseconds: 100_000_000)
            rec["checkbox"] = box.state == .on; rec["pref"] = Prefs.tooltips
            pw.orderOut(nil)
        case "realMovieRecipe":
            // the Preferences window's Recipe in movies checkbox, pressed
            let want = a["on"] as? Bool ?? true
            (NSApp.delegate as? AppDelegate)?.showPreferences(nil)
            guard let pw = NSApp.windows.first(where: { $0.title == "Preferences" }), let box = findCheckbox(pw.contentView, "Recipe in movies (experimental)") else { throw TestError("no Recipe in movies checkbox") }
            pw.ignoresMouseEvents = true
            if (box.state == .on) != want { try await press(pw, [center(box)]) }
            try await Task.sleep(nanoseconds: 100_000_000)
            rec["checkbox"] = box.state == .on; rec["pref"] = Prefs.embedMovieRecipe
            pw.orderOut(nil)
        case "tooltipCensus":
            let d = try doc()
            guard let vp = d.viewport, let dr = d.drawer, let ed = d.envDrawer, let tb = d.tabs else { throw TestError("no window") }
            func census(_ vs: [NSView]) -> [Int] { [vs.filter { !($0.toolTip ?? "").isEmpty }.count, vs.count] }
            rec["nav"] = census(vp.navViews); rec["swatches"] = census(dr.visibleSwatchViews)
            rec["tiles"] = census(ed.tiles); rec["tabs"] = census(tb.tabViews)
        case "renderStill":
            // the still through Document.startStill (what the sheet's Render… reaches after its save panel)
            let d = try doc(), u = try url(a)
            guard let vp = d.viewport else { throw TestError("no viewport") }
            var st = d.stillSettings
            if let v = a["longEdge"] as? Int { st.longEdge = v }
            if let v = a["aspect"] as? Double { st.aspect = v }
            if a["aspect"] as? String == "viewport", vp.bounds.height > 0 { st.aspect = Double(vp.bounds.width / vp.bounds.height) }
            if let v = a["samples"] as? Int { st.samples = v }
            if let v = a["denoise"] as? Bool { st.denoise = v }
            if let v = a["transparent"] as? Bool { st.transparent = v }
            if let v = (a["format"] as? String).flatMap(StillFormat.init(rawValue:)) { st.format = v }
            st.shadowCatcher = a["shadowCatcher"] as? Bool ?? false; st.shadowAccurate = a["accurate"] as? Bool ?? false
            if let v = a["strength"] as? Double { st.shadowStrength = v }
            st.mattes = a["mattes"] as? Bool ?? false
            d.setRenderAspect(st.aspect)
            d.setTransparent(st.transparent)
            var dbg = StillDebug()
            dbg.idsPath = a["ids"] as? String; dbg.tracedPath = a["traced"] as? String; dbg.aovPath = a["aov"] as? String
            dbg.basePath = a["base"] as? String
            dbg.hdrFault = (a["hdrFault"] as? String).flatMap(StillDebug.HDRFault.init(rawValue:))
            if let p = a["spare"] as? String { KeepFile.spare = URL(fileURLWithPath: p) }
            dbg.guideFault = (a["guideFault"] as? String).flatMap(StillDebug.GuideFault.init(rawValue:))
            dbg.bandPixels = a["bandPixels"] as? Int
            dbg.afterImageRawLayers = a["rawLayers"] as? Bool ?? false
            dbg.afterImageLayerShift = a["layerShift"] as? Int ?? 0
            try await waitUntil(60, "a frame at rest") { vp.hasFrame && !vp.isMoving && vp.isFullResolution }
            if let vids = a["viewportIds"] as? String, let r = vp.renderer {
                try r.idSnapshot().withUnsafeBytes { try Data($0).write(to: URL(fileURLWithPath: vids)) }
                let sb = vp.safeBoxRect ?? .zero, kx = Double(r.width) / Double(max(vp.bounds.width, 1)), ky = Double(r.height) / Double(max(vp.bounds.height, 1))
                rec["viewport"] = ["width": r.width, "height": r.height,
                                   "frame": [Double(sb.minX) * kx, Double(sb.minY) * ky, Double(sb.width) * kx, Double(sb.height) * ky]]
            }
            // the two largest parts on screen, found before the still starts (an edit during it hides one, recolors one)
            let targets = a["editAt"] == nil ? nil : (try await partPoint(d, rank: 0).0, try await partPoint(d, rank: 1).0)
            // Superimpute: {"role": "worker" | "coordinator", "ranges": "a-b,…", "raw": path (the worker's file) or "raws": [paths],
            // "layout": [rows, apron] | "last" (the last still's own)}
            if let v = a["afterImageEnv"] as? Bool { Prefs.scriptEmbedAfterImageEnv = v }
            // Superimpute: {"on": Bool, "computers": [{name, address, user, worker}]} written to the computers list (RENDRE_SUPERIMPUTE_DIR)
            if let si = a["superimpute"] as? [String: Any] {
                Prefs.scriptUseOtherComputers = si["on"] as? Bool ?? true
                SuperimputeRun.testPretend = si["pretend"] as? String
                SuperimputeRun.testRelease = si["release"] as? String
                if let cs = si["computers"] as? [[String: Any]] {
                    try Computers.save(cs.map { c in
                        var x = Computer(name: c["name"] as? String ?? "", address: c["address"] as? String ?? "", user: c["user"] as? String ?? "",
                                         worker: c["worker"] as? String ?? "")
                        x.enabled = c["enabled"] as? Bool ?? true
                        return x
                    })
                }
            }
            if let sp = a["split"] as? [String: Any] {
                let split = StillSplit()
                if let r = sp["ranges"] as? String { split.samples = try StillRanges(parsing: r) }
                if let l = sp["layout"] as? [Int], l.count == 2 { split.layout = StillLayout(rows: l[0], apron: l[1]) }
                else if sp["layout"] as? String == "last", let last = d.lastStillResult { split.layout = StillLayout(rows: last.bandRows, apron: last.apron) }
                else if let name = (sp["layout"] as? String).flatMap({ $0.hasPrefix("@") ? String($0.dropFirst()) : nil }) {
                    guard let l = Self.savedLayouts[name] else { throw TestError("no layout saved as \(name)") }
                    split.layout = l
                }
                if sp["role"] as? String == "worker", let raw = sp["raw"] as? String { split.sink = try RawRowsWriter(url: URL(fileURLWithPath: raw)) }
                if sp["role"] as? String == "coordinator" {
                    let raws = (sp["raws"] as? [String]) ?? (sp["raw"] as? String).map { [$0] } ?? []
                    split.external = try RawRowsFiles(raws.map { URL(fileURLWithPath: $0) })
                }
                d.pendingSplit = split
            }
            // the view the safe box is drawn in and the camera: what another machine needs to frame the same still
            rec["viewAspect"] = Double(vp.bounds.width / max(vp.bounds.height, 1))
            if let c = vp.camera { rec["camera"] = ["pos": [c.position.x, c.position.y, c.position.z], "fov": c.fovDegrees] }
            var outcome: Result<StillResult, Error>?
            d.startStill(st, to: u, debug: dbg) { outcome = $0 }
            var sawProgress = false
            if let at = a["dragAt"] as? Double, let w = vp.window {
                // part way through, a real drag across the stage and a menu-style view change
                try await waitUntil(600, "progress past \(at)") {
                    guard let t = vp.stillText, let pct = t.split(separator: "·").dropFirst().first.flatMap({ Double($0.trimmingCharacters(in: .whitespaces).dropLast()) }) else { return outcome != nil }
                    return pct / 100 >= at || outcome != nil
                }
                let before = vp.camera
                rec["draggedWhileRendering"] = outcome == nil
                let mid = vp.convert(NSPoint(x: vp.bounds.midX, y: vp.bounds.midY), to: nil)
                try await press(w, (0 ... 8).map { k in NSPoint(x: mid.x + CGFloat(k) * 12, y: mid.y) })
                d.resetView(nil)
                try await Task.sleep(nanoseconds: 200_000_000)
                rec["viewMovedWhileRendering"] = vp.camera != before
            }
            if let at = a["editAt"] as? Double, let (big, next) = targets {
                // part way through, edits a person might make while it renders
                try await waitUntil(600, "progress past \(at)") {
                    guard let t = vp.stillText, let pct = t.split(separator: "·").dropFirst().first.flatMap({ Double($0.trimmingCharacters(in: .whitespaces).dropLast()) }) else { return outcome != nil }
                    return pct / 100 >= at || outcome != nil
                }
                rec["editedWhileRendering"] = outcome == nil
                d.setPartVisible(big, false)
                // the next one's material row edited where it is (a scene edit of its row is written in place)
                var pm = d.partMaterial(next)
                var rec0 = d.effectiveRecord(next) ?? MatRecord(fields: [:])
                rec0.fields["base"] = .array([.number(0.9), .number(0.05), .number(0.6)]); rec0.fields["rough"] = .number(0.2)
                pm.sceneRecord = rec0; pm.override = nil
                d.applyPart(next, pm)
                // the dome turned and brightened (uniform words the main thread rewrites in place)
                var e = d.env; e.rot += 1.5; e.intensity *= 3
                d.setEnv(e)
                rec["edited"] = [big, next]
                rec["stillRunningAfterEdit"] = outcome == nil
            }
            if let at = a["stopAt"] as? Double {
                // Stop (Stop & Save on one band) once the trace is `at` of the way
                try await waitUntil(600, "progress past \(at)") {
                    guard let t = vp.stillText, let pct = t.split(separator: "·").dropFirst().first.flatMap({ Double($0.trimmingCharacters(in: .whitespaces).dropLast()) }) else { return outcome != nil }
                    return pct / 100 >= at || outcome != nil
                }
                rec["stoppedAt"] = outcome == nil
                d.stopStill()
            }
            if let shot = a["superimputeShot"] as? String, let w = vp.window {
                // the progress with its per-computer rows, once another computer is tracing (or has stopped)
                try await waitUntil(600, "the computers' rows") {
                    outcome != nil || vp.machineLines.dropFirst().contains { $0.contains("tracing") || $0.contains("stopped") || $0.contains("not used") }
                }
                if outcome == nil { try await Task.sleep(nanoseconds: 1_500_000_000); rec["rowsShot"] = try screenshot(w, shot); rec["rowsShown"] = vp.machineLines
                    if let d = vp.dualFractions { rec["dualBar"] = [d.left, d.right] } }
            }
            if let fault = a["superimputeFault"] as? [String: Any], let at = fault["at"] as? Double {
                // part way through, a fault on the first other computer: "exit" (its worker dies), "stall" (it stops answering),
                // "busy" (a busy-list program, as its own check would see it), "drop" (the connection goes)
                try await waitUntil(1200, "progress past \(at)") {
                    if outcome != nil { return true }
                    guard let run = d.superimputeRun, let r = run.remotes.first, r.state == .tracing else { return false }
                    let total = Double(run.samples * run.bands)
                    let done = Double(run.localSamples + r.traced + r.progress.values.reduce(0, +))
                    return total > 0 && done / total >= at
                }
                if let r = d.superimputeRun?.remotes.first, outcome == nil {
                    let kind = fault["kind"] as? String ?? "exit"
                    if kind == "drop" { r.link?.close("the connection dropped") } else { r.link?.send(["t": "test", "pretend": kind]) }
                    rec["faultAt"] = d.superimputeRun.map { run in Double(run.localSamples + r.traced + r.progress.values.reduce(0, +)) / Double(run.samples * run.bands) }
                    if let shot = a["faultShot"] as? String, let w = vp.window {
                        try await waitUntil(60, "the stopped row") { outcome != nil || vp.machineLines.contains { $0.contains("stopped") } }
                        if outcome == nil { try await Task.sleep(nanoseconds: 800_000_000); rec["faultShotBytes"] = try screenshot(w, shot); rec["faultRows"] = vp.machineLines }
                    }
                }
            }
            if a["stopInEnv"] as? Bool == true {
                // Stop once AfterImage's environment pass is under way (the trace done)
                try await waitUntil(600, "the environment pass") { vp.stillText?.contains("environment layer") == true || outcome != nil }
                rec["stoppedInEnv"] = outcome == nil
                d.stopStill()
            }
            if a["stopInAccuracy"] as? Bool == true {
                // Stop once the shadow catcher's second pass (the floor alone) is under way
                try await waitUntil(600, "the accuracy pass") { vp.stillText?.contains("Shadow accuracy pass") == true || outcome != nil }
                rec["stoppedInAccuracy"] = outcome == nil
                d.stopStill()
            }
            try await waitUntil(1800, "the still") {
                if vp.stillText != nil { sawProgress = true }
                return outcome != nil
            }
            if let shot = a["endShot"] as? String, let w = vp.window {
                try await Task.sleep(nanoseconds: 400_000_000)
                rec["endLine"] = vp.flashText ?? ""
                rec["endShotBytes"] = try screenshot(w, shot)
            }
            if let si = d.lastSuperimpute, a["superimpute"] != nil {
                rec["superimpute"] = ["line": si.line, "shares": si.shares.map { ["name": $0.name, "samples": $0.samples] }, "states": si.states,
                                      "bytesIn": si.bytesIn, "bytesUp": si.bytesUp, "aloneSeconds": si.aloneSeconds, "seconds": si.seconds,
                                      "wordsOff": si.wordsOff, "handshake": si.handshake]
                rec["machineLines"] = vp.machineLinesSeen
            }
            let res = try outcome!.get()
            rec["still"] = Self.record(res)
            if let name = a["saveLayoutAs"] as? String { Self.savedLayouts[name] = StillLayout(rows: res.bandRows, apron: res.apron) }
            rec["sawProgress"] = sawProgress
        case "progressCenter":
            // where render progress sits (r00000-460): panels open or put away (`collapse`), the drawer open or put away
            // (`drawer`), a still at `aspect` started with its live preview; once the preview shows, the clear area the
            // view frame is centered in, the progress panel's and the preview card's frames; `resize` [w, h] then
            // resizes the window mid-render and measures again; the still is stopped
            let d = try doc(), u = try url(a)
            guard let vp = d.viewport, let w = d.windowControllers.first?.window else { throw TestError("no viewport") }
            let collapse = a["collapse"] as? Bool ?? false
            if vp.controls.isCollapsed != collapse { if collapse { vp.controls.collapseButton.performClick(nil) } else { vp.controls.showButton.onClick?() } }
            if vp.parts.isCollapsed != collapse { if collapse { vp.parts.collapseButton.performClick(nil) } else { vp.parts.showButton.onClick?() } }
            d.setSidebarCollapsed(!(a["drawer"] as? Bool ?? true))
            var st = d.stillSettings
            st.aspect = a["aspect"] as? Double ?? 1; st.longEdge = a["longEdge"] as? Int ?? 1600; st.samples = a["samples"] as? Int ?? 4096
            st.denoise = false; st.transparent = false; st.format = .png8; st.mattes = false; st.shadowCatcher = false
            d.setRenderAspect(st.aspect)
            try await Task.sleep(nanoseconds: 400_000_000)
            vp.layoutSubtreeIfNeeded(); vp.updateViewFrame()
            try await waitUntil(60, "a frame at rest") { vp.hasFrame && !vp.isMoving }
            var outcome: Result<StillResult, Error>?
            d.startStill(st, to: u, announce: false, remember: false, livePreview: true) { outcome = $0 }
            try await waitUntil(300, "the live preview") { (vp.livePreviewShown && vp.stillText != nil) || outcome != nil }
            func measure() -> [String: Any] {
                vp.layoutSubtreeIfNeeded()
                func r(_ c: CGRect?) -> [Double] { c.map { [Double($0.minX), Double($0.minY), Double($0.width), Double($0.height)] } ?? [] }
                return ["clear": r(vp.viewFrame.clear), "frame": r(vp.viewFrame.rect), "area": r(vp.progressArea), "hud": r(vp.stillHUDFrame),
                        "preview": r(vp.livePreviewFrame), "view": [Double(vp.bounds.width), Double(vp.bounds.height)], "aspect": st.aspect]
            }
            try await Task.sleep(nanoseconds: 300_000_000)
            rec["m"] = measure()
            if let sz = a["resize"] as? [Double], sz.count == 2 {
                w.setContentSize(NSSize(width: sz[0], height: sz[1]))
                try await Task.sleep(nanoseconds: 500_000_000)
                vp.updateViewFrame()
                rec["resized"] = measure()
            }
            d.stopStill()
            try await waitUntil(120, "the still to stop") { outcome != nil && d.stillJob == nil }
            vp.showStillPreview(nil)
        case "stillSheet":
            // the stage's Render button → the sheet (shot), its Render… button → the save panel, answered with `path` →
            // the render's progress over the stage (shot at `progressShotAt` of the trace) → done
            let d = try doc(), u = try url(a)
            guard let w = d.windowControllers.first?.window, let vp = d.viewport else { throw TestError("no window") }
            try await waitUntil(60, "a frame at rest") { vp.hasFrame && !vp.isMoving && vp.isFullResolution }
            rec["windowBefore"] = [Double(w.frame.width), Double(w.frame.height)]
            defer { rec["windowAfter"] = [Double(w.frame.width), Double(w.frame.height)] }
            vp.renderStillButton.performClick(nil)
            var sheet: StillSheet?
            try await waitUntil(10, "the sheet") { sheet = d.stillSheetOpen; return sheet != nil && w.attachedSheet != nil }
            try await Task.sleep(nanoseconds: 600_000_000)
            if let shot = a["sheetShot"] as? String { rec["sheetShot"] = try screenshot(sheet!.window, shot) }
            rec["sheetSettings"] = ["longEdge": sheet!.settings.longEdge, "aspect": sheet!.settings.aspect, "samples": sheet!.settings.samples]
            sheet!.renderButton.performClick(nil)
            var panel: NSSavePanel?
            try await waitUntil(10, "the save panel") { panel = w.attachedSheet as? NSSavePanel; return panel != nil }
            rec["proposed"] = panel!.nameFieldStringValue
            Document.scriptStillURL = u
            defer { Document.scriptStillURL = nil }
            w.endSheet(panel!, returnCode: .OK)
            try await waitUntil(20, "the render to start") { d.stillJob != nil }
            let at = a["progressShotAt"] as? Double ?? 0.3
            try await waitUntil(600, "progress") { (vp.stillText ?? "").contains("%") && Double(vp.stillText!.split(separator: "·").dropFirst().first?.trimmingCharacters(in: .whitespaces).dropLast() ?? "0").map { $0 / 100 >= at } ?? false }
            rec["hudText"] = vp.stillText ?? ""
            rec["livePreview"] = vp.livePreviewShown; rec["previewPaintsMid"] = vp.livePreviewPaints
            // the stage still answers while the still renders: an orbit moves the camera and the viewport keeps tracing
            let before = vp.camera
            if var c = vp.camera { c.orbit(dx: 20, dy: 0, height: Double(vp.bounds.height)); vp.camera = c }
            let t0 = Date()
            try await waitUntil(10, "a viewport frame during the render") { vp.hasFrame && vp.spp >= 1 }
            rec["viewportFrameMs"] = Date().timeIntervalSince(t0) * 1000
            rec["orbitMoved"] = before != vp.camera
            if let shot = a["progressShot"] as? String { rec["progressShot"] = try screenshot(w, shot) }
            if let c = before { vp.camera = c }
            try await waitUntil(1800, "the still") { d.stillJob == nil }
            if let res = d.lastStillResult { rec["still"] = Self.record(res) }
            rec["savedTo"] = d.lastStillResult?.url.path ?? ""
            rec["previewPaintsEnd"] = vp.livePreviewPaints; rec["livePreviewAfter"] = vp.livePreviewShown
        case "stopStill":
            // starts a still and presses the stage's Stop once the trace passes `at`
            let d = try doc(), u = try url(a)
            guard let vp = d.viewport else { throw TestError("no viewport") }
            var st = d.stillSettings
            if let v = a["longEdge"] as? Int { st.longEdge = v }
            if let v = a["samples"] as? Int { st.samples = v }
            st.format = .png8
            try await waitUntil(60, "a frame at rest") { vp.hasFrame && !vp.isMoving }
            var outcome: Result<StillResult, Error>?
            d.startStill(st, to: u) { outcome = $0 }
            try await waitUntil(600, "progress") { (vp.stillText ?? "").contains("%") || outcome != nil }
            try await Task.sleep(nanoseconds: UInt64((a["after"] as? Double ?? 1) * 1e9))
            rec["stopTitle"] = vp.stillStopButton.title
            vp.stillStopButton.performClick(nil)
            try await waitUntil(600, "the stop") { outcome != nil }
            rec["still"] = Self.record(try outcome!.get())
        case "probeSavePanel":
            let d = try doc()
            d.saveAs(nil)
            rec["proposed"] = try await takePanelName(d)
        case "probeImagePanel":
            let d = try doc()
            d.saveImage(nil)
            rec["proposed"] = try await takePanelName(d)
        case "scriptAnswers":
            // what the queue's panels answer in a script run
            if let p = a["stillPath"] as? String { Document.scriptStillURL = URL(fileURLWithPath: p) }
            if let p = a["stillIds"] as? String { var dbg = StillDebug(); dbg.idsPath = p; Document.scriptStillDebug = dbg }
            if let p = a["turntablePath"] as? String { Document.scriptFilmURL = URL(fileURLWithPath: p) }
            if let p = a["batchFolder"] as? String { Document.scriptBatchFolder = URL(fileURLWithPath: p, isDirectory: true) }
            if let n = a["shotName"] as? String { ShotsCard.scriptName = n }
            if let p = a["filmPath"] as? String { Document.scriptFilmURL = URL(fileURLWithPath: p) }
            if let p = a["frameDir"] as? String { Document.scriptFrameDir = URL(fileURLWithPath: p, isDirectory: true); try FileManager.default.createDirectory(atPath: p, withIntermediateDirectories: true) }
            if a["frameDirOff"] as? Bool == true { Document.scriptFrameDir = nil }
            if let n = a["seedOffset"] as? Int { StillJob.seedOffset = n }
            if let n = a["farmStallSeconds"] as? Double { FrameFarm.stallFloorSeconds = n; FrameFarm.firstFrameFloorSeconds = n }
            if let p = a["filmInfoPath"] as? String { Document.scriptFilmInfoURL = URL(fileURLWithPath: p) }
            if let p = a["importPath"] as? String { Document.scriptImportURL = URL(fileURLWithPath: p) }
            if let p = a["loadPath"] as? String { Document.scriptLoadURL = URL(fileURLWithPath: p) }
            if let u = a["updateAnswer"] as? String { Document.scriptUpdateAnswer = u }
            if let p = a["scenePath"] as? String { Document.scriptSceneURL = URL(fileURLWithPath: p) }
            if let p = a["glbPath"] as? String { Document.scriptGLBURL = URL(fileURLWithPath: p) }
            if let p = a["manifestPath"] as? String { Document.scriptManifest = (URL(fileURLWithPath: p), a["manifestMaterial"] as? String ?? "pla") }
            if let n = a["abSamples"] as? Int { Document.scriptABSamples = n }
            if let p = a["imagePath"] as? String { Document.scriptImageURL = URL(fileURLWithPath: p) }
            if let p = (a["labelPath"] ?? a["decalPath"]) as? String { Document.scriptLabelURL = URL(fileURLWithPath: p) }
            if let e = a["videoEmbed"] as? Bool { Document.scriptVideoEmbed = e }
        case "click":
            // a press and release at the center of a visible, enabled control (real window events)
            let d = try doc()
            let v = try await awaitControl(d, a["control"] as? String ?? "")
            guard let w = v.window, !v.isHiddenOrHasHiddenAncestor else { throw TestError("\(a["control"] ?? "") is not showing") }
            w.layoutIfNeeded()   // a card that just re-laid out has its controls where they are drawn
            v.scrollToVisible(v.bounds)
            if let c = v as? NSControl, !c.isEnabled { throw TestError("\(a["control"] ?? "") is disabled") }
            let p = try point(v, a["control"] as? String ?? "")
            rec["hit"] = hitName(w, p)
            if let cv = w.contentView, let hv = cv.hitTest(cv.superview?.convert(p, from: nil) ?? p), hv !== v, !hv.isDescendant(of: v) {
                rec["hitOther"] = (hv as? NSButton)?.title ?? String(describing: type(of: hv))
            }
            w.makeKey()
            // A synthesized click can miss a push button's tracking (it tracks after mouseDown returns): the button
            // then never sends its action, which a click from the window server never does. A button whose action did
            // not come within half a second is clicked once more. A segmented control can lose one too: AppKit's
            // NSStuckGestureTracker cancels a press while no mouse button is really down (12-25, 9 of 120 clicks).
            if let b = v as? NSControl, (v is NSButton && !(v is NSPopUpButton)) || v is NSSegmentedControl, let act = b.action {
                let wit = ClickWitness(target: b.target, action: act)
                b.target = wit; b.action = #selector(ClickWitness.fire(_:))
                defer { if b.action == #selector(ClickWitness.fire(_:)) { b.target = wit.target; b.action = wit.action } }
                var tries = 0
                repeat {
                    tries += 1
                    try await press(w, [p])
                    let t0 = Date()
                    while wit.fired == 0, Date().timeIntervalSince(t0) < 0.5 { try await Task.sleep(nanoseconds: 20_000_000) }
                } while wit.fired == 0 && tries < 2 && b.window != nil && b.isEnabled && !b.isHiddenOrHasHiddenAncestor
                rec["clicks"] = tries; rec["fired"] = wit.fired
            } else {
                try await press(w, [p])
            }
            try await Task.sleep(nanoseconds: 150_000_000)
            closeUndoGroup()
            if let c = v as? NSSegmentedControl { rec["segment"] = c.selectedSegment }
            if let b = v as? NSButton { rec["state"] = b.state == .on; rec["highlighted"] = b.isHighlighted }
        case "slide":
            let d = try doc()
            let cv = try await awaitControl(d, a["control"] as? String ?? "")
            guard let sl = (cv as? SliderRow)?.slider ?? (cv as? NSSlider), let w = sl.window else { throw TestError("no slider \(a["control"] ?? "")") }
            cv.scrollToVisible(cv.bounds)
            let to = (a["to"] as? Double ?? 0), n = max(1, a["steps"] as? Int ?? 6)
            let k = (sl.maxValue - sl.minValue) / max(1e-9, (a["hi"] as? Double ?? 1) - (a["lo"] as? Double ?? 0))
            let target = a["position"] as? Double ?? (sl.minValue + (to - (a["lo"] as? Double ?? 0)) * k)
            let from = sl.doubleValue
            w.makeKey()
            if try await dragKnob(sl, w, (0 ... n).map { from + (target - from) * Double($0) / Double(n) }) { rec["hooked"] = true }
            closeUndoGroup()
            try await Task.sleep(nanoseconds: 150_000_000)
            rec["slider"] = sl.doubleValue
        case "typeInto":
            let d = try doc()
            guard let f = try await awaitControl(d, a["control"] as? String ?? "") as? NSTextField, let w = f.window else { throw TestError("no field \(a["control"] ?? "")") }
            f.scrollToVisible(f.bounds)
            w.makeKey()
            let b = f.bounds
            let fp = f.convert(NSPoint(x: b.maxX - 3, y: b.midY), to: nil)
            try await press(w, [fp])
            guard f.currentEditor() != nil else { throw TestError("the click did not focus \(a["control"] ?? ""): it reached \(hitName(w, fp))") }
            func key(_ c: String, _ code: UInt16) {
                for t in [NSEvent.EventType.keyDown, .keyUp] {
                    if let e = NSEvent.keyEvent(with: t, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                windowNumber: w.windowNumber, context: nil, characters: c, charactersIgnoringModifiers: c,
                                                isARepeat: false, keyCode: code) { w.sendEvent(e) }
                }
            }
            for _ in 0 ..< 12 { key("\u{7f}", 51) }
            for ch in (a["text"] as? String ?? "") { key(String(ch), 0) }
            // named keys, plain (no modifiers): down, up, space, return
            for k in a["keys"] as? [String] ?? [] {
                switch k {
                case "down": key("\u{F701}", 125)
                case "up": key("\u{F700}", 126)
                case "space": key(" ", 49)
                case "return": key("\r", 36)
                default: throw TestError("no key \(k)")
                }
                try await Task.sleep(nanoseconds: 120_000_000)
            }
            rec["firstResponder"] = w.firstResponder.map { String(describing: type(of: $0)) } ?? ""
            rec["editorPart"] = d.editorPart; rec["selected"] = d.viewport?.selectedPart ?? -1
            key("\r", 36)
            closeUndoGroup()
            try await Task.sleep(nanoseconds: 150_000_000)
        case "choose":
            // a pop-up's item by title, then its action (the menu itself tracks modally)
            let d = try doc()
            guard let p = try await awaitControl(d, a["control"] as? String ?? "") as? NSPopUpButton else { throw TestError("no pop-up") }
            if let i = a["index"] as? Int { p.selectItem(at: i) } else { p.selectItem(withTitle: a["title"] as? String ?? "") }
            if let act = p.action { NSApp.sendAction(act, to: p.target, from: p) }
            try await Task.sleep(nanoseconds: 100_000_000)
            closeUndoGroup()
        case "viewportIds":
            let d = try doc(), u = try url(a)
            guard let vp = d.viewport, let r = vp.renderer else { throw TestError("no viewport") }
            try await waitUntil(60, "a frame at rest") { vp.hasFrame && !vp.isMoving && vp.isFullResolution }
            try r.idSnapshot().withUnsafeBytes { try Data($0).write(to: u) }
            rec["viewport"] = ["width": r.width, "height": r.height, "pointsW": Double(vp.bounds.width), "pointsH": Double(vp.bounds.height)]
            rec["safeAspect"] = vp.safeAspect
        case "sheetRender":
            // the open Render Still sheet's Render… button → the save panel (answered) → the still to its end
            let d = try doc(), u = try url(a)
            guard let w = d.windowControllers.first?.window, let vp = d.viewport else { throw TestError("no window") }
            var sheet: StillSheet?
            try await waitUntil(10, "the sheet") { sheet = d.stillSheetOpen; return sheet != nil && w.attachedSheet != nil }
            try await Task.sleep(nanoseconds: 400_000_000)
            if let shot = a["sheetShot"] as? String { rec["sheetShot"] = try screenshot(sheet!.window, shot) }
            rec["sheetSettings"] = ["longEdge": sheet!.settings.longEdge, "aspect": sheet!.settings.aspect, "samples": sheet!.settings.samples]
            try await press(sheet!.window, [center(sheet!.renderButton)])
            var panel: NSSavePanel?
            try await waitUntil(10, "the save panel") { panel = w.attachedSheet as? NSSavePanel; return panel != nil }
            Document.scriptStillURL = u
            w.endSheet(panel!, returnCode: .OK)
            try await waitUntil(20, "the render to start") { d.stillJob != nil }
            try await waitUntil(1800, "the still") { d.stillJob == nil }
            Document.scriptStillURL = nil; Document.scriptStillDebug = nil
            if let res = d.lastStillResult { rec["still"] = Self.record(res) }
            rec["flash"] = vp.flashText ?? ""
        case "waitSolve":
            // the explode solve a shot pick started has landed and re-picked the shot
            let d = try doc()
            try await waitUntil(180, "the explode solve") { !d.ex.solving && d.ex.queued == nil && d.ex.solved != nil }
            try await Task.sleep(nanoseconds: 300_000_000)
        case "shotState":
            let d = try doc()
            if let s = d.shotSession {
                rec["shot"] = ["preset": s.presetId ?? "", "target": s.target ?? -1, "dist": s.dist, "mode": s.mode.rawValue, "dur": s.dur, "w": s.w,
                               "light": s.light, "t": s.t, "previewing": d.shotPreviewing]
            }
            if let c = d.viewport?.camera { rec["camera"] = [c.position.x, c.position.y, c.position.z, c.target.x, c.target.y, c.target.z, c.fovDegrees] }
            rec["envRot"] = d.env.rot
            rec["keyCount"] = d.filmKeys.count
            rec["safeAspect"] = d.viewport?.safeAspect ?? 0
            rec["renderAspect"] = d.stillSettings.aspect
            rec["customShots"] = d.customShots.map(\.json)
            rec["spread"] = d.exSnap?.spread ?? -1
            rec["card"] = d.viewport?.card.map { String(describing: type(of: $0)) } ?? ""
        case "waitTurntable":
            let d = try doc()
            try await waitUntil(20, "the turntable to start") { d.movieRecording || d.lastTurntable != nil }
            try await waitUntil(1800, "the turntable") { !d.movieRecording }
            guard let t = d.lastTurntable else { throw TestError("no turntable result") }
            rec["turntable"] = ["path": t.url.path, "frames": t.frames, "planned": t.planned, "failure": t.failure ?? ""]
            rec["cameras"] = Document.lastMovieCameras.map { [$0.position.x, $0.position.y, $0.position.z, $0.target.x, $0.target.y, $0.target.z, $0.fovDegrees] }
            rec["flash"] = d.viewport?.flashText ?? ""
            if let vp = d.viewport, let c = vp.camera { rec["cameraAfter"] = [c.position.x, c.position.y, c.position.z] }
        case "turntableState":
            let d = try doc()
            let t = d.turntable, f = d.film
            rec["settings"] = ["duration": f.duration, "fps": f.fps, "camPan": d.anim.turnCamPan, "ease": d.anim.turnEase, "longEdge": f.longEdge, "aspect": f.aspect,
                               "samples": f.samples, "alphaFormat": t.alphaFormat.rawValue, "transparent": d.stillSettings.transparent]
            rec["eta"] = d.animRenderCard?.eta.stringValue ?? ""
            rec["previewing"] = d.turntablePreviewing
            rec["safeAspect"] = d.viewport?.safeAspect ?? 0
            if let s = d.turntableSpin() { rec["spin"] = ["radius": s.radius, "el": s.el, "floorClip": s.floorClip] }
            if let c = d.viewport?.camera { rec["camera"] = [c.position.x, c.position.y, c.position.z] }
        case "about":
            // About Rendre and its licenses window (TestScript+About.swift)
            try await aboutStep(a, &rec)
        case "hand":
            try await handOp(a, &rec)
        case "wriggler":
            // the Wriggler link (TestScript+Wriggler.swift)
            try await wrigglerStep(a, &rec, try doc())
        case "openMotion":
            // the Motion card for the import `part` (index), as the part's right-click Motion… opens it
            let d = try doc()
            let pi = a["part"] as? Int ?? d.rigs.keys.sorted().first ?? -1
            d.openMotion(pi)
            try await waitUntil(5, "the Motion card") { d.motionCard != nil }
            try await Task.sleep(nanoseconds: 300_000_000)
            d.motionCard?.layoutSubtreeIfNeeded(); d.viewport?.layoutSubtreeIfNeeded()
            rec["part"] = d.motionPart
        case "motionState":
            // the rigged parts as the document and the stage hold them
            let d = try doc()
            var parts: [[String: Any]] = []
            for pi in d.rigs.keys.sorted() {
                guard let rp = d.rigs[pi], let r = d.viewport?.renderer else { continue }
                let c = r.scene.paintCorners(part: pi)
                var h: UInt64 = 1469598103934665603
                for f in c.pos { h = (h ^ UInt64(f.bitPattern)) &* 1099511628211 }
                var mn = SIMD3<Float>(repeating: .infinity), mx = SIMD3<Float>(repeating: -.infinity)
                var i = 0
                while i + 2 < c.pos.count { let v = SIMD3(c.pos[i], c.pos[i + 1], c.pos[i + 2]); mn = simd_min(mn, v); mx = simd_max(mx, v); i += 3 }
                parts.append(["part": pi, "clip": rp.clip.cur, "clips": rp.clip.clips.map(\.name), "N": rp.clip.N, "shown": rp.shown ?? NSNull(),
                              "fit": rp.settings.fit, "speed": rp.settings.speed, "offset": rp.settings.offset, "range": rp.settings.range,
                              "hash": String(h, radix: 16), "tris": c.tris.count, "min": [mn.x, mn.y, mn.z], "max": [mx.x, mx.y, mx.z],
                              "first": Array(c.pos.prefix(9)).map(Double.init)])
            }
            rec["parts"] = parts
            rec["missing"] = d.clipsMissing.keys.sorted()
            rec["playing"] = d.rigPlay != nil; rec["frames"] = d.rigPlay?.frames ?? 0
            rec["card"] = d.motionCard != nil
            rec["previewing"] = d.filmPreviewing
            rec["undo"] = d.undoManager?.undoActionName ?? ""
        case "windowSize":
            // the window at its smallest allowed size (`minimum`), or at `w` × `h` points
            let d = try doc()
            guard let win = d.windowControllers.first?.window else { throw TestError("no window") }
            if Self.firstWindowSize == nil { Self.firstWindowSize = win.frame.size }
            let size = a["minimum"] as? Bool == true ? win.minSize : a["restore"] as? Bool == true ? Self.firstWindowSize! : a["scale"] is [Double] ? NSSize(width: Self.firstWindowSize!.width * (a["scale"] as! [Double])[0], height: Self.firstWindowSize!.height * (a["scale"] as! [Double])[1]) : NSSize(width: a["w"] as? Double ?? 1200, height: a["h"] as? Double ?? 800)
            win.setFrame(NSRect(origin: win.frame.origin, size: size), display: true)
            try await Task.sleep(nanoseconds: 600_000_000)
            win.layoutIfNeeded()
            rec["frame"] = [Double(win.frame.width), Double(win.frame.height)]
        case "cardDrag", "cardState":
            // cardDrag: a real press on the open card's title row, a drag in 12 steps by (dx, dy) points (y down) and
            // the release. Both: the card's kind and frame (y down), its clamp box, the stage's size
            let d = try doc(), w = try window(d)
            guard let vp = d.viewport, let card = vp.card else { throw TestError("no stage card") }
            w.layoutIfNeeded()
            rec["kind"] = String(describing: type(of: card))
            if let r = vp.cardRectTopDown { rec["before"] = [r.minX, r.minY, r.width, r.height].map(Double.init) }
            if a["op"] as? String == "cardDrag" {
                guard let c = card as? StageCard else { throw TestError("the card has no title row") }
                let g = c.gripPointInWindow, dx = a["dx"] as? Double ?? 0, dy = a["dy"] as? Double ?? 0, n = 12
                rec["hit"] = hitName(w, g)
                w.makeKey()
                w.sendEvent(mouseEvent(.leftMouseDown, w, g))
                var at = g
                for k in 1 ... n {
                    at = NSPoint(x: g.x + CGFloat(dx) * CGFloat(k) / CGFloat(n), y: g.y - CGFloat(dy) * CGFloat(k) / CGFloat(n))
                    w.sendEvent(mouseEvent(.leftMouseDragged, w, at))
                    try await Task.sleep(nanoseconds: 16_000_000)
                }
                w.sendEvent(mouseEvent(.leftMouseUp, w, at))
                try await Task.sleep(nanoseconds: 150_000_000)
                w.layoutIfNeeded()
            }
            if let r = vp.cardRectTopDown { rec["after"] = [r.minX, r.minY, r.width, r.height].map(Double.init) }
            rec["box"] = vp.cardBoxNow
            rec["stage"] = [Double(vp.bounds.width), Double(vp.bounds.height)]
            rec["moved"] = vp.cardMoved
        case "cardFit":
            // every control of the open stage card with the text it shows, and those that cannot show all of it; a picture of the card
            let d = try doc()
            guard let card = d.viewport?.card else { throw TestError("no stage card") }
            card.window?.layoutIfNeeded()
            var shown = 0
            var cut: [String] = []
            func visit(_ v: NSView) {
                if v.isHiddenOrHasHiddenAncestor { return }
                var text: String?
                if let p = v as? NSPopUpButton { text = p.titleOfSelectedItem }
                else if let b = v as? NSButton, !(b.image != nil && b.title.isEmpty) { text = b.title }
                else if let t = v as? NSTextField, t.maximumNumberOfLines != 2, t.lineBreakMode != .byWordWrapping { text = t.stringValue }
                if let text, !text.isEmpty, v.bounds.width > 0 {
                    shown += 1
                    let need = v.intrinsicContentSize.width
                    if need > v.bounds.width + 0.5 { cut.append("\(text) (\(Int(v.bounds.width)) of \(Int(need)))") }
                }
                for c in v.subviews { visit(c) }
            }
            visit(card)
            rec["controls"] = shown; rec["cut"] = cut
            rec["cardWidth"] = Double(card.bounds.width)
            if let p = a["path"] as? String, let rep = card.bitmapImageRepForCachingDisplay(in: card.bounds) {
                card.cacheDisplay(in: card.bounds, to: rep)
                try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: p))
            }
        case "motionsState":
            // the Motion card's rows, the play, the cards that are open, and (with Film open) the clip spans
            let d = try doc()
            if a["waitCard"] as? Bool == true { try await waitUntil(10, "the Motion card") { d.motionsCard != nil && !(d.motionsCard?.rows.isEmpty ?? true) } }
            var rows: [[String: Any]] = []
            for m in d.motionRows() {
                guard let r = d.viewport?.renderer, let rp = d.rigs[m.parts[0]] else { continue }
                var hashes: [String] = []
                for pi in m.parts {
                    var h: UInt64 = 1469598103934665603
                    for f in r.scene.paintCorners(part: pi).pos { h = (h ^ UInt64(f.bitPattern)) &* 1099511628211 }
                    hashes.append(String(h, radix: 16))
                }
                let seq: Any = rp.clip.seqLay(m.settings) != nil ? (m.settings.seq ?? []).map { ["clip": $0.clip, "reps": $0.reps, "sec": $0.sec ?? NSNull(), "blend": $0.blend] as [String: Any] } : NSNull()
                rows.append(["seq": seq, "chipViews": d.motionsCard?.rows.first { $0.settings === m.settings }?.chipViews.count ?? -1,
                             "name": d.motionName(m), "parts": m.parts, "clip": rp.clip.cur, "clips": rp.clip.clips.map(\.name), "fit": m.settings.fit,
                             "speed": m.settings.speed, "offset": m.settings.offset, "range": m.settings.range, "length": d.motionLength(m),
                             "N": rp.clip.N, "shown": rp.shown ?? NSNull(), "hashes": hashes,
                             "solo": d.rigPlay.map { $0.solo && $0.rows.count == 1 && $0.rows[0] === m.settings } ?? false])
            }
            rec["rows"] = rows
            rec["card"] = d.motionsCard != nil; rec["partCard"] = d.motionCard != nil
            rec["emptyShown"] = d.motionsCard.map { !$0.empty.isHidden } ?? NSNull()
            rec["cardRows"] = d.motionsCard?.rows.count ?? -1
            rec["play"] = d.rigPlay.map { ["solo": $0.solo, "rows": $0.rows.count, "fromMotion": $0.fromMotion, "frames": $0.frames] as [String: Any] } ?? NSNull()
            rec["spans"] = (d.filmCard?.spanRows ?? []).map { ["chips": $0.bar.span.chips.map { ["start": $0.start, "end": $0.end, "blend": $0.blend, "clip": $0.clip, "inf": $0.inf] as [String: Any] }, "label": $0.label.stringValue, "start": $0.bar.span.start, "end": $0.bar.span.end,
                                                              "ticks": $0.bar.span.ticks.count, "hold": $0.bar.span.hold, "fit": $0.bar.span.fit, "dur": $0.bar.span.dur,
                                                              "period": $0.bar.span.period, "len": $0.bar.span.len] as [String: Any] }
            rec["filmDuration"] = d.film.duration
            rec["undo"] = d.undoManager?.undoActionName ?? ""
        case "rigSoup":
            // the shown corners of a rigged part as raw float32 (x, y, z per corner, the file's triangle order)
            let d = try doc(), u = try url(a)
            let pi = a["part"] as? Int ?? d.rigs.keys.sorted().first ?? -1
            guard let r = d.viewport?.renderer, d.rigs[pi] != nil else { throw TestError("no rigged part \(pi)") }
            let c = r.scene.paintCorners(part: pi)
            try c.pos.withUnsafeBytes { try Data($0).write(to: u) }
            if let n = a["normals"] as? String { try c.nrm.withUnsafeBytes { try Data($0).write(to: URL(fileURLWithPath: n)) } }
            rec["corners"] = c.pos.count / 3
        case "watchRig":
            // polls the rigged parts while a Film or Turntable preview or ▶ Play runs: the distinct samples and geometries seen
            // (the first part's, and each part's own)
            let d = try doc()
            let turn = a["untilTurnEnds"] as? Bool == true
            let batch = a["untilBatchEnds"] as? Bool == true
            let until = a["untilPreviewEnds"] as? Bool == true || turn || batch
            func previewing() -> Bool { batch ? (d.batchRunning || d.batchStarting) : (turn ? d.turntablePreviewing : d.filmPreviewing) || d.animEndBusy }
            if until { try await waitUntil(batch ? 120 : 20, "the preview to start") { previewing() } }
            let end = Date().addingTimeInterval(a["seconds"] as? Double ?? 600)
            var shown = Set<Int>(), hashes = Set<UInt64>(), n = 0
            var per: [Int: Set<UInt64>] = [:]
            var last = Date.distantPast
            while Date() < end {
                for rp in d.rigs.values { if let s = rp.shown { shown.insert(Int((s * 1000).rounded())) } }
                if Date().timeIntervalSince(last) > 0.12, let r = d.viewport?.renderer {
                    last = Date()
                    for pi in d.rigs.keys.sorted() {
                        var h: UInt64 = 1469598103934665603
                        for f in r.scene.paintCorners(part: pi).pos { h = (h ^ UInt64(f.bitPattern)) &* 1099511628211 }
                        per[pi, default: []].insert(h)
                        if pi == d.rigs.keys.sorted().first { hashes.insert(h) }
                    }
                }
                n += 1
                if until && !previewing() { break }
                d.viewport?.draw()
                try await Task.sleep(nanoseconds: 15_000_000)
            }
            rec["distinctShown"] = shown.count; rec["distinctGeometry"] = hashes.count; rec["polls"] = n
            rec["maxShown"] = Double(shown.max() ?? 0) / 1000
            rec["perPart"] = Dictionary(uniqueKeysWithValues: per.map { (String($0.key), $0.value.count) })
            rec["playing"] = d.rigPlay != nil; rec["previewing"] = d.filmPreviewing
        case "sleep":
            try await Task.sleep(nanoseconds: UInt64((a["seconds"] as? Double ?? 0.5) * 1e9))
        case "turnSpan":
            // Turntable's Start, End, Zoom, Aim and Back and forth, set as the card sets them (`card`: through its rows) or as the
            // document does; `reset`, `fromView`, `aimView`; the spin's camera at p = 0, .5, 1 and what the file would carry
            let d = try doc()
            let viaCard = a["card"] as? Bool ?? false
            if a["reset"] as? Bool == true { d.turnResetSpan() }
            if a["fromView"] as? Bool == true { d.turnFromView() }
            if let on = a["aimView"] as? Bool { d.turnAimView(on) }
            if let v = a["start"] as? Double { if viaCard, let c = d.turntableCard { c.start.slide(to: v, final: true) } else { d.setTurnSpan("Turntable Start") { $0.turnStart = v } } }
            if let v = a["end"] as? Double { if viaCard, let c = d.turntableCard { c.end.slide(to: v, final: true) } else { d.setTurnSpan("Turntable End") { $0.turnEnd = v } } }
            if let v = a["zoom"] as? Double { if viaCard, let c = d.turntableCard { c.zoom.slide(to: v, final: true) } else { d.setTurnSpan("Turntable Zoom") { $0.turnZoom = v / 100 } } }
            if let v = a["pingPong"] as? Bool { d.setTurnSpan("Back and Forth") { $0.turnPingPong = v } }
            if let v = a["aimTarget"] as? [Double], v.count == 3, let dist = a["aimDist"] as? Double { d.setTurnSpan("Turntable Aim") { $0.turnAim = TurnAim(target: SIMD3(v[0], v[1], v[2]), dist: dist) } }
            // an edit's undo group closes when its event's pass ends; one posted event gives this call the same close
            if let e = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0) {
                NSApp.postEvent(e, atStart: false)
            }
            try await Task.sleep(nanoseconds: 200_000_000)
            if a["undo"] as? Bool == true { d.undoManager?.undo(); try await Task.sleep(nanoseconds: 200_000_000) }
            rec["turn"] = d.animRecordAny["turn"] ?? [:]
            rec["loop"] = d.anim.loop; rec["session"] = d.animRun != nil
            if let s = d.turntableSpin() {
                func pose(_ p: Double) -> [Double] { let c = s.camera(at: p); return [c.position.x, c.position.y, c.position.z, c.target.x, c.target.y, c.target.z] }
                rec["poses"] = [pose(0), pose(0.5), pose(1)]
                rec["loops"] = s.loops; rec["radius"] = s.radius; rec["sweep"] = s.sweep
            }
            if let c = d.viewport?.camera { rec["camera"] = [c.position.x, c.position.y, c.position.z, c.target.x, c.target.y, c.target.z] }
            if let c = d.turntableCard { rec["fields"] = [c.start.value, c.end.value, c.zoom.value] }
        case "turnPose":
            // the Turntable's pose at progress p as the preview and the render step it: the camera, and the clip sample
            // each rigged part shows beside the sample its Fit/Speed/Offset put it at on the turn's own clock
            let d = try doc()
            let p = a["p"] as? Double ?? 0, dur = d.film.duration
            guard let spin = d.turntableSpin(), let vp = d.viewport else { throw TestError("no turntable spin") }
            vp.camera = spin.camera(at: p)
            d.rigFilmStep(at: p, duration: dur)
            rec["shown"] = d.rigs.keys.sorted().map { d.rigs[$0]!.shown ?? -1 }
            rec["expected"] = d.rigs.keys.sorted().map { d.rigs[$0]!.clip.sampleIndex(d.rigs[$0]!.settings, pShot: p, shotDuration: dur) }
            rec["ease"] = d.anim.turnEase
            if let c = vp.camera { rec["camera"] = [c.position.x, c.position.y, c.position.z] }
        case "lightBounds":
            // where the rig stands (the renderer's bounds) and where the stage's parts say it should (lightBounds())
            let d = try doc()
            guard let r = d.viewport?.renderer else { throw TestError("no renderer") }
            let b = d.lightBounds()
            rec["placed"] = [r.lightBounds.c.x, r.lightBounds.c.y, r.lightBounds.c.z, r.lightBounds.r]
            rec["parts"] = [b.c.x, b.c.y, b.c.z, b.r]
            rec["lights"] = d.lights.count
        case "findClip":
            // Find Clip File… on part `part`, with importPath (scriptAnswers) as the chosen file
            let d = try doc()
            guard let pi = a["part"] as? Int ?? d.clipsMissing.keys.sorted().first else { throw TestError("no part is missing its clip") }
            d.findClip(pi)
            try await waitUntil(60, "the relinked scene") { d.clipsMissing[pi] == nil && d.rigs[pi] != nil }
            try await ready(d)
            try await Task.sleep(nanoseconds: 300_000_000)
        case "rigFrame":
            // a rigged part's pose on the stage at sample `f`, as the Film's step puts it (a gate's direct hook)
            let d = try doc()
            let pi = a["part"] as? Int ?? d.rigs.keys.sorted().first ?? -1
            guard d.rigs[pi] != nil else { throw TestError("no rigged part \(pi)") }
            if let p = a["p"] as? Double { d.rigFilmStep(at: p, duration: a["duration"] as? Double ?? d.film.duration) }
            else { d.showRigFrames([pi: a["f"] as? Double ?? 0]) }
        case "rigDump":
            // every rigged part's posed corners at the listed samples, in the file's own space (the stage's placement undone)
            let d = try doc(), u = try url(a)
            var out: [[String: Any]] = []
            for pi in d.rigs.keys.sorted() {
                guard let rp = d.rigs[pi] else { continue }
                var samples: [[String: Any]] = []
                for clip in a["clips"] as? [Int] ?? [rp.clip.cur] {
                    rp.clip.choose(clip)
                    for f in a["samples"] as? [Double] ?? [0] {
                        let m = rp.clip.placedMesh(f, rp.xform)
                        samples.append(["clip": clip, "f": f, "pos": m.pos.map(Double.init), "nrm": m.nrm.map(Double.init)])
                    }
                }
                out.append(["part": pi, "name": d.partNames[pi], "xform": rp.xform.map { ["s": $0.s, "cx": $0.cx, "cz": $0.cz, "by": $0.by, "dx": $0.dx, "m": $0.m ?? []] as [String: Any] } ?? NSNull(), "samples": samples])
            }
            try JSONSerialization.data(withJSONObject: out).write(to: u)
        case "rigState":
            // the Light Rig as the document, the renderer and the drawer hold it
            let d = try doc()
            rec["lights"] = d.lights.map { (try? JSONSerialization.jsonObject(with: JSONCodec.serialize(.object($0.json)))) ?? [:] }
            rec["envBeforeRig"] = d.envBeforeRig ?? NSNull()
            rec["envIntensity"] = d.env.intensity
            if let vp = d.viewport, let r = vp.renderer {
                rec["spp"] = vp.spp; rec["presents"] = vp.presentCount; rec["active"] = r.activeLights
                rec["mix"] = Array(UnsafeBufferPointer(start: r.lightMix.contents().assumingMemoryBound(to: Float.self), count: 4 * LightRig.kernelMax)).map(Double.init)
                rec["lightTime"] = r.lightTime
                rec["accumLightsBytes"] = r.accumLights?.length ?? 0
            }
            if let p = d.envDrawer?.rig {
                rec["open"] = p.open; rec["rows"] = p.rows.count; rec["clampShown"] = !p.clampNote.isHidden
                rec["addEnabled"] = p.addButton.isEnabled; rec["previewing"] = p.previewing
            }
            rec["dragStart"] = d.rigDragStart != nil
            rec["highlightArmed"] = d.highlightArmed; rec["highlightStrobe"] = d.highlightStrobe
            rec["hdriRecipe"] = d.env.hdriRecipe.flatMap { try? JSONSerialization.jsonObject(with: JSONCodec.serialize($0)) } ?? NSNull()
            rec["envRot"] = d.env.rot
            rec["flash"] = d.viewport?.flashText ?? ""
            rec["animBreakup"] = d.film.animateBreakup
            rec["filmRowShown"] = d.filmCard.map { !($0.animBreakupButton.superview?.isHidden ?? true) } ?? false
            rec["shotsRowShown"] = d.shotsCard.map { !($0.animBreakupButton.superview?.isHidden ?? true) } ?? false
            if let um = d.undoManager { rec["undo"] = um.undoActionName; rec["canUndo"] = um.canUndo; rec["canRedo"] = um.canRedo }
            rec["batchLights"] = d.batchItems.map { $0.lights?.count ?? -1 }
        case "imageStyle":
            // the image style set as one look edit (style: any of wb, contrast, saturation, vignette, sharpen, tone), the
            // background (and the Floor hidden, `floor` false) first when given; the samples on either side of the edit,
            // read before another frame
            let d = try doc()
            guard let vp = d.viewport else { throw TestError("no viewport") }
            if let f = a["floor"] as? Bool { _ = d.exSetFloorVisible(f) }
            if let bg = a["bg"] as? [Double], bg.count == 3 { d.applyBackground(bg) }
            if a["bg"] != nil || a["floor"] != nil { try await waitUntil(60, "a frame at rest") { vp.hasFrame && !vp.isMoving } }
            rec["sppBefore"] = vp.spp
            if let o = a["style"] as? [String: Any] {
                let s = ImageStyle(meta: o)
                d.editLook(final: true, "Image Style") { $0.style = s }
            }
            rec["sppAfter"] = vp.spp
            rec["style"] = d.look.style.dictionary
            rec["block"] = (vp.renderer?.style.block() ?? []).map { Double($0) }
        case "benchStage":
            // no-regression benchmark (scripts/noregress.py): the stage's samples per second at rest, `windows` windows of
            // `seconds` each, after `warm` samples; and the renderer's pixel count (the window layout differs between builds)
            let d = try doc()
            guard let vp = d.viewport else { throw TestError("no viewport") }
            try await waitUntil(60, "a frame at rest") { vp.hasFrame && !vp.isMoving && vp.isFullResolution }
            try await waitUntil(120, "warm samples") { vp.spp >= (a["warm"] as? Int ?? 8) }
            let secs = a["seconds"] as? Double ?? 2, n = a["windows"] as? Int ?? 3
            var rates: [Double] = []
            for _ in 0 ..< n {
                let s0 = vp.spp, t0 = Date()
                try await Task.sleep(nanoseconds: UInt64(secs * 1e9))
                rates.append(Double(vp.spp - s0) / Date().timeIntervalSince(t0))
            }
            rec["rates"] = rates
            rec["pixels"] = (vp.renderer?.width ?? 0) * (vp.renderer?.height ?? 0)
            rec["lights"] = d.lights.count
            rec["spp"] = vp.spp
        case "waitSamples":
            let d = try doc()
            guard let vp = d.viewport else { throw TestError("no viewport") }
            let n = a["samples"] as? Int ?? 16
            try await waitUntil(60, "\(n) samples") { vp.spp >= n && !vp.isMoving }
            rec["spp"] = vp.spp
        case "pickColor":
            // the color well pressed (real events), then a color chosen in the color panel it opened
            let d = try doc()
            guard let cw = try await awaitControl(d, a["control"] as? String ?? "") as? NSColorWell, let w = cw.window else { throw TestError("no color well") }
            cw.scrollToVisible(cw.bounds)
            w.makeKey()
            try await press(w, [center(cw)])
            try await Task.sleep(nanoseconds: 200_000_000)
            let c = a["rgb"] as? [Double] ?? [1, 0, 0]
            NSColorPanel.shared.color = NSColor(srgbRed: c[0], green: c[1], blue: c[2], alpha: 1)
            try await Task.sleep(nanoseconds: 200_000_000)
            rec["active"] = cw.isActive
            cw.deactivate(); NSColorPanel.shared.orderOut(nil)
            try await Task.sleep(nanoseconds: 700_000_000)
        case "pasteboard":
            // what Copy Share Link wrote (a script run's private pasteboard)
            rec["string"] = Document.sharePasteboard.string(forType: .string) ?? ""
        case "sheetPress":
            // a button of the sheet on the document window, pressed with real events
            let d = try doc()
            guard let w = d.windowControllers.first?.window else { throw TestError("no window") }
            var sheet: NSWindow?
            try await waitUntil(10, "a sheet") { sheet = w.attachedSheet; return sheet != nil }
            func buttons(_ v: NSView?) -> [NSButton] { guard let v else { return [] }; return (v as? NSButton).map { [$0] } ?? v.subviews.flatMap(buttons) }
            let all = buttons(sheet!.contentView)
            rec["buttons"] = all.map(\.title)
            func texts(_ v: NSView?) -> [String] { guard let v else { return [] }; return ((v as? NSTextField).map { [$0.stringValue] } ?? []) + v.subviews.flatMap(texts) }
            rec["texts"] = texts(sheet!.contentView).filter { !$0.isEmpty }
            guard let b = all.first(where: { $0.title == a["title"] as? String }) else { throw TestError("no sheet button \(a["title"] ?? "")") }
            try await press(sheet!, [center(b)])
            try await waitUntil(10, "the sheet to close") { w.attachedSheet == nil }
            try await Task.sleep(nanoseconds: 200_000_000)
            closeUndoGroup()
        case "realPref":
            // a Preferences checkbox by title, pressed until it reads `on`
            let want = a["on"] as? Bool ?? true
            (NSApp.delegate as? AppDelegate)?.showPreferences(nil)
            guard let pw = NSApp.windows.first(where: { $0.title == "Preferences" }),
                  let box = findCheckbox(pw.contentView, a["title"] as? String ?? "") else { throw TestError("no Preferences checkbox \(a["title"] ?? "")") }
            pw.ignoresMouseEvents = true
            if (box.state == .on) != want { try await press(pw, [center(box)]) }
            try await Task.sleep(nanoseconds: 100_000_000)
            rec["checkbox"] = box.state == .on
            rec["afterImage"] = Prefs.embedAfterImage; rec["afterImageEnv"] = Prefs.embedAfterImageEnv; rec["recipe"] = Prefs.embedRecipe
            pw.orderOut(nil)
        case "openRetouch":
            // File › Open's path for a PNG: the retouch window
            let u = try url(a)
            let before = AfterImageRetouch.open.count
            NSDocumentController.shared.openDocument(withContentsOf: u, display: true) { _, _, _ in }
            try? await waitUntil(10, "the retouch window") { AfterImageRetouch.open.count > before }
            rec["opened"] = AfterImageRetouch.open.count > before
            if let r = AfterImageRetouch.open.last { r.window.ignoresMouseEvents = true; rec["title"] = r.window.title }
        case "retouchAnswers":
            if let p = a["resave"] as? String { AfterImageRetouch.scriptResaveURL = URL(fileURLWithPath: p) }
            if let p = a["swap"] as? String { AfterImageRetouch.scriptSwapURL = URL(fileURLWithPath: p) }
        case "retouchState":
            guard let r = AfterImageRetouch.open.last else { rec["open"] = false; break }
            rec["open"] = true
            rec["w"] = r.scene.W; rec["h"] = r.scene.H; rec["n"] = r.scene.n; rec["presents"] = r.presents
            rec["mix"] = r.scene.mixFloats.map(Double.init)
            rec["lights"] = r.scene.lights.map { ["color": $0.color, "intensity": $0.intensity, "on": $0.on] as [String: Any] }
            if let e = r.scene.env { rec["env"] = ["on": e.on, "intensity": e.intensity] }
            rec["title"] = r.window.title
            rec["resaved"] = r.lastResave?.path ?? ""
            rec["footprint"] = processFootprintBytes(); rec["lifetimeMax"] = lifetimeMaxFootprint()
            if let p = a["image"] as? String { try Data(r.scene.rgba8()).write(to: URL(fileURLWithPath: p)) }
            if let p = a["shot"] as? String { r.window.ignoresMouseEvents = true; try await Task.sleep(nanoseconds: 300_000_000); rec["shot"] = try screenshot(r.window, p) }
        case "waitPreviewEnd":
            let d = try doc()
            try await waitUntil(60, "the turntable preview") { !d.turntablePreviewing && !d.animEndBusy }
            if let c = d.viewport?.camera { rec["camera"] = [c.position.x, c.position.y, c.position.z] }
        case "batchSet":
            // a row's W, H or samples, as typed into it (Document.batchSet)
            let d = try doc(), i = a["index"] as? Int ?? 0
            guard i < d.batchItems.count else { throw TestError("no batch row \(i)") }
            d.batchSet(d.batchItems[i].id, W: a["W"] as? Int, H: a["H"] as? Int, SPP: a["SPP"] as? Int)
        case "pictureSet":
            // the preview put in a state, by the document's own calls (the batchstate gate): every key present is one change
            let d = try doc()
            guard let vp = d.viewport, let r = vp.renderer else { throw TestError("no viewport") }
            if let v = a["aspect"] as? Double { d.setRenderAspect(v) }
            if let f = a["zoom"] as? Double, var c = vp.camera { c.position = c.target + (c.position - c.target) * f; vp.camera = c; d.settled = c }
            if let ev = a["exposureEV"] as? Double { var l = d.look; l.exposure = pow(2, ev); d.setLook(l) }
            if a["aperture"] != nil || a["focusBias"] != nil || a["bloom"] != nil || a["aberration"] != nil || a["bounces"] != nil {
                var l = d.look
                if let v = a["aperture"] as? Double { l.aperture = v }
                if let v = a["focusBias"] as? Double { l.focusBias = v; l.focusAbs = nil }
                if let v = a["bloom"] as? Double { l.bloom = v }
                if let v = a["aberration"] as? Double { l.aberration = v }
                if let v = a["bounces"] as? Int { l.bounces = v; l.quality = nil }
                d.setLook(l)
            }
            if let v = a["floorShadow"] as? Double { r.setLookWord(189, Float(1 - v)); vp.remixChanged() }
            if let v = a["envRot"] as? Double { var e = d.env; e.rot = v; d.envEdited(e, final: true) }
            if let c = a["section"] as? [String: Any] {
                d.sectionOn = c["on"] as? Bool ?? true; d.sectionAxis = c["axis"] as? Int ?? 0; d.sectionSlice = c["slice"] as? Double ?? 0; d.sectionSign = c["sign"] as? Double ?? 1
                d.applySection()
            }
            if let m = a["move"] as? [Double], m.count == 4 { d.placeParts([Int(m[0]): Placement.translation(SIMD3(m[1], m[2], m[3]))], actionName: "Move") }
            if let v = a["explode"] as? Double { guard d.exEnsureSolved() else { throw TestError("no explode solve") }; d.exSetSpread(v) }
            if let m = a["exFeel"] as? String, let f = Explodre.Feel(rawValue: m) { d.ex.motion.feel = f; d.exApply() }
            if let m = a["exOrder"] as? String, let o = Explodre.Order(rawValue: m) { d.ex.motion.order = o; d.exApply() }
            if let h = a["hidePart"] as? [Any], h.count == 2, let pi = h[0] as? Int, let on = h[1] as? Bool { d.showPart(pi, !on) }
            if let m = a["material"] as? [Int], m.count == 2 { d.applyPart(m[0], Document.PartMaterial(libRow: m[1], override: nil, sceneRecord: nil, assigned: m[1])) }
            if let rf = a["rigFrame"] as? [Double], rf.count == 2 { d.showRigFrames([rf[0] < 0 ? (d.rigs.keys.sorted().first ?? 0) : Int(rf[0]): rf[1]]) }
            if a["labelPlace"] != nil, let cam = vp.camera {
                // the first video label faces the camera across the model's middle, large, so its picture is a good part of the frame
                var st = d.labels
                outer: for pi in st.parts.indices + [-1] {
                    var ls = st.list(pi)
                    for k in ls.indices where ls[k].video != nil {
                        let n = simd_normalize(cam.position - cam.target), b = cam.basis
                        ls[k].center = cam.target; ls[k].normal = n; ls[k].up = b.up; ls[k].right = b.right
                        ls[k].size = cam.distance * 0.7; ls[k].span = ls[k].size; ls[k].depth = cam.distance; ls[k].anchor = nil
                        // on no part: it falls on whatever lies under it, the Floor included
                        let L = ls.remove(at: k)
                        st.set(pi, ls)
                        if pi >= 0 { st.world.append(L) } else { st.world.insert(L, at: min(k, st.world.count)) }
                        break outer
                    }
                }
                d.applyLabels(st)
            }
            if a["labelHidden"] != nil || a["videoMode"] != nil || a["videoOffset"] != nil || a["videoTime"] != nil || a["videoKeys"] != nil || a["videoRate"] != nil {
                var st = d.labels
                outer: for pi in st.parts.indices + [-1] {
                    var ls = st.list(pi)
                    for k in ls.indices where ls[k].video != nil {
                        if let h = a["labelHidden"] as? Bool { ls[k].hidden = h }
                        if let m = a["videoMode"] as? String { ls[k].video?.mode = m == "keyed" ? .keyed : .follow }
                        if let v = a["videoOffset"] as? Double { ls[k].video?.offset = v }
                        if let v = a["videoRate"] as? Double { ls[k].video?.rate = v }
                        if let v = a["videoTime"] as? Double { ls[k].video?.time = v }
                        if let ks = a["videoKeys"] as? [[Double]] { ls[k].video?.keys = ks.map { LabelVideo.Key(t: $0[0], v: $0[1]) } }
                        st.set(pi, ls)
                        break outer
                    }
                }
                d.applyLabels(st)
            }
            if let t = a["labelTime"] as? Double { d.setLabelTime(t) }
            if let pf = a["paintFill"] as? [Double], pf.count == 4 { d.paintBrush.color = SIMD3(pf[1], pf[2], pf[3]); d.paintBrush.erase = false; d.paintBrush.strength = 100; d.fillPart(Int(pf[0])) }
            if a["paintClear"] != nil { d.clearPaint(parts: nil) }
            if let fo = a["fili"] as? [String: Any], let f = d.fili {
                let cur = FiliSwitches(on: f.on, lines: f.settings.lines, creaseDashes: f.settings.creaseDashes, membrane: f.settings.membrane, opacity: f.settings.opacity)
                await d.applyFili(FiliSwitches(on: fo["on"] as? Bool ?? cur.on, lines: fo["lines"] as? Bool ?? cur.lines, creaseDashes: fo["creaseDashes"] as? Bool ?? cur.creaseDashes,
                                               membrane: fo["membrane"] as? Bool ?? cur.membrane, opacity: fo["opacity"] as? Double ?? cur.opacity))
            }
            if let t = a["audio"] as? Double {
                if d.lights.isEmpty { var l = SceneLight(az: 30, el: 40, dist: 2.4, radius: 0.5, color: [1, 1, 1], intensity: 3); l.raw["audioReact"] = .object(jsonObject(pairs: [("on", .bool(true)), ("strength", .num(1))])); d.lights = [l]; d.pushLights(trace: true) }
                if d.audioBake == nil { d.audioBake = AudioBake(name: "t", envelope: [0.1, 1.0, 0.3, 0.9], bucketsPerSec: 1, duration: 4) }
                d.applyAudio(at: t)
            }
            if let v = a["volTime"] as? Double { d.setVolTime(v) }
            if let kv = a["volResume"] as? [Any], kv.count == 2, let k = kv[0] as? String, let v = kv[1] as? Double { d.volResume[k] = v }
            if let v = a["dispersion"] as? Double { r.setLookWord(44, Float(v)); vp.materialChanged() }
            if let x = a["exTurn"] as? [Double], x.count == 2, var S = d.ex.solved { S.sol[Int(x[0])]?.turns = x[1]; d.ex.solved = S; d.exApply() }
            if let x = a["exAim"] as? [Double], x.count == 5, var S = d.ex.solved, S.sol[Int(x[0])] != nil {
                S.sol[Int(x[0])]?.dir = SIMD3(x[1], x[2], x[3]); S.sol[Int(x[0])]?.own = x[4]; S.sol[Int(x[0])]?.authored = true
                Explodre.rebuildWorld(&S); d.ex.solved = S; d.exApply()
            }
            if let x = a["exHold"] as? [Any], x.count == 2, let pi = x[0] as? Int, let v = x[1] as? String {
                d.ex.holds[pi] = v.isEmpty ? nil : v; d.ex.solved = nil; d.ex.restBoxes = [:]
                let sp = d.ex.motion.spread
                guard d.exEnsureSolved() else { throw TestError("no explode solve") }
                d.exSetSpread(sp)
            }
            _ = r
            try await waitUntil(60, "a frame at rest") { vp.hasFrame && !vp.isMoving }
            rec["paintTris"] = d.capturePaint()?.tris.count ?? -1
            rec["labelTime"] = d.labelTime
            rec["section"] = d.sectionOn
            rec["placements"] = d.placements.count
        case "snapshotTrip":
            // the states with no picture of their own in the gate's scene (Field clock and unfreeze offsets, advanced dispersion, the lights' mix):
            // set, taken, set elsewhere, put back: which of them are not as taken
            let d = try doc()
            guard let vp = d.viewport, let r = vp.renderer else { throw TestError("no viewport") }
            d.setVolTime(1.5); d.volResume["trip"] = 0.5
            r.setLookWord(44, 1); r.setLookWord(189, 0.6)
            if d.lights.isEmpty { var l = SceneLight(az: 30, el: 40, dist: 2.4, radius: 0.5, color: [1, 1, 1], intensity: 3); l.raw["audioReact"] = .object(jsonObject(pairs: [("on", .bool(true)), ("strength", .num(1))])); d.lights = [l]; d.pushLights(trace: true) }
            d.audioBake = AudioBake(name: "t", envelope: [0.1, 1.0, 0.3, 0.9], bucketsPerSec: 1, duration: 4)
            d.applyAudio(at: 1)
            guard let s1 = d.currentSnapshot() else { throw TestError("no snapshot") }
            d.setVolTime(0); d.volResume = [:]
            r.setLookWord(44, 0); r.setLookWord(189, 0)
            d.applyAudio(at: 3)
            await d.applySnapshot(s1)
            guard let s2 = d.currentSnapshot() else { throw TestError("no snapshot") }
            var bad: [String] = []
            if s1.volTime != s2.volTime { bad.append("volTime") }
            if s1.volResume != s2.volResume { bad.append("volResume") }
            if s1.lookRest != s2.lookRest { bad.append("lookRest") }
            if s1.mix != s2.mix { bad.append("mix") }
            rec["bad"] = bad; rec["mixEnvelope"] = s1.mix?.envelope ?? -1
        case "pictureAudit":
            // the document's properties the picture-state table does not name (and the reverse), for the batchstate gate
            let d = try doc()
            let a = d.pictureStateAudit()
            rec["unclassified"] = a.unclassified; rec["stale"] = a.stale; rec["badFields"] = a.badFields; rec["gaps"] = a.gaps
            rec["rows"] = Document.pictureState.count
        case "batchState":
            let d = try doc()
            rec["items"] = d.batchItems.map { it -> [String: Any] in
                ["id": it.id, "label": it.label, "status": it.status.rawValue, "W": it.W, "H": it.H, "SPP": it.SPP, "alpha": it.alpha,
                 "denoise": it.denoise, "result": it.resultURL?.path ?? "", "thumb": it.thumb != nil, "error": it.error ?? "",
                 "format": it.format.rawValue, "mattes": it.mattes, "catcher": it.catcher.on, "accurate": it.catcher.accurate, "kind": it.kind.rawValue,
                 "frames": it.frames, "filmDenoise": it.filmDenoise, "animCam": it.anim?.cam.rawValue ?? "", "animTurn": it.anim.flatMap { try? JSONSerialization.jsonObject(with: JSONCodec.serialize(.object($0.json))) as? [String: Any] }?["turn"] ?? [:], "animMatKeys": it.anim?.tracks?.mats.map { $0.keys } ?? [], "animSummary": it.kind == .film ? d.animSummary : "", "estimate": d.batchItemSeconds(it), "estimateAtStart": it.estimateAtStart ?? -1,
                 "estimateAtItemStart": it.estimateAtItemStart ?? -1, "seconds": it.seconds ?? -1, "times": it.times,
                 "source": d.batchItemEstimate(it).source.rawValue, "rough": d.batchItemEstimate(it).rough]
            }
            for (k, it) in d.batchItems.enumerated() {
                guard var o = (rec["items"] as? [[String: Any]])?[k] else { continue }
                if let sn = it.snapshot {
                    o["snap"] = ["roll": sn.camera.roll, "moved": sn.trackMoves?.count ?? 0, "movedAng": sn.trackMoves?.values.first?.ang ?? 0,
                                 "bloom": sn.lookRest?.bloom ?? -1, "aberration": sn.lookRest?.aberration ?? -1, "floorShadow": sn.lookRest?.floorShadow ?? -1,
                                 "bg": sn.bg ?? [], "paint": sn.paint.map { $0.tris.count + $0.logs.count } ?? -1, "exFine": sn.exFine == nil ? 0 : 1] as [String: Any]
                }
                o["uid"] = it.uid; o["fileStatus"] = it.fileStatus; o["interrupted"] = it.interrupted; o["note"] = it.note ?? ""
                o["renders"] = it.renders
                if let out = it.out { o["out"] = ["name": out.name, "bytes": out.bytes ?? -1, "sha256": out.sha256 ?? "", "os": out.os ?? ""] }
                var items = rec["items"] as! [[String: Any]]; items[k] = o; rec["items"] = items
            }
            rec["resumeShown"] = d.batchDrawer?.resumeShown ?? false
            rec["resumeText"] = d.batchDrawer?.resumeText.stringValue ?? ""
            rec["finishEnabled"] = d.batchDrawer?.finishButton.isEnabled ?? false
            rec["batchUid"] = d.batchUid ?? ""
            rec["folderRecord"] = d.batchFolderRecord.map { ["abs": $0.abs ?? "", "rel": $0.rel ?? "", "os": $0.os] } ?? [:]
            rec["renderCount"] = d.batchRenderCount
            rec["stageK"] = d.stageK ?? -1
            rec["stageRatio"] = RenderClock.shared.machine.stageRatio
            if let r = d.lastStillResult { rec["lastStill"] = Self.record(r) }
            rec["counts"] = d.batchDrawer?.counts.stringValue ?? ""
            rec["estimate"] = d.batchDrawer?.estimate.stringValue ?? ""
            rec["budgetHours"] = d.budgetHours ?? 0
            rec["running"] = d.batchRunning; rec["paused"] = d.batchPaused
            rec["start"] = d.batchDrawer?.startButton.title ?? ""
            rec["hud"] = d.viewport?.stillText ?? ""
            rec["pause"] = d.viewport.map { $0.stillPauseButton.isHidden ? "" : $0.stillPauseButton.title } ?? ""
        case "waitBatchItem":
            let d = try doc()
            let i = a["index"] as? Int ?? 0, want = a["status"] as? String ?? "done"
            try await waitUntil(1800, "batch item \(i) \(want)") { i < d.batchItems.count && d.batchItems[i].status.rawValue == want }
        case "waitBatch":
            let d = try doc()
            try await waitUntil(20, "the batch to start") { !d.batchStarting && (d.batchRunning || d.batchItems.contains { $0.status == .done }) }
            try await waitUntil(3600, "the batch") { !d.batchRunning }
            rec["flash"] = d.viewport?.flashText ?? ""
        case "aspectState":
            // the one document aspect as every view of it shows it
            let d = try doc()
            rec["safeAspect"] = d.viewport?.safeAspect ?? 0
            rec["stillAspect"] = d.stillSettings.aspect; rec["stillLong"] = d.stillSettings.longEdge; rec["filmAspect"] = d.film.aspect
            rec["filmSize"] = [d.film.size.w, d.film.size.h]
            rec["shotAspect"] = d.shotSession.map { d.shotAspect($0) } ?? 0
            rec["batchFilmAspect"] = d.batchItems.filter { $0.kind == .film }.map(\.filmAspect)
            rec["cardSeg"] = d.animRenderCard?.aspectSeg.selectedSegment ?? -1
            rec["panelSeg"] = d.viewport?.controls.look.image.aspect.selectedSegment ?? -1
            rec["keys"] = d.filmKeys.count
            rec["keyLabel"] = d.viewport?.controls.animBox.keyCount.stringValue ?? ""
            rec["filmCardKeys"] = d.filmCard?.keyCount.stringValue ?? ""
            rec["undoName"] = d.undoManager?.undoActionName ?? ""
        case "filmState":
            let d = try doc()
            rec["viewAspect"] = d.viewAspect
            rec["viewport"] = d.viewport.map { [Double($0.bounds.width), Double($0.bounds.height)] } ?? []
            rec["window"] = d.window.map { [Double($0.frame.width), Double($0.frame.height)] } ?? []
            if let v = d.viewport, let c = v.subviews.first(where: { $0 is FilmCard }) { rec["card"] = [Double(c.frame.width), Double(c.frame.height), Double(c.fittingSize.height)] }
            if let c = d.viewport?.controls {
                rec["controls"] = [Double(c.frame.width), Double(c.frame.height), Double(c.fittingSize.height)]
                rec["foot"] = c.footStack?.arrangedSubviews.map { v -> String in "\(type(of: v)) \(Int(v.frame.height)) \((v as? NSTextField)?.stringValue ?? (v as? NSButton)?.title ?? "")" } ?? []
                rec["vpParts"] = d.viewport.map { vp in vp.subviews.map { "\(type(of: $0)) \(Int($0.frame.minY)) \(Int($0.frame.height)) fit \(Int($0.fittingSize.height))" } } ?? []
            }
            func cam(_ c: OrbitCamera) -> [Double] { [c.position.x, c.position.y, c.position.z, c.target.x, c.target.y, c.target.z, c.fovDegrees] }
            rec["keys"] = d.filmKeys.map { k -> [String: Any] in
                ["camera": cam(k.look.camera), "ease": k.ease.rawValue, "envRot": k.look.env.rot,
                 "libRows": k.look.parts.map(\.libRow), "exposure": k.look.exposure ?? -1,
                 "dof": k.look.dof.map { [$0.aperture, $0.focusBias, $0.focusAbs ?? -1] } ?? []]
            }
            rec["cur"] = d.filmCur; rec["active"] = d.filmKeysActive
            let f = d.film
            rec["film"] = ["loop": f.loop, "duration": f.duration, "fps": f.fps, "longEdge": f.longEdge, "aspect": f.aspect, "samples": f.samples, "frames": f.frames,
                           "W": f.size.w, "H": f.size.h]
            rec["transparent"] = d.stillSettings.transparent; rec["alphaFormat"] = d.turntable.alphaFormat.rawValue
            rec["note"] = d.filmNote; rec["info"] = d.filmInfo != nil; rec["animCam"] = d.anim.cam.rawValue; rec["animLoop"] = d.anim.loop; rec["animSummary"] = d.animSummary; rec["animShot"] = d.anim.shot?.id ?? ""
            rec["card"] = d.viewport?.card.map { String(describing: type(of: $0)) } ?? ""
            if let fc = d.filmCard { rec["navLabel"] = fc.navShown ? fc.navLabel.stringValue : ""; rec["keyCountLabel"] = fc.keyCount.stringValue }
            if let rc = d.animRenderCard { rec["eta"] = rc.eta.stringValue; rec["renderTitle"] = rc.renderButton.title }
            rec["safeAspect"] = d.viewport?.safeAspect ?? 0
            if let c = d.viewport?.camera { rec["camera"] = cam(c) }
            rec["envRot"] = d.env.rot
            rec["previewing"] = d.filmPreviewing
        case "animState":
            // the ANIMATION drawer's state, the stage's signature, the drawer's own controls
            let d = try doc()
            rec["anim"] = d.animRecordAny; rec["auto"] = d.anim.auto
            rec["summary"] = d.animSummary; rec["moves"] = d.animDoesMove
            rec["sig"] = d.animSignature(); rec["playing"] = d.animPlaying; rec["session"] = d.animRun != nil; rec["p"] = d.animP
            rec["duration"] = d.film.duration; rec["fps"] = d.film.fps
            let b = d.viewport!.controls.animBox!
            rec["drawer"] = ["cam": AnimSettings.Cam.allCases.filter { b.camRadios[$0]?.state == .on }.map(\.rawValue), "shot": b.shotPop.titleOfSelectedItem ?? "", "shotShown": !b.shotPop.isHidden,
                             "ex": b.exBox.state == .on, "motion": b.motionBox.state == .on, "look": b.lookBox.state == .on, "loop": b.loopBox.state == .on,
                             "exEnabled": b.exBox.isEnabled, "motionEnabled": b.motionBox.isEnabled, "lookEnabled": b.lookBox.isEnabled,
                             "notes": [b.exNote.stringValue, b.motionNote.stringValue, b.lookNote.stringValue], "play": b.playButton.title, "time": b.timeLabel.stringValue,
                             "length": d.viewport!.controls.animBox.length.slider.doubleValue, "fpsSeg": b.fpsSeg.selectedSegment,
                             "footSummary": d.viewport!.controls.animSummary.stringValue, "open": d.viewport!.controls.animOpen]
            rec["keys"] = d.filmKeys.count; rec["card"] = d.viewport?.card.map { String(describing: type(of: $0)) } ?? ""
        case "stageEdit":
            // a person's edits through the same calls the panels make, each one undo step, then the stage's values:
            // exposure (EV multiplier) · quality (draft|studio|final) · material {row, part} · env (slug) · bg [r,g,b] · bloom ·
            // visible {part, on} · dispersion (0|1, the Preferences switch) · undo (count) · record: always
            let d = try doc()
            guard let vp = d.viewport, let r = vp.renderer else { throw TestError("no viewport") }
            if let e = a["exposure"] as? Double { d.editLook(final: true, "Exposure") { $0.exposure = e } }
            if let b = a["bloom"] as? Double { d.editLook(final: true, "Bloom") { $0.bloom = b } }
            if let q = a["quality"] as? String { d.applyQuality(q) }
            if let m = a["material"] as? Int { d.apply(m, to: a["part"] as? Int ?? 0) }
            if let v = a["visible"] as? [Any], v.count == 2, let pi = v[0] as? Int, let on = v[1] as? Bool { d.showPart(pi, on) }
            if let n = a["env"] as? String, let ed = d.envDrawer, let e = EnvLibrary.shared.find(n) { ed.studioClicked(e.slug); try await waitUntil(60, "the environment upload") { d.environmentSettled } }
            if let c = a["bg"] as? [Double] { d.applyBackground(c) }
            if let v = a["dispersion"] as? Double { d.setDispersionAdvanced(v > 0.5) }
            if let n = a["undo"] as? Int { for _ in 0 ..< n { d.undoManager?.undo() } }
            try await afterEdit(d, &rec)
            rec["exposure"] = Double(r.lookWord(29)); rec["bloom"] = d.look.bloom; rec["samples"] = d.stillSettings.samples; rec["quality"] = d.look.quality ?? ""
            rec["bounces"] = d.look.bounces; rec["env"] = d.env.slug; rec["bg"] = d.bgColor; rec["dispersion"] = Double(r.lookWord(44))
            rec["rows"] = (0 ..< r.scene.partCount).map { d.partMaterial($0).libRow }
            rec["visibleParts"] = (0 ..< r.scene.partCount).map { d.isPartVisible($0) }
            rec["groundPart"] = r.scene.groundPart; rec["partCount"] = r.scene.partCount
            rec["undoName"] = d.undoManager?.undoActionName ?? ""
            rec["session"] = d.animRun != nil; rec["playing"] = d.animPlaying; rec["p"] = d.animP
            if let c = vp.camera { rec["camera"] = [c.position.x, c.position.y, c.position.z, c.target.x, c.target.y, c.target.z] }
        case "animStep":
            // the stepper at progress p, the session held (as a scrub holds it)
            let d = try doc()
            guard let run = await d.animBeginPreview() else { throw TestError("no animation session") }
            if a["clock"] as? Bool == true { d.animP = a["p"] as? Double ?? 0 }   // the scrub's own place too, not only the frame
            await d.animStep(run, p: a["p"] as? Double ?? 0)
            try await Task.sleep(nanoseconds: 60_000_000)
            rec["sig"] = d.animSignature(); rec["paintCaptures"] = Document.paintCaptureCount
            rec["labelTime"] = d.labelTime; rec["animLoop"] = d.anim.loop; rec["frames"] = d.film.frames; rec["fps"] = d.film.fps
            rec["videoFrames"] = d.labels.all.compactMap { L in L.video.flatMap { d.labelVideos.frameIndex($0, at: d.labelTime) } }
        case "partBoxes":
            // every part's name and bounds as the stage holds them now (stage units)
            let d = try doc()
            rec["names"] = d.partNames
            rec["boxes"] = d.partBoxes.map { b in b.map { [$0.mn.x, $0.mn.y, $0.mn.z, $0.mx.x, $0.mx.y, $0.mx.z] } ?? [] }
            rec["perUnit"] = d.mmPerUnit
            rec["ground"] = d.groundY
        case "labelAnchor":
            // every label on part `part` rides that part's corners from now on (a label made before the part could move)
            let d = try doc()
            let pi = a["part"] as? Int ?? -1
            guard let an = d.labelAnchor(pi) else { throw TestError("no corners to anchor to on part \(pi)") }
            var st = d.labels; var ls = st.list(pi)
            for k in ls.indices { ls[k].anchor = an }
            st.set(pi, ls)
            d.commitLabels(st, from: d.labels, actionName: "Label")
            rec["labels"] = ls.count
        case "frameFault":
            // the live view after `seconds`: samples, and whether it is at rest
            let vp = try doc().viewport
            try await Task.sleep(nanoseconds: UInt64((a["seconds"] as? Double ?? 2) * 1e9))
            rec["spp"] = vp?.spp ?? -1; rec["paused"] = vp?.isPaused ?? false; rec["restarts"] = vp?.restartCount ?? -1
        case "typedFields":
            try await typedFieldsStep(&rec, try doc())
        case "panelFit":
            try await panelFitStep(a, &rec, try doc())
        case "trackState":
            // what the TRACKS rows and the document hold: key counts, roll, label anchors, undo name, drawer text
            let d = try doc()
            let t = d.anim.tracks
            rec["cameraKeys"] = t?.camera.count ?? 0; rec["envKeys"] = t?.env.count ?? 0
            rec["partTracks"] = t?.parts.map { ["parts": $0.parts, "keys": $0.keys] } ?? []
            rec["lightTracks"] = t?.lights.map { ["light": $0.light, "keys": $0.keys.count] } ?? []
            rec["emisTracks"] = t?.emis.map { ["part": $0.part, "keys": $0.keys.count] } ?? []
            rec["matTracks"] = t?.mats.map { ["part": $0.part, "keys": $0.keys] } ?? []
            rec["cameraKeyRows"] = t?.camera ?? []
            rec["cameraSmooth"] = t?.cameraSmooth ?? false; rec["easeShown"] = d.viewport?.controls.animBox.trackEase.selectedSegment ?? -1
            rec["easeOn"] = d.viewport?.controls.animBox.trackEase.isEnabled ?? false
            if let c = d.viewport?.camera { rec["camera"] = [c.position.x, c.position.y, c.position.z, c.target.x, c.target.y, c.target.z, c.fovDegrees, c.roll] }
            rec["roll"] = d.viewport?.camera?.roll ?? 0
            rec["anchored"] = d.labels.parts.enumerated().flatMap { pi, ls in ls.map { [pi, $0.anchor != nil ? 1 : 0] } }
            rec["undoName"] = d.undoManager?.undoActionName ?? ""
            rec["count"] = d.viewport?.controls.animBox.trackCount.stringValue ?? ""
            rec["denoise"] = d.film.denoise; rec["denoiseLabel"] = d.filmCard?.denoiseButton.title ?? ""
            rec["animP"] = d.animP; rec["clock"] = d.trackClock
        case "selectPart":
            // the part picked directly (a part the pointer cannot reach, such as a liquid inside glass)
            let d = try doc()
            d.selOne(a["part"] as? Int ?? -1)
            rec["selected"] = d.viewport?.selectedPart ?? -1
        case "matSet":
            // a part's material set directly, as an edit would (the reference a Steep frame is compared with): density (a medium's
            // densityScale) and base [r, g, b] through the part's own override, one undo step
            let d = try doc()
            let pi = a["part"] as? Int ?? -1
            guard pi >= 0, let rec = d.effectiveRecord(pi) else { throw TestError("no material on part \(pi)") }
            let b = (a["base"] as? [Double]) ?? (rec.vec("base") ?? []).map { MatRecord.number($0) ?? 0 }
            let old = d.partMaterial(pi)
            var s = old
            s.override = AnimTracks.material(rec, key: [0, a["density"] as? Double ?? rec.sub("medium")?.num("densityScale", 1) ?? 0, b[0], b[1], b[2]])
            d.commitPart(pi, s, from: old, actionName: "Material")
            try await Task.sleep(nanoseconds: 100_000_000)
        case "trackColoursFile":
            Document.scriptTrackColoursURL = (a["path"] as? String).map { URL(fileURLWithPath: $0) }
        case "tracksSet":
            // Tracks by value ({"tracks": {...}} as the file's anim.tracks writes them), after `lights` rig lights are added
            let d = try doc()
            if let n = a["lights"] as? Int { for _ in 0 ..< n { d.addLight() } }
            if let t = a["tracks"] as? [String: Any] {
                guard case .object(let o) = try JSONCodec.parse(try JSONSerialization.data(withJSONObject: t)) else { throw TestError("tracks is not an object") }
                d.anim.tracks = AnimTracks(json: o); d.animTouch(); d.animChanged()
            }
            rec["moves"] = d.animDoesMove; rec["lights"] = d.lights.count; rec["tracks"] = d.anim.tracks != nil
        case "animSetTo":
            // the drawer's controls clicked to the asked state: cam, shot (title), explodre, motion, look, loop
            let d = try doc(), b = d.viewport!.controls.animBox!
            func want(_ box: NSButton, _ on: Bool?) { if let on, (box.state == .on) != on, box.isEnabled { box.performClick(nil) } }
            if let c = a["cam"] as? String, let cam = AnimSettings.Cam(rawValue: c) {
                if cam == .shot, let t = a["shot"] as? String { b.camRadios[.shot]?.performClick(nil); b.shotPop.selectItem(withTitle: t); NSApp.sendAction(b.shotPop.action!, to: b.shotPop.target, from: b.shotPop) }
                else { b.camRadios[cam]?.performClick(nil) }
            }
            want(b.exBox, a["explodre"] as? Bool); want(b.motionBox, a["motion"] as? Bool); want(b.lookBox, a["look"] as? Bool); want(b.loopBox, a["loop"] as? Bool)
            try await Task.sleep(nanoseconds: 150_000_000)
            rec["anim"] = d.animRecordAny
        case "waitAnimEnd":
            let d = try doc()
            try await waitUntil(60, "the animation to end") { !d.animPlaying && d.animRun == nil && d.animEnding?.isCancelled != true }
            await d.animEnding?.value
            rec["sig"] = d.animSignature()
        case "animRenderState":
            let d = try doc()
            rec["signatures"] = Document.lastAnimSignatures
            rec["cameras"] = Document.lastMovieCameras.map { [$0.position.x, $0.position.y, $0.position.z, $0.target.x, $0.target.y, $0.target.z, $0.fovDegrees] }
            rec["sig"] = d.animSignature(); rec["session"] = d.animRun != nil
        case "farmSetup":
            // Superimpute for a movie: the same record a still's op takes ({"on", "computers": [...], "pretend", "release"})
            if let si = a["superimpute"] as? [String: Any] {
                Prefs.scriptUseOtherComputers = si["on"] as? Bool ?? true
                SuperimputeRun.testPretend = si["pretend"] as? String
                SuperimputeRun.testRelease = si["release"] as? String
                if let cs = si["computers"] as? [[String: Any]] {
                    try Computers.save(cs.map { c in
                        var x = Computer(name: c["name"] as? String ?? "", address: c["address"] as? String ?? "", user: c["user"] as? String ?? "",
                                         worker: c["worker"] as? String ?? "")
                        x.enabled = c["enabled"] as? Bool ?? true
                        return x
                    })
                }
            }
        case "filmSet":
            // the Film's own settings by value (a size the card has no button for): longEdge, aspect, samples, fps, duration
            let d = try doc()
            var f = d.film
            if let v = a["longEdge"] as? Int { f.longEdge = v }
            if let v = a["aspect"] as? Double { f.aspect = v }
            if let v = a["samples"] as? Int { f.samples = v }
            if let v = a["fps"] as? Int { f.fps = v }
            if let v = a["duration"] as? Double { f.duration = v }
            if let v = a["denoise"] as? Bool { f.denoise = v }
            d.setFilm(f)
            rec["film"] = ["longEdge": d.film.longEdge, "samples": d.film.samples, "frames": d.film.frames, "fps": d.film.fps, "aspect": d.film.aspect]
        case "waitFilm":
            let d = try doc()
            try await waitUntil(20, "the film to start") { d.movieRecording }
            // a fault on the other computers once this many frames have landed: "exit" (its worker dies), "stall", "busy", "drop", "slow", "badframe"
            if let fault = a["farmFault"] as? [String: Any], let at = fault["at"] as? Int {
                try await waitUntil(1800, "\(at) frames landed") { !d.movieRecording || (d.movieProgress?.done ?? 0) >= at }
                if d.movieRecording, let farm = Document.liveFarm { farm.inject(fault["kind"] as? String ?? "exit"); rec["faultAtFrames"] = d.movieProgress?.done ?? -1 }
            }
            if let s = a["stopAfter"] as? Double {
                try await Task.sleep(nanoseconds: UInt64(s * 1e9))
                d.viewport?.stillStopButton.performClick(nil)
            }
            try await waitUntil(3600, "the film") { !d.movieRecording && d.animRenderCard?.isHidden != true }
            try await Task.sleep(nanoseconds: 200_000_000)
            if let o = d.lastFilm {
                rec["film"] = ["path": o.url.path, "frames": o.frames, "planned": o.planned, "failure": o.failure ?? "", "stopped": o.stopped,
                               "seconds": o.seconds, "encodeSeconds": o.encodeSeconds, "bytes": o.bytes, "output": o.output, "codec": o.codec]
            }
            rec["cameras"] = Document.lastMovieCameras.map { [$0.position.x, $0.position.y, $0.position.z, $0.target.x, $0.target.y, $0.target.z, $0.fovDegrees] }
            rec["note"] = d.filmNote
            rec["synced"] = FilmChunks.synced
            if let o = d.lastFilm { rec["line"] = d.filmOutcomeLine(o) }
            rec["moments"] = Document.lastMovieMoments; rec["poseSeconds"] = Document.lastMoviePoseSeconds
            rec["blurRefused"] = d.lastFilm?.blurRefused ?? ""; rec["filmBlur"] = d.film.blur
            rec["labelFrames"] = Document.lastMovieLabelFrames.sorted { $0.key < $1.key }.map { $0.value }
            rec["labelTimeAfter"] = d.labelTime
            // worker programs still running on this Mac a moment after the film (a loopback computer that was not let go)
            try await Task.sleep(nanoseconds: 1_500_000_000)
            let pg = Process(), pgOut = Pipe()
            pg.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep"); pg.arguments = ["-f", "superimpute-worker --proto"]; pg.standardOutput = pgOut
            if (try? pg.run()) != nil { pg.waitUntilExit(); rec["workers"] = String(decoding: pgOut.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).split(separator: "\n").count }
            if let fm = d.lastFilm?.farm {
                rec["farm"] = ["line": fm.line, "shares": fm.shares.map { ["name": $0.name, "frames": $0.frames] }, "states": fm.states, "givenBack": fm.givenBack,
                               "bytesIn": fm.bytesIn, "bytesUp": fm.bytesUp, "aloneSeconds": fm.aloneSeconds]
            }
            if let c = d.viewport?.camera { rec["cameraAfter"] = [c.position.x, c.position.y, c.position.z, c.target.x, c.target.y, c.target.z, c.fovDegrees] }
            rec["envRotAfter"] = d.env.rot
        case "filmOffer":
            // the unfinished-film offer on the stage: {do: state (waits `wait` seconds for it) | resume | keep}, and the records kept
            let d = try doc()
            let act = a["do"] as? String ?? "state"
            if let w = a["wait"] as? Double { try? await waitUntil(w, "the offer") { d.filmKeep.offer != nil } }
            try await waitUntil(120, "the pieces to be read") { d.filmKeep.looking == 0 }
            if act == "resume" {
                guard let b = d.filmKeep.resumeButton else { throw TestError("no Resume to press") }
                d.lastFilm = nil
                b.performClick(nil)
                try await waitUntil(3600, "the resumed film") { d.filmKeep.resumeID == nil && !d.movieRecording && !d.batchRunning }
            } else if act == "keep" {
                guard let b = d.filmKeep.keepButton else { throw TestError("no Keep to press") }
                b.performClick(nil)
                try await Task.sleep(nanoseconds: 300_000_000)
                try await waitUntil(600, "Keep") { FilmRegistry.active.isEmpty }
            }
            try await Task.sleep(nanoseconds: 300_000_000)
            try await waitUntil(120, "the pieces to be read") { d.filmKeep.looking == 0 }
            rec["scanOnMain"] = FilmChunks.scannedOnMain
            rec["scanSeconds"] = FilmChunks.scanSeconds
            rec["shown"] = d.filmKeep.offer != nil
            rec["text"] = d.filmKeep.label?.stringValue ?? ""
            rec["resume"] = d.filmKeep.resumeButton != nil
            rec["resumed"] = d.filmKeep.lastResumed
            rec["jobs"] = FilmRegistry.all().count
            if let o = d.lastFilm { rec["film"] = ["path": o.url.path, "frames": o.frames, "planned": o.planned, "failure": o.failure ?? "", "stopped": o.stopped] }
        case "waitFilmPreview":
            let d = try doc()
            try await waitUntil(20, "the preview to start") { d.filmPreviewing || d.animEndBusy }
            if let s = a["shotAt"] as? String {
                try await Task.sleep(nanoseconds: UInt64((a["shotDelay"] as? Double ?? 1.5) * 1e9))
                rec["shot"] = try screenshot(d.windowControllers.first!.window!, s)
                rec["midCamera"] = d.viewport?.camera.map { [$0.position.x, $0.position.y, $0.position.z] } ?? []
            }
            try await waitUntil(600, "the preview") { !d.filmPreviewing && !d.animEndBusy }
            try await Task.sleep(nanoseconds: 200_000_000)
            if let c = d.viewport?.camera { rec["camera"] = [c.position.x, c.position.y, c.position.z, c.target.x, c.target.y, c.target.z, c.fovDegrees] }
        case "timeline":
            // real presses on the Film timeline: a dot (jump), a segment's chip (ease), the ✕ above the current dot, a drag
            let d = try doc()
            guard let tl = d.filmCard?.timeline, let w = tl.window else { throw TestError("no timeline") }
            tl.scrollToVisible(tl.bounds)
            let i = a["index"] as? Int ?? 0
            func wp(_ p: NSPoint) -> NSPoint { tl.convert(p, to: nil) }
            rec["hit"] = hitName(w, wp(tl.dotPoint(i)))
            w.makeKey()
            switch a["action"] as? String {
            case "chip": try await press(w, [wp(tl.chipPoint(i))])
            case "delete": try await press(w, [wp(tl.deletePoint(i))])
            case "drag":
                let to = a["to"] as? Int ?? i, p0 = tl.dotPoint(i), p1 = tl.dotPoint(to)
                try await press(w, (0 ... 8).map { k in wp(NSPoint(x: p0.x + (p1.x - p0.x) * CGFloat(k) / 8, y: p0.y)) })
            default: try await press(w, [wp(tl.dotPoint(i))])
            }
            try await Task.sleep(nanoseconds: 300_000_000)
            rec["eases"] = d.filmKeys.map(\.ease.rawValue); rec["cur"] = d.filmCur; rec["count"] = d.filmKeys.count
        case "exResolve":
            // Explodre's solve dropped and run again on what the parts' rest geometry reads now
            let d = try doc()
            d.ex.solved = nil
            var done = false
            d.exSolveAsync { _ in done = true }
            try await waitUntil(60, "the solve") { done }
        case "dolly":
            // the camera `factor` times closer to its target (a gate's zoom), set directly
            let d = try doc()
            guard let vp = d.viewport, var c = vp.camera else { throw TestError("no camera") }
            let f = a["factor"] as? Double ?? 2
            c.position = c.target + (c.position - c.target) / f
            vp.camera = c
            try await Task.sleep(nanoseconds: 100_000_000)
            rec["cam"] = [c.position.x, c.position.y, c.position.z, c.target.x, c.target.y, c.target.z, c.fovDegrees]
        case "zoomGesture":
            // the scroll wheel's dolly `times` times by `factor` (OrbitCamera.dolly inside the orbit's limits); the camera,
            // the held distance and the limits after it
            let d = try doc()
            guard let vp = d.viewport else { throw TestError("no viewport") }
            for _ in 0 ..< (a["times"] as? Int ?? 0) { vp.dollyGesture(a["factor"] as? Double ?? 1) }
            try await Task.sleep(nanoseconds: 100_000_000)
            guard let c = vp.camera else { throw TestError("no camera") }
            let lim = OrbitCamera.limits(subjectRadius: vp.subjectRadius, held: vp.orbitHeld)
            rec["cam"] = [c.position.x, c.position.y, c.position.z, c.target.x, c.target.y, c.target.z, c.fovDegrees]
            rec["held"] = vp.orbitHeld; rec["lo"] = lim.lo; rec["hi"] = lim.hi; rec["r"] = vp.subjectRadius
        case "photo":
            // the photo behind the model: {"set": path} through the drawer's button, {"clear": true}, a patch of its
            // record, {"match": lines} laid in Match and kept; the record and the stage's placement come back
            let d = try doc()
            guard let vp = d.viewport else { throw TestError("no viewport") }
            if let p = a["set"] as? String { Document.scriptPhoto = URL(fileURLWithPath: p); d.envDrawer?.photoButton.performClick(nil); if d.photo == nil { d.choosePhoto() } }
            if a["clear"] as? Bool == true { d.clearPhoto() }
            if let patch = a["patch"] as? [String: Any] {
                d.editPhoto(final: true, "Photo") { p in
                    for (k, v) in patch {
                        switch k {
                        case "x": p.x = v as? Double ?? p.x
                        case "y": p.y = v as? Double ?? p.y
                        case "s": p.s = v as? Double ?? p.s
                        case "r": p.r = v as? Double ?? p.r
                        case "refl": p.refl = v as? Double ?? p.refl
                        case "far": p.far = v as? Double ?? p.far
                        case "lock": p.lock = v as? Bool ?? p.lock
                        default: break
                        }
                    }
                }
            }
            if let lines = a["match"] as? [[Double]] {
                d.openPhotoMatch(); d.match?.lines = lines; d.matchApply()
                rec["matchOK"] = d.match?.ok ?? false
                d.closePhotoMatch(keep: true)
            }
            try await Task.sleep(nanoseconds: 300_000_000)
            closeUndoGroup()
            if let p = d.photo { rec["photo"] = ["w": p.w, "h": p.h, "x": p.x, "y": p.y, "s": p.s, "r": p.r, "far": p.far, "refl": p.refl, "lock": p.lock] }
            if let c = vp.camera { rec["camera"] = CameraView(c).json; rec["roll"] = c.roll }
            let f = vp.viewFrame
            rec["frame"] = [Double(f.rect.minX), Double(f.view.height - f.rect.maxY), Double(f.rect.width), Double(f.rect.height)]
            rec["view"] = [Double(f.view.width), Double(f.view.height)]
        case "setCamera":
            // a gate's reference camera, set directly (not a control)
            let d = try doc()
            guard let vp = d.viewport, var c = vp.camera, let v = a["camera"] as? [Double], v.count == 7 else { throw TestError("no camera") }
            c.position = SIMD3(v[0], v[1], v[2]); c.target = SIMD3(v[3], v[4], v[5]); c.fovDegrees = v[6]
            vp.camera = c
            try await Task.sleep(nanoseconds: 100_000_000)
        case "specksStep":
            // a frame of the loop (Particles drift): the specks moved to fraction u; the seconds the step took, the speck count
            let d = try doc()
            d.stepSpecks(u: a["u"] as? Double ?? 0)
            rec["seconds"] = Document.lastSpeckStepSeconds
            rec["specks"] = d.speckMotion.reduce(0) { $0 + $1.specks.count }
            rec["drifting"] = d.speckMotion.contains { $0.drift > 0 }
            try await Task.sleep(nanoseconds: 200_000_000)
        case "filiState":
            // the cage as the stage holds it: the panel's row, the GPU's stones and parts, the floor, the lines
            let d = try doc()
            guard let vp = d.viewport, let r = vp.renderer else { throw TestError("no renderer") }
            let c = vp.controls
            rec["row"] = !c.filiRow.isHidden
            rec["boxes"] = [c.filiBox, c.filiLinesBox, c.filiCreaseBox, c.filiMembraneBox].map { ["on": $0.state == .on, "enabled": $0.isEnabled] }
            rec["block"] = d.fili.map { ["on": $0.on, "lines": $0.settings.lines, "creaseDashes": $0.settings.creaseDashes, "membrane": $0.settings.membrane,
                                         "opacity": $0.settings.opacity] } ?? NSNull()
            rec["split"] = r.scene.filiSplit
            rec["accumBytes"] = r.accum?.length ?? 0
            rec["traceSize"] = [r.width, r.height]
            rec["spheres"] = r.scene.sphereCount
            rec["partCount"] = r.scene.partCount
            rec["renderParts"] = r.scene.renderPartCount
            rec["segments"] = r.scene.filiLines?.count ?? 0
            rec["groundY"] = vp.camera?.groundY ?? .nan
            rec["parts"] = d.partNames
            rec["filterBits"] = r.scene.filterBits
            rec["viewPoints"] = r.viewHeightPoints
            if let cam = vp.camera {
                let b = cam.basis
                rec["cam"] = ["pos": [cam.position.x, cam.position.y, cam.position.z], "right": [b.right.x, b.right.y, b.right.z],
                              "up": [b.up.x, b.up.y, b.up.z], "fwd": [b.forward.x, b.forward.y, b.forward.z], "tanF": tan(cam.fovDegrees * Double.pi / 360)]
            }
        case "filiOpacity":
            // rtFiliSet('opacity'): no control on the Mac; the scene swap a file's opacity change makes
            let d = try doc()
            guard let v = a["value"] as? Double else { throw TestError("no value") }
            d.setFiliOpacity(v)
        case "waitHighlight":
            // Click for a Highlight placed `count` highlights, and the dome it may have changed is on the GPU
            let d = try doc(), n = a["count"] as? Int ?? 1
            try await waitUntil(60, "the highlight") { d.highlightsPlaced >= n && d.environmentSettled }
            rec["placed"] = d.highlightsPlaced
        case "shiftSetup":
            // gate shift's camera: aimed at the first part's box center from an elevation and azimuth (degrees)
            try shiftSetup(a)
            try await Task.sleep(nanoseconds: 100_000_000)
        case "shiftState":
            for (k, v) in try shiftStateRecord(a) { rec[k] = v }
        case "waitScene":
            // a scene change reloads the stage: wait for it, then for a frame at rest
            let d = try doc()
            try await Task.sleep(nanoseconds: 100_000_000)
            try await waitUntil(120, "the scene to reload") { d.isReady }
            guard let vp = d.viewport else { throw TestError("no viewport") }
            try await waitUntil(60, "a frame at rest") { vp.hasFrame && !vp.isMoving }
        case "menu":
            // a menu-bar item by "Menu/Item" path: validated as the menu bar validates it, then chosen
            let path = (a["path"] as? String ?? "").split(separator: "/", maxSplits: 1).map(String.init)
            guard path.count == 2, let top = NSApp.mainMenu?.items.first(where: { $0.title == path[0] })?.submenu else { throw TestError("no menu \(path.first ?? "")") }
            top.update()
            guard let i = top.items.firstIndex(where: { $0.title == path[1] || $0.title.hasPrefix(path[1] + " ") }) else { throw TestError("no item \(path[1]) in \(path[0])") }
            let it = top.items[i]
            var mods: [String] = []
            if it.keyEquivalentModifierMask.contains(.command) { mods.append("cmd") }
            if it.keyEquivalentModifierMask.contains(.shift) { mods.append("shift") }
            if it.keyEquivalentModifierMask.contains(.option) { mods.append("option") }
            // a script run's app is never active, so the item is validated and sent along the document window's
            // responder chain as AppKit does for the key window
            let (target, enabled) = menuTarget(it, current?.windowControllers.first?.window)
            rec["item"] = ["title": it.title, "key": it.keyEquivalent, "mods": mods, "enabled": enabled, "state": it.state == .on]
            if a["probe"] as? Bool != true {
                guard enabled, let target, let act = it.action else {
                    if a["lenient"] as? Bool == true { rec["skipped"] = true; return }
                    throw TestError("\(it.title) is disabled")
                }
                NSApp.sendAction(act, to: target, from: it)
                try await Task.sleep(nanoseconds: 150_000_000)
                closeUndoGroup()
            }
        case "partDoubleClick":
            // two real presses (click counts 1, 2) on a parts row: on its name, or on its empty end ("at": "end")
            let d = try doc(), w = try window(d)
            guard let vp = d.viewport, let i = a["row"] as? Int, let row = vp.parts.row(for: i) else { throw TestError("no row") }
            row.scrollToVisible(row.bounds)
            let lp = a["at"] as? String == "end" ? NSPoint(x: row.chip.frame.minX - 4, y: row.bounds.midY) : NSPoint(x: row.label.frame.minX + 6, y: row.bounds.midY)
            let p = row.convert(lp, to: nil)
            w.makeKey()
            for n in 1 ... (a["clicks"] as? Int ?? 2) {
                w.sendEvent(mouseEvent(.leftMouseDown, w, p, clicks: n))
                w.sendEvent(mouseEvent(.leftMouseUp, w, p, clicks: n))
            }
            try await Task.sleep(nanoseconds: 150_000_000)
            rec["hit"] = hitName(w, p); rec["editing"] = row.field != nil; rec["editorPart"] = d.editorPart
        case "typeKeys":
            // key events to the key window's first responder; "end": "return" or "escape" finishes
            let d = try doc(), w = try window(d)
            func key(_ c: String, _ code: UInt16) {
                for t in [NSEvent.EventType.keyDown, .keyUp] {
                    if let e = NSEvent.keyEvent(with: t, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                windowNumber: w.windowNumber, context: nil, characters: c, charactersIgnoringModifiers: c,
                                                isARepeat: false, keyCode: code) { w.sendEvent(e) }
                }
            }
            for ch in (a["text"] as? String ?? "") { key(String(ch), 0) }
            // named keys, plain (no modifiers): down, up, space, return
            for k in a["keys"] as? [String] ?? [] {
                switch k {
                case "down": key("\u{F701}", 125)
                case "up": key("\u{F700}", 126)
                case "space": key(" ", 49)
                case "return": key("\r", 36)
                default: throw TestError("no key \(k)")
                }
                try await Task.sleep(nanoseconds: 120_000_000)
            }
            rec["firstResponder"] = w.firstResponder.map { String(describing: type(of: $0)) } ?? ""
            rec["editorPart"] = d.editorPart; rec["selected"] = d.viewport?.selectedPart ?? -1
            switch a["end"] as? String {
            case "return": key("\r", 36)
            case "escape": key("\u{1b}", 53)
            default: break
            }
            try await Task.sleep(nanoseconds: 150_000_000)
            closeUndoGroup()
        case "partAX":
            // what VoiceOver reads on a part row (or group folder), and optionally one of its actions by name
            let d = try doc()
            guard let vp = d.viewport else { throw TestError("no viewport") }
            let el: NSView
            if let g = a["group"] as? String { guard let v = vp.parts.groupRows.first(where: { $0.group.name == g }) else { throw TestError("no group \(g)") }; el = v }
            else { guard let i = a["row"] as? Int, let v = vp.parts.row(for: i) else { throw TestError("no row") }; el = v }
            rec["element"] = el.isAccessibilityElement(); rec["role"] = el.accessibilityRole()?.rawValue ?? ""
            rec["roleDescription"] = el.accessibilityRoleDescription() ?? ""; rec["label"] = el.accessibilityLabel() ?? ""
            rec["value"] = (el.accessibilityValue() as? String) ?? ""
            let acts = el.accessibilityCustomActions() ?? []
            rec["actions"] = acts.map(\.name)
            if let n = a["action"] as? String {
                guard let act = acts.first(where: { $0.name == n }) else { throw TestError("no action \(n)") }
                rec["performed"] = act.handler?() ?? false
                try await Task.sleep(nanoseconds: 200_000_000)
                closeUndoGroup()
            }
            if a["press"] as? Bool == true { rec["performed"] = el.accessibilityPerformPress(); try await Task.sleep(nanoseconds: 150_000_000) }
        case "hdri":
            // HDRI Edit through its own controls: "do" open · expand {index} · set {index, key, text} (typed into the
            // slider's field) · toggle {index} · add · reset · export {path} · import {path} · close; then its state
            let d = try doc()
            func settle(_ h: HDRIEditor) async throws { try await waitUntil(30, "the dome") { !h.compositing } }
            switch a["do"] as? String ?? "" {
            case "open":
                d.envDrawer?.hdriButton.performClick(nil)
                try await waitUntil(30, "the editor") { d.hdriEditor != nil && d.hdriEditor!.composites > 0 }
            case "close":
                guard let h = d.hdriEditor else { throw TestError("no editor") }
                h.window?.performClose(nil)
                try await waitUntil(60, "the dome to settle") { d.hdriEditor == nil && d.environmentSettled }
                closeUndoGroup()
            case "state": break
            default:
                guard let h = d.hdriEditor else { throw TestError("no editor") }
                let i = a["index"] as? Int ?? 0
                switch a["do"] as? String ?? "" {
                case "expand": guard i < h.rows.count else { throw TestError("no row \(i)") }; h.rows[i].disclosure.performClick(nil)
                case "set":
                    guard i < h.rows.count, let r = h.rows[i].sliders[a["key"] as? String ?? ""] else { throw TestError("no slider") }
                    r.type(a["text"] as? String ?? "")
                case "toggle": guard i < h.rows.count else { throw TestError("no row \(i)") }; h.rows[i].onBox.performClick(nil)
                case "add": h.addButton.performClick(nil)
                case "reset": h.resetButton.performClick(nil)
                case "export", "import":
                    HDRIEditor.scriptURL = try url(a)
                    defer { HDRIEditor.scriptURL = nil }
                    (a["do"] as? String == "export" ? h.exportButton : h.importButton).performClick(nil)
                default: throw TestError("no hdri step")
                }
                try await settle(h)
            }
            if let h = d.hdriEditor {
                rec["open"] = true; rec["real"] = h.real; rec["rows"] = h.rows.count
                rec["strobes"] = h.strobes.map { ["name": $0.name, "enabled": $0.enabled, "intensity": $0.intensity, "userAdded": $0.userAdded] as [String: Any] }
                rec["preview"] = h.preview.image.map { [$0.size.width, $0.size.height] } ?? []
                rec["childWindow"] = h.window?.parent === d.windowControllers.first?.window
                rec["dome"] = [h.original.width, h.original.height]
                if let pw = h.window, let dw = d.windowControllers.first?.window { rec["frames"] = [pw.frame, dw.frame, dw.convertToScreen(dw.contentLayoutRect)].map { [$0.minX, $0.minY, $0.width, $0.height] } }
                if let shot = a["shot"] as? String, let w = h.window { try await Task.sleep(nanoseconds: 300_000_000); rec["shot"] = try screenshot(w, shot) }
            } else { rec["open"] = false }
            rec["recipe"] = HDRIEdit.strobes(d.env.hdriRecipe).map { ["count": $0.strobes.count, "real": $0.real, "names": $0.strobes.map(\.name),
                                                                       "intensities": $0.strobes.map(\.intensity)] as [String: Any] } ?? [:]
        case "loadAudio":
            // Load… in the Light Rig with `path` as the open panel's answer; the envelope lands off the main thread
            let d = try doc()
            Document.scriptAudioURL = try url(a)
            defer { Document.scriptAudioURL = nil }
            d.envDrawer?.rig.audioLoad.performClick(nil)
            try await waitUntil(30, "the track") { d.audioBake != nil }
            closeUndoGroup()
        case "audioAt":
            // the stage's light mix at clip time `t` (what a Film or Turntable frame there renders with)
            let d = try doc()
            guard let r = d.viewport?.renderer else { throw TestError("no renderer") }
            if let t = a["t"] as? Double { d.applyAudio(at: t) } else { d.resetBreakupPhase() }
            rec["envelope"] = d.audioBake.map { b in (a["t"] as? Double).map { b.at($0) } ?? -1 } ?? -1
            rec["mix"] = Array(UnsafeBufferPointer(start: r.lightMix.contents().assumingMemoryBound(to: Float.self), count: 4 * LightRig.kernelMax)).map(Double.init)
            rec["track"] = d.audioBake.map { ["name": $0.name, "buckets": $0.envelope.count, "duration": $0.duration] as [String: Any] } ?? [:]
            rec["label"] = d.envDrawer?.rig.audioLabel.stringValue ?? ""
            rec["reactive"] = d.lights.map(\.audioReact.on)
        case "looks":
            // Looks: `action` capture | apply (index) | rename (index, name) | delete | move (index, by) | renderAll |
            // lens (index) | tint (part, base: a part's edited copy in that color) | hide (part) | state; every
            // action records the Looks and the stage's parts after it
            let d = try doc()
            guard let vp = d.viewport, let r = vp.renderer else { throw TestError("no viewport") }
            let i = a["index"] as? Int ?? 0
            switch a["action"] as? String ?? "state" {
            case "capture": d.captureLook()
            case "apply": d.applyLook(at: i)
            case "rename": d.renameLook(i, a["name"] as? String ?? "")
            case "delete": d.deleteLook(i)
            case "move": d.moveLook(i, by: a["by"] as? Int ?? 1)
            case "renderAll": d.renderAllLooks()
            case "lens": d.lensTakeLook(at: i)
            case "tint":
                let pi = a["part"] as? Int ?? 0, b = a["base"] as? [Double] ?? [1, 0, 0]
                d.openEditor(pi)
                guard var m = d.editableRecord(pi) else { throw TestError("no record for part \(pi)") }
                m.fields["base"] = .array(b.map { .number($0) })
                d.editorEdited(m, final: true)
            case "hide", "show":
                // part −1: the part under the lens's center when hidden, that same part when shown again
                let show = a["action"] as? String == "show"
                let pi = (a["part"] as? Int ?? 0) < 0 ? (show ? lensHiddenPart : vp.lens?.target ?? -1) : a["part"] as? Int ?? 0
                guard pi >= 0 else { throw TestError("no lens target") }
                if !show { lensHiddenPart = pi }
                d.setPartVisible(pi, show)
                rec["part"] = pi
            case "assign":
                guard let mi = Swatches.shared.catalog?.library.materials.firstIndex(where: { $0.name == a["name"] as? String }) else { throw TestError("no material \(a["name"] ?? "")") }
                d.apply(mi, to: a["part"] as? Int ?? 0)
            case "settings":
                if let v = a["longEdge"] as? Int { d.stillSettings.longEdge = v }
                if let v = a["samples"] as? Int { d.stillSettings.samples = v }
                if let v = a["aspect"] as? Double { d.stillSettings.aspect = v }
                d.stillSettings.denoise = false
            default: break
            }
            if !["state", "renderAll", "settings", "rename", "move", "delete", "capture", "lens"].contains(a["action"] as? String ?? "state") { try await afterEdit(d, &rec) }
            closeUndoGroup()
            rec["looks"] = d.looks.map { l -> [String: Any] in
                ["name": l.name, "parts": l.parts.map { p -> [String: Any] in
                    ["uid": p.uid ?? "", "name": p.name, "mat": p.mat?["name"]?.string ?? "", "override": p.matOverride?["base"]?.doubles ?? [], "visible": p.visible]
                }]
            }
            func base(_ m: MatRecord?) -> [Double] { let v = m?.vec("base") ?? []; return v.indices.map { MatRecord.at(v, $0) } }
            rec["stage"] = d.lookParts.map { pi -> [String: Any] in
                let pm = d.partMaterial(pi)
                return ["name": d.partNames[pi], "row": pm.libRow, "mat": d.matRows.indices.contains(pm.libRow) ? d.matRows[pm.libRow].string("name") ?? "" : "",
                        "override": base(pm.override), "visible": d.isPartVisible(pi), "word": Int(r.scene.partWord(pi))]
            }
            rec["rows"] = vp.controls.looks.rows.prefix(d.looks.count).map(\.applyButton.title)
            rec["panelShown"] = !vp.controls.looks.isHiddenOrHasHiddenAncestor
            rec["batch"] = d.batchItems.map { it -> [String: Any] in
                ["label": it.label, "status": it.status.rawValue, "result": it.resultURL?.path ?? "",
                 "parts": d.lookParts.map { pi -> [String: Any] in
                    guard let s = it.snapshot, pi < s.parts.count else { return [:] }
                    let pm = s.parts[pi]
                    return ["row": pm.libRow, "override": base(pm.override), "visible": s.visible.map { pi < $0.count ? $0[pi] : true } ?? true]
                 }]
            }
            rec["lens"] = vp.lens.map { l -> [String: Any] in ["look": l.look?.look.name ?? "", "chip": l.panel.materialChip.isHidden ? "" : l.panel.materialChip.label.stringValue,
                                                                 "apply": l.panel.applyButton.isEnabled] } ?? [:]
            rec["undo"] = d.undoManager?.undoActionName ?? ""
        case "moods":
            // Moods: `action` apply (id, seed) | roll | plan (id, seed: the plan alone, nothing applied) | plans (cases:
            // [{id, seed}]: each plan with the parts it was made from, for the web's node check) | tint (part, base) |
            // open (the strip) | state; every action records the mood worn and the stage after it
            let d = try doc()
            guard let vp = d.viewport, let r = vp.renderer else { throw TestError("no viewport") }
            let id = a["id"] as? String ?? "night-lozenge", seed = a["seed"] as? Int ?? 1
            try await waitUntil(120, "the last mood's exposure fit") { !d.moodFitting && d.stillJob == nil }
            switch a["action"] as? String ?? "state" {
            case "apply":
                guard let p = d.applyMood(id, seed: seed) else { throw TestError("mood \(id) did not apply") }
                try await waitUntil(120, "the mood's exposure fit") { !d.moodFitting }
                rec["plan"] = p.json
            case "applyEdit":
                // the person edits while the exposure fit runs: `edit` material (row 3 on the first part) | exposure (0.37)
                guard let p = d.applyMood(id, seed: seed) else { throw TestError("mood \(id) did not apply") }
                rec["fittingAtEdit"] = d.moodFitting
                let pi = (0 ..< r.scene.partCount).first { $0 != r.scene.groundPart } ?? 0
                if a["edit"] as? String == "exposure" { d.editLook(final: true, "Exposure") { $0.exposure = 0.37 } } else { d.apply(a["row"] as? Int ?? 3, to: pi) }
                try await waitUntil(120, "the mood's exposure fit") { !d.moodFitting }
                try await Task.sleep(nanoseconds: 200_000_000)
                rec["plan"] = p.json; rec["part"] = pi; rec["row"] = d.partMaterial(pi).libRow; rec["exposure"] = Double(r.lookWord(29))
            case "roll":
                rec["plan"] = d.rollMood()?.json ?? [:]
                try await waitUntil(120, "the mood's exposure fit") { !d.moodFitting }
            case "pickTwice":
                // a tile picked twice (each a fresh seed), then the first seed typed back into the field
                let pa = d.pickMood(id)?.json ?? [:]
                try await waitUntil(120, "the mood's exposure fit") { !d.moodFitting }
                try await waitUntil(120, "the mood's studio") { d.environmentSettled }
                let pb = d.pickMood(id)?.json ?? [:]
                try await waitUntil(120, "the mood's exposure fit") { !d.moodFitting }
                try await waitUntil(120, "the mood's studio") { d.environmentSettled }
                let f = vp.controls.moods.seedField
                rec["fieldAfterB"] = f.stringValue
                f.stringValue = String(pa["seed"] as? Int ?? 1)
                _ = f.sendAction(f.action, to: f.target)
                try await waitUntil(120, "the mood's exposure fit") { !d.moodFitting }
                rec["pickA"] = pa; rec["pickB"] = pb
                rec["typed"] = d.mood.map { d.moodPlan($0.id, seed: $0.seed)?.plan.json ?? [:] } ?? [:]
            case "plan":
                rec["plan"] = d.moodPlan(id, seed: seed)?.plan.json ?? [:]
            case "plans":
                let ps = d.moodParts()
                rec["parts"] = ps.map { ["name": $0.name, "size": $0.size] as [String: Any] }
                rec["plans"] = (a["cases"] as? [[String: Any]] ?? []).map { c -> [String: Any] in
                    d.moodPlan(c["id"] as? String ?? "", seed: c["seed"] as? Int ?? 1)?.plan.json ?? [:]
                }
            case "tint":
                let pi = a["part"] as? Int ?? 0, b = a["base"] as? [Double] ?? [1, 0, 0]
                d.openEditor(pi)
                guard var m = d.editableRecord(pi) else { throw TestError("no record for part \(pi)") }
                m.fields["base"] = .array(b.map { .number($0) })
                d.editorEdited(m, final: true)
            case "open":
                vp.controls.moodsButton.performClick(nil)
            case "set":
                // the strip's Color / Light switch, clicked as a person does
                let sc = vp.controls.moods.setControl
                sc.selectedSegment = (a["set"] as? String) == "light" ? 1 : 0
                _ = sc.sendAction(sc.action, to: sc.target)
            case "keys":
                // ↓ / ↑ as real key events through the window, the strip open: the viewport focused (↓ ↓ ↑), the seed field
                // focused (↓, which the field keeps), nothing focused (↓), the strip shut (↓); `keys` the mood worn at the
                // start and after each press, `focus` the first responder each press met
                let w = try window(d), strip = vp.controls.moods
                guard vp.controls.moodsButton.state == .on else { throw TestError("the Moods strip is not open") }
                w.makeKey()
                var worn = [d.mood?.id ?? "-"], focus: [String] = []
                func press(_ code: UInt16) async throws {
                    let c = code == 125 ? "\u{F701}" : "\u{F700}"
                    focus.append(w.firstResponder.map { String(describing: type(of: $0)) } ?? "")
                    for t in [NSEvent.EventType.keyDown, .keyUp] {
                        if let e = NSEvent.keyEvent(with: t, location: .zero, modifierFlags: [.numericPad, .function], timestamp: ProcessInfo.processInfo.systemUptime,
                                                    windowNumber: w.windowNumber, context: nil, characters: c, charactersIgnoringModifiers: c,
                                                    isARepeat: false, keyCode: code) { w.sendEvent(e) }
                    }
                    try await Task.sleep(nanoseconds: 300_000_000)
                    try await waitUntil(120, "the mood's exposure fit") { !d.moodFitting }
                    try await waitUntil(120, "the mood's studio") { d.environmentSettled }
                    worn.append(d.mood?.id ?? "-")
                }
                w.makeFirstResponder(vp)
                try await press(125); try await press(125); try await press(126)
                w.makeFirstResponder(strip.seedField)
                try await press(125)
                w.makeFirstResponder(nil)
                try await press(125)
                vp.controls.moodsButton.performClick(nil)
                w.makeFirstResponder(vp)
                try await press(125)
                vp.controls.moodsButton.performClick(nil)
                rec["keys"] = worn; rec["focus"] = focus
            default: break
            }
            if ["apply", "roll", "tint", "pickTwice", "keys"].contains(a["action"] as? String ?? "") {
                try await afterEdit(d, &rec)
                try await waitUntil(120, "the mood's studio") { d.environmentSettled }
            }
            closeUndoGroup()
            func base(_ m: MatRecord?) -> [Double] { let v = m?.vec("base") ?? []; return v.indices.map { MatRecord.at(v, $0) } }
            rec["stage"] = (0 ..< r.scene.partCount).map { pi -> [String: Any] in
                let pm = d.partMaterial(pi)
                return ["name": pi < d.partNames.count ? d.partNames[pi] : "", "ground": pi == r.scene.groundPart, "row": pm.libRow,
                        "mat": d.matRows.indices.contains(pm.libRow) ? d.matRows[pm.libRow].string("name") ?? "" : "",
                        "base": base(d.effectiveRecord(pi)), "edited": pm.override != nil, "link": d.partLink[pi] ?? ""]
            }
            rec["env"] = ["slug": d.env.slug, "rot": d.env.rot, "intensity": d.env.intensity, "visible": d.env.visible] as [String: Any]
            rec["lights"] = d.lights.map { l -> [String: Any] in
                ["az": l.az, "el": l.el, "intensity": l.intensity, "color": l.color, "breakup": l.breakup?.kind ?? "", "seed": l.breakup?.seed ?? -1]
            }
            let st = d.look.style
            rec["style"] = ["wb": st.wb, "contrast": st.contrast, "saturation": st.saturation, "vignette": st.vignette, "sharpen": st.sharpen]
            rec["bg"] = d.bgColor
            rec["mood"] = d.mood.map { ["id": $0.id, "seed": $0.seed] as [String: Any] } ?? [:]
            rec["undo"] = d.undoManager?.undoActionName ?? ""
            rec["tiles"] = vp.controls.moods.tiles.map(\.id)
            rec["shownTiles"] = vp.controls.moods.tiles.filter { !$0.button.isHidden }.map(\.id)
            rec["set"] = vp.controls.moods.set
            rec["panelShown"] = !vp.controls.moods.isHiddenOrHasHiddenAncestor
            rec["seedField"] = vp.controls.moods.seedField.stringValue
            rec["undoEnabled"] = vp.controls.moods.undoButton.isEnabled
            rec["exposure"] = d.look.exposure
        case "contactSheet":
            // Render › Contact Sheet (studios | finishes) with `path` as the save panel's answer; `samples` quick cells
            let d = try doc()
            Document.scriptContactURL = try url(a)
            defer { Document.scriptContactURL = nil }
            Document.contactSamples = a["samples"] as? Int
            defer { Document.contactSamples = nil }
            Document.contactAspect = a["aspect"] as? Double
            defer { Document.contactAspect = nil }
            if let t = a["transparentBefore"] as? Bool { d.stillSettings.transparent = t; d.applyTransparency() }
            let before = d.env.slug, parts = (0 ..< (d.viewport?.renderer?.scene.partCount ?? 0)).map { d.partMaterial($0).libRow }
            let transparentBefore = d.stillSettings.transparent
            let mode = a["mode"] as? String
            let shown = (0 ..< (d.viewport?.renderer?.scene.partCount ?? 0)).map(d.isPartVisible)
            NSApp.sendAction(mode == "finishes" ? #selector(Document.contactSheetFinishes(_:)) : mode == "looks" ? #selector(Document.contactSheetLooks(_:)) : mode == "moods" ? #selector(Document.contactSheetMoods(_:))
                             : #selector(Document.contactSheetStudios(_:)), to: d, from: nil)
            try await waitUntil(5, "the sheet to start") { d.contactRunning }
            try await waitUntil(1800, "the contact sheet") { !d.contactRunning }
            rec["sheet"] = d.lastContactSheet.map { ["path": $0.url.path, "cells": $0.cells, "of": $0.of] as [String: Any] } ?? [:]
            rec["envBack"] = d.env.slug == before
            rec["partsBack"] = (0 ..< parts.count).map { d.partMaterial($0).libRow } == parts
            rec["shownBack"] = (0 ..< shown.count).map(d.isPartVisible) == shown
            rec["transparentBack"] = d.stillSettings.transparent == transparentBefore
        case "duplicate":
            // File › Duplicate (NSDocument.duplicate): the copy becomes the current document once it has loaded
            let d = try doc()
            let before = Set(NSDocumentController.shared.documents.map { ObjectIdentifier($0) })
            NSApp.sendAction(#selector(NSDocument.duplicate(_:)), to: d, from: nil)
            var made: Document?
            try await waitUntil(60, "the copy") {
                made = NSDocumentController.shared.documents.first { !before.contains(ObjectIdentifier($0)) } as? Document
                return made != nil
            }
            current = made
            try await ready(made!)
            rec["untitled"] = made!.fileURL == nil
            rec["title"] = made!.displayName ?? ""
            rec["original"] = d.displayName ?? ""
        case "axAudit":
            // every control VoiceOver reaches in the window (its accessibility tree from the content view): the ones it
            // would read with no name, by class and role; and the custom views that take clicks but are no element
            let d = try doc(), w = try window(d)
            var unnamed: [String] = [], seen = 0
            let roles: Set<NSAccessibility.Role> = [.button, .checkBox, .radioButton, .slider, .popUpButton, .menuButton, .textField, .colorWell,
                                                    .disclosureTriangle, .incrementor, .image, .cell]
            func walk(_ e: Any, _ depth: Int) {
                guard depth < 40 else { return }
                let o = e as AnyObject
                if let v = o as? NSView, v.isHiddenOrHasHiddenAncestor { return }
                let role = (o as? NSAccessibilityProtocol)?.accessibilityRole() ?? nil
                // the system's own scroller parts are named by the scroller; they are not ours to label
                if let role, roles.contains(role), (o as? NSAccessibilityProtocol)?.isAccessibilityElement() == true, !String(describing: type(of: o)).contains("ScrollerPart") {
                    seen += 1
                    let p = o as? NSAccessibilityProtocol
                    let label = p?.accessibilityLabel() ?? "", title = p?.accessibilityTitle() ?? ""
                    let val = (p?.accessibilityValue() as? String) ?? ""
                    let help = p?.accessibilityHelp() ?? ""
                    if label.isEmpty && title.isEmpty && !(role == .textField && !val.isEmpty) && help.isEmpty && role != .image {
                        unnamed.append("\(type(of: o)) \(role.rawValue)" + ((o as? NSView)?.identifier.map { " #" + $0.rawValue } ?? ""))
                    }
                }
                for c in ((o as? NSAccessibilityProtocol)?.accessibilityChildren() ?? []) { walk(c, depth + 1) }
            }
            if let cv = w.contentView { walk(cv, 0) }
            // custom views that take clicks without being an element
            var silent: [String] = []
            func views(_ v: NSView) {
                if !v.isHiddenOrHasHiddenAncestor, ["EnvItem", "SwatchView", "VerticalTab", "TileView"].contains(where: { String(describing: type(of: v)).contains($0) }), !v.isAccessibilityElement() {
                    silent.append(String(describing: type(of: v)))
                }
                for s in v.subviews { views(s) }
            }
            if let cv = w.contentView { views(cv) }
            rec["seen"] = seen
            rec["unnamed"] = Array(Set(unnamed)).sorted()
            rec["unnamedCount"] = unnamed.count
            rec["silent"] = Array(Set(silent)).sorted(); rec["silentCount"] = silent.count
        case "partSubmenu":
            // Edit › Part as it opens for the selected part; optionally one item chosen by id
            let d = try doc()
            guard let sub = MainMenu.item(id: "edit.part")?.submenu else { throw TestError("no Edit › Part") }
            PartMenuSource.shared.scriptDocument = d
            defer { PartMenuSource.shared.scriptDocument = nil }
            PartMenuSource.shared.menuNeedsUpdate(sub)
            rec["items"] = sub.items.filter { !$0.isSeparatorItem && !$0.isSectionHeader }.map { ["id": $0.identifier?.rawValue ?? "", "title": $0.title, "enabled": $0.isEnabled] as [String: Any] }
            if let id = a["item"] as? String {
                guard let k = sub.items.firstIndex(where: { $0.identifier?.rawValue == "partMenu." + id }), sub.items[k].isEnabled else { throw TestError("no enabled item \(id)") }
                sub.performActionForItem(at: k)
                try await Task.sleep(nanoseconds: 200_000_000)
                closeUndoGroup()
            }
        case "navAX":
            // a nav handle as VoiceOver sees it ("tip": its tooltip), and one named step: the camera before and after
            let d = try doc()
            guard let vp = d.viewport, let tipText = a["tip"] as? String,
                  let h = vp.descendants().compactMap({ $0 as? NavHandle }).first(where: { $0.identifier?.rawValue == tipText }) else { throw TestError("no handle") }
            rec["label"] = h.accessibilityLabel() ?? ""; rec["role"] = h.accessibilityRole()?.rawValue ?? ""
            rec["actions"] = (h.accessibilityCustomActions() ?? []).map(\.name)
            func cam() -> [Double] { vp.camera.map { [$0.position.x, $0.position.y, $0.position.z] } ?? [] }
            rec["before"] = cam()
            if let n = a["action"] as? String, let act = h.accessibilityCustomActions()?.first(where: { $0.name == n }) { rec["performed"] = act.handler?() ?? false }
            try await Task.sleep(nanoseconds: 200_000_000)
            closeUndoGroup()
            rec["after"] = cam()
        case "partPick":
            // a real ⌘-click on a part's row
            let d = try doc(), w = try window(d)
            guard let vp = d.viewport, let i = a["row"] as? Int, let row = vp.parts.row(for: i) else { throw TestError("no row") }
            row.scrollToVisible(row.bounds)
            let p = row.convert(NSPoint(x: row.bounds.midX, y: row.bounds.midY), to: nil)
            for t in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                w.sendEvent(NSEvent.mouseEvent(with: t, location: p, modifierFlags: .command, timestamp: ProcessInfo.processInfo.systemUptime,
                                               windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: t == .leftMouseUp ? 0 : 1)!)
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        case "groupDoubleClick":
            // two real presses on a group folder's name
            let d = try doc(), w = try window(d)
            guard let vp = d.viewport, let g = vp.parts.groupRows.first(where: { $0.group.name == a["name"] as? String }) else { throw TestError("no group") }
            g.scrollToVisible(g.bounds)
            let p = g.convert(NSPoint(x: g.label.frame.minX + 8, y: g.bounds.midY), to: nil)
            for n in 1 ... 2 {
                w.sendEvent(mouseEvent(.leftMouseDown, w, p, clicks: n))
                w.sendEvent(mouseEvent(.leftMouseUp, w, p, clicks: n))
            }
            try await Task.sleep(nanoseconds: 150_000_000)
            rec["editing"] = g.field != nil
        case "partDrag":
            // a real press on a part's row, a drag in steps to list slot "to", and the release
            let d = try doc(), w = try window(d)
            guard let vp = d.viewport, let i = a["row"] as? Int, let row = vp.parts.row(for: i), let list = row.superview else { throw TestError("no row") }
            let slot = a["to"] as? Int ?? 0
            row.scrollToVisible(row.bounds)
            let from = row.convert(NSPoint(x: row.bounds.midX, y: row.bounds.midY), to: nil)
            // each step aimed in the list's coordinates as they are then: the list scrolls under a pointer held past its edge
            let y0 = list.convert(from, from: nil).y, y1 = CGFloat(slot) * PartsPanel.rowHeight + 1
            w.makeKey()
            w.sendEvent(mouseEvent(.leftMouseDown, w, from))
            var at = from
            for k in 1 ... 10 {
                at = list.convert(NSPoint(x: row.frame.midX, y: y0 + (y1 - y0) * CGFloat(k) / 10), to: nil)
                w.sendEvent(mouseEvent(.leftMouseDragged, w, at))
                try await Task.sleep(nanoseconds: 16_000_000)
            }
            at = list.convert(NSPoint(x: row.frame.midX, y: y1), to: nil)
            w.sendEvent(mouseEvent(.leftMouseUp, w, at))
            try await Task.sleep(nanoseconds: 150_000_000)
            closeUndoGroup()
            rec["order"] = vp.parts.rows.map(\.index)
            rec["pressHit"] = hitName(w, from)
            if let l = vp.parts.lastDrop { rec["drop"] = ["slot": l.slot, "target": l.target ?? -1, "y": Double(l.y)] }
        case "partMenu":
            // the menu a real right-click gets (menu(for:) with a rightMouseDown) on a parts row or on a part in the
            // viewport (by on-screen rank), its items, and optionally one item's action
            let d = try doc(), w = try window(d)
            guard let vp = d.viewport else { throw TestError("no viewport") }
            var host: NSView, p: NSPoint
            if let gn = a["group"] as? String {
                guard let g = vp.parts.groupRows.first(where: { $0.group.name == gn }) else { throw TestError("no group \(gn)") }
                host = g; g.scrollToVisible(g.bounds); p = g.convert(NSPoint(x: g.bounds.midX, y: g.bounds.midY), to: nil)
            } else if let lb = a["label"] as? [Int], lb.count == 2 {
                guard let lv = vp.parts.labelRow(lb[0], lb[1]) else { throw TestError("no label row \(lb)") }
                host = lv; lv.scrollToVisible(lv.bounds); p = lv.convert(NSPoint(x: lv.bounds.midX, y: lv.bounds.midY), to: nil)
            } else if let i = a["row"] as? Int {
                guard let rv = vp.parts.row(for: i) else { throw TestError("no row \(i)") }
                w.contentView?.layoutSubtreeIfNeeded()   // a scene just opened: the list has its rows, not yet their places
                host = rv; host.scrollToVisible(host.bounds)
                p = host.convert(NSPoint(x: host.bounds.midX, y: host.bounds.midY), to: nil)
                rec["target"] = i
            } else if let at = a["at"] as? String {
                // the stage's own menu: over empty space (no part under the pixel) or over the Floor
                guard let r = vp.renderer else { throw TestError("no renderer") }
                try await waitUntil(60, "a frame at rest") { vp.hasFrame && !vp.isMoving }
                let ids = r.idSnapshot(), want: UInt32 = at == "floor" ? UInt32(r.scene.groundPart + 1) : 0
                guard let k = ids.indices.first(where: { ids[$0] == want && $0 % r.width > 4 && $0 / r.width > 4 }),
                      let q = vp.point(atPixel: k % r.width, k / r.width) else { throw TestError("no \(at) pixel") }
                host = vp; p = vp.convert(q, to: nil)
            } else {
                let (pi, pt) = try await partPoint(d, rank: a["atPart"] as? Int ?? 0, part: a["part"] as? Int)
                host = vp; p = vp.convert(pt, to: nil); rec["target"] = pi
            }
            let e = NSEvent.mouseEvent(with: .rightMouseDown, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                       windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
            rec["hit"] = hitName(w, p)
            guard let hit = w.contentView?.hitTest(w.contentView!.convert(p, from: nil)), let m = hit.menu(for: e) else { rec["items"] = []; break }
            rec["header"] = m.items.first { $0.isSectionHeader }?.title ?? ""
            rec["items"] = m.items.filter { !$0.isSeparatorItem && !$0.isSectionHeader }.map { ["id": $0.identifier?.rawValue ?? "", "title": $0.title, "enabled": $0.isEnabled] }
            rec["selected"] = vp.selectedPart
            if let id = a["item"] as? String {
                guard let k = m.items.firstIndex(where: { it in ["partMenu.", "stageMenu.", "labelMenu."].contains { it.identifier?.rawValue == $0 + id } }),
                      m.items[k].isEnabled else { throw TestError("no enabled item \(id)") }
                if !Document.mutated("partMenuNoop") { m.performActionForItem(at: k) }
                try await Task.sleep(nanoseconds: 200_000_000)
                closeUndoGroup()
            }
        case "placeState":
            // held in a synchronous helper: its SIMD and matrix values (32-byte aligned) never sit in this async frame
            for (k, v) in try placeStateRecord(a) { rec[k] = v }
        case "measurePoints":
            // Measure on, its two points set in stage units (`points`: [[x, y, z], [x, y, z]]); the readout and the scale it read
            let d = try doc()
            guard let pts = a["points"] as? [[Double]], pts.count == 2, pts.allSatisfy({ $0.count == 3 }) else { throw TestError("measurePoints needs two [x, y, z]") }
            d.measureOn = true
            d.measurePts = pts.map { SIMD3($0[0], $0[1], $0[2]) }
            rec["measureMM"] = simd_distance(d.measurePts[0], d.measurePts[1]) * d.mmPerUnit
            rec["measureText"] = d.measureText()
            rec["mmPerUnit"] = d.mmPerUnit; rec["mmSource"] = d.mmSource
        case "lightRow":
            // a real click on a LIGHTS row (-1 the folder), or on its eye
            let d = try doc(), w = try window(d)
            guard let vp = d.viewport, let v = vp.parts.lightRows.first(where: { $0.light.index == (a["index"] as? Int ?? -1) }) else { throw TestError("no light row") }
            v.scrollToVisible(v.bounds)
            // the eye as the other gates press a button (a synthesized press on it is not reliably delivered)
            if a["eye"] as? Bool == true { v.eye.performClick(nil); try await Task.sleep(nanoseconds: 200_000_000); closeUndoGroup(); break }
            let p = v.convert(NSPoint(x: v.bounds.midX, y: v.bounds.midY), to: nil)
            rec["hit"] = hitName(w, p)
            if a["menu"] as? Bool == true {
                // the menu a real right-click gets, its items, and optionally one item's action
                let e = NSEvent.mouseEvent(with: .rightMouseDown, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
                guard let hit = w.contentView?.hitTest(w.contentView!.convert(p, from: nil)), let m = hit.menu(for: e) else { rec["items"] = []; break }
                rec["items"] = m.items.filter { !$0.isSeparatorItem }.map { ["id": $0.identifier?.rawValue ?? "", "title": $0.title] }
                if let id = a["item"] as? String {
                    guard let k = m.items.firstIndex(where: { $0.identifier?.rawValue == "lightMenu." + id }) else { throw TestError("no light menu item \(id)") }
                    m.performActionForItem(at: k)
                    try await Task.sleep(nanoseconds: 300_000_000)
                    closeUndoGroup()
                }
                break
            }
            if a["double"] as? Bool == true {
                // two presses 80 ms apart, the second carrying clickCount 2, as AppKit delivers a double-click
                for n in 1 ... 2 {
                    w.sendEvent(mouseEvent(.leftMouseDown, w, p, clicks: n)); w.sendEvent(mouseEvent(.leftMouseUp, w, p, clicks: n))
                    try await Task.sleep(nanoseconds: 80_000_000)
                }
                try await Task.sleep(nanoseconds: 300_000_000)
                closeUndoGroup()
                break
            }
            try await press(w, [p])
            try await Task.sleep(nanoseconds: 200_000_000)
            closeUndoGroup()
        case "sceneSize":
            // SCENE › Model size: optionally its unit picked and a size typed in its field (as a person types it), then
            // the factor, its source, the row, the PRINT layer frequency packed for part `part` (when it wears one),
            // the manifest's volume, and the GLB hand-off's units line
            let d = try doc()
            guard let row = d.viewport?.controls.sceneSize else { throw TestError("no Model size row") }
            if let u = a["unit"] as? String {
                guard let k = row.unitPopup.itemTitles.firstIndex(of: u) else { throw TestError("no unit \(u)") }
                row.unitPopup.selectItem(at: k); _ = row.unitPopup.sendAction(row.unitPopup.action, to: row.unitPopup.target)
            }
            if let t = a["type"] as? String {
                row.field.stringValue = t
                row.type(t)
                try await Task.sleep(nanoseconds: 200_000_000)
                closeUndoGroup()
            }
            rec["mmPerUnit"] = d.mmPerUnit; rec["mmSource"] = d.mmSource
            rec["shownMM"] = row.shownMM ?? -1; rec["field"] = row.field.stringValue; rec["source"] = row.source.stringValue
            rec["enabled"] = row.field.isEnabled; rec["unit"] = row.unitPopup.titleOfSelectedItem ?? ""
            // the row's layout in its own points: the label's text extent against the field's left edge
            row.layoutSubtreeIfNeeded()
            rec["labelMaxX"] = Double(row.label.frame.minX + min(row.label.frame.width, row.label.intrinsicContentSize.width))
            rec["labelFrame"] = [Double(row.label.frame.minX), Double(row.label.frame.width)]
            rec["fieldMinX"] = Double(row.field.frame.minX); rec["fieldWidth"] = Double(row.field.frame.width)
            rec["rowWidth"] = Double(row.bounds.width)
            if let pi = a["part"] as? Int, let m = d.effectiveRecord(pi) { rec["printFreq"] = Double(d.pack(m)[19]) }
            if let rep = try? d.manifestReport(material: "") { rec["volumeCm3"] = rep.volumeCm3 }
            if a["glb"] as? Bool == true {
                let u = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("rendre-scenesize-\(getpid()).glb")
                _ = try d.writeHandoffGLB(to: u)
                let data = try Data(contentsOf: u)
                // the JSON chunk: 12-byte header, then length, type, the JSON
                if data.count > 20 {
                    let n = Int(data[12]) | Int(data[13]) << 8 | Int(data[14]) << 16 | Int(data[15]) << 24
                    if let j = try? JSONSerialization.jsonObject(with: data.subdata(in: 20 ..< min(data.count, 20 + n))) as? [String: Any],
                       let units = ((j["asset"] as? [String: Any])?["extras"] as? [String: Any])?["units"] as? String { rec["glbUnits"] = units }
                }
                try? FileManager.default.removeItem(at: u)
            }
            rec["undo"] = d.undoManager?.undoActionName ?? ""
        case "workingProbe":
            // a job (`job`: save | glb | manifest) run as a person runs it, the MAIN panel's working strip sampled while
            // it runs (a save works off the main thread; the GLB and the manifest on it, so their strip is read from
            // the log Working writes as it marks), its line under Export… for the hand-offs, and both after
            let d = try doc()
            guard let vp = d.viewport else { throw TestError("no viewport") }
            let strip = vp.controls.workStrip, n0 = Working.log.count, t0 = Date()
            let job = a["job"] as? String ?? "save", u = try url(a)
            var samples = 0, sweeping = 0, still = 0, lineSeen = false
            // `capture`: the MAIN panel's layers drawn to <capture>_before|during|after.png (the sweep's model position)
            func shoot(_ tag: String) {
                guard let pre = a["capture"] as? String, let l = vp.controls.layer else { return }
                let sc = vp.window?.backingScaleFactor ?? 2, b = vp.controls.bounds
                guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(b.width * sc), pixelsHigh: Int(min(b.height, 140) * sc), bitsPerSample: 8,
                                                 samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
                      let ctx = NSGraphicsContext(bitmapImageRep: rep)?.cgContext else { return }
                ctx.setFillColor(NSColor.windowBackgroundColor.cgColor); ctx.fill(CGRect(x: 0, y: 0, width: rep.pixelsWide, height: rep.pixelsHigh))
                ctx.scaleBy(x: sc, y: sc)
                if !vp.controls.isFlipped { ctx.translateBy(x: 0, y: min(b.height, 140) - b.height) }
                l.render(in: ctx)
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: pre + "_\(tag).png"))
            }
            shoot("before")
            switch job {
            case "save":
                final class Box: @unchecked Sendable { var done = false; var err: Error? }
                let box = Box()
                d.save(to: u, ofType: DocumentTypes.rendre, for: .saveAsOperation) { e in box.err = e; box.done = true }
                while !box.done && Date().timeIntervalSince(t0) < 120 {
                    samples += 1; if strip.sweeping { sweeping += 1 }; if strip.still { still += 1 }
                    if samples == 30 { shoot("during") }
                    try await Task.sleep(nanoseconds: 10_000_000)
                }
                rec["error"] = box.err.map { "\($0)" } ?? ""
            case "look":
                // each saved Look worn in turn (the timing is the slowest); a scene without two Looks gets them
                if d.looks.count < 2 {
                    d.captureLook()
                    let g = d.viewport?.renderer?.scene.groundPart ?? -1
                    if let pi = (0 ..< d.partNames.count).first(where: { $0 != g }) { d.apply(3, to: pi) }
                    d.captureLook()
                }
                var worst = 0.0
                for i in [0, d.looks.count - 1, 0] {
                    let t = Date(); d.applyLook(at: i); worst = max(worst, Date().timeIntervalSince(t))
                }
                rec["lookSeconds"] = worst; rec["looks"] = d.looks.count
            case "glb":
                Document.scriptGLBURL = u
                d.exportGLB(nil)
                Document.scriptGLBURL = nil
            default:
                Document.scriptManifest = (u, "")
                d.exportManifest(nil)
                Document.scriptManifest = nil
            }
            rec["seconds"] = Date().timeIntervalSince(t0)
            shoot("after")
            let log = Working.log[n0...].filter { $0.job == job }
            rec["log"] = log.map { ["event": $0.event, "sweeping": $0.sweeping, "still": $0.still, "line": $0.line, "t": $0.at.timeIntervalSince(t0)] as [String: Any] }
            if job != "save" { lineSeen = log.first?.line ?? false }
            rec["samples"] = samples; rec["sweepingSamples"] = sweeping; rec["stillSamples"] = still; rec["lineSeen"] = lineSeen
            rec["afterHidden"] = strip.isHidden; rec["afterSweeping"] = strip.sweeping
            rec["afterLine"] = Working.line(on: vp.controls.exportButton) != nil
            let f = strip.convert(strip.bounds, to: vp.controls)
            rec["strip"] = [f.minX, vp.controls.isFlipped ? f.minY : vp.controls.bounds.height - f.maxY, f.width, f.height]
            rec["written"] = FileManager.default.fileExists(atPath: u.path)
            rec["flash"] = vp.flashShown
        case "lightEditState":
            // where Edit Light… left things: the drawer shown, the rig open, the pick, the marked row, whether the
            // marked row (or the rig's head) sits inside the drawer's visible rect, and which control has focus
            let d = try doc(), w = try window(d)
            guard let ed = d.envDrawer else { throw TestError("no drawer") }
            let rig = ed.rig
            rec["envShown"] = !ed.isHidden && d.tabs?.selected == 0
            rec["rigOpen"] = rig.open
            rec["lightPick"] = { switch d.lightPick { case .one(let i)?: return i; case .all?: return -1; case nil: return -2 } }()
            rec["marked"] = rig.marked ?? -2
            rec["markedRows"] = rig.rows.filter(\.marked).map(\.index)
            func shown(_ v: NSView, _ r: NSRect) -> Bool {
                guard let clip = v.enclosingScrollView?.contentView else { return false }
                let inClip = clip.convert(r, from: v)
                return clip.bounds.intersection(inClip).height >= min(inClip.height, 20) - 0.5
            }
            if let i = a["index"] as? Int, i >= 0, i < rig.rows.count {
                let row = rig.rows[i]
                rec["rowShown"] = shown(row, NSRect(x: 0, y: row.isFlipped ? 0 : row.bounds.maxY - 24, width: row.bounds.width, height: 24))
                let fr = w.firstResponder as? NSView
                rec["focus"] = fr === row.onButton ? "on" : (fr.map { $0 === row.intensity.textField || $0.isDescendant(of: row.intensity) } == true ? "intensity" : (fr.map { String(describing: type(of: $0)) } ?? ""))
            } else {
                rec["rowShown"] = shown(rig.foldButton, rig.foldButton.bounds)
                let fr = w.firstResponder as? NSView
                rec["focus"] = fr === rig.firstPreset ? "preset" : (fr === rig.foldButton ? "fold" : (fr.map { String(describing: type(of: $0)) } ?? ""))
            }
            rec["undo"] = d.undoManager?.undoActionName ?? ""; rec["canUndo"] = d.undoManager?.canUndo ?? false
        case "selectAimable":
            // the first part an explode under way carries (its travel can be aimed), selected
            let d = try doc()
            guard let vp = d.viewport, let r = vp.renderer else { throw TestError("no renderer") }
            try await waitUntil(30, "a solve") { d.ex.solved != nil && !d.ex.solving }
            guard let pi = (0 ..< r.scene.partCount).first(where: { d.exAimAnchor($0) != nil && d.partGroup[$0] == nil }) else { throw TestError("no aimable part") }
            vp.selectedPart = pi; d.selectionChanged(pi)
            rec["part"] = pi
        case "envFromImage":
            // View › Environment from Image… answered with a file
            let d = try doc()
            Document.scriptEnvURL = try url(a)
            defer { Document.scriptEnvURL = nil }
            d.environmentFromImage(nil)
            try await waitUntil(30, "the environment") { EnvLibrary.isDropped(d.env.slug) && d.environmentSettled }
            rec["slug"] = d.env.slug
        case "markupDraw":
            // a real drag across the stage's middle with Markup's tool (text: a click, its words answered)
            let d = try doc(), w = try window(d)
            guard let vp = d.viewport, let v = d.markupView, v.superview != nil else { throw TestError("markup is not on") }
            if let t = a["tool"] as? Int { v.tool = MarkupView.Tool(rawValue: t) ?? .pen }
            Document.scriptMarkupText = a["text"] as? String
            defer { Document.scriptMarkupText = nil }
            let c = vp.convert(NSPoint(x: vp.bounds.midX, y: vp.bounds.midY), to: nil)
            let dx = a["dx"] as? Double ?? 80, dy = a["dy"] as? Double ?? 40
            try await press(w, (0 ... 10).map { k in NSPoint(x: c.x + dx * Double(k) / 10, y: c.y + dy * Double(k) / 10) })
            rec["marks"] = v.marks.count
        case "markupSave":
            let d = try doc()
            Document.scriptMarkupURL = try url(a)
            defer { Document.scriptMarkupURL = nil }
            d.saveMarkup()
            rec["marks"] = d.markupView?.marks.count ?? -1
        case "paintStroke":
            // a real drag across the stage from a part's middle (by on-screen rank), through the paint view
            let d = try doc(), w = try window(d)
            guard let vp = d.viewport, d.paintOn else { throw TestError("paint is off") }
            let (pi, pt) = try await partPoint(d, rank: a["atPart"] as? Int ?? 0)
            let c = vp.convert(pt, to: nil), dx = a["dx"] as? Double ?? 60, dy = a["dy"] as? Double ?? 0
            rec["hit"] = hitName(w, c); rec["target"] = pi
            try await press(w, (0 ... 8).map { k in NSPoint(x: c.x + dx * Double(k) / 8, y: c.y + dy * Double(k) / 8) })
            try await Task.sleep(nanoseconds: 200_000_000)
            closeUndoGroup()
        case "prefsButton":
            // a Preferences push button by title, pressed; the window's labels after
            (NSApp.delegate as? AppDelegate)?.showPreferences(nil)
            guard let pw = NSApp.windows.first(where: { $0.title == "Preferences" }),
                  let b = findCheckbox(pw.contentView, a["title"] as? String ?? "") else { throw TestError("no Preferences button \(a["title"] ?? "")") }
            pw.ignoresMouseEvents = true
            let before = NSDocumentController.shared.documents.count
            if b.isHidden || !b.isEnabled { throw TestError("\(b.title) is hidden or disabled") }
            b.performClick(nil)
            if a["waitDocument"] as? Bool == true {
                try await waitUntil(60, "the test scene") { NSDocumentController.shared.documents.count > before }
                if let d = NSDocumentController.shared.documents.last as? Document { current = d; try await ready(d) }
            }
            if a["waitBenchmark"] as? Bool == true {
                try await Task.sleep(nanoseconds: 50_000_000)
                rec["heldDuring"] = Viewport.held; rec["runningDuring"] = Benchmark.running
                try await waitUntil(120, "the benchmark") { !Benchmark.running }
            }
            try await Task.sleep(nanoseconds: 100_000_000)
            func labels(_ v: NSView) -> [String] { ((v as? NSTextField).map { [$0.stringValue] } ?? []) + v.subviews.flatMap(labels) }
            rec["texts"] = labels(pw.contentView!).filter { !$0.isEmpty }
            rec["held"] = Viewport.held
            pw.orderOut(nil)
        case "autoRotate":
            AutoRotate.scriptOn = a["on"] as? Bool ?? true
            AutoRotate.scriptStage = current
            AutoRotate.start()
        case "idleWait":
            // no input for `seconds`, then the stage's camera and edit state; `input` sends one real event first
            let d = try doc()
            if a["input"] as? Bool == true, let w = d.windowControllers.first?.window, let vp = d.viewport {
                let p = vp.convert(NSPoint(x: vp.bounds.midX, y: vp.bounds.midY), to: nil)
                NSApp.sendEvent(mouseEvent(.otherMouseDown, w, p)); NSApp.sendEvent(mouseEvent(.otherMouseUp, w, p))
            }
            let c0 = d.viewport?.camera?.position ?? .zero
            try await Task.sleep(nanoseconds: UInt64((a["seconds"] as? Double ?? 1) * 1e9))
            let c1 = d.viewport?.camera?.position ?? .zero
            rec["moved"] = simd_distance(c0, c1); rec["sinceInput"] = CACurrentMediaTime() - AutoRotate.lastInput
            rec["radius0"] = simd_distance(c0, d.viewport?.camera?.target ?? .zero); rec["radius1"] = simd_distance(c1, d.viewport?.camera?.target ?? .zero)
        case "referenceImage":
            let app = NSApp.delegate as? AppDelegate
            if let p = a["path"] as? String { app?.setReference(NSImage(contentsOfFile: p)) } else if a["clear"] as? Bool == true { app?.setReference(nil) }
            if let o = a["opacity"] as? Double { ReferenceImage.opacity = o }
            if let z = a["size"] as? Double { ReferenceImage.size = z }
            try await Task.sleep(nanoseconds: 100_000_000)
            if let vp = current?.viewport {
                let r = vp.subviews.first { $0 is ReferenceImageView }
                rec["shown"] = vp.referenceShown
                if let r { rec["frame"] = [r.frame.minX, r.frame.minY, r.frame.width, r.frame.height]; rec["alpha"] = r.alphaValue; rec["index"] = vp.subviews.firstIndex(of: r) ?? -1 }
                let la = vp.lensArea
                rec["area"] = [la.x0, 0, la.x1 - la.x0, vp.bounds.height]
            }
        case "manifest":
            // File › Export Manifest… to `path` in `material`; `hide` hides that part first (its eye's own path)
            let d = try doc()
            if let h = a["hide"] as? Int { d.setPartVisible(h, false); try await Task.sleep(nanoseconds: 200_000_000) }
            let path = try str2(a, "path")
            Document.scriptManifest = (URL(fileURLWithPath: path), a["material"] as? String ?? "pla")
            d.exportManifest(nil)
            Document.scriptManifest = nil
            rec["text"] = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
            rec["flash"] = d.viewport?.flashText ?? ""
            if let m = try d.manifestReport(material: a["material"] as? String ?? "pla") {
                rec["triangles"] = m.triangles; rec["volume"] = m.volumeCm3; rec["grams"] = m.grams; rec["watertight"] = m.watertight
            }
            if let h = a["hide"] as? Int { d.setPartVisible(h, true) }
        case "statsHUD":
            // View › Show Render Stats: with "cap" the stage restarts under that sample cap and runs to it; then the readout is
            // refreshed and read beside the viewport's own count
            let d = try doc()
            guard let vp = d.viewport else { throw TestError("no viewport") }
            if let c = a["cap"] as? Int {
                Viewport.sampleCap = c
                vp.materialChanged()
                try await waitUntil(120, "the stage at \(c) samples") { vp.spp >= vp.sampleLimit && !vp.isMoving && !vp.hasInFlight }
                try await Task.sleep(nanoseconds: 500_000_000)
            }
            vp.refreshStats()
            let st = vp.statsState
            rec["visible"] = st.visible; rec["text"] = st.text; rec["spp"] = st.spp; rec["cap"] = st.cap
            rec["pref"] = Prefs.statsHUD
            rec["bounces"] = vp.renderer?.bounces ?? 0
            rec["holds"] = vp.statsHolds
            do { let b = vp.statsFrame; rec["pressHits"] = vp.hitTest(vp.superview?.convert(NSPoint(x: b.midX, y: b.midY), from: vp) ?? .zero) is StatsHUDView }
            if let out = a["shot"] as? String { rec["shot"] = try screenshot(try window(d), out) }
            if a["hold"] as? Bool == true, let r = vp.renderer {
                // a real press held on the readout: the picture before, during and after, and the samples, which must not move
                let w = try window(d), box = vp.statsFrame
                let p = vp.convert(NSPoint(x: box.midX, y: box.midY), to: nil)
                func picture(after n: Int) async throws -> [UInt8] {
                    try await waitUntil(20, "the picture presented") { vp.presentCount > n && !vp.hasInFlight }
                    try await Task.sleep(nanoseconds: 300_000_000)
                    return r.imageBytes() ?? []
                }
                func moved(_ x: [UInt8], _ y: [UInt8]) -> Int {
                    guard x.count == y.count else { return -1 }
                    var n = 0
                    for i in stride(from: 0, to: x.count, by: 4) where x[i] != y[i] || x[i + 1] != y[i + 1] || x[i + 2] != y[i + 2] { n += 1 }
                    return n
                }
                let before = r.imageBytes() ?? [], n0 = vp.presentCount, spp0 = vp.spp
                w.sendEvent(mouseEvent(.leftMouseDown, w, p, clicks: 1))
                rec["heldHit"] = vp.showsRaw
                let during = Document.mutated("statsHoldIgnored") ? before : try await picture(after: n0)
                if let out = a["heldShot"] as? String { rec["heldShot"] = try screenshot(w, out) }
                let n1 = vp.presentCount
                w.sendEvent(mouseEvent(.leftMouseUp, w, p, clicks: 1))
                let after = Document.mutated("statsHoldIgnored") ? before : try await picture(after: n1)
                rec["heldMoved"] = moved(before, during); rec["releasedMoved"] = moved(before, after)
                rec["heldSpp"] = [spp0, vp.spp]; rec["heldPixels"] = before.count / 4
            }
        case "lookKeeps":
            // exposure and denoise only re-present: the samples traced stay, and the picture changes (and comes back)
            let d = try doc()
            guard let vp = d.viewport else { throw TestError("no viewport") }
            Viewport.sampleCap = 6
            vp.materialChanged()
            try await waitUntil(120, "6 samples") { vp.spp >= 6 && !vp.isMoving && !vp.hasInFlight }
            var seen = vp.presentCount
            func pic(_ fresh: Bool = true) async throws -> [Float] {
                if fresh { try await waitUntil(20, "present") { vp.presentCount > seen } }
                try await waitUntil(20, "present done") { !vp.presentPending }
                try await Task.sleep(nanoseconds: 300_000_000)
                seen = vp.presentCount
                if fresh { vp.remixChanged(); try await waitUntil(20, "second present") { vp.presentCount > seen }; try await waitUntil(20, "second done") { !vp.presentPending }; try await Task.sleep(nanoseconds: 300_000_000); seen = vp.presentCount }
                return vp.currentImage()?.pixels ?? []
            }
            func mean(_ p: [Float]) -> Double { p.isEmpty ? 0 : p.reduce(0) { $0 + Double($1) } / Double(p.count) }
            let p0 = try await pic(false), s0 = vp.spp, r0 = vp.restartCount
            d.editLook(final: false, "Exposure") { $0.exposure *= 2 }
            let p1 = try await pic(), s1 = vp.spp, r1 = vp.restartCount
            d.editLook(final: true, "Exposure") { $0.exposure *= 2 }
            let p1b = try await pic()
            d.editLook(final: true, "Exposure") { $0.exposure /= 4 }
            let pBack = try await pic()
            d.editLook(final: true, "Denoise Preview") { $0.denoise = 0 }
            let pOff = try await pic(), s2 = vp.spp
            d.editLook(final: true, "Denoise Preview") { $0.denoise = 1 }
            let p2 = try await pic(), s3 = vp.spp
            d.editLook(final: true, "Denoise Preview") { $0.denoise = 0 }
            let p3 = try await pic()
            rec["spp"] = [s0, s1, s2, s3]
            rec["means"] = [mean(p0), mean(p1), mean(p1b), mean(pBack), mean(p2), mean(p3)]; rec["count"] = p0.count
            rec["restarts"] = [r0, vp.restartCount]
            rec["expKept"] = r1 == r0 && s0 >= 6
            rec["expChanged"] = mean(p1) > mean(p0) && p1 != p0
            rec["expBack"] = pBack == p0 && !p1b.isEmpty
            rec["denoiseKept"] = vp.restartCount == r0
            rec["denoiseChanged"] = p2 != pOff
            rec["denoiseBack"] = p3 == pOff
            // a depth-of-field drag takes the camera's motion scale while it lasts, and full size again after the release
            d.editLook(final: false, "Aperture") { $0.aperture = 0.05 }
            rec["dragMoving"] = vp.isMoving
            d.editLook(final: true, "Aperture") { $0.aperture = 0.05 }
            rec["dragRestored"] = (try? await waitUntil(20, "full size after the drag") { !vp.isMoving && vp.isFullResolution && vp.spp >= 1 }) != nil
            Viewport.sampleCap = nil
        case "measureFrame":
            // P2 measure: what share of the traced view lies outside the render frame; P4: samples gained while the window is miniaturized
            let d = try doc()
            guard let vp = d.viewport, let w = d.windowControllers.first?.window else { throw TestError("no viewport") }
            try await waitUntil(60, "a frame") { vp.spp >= 4 }
            let r = vp.viewFrame.rect, b = vp.bounds
            rec["view"] = [Double(b.width), Double(b.height)]; rec["frame"] = [Double(r.width), Double(r.height)]
            rec["outsideFraction"] = 1 - Double(r.width * r.height) / Double(b.width * b.height)
            rec["traced"] = [vp.renderer?.width ?? 0, vp.renderer?.height ?? 0]
            rec["maxSamples"] = Viewport.maxSamples; rec["limit"] = vp.sampleLimit
            if let secs = a["minimizedSeconds"] as? Double {
                Viewport.sampleCap = nil
                let s0 = vp.spp; let t0 = Date()
                try await Task.sleep(nanoseconds: 2_000_000_000)
                rec["visibleRate"] = Double(vp.spp - s0) / Date().timeIntervalSince(t0)
                w.miniaturize(nil)
                try await Task.sleep(nanoseconds: 1_000_000_000)
                let m0 = vp.spp, t1 = Date()
                try await Task.sleep(nanoseconds: UInt64(secs * 1e9))
                rec["minimizedRate"] = Double(vp.spp - m0) / Date().timeIntervalSince(t1)
                rec["occlusionVisible"] = w.occlusionState.contains(.visible)
                w.deminiaturize(nil)
            }
        case "statsBench":
            // samples per second over `seconds` of a fresh accumulation (the first 0.4 s left out), the readout on or off as the preference stands
            let d = try doc()
            guard let vp = d.viewport else { throw TestError("no viewport") }
            Viewport.sampleCap = nil
            vp.materialChanged()
            try await Task.sleep(nanoseconds: 400_000_000)
            let s0 = vp.spp, t0 = CACurrentMediaTime()
            try await Task.sleep(nanoseconds: UInt64((a["seconds"] as? Double ?? 1.5) * 1e9))
            let s1 = vp.spp, t1 = CACurrentMediaTime()
            rec["rate"] = Double(s1 - s0) / (t1 - t0); rec["spp"] = s1; rec["hud"] = vp.statsState.visible
        case "resetProbe":
            // reset over a scratch suite carrying app keys and Sparkle's: only Sparkle's are left
            let name = "rendre-gate-reset-\(ProcessInfo.processInfo.processIdentifier)"
            guard let u = UserDefaults(suiteName: name) else { throw TestError("no suite") }
            u.set(false, forKey: Prefs.tooltipsKey); u.set(true, forKey: "gumballOn"); u.set(1.25, forKey: AutoRotate.speedKey); u.set(true, forKey: "SUHasLaunchedBefore")
            AppDelegate.resetDefaults(u, domain: name)
            rec["kept"] = (u.persistentDomain(forName: name) ?? [:]).keys.sorted()
            u.removePersistentDomain(forName: name)
        case "paintState":
            for (k, v) in paintStateRecord() { rec[k] = v }
        case "settleInstant":
            Document.instantSettle = a["on"] as? Bool ?? true
        case "gumballDrag":
            // a real press on a gumball handle, dragged by (dx, dy) points in steps; dclick opens its value instead
            let d = try doc(), w = try window(d)
            guard let vp = d.viewport, let g = d.gumball else { throw TestError("no gumball") }
            try await waitUntil(60, "a frame at rest") { vp.hasFrame && !vp.isMoving }
            g.sync()
            guard let kind = GumballView.Kind(rawValue: a["kind"] as? String ?? ""),
                  let h0 = g.point(of: GumballView.Handle(kind: kind, axis: a["axis"] as? Int ?? -1)) else { throw TestError("no such handle") }
            let p0 = vp.convert(g.convert(h0, to: vp), to: nil)
            rec["hit"] = hitName(w, p0)
            if a["dclick"] as? Bool == true {
                w.sendEvent(mouseEvent(.leftMouseDown, w, p0, clicks: 2)); w.sendEvent(mouseEvent(.leftMouseUp, w, p0, clicks: 2))
                try await waitUntil(5, "the value popover") { NumberPopover.current != nil }
                if let v = a["value"] as? Double { NumberPopover.current?.answer(v) }
                try await Task.sleep(nanoseconds: 300_000_000)
                closeUndoGroup()
                break
            }
            let dx = a["dx"] as? Double ?? 0, dy = a["dy"] as? Double ?? 0, n = 12
            let pts = (0 ... n).map { k in NSPoint(x: p0.x + dx * Double(k) / Double(n), y: p0.y + dy * Double(k) / Double(n)) }
            var readout = ""
            let watch = Timer(timeInterval: 0.02, repeats: true) { _ in MainActor.assumeIsolated { let s = g.readout(); if !s.isEmpty { readout = s } } }
            RunLoop.main.add(watch, forMode: .common)
            defer { watch.invalidate() }
            try await press(w, pts)
            try await Task.sleep(nanoseconds: 300_000_000)
            rec["readout"] = readout
            closeUndoGroup()
        case "partsState":
            let d = try doc()
            guard let vp = d.viewport else { throw TestError("no viewport") }
            // by part index; "order" is the list's
            rec["order"] = vp.parts.rows.map(\.index)
            rec["folders"] = vp.parts.groupRows.map { ["name": $0.group.name, "members": $0.group.members, "collapsed": $0.group.collapsed] as [String: Any] }
            rec["groupOf"] = (0 ..< d.partNames.count).map { d.partGroup[$0].flatMap { d.groupNames[$0] } ?? "" }
            rec["picked"] = d.groupPick.sorted()
            rec["rows"] = vp.parts.rows.sorted { $0.index < $1.index }.map { r -> [String: Any] in
                let i = r.index
                let c = r.row.color.usingColorSpace(.sRGB) ?? r.row.color
                return ["name": r.row.name, "visible": r.row.visible, "selected": r.isSelected, "material": r.row.material, "from": r.row.from ?? "",
                        "phantom": d.effectiveRecord(i)?.num("phantom", 0) ?? 0,
                        "frame": [r.frame.minX, r.frame.minY, r.frame.width, r.frame.height],
                        "color": [Double(c.redComponent), Double(c.greenComponent), Double(c.blueComponent)]]
            }
            rec["collapsed"] = vp.parts.isCollapsed
            rec["panelShowing"] = !vp.parts.isHiddenOrHasHiddenAncestor
            func shown(_ v: NSView?) -> Bool { v.map { !$0.isHiddenOrHasHiddenAncestor && $0.frame.width > 4 && $0.frame.height > 4 } ?? false }
            func inWindow(_ v: NSView?) -> Bool {
                guard let v, let cv = v.window?.contentView else { return false }
                return cv.bounds.contains(v.convert(v.bounds, to: cv))
            }
            rec["mainShowing"] = shown(vp.controls)
            rec["mainHeight"] = Double(vp.controls.frame.height)
            rec["mainTab"] = shown(vp.controls.showButton) && inWindow(vp.controls.showButton)
            rec["partsTab"] = shown(vp.parts.showButton) && inWindow(vp.parts.showButton)
            rec["sidebarCollapsed"] = d.sidebarCollapsed
            rec["reopen"] = shown(d.tabs?.reopen) && inWindow(d.tabs?.reopen)
            rec["tabsShowing"] = (d.tabs?.tabViews ?? []).allSatisfy { shown($0) && inWindow($0) }
            rec["openDrawers"] = ([d.envDrawer, d.drawer, d.editor, d.batchDrawer] as [NSView?]).enumerated().compactMap { $1?.isHidden == false ? $0 : nil }
            rec["tabSelected"] = d.tabs?.selected ?? -1
            rec["stageWidth"] = Double(vp.frame.width)
            rec["boxCenters"] = d.partBoxes.map { b -> [Double] in b.map { let c = ($0.mn + $0.mx) / 2; return [c.x, c.y, c.z] } ?? [] }
        case "abState":
            let d = try doc()
            guard let vp = d.viewport else { throw TestError("no viewport") }
            rec["phase"] = "\(d.abPhase)"
            rec["locked"] = vp.cameraLocked
            rec["button"] = vp.controls.abButton.title
            rec["hud"] = (vp.card as? ABHud)?.caption.stringValue ?? ""
            if let cv = vp.compareView {
                rec["seam"] = cv.seam
                rec["aSize"] = [cv.a.size.width, cv.a.size.height]
                if let p = a["path"] as? String, let rep = cv.bitmapImageRepForCachingDisplay(in: cv.bounds) {
                    cv.cacheDisplay(in: cv.bounds, to: rep)
                    try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: p))
                    rec["shot"] = [rep.pixelsWide, rep.pixelsHigh]
                }
            }
        case "waitAB":
            let d = try doc()
            let want = a["phase"] as? String ?? "waitingB"
            try await waitUntil(300, "A/B phase \(want)") { "\(d.abPhase)" == want }
        case "abDrag":
            // a press at the seam and a drag to `to` (a fraction of the width), real window events
            let d = try doc(), w = try window(d)
            guard let cv = d.viewport?.compareView else { throw TestError("no comparison showing") }
            try await waitUntil(5, "the comparison to be laid out") { cv.bounds.width > 0 && cv.bounds.height > 0 }
            // the press lands inside the view even when the seam sits at an edge
            let to = a["to"] as? Double ?? 0.3, y = cv.bounds.height * 0.3, from = min(0.95, max(0.05, cv.seam))
            let pts = (0 ... 8).map { k in cv.convert(NSPoint(x: cv.bounds.width * (from + (to - from) * Double(k) / 8), y: y), to: nil) }
            try await press(w, pts)
            rec["seam"] = cv.seam
        case "key":
            // a key press delivered to the window (Esc = 53)
            let d = try doc(), w = try window(d)
            let code = UInt16(a["code"] as? Int ?? 53), ch = a["chars"] as? String ?? "\u{1b}"
            for t in [NSEvent.EventType.keyDown, .keyUp] {
                if let e = NSEvent.keyEvent(with: t, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                            windowNumber: w.windowNumber, context: nil, characters: ch, charactersIgnoringModifiers: ch,
                                            isARepeat: false, keyCode: code) { w.sendEvent(e) }
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        case "appearance":
            // the app's appearance for the rest of the run: aqua or darkAqua
            NSApp.appearance = NSAppearance(named: a["name"] as? String == "darkAqua" ? .darkAqua : .aqua)
            try await Task.sleep(nanoseconds: 300_000_000)
        case "viewFrame":
            // the view frame (ViewFrame) after an optional window content size, panels put away or shown, and render
            // aspect: the frame, the clear area and every piece of chrome in y-down view points, the view's size, and a
            // projection check (world points through the viewport against the frame's own camera at the render aspect)
            let d = try doc(), w = try window(d)
            guard let vp = d.viewport else { throw TestError("no viewport") }
            if let sz = a["size"] as? [Double], sz.count == 2 {
                var fr = w.frame; let c = w.contentRect(forFrameRect: fr)
                fr.size.width += sz[0] - c.width; fr.size.height += sz[1] - c.height
                fr.origin.y += c.height - sz[1]
                w.setFrame(fr, display: true)
            }
            if let on = a["controls"] as? Bool { vp.controls.setCollapsed(!on) }
            if let on = a["parts"] as? Bool { vp.parts.setCollapsed(!on) }
            if let asp = a["aspect"] as? Double { d.setRenderAspect(asp) }
            try await Task.sleep(nanoseconds: UInt64((a["settle"] as? Double ?? 0.6) * 1e9))
            w.contentView?.layoutSubtreeIfNeeded()
            vp.updateViewFrame()
            let H = Double(vp.bounds.height)
            func down(_ r: CGRect) -> [Double] { [Double(r.minX), H - Double(r.maxY), Double(r.width), Double(r.height)] }
            let f = vp.viewFrame
            rec["view"] = [Double(vp.bounds.width), H]
            rec["frame"] = down(f.rect); rec["clear"] = down(f.clear)
            rec["aspect"] = vp.safeAspect
            rec["safeBox"] = vp.safeBoxRect.map { [Double($0.minX), Double($0.minY), Double($0.width), Double($0.height)] } ?? []
            var chrome: [[String: Any]] = []
            for (n, v) in [("controls", vp.controls as NSView), ("controlsTab", vp.controls.showButton), ("parts", vp.parts), ("partsTab", vp.parts.showButton)] {
                chrome.append(["name": n, "shown": !v.isHidden, "rect": down(v.frame)])
            }
            chrome.append(["name": "nav", "shown": true, "rect": down(vp.navColumnFrame)])
            rec["chrome"] = chrome
            rec["controlsCollapsed"] = vp.controls.isCollapsed; rec["partsCollapsed"] = vp.parts.isCollapsed
            if let cam = vp.camera, let r = vp.renderer {
                // eight corners of the shown scene: through the viewport (view points) and through the frame's own camera
                // (the still's projection at the render aspect, mapped onto the frame); the largest gap in points
                let t = tan(cam.fovDegrees * .pi / 360), A = vp.safeAspect, b = cam.basis, s = cam.shiftTan
                var worst = 0.0, n = 0
                if let (mn, mx) = d.sceneBounds() {
                    for k in 0 ..< 8 {
                        let q = SIMD3(k & 1 != 0 ? mx.x : mn.x, k & 2 != 0 ? mx.y : mn.y, k & 4 != 0 ? mx.z : mn.z)
                        let v = q - cam.position, z = simd_dot(v, b.forward)
                        guard z > 1e-6, let p = vp.viewPoint(q) else { continue }
                        let nx = (simd_dot(v, b.right) / z - s.x) / (t * A), ny = (simd_dot(v, b.up) / z - s.y) / t
                        let ex = Double(f.rect.minX) + (nx + 1) / 2 * Double(f.rect.width), ey = Double(f.rect.minY) + (ny + 1) / 2 * Double(f.rect.height)
                        worst = max(worst, abs(ex - Double(p.x)), abs(ey - Double(p.y))); n += 1
                    }
                }
                rec["projectionGap"] = worst; rec["projected"] = n
                rec["traceFrame"] = r.viewFrame != nil
            }
        case "panelLook":
            // each panel over the stage: the appearance its controls draw in and its fill (sRGB 0-255, alpha); the PARTS
            // rows' dot rings (luminance 0-1 against the fill's)
            let d = try doc()
            guard let vp = d.viewport else { throw TestError("no viewport") }
            func fillOf(_ v: NSView) -> PanelFill? { (v as? PanelFill) ?? v.subviews.lazy.compactMap(fillOf).first }
            var look: [String: Any] = [:]
            let panels: [(String, GlassPanel)] = [("controls", vp.controls), ("parts", vp.parts)] + vp.hudPanels
            for (n, p) in panels {
                var e: [String: Any] = ["appearance": p.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua])?.rawValue ?? "-"]
                if let f = fillOf(p.backdrop), let c = f.layer?.backgroundColor.flatMap(NSColor.init(cgColor:))?.usingColorSpace(.sRGB) {
                    e["fill"] = [c.redComponent * 255, c.greenComponent * 255, c.blueComponent * 255, c.alphaComponent]
                }
                look[n] = e
            }
            rec["panels"] = look
            // the drawers beside the stage: the appearance their labels draw in
            var drawers: [String: String] = [:]
            for (n, v) in [("materials", d.drawer as NSView?), ("environment", d.envDrawer), ("editor", d.editor as NSView?), ("batch", d.batchDrawer as NSView?)] {
                if let v { drawers[n] = v.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua])?.rawValue ?? "-" }
            }
            rec["drawers"] = drawers
            rec["chipRings"] = vp.parts.descendants().compactMap { $0 as? PartRowView }.compactMap { r -> Double? in
                guard let c = r.chip.layer?.borderColor.flatMap(NSColor.init(cgColor:))?.usingColorSpace(.sRGB), (r.chip.layer?.borderWidth ?? 0) > 0 else { return nil }
                return Double(0.2126 * c.redComponent + 0.7152 * c.greenComponent + 0.0722 * c.blueComponent) * Double(c.alphaComponent)
            }
        case "chrome":
            // the title bar's wordmark and build pill, and the controls panel's visible rows top to bottom
            let d = try doc(), w = try window(d)
            func find(_ v: NSView, _ id: String) -> NSView? {
                if v.identifier?.rawValue == id { return v }
                for s in v.subviews { if let f = find(s, id) { return f } }
                return nil
            }
            let acc = w.titlebarAccessoryViewControllers.first?.view
            if let m = acc.flatMap({ find($0, "wordmark") }) as? NSTextField {
                let at = m.attributedStringValue
                rec["wordmark"] = at.string
                rec["wordmarkFont"] = (at.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)?.fontName ?? ""
                rec["wordmarkInWindow"] = m.window === w || m.window?.parent === w || m.window != nil
            }
            func button(_ v: NSView) -> NSButton? { (v as? NSButton) ?? v.subviews.lazy.compactMap(button).first }
            if let b = acc.flatMap(button) { rec["build"] = b.title }
            guard let vp = d.viewport else { throw TestError("no viewport") }
            // the column's two stacks in order: the scrolling rows, then the foot
            func stacks(_ v: NSView) -> [NSStackView] { (v as? NSStackView).map { [$0] } ?? v.subviews.flatMap(stacks) }
            // a drawer's box (a vertical stack among the rows) reads as its own rows
            func rows(_ v: NSView) -> [NSView] {
                guard !v.isHidden else { return [] }
                if let s = v as? NSStackView, s.orientation == .vertical { return s.arrangedSubviews.flatMap(rows) }
                return [v]
            }
            rec["rows"] = stacks(vp.controls).flatMap { $0.arrangedSubviews.flatMap(rows) }.compactMap { v -> String? in
                if let b = v as? NSButton { return b.title.isEmpty ? b.attributedTitle.string : b.title }
                if let t = v as? NSTextField { return t.stringValue }
                return nil
            }
            rec["status"] = vp.statusText
            rec["frameEdge"] = vp.frameEdgeGray; rec["ground"] = vp.groundGray ?? -1
            // each chrome panel's backdrop class, and the class the pre-26 path builds on this system
            var backs: [String: String] = [:]
            let panels: [(String, GlassPanel?)] = [("controls", vp.controls), ("parts", vp.parts), ("materials", d.drawer),
                                                   ("environment", d.envDrawer), ("editor", d.editor), ("batch", d.batchDrawer)]
            for (n, p) in panels { backs[n] = p.map { NSStringFromClass(type(of: $0.backdrop)) } ?? "-" }
            for (n, p) in vp.hudPanels { backs[n] = NSStringFromClass(type(of: p.backdrop)) }
            rec["backdrops"] = backs
            rec["fallbackBackdrop"] = NSStringFromClass(type(of: GlassBackground.make(.panel, fallback: true)))
            rec["glassSystem"] = ProcessInfo.processInfo.isOperatingSystemAtLeast(OperatingSystemVersion(majorVersion: 26, minorVersion: 0, patchVersion: 0))
        case "menuAudit":
            // every item under the main menu: its action, the object that would take it with the document window key,
            // whether that object enables it, its state and title after validation, and a class implementing the action
            let w = current?.windowControllers.first?.window
            func fill(_ m: NSMenu) { m.delegate?.menuNeedsUpdate?(m); m.items.forEach { if let s = $0.submenu { fill(s) } } }
            if let m = NSApp.mainMenu { fill(m) }
            let classes: [AnyClass] = [Document.self, AppDelegate.self, NSApplication.self, NSDocumentController.self, NSWindow.self,
                                       NSTextView.self, AfterImageRetouch.self]
            var items: [[String: Any]] = []
            for (it, path) in MainMenu.all() where !it.isSeparatorItem {
                var mods: [String] = []
                if it.keyEquivalentModifierMask.contains(.command) { mods.append("cmd") }
                if it.keyEquivalentModifierMask.contains(.shift) { mods.append("shift") }
                if it.keyEquivalentModifierMask.contains(.option) { mods.append("option") }
                if it.keyEquivalentModifierMask.contains(.control) { mods.append("control") }
                if it.keyEquivalentModifierMask.contains(.function) { mods.append("fn") }
                var r: [String: Any] = ["alternate": it.isAlternate, "path": path.joined(separator: " > "), "id": it.identifier?.rawValue ?? "", "header": it.isSectionHeader,
                                        "submenu": it.submenu != nil, "key": it.keyEquivalent, "mods": mods, "keyLabel": MainMenu.keyLabel(it)]
                if let act = it.action {
                    let (t, en) = menuTarget(it, w)
                    r["action"] = NSStringFromSelector(act)
                    r["target"] = t.map { String(describing: type(of: $0)) } ?? ""
                    r["enabled"] = en
                    r["implementedBy"] = it.target.map { $0.responds(to: act) ? String(describing: type(of: $0)) : "" }
                        ?? classes.first { $0.instancesRespond(to: act) }.map { String(describing: $0) } ?? ""
                }
                r["title"] = it.title
                r["state"] = it.state == .on
                items.append(r)
            }
            rec["items"] = items
        case "helpBook":
            // Help › Rendre Help by its menu item: the book the app names, that it asked the system to show it, and
            // the help viewer's on-screen window names. `close`: quit Help Viewer if this run started it.
            let viewer = "com.apple.helpviewer"
            func running() -> NSRunningApplication? { NSRunningApplication.runningApplications(withBundleIdentifier: viewer).first }
            if a["close"] as? Bool == true {
                if TestScript.startedHelpViewer { running()?.terminate() }
                break
            }
            if running() == nil { TestScript.startedHelpViewer = true }
            HelpBook.openedAt = nil
            guard let it = MainMenu.item(id: "help.rendre") else { throw TestError("no Rendre Help item") }
            NSApp.sendAction(it.action!, to: it.target, from: it)
            rec["book"] = Bundle.main.object(forInfoDictionaryKey: "CFBundleHelpBookName") as? String ?? ""
            rec["folder"] = Bundle.main.object(forInfoDictionaryKey: "CFBundleHelpBookFolder") as? String ?? ""
            rec["asked"] = HelpBook.openedAt != nil
            var titles: [String] = []
            func readTitles() -> Bool {
                // macOS 27 shows help books in Tips (bundle id com.apple.helpviewer); its window names, by the window server
                guard let app = running() else { return false }
                let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
                titles = info.filter { $0[kCGWindowOwnerPID as String] as? Int32 == app.processIdentifier }
                    .compactMap { $0[kCGWindowName as String] as? String }.filter { !$0.isEmpty }
                return titles.contains { $0.contains(HelpBook.title) }
            }
            try? await waitUntil(15, "Help Viewer showing Rendre Help", readTitles)
            rec["viewer"] = running() != nil
            rec["titles"] = titles
        case "helpLink":
            // a book page's link, delivered as Help Viewer delivers it (a kAEGetURL Apple event to Rendre); the menu
            // pointer holds the menu open `hold` seconds (capturing it to `shot`), then the pointer's or ring's record
            guard let link = a["url"] as? String else { throw TestError("helpLink needs a url") }
            MenuPointer.last = nil; Ring.last = nil
            MenuPointer.scriptHold = a["hold"] as? Double ?? 0.8
            MenuPointer.scriptShotPath = a["shot"] as? String
            let ev = NSAppleEventDescriptor(eventClass: AEEventClass(kInternetEventClass), eventID: AEEventID(kAEGetURL),
                                            targetDescriptor: .currentProcess(), returnID: AEReturnID(kAutoGenerateReturnID),
                                            transactionID: AETransactionID(kAnyTransactionID))
            ev.setParam(NSAppleEventDescriptor(string: link), forKeyword: keyDirectObject)
            _ = try ev.sendEvent(options: [.noReply], timeout: 5)
            try await waitUntil(8, "the pointer") { MenuPointer.last != nil || Ring.last != nil }
            if let p = MenuPointer.last {
                rec["pointer"] = ["path": p.path.joined(separator: " > "), "pointed": p.pointed, "opened": p.opened, "drawn": p.drawn,
                                  "at": [p.at.x, p.at.y], "shot": p.shot ?? ""]
            }
            if let r = Ring.last { rec["ring"] = ["name": r.name, "onScreen": r.onScreen, "frame": [r.frame.minX, r.frame.minY, r.frame.width, r.frame.height]] }
        case "controlIndex":
            // Help's control index read afresh: every entry, and alias keys that name no control
            ControlIndex.refresh()
            let es = ControlIndex.entries
            rec["entries"] = es.map { ["host": $0.host, "name": $0.name, "place": $0.place, "key": $0.key, "title": $0.title] }
            let names = Set(es.map { $0.name.lowercased() })
            rec["aliasesUnmatched"] = ControlIndex.aliases.keys.filter { !names.contains($0) }.sorted()
            rec["longNames"] = es.filter { $0.name.split(separator: " ").count > 4 }.map(\.title)
        case "findControl":
            // what Help's search lists for `query` (the titles the Help menu shows), and with `show` the first hit
            // (or hit `pick`) opened and rung as a click on it does
            let q = a["query"] as? String ?? ""
            ControlIndex.refresh()
            let hits = ControlIndex.search(q)
            rec["hits"] = hits.prefix(12).map(\.title)
            if a["show"] as? Bool == true {
                let i = a["pick"] as? Int ?? 0
                guard i < hits.count else { throw TestError("no hit \(i) for \(q)") }
                Ring.last = nil
                ControlIndex.lastMenu = nil
                ControlIndex.show(hits[i].key)
                try await waitUntil(5, "the ring") { Ring.last != nil || ControlIndex.lastMenu != nil }
                if let m = ControlIndex.lastMenu { rec["menu"] = ["titles": m.titles, "positioned": m.positioned, "part": m.part] }
                try await Task.sleep(nanoseconds: 300_000_000)
                if let r = Ring.last { rec["ring"] = ["name": r.name, "onScreen": r.onScreen] }
                rec["shown"] = hits[i].title
                rec["note"] = ControlIndex.lastNote ?? ""
                rec["sheet"] = (try? doc())?.stillSheetOpen != nil
            }
        case "keyshot":
            // IMAGE, Views, the Floor rows and the Render sheet as they stand, plus the scripted answers they need
            let d = try doc()
            guard let vp = d.viewport else { throw TestError("no viewport") }
            if let n = a["viewName"] as? String { Document.scriptViewName = n }
            if let ap = a["openSheet"] as? Bool, ap, d.stillSheetOpen == nil { d.renderStill(nil); try await Task.sleep(nanoseconds: 400_000_000) }
            if let f = a["format"] as? String, let fmt = StillFormat(rawValue: f) { d.stillSettings.format = fmt; if let sh = d.stillSheetOpen { sh.show(d.stillSettings) } }
            if let p = a["sheetShot"] as? String, let sh = d.stillSheetOpen { rec["sheetShot"] = try screenshot(sh.window, p) }
            if let sp = a["samples"] as? Int { d.stillSettings.samples = sp }
            if let r = a["recipe"] as? Bool { Prefs.scriptEmbedRecipe = r }
            if let sc = d.shotsCard { rec["shotTiles"] = Array(sc.tiles.keys) }
            if a["wait"] as? Bool == true {
                let n = a["samplesAtLeast"] as? Int ?? 32
                try await waitUntil(120, "\(n) samples") { vp.spp >= n && !vp.isMoving && vp.isFullResolution && !vp.presentPending }
            }
            let st = d.stillSettings, ip = vp.controls.look.image
            rec["settings"] = ["w": st.size.w, "h": st.size.h, "aspect": st.aspect, "longEdge": st.longEdge, "exact": st.width != nil,
                               "unit": st.unit.rawValue, "dpi": st.dpi, "lock": st.lockAspect, "format": st.format.rawValue,
                               "transparent": st.transparent]
            rec["panel"] = ["aspectSeg": ip.aspect.selectedSegment, "size": ip.size.titleOfSelectedItem ?? "", "w": ip.w.stringValue, "h": ip.h.stringValue,
                            "ratio": [ip.ratioW.stringValue, ip.ratioH.stringValue], "ratioShown": !ip.ratioRow.isHiddenOrHasHiddenAncestor,
                            "unit": ip.unit.titleOfSelectedItem ?? "", "dpi": ip.dpi.stringValue, "dpiShown": !ip.dpi.isHiddenOrHasHiddenAncestor,
                            "readout": ip.readout.stringValue, "lock": ip.lock.state == .on, "open": ip.isOpen,
                            "foldTitle": vp.controls.look.qualityKey.stringValue]
            if let b = vp.safeBoxRect { rec["safeBox"] = ["w": Double(b.width), "h": Double(b.height), "aspect": Double(b.width / b.height)] }
            rec["safeAspect"] = vp.safeAspect
            if let sh = d.stillSheetOpen {
                rec["sheet"] = ["size": sh.sizeSeg.selectedSegment, "aspect": sh.aspectSeg.selectedSegment, "readout": sh.sizeReadout.stringValue,
                                "formats": sh.formatPop.itemTitles, "formatsOff": Dictionary(uniqueKeysWithValues: sh.formatPop.itemArray.filter { !$0.isEnabled }.map { ($0.title, $0.toolTip ?? "") }), "longEdge": max(sh.settings.size.w, sh.settings.size.h),
                                "hasBackplateRow": ControlIndex.walk(sh.window.contentView!).contains { $0.name.lowercased().contains("background image") }]
            }
            rec["views"] = d.cameraViews.map { ["id": $0.id, "name": $0.name, "cam": $0.cam?.json ?? [:]] as [String: Any] }
            rec["viewTitles"] = vp.controls.look.views.itemTitles
            rec["currentView"] = d.currentViewId ?? ""
            if let c = vp.camera { rec["camera"] = CameraView(c).json }
            if let ed = d.envDrawer {
                rec["floor"] = ["shadow": d.floorShadow, "reflection": d.floorReflection ?? -1, "backdrop": d.floorIsBackdrop,
                                "shadowShown": ed.floorShadow.textField.stringValue, "reflectionShown": ed.floorReflection.textField.stringValue,
                                "reflectionEnabled": ed.floorReflection.slider.isEnabled, "word189": Double(vp.renderer?.lookWord(189) ?? -1),
                                "hasBackplateRow": ControlIndex.walk(ed).contains { $0.name.lowercased().contains("background image") }]
            }
            rec["region"] = vp.controls.regionButton.state == .on
            rec["guides"] = vp.controls.guidesSeg.selectedSegment
            rec["guidesShown"] = vp.safeGuidesShown
            if a["floorPixels"] as? Bool == true, let r = vp.renderer, let px = r.imageBytes() {
                // the Floor's display luma (bgra8): its darkest 2 %, its median, and `dark`, the lightest of its darkest pixels as many
                // as half the model's own (the shadow, whatever share of the stage the floor fills)
                let ids = r.idSnapshot(), g = UInt32(r.scene.groundPart + 1)
                var l: [Double] = []
                for i in 0 ..< min(ids.count, px.count / 4) where ids[i] == g {
                    l.append((0.0722 * Double(px[i * 4]) + 0.7152 * Double(px[i * 4 + 1]) + 0.2126 * Double(px[i * 4 + 2])) / 255)
                }
                l.sort()
                let model = ids.reduce(0) { $0 + ($1 != 0 && $1 != g ? 1 : 0) }
                if !l.isEmpty { rec["floorLuma"] = ["p02": l[l.count / 50], "dark": l[min(l.count - 1, model / 2)], "p50": l[l.count / 2], "n": l.count] }
            }
            if a["menu"] as? Bool == true, let m = ControlIndex.lastMenu { rec["menu"] = ["titles": m.titles, "positioned": m.positioned, "part": m.part] }
        case "closeSheet":
            // the Render sheet put away as Cancel does
            if let d = try? doc(), let sh = d.stillSheetOpen { sh.onCancel?() }
        case "helpExcerpts":
            // every Help topic: its parts (web excerpts and Mac lines), its displayed text and the commands it names
            rec["topics"] = HelpTopics.all.map { t -> [String: Any] in
                ["id": t.id, "title": t.title, "text": t.text, "commands": t.commands, "control": t.control ?? "",
                 "web": t.parts.compactMap { if case .web(let w) = $0 { w } else { nil } },
                 "mac": t.parts.compactMap { if case .mac(let m) = $0 { m } else { nil } }]
            }
        case "tooltipAudit":
            // every tooltip in every visible window: how many, and any over twelve words
            var count = 0, long: [String] = [], maxWords = 0
            func walk(_ v: NSView) {
                if let t = v.toolTip, !t.isEmpty {
                    count += 1
                    let n = t.split(whereSeparator: { $0 == " " }).count
                    maxWords = max(maxWords, n)
                    if n > 12 { long.append(t) }
                }
                v.subviews.forEach(walk)
            }
            for w in NSApp.windows where w.isVisible { if let f = w.contentView?.superview ?? w.contentView { walk(f) } }
            rec["count"] = count; rec["long"] = long; rec["maxWords"] = maxWords
        case "press":
            // a press and release at the center of a visible, enabled control (real window events), no settling delay
            let d = try doc(), name = a["control"] as? String ?? ""
            let v = try await awaitControl(d, name)
            guard let w = v.window else { throw TestError("\(name) is not in a window") }
            if let c = v as? NSControl, !c.isEnabled { throw TestError("\(name) is disabled") }
            v.scrollToVisible(v.bounds)   // the main column scrolls once its folds are open
            let p = try point(v, name)
            rec["hit"] = hitName(w, p)
            w.makeKey()
            try await press(w, [p])
            closeUndoGroup()
        case "exAim":
            // real presses on the stage at the visible pixel of `part` nearest its visible centroid that the viewport
            // takes: a click (select, default on), then a drag by (dx, dy) view points; records the camera, the
            // selection, and where the part's shown center reads on the stage before and after (view points)
            let d = try doc(), w = try window(d)
            guard let vp = d.viewport, let r = vp.renderer else { throw TestError("no viewport") }
            // `part` is a name, or a list of names tried in order (the first with a pixel the stage takes)
            var names = (a["part"] as? [String]) ?? [a["part"] as? String ?? ""]
            try await waitUntil(60, "a frame at rest") { !d.ex.solving && vp.hasFrame && !vp.isMoving && vp.isFullResolution }
            let ids = r.idSnapshot(), W = r.width
            // "*" in the list stands for every part on screen, the one showing the most pixels first
            if let star = names.firstIndex(of: "*") {
                var shown = [Int: Int]()
                for v in ids where v > 0 { shown[Int(v) - 1, default: 0] += 1 }
                let rest = shown.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.compactMap { $0.key < d.partNames.count ? d.partNames[$0.key] : nil }
                names.replaceSubrange(star ... star, with: rest)
            }
            let stageHit = hitName(w, vp.convert(NSPoint(x: vp.bounds.maxX - 2, y: vp.bounds.midY), to: nil))
            var pick: (pi: Int, p: NSPoint)?, why: [String] = []
            for name in names {
                guard let pi = d.partNames.firstIndex(of: name) else { why.append("no part \(name)"); continue }
                let mine = ids.indices.filter { Int(ids[$0]) == pi + 1 }
                guard !mine.isEmpty else { why.append("\(name) is not on screen"); continue }
                let cx = Double(mine.map { $0 % W }.reduce(0, +)) / Double(mine.count), cy = Double(mine.map { $0 / W }.reduce(0, +)) / Double(mine.count)
                let takes = mine.filter { k in vp.point(atPixel: k % W, k / W).map { hitName(w, vp.convert($0, to: nil)) == stageHit } ?? false }
                guard let k = takes.min(by: { hypot(Double($0 % W) - cx, Double($0 / W) - cy) < hypot(Double($1 % W) - cx, Double($1 / W) - cy) }),
                      let p = vp.point(atPixel: k % W, k / W) else { why.append("\(name) has no pixel the stage takes"); continue }
                pick = (pi, p); break
            }
            guard let (pi, p) = pick else { throw TestError(why.joined(separator: "; ")) }
            rec["part"] = d.partNames[pi]
            let from = vp.convert(p, to: nil)
            rec["hit"] = hitName(w, from)
            w.makeKey()
            if a["select"] as? Bool ?? true { try await press(w, [from]); try await Task.sleep(nanoseconds: 200_000_000) }
            rec["selected"] = vp.selectedPart >= 0 && vp.selectedPart < d.partNames.count ? d.partNames[vp.selectedPart] : ""
            func onStage(_ q: SIMD3<Double>) -> [Double] { vp.viewPoint(q).map { [Double($0.x), Double($0.y)] } ?? [] }
            func center() -> SIMD3<Double> { d.exPartBox(pi, atSpread: nil).map { ($0.mn + $0.mx) / 2 } ?? .zero }
            let cam0 = vp.camera, s0 = onStage(center())
            let dx = a["dx"] as? Double ?? 40, dy = a["dy"] as? Double ?? 0
            try await press(w, (0 ... 12).map { k in NSPoint(x: from.x + dx * Double(k) / 12, y: from.y + dy * Double(k) / 12) })
            try await Task.sleep(nanoseconds: 300_000_000)
            let s1 = onStage(center())
            rec["camMoved"] = cam0 != vp.camera
            rec["follow"] = s0.count == 2 && s1.count == 2 ? [s1[0] - s0[0], s1[1] - s0[1]] : []
            rec["authored"] = d.ex.solved?.sol[pi]?.authored ?? false
            rec["edited"] = d.isDocumentEdited
            rec["opens"] = d.ex.opens[pi] ?? ""
        case "lensDrag":
            // a real drag from the lens center to a point on the part ranked `atPart` (or by fractions dx, dy of the view)
            let d = try doc(), w = try window(d)
            guard let vp = d.viewport else { throw TestError("no viewport") }
            let from = try lensCenter(d)
            var to: NSPoint
            if let fx = a["x"] as? Double, let fy = a["y"] as? Double {
                to = vp.convert(NSPoint(x: vp.bounds.width * fx, y: vp.bounds.height * (1 - fy)), to: nil)
            } else {
                let (pi, pt) = try await partPoint(d, rank: a["atPart"] as? Int ?? 0, aside: a["aside"] as? Bool == true)
                to = vp.convert(pt, to: nil); rec["toPart"] = pi
            }
            rec["hit"] = hitName(w, from)
            try await press(w, (0 ... 10).map { k in let t = Double(k) / 10; return NSPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t) })
            fallthrough
        case "exState":
            // Explodre after the stage settles: the solve, the motion, the transforms shown, the panel, the words, the
            // geometry's bytes against its rest copy, and the subject's extent in the safe box (exExtent)
            let d = try doc()
            guard let vp = d.viewport, let r = vp.renderer else { throw TestError("no viewport") }
            try await waitUntil(60, "the solve and a frame at rest") { !d.ex.solving && vp.hasFrame && !vp.isMoving && vp.isFullResolution && !vp.presentPending }
            let names = d.partNames
            func nm(_ i: Int) -> String { i >= 0 && i < names.count ? names[i] : "\(i)" }
            func v3(_ v: SIMD3<Double>) -> [Double] { [v.x, v.y, v.z] }
            rec["panelOpen"] = d.ex.panelOpen; rec["buttonOn"] = vp.controls.explodreButton.state == .on
            rec["rowsShown"] = !vp.controls.explodre.isHiddenOrHasHiddenAncestor
            rec["spread"] = d.ex.motion.spread; rec["feel"] = d.ex.motion.feel.rawValue; rec["order"] = d.ex.motion.order.rawValue
            rec["pattern"] = d.ex.pattern.rawValue; rec["lift"] = d.ex.motion.lift; rec["gturn"] = d.ex.motion.gturn
            rec["word"] = d.ex.lastWord ?? ""; rec["note"] = vp.controls.explodre.note.stringValue
            rec["spreadField"] = vp.controls.explodre.spread.textField.stringValue
            rec["solveMs"] = d.ex.solveMs; rec["floorShown"] = d.floorShown
            rec["only"] = d.ex.only.map { $0.map(nm) } ?? []
            rec["marks"] = vp.parts.rows.filter { !$0.hold.isHidden }.count
            rec["partsOverlap"] = vp.controls.frame.minY < vp.parts.frame.maxY + 6
            rec["columnScrolls"] = vp.controls.scroll.frame.height + 0.5 < (vp.controls.scroll.documentView?.frame.height ?? 0)
            rec["columnFrames"] = [vp.controls.frame, vp.parts.frame].map { [$0.minX, $0.minY, $0.width, $0.height] }
            rec["columnFit"] = [vp.controls.fittingSize.height, vp.parts.fittingSize.height, vp.bounds.height]
            let g = r.scene.groundPart
            rec["floorMark"] = vp.parts.row(for: g).map { !$0.hold.isHidden } ?? false
            rec["cam"] = vp.camera.map { [$0.position.x, $0.position.y, $0.position.z, $0.target.x, $0.target.y, $0.target.z, $0.fovDegrees] } ?? []
            rec["safeAspect"] = vp.safeAspect
            if let S = d.ex.solved {
                rec["anchor"] = nm(S.anchor); rec["extent"] = S.extent; rec["gap"] = S.gap; rec["floorLift"] = S.floorLift
                rec["runs"] = S.runs.map { $0.map { ["loop": $0.loop, "ids": $0.ids.map(nm)] } } ?? []
                var parts: [[String: Any]] = []
                for i in S.keys {
                    let e = S.sol[i]!
                    var o: [String: Any] = ["name": nm(i), "dir": v3(e.dir), "own": e.own, "world": v3(e.world), "depth": e.depth,
                                            "parent": e.parent >= 0 ? nm(e.parent) : "", "trapped": e.trapped, "turns": e.turns, "arc": e.arc]
                    if let h = e.hinge { o["hinge"] = ["ax": v3(h.ax), "piv": v3(h.piv), "ang": h.ang, "via": h.via, "partner": nm(h.partner)] }
                    if let c = e.chain { o["chain"] = ["ax": v3(c.ax), "ang": c.ang] }
                    if let sb = r.scene.shownBounds(part: i) { o["shown"] = (sb.mn + sb.mx).map { Double($0) } }
                    if let rb = d.ex.restBoxes[i] { o["disp"] = v3(Explodre.displacement(i, S, d.ex.motion, spread: d.ex.motion.spread, restBox: rb)) }
                    o["hold"] = d.ex.holds[i] ?? "auto"
                    o["mark"] = vp.parts.row(for: i).flatMap { $0.hold.isHidden ? nil : $0.hold.attributedTitle.string } ?? ""
                    parts.append(o)
                }
                rec["parts"] = parts
            }
            rec["moved"] = (r.scene.moved?.current ?? [:]).map { i, x in ["name": nm(i), "d": v3(x.d), "ang": x.ang] as [String: Any] }
            if let m = r.scene.moved, let pb = r.scene.buf["leanPos"] {
                rec["atRest"] = pb === m.restPos
                rec["restBytesSame"] = m.restPos.length == pb.length && memcmp(m.restPos.contents(), pb.contents(), pb.length) == 0
            } else { rec["atRest"] = true; rec["restBytesSame"] = true }
            var h: UInt64 = 0xcbf2_9ce4_8422_2325
            for i in 0 ..< r.scene.partCount where i != r.scene.groundPart {
                for f in r.scene.restSoup(part: i).pos { h = (h ^ UInt64(f.bitPattern)) &* 0x100_0000_01b3 }
            }
            rec["restHash"] = String(h, radix: 16)
            rec["extent2D"] = exExtent(d)
            rec["progress"] = vp.progressFraction != nil ? "shown" : ""
        case "exFrame":
            // the open shot scrubbed to each t (the probe sets the scrub; the shot was picked by real events), the subject's
            // extent in the safe box and the explode channel at each
            let d = try doc()
            guard let vp = d.viewport, d.shotSession != nil else { throw TestError("no shot open") }
            var out: [[String: Any]] = []
            for t in a["ts"] as? [Double] ?? [0, 0.5, 1] {
                d.scrubShot(t)
                try await waitUntil(30, "a frame") { vp.hasFrame && !vp.isMoving }
                var o = exExtent(d)
                o["t"] = t; o["spread"] = d.ex.motion.spread; o["lift"] = d.ex.motion.lift; o["gturn"] = d.ex.motion.gturn
                o["cam"] = vp.camera.map { [$0.position.x, $0.position.y, $0.position.z, $0.target.x, $0.target.y, $0.target.z, $0.fovDegrees] } ?? []
                out.append(o)
            }
            rec["frames"] = out
            rec["shotEnd"] = d.ex.shotEnd ?? -1
            rec["floorShown"] = d.floorShown
        case "lensState":
            // waits for the lens (when open) to reach the sample cap, then records it
            let d = try doc()
            guard let vp = d.viewport else { throw TestError("no viewport") }
            try await waitUntil(60, "the lens to converge") {
                guard let l = vp.lens else { return true }
                return l.spp >= vp.lensLimit && vp.hasFrame && !vp.isMoving && vp.isFullResolution && !vp.presentPending
            }
            rec["open"] = vp.lens != nil
            if let l = vp.lens {
                rec["center"] = [l.center.x, l.center.y]; rec["radius"] = l.radius; rec["magnify"] = l.magnify; rec["lensSpp"] = l.spp
                rec["target"] = l.target; rec["material"] = l.material ?? -1; rec["environment"] = l.environment?.slug ?? ""
                if let g = l.geometry { rec["geometry"] = ["x0": g.x0, "y0": g.y0, "d": g.d, "W": g.W, "H": g.H, "magnify": g.magnify] }
                rec["hintShown"] = !l.panel.hint.isHidden; rec["applyEnabled"] = l.panel.applyButton.isEnabled
                rec["chips"] = [l.panel.materialChip.isHidden ? "" : l.panel.materialChip.label.stringValue,
                                l.panel.environmentChip.isHidden ? "" : l.panel.environmentChip.label.stringValue]
                rec["panelFrame"] = [l.panel.frame.minX, l.panel.frame.minY, l.panel.frame.width, l.panel.frame.height]
                rec["panelBackdrop"] = NSStringFromClass(type(of: l.frameView.backdrop))
                rec["firstResponder"] = (d.windowControllers.first?.window?.firstResponder).map { String(describing: type(of: $0)) } ?? ""
            }
        case "lensFrame":
            // the open lens moved to the stage area's four corners, four edge midpoints and center (inset by the circle the
            // outline follows): per position the panel's rect, the outline's crossings and kind, and what it must clear
            let d = try doc()
            guard let vp = d.viewport, let l = vp.lens else { throw TestError("no lens") }
            let H = vp.bounds.height, a = vp.lensArea, Ro = l.radius + LensOverlay.knobR
            func down(_ r: NSRect) -> [Double] { [r.minX, H - r.maxY, r.maxX, H - r.minY].map(Double.init) }
            var out: [[String: Any]] = []
            for fy in [0.0, 0.5, 1.0] {
                for fx in [0.0, 0.5, 1.0] {
                    let cx = a.x0 + Ro + (a.x1 - a.x0 - 2 * Ro) * fx, cy = Ro + (H - 2 * Ro) * fy
                    vp.moveLens(to: NSPoint(x: cx, y: H - cy))
                    try await Task.sleep(nanoseconds: 20_000_000)
                    let t = l.frameView.tab
                    out.append(["fx": fx, "fy": fy, "center": [Double(cx), Double(cy)], "panel": down(l.panel.frame),
                                "kind": t?.kind ?? "", "joined": l.frameView.joined && !l.frameView.isHidden,
                                "crossings": t.map { LensFrame.crossings(cx: cx, cy: cy, Ro: Ro, rect: $0.rect).count } ?? 0,
                                "panelInsideTab": t.map { Double(l.panel.frame.minX) >= Double($0.rect.x0) - 0.5 && Double(l.panel.frame.maxX) <= Double($0.rect.x1) + 0.5 } ?? false])
                }
            }
            rec["positions"] = out
            // a tab whose top-left corner lands on the circle: right-low with a panel 2·Ro + gap tall
            let ccx = (a.x0 + a.x1) / 2, ccy = H / 2, ch = 2 * Ro + LensFrame.gap - 2 * LensFrame.pad
            if let ct = LensFrame.tab("right-low", cx: ccx, cy: ccy, Ro: Ro, w: 150, h: ch) {
                let j = LensFrame.joined(cx: ccx, cy: ccy, Ro: Ro, rect: ct.rect)
                rec["corner"] = ["naiveJoined": LensFrame.path(cx: ccx, cy: ccy, Ro: Ro, rect: ct.rect) != nil, "joined": j != nil,
                                 "crossings": j.map { LensFrame.crossings(cx: ccx, cy: ccy, Ro: Ro, rect: $0.rect).count } ?? 0]
            }
            rec["stage"] = [0, 0, Double(vp.bounds.width), Double(H)]
            rec["area"] = [a.x0, a.y0, a.x1, a.y1].map(Double.init)
            rec["avoid"] = [vp.controls, vp.parts].filter { !$0.isHidden }.map { down($0.frame) } + [down(vp.navColumnFrame)]
        case "lensIds":
            // the lens idBuf (part + 1 per pixel, little-endian uint32) after it converges
            let d = try doc(), u = try url(a)
            guard let vp = d.viewport else { throw TestError("no viewport") }
            try await waitUntil(60, "the lens to converge") { (vp.lens?.spp ?? 0) >= vp.lensLimit && vp.hasFrame && !vp.isMoving && vp.isFullResolution }
            guard let l = vp.lens, let g = l.geometry else { throw TestError("no lens") }
            let ids = l.idSnapshot()
            try ids.withUnsafeBytes { try Data($0).write(to: u) }
            rec["geometry"] = ["x0": g.x0, "y0": g.y0, "d": g.d, "W": g.W, "H": g.H, "magnify": g.magnify]
            rec["count"] = ids.count
        case "lensSlide":
            // a real drag of the lens's Magnify knob to `to`
            let d = try doc(), w = try window(d)
            guard let vp = d.viewport, let row = try await awaitControl(d, "lens.magnify") as? SliderRow else { throw TestError("no Magnify slider") }
            let sl = row.slider, to = a["to"] as? Double ?? 1.8, from = sl.doubleValue, target = to * 10
            if try await dragKnob(sl, w, (0 ... 8).map { from + (target - from) * Double($0) / 8 }) { rec["hooked"] = true }
            try await waitUntil(10, "the lens to magnify \(to)") { abs((vp.lens?.magnify ?? 0) - to) < 1e-6 }
            rec["slider"] = sl.doubleValue; rec["field"] = row.textField.stringValue
        case "realEnvDrag":
            // a studio tile dragged onto the lens (or the stage), as realSwatchDrag drives a swatch
            let d = try doc(), w = try window(d)
            guard let ed = d.envDrawer, !ed.isHidden, let vp = d.viewport, let e = EnvLibrary.shared.find(a["name"] as? String ?? ""),
                  let v = ed.tile(e.slug) as? EnvItem else { throw TestError("no studio tile \(a["name"] ?? "") showing") }
            v.scrollToVisible(v.bounds)
            let target = a["toLens"] as? Bool == true ? try lensCenter(d)
                : vp.convert(NSPoint(x: vp.bounds.width * (a["x"] as? Double ?? 0.5), y: vp.bounds.height * (1 - (a["y"] as? Double ?? 0.85))), to: nil)
            var item: NSDraggingItem?
            EnvItem.dragHook = { item = $0 }
            defer { EnvItem.dragHook = nil }
            let p0 = center(v, y: 0.25)
            Self.pressedButtons = 1
            w.sendEvent(mouseEvent(.leftMouseDown, w, p0))
            for k in 1 ... 3 { w.sendEvent(dragEvent(w, NSPoint(x: p0.x - 4 * Double(k), y: p0.y), dx: -4, dy: 0)) }
            guard let item, let writer = item.item as? NSPasteboardWriting else { Self.pressedButtons = 0; throw TestError("the studio started no drag") }
            let pb = NSPasteboard(name: NSPasteboard.Name("design.renato.rendre.test-drag"))
            pb.clearContents()
            pb.writeObjects([writer])
            let info = ScriptDraggingInfo(pasteboard: pb, window: w, source: v)
            var entered = false
            for k in 0 ... 4 {
                let f = Double(k) / 4
                info.location = NSPoint(x: p0.x + (target.x - p0.x) * f, y: p0.y + (target.y - p0.y) * f)
                guard vp.frame.contains(vp.superview!.convert(info.location, from: nil)) else { continue }
                _ = entered ? vp.draggingUpdated(info) : vp.draggingEntered(info); entered = true
            }
            rec["glowDuringDrag"] = vp.lens?.glow ?? false
            let accepted = vp.performDragOperation(info)
            w.sendEvent(mouseEvent(.leftMouseUp, w, target))
            Self.pressedButtons = 0
            guard accepted else { throw TestError("the viewport refused the drop") }
            if a["toLens"] as? Bool == true {
                try await waitUntil(60, "the lens to load the studio") { vp.lens?.environment?.slug == e.slug }
            } else { try await waitUntil(60, "the environment upload") { d.environmentSettled && d.env.slug == e.slug } }
            closeUndoGroup()
            rec["slug"] = e.slug
        case "hold":
            try await Task.sleep(nanoseconds: UInt64((a["seconds"] as? Double ?? 1) * 1e9))
            if let d = current {
                rec["batchStatuses"] = d.batchItems.map(\.status.rawValue)
                rec["stillText"] = d.viewport?.stillText ?? ""
                rec["progress"] = d.viewport?.progressText ?? ""
            }
        default:
            throw TestError("unknown op")
        }
    }

    /// Band layouts kept by name (renderStill "saveLayoutAs"), for a split still to dictate ("layout": "@name").
    nonisolated(unsafe) static var savedLayouts: [String: StillLayout] = [:]

    static func record(_ r: StillResult) -> [String: Any] {
        ["width": r.width, "height": r.height, "bands": r.bands, "bandRows": r.bandRows, "apron": r.apron, "samples": r.samples,
         "requested": r.requested, "stopped": r.stopped, "saved": r.saved, "note": r.note ?? "", "traceSeconds": r.traceSeconds, "denoiseSeconds": r.denoiseSeconds,
         "writeSeconds": r.writeSeconds, "totalSeconds": r.totalSeconds, "startFootprint": r.startFootprint, "peakFootprint": r.peakFootprint,
         "lifetimeMaxFootprint": r.lifetimeMaxFootprint, "oidnAlignment": r.oidnAlignment, "oidnOverlap": r.oidnOverlap, "path": r.url.path,
         "lights": r.lights, "afterImageBytes": r.afterImageBytes, "afterImageSeconds": r.afterImageSeconds,
         "commandBuffers": r.commandBuffers, "longestCommandBufferMs": r.longestCommandBufferMs, "bandRetries": r.bandRetries,
         "ownSamples": r.ownSamples, "externalSamples": r.externalSamples, "wordsHash": String(r.wordsHash, radix: 16)]
    }

    /// One window by its number, whatever overlaps it on screen (screencapture -l; needs Screen Recording access).
    func screenshot(_ w: NSWindow, _ path: String) throws -> Int {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        p.arguments = ["-x", "-o", "-l\(w.windowNumber)", path]
        try p.run(); p.waitUntilExit()
        return (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int) ?? 0
    }

    // MARK: synthesized input

    /// NSEvent.pressedMouseButtons as the script's synthesized pointer has it. AppKit's tracking loops (NSSlider,
    /// NSButton) end as soon as it reads 0, and a synthesized press does not reach the hardware state.
    nonisolated(unsafe) static var pressedButtons = 0

    private static func installPressedButtons() {
        guard let a = class_getClassMethod(NSEvent.self, #selector(getter: NSEvent.pressedMouseButtons)),
              let b = class_getClassMethod(NSEvent.self, #selector(NSEvent.rendreScriptPressedMouseButtons)) else { return }
        method_exchangeImplementations(a, b)
    }

    func window(_ d: Document) throws -> NSWindow {
        guard let w = d.windowControllers.first?.window else { throw TestError("no window") }
        return w
    }

    /// A point of a view in its window's coordinates; `y` is the fraction down from the view's top.
    func center(_ v: NSView, y: Double = 0.5) -> NSPoint {
        let b = v.bounds
        return v.convert(NSPoint(x: b.midX, y: v.isFlipped ? b.minY + b.height * y : b.maxY - b.height * y), to: nil)
    }

    /// Drags a slider's knob through the values `at` in one press; true when the hook had to move it.
    private func dragKnob(_ sl: NSSlider, _ w: NSWindow, _ at: [Double]) async throws -> Bool {
        let from = at[0], target = at[at.count - 1]
        try await press(w, at.map { knobPoint(sl, $0) })
        // a bare NSSlider can also ignore simulated drags: then the knob is moved inside the same press and release
        guard sl is TrackingSlider, abs(sl.doubleValue - from) < 1e-6, abs(target - from) >= 1 else { return false }
        // AppKit writes the ignored press's own value once more a moment after it: let that land first
        try await Task.sleep(nanoseconds: 400_000_000)
        TrackingSlider.trackHook = { s in for v in at.dropFirst() { s.doubleValue = v; s.sendAction(s.action, to: s.target) } }
        defer { TrackingSlider.trackHook = nil }
        try await press(w, [knobPoint(sl, from)])
        return true
    }

    /// Where the knob's center sits for a slider value, in window coordinates (the cell's bar inset by half a knob).
    private func knobPoint(_ sl: NSSlider, _ v: Double) -> NSPoint {
        guard let cell = sl.cell as? NSSliderCell else { return center(sl) }
        // where the cell itself puts the knob at `v`: the bar and knobThickness are not its travel in every system look
        let was = sl.doubleValue
        sl.doubleValue = v
        let k = cell.knobRect(flipped: sl.isFlipped)
        sl.doubleValue = was
        return sl.convert(NSPoint(x: k.midX, y: sl.bounds.midY), to: nil)
    }

    /// Modifier keys held for the synthesized presses of one op (realSelect {mods}).
    static var scriptMods: NSEvent.ModifierFlags = []
    private func mouseEvent(_ t: NSEvent.EventType, _ w: NSWindow, _ p: NSPoint, clicks: Int = 1) -> NSEvent {
        NSEvent.mouseEvent(with: t, location: p, modifierFlags: Self.scriptMods, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: w.windowNumber,
                           context: nil, eventNumber: 0, clickCount: clicks, pressure: t == .leftMouseUp ? 0 : 1)!
    }

    /// A left-drag carrying deltaX/deltaY (which NSEvent.mouseEvent cannot set), made from a CGEvent. An event made
    /// that way has no window, and NSEvent reports its CG location, flipped by the primary screen's height, as
    /// locationInWindow; the location is set so that reads as the window point.
    private func dragEvent(_ w: NSWindow, _ p: NSPoint, dx: Double, dy: Double) -> NSEvent {
        let H = NSScreen.screens.first?.frame.height ?? 0
        let cg = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDragged, mouseCursorPosition: CGPoint(x: p.x, y: H - p.y), mouseButton: .left)!
        cg.setIntegerValueField(.mouseEventDeltaX, value: Int64(dx.rounded()))
        cg.setIntegerValueField(.mouseEventDeltaY, value: Int64(dy.rounded()))
        return NSEvent(cgEvent: cg)!
    }

    /// Presses at pts[0], moves through the rest and releases at the last, one event per 16 ms. A control that runs
    /// AppKit's tracking loop inside mouseDown (NSSlider, NSButton) takes the moves from the event queue while the
    /// press is still being delivered; any other view gets each one through NSWindow.sendEvent.
    func press(_ w: NSWindow, _ pts: [NSPoint]) async throws {
        guard let first = pts.first else { return }
        final class Feed: @unchecked Sendable { var events: [(queued: NSEvent, sent: NSEvent)] = []; var next = 0; var tracking = false }
        let feed = Feed()
        for i in pts.indices.dropFirst() {
            let p = pts[i], q = pts[i - 1]
            feed.events.append((mouseEvent(.leftMouseDragged, w, p), dragEvent(w, p, dx: p.x - q.x, dy: q.y - p.y)))
        }
        let up = mouseEvent(.leftMouseUp, w, pts.last!)
        feed.events.append((up, up))
        Self.pressedButtons = 1
        let timer = Timer(timeInterval: 0.016, repeats: true) { _ in
            MainActor.assumeIsolated {
                guard feed.next < feed.events.count else { return }
                let e = feed.events[feed.next]
                feed.next += 1
                if feed.tracking { NSApp.postEvent(e.queued, atStart: false) } else {
                    w.sendEvent(e.sent)
                    if e.sent.type == .leftMouseUp { Self.pressedButtons = 0 }
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        feed.tracking = true
        w.sendEvent(mouseEvent(.leftMouseDown, w, first))
        feed.tracking = false
        defer { Self.pressedButtons = 0; timer.invalidate() }
        try await waitUntil(10, "the gesture's events") { feed.next >= feed.events.count }
    }

    /// Watches a button's action for one click: the button's own target and action are put back after it.
    @MainActor final class ClickWitness: NSObject {
        let target: AnyObject?, action: Selector
        var fired = 0
        init(target: AnyObject?, action: Selector) { self.target = target; self.action = action }
        @objc func fire(_ sender: Any?) { fired += 1; NSApp.sendAction(action, to: target, from: sender) }
    }

    /// The object a menu item's action reaches with `w` key (its own target, else the first along the window's
    /// responder chain, its delegate, its document, the app and the app's delegate), and whether that object enables it.
    private func menuTarget(_ it: NSMenuItem, _ w: NSWindow?) -> (AnyObject?, Bool) {
        guard let act = it.action else { return (nil, false) }
        var chain: [AnyObject] = []
        if let t = it.target { chain = [t] } else {
            var r = w?.firstResponder
            while let x = r { chain.append(x); r = x.nextResponder }
            if let d = w?.delegate { chain.append(d) }
            if let doc = w?.windowController?.document as AnyObject? { chain.append(doc) }
            chain.append(NSApp)
            if let d = NSApp.delegate { chain.append(d) }
            chain.append(NSDocumentController.shared)
        }
        guard let t = chain.first(where: { $0.responds(to: act) }) else { return (nil, false) }
        if let v = t as? NSMenuItemValidation { return (t, v.validateMenuItem(it)) }
        if let v = t as? NSUserInterfaceValidations { return (t, v.validateUserInterfaceItem(it)) }
        return (t, true)
    }

    /// The class of the view the window delivers a press at `p` to.
    private func hitName(_ w: NSWindow, _ p: NSPoint) -> String {
        guard let cv = w.contentView, let v = cv.hitTest(cv.superview?.convert(p, from: nil) ?? p) else { return "none" }
        return String(describing: type(of: v))
    }

    private func findCheckbox(_ v: NSView?, _ title: String = "Show tooltips") -> NSButton? {
        guard let v else { return nil }
        if let b = v as? NSButton, b.title == title { return b }
        for s in v.subviews { if let b = findCheckbox(s, title) { return b } }
        return nil
    }

    /// A queue control by name: stage.shots|turntable|render, hud.pause|stop, tab.batch, sheet.render|batch,
    /// shots.tile:<id>|render|save|close|target|distance|az|el|fov, turn.<name>[:<segment>], batch.<name>[:<row>].
    /// A card or drawer builds its controls a run-loop turn or more after the click that opens it;
    /// a lookup waits up to 5 s for the control to exist, sit in a window and be visible.
    /// __rtSubjectScreenExtent in the safe box: the shown imports' world boxes (their 8 corners) projected through the
    /// live camera at the box's FOV and aspect; w, h half-extents and cx, cy center in NDC, off how far past an edge.
    private func exExtent(_ d: Document) -> [String: Any] {
        guard let vp = d.viewport, let cam = vp.camera, let r = vp.renderer else { return [:] }
        let A = Double(vp.bounds.width) / Double(max(1, vp.bounds.height)), a = vp.safeAspect
        let tanH = StillFraming.tanFov(viewTanFov: tan(cam.fovDegrees * .pi / 360), viewAspect: A, renderAspect: a)
        let b = cam.basis
        var x0 = 1e30, y0 = 1e30, x1 = -1e30, y1 = -1e30
        for i in 0 ..< d.partBoxes.count where r.scene.partWord(i) & 0x8000_0000 == 0 {
            guard let bx = d.exPartBox(i, atSpread: nil) else { continue }
            for c in 0 ..< 8 {
                let p = SIMD3(c & 1 != 0 ? bx.mx.x : bx.mn.x, c & 2 != 0 ? bx.mx.y : bx.mn.y, c & 4 != 0 ? bx.mx.z : bx.mn.z) - cam.position
                let z = simd_dot(p, b.forward)
                guard z > 1e-6 else { continue }
                let s = cam.shiftTan
                let sx = (simd_dot(p, b.right) / z - s.x) / (tanH * a), sy = (simd_dot(p, b.up) / z - s.y) / tanH
                x0 = min(x0, sx); x1 = max(x1, sx); y0 = min(y0, sy); y1 = max(y1, sy)
            }
        }
        return ["w": (x1 - x0) / 2, "h": (y1 - y0) / 2, "cx": (x0 + x1) / 2, "cy": (y0 + y1) / 2, "off": max(-1 - x0, x1 - 1, -1 - y0, y1 - 1, 0)]
    }

    private func awaitControl(_ d: Document, _ name: String) async throws -> NSView {
        var found: NSView?
        try await waitUntil(5, "control \(name)") {
            guard let v = try? control(d, name), v.window != nil, !v.isHiddenOrHasHiddenAncestor else { return false }
            found = v
            return true
        }
        return found!
    }

    func control(_ d: Document, _ name: String) throws -> NSView {
        guard let vp = d.viewport else { throw TestError("no viewport") }
        let parts = name.split(separator: ":", maxSplits: 1).map(String.init)
        let key = parts[0], arg = parts.count > 1 ? parts[1] : ""
        // the ANIMATION drawer's own controls and the Edit… buttons in it: the drawer opens for them, as a person opens it
        if (key.hasPrefix("anim.") && key != "anim.fold" && !key.hasPrefix("anim.animBatch") && !key.hasPrefix("anim.renderAnim") && !key.hasPrefix("anim.stillBatch"))
            || ["stage.shots", "stage.film", "stage.motion", "stage.turntable", "stage.explodre", "stage.lighting"].contains(key) {
            if !vp.controls.animOpen { vp.controls.setAnimationOpen(true) }
        }
        func row(_ f: (Int) -> NSView?) throws -> NSView {
            guard let i = Int(arg), i < d.batchItems.count, let v = f(d.batchItems[i].id) else { throw TestError("no \(name)") }
            return v
        }
        let sc = d.shotsCard, tc = d.turntableCard, bd = d.batchDrawer, fc = d.filmCard, rc = d.animRenderCard
        let rig = d.envDrawer?.rig
        let v: NSView? = switch key {
        case "chooser.separate": d.chooser?.separate
        case "chooser.linked": d.chooser?.linked
        case "rig.fold": rig?.foldButton
        case "rig.preset": rig?.presetButtons[arg]
        case "rig.add": rig?.addButton
        case "rig.clear": rig?.clearButton
        case "rig.audioLoad": rig?.audioLoad
        case "rig.audioClear": rig?.audioClear
        case "rig.highlight": rig?.highlightButton
        case "rig.highlightTarget": rig?.highlightTarget
        case "rig.light":
            // rig.light:<i>.<field> (LightRow.control)
            { () -> NSView? in
                let f = arg.split(separator: ".", maxSplits: 1).map(String.init)
                guard f.count == 2, let i = Int(f[0]), let r = rig, i < r.rows.count else { return nil }
                return r.rows[i].control(f[1])
            }()
        case "film.animBreakup": fc?.animBreakupButton
        case "shots.animBreakup": sc?.animBreakupButton
        case "ai": AfterImageRetouch.open.last?.control(arg)
        case "view.measure": vp.controls.measureButton
        case "moods.tile": vp.controls.moods.tiles.first { $0.id == arg }?.button
        case "moods.roll": vp.controls.moods.rollButton
        case "moods.undo": vp.controls.moods.undoButton
        case "moods.seed": vp.controls.moods.seedField
        case "drawer.scene": vp.controls.sceneFold
        case "drawer.view": vp.controls.viewFold
        case "drawer.camera": vp.controls.look.cameraHead
        case "drawer.exposure": vp.controls.look.exposureHead
        case "drawer.look": vp.controls.lookFold
        case "paint.toggle": d.editor?.paintRow?.toggle
        case "paint.mode": d.editor?.paintRow?.mode
        case "paint.fill": d.editor?.paintRow?.fill
        case "paint.clearPart": d.editor?.paintRow?.clearPart
        case "paint.clearAll": d.editor?.paintRow?.clearAll
        case "view.markup": vp.controls.markupButton
        case "view.section": vp.controls.sectionButton
        case "view.sectionAxis": vp.controls.sectionAxis
        case "look.angles": vp.controls.look.angles
        case "look.views": vp.controls.look.views
        case "look.saveView": vp.controls.look.saveView
        case "look.lockView": vp.controls.look.lockView
        case "image.fold": vp.controls.look.image.fold
        case "image.aspect": vp.controls.look.image.aspect
        case "image.ratioW": vp.controls.look.image.ratioW
        case "image.ratioH": vp.controls.look.image.ratioH
        case "image.size": vp.controls.look.image.size
        case "image.w": vp.controls.look.image.w
        case "image.h": vp.controls.look.image.h
        case "image.lock": vp.controls.look.image.lock
        case "image.unit": vp.controls.look.image.unit
        case "image.dpi": vp.controls.look.image.dpi
        case "env.floorShadow": d.envDrawer?.floorShadow
        case "env.floorShadowField": d.envDrawer?.floorShadow.textField
        case "env.floorReflection": d.envDrawer?.floorReflection
        case "env.floorReflectionField": d.envDrawer?.floorReflection.textField
        case "view.region": vp.controls.regionButton
        case "view.guides": vp.controls.guidesSeg
        case "sheet.size": d.stillSheetOpen?.sizeSeg
        case "sheet.aspect": d.stillSheetOpen?.aspectSeg
        case "sheet.format": d.stillSheetOpen?.formatPop
        case "look.shift": vp.controls.look.shiftV
        case "look.shiftH": vp.controls.look.shiftH
        case "look.shiftField": vp.controls.look.shiftV.textField
        case "look.straighten": vp.controls.look.straighten
        case "look.fit": vp.controls.look.fit
        case "look.lens": vp.controls.look.lens
        case "look.lensChips": vp.controls.look.lensChips
        case "look.lensField": vp.controls.look.lens.textField
        case "look.quality": vp.controls.look.quality
        case "look.tone": vp.controls.look.tone
        case "look.bounces": vp.controls.look.bounces
        case "look.bounceField": vp.controls.look.bounceField
        case "look.denoise": vp.controls.look.denoise
        case "look.aperture": vp.controls.look.aperture
        case "look.focus": vp.controls.look.focus
        case "look.focusPick": vp.controls.look.focusPick
        case "look.exposure": vp.controls.look.exposure
        case "look.bloom": vp.controls.look.bloom
        case "look.aberration": vp.controls.look.aberration
        case "look.styleFold": vp.controls.look.styleFold
        case "look.whiteBalance": vp.controls.look.whiteBalance
        case "look.contrast": vp.controls.look.contrast
        case "look.saturation": vp.controls.look.saturation
        case "look.vignette": vp.controls.look.vignette
        case "look.sharpen": vp.controls.look.sharpen
        case "nav.gumball": vp.gumballButton
        case "anim.fold": vp.controls.animFold
        case "anim.key": vp.controls.animBox.keyButton
        case "anim.trackCamera": vp.controls.animBox.trackCamera
        case "anim.trackEase": vp.controls.animBox.trackEase
        case "anim.trackDome": vp.controls.animBox.trackDome
        case "anim.trackPart": vp.controls.animBox.trackPart
        case "anim.trackColour": vp.controls.animBox.trackColour
        case "anim.trackColours": vp.controls.animBox.trackColours
        case "anim.trackMaterial": vp.controls.animBox.trackMaterial
        case "anim.trackSteep": vp.controls.animBox.trackSteep
        case "anim.trackClear": vp.controls.animBox.trackClear
        case "anim.roll": vp.controls.animBox.roll
        case "anim.partTurn": vp.controls.animBox.partTurn
        case "anim.partX": vp.controls.animBox.partX
        case "anim.partY": vp.controls.animBox.partY
        case "anim.partZ": vp.controls.animBox.partZ
        case "film.denoise": d.filmCard?.denoiseButton
        case "anim.play": vp.controls.animBox.playButton
        case "anim.stop": vp.controls.animBox.stopButton
        case "anim.scrub": vp.controls.animBox.scrub
        case "anim.length": vp.controls.animBox.length
        case "anim.fps": vp.controls.animBox.fpsSeg
        case "anim.loop": vp.controls.animBox.loopBox
        case "anim.cam": AnimSettings.Cam(rawValue: arg).flatMap { vp.controls.animBox.camRadios[$0] }
        case "anim.shot": vp.controls.animBox.shotPop
        case "anim.ex": vp.controls.animBox.exBox
        case "anim.motion": vp.controls.animBox.motionBox
        case "anim.look": vp.controls.animBox.lookBox
        case "anim.renderAnim": vp.controls.animRenderButton
        case "anim.animBatch": vp.controls.animBatchButton
        case "anim.stillBatch": vp.controls.stillBatchButton
        case "stage.lighting": vp.controls.lightingButton
        case "stage.shots": vp.shotsStageButton
        case "stage.turntable": vp.turntableStageButton
        case "stage.render": vp.renderStillButton
        case "stage.film": vp.filmStageButton
        case "stage.motion": vp.motionStageButton
        case "motions.playAll": d.motionsCard?.playAllButton
        case "motions.stop": d.motionsCard?.stopButton
        case "motions.close": d.motionsCard?.closeButton
        case "motions.name", "motions.edit", "motions.solo", "motions.clip", "motions.fit", "motions.speed", "motions.offset", "motions.add",
             "motions.chipClip", "motions.chipN", "motions.chipUnit", "motions.chipBlend", "motions.chipLeft", "motions.chipRight", "motions.chipRemove":
            // motions.<field>:<row>[:<segment>]; the chip fields are motions.chipX:<row>:<chip>
            { () -> NSView? in
                guard let c = d.motionsCard, let i = Int(arg.split(separator: ":").first ?? ""), i < c.rows.count else { return nil }
                let r = c.rows[i]
                switch key {
                case "motions.name": return r.nameButton
                case "motions.edit": return r.editButton
                case "motions.solo": return r.soloButton
                case "motions.clip": return r.clipPopup
                case "motions.fit": return r.fitSeg
                case "motions.speed": return r.speed
                case "motions.add": return r.addButton
                case "motions.chipClip", "motions.chipN", "motions.chipUnit", "motions.chipBlend", "motions.chipLeft", "motions.chipRight", "motions.chipRemove":
                    let parts = arg.split(separator: ":")
                    guard parts.count > 1, let k = Int(parts[1]), k < r.chipViews.count else { return nil }
                    let cv = r.chipViews[k]
                    switch key {
                    case "motions.chipClip": return cv.popup
                    case "motions.chipN": return cv.countField
                    case "motions.chipUnit": return cv.unitButton
                    case "motions.chipBlend": return cv.blendField
                    case "motions.chipLeft": return cv.leftButton
                    case "motions.chipRight": return cv.rightButton
                    default: return cv.removeButton
                    }
                default: return r.offset
                }
            }()
        case "motion.solo": d.motionCard?.soloButton
        case "motion.rangeStart": d.motionCard?.rangeStart
        case "motion.rangeEnd": d.motionCard?.rangeEnd
        case "motion.clip": d.motionCard?.clipPopup
        case "motion.play": d.motionCard?.playButton
        case "motion.fit": d.motionCard?.fitSeg
        case "motion.scrub": d.motionCard?.scrub
        case "motion.speed": d.motionCard?.speed
        case "motion.offset": d.motionCard?.offset
        case "film.capture": fc?.captureButton
        case "film.clear": fc?.clearButton
        case "film.prev": fc?.prevButton
        case "film.next": fc?.nextButton
        case "film.delete": fc?.deleteButton
        case "film.timeline": fc?.timeline
        case "film.duration": fc?.duration
        case "film.durationField": fc?.duration.textField
        case "film.blurField": fc?.blur.textField
        case "animcard.blurField": rc?.blur.textField
        case "film.fps": fc?.fpsSeg
        case "film.preview": fc?.previewButton
        case "film.size", "animcard.size": rc?.sizeSeg
        case "film.aspect", "animcard.aspect": rc?.aspectSeg
        case "film.spp", "animcard.spp": rc?.sppSeg
        case "film.alpha", "animcard.alpha": rc?.alphaBox
        case "film.format", "animcard.format": rc?.formatSeg
        case "film.renderCard": fc?.renderButton
        case "film.render", "animcard.render": rc?.renderButton
        case "turn.renderCard": tc?.renderButton
        case "film.batch", "animcard.batch": rc?.batchButton
        case "film.info", "animcard.info": rc?.infoButton
        case "animcard.close": rc?.closeButton
        case "film.close": fc?.closeButton
        case "shots.mode": sc?.modeSeg
        case "shots.duration": sc?.duration
        case "shots.durationField": sc?.duration.textField
        case "shots.weight": sc?.weight
        case "shots.az0": sc?.az0
        case "shots.az1": sc?.az1
        case "shots.el0": sc?.el0
        case "shots.el1": sc?.el1
        case "shots.fov0": sc?.fov0
        case "shots.fov1": sc?.fov1
        case "shots.light": sc?.lightButton
        case "shots.scrub": sc?.scrub
        case "shots.preview": sc?.previewButton
        case "shots.moveRender", "shots.renderCard": sc?.moveRenderButton
        case "batch.addFilm": bd?.addFilmButton
        case "hud.pause": vp.stillPauseButton
        case "hud.stop": vp.stillStopButton
        case "tab.batch": d.tabs?.tabViews[3]
        case "tab.environment": d.tabs?.tabViews[0]
        case "tab.materials": d.tabs?.tabViews[1]
        case "tab.editor": d.tabs?.tabViews[2]
        case "sheet.render": d.stillSheetOpen?.renderButton
        case "sheet.batch": d.stillSheetOpen?.batchButton
        case "shots.tile": sc?.tiles[arg]
        case "shots.tileAt": Int(arg).flatMap { i in i < d.shotPresets.count ? sc?.tiles[d.shotPresets[i].id] : nil }
        case "shots.render": sc?.renderButton
        case "shots.save": sc?.saveButton
        case "shots.close": sc?.closeButton
        case "shots.target": sc?.targetPop
        case "shots.distance": sc?.distance
        case "shots.az": sc?.azimuth
        case "shots.el": sc?.elevation
        case "shots.fov": sc?.fov
        case "turn.duration": tc?.duration
                case "turn.pan": tc?.panButton
        case "turn.ease": tc?.easeButton
                                                case "turn.preview": tc?.previewButton
        case "turn.record": tc?.renderButton
        case "turn.close": tc?.closeButton
        case "editor.color": d.editor?.baseColorRow?.well
        case "label.add": d.editor?.labelRow?.add
        case "label.proj": d.editor?.labelRow?.proj
        case "label.finish": d.editor?.labelRow?.finish
        case "label.size": d.editor?.labelRow?.size
        case "label.sizeField": d.editor?.labelRow?.size.textField
        case "label.opacity": d.editor?.labelRow?.opacity
        case "label.opacityField": d.editor?.labelRow?.opacity.textField
        case "label.rotation": d.editor?.labelRow?.rotation
        case "label.rotationField": d.editor?.labelRow?.rotation.textField
        case "label.mode": d.editor?.labelRow?.mode
        case "label.momentField": d.editor?.labelRow?.moment.textField
        case "label.frameField": d.editor?.labelRow?.frameField
        case "label.key": d.editor?.labelRow?.keyBtn
        case "label.rateField": d.editor?.labelRow?.rate.textField
        case "label.pixelsField": d.editor?.labelRow?.pixels.textField
        case "label.stripeField": d.editor?.labelRow?.stripe.textField
        case "label.video": d.editor?.labelRow?.video
        case "label.round": d.editor?.labelRow?.round
        case "label.loop": d.editor?.labelRow?.loop
        case "label.glow": d.editor?.labelRow?.glow
        case "label.glowField": d.editor?.labelRow?.glow.textField
        case "label.offset": d.editor?.labelRow?.offset
        case "label.offsetField": d.editor?.labelRow?.offset.textField
        case "label.pick": d.editor?.labelRow?.pick
        case "label.remove": d.editor?.labelRow?.remove
        case "parts.label": { () -> NSView? in let f = arg.split(separator: ".").compactMap { Int($0) }; return f.count == 2 ? vp.parts.labelRow(f[0], f[1]) : nil }()
        case "parts.labelEye": { () -> NSView? in let f = arg.split(separator: ".").compactMap { Int($0) }; return f.count == 2 ? vp.parts.labelRow(f[0], f[1])?.eye : nil }()
        case "parts.labelDelete": { () -> NSView? in let f = arg.split(separator: ".").compactMap { Int($0) }; return f.count == 2 ? vp.parts.labelRow(f[0], f[1])?.delete : nil }()
        case "image.choose": d.editor?.imageRow?.choose
        case "image.clear": d.editor?.imageRow?.clear
        case "editor.pattern": d.editor?.patternRow?.popup
        case "map.rough.choose": d.editor?.roughMapRow?.choose
        case "map.rough.clear": d.editor?.roughMapRow?.clear
        case "map.normal.choose": d.editor?.normalMapRow?.choose
        case "map.normal.clear": d.editor?.normalMapRow?.clear
        case "image.mapping": d.editor?.mappingRow?.seg
        case "image.flip": d.editor?.mappingRow?.flip
        case "stage.import": vp.controls.importButton
        case "stage.addToScene": vp.controls.addToSceneBox
        case "stage.clear": vp.controls.clearButton
        case "stage.lookFold": vp.controls.lookFold
        case "stage.ab": vp.controls.abButton
        case "stage.lens": vp.controls.lensButton
        case "stage.looks": vp.controls.looksButton
        case "looks.capture": vp.controls.looks.captureButton
        case "looks.renderAll": vp.controls.looks.renderAllButton
        case "looks.row": Int(arg).flatMap { i in i < vp.controls.looks.rows.count ? vp.controls.looks.rows[i].applyButton : nil }
        case "stage.explodre": vp.controls.explodreButton
        case "stage.fili": vp.controls.filiBox
        case "stage.filiLines": vp.controls.filiLinesBox
        case "stage.filiCrease": vp.controls.filiCreaseBox
        case "stage.filiMembrane": vp.controls.filiMembraneBox
        case "ex.spread": vp.controls.explodre.spread
        case "ex.spreadField": vp.controls.explodre.spread.textField
        case "ex.pattern": vp.controls.explodre.pattern
        case "ex.order": vp.controls.explodre.order
        case "ex.feel": vp.controls.explodre.feel
        case "ex.turn": vp.controls.explodre.turn
        case "ex.turnField": vp.controls.explodre.turn.textField
        case "ex.opens": vp.controls.explodre.opens
        case "lens.apply": vp.lens?.panel.applyButton
        case "lens.discard": vp.lens?.panel.discardButton
        case "lens.swap": vp.lens?.panel.swapButton
        case "lens.magnify": vp.lens?.panel.magnify
        case "lens.clearMaterial": vp.lens?.panel.materialChip.clear
        case "lens.clearEnvironment": vp.lens?.panel.environmentChip.clear
        case "stage.export": vp.controls.exportButton
        case "export.save": d.exportCard?.saveButton
        case "export.load": d.exportCard?.loadButton
        case "export.share": d.exportCard?.shareButton
        case "env.bgColor": d.envDrawer?.bgWell
        case "export.glb": d.exportCard?.glbButton
        case "ab.capture": (vp.card as? ABHud)?.captureButton
        case "ab.cancel": (vp.card as? ABHud)?.cancelButton
        case "ab.close": vp.compareView?.closeButton
        case "parts.row": Int(arg).flatMap { vp.parts.row(for: $0)?.label }
        case "parts.eye": Int(arg).flatMap { vp.parts.row(for: $0)?.eye }
        case "parts.hold": (d.partNames.firstIndex(of: arg) ?? Int(arg)).flatMap { vp.parts.row(for: $0)?.hold }
        case "parts.group": vp.parts.groupRows.first { $0.group.name == arg }?.disclosure
        case "parts.collapse": vp.parts.collapseButton
        case "parts.show": vp.parts.showButton
        case "main.collapse": vp.controls.collapseButton
        case "main.show": vp.controls.showButton
        case "tabs.reopen": d.tabs?.reopen
        case "batch.add": bd?.addButton
        case "batch.start": bd?.startButton
        case "photo.match": d.envDrawer?.photoMatch
        case "photo.lock": d.envDrawer?.photoLock
        case "batch.finish": bd?.finishButton
        case "batch.retry": try row { bd?.retryButtons[$0] }
        case "batch.clear": bd?.clearButton
        case "batch.budget": bd?.budgetBox
        case "batch.budgetHours": bd?.budget
        case "batch.W": try row { bd?.rowControls[$0]?.w }
        case "batch.H": try row { bd?.rowControls[$0]?.h }
        case "batch.SPP": try row { bd?.rowControls[$0]?.spp }
        case "batch.up": try row { bd?.rowControls[$0]?.up }
        case "batch.down": try row { bd?.rowControls[$0]?.down }
        case "batch.remove": try row { bd?.rowControls[$0]?.remove }
        case "editor": d.editor.flatMap { Self.view(id: arg, in: $0) }
        default: d.helpControl(name)
        }
        guard let v else { throw TestError("no control \(name)") }
        return v
    }

    /// The descendant of `v` whose identifier is `id`.
    static func view(id: String, in v: NSView) -> NSView? {
        if v.identifier?.rawValue == id { return v }
        for s in v.subviews { if let f = view(id: id, in: s) { return f } }
        return nil
    }

    /// Where a control is pressed: a segment's own center for "<seg>:<index>" (equal-width segments), else the center.
    private func point(_ v: NSView, _ name: String) throws -> NSPoint {
        if let s = v as? NSSegmentedControl, let i = name.split(separator: ":").last.flatMap({ Int($0) }) {
            guard i < s.segmentCount else { throw TestError("no segment \(i)") }
            let ws = (0 ..< s.segmentCount).map { s.width(forSegment: $0) }
            if !ws.contains(0) {
                // fixed widths: the segment's center, the spare width shared evenly
                let spare = (s.bounds.width - ws.reduce(0, +)) / CGFloat(s.segmentCount)
                let x0 = ws.prefix(i).reduce(0, +) + spare * CGFloat(i)
                return s.convert(NSPoint(x: x0 + (ws[i] + spare) / 2, y: s.bounds.midY), to: nil)
            }
            let w = s.bounds.width / CGFloat(s.segmentCount)
            return s.convert(NSPoint(x: w * (CGFloat(i) + 0.5), y: s.bounds.midY), to: nil)
        }
        return center(v)
    }

    /// The open lens's center in window coordinates.
    private func lensCenter(_ d: Document) throws -> NSPoint {
        guard let vp = d.viewport, let l = vp.lens else { throw TestError("no lens open") }
        return vp.convert(l.center, to: nil)
    }

    private func material(_ a: [String: Any]) throws -> Int {
        guard let n = a["name"] as? String, let i = Swatches.shared.catalog?.index(named: n) else { throw TestError("no material \(a["name"] ?? "")") }
        return i
    }

    /// The rank-th largest part on screen (Floor excluded) and the view point of its pixel nearest the region's centroid.
    /// A point on the part ranked `rank` by coverage: its pixel nearest the centroid, or with `aside`, the pixel 85% of
    /// the way along the part's own pixels in the centroid's rows (off-center, still on the part).
    private func partPoint(_ d: Document, rank: Int, aside: Bool = false, part: Int? = nil) async throws -> (Int, NSPoint) {
        guard let vp = d.viewport, let r = vp.renderer else { throw TestError("no viewport") }
        try await waitUntil(60, "a frame at rest") { vp.hasFrame && !vp.isMoving }
        let ids = r.idSnapshot(), w = r.width
        var count: [UInt32: Int] = [:], sx: [UInt32: Double] = [:], sy: [UInt32: Double] = [:]
        for (k, id) in ids.enumerated() where id != 0 && Int(id) != r.scene.groundPart + 1 {
            count[id, default: 0] += 1; sx[id, default: 0] += Double(k % w); sy[id, default: 0] += Double(k / w)
        }
        var ranked = count.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
        if let part { ranked = ranked.filter { Int($0.key) == part + 1 }; guard !ranked.isEmpty else { throw TestError("part \(part) is not on screen") } }
        let rank = part == nil ? rank : 0
        guard rank < ranked.count else { throw TestError("fewer than \(rank + 1) parts on screen") }
        let id = ranked[rank].key, n = Double(ranked[rank].value)
        let cx = sx[id]! / n, cy = sy[id]! / n
        var best = -1, bd = Double.infinity
        for (k, v) in ids.enumerated() where v == id {
            let dx = Double(k % w) - cx, dy = Double(k / w) - cy
            if dx * dx + dy * dy < bd { bd = dx * dx + dy * dy; best = k }
        }
        if aside {
            let band = ids.indices.filter { ids[$0] == id && abs(Double($0 / w) - cy) <= 1.5 }.sorted { $0 % w < $1 % w }
            if band.count >= 4 { best = band[Int(Double(band.count - 1) * 0.85)] }
        }
        guard best >= 0, let pt = vp.point(atPixel: best % w, best / w) else { throw TestError("no pixel") }
        return (Int(id) - 1, pt)
    }

    /// Closes the undo group an edit opened (as the end of an event pass does), then waits for the first
    /// frame traced after it and records its time.
    private func afterEdit(_ d: Document, _ rec: inout [String: Any], closeGroup: Bool = true) async throws {
        guard let vp = d.viewport else { throw TestError("no viewport") }
        if closeGroup, let e = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0,
                                                  windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0) {
            NSApp.postEvent(e, atStart: false)
        }
        try await waitUntil(30, "the first frame after the edit") { vp.lastApplyMs != nil }
        try await Task.sleep(nanoseconds: 100_000_000)
        rec["applyMs"] = vp.lastApplyMs
        rec["edited"] = d.isDocumentEdited
    }

    /// Ends the undo group an action opened, as the end of a real event's pass through the app does (synthesized
    /// events sent to a window never reach the app's event loop).
    /// After a send: the window it landed in is the script's document, ready; what it shows is recorded.
    private func linkSettled(_ rec: inout [String: Any], docs0: Int, refused: Bool) async throws {
        rec["refused"] = refused
        rec["lastRefusal"] = LinkRouter.lastRefusal ?? ""
        rec["docs"] = NSDocumentController.shared.documents.count
        rec["newWindow"] = NSDocumentController.shared.documents.count > docs0
        if refused { if let d = current { rec["parts"] = d.partNames }; return }
        let target = NSDocumentController.shared.documents.compactMap { $0 as? Document }.first { $0.pendingLink == nil && $0.linkId != nil && $0.isReady }
            ?? NSDocumentController.shared.documents.last as? Document
        guard let d = target else { throw TestError("no window took the send") }
        current = d
        try await waitUntil(120, "the linked scene") { d.isReady && d.imports == 0 && d.linkId != nil }
        try await ready(d)
        closeUndoGroup()
        rec["parts"] = d.partNames
        rec["message"] = d.sceneMessage ?? d.lastSceneMessage ?? ""
        rec["fileURL"] = d.fileURL?.path ?? ""
        rec["linkId"] = d.linkId ?? ""
    }

    nonisolated(unsafe) private static var firstWindowSize: NSSize?

    func closeUndoGroup() {
        if let e = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0,
                                      windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0) { NSApp.postEvent(e, atStart: false) }
    }

    /// The name field of the save sheet the last action opened on the document's window; cancels it.
    func takePanelName(_ d: Document) async throws -> String {
        guard let w = d.windowControllers.first?.window else { throw TestError("no window") }
        var panel: NSSavePanel?
        try await waitUntil(10, "the save sheet") { panel = w.attachedSheet as? NSSavePanel; return panel != nil }
        let name = panel!.nameFieldStringValue
        w.endSheet(panel!, returnCode: .cancel)
        try await Task.sleep(nanoseconds: 200_000_000)
        return name
    }

    /// paintState's record: per part, triangles with any coverage and their total; corners painted that face away from
    /// the camera (the far wall the brush must never reach); whether the kernel reads paint.
    private func paintStateRecord() -> [String: Any] {
        guard let d = current, let vp = d.viewport, let r = vp.renderer, let cam = vp.camera else { return [:] }
        var rec: [String: Any] = ["active": r.scene.paintActive, "on": d.paintOn]
        var covered: [Int] = [], total: [Int] = [], away = 0
        let F = r.scene.paintActive ? (try? r.scene.paintFloats()) : nil
        for pi in 0 ..< r.scene.partCount {
            guard pi != r.scene.groundPart, let idx = d.paintIndex(pi) else { covered.append(0); total.append(0); continue }
            var n = 0
            if let F {
                for (k, t) in idx.tris.enumerated() {
                    var any = false
                    for c in 0 ..< 3 where F[t * 12 + c * 4 + 3] > 0.01 {
                        any = true
                        let q = idx.pos[k * 3 + c], nv = idx.nrm[k * 3 + c]
                        let toEye = simd_normalize(SIMD3<Float>(Float(cam.position.x), Float(cam.position.y), Float(cam.position.z)) - q)
                        if simd_dot(nv, toEye) < -0.2 { away += 1 }
                    }
                    if any { n += 1 }
                }
            }
            covered.append(n); total.append(idx.tris.count)
        }
        rec["covered"] = covered; rec["total"] = total; rec["away"] = away
        // per part: painted area (each triangle's area times its corners' mean coverage) and that area's centroid
        var area: [Double] = [], centroid: [[Double]] = []
        for pi in 0 ..< r.scene.partCount {
            guard let F, pi != r.scene.groundPart, let idx = d.paintIndex(pi) else { area.append(0); centroid.append([0, 0, 0]); continue }
            var A = 0.0, C = SIMD3<Double>.zero
            for (k, t) in idx.tris.enumerated() {
                let cov = Double(F[t * 12 + 3] + F[t * 12 + 7] + F[t * 12 + 11]) / 3
                guard cov > 0 else { continue }
                let p0 = SIMD3<Double>(idx.pos[k * 3]), p1 = SIMD3<Double>(idx.pos[k * 3 + 1]), p2 = SIMD3<Double>(idx.pos[k * 3 + 2])
                let a = simd_length(simd_cross(p1 - p0, p2 - p0)) / 2 * cov
                A += a; C += (p0 + p1 + p2) / 3 * a
            }
            area.append(A); centroid.append(A > 0 ? [C.x / A, C.y / A, C.z / A] : [0, 0, 0])
        }
        rec["area"] = area; rec["centroid"] = centroid
        return rec
    }

    /// placeState's record: where the parts stand (placements, bounds, the floor, the gumball, the lights, the look).
    private func shiftSetup(_ a: [String: Any]) throws {
        let d = try doc()
        guard let vp = d.viewport, var c = vp.camera, let bx = d.exPartBox(0, atSpread: nil) else { throw TestError("no camera or part") }
        let el = (a["elevation"] as? Double ?? 30) * .pi / 180, az = (a["azimuth"] as? Double ?? 35) * .pi / 180
        let ctr = (bx.mn + bx.mx) / 2, r = simd_length(bx.mx - bx.mn) * (a["distance"] as? Double ?? 1.6)
        c.target = ctr; c.fovDegrees = a["fov"] as? Double ?? 42; c.shift = .zero
        c.position = ctr + SIMD3(cos(el) * sin(az), sin(el), cos(el) * cos(az)) * r
        vp.camera = c
    }

    /// gate shift: the live camera and its shift, the panel's fields, the guides shown, the first part's box corners
    /// through the stage's projection in the safe box's NDC (y up), the subject's extent there, the film keys' shifts
    /// and the film's shift at `filmAt`. `guides` sets View › Composition Guides first.
    private func shiftStateRecord(_ a: [String: Any]) throws -> [String: Any] {
        let d = try doc()
        guard let vp = d.viewport, let c = vp.camera else { throw TestError("no camera") }
        if let g = a["guides"] as? String { d.setSafeGuides(g) }
        var rec: [String: Any] = [:]
        rec["camera"] = [c.position.x, c.position.y, c.position.z, c.target.x, c.target.y, c.target.z, c.fovDegrees]
        rec["shift"] = [c.shift.x, c.shift.y]
        let lk = vp.controls.look
        rec["fields"] = [lk.shiftH.textField.doubleValue, lk.shiftV.textField.doubleValue]
        rec["guides"] = vp.safeGuidesShown
        let H = Double(vp.bounds.height)
        let box = vp.safeBoxRect.map { CGRect(x: $0.minX, y: H - $0.maxY, width: $0.width, height: $0.height) } ?? vp.bounds
        if let bx = d.exPartBox(0, atSpread: nil) {
            rec["corners"] = (0 ..< 8).compactMap { k -> [Double]? in
                let q = SIMD3(k & 1 != 0 ? bx.mx.x : bx.mn.x, k & 2 != 0 ? bx.mx.y : bx.mn.y, k & 4 != 0 ? bx.mx.z : bx.mn.z)
                guard let p = vp.viewPoint(q) else { return nil }
                return [(Double(p.x) - box.minX) / box.width * 2 - 1, (Double(p.y) - box.minY) / box.height * 2 - 1]
            }
        }
        rec["extent"] = exExtent(d)
        rec["keys"] = d.filmKeys.map { [$0.look.camera.shift.x, $0.look.camera.shift.y] }
        if let p = a["filmAt"] as? Double, let l = FilmTrack.look(d.filmKeys, at: p, floorY: d.groundY + OrbitCamera.floorEps) {
            rec["filmShift"] = [l.camera.shift.x, l.camera.shift.y]
        }
        return rec
    }

    private func placeStateRecord(_ a: [String: Any]) throws -> [String: Any] {
        var rec: [String: Any] = [:]
        // where the parts stand: placements, bounds, the floor, the gumball
        let d = try doc()
        guard let vp = d.viewport, let r = vp.renderer else { throw TestError("no renderer") }
        rec["groundY"] = d.groundY
        rec["boxes"] = d.partBoxes.map { b -> [Double] in b.map { [$0.mn.x, $0.mn.y, $0.mn.z, $0.mx.x, $0.mx.y, $0.mx.z] } ?? [] }
        rec["shown"] = (0 ..< r.scene.partCount).map { i -> [Double] in
            guard let b = r.scene.shownBounds(part: i) else { return [] }
            return b.mn.map(Double.init) + b.mx.map(Double.init)
        }
        var placed: [String: [Double]] = [:]
        for (pi, m) in d.placements { placed["\(pi)"] = (0 ..< 4).flatMap { c in (0 ..< 4).map { row in m[c][row] } } }
        rec["placed"] = placed
        rec["partCount"] = r.scene.partCount
        rec["selected"] = vp.selectedPart
        rec["mmPerUnit"] = d.mmPerUnit; rec["mmSource"] = d.mmSource
        rec["settling"] = d.settling
        rec["rough"] = (0 ..< r.scene.partCount).map { d.effectiveRecord($0)?.num("rough", -1) ?? -1 }
        rec["links"] = (0 ..< r.scene.partCount).map { d.partLink[$0] ?? "" }
        let lb = d.lightBounds()
        rec["lights"] = d.lights.map { l -> [Double] in let p = LightRig.worldPos(l, lb); return [p.x, p.y, p.z, l.on ? 1 : 0] }
        rec["lightPick"] = { switch d.lightPick { case .one(let i)?: return i; case .all?: return -1; case nil: return -2 } }()
        rec["lightRows"] = vp.parts.lightRows.map(\.light.name)
        rec["aimed"] = d.ex.solved.map { S in S.sol.filter { $0.value.authored }.map(\.key).sorted() } ?? []
        rec["spread"] = d.ex.motion.spread
        let lk = d.look
        rec["look"] = ["exposure": lk.exposure, "bounces": lk.bounces, "denoise": lk.denoise, "aperture": lk.aperture, "focusBias": lk.focusBias,
                       "focusAbs": lk.focusAbs ?? -1, "bloom": lk.bloom, "spread": lk.spread, "aberration": lk.aberration,
                       "style": lk.style.dictionary,
                       "quality": lk.quality ?? "", "samples": d.stillSettings.samples, "frameFit": d.frameFit, "fit": d.fitPick ?? "",
                       "fov": vp.camera?.fovDegrees ?? 0, "lensChip": vp.controls.look.lensChips.selectedSegment, "focusArmed": d.focusArmed, "envSlug": d.env.slug,
                       "measurePts": d.measurePts.count, "measureMM": d.measurePts.count == 2 ? simd_distance(d.measurePts[0], d.measurePts[1]) * d.mmPerUnit : -1,
                       "measureText": d.measureOn ? d.measureText() : "",
                       "sectionShown": !vp.controls.sectionButton.isHiddenOrHasHiddenAncestor && !vp.controls.sectionButton.isHidden,
                       "sectionWords": [45, 46, 47].map { Double(r.lookWord($0)) }] as [String: Any]
        if let g = d.gumball {
            rec["gumball"] = ["on": g.on, "parts": g.parts, "pivot": g.pivot.map { [$0.x, $0.y, $0.z] } ?? [], "button": vp.gumballButton?.lit ?? false] as [String: Any]
        }
        if let pi = a["settleProbe"] as? Int {
            // the solve again where the body rests: a body at rest tips no more
            let soups = d.bodyParts(pi).map { r.scene.restSoup(part: $0).pos }
            let m = Settle.mass(soups)
            let st = Settle.solve(Settle.candidates(soups, m), com: m.com, floorY: d.groundY, size: m.size)
            rec["probe"] = ["tips": st.count - 1, "fall": { if case .fall(let y) = st[0] { return y }; return 0 }(), "size": m.size] as [String: Any]
        }
        return rec
    }

    private func describe(_ d: Document) -> [String: Any] {
        var o: [String: Any] = ["displayName": d.displayName ?? "", "windowTitle": (try? window(d))?.title ?? "", "fileType": d.fileType ?? "", "edited": d.isDocumentEdited]
        if let u = d.fileURL { o["fileURL"] = u.path }
        if let n = d.importedName { o["importedName"] = n }
        if let vp = d.viewport {
            o["spp"] = vp.spp
            if let r = vp.renderer {
                o["triangles"] = r.scene.triangleCount
                o["renderer"] = "\(ObjectIdentifier(r).hashValue)"
                o["partWords"] = (0 ..< r.scene.partCount).map { Int(r.scene.partWord($0)) }
            }
            o["selected"] = vp.selectedPart
            o["flash"] = vp.flashText ?? ""
            if let um = d.undoManager { o["undo"] = ["name": um.undoActionName, "canUndo": um.canUndo, "canRedo": um.canRedo] }
            let e = d.env
            var env: [String: Any] = ["slug": e.slug, "rot": e.rot, "intensity": e.intensity, "visible": e.visible, "height": e.height,
                                      "hasRecipe": e.hdriRecipe != nil, "settled": d.environmentSettled]
            if let r = vp.renderer { env["words"] = r.environmentWords.map { Int($0) } }
            if let ed = d.envDrawer { env["drawer"] = ed.envState == e; env["drawerRot"] = ed.sliderControl("rot")?.doubleValue ?? -1 }
            o["env"] = env
            o["partNames"] = d.partNames
            o["partX"] = d.partBoxes.map { b -> [Double] in b.map { [$0.mn.x, $0.mx.x] } ?? [] }
            o["lights"] = d.lights.count
            o["bgColor"] = d.bgColor
            o["retouchWindows"] = AfterImageRetouch.open.count
            o["keys"] = d.filmKeys.count
            o["status"] = vp.statusText
            o["addToScene"] = d.addToScene
            o["visible"] = (0 ..< (vp.renderer?.scene.partCount ?? 0)).map { d.isPartVisible($0) }
            if let ed = d.editor {
                o["editor"] = ["part": d.editorPart, "hidden": ed.isHidden, "title": ed.part >= 0 && ed.part < d.partNames.count ? d.partNames[ed.part] : "",
                               "rough": d.editorPart >= 0 ? (d.editableRecord(d.editorPart)?.num("rough", 0.4) ?? -1) : -1,
                               "previewCount": Swatches.shared.previewCount]
            }
            o["overrides"] = d.overrides.keys.sorted()
            o["assignments"] = Dictionary(uniqueKeysWithValues: d.assignments.map { ("\($0.key)", $0.value) })
            if let c = vp.camera {
                o["camera"] = ["pos": [c.position.x, c.position.y, c.position.z], "tgt": [c.target.x, c.target.y, c.target.z], "fov": c.fovDegrees]
            }
        }
        return o
    }
}

extension NSEvent {
    /// Swapped in for NSEvent.pressedMouseButtons in script runs (TestScript.installPressedButtons).
    @objc class func rendreScriptPressedMouseButtons() -> Int { TestScript.pressedButtons }
}

/// The NSDraggingInfo a drag session hands its destination, for a script's swatch drag.
@MainActor
final class ScriptDraggingInfo: NSObject, @preconcurrency NSDraggingInfo {
    let draggingPasteboard: NSPasteboard
    let draggingDestinationWindow: NSWindow?
    let draggingSource: Any?
    var location = NSPoint.zero
    init(pasteboard: NSPasteboard, window: NSWindow, source: Any) { draggingPasteboard = pasteboard; draggingDestinationWindow = window; draggingSource = source }
    var draggingSourceOperationMask: NSDragOperation { .copy }
    var draggingLocation: NSPoint { location }
    var draggedImageLocation: NSPoint { location }
    var draggedImage: NSImage? { nil }
    var draggingSequenceNumber: Int { 1 }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    var draggingFormation: NSDraggingFormation { get { .default } set {} }
    var animatesToDestination: Bool { get { false } set {} }
    var numberOfValidItemsForDrop: Int { get { 1 } set {} }
    func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions = [], for view: NSView?, classes: [AnyClass],
                                searchOptions: [NSPasteboard.ReadingOptionKey: Any] = [:], using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func resetSpringLoading() {}
}

/// Reads and answers the quit's save sheet from a timer (the quit holds the main queue; run-loop timers still fire).
@MainActor
final class QuitSheetWatch: NSObject {
    let window: NSWindow, answer: String, t0 = Date()
    var rec: [String: Any], prior: [[String: Any]]
    let write: (Bool, [[String: Any]]) -> Void
    init(window: NSWindow, answer: String, rec: [String: Any], prior: [[String: Any]], write: @escaping (Bool, [[String: Any]]) -> Void) {
        self.window = window; self.answer = answer; self.rec = rec; self.prior = prior; self.write = write
    }
    @objc func tick(_ tm: Timer) {
        guard let sh = window.attachedSheet else {
            if Date().timeIntervalSince(t0) > 5 { tm.invalidate(); rec["ok"] = false; rec["error"] = "no save sheet"; write(false, prior + [rec]); exit(1) }
            return
        }
        tm.invalidate()
        func buttons(_ v: NSView) -> [NSButton] { ((v as? NSButton).map { [$0] } ?? []) + v.subviews.flatMap(buttons) }
        func texts(_ v: NSView) -> [String] { ((v as? NSTextField).map { [$0.stringValue] } ?? []) + v.subviews.flatMap(texts) }
        let bs = sh.contentView.map(buttons) ?? []
        rec["sheet"] = true
        rec["buttons"] = bs.map(\.title).filter { !$0.isEmpty }
        rec["texts"] = sh.contentView.map(texts) ?? []
        let b = bs.first { $0.title == answer || $0.title.replacingOccurrences(of: "'", with: "’") == answer }
        rec["ok"] = b != nil
        if b == nil { rec["error"] = "no \(answer) button" }
        write(b != nil, prior + [rec])
        if let b { b.performClick(nil) } else { exit(1) }
    }
}

extension NSView {
    /// Every view under this one, depth first.
    func descendants() -> [NSView] { subviews + subviews.flatMap { $0.descendants() } }
}
