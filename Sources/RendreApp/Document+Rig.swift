import AppKit
import RendreDoc
import RendreImport
import RendreScene
import simd

/// A rigged import on the stage: the clips its file carries, the clock they share, and where its frames land.
final class RigPart: @unchecked Sendable {
    let clip: RigClip
    var settings: RigSettings
    /// The import's placement as the source file holds it (the part's own `place` edits stand on top of it).
    var xform: RigXform?
    var file: String?
    /// The sample on the stage; nil while it shows the pose the file holds.
    var shown: Double?
    init(_ l: RigRecord.Loaded) { clip = l.clip; settings = l.settings; xform = l.xform; file = l.file }
}

/// ▶ Play, Solo or Play all: the chosen rows' ranges looped live on the stage at Speed, from `start`, until ■ Stop. A
/// row that is not listed holds its pose. `fromMotion` marks a play the Motion card started (closing the card stops it).
struct RigPlay {
    var start: CFTimeInterval
    var rows: [RigSettings]
    var solo: Bool
    var fromMotion: Bool
    var timer: Timer
    var frames = 0
}

/// One moving row of the Motion card: the parts that share one clock, by the first part's order on the stage.
struct MotionRow {
    var settings: RigSettings
    var parts: [Int]
}

/// What a Film preview or render leaves to put back: each rigged part's points as they stood, and its shown sample.
struct RigStand {
    var soups: [Int: (pos: [Float], nrm: [Float])]
    var shown: [Int: Double?]
}

extension Document {
    // MARK: rigs

    /// The scene's rigged parts (RigRecord): parts saved from one file share one clock again.
    func adoptRigs(_ list: [RigRecord.Loaded?]) {
        stopRigPlay()
        if motionCard != nil { closeMotion() }
        if motionsCard != nil { closeMotions() }
        rigs = [:]
        var clocks: [String: RigSettings] = [:]
        for (i, l) in list.enumerated() {
            guard let l else { continue }
            let rp = RigPart(l)
            if let id = l.clip.rigId, !id.isEmpty {
                if let shared = clocks[id], shared.clip < l.clip.clips.count { l.clip.choose(shared.clip); rp.settings = shared } else { clocks[id] = l.settings }
            }
            rigs[i] = rp
        }
    }

    /// The parts that move on one clock with part `pi` (its own and every rigged part sharing its settings).
    func rigClockMates(_ pi: Int) -> [Int] {
        guard let rp = rigs[pi] else { return [] }
        return rigs.keys.sorted().filter { rigs[$0]!.settings === rp.settings }
    }

    /// A rigged part's frame at sample `fIdx` as the stage shows it: placed like its import, then by its own edits.
    func rigSoup(_ pi: Int, _ fIdx: Double) -> (pos: [Float], nrm: [Float])? {
        guard let rp = rigs[pi] else { return nil }
        var (p, n) = rp.clip.placedMesh(fIdx, rp.xform, skin: !Self.mutated("rigNoSkin"), seq: rp.settings)
        if let t = rp.clip.track { ClipStore.pad(&p, &n, triangles: t.mesh.maxTriangles) }
        if let m = placements[pi], !Placement.isIdentity(m) {
            let nm = Placement.normalMatrix(m)
            var i = 0
            while i + 2 < p.count {
                let q = Placement.point(m, SIMD3(Double(p[i]), Double(p[i + 1]), Double(p[i + 2])))
                p[i] = Float(q.x); p[i + 1] = Float(q.y); p[i + 2] = Float(q.z)
                let r = nm * SIMD3(Double(n[i]), Double(n[i + 1]), Double(n[i + 2])), l = simd_length(r)
                if l > 0 { n[i] = Float(r.x / l); n[i + 1] = Float(r.y / l); n[i + 2] = Float(r.z / l) }
                i += 3
            }
        }
        return (p, n)
    }

    /// Puts the listed rigged parts at their samples: points and normals rewritten, the structure rebuilt, the
    /// accumulation restarted. False when the frame could not be put on the stage.
    @discardableResult
    func showRigFrames(_ frames: [Int: Double]) -> Bool {
        guard let vp = viewport, let r = vp.renderer, isReady, !frames.isEmpty else { return false }
        var soups: [Int: (pos: [Float], nrm: [Float])] = [:]
        for (pi, f) in frames { if let s = rigSoup(pi, f) { soups[pi] = s } }
        return putRigSoups(soups, shown: frames.mapValues { Optional($0) }, vp: vp, scene: r.scene)
    }

    private func putRigSoups(_ soups: [Int: (pos: [Float], nrm: [Float])], shown: [Int: Double?], vp: Viewport, scene: GPUScene) -> Bool {
        do { try scene.posePart(soups) } catch { vp.flash("Couldn’t pose it: \(error)", seconds: 4); return false }
        recut.generation += 1
        for (pi, s) in shown {
            rigs[pi]?.shown = s
            if pi < partBoxes.count, let b = scene.shownBounds(part: pi) {
                partBoxes[pi] = (SIMD3(Double(b.mn[0]), Double(b.mn[1]), Double(b.mn[2])), SIMD3(Double(b.mx[0]), Double(b.mx[1]), Double(b.mx[2])))
            }
        }
        // the rig follows the pose: lights and cove stand on the product's bounds as its clips pose it, placed again whenever
        // those move (a Film frame, a scrub, a play); a still pose leaves them where they are
        if !lights.isEmpty, !Self.mutated("lightsStayPut"), let r = vp.renderer, r.lightBounds != lightBounds() {
            pushLights(trace: true, time: r.lightTime)
        }
        // an animation's clips pose the parts every frame under the explode it runs: the solve stands
        if !animKeepsExplode { ex.solved = nil; ex.restBoxes = [:] }
        paintCache = [:]
        vp.materialChanged()
        gumball?.sync()
        return true
    }

    // MARK: the clip

    /// The chips of a row as plain items (a single clip is one chip).
    func motionChips(_ r: MotionRow) -> [SeqItem] {
        let c = rigs[r.parts[0]]!.clip
        if c.seqLay(r.settings) != nil, let q = r.settings.seq { return q }
        return [SeqItem(clip: c.cur, reps: 1, blend: 0)]
    }

    func motionState(_ pi: Int) -> MotionState? { rigs[pi].map { MotionState($0.settings, cur: $0.clip.cur) } }

    /// Puts a motion state on the clock of part `pi`: every part on it follows, and with `restage` they stand in the first
    /// sample.
    private func putMotion(_ pi: Int, _ st: MotionState, restage: Bool) {
        guard let rp = rigs[pi] else { return }
        let mates = Self.mutated("clipChangeAll") ? rigs.keys.sorted() : rigClockMates(pi)
        st.apply(to: rp.settings, clipCount: rp.clip.clips.count)
        for m in mates { rigs[m]?.clip.choose(rp.settings.clip) }
        if restage { showRigFrames(Dictionary(uniqueKeysWithValues: mates.map { ($0, 0.0) })) }
    }

    /// Every rigged part's motion state by part index (a queued film holds this).
    func motionStates() -> [MotionState?] {
        (0 ..< max(partNames.count, (rigs.keys.max() ?? -1) + 1)).map { motionState($0) }
    }

    /// Puts queued motion states on the clocks they name (one settings object per clock stays one object); no undo step,
    /// no restaging.
    func applyMotionStates(_ list: [MotionState?]) {
        var done = Set<ObjectIdentifier>()
        for (pi, st) in list.enumerated() {
            guard let st, let rp = rigs[pi], done.insert(ObjectIdentifier(rp.settings)).inserted else { continue }
            st.apply(to: rp.settings, clipCount: rp.clip.clips.count)
            for m in rigClockMates(pi) { rigs[m]?.clip.choose(rp.settings.clip) }
        }
        syncMotionCards()
    }

    /// One edit of a clock's motion state, one undo step. A change of clip or sequence stands the parts in the first sample
    /// and keeps a running preview running.
    private func rigEdit(_ pi: Int, name: String, restage: Bool, _ change: (inout MotionState) -> Void) {
        guard let before = motionState(pi) else { return }
        var st = before
        change(&st)
        guard st != before else { return }
        let playing = restage ? rigPlay : nil
        if restage { stopRigPlay() }
        putMotion(pi, st, restage: restage)
        updateChangeCount(.changeDone)
        registerMotionUndo(pi, before, name)
        syncMotionCards()
        if let was = playing { startMotionPlay(rows: was.rows, solo: was.solo, fromMotion: was.fromMotion) }
    }

    /// One undo step back to `st`, in its own group (as commitRig): one edit is one step whatever event delivered it.
    private func registerMotionUndo(_ pi: Int, _ st: MotionState, _ name: String) {
        guard let um = undoManager else { return }
        let own = um.groupingLevel == 0, byEvent = um.groupsByEvent
        if own { um.groupsByEvent = false; um.beginUndoGrouping() }
        um.registerUndo(withTarget: self) { doc in MainActor.assumeIsolated { doc.rigUndoMotion(pi, st, name) } }
        um.setActionName(name)
        if own { um.endUndoGrouping(); um.groupsByEvent = byEvent }
    }

    /// Undo or redo of a motion edit: the state the step held goes back, and the step it undid is the one to redo.
    private func rigUndoMotion(_ pi: Int, _ st: MotionState, _ name: String) {
        guard let cur = motionState(pi) else { return }
        let restage = cur.clip != st.clip || cur.seq != st.seq
        let playing = restage ? rigPlay : nil
        if restage { stopRigPlay() }
        putMotion(pi, st, restage: restage)
        registerMotionUndo(pi, cur, name)
        syncMotionCards()
        if let was = playing { startMotionPlay(rows: was.rows, solo: was.solo, fromMotion: was.fromMotion) }
    }

    /// Which animation a rigged part plays (the first chip of a sequence). Every part on its clock follows; Range resets to
    /// the whole clip, and the parts stand in the clip's first sample. One undo step.
    func rigSetClip(_ pi: Int, _ ci: Int) {
        guard let rp = rigs[pi], !rp.clip.clips.isEmpty else { return }
        let ci = max(0, min(rp.clip.clips.count - 1, ci))
        let N = rp.clip.clips[ci].N
        rigEdit(pi, name: "Choose Clip", restage: true) { st in
            st.clip = ci; st.cur = ci; st.range = [0, N - 1]
            if var q = st.seq { q[0].clip = ci; st.seq = q }
        }
    }

    /// The row's chips: two or more are a sequence on one clock, one is an ordinary clip. The first chip's clip is the
    /// row's clip and Range holds that whole clip. One undo step.
    func rigSetSeq(_ pi: Int, _ items: [SeqItem]) {
        guard let rp = rigs[pi], rp.clip.track == nil, !rp.clip.clips.isEmpty, !items.isEmpty else { return }
        let n = rp.clip.clips.count
        let clean = SeqItem.clean(items, clipCount: n)
        let first = clean?[0].clip ?? max(0, min(n - 1, items[0].clip))
        let N = rp.clip.clips[first].N
        rigEdit(pi, name: "Edit Clip Sequence", restage: true) { st in
            st.seq = clean; st.clip = first; st.cur = first; st.range = [0, N - 1]
        }
    }

    /// The card's Fit, Speed, Offset and Range: the clock's own knobs. A slider's drag (`commit` false) is one undo step,
    /// taken when it ends.
    func rigSetSettings(_ pi: Int, fit: String? = nil, speed: Double? = nil, offset: Double? = nil, range: [Int]? = nil, commit: Bool = true) {
        guard let rp = rigs[pi], let now = motionState(pi) else { return }
        let key = ObjectIdentifier(rp.settings)
        let before = motionDrag[key] ?? now
        if let fit, ["once", "loop", "stretch"].contains(fit) { rp.settings.fit = fit }
        if let speed { rp.settings.speed = min(4, max(0.1, speed)) }
        if let offset { rp.settings.offset = min(8, max(0, offset)) }
        if let range {
            let N = rp.clip.N
            let a = max(0, min(N - 1, range[0])), b = max(a, min(N - 1, range[1]))
            rp.settings.range = [a, b]
        }
        updateChangeCount(.changeDone)
        if commit {
            motionDrag[key] = nil
            if let after = motionState(pi), after != before {
                registerMotionUndo(pi, before, "Change Motion")
            }
        } else { motionDrag[key] = before }
        syncMotionCards()
    }

    /// The scrubber: the chosen range's own timeline (a sequence's, whole), 0 the first sample, 1 the last, on every part
    /// of the clock.
    func rigScrub(_ pi: Int, _ t: Double) {
        guard let rp = rigs[pi] else { return }
        stopRigPlay()
        let s = rp.settings
        let f = rp.clip.seqLay(s).map { t * $0.L * (rp.clip.fps != 0 ? rp.clip.fps : Rig.fps) } ?? Double(s.range[0]) + t * Double(s.range[1] - s.range[0])
        showRigFrames(Dictionary(uniqueKeysWithValues: rigClockMates(pi).map { ($0, f) }))
        motionCard?.sync(frame: f)
    }

    // MARK: ▶ Play

    /// The moving rows: parts that share one clock are one row, ordered by their first part.
    func motionRows() -> [MotionRow] {
        var rows: [MotionRow] = []
        for pi in rigs.keys.sorted() {
            let s = rigs[pi]!.settings
            if let k = rows.firstIndex(where: { $0.settings === s }) { rows[k].parts.append(pi) } else { rows.append(MotionRow(settings: s, parts: [pi])) }
        }
        return rows
    }

    /// A row's name on the card: the part's own name, or the group's (else the file's) with the part count.
    func motionName(_ r: MotionRow) -> String {
        let first = r.parts[0]
        if r.parts.count == 1 { return first < partNames.count ? partNames[first] : "part" }
        let gname = partGroup[first].flatMap { groupNames[$0] }.flatMap { $0.isEmpty ? nil : $0 }
        let file = rigs[first]?.file.map { ($0 as NSString).deletingPathExtension }.flatMap { $0.isEmpty ? nil : $0 }
        return (gname ?? file ?? (first < partNames.count ? partNames[first] : "motion")) + " · \(r.parts.count) parts"
    }

    /// A row's native length: the trimmed range at the clip's own rate, at speed 1.
    func motionLength(_ r: MotionRow) -> Double {
        let c = rigs[r.parts[0]]!.clip, s = r.settings
        if let lay = c.seqLay(s) { return lay.L / (s.speed != 0 ? s.speed : 1) }
        return Double(max(1, s.range[1] - s.range[0])) / (c.fps != 0 ? c.fps : 24)
    }

    func motionSpan(_ r: MotionRow, duration: Double) -> MotionSpan {
        let c = rigs[r.parts[0]]!.clip
        return MotionSpan(r.settings, fps: c.fps, dur: duration, ignoreOffset: Self.mutated("spanIgnoresOffset"), seq: c.seqLay(r.settings), names: c.clips.map(\.name))
    }

    /// Loops the listed rows' ranges live on the stage at Speed until ■ Stop, the card closes, a render or Film preview
    /// starts, the scene is replaced, or the part is moved. Nothing runs once stopped. Only a preview: the play is not in
    /// any file and every render poses every clip.
    @discardableResult
    func startMotionPlay(rows keys: [RigSettings], solo: Bool, fromMotion: Bool = false) -> Bool {
        stopRigPlay()
        let all = motionRows().map(\.settings)
        let rows = Self.mutated("soloPlaysAll") ? all : keys.filter { k in all.contains { $0 === k } }
        guard !rows.isEmpty, stillJob == nil, !movieRecording, !filmPreviewing, isReady else { return false }
        let t0 = CACurrentMediaTime()
        let gen = sceneGeneration
        let timer = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] t in
            let alive = MainActor.assumeIsolated { () -> Bool in
                guard let self, let st = self.rigPlay, self.sceneGeneration == gen else { self?.stopRigPlay(); return false }
                if self.stillJob != nil || self.movieRecording || self.filmPreviewing { self.stopRigPlay(); return false }
                var frames: [Int: Double] = [:], shown: Double?
                for r in self.motionRows() where st.rows.contains(where: { $0 === r.settings }) {
                    let f = self.rigs[r.parts[0]]!.clip.playIndex(r.settings, elapsed: CACurrentMediaTime() - st.start)
                    for p in r.parts { frames[p] = f }
                    if r.parts.contains(self.motionPart) { shown = f }
                }
                if frames.isEmpty { self.stopRigPlay(); return false }
                self.showRigFrames(frames)
                self.rigPlay?.frames += 1
                self.motionCard?.sync(frame: shown)
                return true
            }
            if !alive { t.invalidate() }   // also when the document is gone
        }
        RunLoop.main.add(timer, forMode: .common)
        rigPlay = RigPlay(start: t0, rows: rows, solo: solo, fromMotion: fromMotion, timer: timer)
        syncMotionCards()
        return true
    }

    /// The part's own ▶ Play: its row alone, the others holding.
    @discardableResult
    func startRigPlay(_ pi: Int) -> Bool {
        guard let rp = rigs[pi] else { return false }
        return startMotionPlay(rows: [rp.settings], solo: true)
    }

    func stopRigPlay() {
        guard let p = rigPlay else { return }
        p.timer.invalidate()
        rigPlay = nil
        syncMotionCards()
    }

    /// Whether ▶ Play is running on the part's row.
    func rigPlaying(_ pi: Int) -> Bool {
        guard let p = rigPlay, let rp = rigs[pi] else { return false }
        return p.rows.contains { $0 === rp.settings }
    }

    func toggleRigPlay(_ pi: Int) {
        if rigPlaying(pi) { stopRigPlay() } else { startRigPlay(pi) }
    }

    /// Solo: the row alone plays, a second press stops it.
    func toggleSolo(_ r: MotionRow, fromMotion: Bool) {
        if let p = rigPlay, p.solo, p.rows.count == 1, p.rows[0] === r.settings { stopRigPlay() } else { startMotionPlay(rows: [r.settings], solo: true, fromMotion: fromMotion) }
    }

    func syncMotionCards() {
        motionCard?.sync()
        motionsCard?.sync()
    }

    // MARK: Film

    /// A Film with rigged parts plays them: the camera holds when there are fewer than two keys.
    var rigClipAny: Bool { !rigs.isEmpty }

    /// What to put back after a preview or render.
    func rigStand() -> RigStand? {
        guard !rigs.isEmpty, let r = viewport?.renderer else { return nil }
        var soups: [Int: (pos: [Float], nrm: [Float])] = [:], shown: [Int: Double?] = [:]
        for (pi, rp) in rigs {
            let c = r.scene.paintCorners(part: pi)
            soups[pi] = (c.pos, c.nrm); shown.updateValue(rp.shown, forKey: pi)   // a part never stepped stays "not stepped": assigning nil would drop the key
        }
        return RigStand(soups: soups, shown: shown)
    }

    func rigRestore(_ s: RigStand?) {
        guard let s, let vp = viewport, let r = vp.renderer else { return }
        _ = putRigSoups(s.soups, shown: s.shown, vp: vp, scene: r.scene)
    }

    /// Every rigged part at the sample the shot's own progress `p` (0...1 over `duration` seconds) puts it at.
    func rigFilmStep(at p: Double, duration: Double) {
        stopRigPlay()
        var frames: [Int: Double] = [:]
        for (pi, rp) in rigs where !(rp.clip.track != nil && Self.mutated("clipFilmStill")) {
            let f = rp.clip.sampleIndex(rp.settings, pShot: p, shotDuration: duration)
            if let was = rp.shown, abs(was - f) < 1e-4 { continue }
            frames[pi] = f
        }
        if !frames.isEmpty { showRigFrames(frames) }
    }

    // MARK: file

    /// Each rig's choices, and the pose on the stage, onto the document's part records. A document that holds geometry
    /// takes the pose as its points (the file Save writes); one without (the autosave's skeleton) records which sample.
    func writeRigs(into doc: RendreDocument) {
        let imports = doc.parts.indices.filter { doc.parts[$0].src == "import" }
        for (pi, k) in imports.enumerated() {
            if let rp = rigs[pi], let t = rp.clip.track { writeClip(rp, t, into: doc, part: k); continue }
            if let rp = rigs[pi], rp.clip.geo.morph != nil {
                writeMorph(rp, into: doc, part: k)
                if rp.clip.onlyMorphs { continue }
            }
            guard let rp = rigs[pi], var skin = doc.parts[k].raw[RigRecord.key]?.object,
                  let enc = RigRecord.encode(clip: rp.clip, settings: rp.settings, xform: rp.xform, file: rp.file, geometry: false).object else { continue }
            for key in ["fps", "rigId", "file", "settings", "xform"] { skin[key] = enc[key] }
            skin[RigRecord.shownKey] = nil
            if Self.mutated("soloSaved"), let p = rigPlay { doc.parts[k].raw["solo"] = .bool(p.solo) }   // red: the preview written to the file
            if let shown = rp.shown {
                if var m = doc.parts[k].mesh, m.triangleCount == rp.clip.geo.tri.count / 3 {
                    let pose = rp.clip.placedMesh(shown, rp.xform, seq: rp.settings)
                    m.positions.values = pose.pos
                    if m.normals != nil { m.normals!.values = pose.nrm }
                    doc.parts[k].mesh = m
                } else if doc.parts[k].mesh == nil {
                    skin[RigRecord.shownKey] = .num(shown)
                }
            }
            doc.parts[k].raw[RigRecord.key] = .object(skin)
        }
    }

    /// An Alembic part's record (the web's clipRef) and the frame on the stage as its points.
    private func writeClip(_ rp: RigPart, _ t: AlembicTrack, into doc: RendreDocument, part k: Int) {
        var rec = ClipRecord.encode(mesh: t.mesh, file: rp.file ?? "", settings: rp.settings, xform: rp.xform, over: doc.parts[k].raw[ClipRecord.key]).object ?? JSONObject()
        rec[RigRecord.shownKey] = nil; rec[ClipStore.heldKey] = nil
        if let shown = rp.shown {
            if var m = doc.parts[k].mesh {
                let pose = rp.clip.placedMesh(shown, rp.xform)
                if pose.pos.count != m.positions.values.count { m.uv = nil }
                m.positions.values = pose.pos
                m.normals = RendreGeometry(values: pose.nrm)
                doc.parts[k].mesh = m
                doc.parts[k].nrmFlat = false
            } else {
                rec[RigRecord.shownKey] = .num(shown)
                rec[ClipStore.heldKey] = .string(ClipStore.hold(t.mesh))
            }
        }
        doc.parts[k].raw[ClipRecord.key] = .object(rec)
    }

    /// A part with shape keys: its clipRef (the web's, kind "morph"). Shape keys alone also take the pose on the stage; a
    /// rig's pose is written by its skin record, and this record's then stands over it.
    private func writeMorph(_ rp: RigPart, into doc: RendreDocument, part k: Int) {
        var rec = ClipRecord.encodeMorph(clip: rp.clip, file: rp.file ?? "", settings: rp.settings, xform: rp.xform).object ?? JSONObject()
        if let shown = rp.shown {
            if var m = doc.parts[k].mesh {
                if rp.clip.onlyMorphs, m.triangleCount == rp.clip.geo.tri.count / 3 {
                    let pose = rp.clip.placedMesh(shown, rp.xform, seq: rp.settings)
                    m.positions.values = pose.pos
                    if m.normals != nil { m.normals!.values = pose.nrm }
                    doc.parts[k].mesh = m
                }
            } else {
                rec[RigRecord.shownKey] = .num(shown)
                rec[ClipStore.heldKey] = .string(ClipStore.hold(clip: rp.clip))
            }
        }
        doc.parts[k].raw[ClipRecord.key] = .object(rec)
    }

    // MARK: the Motion card

    /// The part's own card (right-click › Motion…, or Edit on the Motion card, which leaves a running preview running).
    func openMotion(_ pi: Int, keepPlaying: Bool = false) {
        guard let vp = viewport, vp.renderer != nil, rigs[pi] != nil, stillJob == nil, !movieRecording, !filmPreviewing else { return }
        if shotsCard != nil { closeShots() }
        if filmCard != nil { closeFilm() }
        if turntableCard != nil { closeTurntable() }
        if exportCard != nil { closeExport() }
        if motionsCard != nil { closeMotions(keepPlaying: keepPlaying) }
        if motionCard != nil, motionPart != pi { stopRigPlay() }
        motionPart = pi
        if motionCard == nil {
            let card = MotionCard(document: self)
            motionCard = card
            vp.showCard(card)
        }
        motionCard?.sync()
    }

    func closeMotion() {
        stopRigPlay()
        motionCard = nil
        motionPart = -1
        viewport?.showCard(nil)
    }

    // MARK: the Motion card (every moving row)

    /// LOOK / ANIMATION › Motion: the card of every moving row.
    func openMotions() {
        guard let vp = viewport, vp.renderer != nil, stillJob == nil, !movieRecording, !filmPreviewing else { return }
        if motionsCard != nil { return }
        if shotsCard != nil { closeShots() }
        if filmCard != nil { closeFilm() }
        if turntableCard != nil { closeTurntable() }
        if exportCard != nil { closeExport() }
        if motionCard != nil { closeMotion() }
        let card = MotionsCard(document: self)
        motionsCard = card
        vp.showCard(card)
        card.sync()
    }

    /// Closing the card ends a preview it started.
    func closeMotions(keepPlaying: Bool = false) {
        if !keepPlaying, rigPlay?.fromMotion == true { stopRigPlay() }
        motionsCard = nil
        viewport?.showCard(nil)
    }

    /// A rigged import opens the card once its scene is up; a saved scene, a plain model and an undo never do.
    /// A model file opened as the window's own source counts as an import on its first load only.
    func openMotionsAfterImport() {
        let opened = !sceneLoadedOnce && sourceURL.map { SceneSource.meshExtensions.contains($0.pathExtension.lowercased()) } == true
        sceneLoadedOnce = true
        guard autoMotionPending || opened || Self.mutated("autoOpenAlways") else { return }
        autoMotionPending = false
        if !rigs.isEmpty { openMotions() }
    }
}
