import AppKit
import simd
import RendreDoc
import RendreScene

/// Where parts stand: the gumball's moves, Drop to Floor, Settle on Floor, Rotate, Resize and Nudge. Every one is a
/// delta laid onto the part's placement (Placement), written into the GPU's rest points, and one undo step.
extension Document {
    /// RT_SETTLE_ANIM_TRIS: a body this small shows its fall and each tip; a bigger one lands at once.
    static let settleAnimTriangles = 400_000

    /// The parts that move together with `pi`: its group, else the picked parts when it is one of two or more, else
    /// itself (_rtSettleBodyParts).
    func bodyParts(_ pi: Int) -> [Int] {
        guard let r = viewport?.renderer, pi >= 0, pi < r.scene.partCount, pi != r.scene.groundPart else { return [] }
        if let g = partGroup[pi] { return partGroup.filter { $0.value == g }.map(\.key).sorted() }
        if groupPick.count >= 2 && groupPick.contains(pi) { return groupPick.filter { $0 != r.scene.groundPart }.sorted() }
        return [pi]
    }

    /// The imports Settle All takes: every shown part with triangles.
    func settleAllParts() -> [Int] {
        guard let r = viewport?.renderer else { return [] }
        return (0 ..< r.scene.partCount).filter { $0 != r.scene.groundPart && isPartVisible($0) && $0 < partBoxes.count && partBoxes[$0] != nil }
    }

    /// The vertex average of the parts as they stand (the pivot the web turns and resizes about).
    func centroid(_ parts: [Int]) -> SIMD3<Double>? {
        guard let r = viewport?.renderer else { return nil }
        var s = SIMD3<Double>.zero, n = 0
        for pi in parts {
            let p = r.scene.shownPoints(part: pi)
            var i = 0
            while i + 2 < p.count { s += SIMD3(Double(p[i]), Double(p[i + 1]), Double(p[i + 2])); i += 3 }
            n += p.count / 3
        }
        return n > 0 ? s / Double(n) : nil
    }

    func lowestY(_ parts: [Int]) -> Double? {
        let ys = parts.compactMap { $0 < partBoxes.count ? partBoxes[$0]?.mn.y : nil }
        return ys.min()
    }

    /// The one way a part moves: `deltas` laid onto each part's placement, the GPU's rest points rewritten, the
    /// structure rebuilt and the bounds read back; an explode under way solves again over the placed rest. Undo lays
    /// the inverses. While a render job runs the move waits (the job reads the geometry band by band).
    func placeParts(_ deltas: [Int: simd_double4x4], actionName: String, message: String? = nil, betweenBatchItems: Bool = false) {
        guard let vp = viewport, let r = vp.renderer, isReady else { return }
        let ds = deltas.filter { $0.key >= 0 && $0.key < r.scene.partCount && $0.key != r.scene.groundPart && !Placement.isIdentity($0.value) }
        guard !ds.isEmpty else { return }
        if jobRunning && !(betweenBatchItems && batchRunning && stillJob == nil && !movieRecording && !filmPreviewing) { vp.flash("Moves wait until the render finishes.", seconds: 2.4); return }
        let exploded = ex.solved != nil && ex.motion.spread > 0
        do { try r.scene.place(ds) } catch { vp.flash("Couldn’t move it: \(error)", seconds: 4); return }
        recut.generation += 1
        for (pi, d) in ds {
            if let log = paintLogs[pi] { paintLogs[pi] = log.map { $0.placed(d) } }
            let m = d * (placements[pi] ?? matrix_identity_double4x4)
            placements[pi] = Placement.isIdentity(m) ? nil : m
            if pi < partBoxes.count, let b = r.scene.shownBounds(part: pi) {
                partBoxes[pi] = (SIMD3(Double(b.mn[0]), Double(b.mn[1]), Double(b.mn[2])), SIMD3(Double(b.mx[0]), Double(b.mx[1]), Double(b.mx[2])))
            }
        }
        ex.solved = nil; ex.restBoxes = [:]
        paintCache = [:]
        // a light stands where the subject's bounds put it, so the rig follows
        if !lights.isEmpty { pushLights(trace: true) }
        if exploded { exSolveAsync { [weak self] ok in if ok { self?.exApply(); self?.exSync() } } }
        flushPendingEnvUndo()
        let inverse = ds.mapValues { $0.inverse }
        undoManager?.registerUndo(withTarget: self) { doc in
            MainActor.assumeIsolated { doc.placeParts(inverse, actionName: actionName) }
        }
        undoManager?.setActionName(actionName)
        vp.materialChanged()
        gumball?.sync()
        if let message { vp.flash(message, seconds: 1.8) }
    }

    /// A placement that may take a moment (a heavy part's structure): the viewport says so first.
    func placePartsReporting(_ deltas: [Int: simd_double4x4], actionName: String, word: String, message: String? = nil) {
        guard let vp = viewport else { return }
        let tris = deltas.keys.reduce(0) { $0 + (viewport?.renderer?.scene.shownPoints(part: $1).count ?? 0) / 3 }
        if tris < 40_000 { placeParts(deltas, actionName: actionName, message: message); return }
        vp.showProgress(word, fraction: 0.5)
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                self?.placeParts(deltas, actionName: actionName, message: message)
                self?.viewport?.showProgress(nil)
            }
        }
    }

    /// The same delta for every part of the body.
    func placeBody(_ parts: [Int], _ d: simd_double4x4, actionName: String, word: String, message: String? = nil) {
        placePartsReporting(Dictionary(uniqueKeysWithValues: parts.map { ($0, d) }), actionName: actionName, word: word, message: message)
    }

    // MARK: the part menu's moves

    /// rtDropToFloor: straight down (or up) until the lowest point meets the floor.
    func dropToFloor(_ pi: Int) {
        guard let y = lowestY([pi]) else { return }
        let dy = groundY - y
        guard abs(dy) > 1e-6 else { viewport?.flash("Already on the floor.", seconds: 1.6); return }
        placeBody([pi], Placement.translation(SIMD3(0, dy, 0)), actionName: "Drop to Floor", word: "Moving…", message: "Dropped to floor.")
    }

    /// rtRotatePart: a turn about a world axis through the part's centroid, then seated on the floor.
    func rotatePart(_ pi: Int, axis: Int, degrees: Double) {
        guard degrees.isFinite, degrees != 0, let c = centroid([pi]) else { return }
        var ax = SIMD3<Double>.zero; ax[axis] = 1
        let turn = Placement.rotation(axis: ax, degrees: degrees, pivot: c)
        placeBody([pi], seated(turn, [pi]), actionName: "Rotate", word: "Rotating…")
    }

    /// rtScalePart: a resize about the centroid (axis -1 all three), as a percent; negative mirrors. Then seated.
    func scalePart(_ pi: Int, axis: Int, percent: Double) {
        guard percent.isFinite, percent != 0, let c = centroid([pi]) else {
            viewport?.flash("Enter a percent: 100 is no change, 200 double, 50 half, -100 a mirror.", seconds: 4); return
        }
        let f = (percent < 0 ? -1 : 1) * min(1000, max(1, abs(percent))) / 100
        var s = SIMD3<Double>(repeating: 1)
        if axis < 0 { s = SIMD3(repeating: f) } else { s[axis] = f }
        placeBody([pi], seated(Placement.scale(s, pivot: c), [pi]), actionName: "Resize", word: "Resizing…")
    }

    /// rtMovePart: 1 is about 5% of the part's size, 100 about five times its width; negative the other way.
    func nudgePart(_ pi: Int, axis: Int, amount v: Double) {
        guard v.isFinite, v != 0, pi < partBoxes.count, let b = partBoxes[pi] else { return }
        let size = max(b.mx.x - b.mn.x, b.mx.y - b.mn.y, b.mx.z - b.mn.z, 1e-6)
        let mag = min(100, abs(v)), frac = 0.05 + (mag - 1) / 99 * (5 - 0.05)
        var d = SIMD3<Double>.zero; d[axis] = size * frac * (v < 0 ? -1 : 1)
        placeBody([pi], Placement.translation(d), actionName: "Move", word: "Moving…")
    }

    /// `m` followed by the drop that puts the parts' new lowest point on the floor.
    private func seated(_ m: simd_double4x4, _ parts: [Int]) -> simd_double4x4 {
        guard let r = viewport?.renderer else { return m }
        var lo = Double.infinity
        for pi in parts {
            let p = r.scene.shownPoints(part: pi)
            var i = 0
            while i + 2 < p.count { lo = min(lo, Placement.point(m, SIMD3(Double(p[i]), Double(p[i + 1]), Double(p[i + 2]))).y); i += 3 }
        }
        return lo.isFinite ? Placement.translation(SIMD3(0, groundY - lo, 0)) * m : m
    }

    // MARK: Settle

    /// rtSettle: the body falls and tips to rest. A small body shows the motion (the structure rebuilt each frame);
    /// either way it lands as one undo step.
    func settle(_ indices: [Int]) {
        guard let vp = viewport, let r = vp.renderer, isReady else { return }
        let idx = indices.filter { $0 >= 0 && $0 < r.scene.partCount && $0 != r.scene.groundPart && $0 < partBoxes.count && partBoxes[$0] != nil }
        guard !idx.isEmpty else { vp.flash("Nothing to settle.", seconds: 2.4); return }
        guard !settling else { return }
        if jobRunning { vp.flash("Moves wait until the render finishes.", seconds: 2.4); return }
        let soups = idx.map { r.scene.restSoup(part: $0).pos }
        let tris = soups.reduce(0) { $0 + $1.count / 9 }
        let mass = Settle.mass(soups)
        let steps = Settle.solve(Settle.candidates(soups, mass), com: mass.com, floorY: groundY, size: mass.size)
        // the solve ran on candidates; the height comes from every vertex
        var M = Settle.matrix(steps, upto: steps.count, fraction: 1)
        var lo = Double.infinity
        for s in soups { var i = 0; while i + 2 < s.count { lo = min(lo, Placement.point(M, SIMD3(Double(s[i]), Double(s[i + 1]), Double(s[i + 2]))).y); i += 3 } }
        if lo.isFinite { M = Placement.translation(SIMD3(0, groundY - lo, 0)) * M }
        let tipped = steps.filter { if case .tip = $0 { return true }; return false }.count
        let msg = tipped > 0 ? "Settled. It tipped \(tipped) time\(tipped == 1 ? "" : "s") to rest." : "Settled on the floor."
        let land = { [weak self] in self?.placeBody(idx, M, actionName: "Settle on Floor", word: "Settling…", message: msg) }
        guard tris <= Self.settleAnimTriangles, !Self.instantSettle else { land(); return }
        // a fall and each tip accelerate as they go, the way gravity takes them
        let dur = steps.map { st -> Double in
            switch st {
            case .fall(let dy): return abs(dy) < mass.size * 1e-3 ? 0 : 0.18 + 0.22 * min(1, abs(dy) / mass.size)
            case .tip(_, _, let a): return 0.16 + 0.34 * min(1, a / (.pi / 2))
            }
        }
        settling = true
        var shown = matrix_identity_double4x4, step = 0, t0 = CACurrentMediaTime()
        func frame() {
            guard let r = viewport?.renderer, step < steps.count else { finish(); return }
            if dur[step] == 0 { step += 1; t0 = CACurrentMediaTime(); frame(); return }
            let f = min(1, (CACurrentMediaTime() - t0) / dur[step])
            let want = Settle.matrix(steps, upto: step, fraction: f * f)
            try? r.scene.place(Dictionary(uniqueKeysWithValues: idx.map { ($0, want * shown.inverse) }))
            shown = want
            viewport?.materialChanged()
            if f >= 1 { step += 1; t0 = CACurrentMediaTime() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0 / 60) { MainActor.assumeIsolated { frame() } }
        }
        func finish() {
            settling = false
            // the shown frames are let go: the landing is laid from where the body started
            if let r = viewport?.renderer, !Placement.isIdentity(shown) {
                try? r.scene.place(Dictionary(uniqueKeysWithValues: idx.map { ($0, shown.inverse) }))
            }
            land()
        }
        frame()
    }

    // MARK: file

    /// Each import's `place` and excludeFromFraming onto the document's part records.
    func writePlacements(into doc: RendreDocument) {
        let imports = doc.parts.indices.filter { doc.parts[$0].src == "import" }
        for (pi, k) in imports.enumerated() {
            doc.parts[k].raw[Placement.key] = placements[pi].map(Placement.json)
            doc.parts[k].matLink = partLink[pi].map { .string($0) }
            if pi < partExcluded.count, doc.parts[k].excludeFromFraming != partExcluded[pi] { doc.parts[k].excludeFromFraming = partExcluded[pi] }
        }
    }

    /// The part menu's Exclude from Shot framing (p.excludeFromFraming): Shots stop measuring this part.
    func toggleExcludeFromFraming(_ pi: Int) {
        guard pi >= 0, pi < partExcluded.count else { return }
        let on = !partExcluded[pi]
        partExcluded[pi] = on
        undoManager?.registerUndo(withTarget: self) { doc in MainActor.assumeIsolated { doc.toggleExcludeFromFraming(pi) } }
        undoManager?.setActionName(on ? "Exclude from Shot Framing" : "Include in Shot Framing")
        viewport?.flash(on ? "Excluded from Shot framing: this part no longer sets Shot camera distances." : "Included in Shot framing again.", seconds: 2.4)
    }
}

// MARK: the gumball's place on the stage

extension Document {
    static let gumballDefaultsKey = "gumballOn"

    func wireGumball(_ vp: Viewport) {
        let g = GumballView(frame: vp.bounds)
        g.autoresizingMask = [.width, .height]
        g.doc = self
        vp.rigOverlay.doc = self
        // off until turned on (rt.gumballOn starts false); a script run starts from the default, never the person's setting
        g.on = TestScript.path != nil ? false : UserDefaults.standard.object(forKey: Self.gumballDefaultsKey) as? Bool ?? false
        vp.addSubview(g, positioned: .below, relativeTo: vp.controls)
        vp.gumball = g
        gumball = g
        vp.gumballButton?.lit = g.on
        vp.onGumballToggle = { [weak self] in self?.toggleGumball(nil) }
        vp.onDeleteKey = { [weak self] in self?.delete(nil) }
        vp.onFrameKey = { [weak self] in self?.frameAll(nil) }
    }

    /// View › Show Gumball and the nav cluster's button (rtGumballSet).
    @objc func toggleGumball(_ sender: Any?) {
        if IntelClass.blocked("view.gumball", viewport) { return }
        guard let g = gumball else { return }
        g.on.toggle()
        if TestScript.path == nil { UserDefaults.standard.set(g.on, forKey: Self.gumballDefaultsKey) }
        viewport?.gumballButton?.lit = g.on
        viewport?.flash(g.on ? "Gumball on: select a part to move, turn or resize it." : "Gumball off.", seconds: 2)
    }

    /// The part menu's Drag-snap 45° (rt.gizSnap): a ring drag turns in 45° steps.
    func toggleGizSnap() {
        gizSnap.toggle()
        viewport?.flash(gizSnap ? "Rotate drag snaps to 45° steps." : "Rotate drag is free.", seconds: 2.2)
    }

    /// rtRotatePrompt: "axis degrees", e.g. y 90.
    func rotateBy(_ pi: Int) {
        guard let vp = viewport else { return }
        let a = NSAlert()
        a.messageText = "Rotate the part"
        a.informativeText = "Type an axis and degrees, e.g. y 90 · x -45 · z 30."
        let f = NSTextField(frame: NSRect(x: 0, y: 0, width: 200, height: 24)); f.stringValue = "y 90"
        a.accessoryView = f
        a.addButton(withTitle: "Rotate"); a.addButton(withTitle: "Cancel")
        a.window.initialFirstResponder = f
        let run = { [weak self] (r: NSApplication.ModalResponse) in
            guard r == .alertFirstButtonReturn, let self else { return }
            let w = f.stringValue.trimmingCharacters(in: .whitespaces).lowercased().split(separator: " ", omittingEmptySubsequences: true)
            guard w.count == 2, let ax = ["x", "y", "z"].firstIndex(of: String(w[0])), let deg = Double(w[1]) else {
                vp.flash("Type it as an axis and degrees, e.g. y 90.", seconds: 4); return
            }
            self.rotatePart(pi, axis: ax, degrees: deg)
        }
        if let w = vp.window { a.beginSheetModal(for: w, completionHandler: run) } else { run(a.runModal()) }
    }
}

// MARK: the stage's menu, the Floor's reset, Frame All, Duplicate and Delete

extension Document {
    /// The stage under a right-click: on the Floor its own menu then Frame All, Settle All on Floor and Environment…;
    /// over empty space Frame All, Import Model…, Settle All on Floor, Environment… and Materials….
    func stageMenu(_ pi: Int) -> NSMenu? {
        guard let r = viewport?.renderer else { return nil }
        let menu = pi >= 0 && pi == r.scene.groundPart ? (partMenu(pi) ?? NSMenu()) : NSMenu()
        menu.autoenablesItems = false
        func add(_ title: String, id: String, enabled: Bool = true, _ act: @escaping () -> Void) {
            let i = ClosureMenuItem(title: title, act)
            i.identifier = NSUserInterfaceItemIdentifier("stageMenu." + id); i.isEnabled = enabled
            menu.addItem(i)
        }
        let bare = menu.numberOfItems == 0
        if bare { menu.addItem(.sectionHeader(title: "Stage")) } else { menu.addItem(.separator()) }
        let any = !settleAllParts().isEmpty
        add("Frame All", id: "frameAll") { [weak self] in self?.frameAll(nil) }
        if bare { add("Import Model…", id: "import") { [weak self] in self?.importModel(nil) } }
        add("Settle All on Floor", id: "settleAll", enabled: any) { [weak self] in guard let self else { return }; self.settle(self.settleAllParts()) }
        add("Environment…", id: "environment") { [weak self] in self?.showTab(0) }
        if pi < 0 { add("Materials…", id: "materials") { [weak self] in self?.showTab(1) } }
        return menu
    }

    /// rtFrameScene: the camera framed on every shown part as it stands now (an explode's spread included).
    @objc func frameAll(_ sender: Any?) {
        guard let vp = viewport, let r = vp.renderer, var c = vp.camera else { return }
        var mn = SIMD3<Double>(repeating: .infinity), mx = -mn
        for pi in 0 ..< r.scene.partCount where pi != r.scene.groundPart && isPartVisible(pi) {
            guard let b = r.scene.shownBounds(part: pi) else { continue }
            mn = simd_min(mn, SIMD3(Double(b.mn[0]), Double(b.mn[1]), Double(b.mn[2])))
            mx = simd_max(mx, SIMD3(Double(b.mx[0]), Double(b.mx[1]), Double(b.mx[2])))
        }
        if !mn.x.isFinite { mn = SIMD3(-1, 0, -1); mx = SIMD3(1, 1, 1) }
        let ctr = (mn + mx) / 2, d = max(mx.x - mn.x, mx.y - mn.y, mx.z - mn.z, 0.4) * 1.9
        c.target = ctr
        c.position = ctr + SIMD3(d * 0.62, d * 0.45, d * 0.78)
        setCamera(c, actionName: "Frame All")
    }

    /// rtResetFloorPart: a fresh studio floor, its edits gone, shown. One undo step.
    func resetFloor() {
        guard let r = viewport?.renderer, r.scene.groundPart >= 0 else { return }
        let g = r.scene.groundPart, old = partMaterial(g)
        var s = old
        s.assigned = nil
        let fresh = MatRecord(fields: MaterialTable.freshFloor())
        if isScene(old.libRow) { s.override = nil; s.sceneRecord = fresh } else { s.override = fresh }
        undoManager?.beginUndoGrouping()
        commitPart(g, s, from: old, actionName: "Reset Floor")
        if !isPartVisible(g) { setPartVisible(g, true) }
        undoManager?.setActionName("Reset Floor")
        undoManager?.endUndoGrouping()
        viewport?.flash("Floor reset.", seconds: 1.6)
    }

    /// The scene as Save writes it (placements baked), and for each import where its record sits in that document.
    func liveDocument() throws -> (doc: RendreDocument, slot: [Int: Int]) {
        let doc: RendreDocument
        if let u = sourceURL { doc = try SceneSource.document(from: u) } else {
            var root = JSONObject(); root["parts"] = .array([]); doc = try RendreDocument(root: root)
        }
        var parts = doc.parts
        for (pi, k) in parts.indices.filter({ parts[$0].src == "import" }).enumerated() { parts[k].raw["_pi"] = .num(Double(pi)) }
        doc.parts = parts
        try compose(into: doc)
        Placement.bake(doc)
        var slot: [Int: Int] = [:]
        parts = doc.parts
        for k in parts.indices {
            if let pi = parts[k].raw["_pi"]?.double { slot[Int(pi)] = k }
            parts[k].raw["_pi"] = nil
        }
        doc.parts = parts
        return (doc, slot)
    }

    /// rtDuplicatePart: a copy beside the part (moved along X by 14% of its width), its own name and identity, its
    /// material carried, in no group. The scene is rebuilt with it; one undo step.
    func duplicatePart(_ pi: Int) {
        guard let vp = viewport, isReady, pi < partBoxes.count, let b = partBoxes[pi] else { return }
        if jobRunning { vp.flash("Duplicate waits until the render finishes.", seconds: 2.4); return }
        do {
            let (doc, slot) = try liveDocument()
            guard let k = slot[pi] else { return }
            var p = doc.parts[k]
            let off = Float(max(0.05, (b.mx.x - b.mn.x) * 0.14))
            if var m = p.mesh {
                var v = m.positions.values
                var i = 0
                while i < v.count { v[i] += off; i += 3 }
                m.positions.values = v
                p.mesh = m
                if !Document.mutated("duplicateKeepsXf") {
                    var T = matrix_identity_double4x4
                    T.columns.3 = SIMD4(Double(off), 0, 0, 1)
                    Placement.composeExactXf(&p, T)
                }
            }
            p.name = (p.name ?? "part") + " copy"
            p.uid = "u" + String(UInt32.random(in: 0 ... .max), radix: 36)
            p.groupId = nil; p.matLink = nil; p.visible = true
            p.rid = nil   // a copy is no Rhino object: an update never takes it for the original
            var parts = doc.parts
            let at = parts.firstIndex(where: { $0.isGround }) ?? parts.count
            parts.insert(p, at: at)
            doc.parts = parts
            pendingSelection = parts[..<at].filter { $0.src == "import" }.count
            swapScene(to: doc, actionName: "Duplicate", message: "Duplicated.")
        } catch { vp.flash("Couldn’t duplicate it: \(error)", seconds: 4) }
    }

    /// rtDeletePart: the part goes; a group or a material link left with one member dissolves. The Floor never goes.
    func deletePart(_ pi: Int) {
        guard let vp = viewport, let r = vp.renderer, isReady, pi >= 0, pi < r.scene.partCount, pi != r.scene.groundPart else { return }
        if jobRunning { vp.flash("Delete waits until the render finishes.", seconds: 2.4); return }
        do {
            let (doc, slot) = try liveDocument()
            guard let k = slot[pi] else { return }
            let name = doc.parts[k].name ?? "part"
            var parts = doc.parts
            let gone = parts.remove(at: k)
            if let g = gone.groupId, parts.filter({ $0.groupId == g }).count == 1, let j = parts.firstIndex(where: { $0.groupId == g }) { parts[j].groupId = nil }
            if let l = gone.matLink, parts.filter({ $0.matLink == l }).count == 1, let j = parts.firstIndex(where: { $0.matLink == l }) { parts[j].matLink = nil }
            doc.parts = parts
            pendingSelection = -1
            swapScene(to: doc, actionName: "Delete", message: "Deleted “\(name)”.")
        } catch { vp.flash("Couldn’t delete it: \(error)", seconds: 4) }
    }
}

extension Document {
    /// Edit › Delete (and the stage's delete key) on the selected part.
    @objc func delete(_ sender: Any?) {
        guard let pi = viewport?.selectedPart, pi >= 0 else { return }
        deletePart(pi)
    }
}

// MARK: material links (the live half of Copy / Paste Material)

extension Document {
    /// One part's link set or cleared, as an undo step (the material steps register their own).
    func setLink(_ pi: Int, _ id: String?) {
        let old = partLink[pi]
        guard old != id else { return }
        partLink[pi] = id
        undoManager?.registerUndo(withTarget: self) { doc in MainActor.assumeIsolated { doc.setLink(pi, old) } }
    }

    /// rtLinkMaterial: `to` wears `from`'s look (an edited copy of it) and both share one link; an edit to either
    /// carries to every part of the link until it is unlinked.
    func linkMaterial(from a: Int, to b: Int) {
        guard let r = viewport?.renderer, a != b, a != r.scene.groundPart, b != r.scene.groundPart, let rec = editableRecord(a) else { return }
        undoManager?.beginUndoGrouping()
        let oa = partMaterial(a)
        var sa = oa; sa.override = rec
        commitPart(a, sa, from: oa, actionName: "Link Material")
        let ob = partMaterial(b)
        var sb = ob; sb.libRow = oa.libRow; sb.override = rec; sb.sceneRecord = nil; sb.assigned = nil
        commitPart(b, sb, from: ob, actionName: "Link Material")
        let id = partLink[a] ?? "lg" + String(UInt32.random(in: 0 ... .max), radix: 36)
        setLink(a, id); setLink(b, id)
        undoManager?.setActionName("Link Material")
        undoManager?.endUndoGrouping()
        refreshParts()
        viewport?.flash("Linked: editing either part’s material now edits both, until Unlinked.", seconds: 2.6)
    }

    /// rtUnlinkMaterial: this part's look is its own again; a link left with one member dissolves.
    func unlinkMaterial(_ pi: Int) {
        guard let id = partLink[pi] else { return }
        undoManager?.beginUndoGrouping()
        setLink(pi, nil)
        let rest = partLink.filter { $0.value == id }.map(\.key)
        if rest.count == 1 { setLink(rest[0], nil) }
        undoManager?.setActionName("Unlink Material")
        undoManager?.endUndoGrouping()
        refreshParts()
        viewport?.flash("Unlinked: this part’s material is independent again.", seconds: 2.2)
    }

    /// rtSyncLinkedMaterial: the just-edited part's look onto every other part of its link, in the same undo step.
    func syncLinked(_ pi: Int) {
        guard let id = partLink[pi], let rec = overrides[pi] ?? editableRecord(pi) else { return }
        let src = partMaterial(pi)
        for (q, l) in partLink where l == id && q != pi {
            let old = partMaterial(q)
            var s = old; s.libRow = src.libRow; s.override = rec; s.sceneRecord = nil; s.assigned = nil
            commitPart(q, s, from: old, actionName: "Edit Material")
        }
    }
}

// MARK: lights in PARTS

/// What PARTS has picked among the lights: one, or the whole rig.
enum LightPick: Equatable { case one(Int), all }

extension Document {
    /// rtSetLightSel: a light row (or the folder, -1) picked, or let go when it is picked already; a part selection
    /// gives way to it.
    func pickLight(_ i: Int) {
        let p: LightPick = i < 0 ? .all : .one(i)
        lightPick = lightPick == p ? nil : p
        if lightPick != nil, let vp = viewport, vp.selectedPart >= 0 { vp.selectedPart = -1; selectionChanged(-1) }
        refreshParts()
        gumball?.sync()
        viewport?.rigOverlay.needsDisplay = true
    }

    /// The eye on a light row, or on the folder for every light (rtLightSetOn 'all').
    func setLightsOn(_ i: Int, _ on: Bool) {
        if i >= 0 { setLightOn(i, on); return }
        var s = rigState
        for k in s.lights.indices { s.lights[k].on = on }
        commitRig(s, from: rigState, trace: false, action: on ? "Lights On" : "Lights Off")
    }

    /// A light row's menu: edit, on or off, delete; the folder's: edit the rig, every light on or off, delete all.
    func lightMenu(_ i: Int) -> NSMenu {
        let menu = NSMenu()
        func add(_ title: String, id: String, _ act: @escaping () -> Void) {
            let it = ClosureMenuItem(title: title, act); it.identifier = NSUserInterfaceItemIdentifier("lightMenu." + id); menu.addItem(it)
        }
        if i < lights.count {
            add(i < 0 ? "Edit Light Rig…" : "Edit Light…", id: "edit") { [weak self] in self?.editLight(i) }
            if i >= 0 {
                add("Aim at…", id: "aim") { [weak self] in self?.armAim(i) }
                add("Aim at the subject", id: "aimSubject") { [weak self] in self?.armAim(nil); self?.aimLight(i, at: nil) }
                if aimedPart(i) == nil { menu.items.last?.action = nil }
            }
            menu.addItem(.separator())
        }
        if i < 0 {
            let anyOn = lights.contains { $0.on }
            add(anyOn ? "Turn All Lights Off" : "Turn All Lights On", id: "on") { [weak self] in self?.setLightsOn(-1, !anyOn) }
            add("Delete All Lights", id: "delete") { [weak self] in self?.clearLights() }
        } else if i < lights.count {
            let on = lights[i].on
            add(on ? "Turn Off" : "Turn On", id: "on") { [weak self] in self?.setLightOn(i, !on) }
            add("Delete Light", id: "delete") { [weak self] in self?.removeLight(i) }
        }
        return menu
    }

    /// Edit Light… (a light row's menu or double-click; -1 the folder, for the rig): the Environment drawer with the Light
    /// Rig open, the light picked as a click picks it and its row marked, scrolled into view, its first control focused.
    /// The rig: its fold at the drawer's top, the first preset focused. Navigation only, no undo step.
    func editLight(_ i: Int) {
        guard let ed = envDrawer, i < lights.count else { return }
        let p: LightPick = i < 0 ? .all : .one(i)
        if lightPick != p {
            lightPick = p
            if let vp = viewport, vp.selectedPart >= 0 { vp.selectedPart = -1; selectionChanged(-1) }
            refreshParts()
            gumball?.sync()
        }
        showTab(0)
        let rig = ed.rig
        if !rig.open { rig.setOpen(true) }
        ed.window?.layoutIfNeeded()
        let focus: [NSView?]
        if i >= 0, i < rig.rows.count {
            let row = rig.rows[i]
            focus = Self.mutated("lightEditNoFocus") ? [] : [row.onButton, row.intensity.textField]
            row.scrollToVisible(row.bounds)
        } else {
            focus = Self.mutated("lightEditNoFocus") ? [] : [rig.firstPreset, rig.foldButton]
            rig.scrollToVisible(NSRect(x: 0, y: rig.isFlipped ? 0 : rig.bounds.maxY - 1, width: rig.bounds.width, height: 1))
        }
        for v in focus { if let v, ed.window?.makeFirstResponder(v) == true { break } }
    }

    /// The floor the lights clear (the uniforms' f32 groundY), nil without a floor part.
    var lightFloorY: Double? {
        guard let sc = viewport?.renderer?.scene, sc.groundPart >= 0, sc.groundPart < sc.partCount else { return nil }
        return Double(Float(groundY))
    }

    /// The picked light's world position, or the rig's center (the mean of every light's).
    func lightPivot() -> SIMD3<Double>? {
        guard let p = lightPick, !lights.isEmpty else { return nil }
        let b = lightBounds(), fy = lightFloorY
        switch p {
        case .one(let i): return i < lights.count ? LightRig.shownPos(lights[i], b, floorY: fy) : nil
        case .all: return lights.reduce(SIMD3<Double>.zero) { $0 + LightRig.shownPos($1, b, floorY: fy) } / Double(lights.count)
        }
    }

    /// _rtGizApplyLight: the picked light, or every light, moved by `d` in the world (a light has no turn or size to
    /// change), the rig re-traced. One undo step.
    func moveLights(by d: SIMD3<Double>) {
        guard let p = lightPick, simd_length(d) > 1e-9 else { return }
        let b = lightBounds()
        var s = rigState
        let targets: [Int] = { if case .one(let i) = p { return i < s.lights.count ? [i] : [] }; return Array(s.lights.indices) }()
        for i in targets { LightRig.setWorldPos(&s.lights[i], LightRig.shownPos(s.lights[i], b, floorY: lightFloorY) + d, b) }
        commitRig(s, from: rigState, trace: true, action: targets.count == 1 ? "Move Light" : "Move Lights")
    }
}
