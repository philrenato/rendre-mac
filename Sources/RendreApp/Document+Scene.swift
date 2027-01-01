import AppKit
import UniformTypeIdentifiers
import RendreDoc
import RendreScene
import RendreShared

/// SCENE: Import…, Add to scene, Clear scene, and the parts' visibility. A scene change writes the whole live
/// document (materials, studio, rig, queue, keys) to a file, composes the next scene from it and loads that file,
/// so the stage is rebuilt by the same path that opens a document. Its undo step loads the state written just
/// before it; every state lives on disk in `sceneDir`, nothing is held in memory.
extension Document {
    /// A script run's answer to Import…'s open panel.
    nonisolated(unsafe) static var scriptImportURL: URL?
    /// A script run's answer to the same-name question: "update", "append" or "cancel".
    nonisolated(unsafe) static var scriptUpdateAnswer: String?

    enum ImportMode { case replace, append, update }

    /// rt.maxDim: an import's longest span on the stage.
    nonisolated static let stageSpan: Float = 1.6

    var window: NSWindow? { windowControllers.first?.window }

    /// A scene can change only while nothing renders from it and no comparison holds the camera.
    var canSwapScene: Bool { isReady && !jobRunning && abPhase == .idle }

    /// A long job holds the stage (a still, a movie or its preview, a batch, paused or not, a contact sheet): another
    /// one waits, since each puts its own look, camera and transparency on the window while it runs.
    /// What a person may not start another job over: a job, or HDRI Edit open (a job's looks would change the dome under it).
    var stageBusy: Bool { jobRunning || (hdriEditor != nil && !Self.mutated("hdriAllowsJobs")) }

    var jobRunning: Bool {
        stillJob != nil || movieRecording || filmPreviewing || (!Self.mutated("jobsOverlap") && (batchRunning || contactRunning))
    }

    /// A render is under way, so the view stays where it started: a still, a movie being written, a batch that isn't paused, a contact sheet.
    /// A film preview plays and can be left at any time, so it does not hold the view.
    var viewHeldForJob: Bool {
        !Self.mutated("viewMovesDuringRender") && (stillJob != nil || movieRecording || (batchRunning && !batchPaused) || contactRunning)
    }

    var hasImports: Bool { importTriangles > 0 }

    // MARK: Import…

    @objc func importModel(_ sender: Any?) {
        guard canSwapScene, let w = window else { return }
        if let u = Self.scriptImportURL { importFile(u); return }
        let p = NSOpenPanel()
        p.allowedContentTypes = SceneSource.meshExtensions.sorted().compactMap { UTType(filenameExtension: $0) }
        p.allowsMultipleSelection = false
        p.message = addToScene ? "The model lands beside what’s on the stage." : "The model replaces what’s on the stage."
        p.beginSheetModal(for: w) { [weak self] r in
            MainActor.assumeIsolated {
                guard r == .OK, let u = p.url else { return }
                self?.importFile(u)
            }
        }
    }

    @objc func toggleAddToScene(_ sender: Any?) {
        addToScene.toggle()
        viewport?.controls.addToSceneBox.state = addToScene ? .on : .off
    }

    /// rtImportFromBlob → rtPlaceImport: a file with the stage's own name asks Update or Append; otherwise Add to
    /// scene appends and its absence replaces.
    /// `preread`: the file as a first pass read it (a restart reads it once).
    func importFile(_ url: URL, mode forced: ImportMode? = nil, preread: RendreDocument? = nil) {
        guard canSwapScene, imports == 0, let vp = viewport else {
            if preread != nil { viewport?.flash("\(url.lastPathComponent) wasn’t added: the stage got busy while it was read.", seconds: 5) }
            return
        }
        // the reads, the merge and the two scene files are written off the main thread; the swap itself is the load
        let look: Data, back: URL, to: URL
        do { look = try composedLook(); back = try sceneFile(); to = try sceneFile() } catch {
            vp.flash("Import failed: \(error)", seconds: 6); return
        }
        let src = sourceURL, wantAppend = addToScene && !Self.mutated("importIgnoresAppend"), had = hasImports, cur0 = importedName
        let gen = lookGeneration
        imports += 1
        vp.showProgress("Reading \(url.lastPathComponent)…", fraction: 0.3)
        let me = Unchecked(self)
        DispatchQueue.global(qos: .userInitiated).async {
            var read: RendreDocument?
            let r = Result { () -> (ask: String?, note: String, mode: ImportMode) in
                let incoming = try preread ?? SceneSource.document(from: url)
                read = incoming
                let name = incoming.importedName ?? FileNaming.importedName(fromFile: url.lastPathComponent)
                var mode = forced ?? (wantAppend ? .append : .replace)
                if forced == nil, had, let cur = cur0, cur.lowercased() == name.lowercased() { return (name, "", mode) }
                if !had && mode != .replace { mode = .replace }
                let cur = try RendreDocument.load(data: try Document.saved(look: look, over: src))
                try cur.data().write(to: back)
                let note = try Document.merge(incoming, into: cur, name: name, url: url, mode: mode)
                try cur.data().write(to: to)
                return (nil, note, mode)
            }
            let kept = Unchecked(read)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let doc = me.value
                    doc.imports -= 1
                    doc.viewport?.showProgress(nil)
                    switch r {
                    case .failure(let e): doc.viewport?.flash("Import failed: \(e)", seconds: 6)
                    case .success(let o):
                        if let ask = o.ask { doc.askUpdate(ask) { [weak doc] m in doc?.importFile(url, mode: m) }; return }
                        // an edit while the file was read: the merge starts over from the window as it is now
                        if doc.lookGeneration != gen, !Self.mutated("importKeepsStartLook") {
                            try? FileManager.default.removeItem(at: back); try? FileManager.default.removeItem(at: to)
                            doc.importFile(url, mode: o.mode, preread: kept.value); return
                        }
                        doc.autoMotionPending = kept.value?.parts.contains { $0.raw[RigRecord.key] != nil || $0.raw[ClipRecord.key] != nil } == true
                        doc.commitSwap(to: to, back: back, actionName: o.mode == .update ? "Update Model" : "Import", message: o.note)
                    }
                }
            }
        }
    }

    /// The incoming model merged into the current scene as `mode` says (rtPlaceImport, _rtMergeImportedParts); the
    /// line the swap shows.
    nonisolated static func merge(_ incoming: RendreDocument, into cur: RendreDocument, name: String, url: URL, mode: ImportMode) throws -> String {
        cur.scene["explodre"] = nil   // a solve names parts by index; the next scene re-solves (rtExReset)
        let imports = cur.parts.filter { $0.src == "import" }, rest = cur.parts.filter { $0.src != "import" }
        var added = incoming.parts
        SceneSource.mergeTextures(into: cur, from: incoming, parts: &added)
        var note: String
        let tris = incoming.totalTriangles
        let withMats = incoming.parts.contains { $0.matOverride != nil }
        var brought: [String] = []
        switch mode {
        case .replace:
            cur.parts = added + rest
            if let g = incoming.scene["groups"] { cur.scene["groups"] = g }
            cur.scene[RhinoLink.key] = nil   // a model put in place of the linked one ends the link
            cur.scene["mm"] = incoming.scene["mm"]
            brought = (withMats ? ["its materials"] : []) + SceneSource.mergeExtras(into: cur, from: incoming, append: false, dx: 0)
            note = "\(url.lastPathComponent) — \(Self.kTris(tris)) triangles, auto-scaled & framed\(brought.isEmpty ? "" : ", with " + brought.joined(separator: ", "))."
        case .append:
            // beside the parts already here: +X of their extent, a gap of 0.15 of the stage span, same floor
            var exMax = -Float.infinity, nwMin = Float.infinity
            for p in imports { if let v = p.mesh?.positions.values { var i = 0; while i < v.count { exMax = max(exMax, v[i]); i += 3 } } }
            for p in added { if let v = p.mesh?.positions.values { var i = 0; while i < v.count { nwMin = min(nwMin, v[i]); i += 3 } } }
            let dx = exMax + Self.stageSpan * 0.15 - nwMin
            for k in added.indices {
                guard var v = added[k].mesh?.positions.values else { continue }
                var i = 0; while i < v.count { v[i] += dx; i += 3 }
                added[k].mesh?.positions.values = v
                // a part that is posed again (a rig, a clip) keeps its place beside the model
                for key in [RigRecord.key, ClipRecord.key] where !mutated("appendClipHome") {
                    guard var rec = added[k].raw[key]?.object, var x = rec["xform"]?.object else { continue }
                    x["dx"] = .num((x["dx"]?.double ?? 0) + Double(dx)); rec["xform"] = .object(x); added[k].raw[key] = .object(rec)
                }
                if added[k].raw[ExactRecord.key] != nil { added[k].raw[ExactRecord.key] = ExactRecord.shifted(added[k].raw[ExactRecord.key], dx: Double(dx)) }
            }
            cur.parts = imports + added + rest
            if let g = incoming.scene["groups"]?.object {
                var all = cur.scene["groups"]?.object ?? JSONObject()
                for (k, v) in g.entries { all[k] = v }
                cur.scene["groups"] = .object(all)
            }
            cur.scene["mm"] = incoming.scene["mm"]
            brought = SceneSource.mergeExtras(into: cur, from: incoming, append: true, dx: Double(dx))
            note = "Added \(url.lastPathComponent) beside the model — \(Self.kTris(tris)) triangles\(brought.isEmpty ? "" : ", with " + brought.joined(separator: ", "))."
        case .update:
            // _rtMergeImportedParts: geometry swapped part by part (by Rhino id, else by name), everything tuned on a
            // matched part kept, new parts added as the import dresses them, parts the file no longer holds dropped
            let m = updateParts(imports, with: added, unmatched: .drop)
            cur.parts = m.parts + rest
            note = "Updated \(url.lastPathComponent) — \(m.words)."
        }
        cur.camera = nil
        cur.importedName = name
        cur.scene["mm"] = incoming.scene["mm"]
        if let n = incoming.importNote { note += " " + n }
        return note
    }

    /// What an update does with an existing import the incoming file did not match: drop it (an ordinary Update), drop
    /// it only when it carries a Rhino id (a linked send of everything: a part added by hand stays), or keep it (a
    /// linked send of some objects).
    enum Unmatched { case drop, dropWithRid, keep }

    /// Which existing import each incoming part updates (nil: a new part). By Rhino id first; by name only when one of
    /// the two has no id (a scene saved before ids still updates by name, two parts that both carry ids never pair by
    /// name). Each existing part is taken once. Red updateMatchesByName: the name alone, as before ids.
    nonisolated static func pairParts(_ existing: [RendrePart], _ incoming: [RendrePart]) -> [Int?] {
        if mutated("updateMatchesByName") {
            var byName: [String: Int] = [:]
            for (i, p) in existing.enumerated() where byName[p.name ?? ""] == nil { byName[p.name ?? ""] = i }
            return incoming.map { byName[$0.name ?? ""] }
        }
        var byRid: [String: [Int]] = [:]
        for (i, p) in existing.enumerated() { if let r = p.rid { byRid[r, default: []].append(i) } }
        var taken = Set<Int>()
        return incoming.map { np in
            var hit: Int?
            if let r = np.rid { hit = byRid[r]?.first { !taken.contains($0) } }
            if hit == nil {
                hit = existing.indices.first { i in
                    !taken.contains(i) && existing[i].name == np.name && (np.rid == nil || existing[i].rid == nil)
                }
            }
            if let h = hit { taken.insert(h) }
            return hit
        }
    }

    /// The update merge over the imports: each matched part takes the incoming geometry, exact record, label anchors
    /// and Rhino id (with an id, its name too) and keeps its hand material, visibility, group, labels, links and ghost; a material a rule or the
    /// file chose follows the file. `words`: "2 updated, 1 new, 1 removed" (or "no changes").
    /// `stageOrder` (a send from Rhino): the parts stay in the stage's order, new ones last; else (an ordinary Update) the
    /// file's order, then the parts kept unmatched.
    nonisolated static func updateParts(_ imports: [RendrePart], with added: [RendrePart], unmatched: Unmatched, stageOrder: Bool = false)
        -> (parts: [RendrePart], replaced: Int, new: Int, removed: Int, words: String) {
        let pairs = pairParts(imports, added)
        var kept: [RendrePart] = [], seen = Set<Int>(), replaced = 0, new = 0
        var updated: [Int: RendrePart] = [:], fresh: [RendrePart] = []
        for (np, hit) in zip(added, pairs) {
            guard let i = hit else { kept.append(np); fresh.append(np); new += 1; continue }
            var p = imports[i]
            let old = p.mesh?.positions.values ?? []
            p.mesh = np.mesh; p.nrmFlat = np.nrmFlat
            p.raw[ExactRecord.key] = np.raw[ExactRecord.key]
            p.raw[ClipRecord.key] = np.raw[ClipRecord.key]
            if let r = np.rid { p.rid = r; p.name = np.name }   // matched by id: the name follows the file (a layer renamed in Rhino)
            if !mutated("updateKeepsLabelAnchors") { ExactRecord.reanchorLabels(&p, old: old) }
            // a material a rule or the file chose follows the file; one set by hand (no matFrom) stays
            let k = MaterialSource.key, auto = p.raw[k]?.string != nil
            if auto || (mutated("templateOverridesHandSet") && np.raw[k] != nil) {
                for key in ["mat", "matOverride", k] { p.raw[key] = np.raw[key] }
                if np.raw[k]?.string == "gltf" { p.matLink = np.matLink }
            }
            // the file's colors, unless this part's own paint still fits
            if let c = np.raw[paintKey], p.raw[paintKey] == nil || old.count != np.mesh?.positions.values.count { p.raw[paintKey] = c }
            kept.append(p); updated[i] = p; seen.insert(i); replaced += 1
        }
        var removed = 0, stay = Set<Int>()
        for (i, p) in imports.enumerated() where !seen.contains(i) {
            switch unmatched {
            case .drop: removed += 1
            case .dropWithRid: if p.rid != nil { removed += 1 } else { kept.append(p); stay.insert(i) }
            case .keep: kept.append(p); stay.insert(i)
            }
        }
        if stageOrder && !mutated("linkFileOrder") {
            kept = imports.indices.compactMap { i in updated[i] ?? (stay.contains(i) ? imports[i] : nil) } + fresh
        }
        var bits: [String] = []
        if replaced > 0 { bits.append("\(replaced) updated") }
        if new > 0 { bits.append("\(new) new") }
        if removed > 0 { bits.append("\(removed) removed") }
        return (kept, replaced, new, removed, bits.isEmpty ? "no changes" : bits.joined(separator: ", "))
    }

    nonisolated static func kTris(_ n: Int) -> String { n >= 10_000 ? "\(Int((Double(n) / 1000).rounded()))k" : "\(n)" }

    /// The web's rtUpdateDlg: Update swaps geometry part by part and keeps what was tuned; Append adds it beside.
    func askUpdate(_ name: String, _ then: @escaping (ImportMode) -> Void) {
        if let a = Self.scriptUpdateAnswer {
            switch a { case "update": then(.update); case "append": then(.append); default: break }
            return
        }
        guard let w = window else { return }
        let a = NSAlert()
        a.messageText = "Update “\(name)”?"
        a.informativeText = "It’s already on the stage. Update swaps in the new geometry and keeps your materials; Append adds it beside."
        a.addButton(withTitle: "Update")
        a.addButton(withTitle: "Append")
        a.addButton(withTitle: "Cancel")
        a.beginSheetModal(for: w) { r in
            MainActor.assumeIsolated {
                if r == .alertFirstButtonReturn { then(.update) } else if r == .alertSecondButtonReturn { then(.append) }
            }
        }
    }

    // MARK: a send from Rhino

    /// The link this window's scene carries (scene.link.id), read from the skeleton of the scene on the stage.
    var linkId: String? {
        guard let sk = skeleton, let d = try? RendreDocument.load(data: sk) else { return nil }
        return d.scene[RhinoLink.key]?.object?["id"]?.string
    }

    /// A send for this window: applied as soon as the stage can change; while a job renders, only the latest send waits
    /// (one sentence says so) and is applied when the job ends.
    func queueLink(_ env: LinkEnvelope, model: URL, envelope: URL) {
        // only the newest send waits: one that arrives out of order (a lower seq) never replaces a newer one
        if let p = pendingLink, p.env.linkId == env.linkId, p.env.seq > env.seq { return }
        let busy = pendingLink != nil || jobRunning
        pendingLink = (env, model, envelope)
        if jobRunning { viewport?.flash("An update from \(env.app.name) is waiting for the render to finish.", seconds: 6) }
        if busy && linkTimer != nil { return }
        linkTimer?.invalidate()
        linkTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.linkTick() }
        }
    }

    private func linkTick() {
        guard !closed, let p = pendingLink else { linkTimer?.invalidate(); linkTimer = nil; return }
        guard canSwapScene, imports == 0, viewport != nil else { return }
        pendingLink = nil
        linkTimer?.invalidate(); linkTimer = nil
        receiveLink(p.env, model: p.model, envelope: p.envelope)
    }

    /// A send merged into the window as an import is, with no question; the first send of a link takes the sender's view
    /// (Rhino's camera, or Unreason's whole scene), later ones keep the camera and the parts where they stand. One undo step.
    func receiveLink(_ env: LinkEnvelope, model: URL, envelope: URL) {
        guard canSwapScene, imports == 0, let vp = viewport else { queueLink(env, model: model, envelope: envelope); return }
        // checked again now: a send can wait minutes behind a render, and its model must still be the regular file in the link's folder
        let model: URL
        do { model = try RhinoLink.model(of: env, at: envelope) } catch { LinkRouter.refuse("\(error)"); return }
        let look: Data, back: URL, to: URL
        do { look = try composedLook(); back = try sceneFile(); to = try sceneFile() } catch {
            LinkRouter.refuse("The update from \(env.app.name) failed: \(error)"); return
        }
        let src = sourceURL
        imports += 1
        receivingLinkId = env.linkId
        vp.showProgress("Updating from \(env.app.name)…", fraction: 0.3)
        let me = Unchecked(self)
        DispatchQueue.global(qos: .userInitiated).async {
            let r = Result { () -> String in
                let cur = try RendreDocument.load(data: try Document.saved(look: look, over: src))
                try cur.data().write(to: back)
                let note = try RhinoLink.receive(env, model: model, into: cur)
                try cur.data().write(to: to)
                return note
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let doc = me.value
                    doc.imports -= 1
                    doc.viewport?.showProgress(nil)
                    switch r {
                    case .failure(let e): doc.receivingLinkId = nil; LinkRouter.refuse("The update from \(env.app.name) failed: \(e)")
                    case .success(let note):
                        doc.commitSwap(to: to, back: back, actionName: "Update from \(env.app.name)", message: note)
                        LinkRouter.applied += 1
                    }
                }
            }
        }
    }

    // MARK: Clear scene

    /// ⟲ Clear scene: the imports, the rig and the ◆ keys go, the Floor returns to a fresh floor, the studio stays.
    /// One undo step puts it all back.
    @objc func clearScene(_ sender: Any?) {
        guard canSwapScene, imports == 0, let vp = viewport else { return }
        // the scene is read, composed and written off the main thread, as an import is; the swap itself is the load
        let look: Data, back: URL, to: URL
        do { look = try composedLook(); back = try sceneFile(); to = try sceneFile() } catch {
            vp.flash("Couldn’t clear the scene: \(error)", seconds: 5); return
        }
        let src = sourceURL, gen = lookGeneration, restoreIntensity = lights.isEmpty ? nil : envBeforeRig
        imports += 1
        vp.showProgress("Clearing the stage…", fraction: 0.5)
        let me = Unchecked(self)
        DispatchQueue.global(qos: .userInitiated).async {
            let r = Result { () -> Void in
                let cur = try RendreDocument.load(data: try Document.saved(look: look, over: src))
                try cur.data().write(to: back)
                cur.parts = cur.parts.filter { $0.src != "import" && !$0.isGround }
                cur.scene["explodre"] = nil
                if let i = restoreIntensity { var e = cur.environment ?? RendreEnvironment(); e.intensity = i; cur.environment = e }
                cur.lights = nil; cur.scene[RigState.beforeKey] = nil; cur.keys = nil; cur.scene["keysActive"] = nil
                cur.camera = nil; cur.scene["mm"] = nil; cur.scene[RhinoLink.key] = nil
                try cur.data().write(to: to)
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let doc = me.value
                    doc.imports -= 1
                    doc.viewport?.showProgress(nil)
                    if case .failure(let e) = r { doc.viewport?.flash("Couldn’t clear the scene: \(e)", seconds: 5); return }
                    // an edit while it was written: cleared again from the window as it is now
                    if doc.lookGeneration != gen {
                        try? FileManager.default.removeItem(at: back); try? FileManager.default.removeItem(at: to)
                        doc.clearScene(nil); return
                    }
                    doc.commitSwap(to: to, back: back, actionName: "Clear Scene", message: "Empty stage — import a model, or drop one anywhere, to render it.",
                                   undoable: !Self.mutated("clearNoUndo"))
                }
            }
        }
    }

    // MARK: the swap

    func sceneFile() throws -> URL {
        let fm = FileManager.default
        if sceneDir == nil {
            let d = fm.temporaryDirectory.appendingPathComponent("rendre-scenes-\(getpid())-\(UUID().uuidString.prefix(8))", isDirectory: true)
            try fm.createDirectory(at: d, withIntermediateDirectories: true)
            sceneDir = d
        }
        sceneSeq += 1
        return sceneDir!.appendingPathComponent("scene-\(sceneSeq).rendre")
    }

    /// The live document as a file; while a load runs, the file it loads (nothing has changed on it yet).
    func currentSceneFile() throws -> URL {
        if !isReady, let u = sourceURL, viewport?.renderer == nil { return u }
        let u = try sceneFile()
        try data(ofType: DocumentTypes.rendre).write(to: u)
        return u
    }

    func swapScene(to next: RendreDocument, actionName: String, message: String?, undoable: Bool = true) {
        do {
            let back = try currentSceneFile()
            let to = try sceneFile()
            try next.data().write(to: to)
            commitSwap(to: to, back: back, actionName: actionName, message: message, undoable: undoable)
        } catch {
            viewport?.flash("Couldn’t change the scene: \(error)", seconds: 5)
        }
    }

    func commitSwap(to url: URL, back: URL, actionName: String, message: String?, undoable: Bool = true, changed: Bool = true) {
        // part indices may all change: the set and an open chooser's targets go now, not when the new scene lands
        closeApplyChooser(); groupPick = []
        if undoable, let um = undoManager {
            // A swap lands from a background read, outside any event, so the group groupsByEvent would open for it
            // stays open until some later event ends, and a second swap landing before that (Clear right after an
            // import) would join it: one Undo would take back both. Each swap is its own step, closed here.
            let own = um.groupingLevel == 0, byEvent = um.groupsByEvent
            if own { um.groupsByEvent = false; um.beginUndoGrouping() }
            flushPendingEnvUndo()
            um.registerUndo(withTarget: self) { doc in
                MainActor.assumeIsolated { doc.restoreScene(back, actionName: actionName) }
            }
            um.setActionName(actionName)
            if own { um.endUndoGrouping(); um.groupsByEvent = byEvent }
        } else if !undoable, changed {
            updateChangeCount(.changeDone)
        }
        closeStageCards()
        sourceURL = url
        sceneMessage = message
        if let message { lastSceneMessage = message }
        load()
    }

    /// An undo or redo of a scene change: the state now on the stage is written first, so the step back returns to it.
    private func restoreScene(_ url: URL, actionName: String) {
        do { commitSwap(to: url, back: try currentSceneFile(), actionName: actionName, message: nil) } catch {
            viewport?.flash("Couldn’t restore the scene: \(error)", seconds: 5)
        }
    }

    func closeStageCards() {
        if shotsCard != nil { closeShots() }
        if turntableCard != nil { closeTurntable() }
        if filmCard != nil { closeFilm() }
        if exportCard != nil { closeExport() }
        if motionCard != nil { closeMotion() }
        if motionsCard != nil { closeMotions() }
    }

    /// A load finished: the parts list follows the new scene and a swap's message shows.
    func sceneLoaded() {
        // AppKit titles a window when it opens and when its file is saved, not when the model on the stage changes
        if !Self.mutated("titleNotFollowed") { windowControllers.forEach { $0.synchronizeWindowTitleWithDocumentName() } }
        if let s = pendingSelection, let vp = viewport {
            pendingSelection = nil
            vp.selectedPart = s
            selectionChanged(s)
        }
        gumball?.sync()
        lookEdited = false; lookDragStart = nil; lensDragStart = nil; focusArmed = false
        measurePts = []
        sectionOn = false; showSection()
        if paintOn { togglePaint(nil) }
        frameFit = 1.9; fitPick = "1.9"
        qualityPick = nil
        showLook()
        refreshParts()
        autosaveSourceChanged()
        openMotionsAfterImport()
        filmOfferSoon()
        receivingLinkId = nil
        if let m = sceneMessage { viewport?.flash(m, seconds: 4); sceneMessage = nil }
    }

    // MARK: parts

    /// A part's visibility as the stage renders it: the partMats word's top bit, the Floor's from the scene.
    func isPartVisible(_ pi: Int) -> Bool {
        guard let r = viewport?.renderer, pi >= 0, pi < r.scene.partCount else { return false }
        if pi == r.scene.groundPart { return !floorHiddenByScene }
        return r.scene.partWord(pi) & 0x8000_0000 == 0
    }

    /// The eye on a parts row (rtTogglePartVis): one undo step.
    func setPartVisible(_ pi: Int, _ on: Bool) {
        guard let vp = viewport, let r = vp.renderer, pi >= 0, pi < r.scene.partCount, isPartVisible(pi) != on else { return }
        flushPendingEnvUndo()
        undoManager?.registerUndo(withTarget: self) { doc in MainActor.assumeIsolated { doc.setPartVisible(pi, !on) } }
        undoManager?.setActionName(on ? "Show Part" : "Hide Part")
        showPart(pi, on)
    }

    /// A part shown or hidden on the stage, no undo step (a queued look being put up).
    func showPart(_ pi: Int, _ on: Bool) {
        guard let vp = viewport, let r = vp.renderer, pi >= 0, pi < r.scene.partCount, isPartVisible(pi) != on else { return }
        if pi == r.scene.groundPart {
            floorHiddenByScene = !on
            applyTransparency()
        } else {
            let w = r.scene.partWord(pi)
            r.scene.setPartWord(pi, on ? (w & 0x7fff_ffff) : (w | 0x8000_0000))
            followSpecks(pi, hidden: !on)
            vp.materialChanged()
        }
        refreshParts()
    }

    /// The parts as rows: name, visible, the color the material shows (sRGB of its base), the material's name.
    func partRows() -> [PartsPanel.Row] {
        guard let r = viewport?.renderer else { return [] }
        return displayOrder().map { pi in
            let m = effectiveRecord(pi)
            let b = m?.vec("base") ?? []
            func s(_ i: Int) -> CGFloat { let v = MatRecord.at(b, i); return v.isNaN ? 0.5 : CGFloat(pow(min(1, max(0, v)), 1 / 2.2)) }
            let hold = ex.panelOpen && ex.solved != nil && pi != r.scene.groundPart ? (ex.holds[pi] ?? "auto") : nil
            return PartsPanel.Row(name: partNames[pi], visible: isPartVisible(pi), color: NSColor(srgbRed: s(0), green: s(1), blue: s(2), alpha: 1),
                                  material: m?.string("name") ?? "", from: materialFrom(pi), hold: hold, fixed: pi == r.scene.groundPart, part: pi,
                                  picked: groupPick.contains(pi), exact: pi < partExact.count && partExact[pi])
        }
    }

    func refreshParts() {
        viewport?.parts.show(partEntries(), selected: viewport?.selectedPart ?? -1)
        syncLightLines()
        envDrawer?.rig.mark({ if case .one(let i)? = lightPick { return i }; return nil }())
        refreshSceneSize()
    }

    /// A parts row click (rtSetSel): selects the part, or clears the selection when it is the selected one.
    func partRowClicked(_ pi: Int) {
        guard let vp = viewport, vp.renderer != nil else { return }
        let target = Self.mutated("partsRowOffByOne") ? pi + 1 : pi
        let had = groupPick.count >= 2 && groupPick.contains(target)
        selOne(vp.selectedPart == target && !had ? -1 : target)   // this part alone; a second click on the lone selection clears it
    }

    /// rendreSerializeFile's `visible` per part: imports by their partMats bit, the Floor by the scene's own flag.
    func writeVisibility(into doc: RendreDocument) {
        guard let r = viewport?.renderer else { return }
        let imports = doc.parts.indices.filter { doc.parts[$0].src == "import" }
        for (pi, k) in imports.enumerated() where pi < r.scene.partCount && pi != r.scene.groundPart {
            let vis = r.scene.partWord(pi) & 0x8000_0000 == 0
            if doc.parts[k].visible != vis { doc.parts[k].visible = vis }
        }
        if let g = doc.parts.firstIndex(where: { $0.isGround }), doc.parts[g].visible == floorHiddenByScene {
            doc.parts[g].visible = !floorHiddenByScene
        }
    }

    // MARK: Export…

    @objc func openExport(_ sender: Any?) {
        guard let vp = viewport, vp.renderer != nil else { return }
        if exportCard != nil { closeExport(); return }
        closeStageCards()
        let card = ExportCard()
        card.onClose = { [weak self] in self?.closeExport() }
        card.onSave = { [weak self] in self?.closeExport(); self?.saveSceneFromExport() }
        card.onLoad = { [weak self] in self?.closeExport(); self?.loadScene(nil) }
        card.onShare = { [weak self] in self?.closeExport(); self?.copyShareLink(nil) }
        card.onGLB = { [weak self] in self?.closeExport(); self?.exportGLB(nil) }
        exportCard = card
        vp.showCard(card)
    }

    func closeExport() {
        exportCard = nil
        viewport?.showCard(nil)
    }

    /// A script run's answer to the save panel Save scene opens.
    nonisolated(unsafe) static var scriptSceneURL: URL?
    /// A script run's answer to the GLB save panel.
    nonisolated(unsafe) static var scriptGLBURL: URL?

    /// ↓ Save scene: Save (a document with no .rendre of its own asks where).
    private func saveSceneFromExport() {
        if let u = Self.scriptSceneURL {
            save(to: u, ofType: DocumentTypes.rendre, for: .saveAsOperation) { [weak self] err in
                MainActor.assumeIsolated { self?.viewport?.flash(err == nil ? "Saved \(u.lastPathComponent)." : "Save failed: \(err!)", seconds: 4) }
            }
            return
        }
        save(nil)
    }

    /// ↓ To Rhino / Blender: a GLB of the visible parts at real scale with their materials and the camera (rtBuildSceneGLB).
    @objc func exportGLB(_ sender: Any?) {
        guard let vp = viewport, vp.renderer != nil, let w = window else { return }
        let write: (URL) -> Void = { [weak self] url in
            guard let self else { return }
            do {
                let n = try Working.runNow(vp.controls.workStrip, vp.controls.exportButton, name: "glb") { try self.writeHandoffGLB(to: url) }
                vp.flash("Saved \(url.lastPathComponent) — \(n) part\(n == 1 ? "" : "s") + materials + camera, for Rhino / Blender.", seconds: 4.5)
            } catch {
                vp.flash("\(error)", seconds: 5)
            }
        }
        if let u = Self.scriptGLBURL { write(u); return }
        let p = NSSavePanel()
        if let t = UTType(filenameExtension: "glb") { p.allowedContentTypes = [t] }
        p.nameFieldStringValue = proposedName("glb")
        p.beginSheetModal(for: w) { r in
            MainActor.assumeIsolated { if r == .OK, let u = p.url { write(u) } }
        }
    }

    // MARK: menus

    func validateSceneItem(_ item: NSValidatedUserInterfaceItem) -> Bool? {
        switch item.action {
        case #selector(importModel(_:)), #selector(clearScene(_:)): return canSwapScene
        case #selector(toggleAddToScene(_:)):
            (item as? NSMenuItem)?.state = addToScene ? .on : .off
            return true
        case #selector(openExport(_:)), #selector(exportGLB(_:)), #selector(exportManifest(_:)): return viewport?.renderer != nil && stillJob == nil
        case #selector(compareAB(_:)):
            (item as? NSMenuItem)?.title = abPhase == .waitingB ? "Capture B for Compare" : "Compare A / B"
            return viewport?.renderer != nil && stillJob == nil && (abPhase == .idle || abPhase == .waitingB)
        case #selector(toggleLookAnimation(_:)):
            (item as? NSMenuItem)?.state = viewport?.controls.lookOpen == true ? .on : .off
            return viewport != nil
        case #selector(toggleMainPanel(_:)):
            (item as? NSMenuItem)?.state = viewport?.controls.isCollapsed == false ? .on : .off
            return viewport != nil
        case #selector(toggleSidebar(_:)):
            (item as? NSMenuItem)?.state = sidebarCollapsed ? .off : .on
            return tabs != nil
        case #selector(toggleParts(_:)):
            (item as? NSMenuItem)?.state = viewport?.parts.isCollapsed == false ? .on : .off
            return viewport != nil
        case #selector(captureKeyMenu(_:)): return viewport?.renderer != nil && stillJob == nil && !movieRecording
        case #selector(toggleGumball(_:)):
            (item as? NSMenuItem)?.state = gumball?.on == true ? .on : .off
            return gumball != nil
        case #selector(frameAll(_:)): return viewport?.renderer != nil
        case #selector(autoStraighten(_:)): return viewport?.camera != nil && viewport?.cameraLocked != true
        case #selector(setSafeGuides(_:)):
            (item as? NSMenuItem)?.state = (item as? NSMenuItem)?.representedObject as? String == Prefs.safeGuides ? .on : .off
            return viewport != nil
        case #selector(togglePaint(_:)):
            (item as? NSMenuItem)?.state = paintOn ? .on : .off
            return viewport?.renderer != nil
        case #selector(toggleMarkup(_:)):
            (item as? NSMenuItem)?.state = markupView?.superview != nil ? .on : .off
            return viewport?.renderer != nil
        case #selector(toggleMeasure(_:)):
            (item as? NSMenuItem)?.state = measureOn ? .on : .off
            return viewport?.renderer != nil
        case #selector(delete(_:)):
            guard let vp = viewport, let r = vp.renderer else { return false }
            return isReady && vp.selectedPart >= 0 && vp.selectedPart != r.scene.groundPart
        default: return nil
        }
    }

    @objc func toggleLookAnimation(_ sender: Any?) { viewport?.controls.setLookOpen(!(viewport?.controls.lookOpen ?? true)) }
    @objc func toggleMainPanel(_ sender: Any?) { viewport?.controls.setCollapsed(!(viewport?.controls.isCollapsed ?? true)) }
    @objc func toggleSidebar(_ sender: Any?) { setSidebarCollapsed(!sidebarCollapsed) }
    @objc func toggleParts(_ sender: Any?) { viewport?.parts.setCollapsed(!(viewport?.parts.isCollapsed ?? true)) }
    @objc func captureKeyMenu(_ sender: Any?) { captureFilmKey() }
}
