import AppKit
import AVFoundation
import UniformTypeIdentifiers
import RendreScene
import RendreShared

/// The rig with the environment intensity it dims (rt.lights, rt._envBeforeRig, rt.env.intensity): one undo step
/// restores all three.
struct RigState: Equatable {
    var lights: [SceneLight]
    var envBeforeRig: Double?
    var envIntensity: Double
    /// The scene key that keeps `envBeforeRig` with the rig it belongs to.
    static let beforeKey = "envBeforeRig"
}

extension Document {
    var rigState: RigState { RigState(lights: lights, envBeforeRig: envBeforeRig, envIntensity: env.intensity) }

    /// rtShotBounds({mode:'whole'}) over the stage as it is: shown imports, not excluded from framing, not "Soil".
    func lightBounds() -> LightRig.Bounds {
        let words = viewport?.renderer.map { r in (0 ..< r.scene.partCount).map { r.scene.partWord($0) } } ?? []
        let boxes = partBoxes.indices.compactMap { i -> (mn: SIMD3<Double>, mx: SIMD3<Double>)? in
            guard i < words.count ? words[i] & 0x8000_0000 == 0 : true, !(i < partExcluded.count && partExcluded[i]),
                  !(i < partNames.count && partNames[i] == "Soil") else { return nil }
            return partBoxes[i]
        }
        return LightRig.Bounds.union(boxes)
    }

    /// Wires the drawer's Light Rig fold to the document (called once, with the window).
    func wireLightRig(_ p: LightRigPanel) {
        p.onPreset = { [weak self] id in self?.applyLightPreset(id) }
        p.onAdd = { [weak self] in self?.addLight() }
        p.onClear = { [weak self] in self?.clearLights() }
        p.onRemove = { [weak self] i in self?.removeLight(i) }
        p.onOn = { [weak self] i, on in self?.setLightOn(i, on) }
        p.onEdit = { [weak self] i, l, trace, final in self?.lightEdited(i, l, trace: trace, final: final) }
        p.onPreview = { [weak self] in self?.toggleBreakupPreview() }
        p.onLoadAudio = { [weak self] in self?.chooseAudioTrack() }
        p.onClearAudio = { [weak self] in self?.setAudioBake(nil, action: "Clear Audio Track") }
        let folded = p.onFold
        p.onFold = { [weak self] in folded?(); self?.viewport?.rigOverlay.needsDisplay = true }
        p.onName = { [weak self] i in guard let self else { return }; if self.aimArmed == i { self.armAim(nil) } else { self.pickLight(i) } }
        p.menuFor = { [weak self] i in self?.lightMenu(i) }
        p.onHighlight = { [weak self] in self?.armHighlight(!(self?.highlightArmed ?? true)) }
        p.onHighlightTarget = { [weak self] strobe in self?.setHighlightTarget(strobe) }
    }

    /// Puts a rig on the stage without an undo step: the environment intensity it names, the renderer's words and
    /// layers (`trace`: placement changed, accumulation restarts) or only its mix (no restart), the drawer.
    func setRig(_ s: RigState, trace: Bool) {
        if s.lights.count != lights.count { armAim(nil) }
        lights = s.lights; envBeforeRig = s.envBeforeRig
        if env.intensity != s.envIntensity { var e = env; e.intensity = s.envIntensity; setEnv(e) }
        if case .one(let i)? = lightPick, i >= lights.count { lightPick = nil }
        if lights.isEmpty { lightPick = nil }
        pushLights(trace: trace)
        refreshParts()
        gumball?.sync()
    }

    /// EmitterLights, live: every visible part whose material says "Emits light" (with a glow above 0) has its flat faces fitted on the
    /// geometry as shown now and registered as area lights after the rig's own; run after a material change and a move.
    func refreshEmitters() {
        guard let vp = viewport, let r = vp.renderer else { return }
        var out: [SceneLight] = []
        for pi in 0 ..< r.scene.partCount where pi != r.scene.groundPart {
            guard r.scene.partWord(pi) & 0x8000_0000 == 0, let rec = effectiveRecord(pi), MatRecord.truthy(rec["emitsLight"]), rec.or("emisStr", 0) > 0 else { continue }
            let c = r.scene.paintCorners(part: pi)
            out += EmitterLights.lights(record: rec, part: pi, positions: c.pos, normals: c.nrm)
        }
        out = Array(out.prefix(max(0, LightRig.kernelMax - lights.count)))
        guard out != r.emitters else { return }
        r.setEmitters(out)
        vp.materialChanged()
        envDrawer?.rig.show(lights, active: r.activeLights)
    }

    func pushLights(trace: Bool, time t: Double = 0) {
        if let vp = viewport, let r = vp.renderer {
            if trace || r.lights.count != lights.count { r.setLights(lights, bounds: lightBounds(), time: t); vp.materialChanged() }
            else { r.setMix(lights); vp.remixChanged() }
        }
        envDrawer?.rig.show(lights, active: viewport?.renderer?.activeLights ?? lights.count)
        syncLightLines()
        viewport?.rigOverlay.needsDisplay = true
        syncAnimBreakupUI()
    }

    /// One undo step back to `old` (rtSnapshot), then `s`. Undo and redo re-trace.
    func commitRig(_ s: RigState, from old: RigState, trace: Bool, action: String) {
        if s != old, let um = undoManager {
            flushPendingEnvUndo()
            // its own group, closed here: one rig change is one step whatever event delivered it (with groupsByEvent on, a
            // group begun at level 0 sits inside the event's automatic group, which only the app's event loop closes)
            let own = um.groupingLevel == 0
            let byEvent = um.groupsByEvent
            if own { um.groupsByEvent = false; um.beginUndoGrouping() }
            um.registerUndo(withTarget: self) { doc in
                MainActor.assumeIsolated { doc.commitRig(old, from: s, trace: true, action: action) }
            }
            um.setActionName(action)
            if own { um.endUndoGrouping(); um.groupsByEvent = byEvent }
        }
        setRig(s, trace: trace)
    }

    /// rtLightEnvDimApply: the environment's intensity before the first light of a rig is kept (once); `target`, when
    /// given, becomes the intensity.
    private func dimmed(_ s: inout RigState, to target: Double?) {
        if s.envBeforeRig == nil { s.envBeforeRig = s.envIntensity }
        if let t = target { s.envIntensity = t }
    }

    /// rtLightEnvDimRestore: an empty rig gives the environment back its intensity.
    private func restored(_ s: inout RigState) {
        if let v = s.envBeforeRig { s.envIntensity = v; s.envBeforeRig = nil }
    }

    /// rtLightApplyPreset: the preset's lights (each on), the environment dimmed to the preset's envDim.
    func applyLightPreset(_ id: String) {
        guard viewport?.renderer != nil, let p = (try? SharedData.lightPresets(in: AppPaths.shared))?.presets.first(where: { $0.id == id }) else { return }
        var s = rigState
        s.lights = p.lights.map { SceneLight(az: $0.az, el: $0.el, dist: $0.dist, radius: $0.radius, color: $0.color, intensity: $0.intensity) }
        dimmed(&s, to: p.envDim)
        commitRig(s, from: rigState, trace: true, action: "Light Preset")
        viewport?.flash("\(p.name) — \(p.lights.count) light\(p.lights.count == 1 ? "" : "s")", seconds: 1.6)
    }

    /// rtLightAdd: up to 8; the first light of a rig dims the environment to 0.3.
    func addLight() {
        guard viewport?.renderer != nil, lights.count < LightRig.addMax else { return }
        var s = rigState
        s.lights.append(LightRig.added)
        dimmed(&s, to: s.lights.count == 1 ? LightRig.firstAddEnvDim : nil)
        commitRig(s, from: rigState, trace: true, action: "Add Light")
    }

    func removeLight(_ i: Int) {
        guard i >= 0, i < lights.count else { return }
        var s = rigState
        s.lights.remove(at: i)
        if s.lights.isEmpty { restored(&s) }
        commitRig(s, from: rigState, trace: true, action: "Remove Light")
    }

    /// rtLightClear: every light removed, the environment restored.
    func clearLights() {
        guard !lights.isEmpty else { return }
        var s = rigState
        s.lights = []
        restored(&s)
        commitRig(s, from: rigState, trace: true, action: "Clear Lights")
    }

    /// rtLightSetOn: the mix only.
    func setLightOn(_ i: Int, _ on: Bool) {
        guard i >= 0, i < lights.count else { return }
        var s = rigState
        s.lights[i].on = on
        commitRig(s, from: rigState, trace: false, action: on ? "Light On" : "Light Off")
    }

    /// A light's control moved: live while held (placement re-traces, color and intensity only re-mix), one undo step
    /// when released or typed. A color changes continuously: its step is registered once it rests.
    func lightEdited(_ i: Int, _ l: SceneLight, trace: Bool, final: Bool) {
        guard i >= 0, i < lights.count else { return }
        var s = rigState
        let colorOnly = s.lights[i].color != l.color && !final
        s.lights[i] = l
        if !final {
            if rigDragStart == nil { rigDragStart = rigState }
            setRig(s, trace: trace)
            if trace { viewport?.noteDrag() }
            if colorOnly {
                rigColorTimer?.invalidate()
                rigColorTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: false) { [weak self] _ in
                    MainActor.assumeIsolated { self?.settleRigDrag(action: "Light Color") }
                }
            }
            return
        }
        let from = rigDragStart ?? rigState
        rigDragStart = nil; rigColorTimer?.invalidate(); rigColorTimer = nil
        commitRig(s, from: from, trace: trace, action: Self.lightAction(from.lights[safe: i], l))
    }

    func settleRigDrag(action: String) {
        rigColorTimer = nil
        guard let from = rigDragStart else { return }
        rigDragStart = nil
        commitRig(rigState, from: from, trace: false, action: action)
    }

    static func lightAction(_ a: SceneLight?, _ b: SceneLight) -> String {
        guard let a else { return "Edit Light" }
        if a.breakup != b.breakup { return "Breakup" }
        if a.az != b.az || a.el != b.el || a.dist != b.dist { return "Move Light" }
        if a.radius != b.radius { return "Light Size" }
        if a.intensity != b.intensity { return "Light Intensity" }
        if a.color != b.color { return "Light Color" }
        return "Edit Light"
    }

    // MARK: breakup over time

    /// rtBreakupPreviewToggle: the breakup phase played against the wall clock (re-traced every 0.22 s) until stopped;
    /// stopping puts the phase back at t = 0.
    func toggleBreakupPreview() {
        if breakupPreviewTimer != nil { stopBreakupPreview(); return }
        let active = lights.compactMap(\.breakup).filter(\.on)
        guard !active.isEmpty else { viewport?.flash("Turn a light's Breakup on first.", seconds: 3); return }
        guard active.contains(where: \.moves) else { viewport?.flash("Set Drift U/V or Spin above 0 first — at all zero, nothing would move.", seconds: 4); return }
        let t0 = CACurrentMediaTime()
        breakupPreviewTimer = Timer.scheduledTimer(withTimeInterval: 0.22, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.pushLights(trace: true, time: CACurrentMediaTime() - t0) }
        }
        envDrawer?.rig.previewing = true
    }

    func stopBreakupPreview() {
        guard breakupPreviewTimer != nil else { return }
        breakupPreviewTimer?.invalidate(); breakupPreviewTimer = nil
        envDrawer?.rig.previewing = false
        pushLights(trace: true)
    }

    // MARK: Animate Breakup

    /// The Film and Shots rows show only while some light's breakup is on (rtSyncAnimBreakupUI).
    func syncAnimBreakupUI() {
        let shown = lights.contains { $0.breakup?.on == true }
        filmCard?.setAnimBreakup(shown: shown, on: film.animateBreakup)
        shotsCard?.setAnimBreakup(shown: shown, on: film.animateBreakup)
    }

    func toggleAnimateBreakup() {
        var f = film; f.animateBreakup.toggle(); setFilm(f)
        syncAnimBreakupUI()
    }

    /// rtFilmApplyRendre's breakup step: with Animate Breakup on, a frame at clip progress p evaluates the phase at
    /// p × duration (the frame's other look has just restarted accumulation).
    /// The frame's audio step too: audio-reactive lights take the track's loudness at p × duration.
    func applyBreakupPhase(at p: Double, duration: Double) {
        applyAudio(at: p * duration)
        guard film.animateBreakup, !lights.isEmpty, let r = viewport?.renderer else { return }
        r.setLights(lights, bounds: lightBounds(), time: p * duration)
        if let a = audioEnvelope(at: p * duration) { r.setMix(lights, envelope: a) }
        viewport?.materialChanged()
    }

    /// The phase back at t = 0 once a film or preview ends, and the lights at their own intensities.
    func resetBreakupPhase() {
        guard let r = viewport?.renderer else { return }
        if r.mixEnvelope != nil { r.setMix(lights); viewport?.remixChanged() }
        guard r.lightTime != 0 else { return }
        r.setLights(lights, bounds: lightBounds())
        viewport?.materialChanged()
    }

    // MARK: audio-reactive lights

    /// The track's loudness at `t` seconds, when a track is loaded and a light follows it.
    func audioEnvelope(at t: Double) -> Double? {
        guard let a = audioBake, lights.contains(where: { $0.audioReact.on }), !Self.mutated("audioIgnored") else { return nil }
        return a.at(t)
    }

    /// rtUploadLightMix(t): the present pass's mix at clip time `t` (no re-trace).
    func applyAudio(at t: Double) {
        guard let e = audioEnvelope(at: t), let vp = viewport, let r = vp.renderer else { return }
        r.setMix(lights, envelope: e)
        vp.remixChanged()
    }

    /// A script's answer for the track's open panel.
    nonisolated(unsafe) static var scriptAudioURL: URL?

    func chooseAudioTrack() {
        if let u = Self.scriptAudioURL { loadAudioTrack(u); return }
        guard let w = window else { return }
        let p = NSOpenPanel()
        p.allowedContentTypes = [.audio]
        p.message = "A track whose loudness drives the audio-reactive lights"
        p.beginSheetModal(for: w) { [weak self] r in MainActor.assumeIsolated { if r == .OK, let u = p.url { self?.loadAudioTrack(u) } } }
    }

    /// Load audio track…: the file decoded off the main thread into its envelope (rtDecodeAudioBake). One undo step.
    func loadAudioTrack(_ u: URL) {
        viewport?.showProgress("Listening to \(u.lastPathComponent)…", fraction: 0.5)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let r = Result { try Self.decodeAudio(u) }
            let box = Unchecked(r)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.viewport?.showProgress(nil)
                    switch box.value {
                    case .success(let a):
                        self.setAudioBake(a, action: "Load Audio Track")
                        self.viewport?.flash("Loaded \(a.name) (\(String(format: "%.1f", a.duration)) s). Turn on Audio-reactive on a light.", seconds: 4)
                    case .failure(let e): self.viewport?.flash("Couldn’t read that as audio: \(e.localizedDescription)", seconds: 6)
                    }
                }
            }
        }
    }

    func setAudioBake(_ a: AudioBake?, action: String) {
        let old = audioBake
        guard old != a else { return }
        flushPendingEnvUndo()
        undoManager?.registerUndo(withTarget: self) { doc in MainActor.assumeIsolated { doc.setAudioBake(old, action: action) } }
        undoManager?.setActionName(action)
        audioBake = a
        if a == nil { resetBreakupPhase() }
        envDrawer?.rig.showAudio(a)
        autosaveSoon()
    }

    /// Any file AVFoundation reads, to mono at its own rate.
    nonisolated static func decodeAudio(_ u: URL) throws -> AudioBake {
        let f = try AVAudioFile(forReading: u)
        let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: f.fileFormat.sampleRate, channels: f.fileFormat.channelCount, interleaved: false)!
        guard f.length > 0, f.length < 48_000 * 60 * 30, let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(f.length)) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        try f.read(into: buf)
        let n = Int(buf.frameLength), ch = Int(fmt.channelCount)
        var mono = [Float](repeating: 0, count: n)
        if let d = buf.floatChannelData { for c in 0 ..< ch { for i in 0 ..< n { mono[i] += d[c][i] / Float(ch) } } }
        return AudioBake(name: u.lastPathComponent, mono: mono, rate: fmt.sampleRate)
    }

    /// A Batch item's rig (lightsSnap), put on the stage for its render; the workspace's comes back after the run.
    func applyBatchLights(_ ls: [SceneLight]) {
        guard ls != lights else { return }
        lights = ls
        pushLights(trace: true)
    }
}

extension Array {
    subscript(safe i: Int) -> Element? { i >= 0 && i < count ? self[i] : nil }
}
