import AppKit
import simd
import RendreDoc
import RendreScene

/// Explodre's state in a window (rt.ex): the motion and selects, the solve, the per-part answers a person gave, and what
/// a shot armed. The solve is a pure function of the rest geometry, re-derived on demand (rtExEnsureSolved).
struct ExplodreModel {
    var motion = Explodre.Motion()
    var pattern = Explodre.Pattern.apart
    var axis = SIMD3<Double>(0, 1, 0)
    var solved: Explodre.Solved?
    /// Rest boxes of the solved parts.
    var restBoxes: [Int: Explodre.Box] = [:]
    var panelOpen = false
    /// The spread last applied, and the word the last change showed ("Exploding…" or "Unexploding…").
    var lastSpread: Double?
    var lastWord: String?
    /// The spread a shot's move ends on, fixed when the shot is picked (rt.ex.shotEnd).
    var shotEnd: Double?
    /// What an Explodre shot found before it armed (restored when the shot is left).
    var armed: (had: Bool, spread: Double, feel: Explodre.Feel, panel: Bool)?
    /// Opens per part: "on" swing, "off" slide (absent: auto).
    var opens: [Int: String] = [:]
    /// Held/moved per part: "stay" held, "move" comes away even where the solve says it cannot (absent: the solve decides).
    var holds: [Int: String] = [:]
    var applyCount = 0
    var solveMs = 0.0
    /// A solve is running off the main thread (exSolveAsync), and the latest request's number.
    var solving = false
    var solveSeq = 0
    /// A load asked for its Explodre record and it has not been applied yet (the solve, then exAdoptRecord): a render waits.
    var adopting = false
    /// The newest request made while a solve ran: started when that one lands (each solve holds a copy of every part's
    /// rest geometry, so at most one runs).
    var queued: ((Bool) -> Void)?
    /// The parts a group explode solved (rtExInit(indices)); nil is the whole product.
    var only: [Int]?
}

/// A look's explode channel (a Film key's exSpread / exLift / exTurn).
struct ExplodreSnap: Equatable { var spread: Double, lift: Double, turn: Double }

extension Document {
    func wireExplodre(_ vp: Viewport) {
        vp.controls.onExplodre = { [weak self] in self?.toggleExplodre(nil) }
        let p = vp.controls.explodre
        p.onSpread = { [weak self] v, final in self?.exSetSpread(v, final: final) }
        p.onPattern = { [weak self] v in self?.exSetPattern(v) }
        p.onOrder = { [weak self] v in guard let self else { return }; self.ex.motion.order = v; self.exApply(); self.exEdited() }
        p.onFeel = { [weak self] v in guard let self else { return }; self.ex.motion.feel = v; self.exApply(); self.exEdited() }
        p.onTurn = { [weak self] v, final in self?.exSetTurn(v, final: final) }
        p.onOpens = { [weak self] v in self?.exSetOpens(v) }
    }

    // MARK: solve

    /// Each rt.parts entry as the solve reads it: rest soup and normals, the Floor marked, the Opens answers.
    func exParts() -> [Explodre.Part] {
        guard let r = viewport?.renderer else { return [] }
        Explodre.red = Set(["exHeadOn", "exWinding", "exMakeWay"].filter { Self.mutated($0) })   // the solver's gate-only reds
        return (0 ..< r.scene.partCount).map { i in
            let s = i == r.scene.groundPart ? (pos: [Float](), nrm: [Float]()) : r.scene.restSoup(part: i)
            return Explodre.Part(pos: s.pos, nrm: s.nrm, ground: i == r.scene.groundPart, hold: Self.mutated("exHoldIgnored") ? nil : ex.holds[i], hinge: ex.opens[i])
        }
    }

    /// rtExInit: the solve over every part, on this thread; false when fewer than two can move.
    @discardableResult
    func exInit() -> Bool {
        let parts = exParts()
        let t0 = CACurrentMediaTime()
        exAdoptSolve(Explodre.solve(parts: parts, indices: ex.only, groundY: groundY, pattern: ex.pattern, alongAxis: ex.axis), parts: parts)
        ex.solveMs = (CACurrentMediaTime() - t0) * 1000
        return ex.solved != nil
    }

    private func exAdoptSolve(_ s: Explodre.Solved?, parts: [Explodre.Part]) {
        ex.solved = s
        ex.restBoxes = [:]
        if let s { for i in s.ids { ex.restBoxes[i] = Explodre.bbox(parts[i].pos) } }
    }

    /// The solve off the main thread (seconds on a large assembly), the viewport reporting it meanwhile; `then` runs on
    /// the main thread with whether there is a solve. A newer request supersedes one in flight.
    /// Solves running now, and the most at once (a script reads it).
    static var exInFlight = 0, exInFlightMost = 0

    func exSolveAsync(_ then: @escaping (Bool) -> Void) {
        guard let vp = viewport else { then(false); return }
        if ex.solving, !Self.mutated("exSolvesStack") { ex.solveSeq += 1; ex.queued = then; return }
        let parts = exParts(), gy = groundY, pattern = ex.pattern, axis = ex.axis, only = ex.only
        ex.solveSeq += 1
        let seq = ex.solveSeq
        ex.solving = true
        vp.showProgress("Working out how it comes apart…", fraction: 0.5)
        let box = Unchecked(parts), done = Unchecked(then), me = Unchecked(self), how = Unchecked(pattern)
        Self.exInFlight += 1; Self.exInFlightMost = max(Self.exInFlightMost, Self.exInFlight)
        DispatchQueue.global(qos: .userInitiated).async {
            let t0 = CACurrentMediaTime()
            let s = Unchecked(Explodre.solve(parts: box.value, indices: only, groundY: gy, pattern: how.value, alongAxis: axis))
            let ms = (CACurrentMediaTime() - t0) * 1000
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let doc = me.value
                    Self.exInFlight -= 1
                    if let q = doc.ex.queued { doc.ex.queued = nil; doc.ex.solving = false; doc.exSolveAsync(q); return }
                    doc.ex.solving = false
                    guard doc.ex.solveSeq == seq else { return }
                    doc.viewport?.showProgress(nil)
                    doc.exAdoptSolve(s.value, parts: box.value)
                    doc.ex.solveMs = ms
                    done.value(doc.ex.solved != nil)
                }
            }
        }
    }

    /// Runs `then` on the main thread once no solve or load-adopt is pending (or at the deadline).
    func exWaitSettled(deadline: Double, _ then: @escaping () -> Void) {
        if !exUnsettled || CACurrentMediaTime() > deadline { then(); return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            MainActor.assumeIsolated { self?.exWaitSettled(deadline: deadline, then) }
        }
    }

    /// rtExEnsureSolved: the one owner of "there has to be a solve to drive".
    func exEnsureSolved() -> Bool { ex.solved != nil || exInit() }

    /// rtExApply: every part where the motion puts it, the accumulation restarted. A change toward assembled reads
    /// "Unexploding…", away from it "Exploding…", in the viewport while the structure is rebuilt.
    func exApply() {
        guard let vp = viewport, let r = vp.renderer else { return }
        var xfs: [Int: Explodre.Xf] = [:]
        if let S = ex.solved {
            for (i, x) in Explodre.transforms(S, ex.motion, groundY: groundY, boxes: ex.restBoxes) { if let x { xfs[i] = x } }
        }
        let g = ex.motion.spread
        let back = ex.lastSpread.map { g < $0 } ?? false
        let word = back != Self.mutated("exWordsSwapped") ? "Unexploding…" : "Exploding…"
        ex.lastSpread = g
        if xfs != (r.scene.moved?.current ?? [:]) {
            ex.lastWord = word
            vp.showProgress(word, fraction: 1)
            do { try r.scene.setPartTransforms(Self.mutated("exNoMove") ? [:] : xfs) } catch { vp.flash("Explodre: \(error)", seconds: 4) }
            paintCache = [:]   // the brush reads the corners where they show
            ex.applyCount += 1
            let n = ex.applyCount
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self, weak vp] in
                MainActor.assumeIsolated {
                    guard let self, let vp, self.ex.applyCount == n, self.isReady else { return }
                    vp.showProgress(nil)
                }
            }
            vp.materialChanged()
        }
    }

    func exEdited() { updateChangeCount(.changeDone); exSync() }

    /// rtExSetSpread: the readout follows the value, whoever set it.
    func exSetSpread(_ v: Double, final: Bool = true) {
        guard ex.solved != nil else { return }
        ex.motion.spread = max(0, v)
        exApply()
        if final { exEdited() } else { exSync() }
    }

    func exSetPattern(_ p: Explodre.Pattern) {
        ex.pattern = p
        exReSolve()
        exEdited()
    }

    /// rtExReSolve: the solve again (a select or an Opens answer changed what every part is blocked by), the spread kept.
    /// A part's aim outlives it where the part still travels on its own (not held, not swinging).
    func exReSolve() {
        let aimed = ex.solved.map { S in S.sol.filter { $0.value.authored }.mapValues { ($0.dir, $0.own) } } ?? [:]
        exSolveAsync { [weak self] ok in
            guard let self, ok else { return }
            if !aimed.isEmpty, var S = self.ex.solved, S.runs == nil {
                for (i, a) in aimed where S.sol[i].map({ !$0.held && $0.hinge == nil && $0.chain == nil }) == true {
                    S.sol[i]!.dir = a.0; S.sol[i]!.own = a.1; S.sol[i]!.authored = true
                }
                Explodre.rebuildWorld(&S)
                self.ex.solved = S
            }
            self.exApply(); self.exSync()   // at the spread as it stands now (a move during the solve kept)
        }
    }

    func exSetTurn(_ v: Double, final: Bool) {
        guard let vp = viewport, var S = ex.solved, let rec = S.sol[vp.selectedPart], rec.own > 0 else { return }
        S.sol[vp.selectedPart]!.turns = max(-8, min(8, v))
        ex.solved = S
        exApply()
        if final { exEdited() }
    }

    func exSetOpens(_ v: String?) {
        guard let vp = viewport, vp.selectedPart >= 0 else { return }
        ex.opens[vp.selectedPart] = v
        exReSolve()
        exEdited()
    }

    /// A PARTS row's held/moved mark: the solve decides → held → moved → the solve decides; the solve runs again.
    func exCycleHold(_ pi: Int) {
        guard ex.solved != nil else { return }
        ex.holds[pi] = ex.holds[pi] == nil ? "stay" : ex.holds[pi] == "stay" ? "move" : nil
        exReSolve()
        exEdited()
    }

    /// Where part i's travel can be aimed from: its shown center while the explode moves it, nil otherwise (no solve,
    /// assembled, a chain run, a part the solve leaves in place).
    func exAimAnchor(_ i: Int) -> SIMD3<Double>? {
        guard !Self.mutated("exAimIgnored"), let S = ex.solved, S.runs == nil, ex.motion.spread > 0, let s = S.sol[i],
              s.own != 0 || s.hinge != nil, Explodre.travel(s, ex.motion, S, ex.motion.spread) >= 1e-3,
              let b = exPartBox(i, atSpread: nil) else { return nil }
        return (b.mn + b.mx) / 2
    }

    /// rtExAimPart: a drag on a part the explode moves re-aims its travel. `d` is the world move under the pointer; the
    /// part shows `t` of its travel, so d / t is the change to the full travel. The stage's turn is taken back out so
    /// the part follows the pointer on a turned stage. A swinging part dragged slides instead (Opens ▸ Slide); Opens ▸
    /// Swing puts it back.
    func exAim(_ i: Int, by d: SIMD3<Double>) {
        guard var S = ex.solved, var s = S.sol[i] else { return }
        let t = Explodre.travel(s, ex.motion, S, ex.motion.spread)
        guard t >= 1e-3 else { return }
        if s.hinge != nil { s.hinge = nil; s.own = 1e-6; s.dir = SIMD3(0, 1, 0); ex.opens[i] = "off" }
        let a = -ex.motion.gturn * .pi / 180, c = cos(a), sn = sin(a)
        let dl = SIMD3(c * d.x + sn * d.z, d.y, -sn * d.x + c * d.z)
        let nv = s.dir * s.own + dl / t, L = simd_length(nv)
        guard L >= 1e-6 else { return }
        s.dir = nv / L; s.own = L; s.authored = true
        S.sol[i] = s
        Explodre.rebuildWorld(&S)
        ex.solved = S
        exApply()
    }

    /// The per-part answers onto the document's imports (the web's exHinge / exHold on each part record).
    func writeExplodreAnswers(into doc: RendreDocument) {
        let imports = doc.parts.indices.filter { doc.parts[$0].src == "import" }
        for (pi, k) in imports.enumerated() {
            if doc.parts[k].exHinge != ex.opens[pi] { doc.parts[k].exHinge = ex.opens[pi] }
            if doc.parts[k].exHold != ex.holds[pi] { doc.parts[k].exHold = ex.holds[pi] }
        }
    }

    /// rtExplodeToggle: a group's (or the picked parts') explode at spread 1 over those parts alone, or, with one
    /// shown, everything back together. One undo step.
    func exToggle(_ indices: [Int]) {
        guard let vp = viewport, let r = vp.renderer else { return }
        let set = indices.filter { $0 >= 0 && $0 < r.scene.partCount && $0 != r.scene.groundPart }
        guard set.count >= 2 else { return }
        let was = (solved: ex.solved, only: ex.only, spread: ex.motion.spread, boxes: ex.restBoxes)
        if exExploded {
            exSetSpread(0)
            exRegisterToggleUndo(was, name: "Collapse")
            vp.flash("Collapsed back together.", seconds: 2)
            return
        }
        ex.only = Self.mutated("exGroupWhole") ? nil : set
        exSolveAsync { [weak self] ok in
            guard let self, let vp = self.viewport else { return }
            guard ok else { vp.flash("Nothing to explode.", seconds: 1.8); return }
            self.exSetSpread(1)
            self.exRegisterToggleUndo(was, name: "Explode")
            vp.flash("Exploded \(set.count) parts.", seconds: 2)
        }
    }

    var exExploded: Bool { ex.solved != nil && ex.motion.spread > 0 }

    private func exRegisterToggleUndo(_ was: (solved: Explodre.Solved?, only: [Int]?, spread: Double, boxes: [Int: Explodre.Box]), name: String) {
        let now = (solved: ex.solved, only: ex.only, spread: ex.motion.spread, boxes: ex.restBoxes)
        guard let um = undoManager else { return }
        flushPendingEnvUndo()
        // its own group (as commitRig): an explode registers when its solve lands, outside any event
        let own = um.groupingLevel == 0, byEvent = um.groupsByEvent
        if own { um.groupsByEvent = false; um.beginUndoGrouping() }
        um.registerUndo(withTarget: self) { doc in
            MainActor.assumeIsolated {
                // back to no solve: collapsed with the solve that exploded it, since a spread needs a solve to apply
                if was.solved == nil, !Document.mutated("exUndoToNoSolve") { doc.exSetSpread(0, final: false) }
                doc.ex.solved = was.solved; doc.ex.only = was.only; doc.ex.restBoxes = was.boxes
                if was.solved == nil { doc.ex.motion.spread = was.spread; doc.exSync() } else { doc.exSetSpread(was.spread, final: false) }
                doc.exRegisterToggleUndo(now, name: name)
            }
        }
        um.setActionName(name)
        if own { um.endUndoGrouping(); um.groupsByEvent = byEvent }
    }

    /// The Explodre button and View › Explodre (rtExOpen): on solves (whole product) and shows the solved explode;
    /// off puts the product back together.
    @objc func toggleExplodre(_ sender: Any?) {
        if IntelClass.blocked("view.explodre", viewport) { return }
        // pressed again while the first solve runs: it is called off, nothing explodes
        if ex.solving && !ex.panelOpen {
            ex.solveSeq += 1; ex.queued = nil
            viewport?.showProgress(nil)
            viewport?.controls.setExplodreOpen(false)
            return
        }
        exOpen(!ex.panelOpen)
    }

    func exOpen(_ on: Bool) {
        guard let vp = viewport, vp.renderer != nil else { return }
        if on {
            vp.controls.setExplodreOpen(true)
            ex.only = nil
            exSolveAsync { [weak self] ok in
                guard let self, let vp = self.viewport else { return }
                guard ok else {
                    vp.controls.setExplodreOpen(false); self.ex.panelOpen = false
                    vp.flash("Explodre needs two parts.", seconds: 2.2); return
                }
                self.ex.panelOpen = true
                if self.ex.motion.spread == 0 { self.ex.motion.spread = 1 }
                vp.controls.setExplodreOpen(true)
                self.exApply()
                self.exEdited()
            }
            return
        } else {
            ex.panelOpen = false
            ex.motion.spread = 0
        }
        vp.controls.setExplodreOpen(ex.panelOpen)
        exApply()
        exEdited()
    }

    /// A load: the explode state the file carried (its inputs, re-solved here), else none (rtApplyFile's explodre).
    func exAdopt(_ o: JSONObject?, answers: [(hinge: String?, hold: String?)] = []) {
        // the solve counter runs on across loads, one past any solve the last scene asked for: that one can't land here
        let seq = ex.solveSeq
        ex = ExplodreModel()
        ex.solveSeq = seq + (Self.mutated("exAdoptKeepsSeq") ? 0 : 1)
        for (i, a) in answers.enumerated() {
            if let h = a.hinge { ex.opens[i] = h }
            if let h = a.hold { ex.holds[i] = h }
        }
        viewport?.controls.setExplodreOpen(false)
        guard let o else { exSync(); return }
        ex.adopting = true
        ex.pattern = Explodre.Pattern(rawValue: o["pattern"]?.string ?? "") ?? .apart
        ex.motion.order = Explodre.Order(rawValue: o["order"]?.string ?? "") ?? .together
        ex.motion.feel = Explodre.Feel(rawValue: o["feel"]?.string ?? "") ?? .mech
        if let only = o["only"]?.array?.compactMap(\.string) { ex.only = only.compactMap { partNames.firstIndex(of: $0) } }
        exSolveAsync { [weak self] ok in
            guard let self else { return }
            guard ok else { self.ex.solved = nil; self.ex.adopting = false; self.exSync(); return }
            self.exAdoptRecord(o)
        }
    }

    /// An Explodre that is still being solved or adopted: a render started now would draw it half done.
    var exUnsettled: Bool { ex.solving || ex.adopting }

    private func exAdoptRecord(_ o: JSONObject) {
        defer { ex.adopting = false }
        guard var S = ex.solved else { return }
        let turns = o["turns"]?.object, aimed = o["aimed"]?.object
        for i in S.keys where i < partNames.count {
            if let t = turns?[partNames[i]]?.double { S.sol[i]!.turns = t }
            if let a = aimed?[partNames[i]]?.object, let d = a["dir"]?.doubles, d.count == 3, let own = a["own"]?.double {
                S.sol[i]!.dir = SIMD3(d[0], d[1], d[2]); S.sol[i]!.own = own; S.sol[i]!.authored = true
            }
        }
        if aimed != nil { Explodre.rebuildWorld(&S) }
        ex.solved = S
        ex.motion.spread = o["spread"]?.double ?? 0
        ex.motion.lift = Self.mutated("exLiftDropped") ? 0 : o["lift"]?.double ?? 0
        ex.motion.gturn = Self.mutated("exLiftDropped") ? 0 : o["gturn"]?.double ?? 0
        ex.lastSpread = nil
        exApply()
        if ex.motion.spread > 0 { ex.panelOpen = true; viewport?.controls.setExplodreOpen(true) }
        exSync()
    }

    /// rendreSerializeFile's explodre block: the inputs only, keyed by part name; nil when nothing is set.
    func exRecord() -> JSONObject? {
        guard let S = ex.solved else { return nil }
        let keyed = filmKeys.contains { $0.look.ex != nil }
        let custom = S.sol.values.contains { $0.turns != 0 || $0.authored }
        guard ex.motion.spread > 0 || ex.motion.lift != 0 || ex.motion.gturn != 0 || ex.pattern != .apart || ex.motion.order != .together || ex.motion.feel != .mech || custom || keyed else { return nil }
        var o = JSONObject()
        o["spread"] = .num(ex.motion.spread)
        if ex.motion.lift != 0 { o["lift"] = .num(ex.motion.lift) }
        if ex.motion.gturn != 0 { o["gturn"] = .num(ex.motion.gturn) }
        o["pattern"] = .string(ex.pattern.rawValue); o["order"] = .string(ex.motion.order.rawValue); o["feel"] = .string(ex.motion.feel.rawValue)
        var t = JSONObject(), a = JSONObject()
        for i in S.keys where i < partNames.count {
            let s = S.sol[i]!
            if s.turns != 0 { t[partNames[i]] = .num(s.turns) }
            if s.authored { a[partNames[i]] = docJSON(["dir": [s.dir.x, s.dir.y, s.dir.z], "own": s.own] as [String: Any]) }
        }
        if !t.entries.isEmpty { o["turns"] = .object(t) }
        if !a.entries.isEmpty { o["aimed"] = .object(a) }
        if S.anchor < partNames.count { o["anchor"] = .string(partNames[S.anchor]) }
        if let only = ex.only { o["only"] = .array(only.filter { $0 < partNames.count }.map { .string(partNames[$0]) }) }
        return o
    }

    // MARK: the panel

    /// rtExSyncUI: the rows from the state, Turn and Opens for a selected part, and the note that says what the solve found.
    func exSync() {
        guard let vp = viewport else { return }
        refreshParts()
        let p = vp.controls.explodre
        let S = ex.solved
        let sel = vp.selectedPart >= 0 && vp.selectedPart != vp.renderer?.scene.groundPart ? vp.selectedPart : -1
        let rec = sel >= 0 ? S?.sol[sel] : nil
        let name = sel >= 0 && sel < partNames.count ? partNames[sel] : ""
        let part: (turns: Double?, opens: String?, hingeable: Bool)? = sel < 0 ? nil
            : ((rec?.own ?? 0) > 0 ? rec!.turns : nil, ex.opens[sel], S != nil && sel != S!.anchor)
        func list(_ n: [String]) -> String { n.count == 1 ? n[0] : n.dropLast().joined(separator: ", ") + " and " + n.last! }
        var note: String
        if let S, let runs = S.runs {
            note = runs.count == 1
                ? (runs[0].loop ? "\(runs[0].ids.count) links in a closed loop — drawn taut and stretched." : "\(runs[0].ids.count) links in one run — drawn taut in a line.")
                : "\(runs.count) runs of links — each drawn taut and laid out."
        } else if let S {
            let stuck = S.keys.filter { S.sol[$0]!.trapped }.compactMap { $0 < partNames.count ? partNames[$0] : nil }
            if sel >= 0, rec?.trapped == true { note = "\(name) has no way out — drawn as far as it goes. Opens ▸ Slide takes it off." }
            else if !stuck.isEmpty { note = "Nothing lets \(list(stuck)) out — drawn taut. Opens ▸ Slide takes \(stuck.count > 1 ? "one" : "it") off." }
            else if sel < 0 { note = "Select a part for Turn and Opens." }
            else if rec == nil || (rec!.own == 0 && rec!.hinge == nil) { note = "\(name) is the anchor — it stays put." }
            else if let h = rec!.hinge {
                let partner = h.partner < partNames.count ? partNames[h.partner] : "the body"
                note = "\(name) swings \(Int(abs(h.ang * 180 / .pi).rounded()))° on \(h.via == "pin" ? "a pin" : h.via == "channel" ? "its channel" : "its knuckle"), away from \(partner)."
            } else { note = "Turn applies to \(name)." }
        } else { note = "Turn: the selected part." }
        p.show(motion: ex.motion, pattern: ex.pattern, part: part, note: note)
    }

    // MARK: framing and looks

    /// Part i's box where it stands now (its transform), or at `spread` (rest box plus rtExDisplacementAt).
    func exPartBox(_ i: Int, atSpread: Double?) -> (mn: SIMD3<Double>, mx: SIMD3<Double>)? {
        guard i < partBoxes.count, let b = partBoxes[i] else { return nil }
        let rest = Explodre.Box(mn: b.mn, mx: b.mx)
        if let s = atSpread, let S = ex.solved {
            let d = Explodre.displacement(i, S, ex.motion, spread: s, restBox: ex.restBoxes[i] ?? rest)
            return (b.mn + d, b.mx + d)
        }
        let w = Explodre.worldBox(rest, viewport?.renderer?.scene.partTransform(i))
        return (w.mn, w.mx)
    }

    var exSnap: ExplodreSnap? { ex.solved.map { _ in ExplodreSnap(spread: ex.motion.spread, lift: ex.motion.lift, turn: ex.motion.gturn) } }

    /// A look's explode channel put on the stage (rtFilmApplyRendre): solved on demand; a look without one puts a
    /// spread back to assembled.
    func exApplySnap(_ s: ExplodreSnap?) {
        if let s {
            guard exEnsureSolved() else { return }
            if abs(ex.motion.spread - s.spread) > 1e-4 || abs(ex.motion.lift - s.lift) > 1e-4 || abs(ex.motion.gturn - s.turn) > 1e-3 {
                ex.motion.spread = s.spread; ex.motion.lift = s.lift; ex.motion.gturn = s.turn
                exApply(); exSync()
            }
        } else if ex.solved != nil, ex.motion.spread != 0 || ex.motion.lift != 0 || ex.motion.gturn != 0 {
            ex.motion.spread = 0; ex.motion.lift = 0; ex.motion.gturn = 0
            exApply(); exSync()
        }
    }

    // MARK: shots

    /// _rtShotArmExplodre: a shot whose name promises Explodre turns it on (solved, spread 1 unless one is set, the
    /// shot's Feel), remembering what it found the first time.
    func exArm(_ P: ShotPreset) {
        guard P.exProfile != nil, let vp = viewport else { return }
        let had = ex.solved != nil
        let prev = ex.armed ?? (had, had ? ex.motion.spread : 0, had ? ex.motion.feel : .mech, ex.panelOpen)
        guard exEnsureSolved() else {
            vp.flash("This shot takes the product apart — it needs at least two parts. Running the camera move on its own.", seconds: 4.5); return
        }
        if !(ex.motion.spread > 0) { ex.motion.spread = 1 }
        if let f = P.exFeel, let fe = Explodre.Feel(rawValue: f) { ex.motion.feel = fe }
        exApply()
        ex.panelOpen = true; vp.controls.setExplodreOpen(true)
        exSync()
        ex.armed = prev
    }

    /// _rtShotDisarmExplodre: back to what the shot found.
    func exDisarm() {
        guard let a = ex.armed else { return }
        ex.armed = nil
        if ex.solved != nil {
            ex.motion.spread = a.spread; ex.motion.feel = a.feel; ex.motion.lift = 0; ex.motion.gturn = 0
            exApply()
            if !a.had { ex.solved = nil }
        }
        if !a.panel { ex.panelOpen = false; viewport?.controls.setExplodreOpen(false) }
        exSync()
    }

    /// The Floor shown or hidden for a shot (Explodre Void hides it); returns what it was.
    @discardableResult
    func exSetFloorVisible(_ on: Bool) -> Bool {
        guard let vp = viewport, let r = vp.renderer, r.scene.groundPart >= 0 else { return true }
        let g = r.scene.groundPart, w = r.scene.partWord(g), was = w & 0x8000_0000 == 0
        if was != on { r.scene.setPartWord(g, on ? w & 0x7fff_ffff : w | 0x8000_0000); vp.materialChanged() }
        return was
    }
    var floorShown: Bool {
        guard let r = viewport?.renderer, r.scene.groundPart >= 0 else { return true }
        return r.scene.partWord(r.scene.groundPart) & 0x8000_0000 == 0
    }
}
