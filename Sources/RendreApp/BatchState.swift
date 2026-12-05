import AppKit
import RendreDoc
import RendreScene

/// The parts of a batch item's picture state that are more than a value to write: the paint on the parts, the Filigrana switches (a
/// scene swap), and Explodre's per-part answers.
extension Document {
    // MARK: paint

    /// The triangles of the parts painted as dab logs: those are redrawn from their logs, never kept by index.
    private func loggedPaintTriangles() -> (parts: [Int], tris: Set<Int>) {
        guard let r = viewport?.renderer else { return ([], []) }
        let parts = (0 ..< r.scene.partCount).filter { paintLogged($0) }
        var set = Set<Int>()
        for pi in parts { set.formUnion(r.scene.paintCorners(part: pi).tris) }
        return (parts, set)
    }

    /// How many times the stage's paint was read for a snapshot (a gate counts them).
    nonisolated(unsafe) static var paintCaptureCount = 0

    func capturePaint() -> BatchPaint? {
        Self.paintCaptureCount += 1
        guard let r = viewport?.renderer else { return nil }
        let (parts, logged) = loggedPaintTriangles()
        var out = BatchPaint()
        for pi in parts { if let l = paintLogs[pi], !l.isEmpty { out.logs[pi] = l } }
        guard r.scene.paintActive, let F = try? r.scene.paintFloats() else { return out }
        for t in 0 ..< r.scene.triangleCount where !logged.contains(t) && (0 ..< 3).contains(where: { F[t * 12 + $0 * 4 + 3] > 0.0005 }) {
            out.tris.append(UInt32(t)); out.rgba += UnsafeBufferPointer(start: F + t * 12, count: 12)
        }
        return out
    }

    /// The paint a snapshot holds laid on the stage: every painted triangle not in it cleared, its own written, each logged part redrawn from its log.
    func applyPaint(_ s: BatchPaint) {
        guard let vp = viewport, let r = vp.renderer, !Self.mutated("batchDropsPaint") else { return }
        if let now = capturePaint(), now == s { return }
        if !r.scene.paintActive && s.tris.isEmpty && s.logs.isEmpty { return }
        guard let F = try? r.scene.paintFloats() else { return }
        let (parts, logged) = loggedPaintTriangles()
        for t in 0 ..< r.scene.triangleCount where !logged.contains(t) && (0 ..< 3).contains(where: { F[t * 12 + $0 * 4 + 3] > 0 }) {
            for i in 0 ..< 12 { F[t * 12 + i] = 0 }
        }
        for (k, t) in s.tris.enumerated() where Int(t) < r.scene.triangleCount && !logged.contains(Int(t)) {
            for i in 0 ..< 12 { F[Int(t) * 12 + i] = s.rgba[k * 12 + i] }
        }
        for pi in parts { paintLogs[pi] = s.logs[pi]; replayPaint(pi, F) }
        paintCache = [:]
        vp.materialChanged()
    }

    // MARK: Filigrana

    /// The cage's switches put as the snapshot has them. They are a scene change, so the scene is swapped (no undo step) and waited for.
    func applyFili(_ s: FiliSwitches, fromBatch: Bool = false) async {
        guard let f = fili, !(fromBatch && Self.mutated("batchDropsFili")), isReady, abPhase == .idle else { return }
        let now = FiliSwitches(on: f.on, lines: f.settings.lines, creaseDashes: f.settings.creaseDashes, membrane: f.settings.membrane, opacity: f.settings.opacity)
        guard now != s else { return }
        // the scene load adopts the queue again from the document's record (fresh ids, the running item caught rendering): the live queue stays
        let queue = (items: batchItems, seq: batchIdSeq, uid: batchUid, folder: batchFolderRecord, hours: budgetHours, priority: budgetPriority)
        defer {
            batchItems = queue.items; batchIdSeq = queue.seq; batchUid = queue.uid; batchFolderRecord = queue.folder
            budgetHours = queue.hours; budgetPriority = queue.priority; batchResumeOffer = false
            batchDrawer?.refresh()
        }
        do {
            let cur = try RendreDocument.load(data: data(ofType: DocumentTypes.rendre))
            cur.scene["filigrana"] = Filigrana.block(cur.scene["filigrana"], on: s.on, lines: s.lines, creaseDashes: s.creaseDashes, membrane: s.membrane, opacity: s.opacity)
            swapScene(to: cur, actionName: "Filigrana", message: nil, undoable: false)
            let end = Date().addingTimeInterval(180)
            while isReady && Date() < end { try? await Task.sleep(nanoseconds: 20_000_000) }   // the load starts
            while (!isReady || imports != 0 || !environmentSettled) && Date() < end { try? await Task.sleep(nanoseconds: 50_000_000) }
        } catch {
            viewport?.flash("Couldn’t change Filigrana: \(error)", seconds: 5)
        }
    }

    // MARK: Explodre, per part

    func captureExFine() -> ExplodreFine? {
        guard let S = ex.solved else { return ExplodreFine(opens: ex.opens, holds: ex.holds) }
        var f = ExplodreFine(opens: ex.opens, holds: ex.holds)
        for i in S.keys {
            guard let e = S.sol[i] else { continue }
            if e.turns != 0 { f.turns[i] = e.turns }
            if e.authored { f.aims[i] = AimSnap(dir: e.dir, own: e.own) }
        }
        return f
    }

    /// Each part's own turns and aimed travel, and its Opens and held/moved answers, as the snapshot has them. A change of the answers is a new solve.
    func applyExFine(_ f: ExplodreFine) {
        guard !Self.mutated("batchDropsExFine"), let now = captureExFine(), now != f else { return }
        if f.opens != ex.opens || f.holds != ex.holds || now.aims.keys.contains(where: { f.aims[$0] == nil }) {
            ex.opens = f.opens; ex.holds = f.holds
            ex.solved = nil; ex.restBoxes = [:]
            guard exEnsureSolved() else { return }
        }
        guard var S = ex.solved else { return }
        for i in S.keys {
            S.sol[i]?.turns = f.turns[i] ?? 0
            if let a = f.aims[i] { S.sol[i]?.dir = a.dir; S.sol[i]?.own = a.own; S.sol[i]?.authored = true }
        }
        Explodre.rebuildWorld(&S)
        ex.solved = S
        exApply(); exSync()
    }
}
