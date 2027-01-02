import AppKit
import RendreDoc
import RendreScene
import simd

/// The ANIMATION drawer's TRACKS rows: ◆ keys at the clock for the camera (with roll), the dome, a part's motion and a
/// light's or glowing part's colour; Colours… loads a per-frame colour file; every change is one undo step.
extension Document {
    /// The scene second the ANIMATION clock shows.
    var trackClock: Double {
        let n = Double(film.frames), span = anim.loop ? film.duration : max(0, n - 1) / Double(max(film.fps, 1))
        return animP * span
    }

    /// The scene second each frame of the last batch film item sampled its tracks at (a gate reads it).
    nonisolated(unsafe) static var lastBatchTrackSeconds: [Double] = []
    /// Each medium part's [part, densityScale, r, g, b] the stage held at each of those frames.
    nonisolated(unsafe) static var lastBatchMats: [[[Double]]] = []

    /// A script run's answer to Colours…'s open panel.
    nonisolated(unsafe) static var scriptTrackColoursURL: URL?

    /// One undo step back to `old`.
    func setTracks(_ new: AnimTracks?, action: String) {
        let old = anim.tracks
        guard new != old else { return }
        if !Self.mutated("trackNoUndo") {
            undoManager?.registerUndo(withTarget: self) { doc in MainActor.assumeIsolated { doc.setTracks(old, action: action) } }
            undoManager?.setActionName(action)
        }
        anim.tracks = new
        animTouch()
        updateChangeCount(.changeDone)
        animChanged()
    }

    private static func upsert(_ keys: inout [[Double]], _ key: [Double]) {
        keys.removeAll { abs($0[0] - key[0]) < 1e-3 }
        keys.append(key)
        keys.sort { $0[0] < $1[0] }
    }

    var trackKeyCount: Int {
        guard let t = anim.tracks else { return 0 }
        return t.camera.count + t.env.count + t.parts.reduce(0) { $0 + $1.keys.count } + t.lights.reduce(0) { $0 + $1.keys.count } + t.emis.reduce(0) { $0 + $1.keys.count } + t.mats.reduce(0) { $0 + $1.keys.count }
    }

    private func trackBusy() -> Bool {
        if movieRecording || animPlaying || stillJob != nil { viewport?.flash("◆ Key waits: stop the preview first.", seconds: 3); return true }
        return false
    }

    /// ◆ Camera: the camera as the stage holds it, roll included.
    func trackKeyCamera() {
        guard !Self.mutated("trackKeyDead"), !trackBusy(), let c = viewport?.camera else { return }
        var t = anim.tracks ?? AnimTracks()
        Self.upsert(&t.camera, [trackClock, c.position.x, c.position.y, c.position.z, c.target.x, c.target.y, c.target.z, c.fovDegrees,
                                Self.mutated("rollNotKeyed") ? 0 : c.roll])
        setTracks(t, action: "Camera Key")
        viewport?.flash("◆ camera key at \(String(format: "%.1f", trackClock)) s", seconds: 2)
    }

    /// Straight / Smooth: how the camera goes through its keys. One undo step.
    func setCameraSmooth(_ on: Bool) {
        guard var t = anim.tracks, t.cameraSmooth != on else { return }
        guard !trackBusy() else { viewport?.controls.animBox.sync(self); return }
        t.cameraSmooth = on && !Self.mutated("easeDead")
        setTracks(t, action: "Camera Path")
    }

    /// ◆ Dome: the dome's turn and intensity.
    func trackKeyDome() {
        guard !Self.mutated("trackKeyDead"), !trackBusy() else { return }
        var t = anim.tracks ?? AnimTracks()
        Self.upsert(&t.env, [trackClock, env.rot, env.intensity])
        setTracks(t, action: "Dome Key")
        viewport?.flash("◆ dome key at \(String(format: "%.1f", trackClock)) s", seconds: 2)
    }

    /// ◆ Part: the selected part turned `turn` degrees about the vertical through its middle and moved by `move` (mm).
    func trackKeyPart(turn: Double, move: SIMD3<Double>) {
        guard !Self.mutated("trackKeyDead"), !trackBusy() else { return }
        let pi = viewport?.selectedPart ?? -1
        guard pi >= 0, pi < partBoxes.count, let b = partBoxes[pi], pi != viewport?.renderer?.scene.groundPart else {
            viewport?.flash("Pick a part first, then ◆ Part.", seconds: 3); return
        }
        let per = max(mmPerUnit, 1e-9)
        var t = anim.tracks ?? AnimTracks()
        let key = [trackClock, turn, move.x / per, move.y / per, move.z / per]
        if let i = t.parts.firstIndex(where: { $0.parts == [pi] }) { Self.upsert(&t.parts[i].keys, key) }
        else {
            let mid = (b.mn + b.mx) / 2
            t.parts.append(AnimTracks.PartTrack(parts: [pi], pivot: mid, axis: SIMD3(0, 1, 0), keys: [key]))
        }
        if !Self.mutated("anchorSkipped") { anchorLabels(onParts: [pi]) }
        setTracks(t, action: "Part Key")
        viewport?.flash("◆ part key at \(String(format: "%.1f", trackClock)) s", seconds: 2)
    }

    /// ◆ Colour: the picked light's colour and intensity, else the selected glowing part's emission, at the clock.
    func trackKeyColour() {
        guard !Self.mutated("trackKeyDead"), !trackBusy() else { return }
        var t = anim.tracks ?? AnimTracks()
        if case .one(let i)? = lightPick, i >= 0, i < lights.count {
            let l = lights[i]
            let key = [trackClock, l.color[0], l.color[1], l.color[2], l.intensity]
            if let j = t.lights.firstIndex(where: { $0.light == i }) { Self.upsert(&t.lights[j].keys, key) } else { t.lights.append(AnimTracks.LightTrack(light: i, keys: [key])) }
        } else if let pi = viewport?.selectedPart, pi >= 0, let rec = effectiveRecord(pi), rec.or("emisStr", 0) > 0 {
            let e = rec["emis"].flatMap { v -> [Double]? in if case .array(let a) = v { return a.compactMap { if case .number(let n) = $0 { return n }; return nil } }; return nil } ?? [1, 1, 1]
            let key = [trackClock, e.count > 0 ? e[0] : 1, e.count > 1 ? e[1] : 1, e.count > 2 ? e[2] : 1, rec.or("emisStr", 0)]
            if let j = t.emis.firstIndex(where: { $0.part == pi }) { Self.upsert(&t.emis[j].keys, key) } else { t.emis.append(AnimTracks.EmisTrack(part: pi, keys: [key])) }
        } else { viewport?.flash("Pick a light or a glowing part first, then ◆ Color.", seconds: 3); return }
        setTracks(t, action: "Color Key")
        viewport?.flash("◆ color key at \(String(format: "%.1f", trackClock)) s", seconds: 2)
    }

    /// The scene second the clock runs to (the last frame, or the whole length when it loops).
    var trackSpan: Double { anim.loop ? film.duration : max(0, Double(film.frames) - 1) / Double(max(film.fps, 1)) }

    /// The selected part's material key as it stands: [t, densityScale (0 with no medium), r, g, b].
    private func materialKey(_ pi: Int, at t: Double) -> [Double]? {
        guard let rec = effectiveRecord(pi), let b = rec.vec("base"), b.count >= 3 else { return nil }
        return [t, rec.sub("medium")?.num("densityScale", 1) ?? 0, MatRecord.at(b, 0), MatRecord.at(b, 1), MatRecord.at(b, 2)]
    }

    private func selectedMaterialPart() -> Int? {
        guard let pi = viewport?.selectedPart, pi >= 0, pi != viewport?.renderer?.scene.groundPart, effectiveRecord(pi) != nil else {
            viewport?.flash("Pick a part first.", seconds: 3); return nil
        }
        return pi
    }

    /// ◆ Material: the selected part's medium density and base colour, at the clock.
    func trackKeyMaterial() {
        guard !Self.mutated("trackKeyDead"), !trackBusy(), let pi = selectedMaterialPart(), let key = materialKey(pi, at: trackClock) else { return }
        var t = anim.tracks ?? AnimTracks()
        if let j = t.mats.firstIndex(where: { $0.part == pi }) { Self.upsert(&t.mats[j].keys, key) } else { t.mats.append(AnimTracks.MatTrack(part: pi, keys: [key])) }
        setTracks(t, action: "Material Key")
        viewport?.flash("◆ material key at \(String(format: "%.1f", trackClock)) s", seconds: 2)
    }

    /// The share of the full density a steep starts at.
    static let steepStart = 0.12

    /// The keys of a steep over `span` seconds ending at `end` (the part's own [density, r, g, b]): the colour stays the part's own
    /// (steeping is concentration: the same absorption with the density rising) and the density runs from `steepStart` of the end's
    /// along an ease-out (strong at first, then settling), as seven keys of straight lines. Colour keys stay available by hand.
    static func steepKeys(end: [Double], span: Double) -> [[Double]] {
        let n = 6
        return (0 ... n).map { i in
            let u = Double(i) / Double(n), e = 1 - (1 - u) * (1 - u)
            return [span * u, end[0] * (steepStart + (1 - steepStart) * e), end[1], end[2], end[3]]
        }
    }

    /// Steep: the selected medium part goes from weak to its own full strength over the film: density from 12% to 100%, its own colour throughout.
    func trackSteep() {
        guard !trackBusy(), let pi = selectedMaterialPart(), let end = materialKey(pi, at: 0) else { return }
        guard effectiveRecord(pi)?.sub("medium") != nil else { viewport?.flash("Pick a liquid or other medium first.", seconds: 3); return }
        var t = anim.tracks ?? AnimTracks()
        let keys = Self.steepKeys(end: Array(end.dropFirst()), span: max(trackSpan, 0.1))
        if let j = t.mats.firstIndex(where: { $0.part == pi }) { t.mats[j].keys = keys } else { t.mats.append(AnimTracks.MatTrack(part: pi, keys: keys)) }
        setTracks(t, action: "Steep")
        viewport?.flash("Steep over \(String(format: "%.1f", trackSpan)) s", seconds: 2)
    }

    /// Colours…: a per-frame colour file ({"fps", "frames": [["#rrggbb", ...], ...]}). Entry i drives rig light i when the rig has
    /// lights, else the i-th glowing part; black is off.
    func chooseTrackColours() {
        if let u = Self.scriptTrackColoursURL { loadTrackColours(u); return }
        guard let w = window else { return }
        let p = NSOpenPanel()
        p.allowedContentTypes = [.json]
        p.message = "A file of per-frame colors: fps and frames of #rrggbb lists, one entry per light."
        p.beginSheetModal(for: w) { [weak self] r in MainActor.assumeIsolated { if r == .OK, let u = p.url { self?.loadTrackColours(u) } } }
    }

    func loadTrackColours(_ u: URL) {
        guard !trackBusy() else { return }
        guard let data = try? Data(contentsOf: u), case .object(let o)? = try? JSONCodec.parse(data), let fps = o["fps"]?.double, fps > 0,
              let rows = o["frames"]?.array, !rows.isEmpty else { viewport?.flash("Couldn’t read that color file.", seconds: 4); return }
        let frames: [[[Double]]] = rows.compactMap { r in
            guard let a = r.array else { return nil }
            return a.compactMap { c -> [Double]? in
                guard let s = c.string?.trimmingCharacters(in: CharacterSet(charactersIn: "# ")), s.count == 6, let v = UInt32(s, radix: 16) else { return nil }
                return [Double((v >> 16) & 255) / 255, Double((v >> 8) & 255) / 255, Double(v & 255) / 255]
            }
        }
        let n = frames.map(\.count).min() ?? 0
        guard n > 0 else { viewport?.flash("That color file has no colors.", seconds: 4); return }
        var t = anim.tracks ?? AnimTracks()
        func linear(_ c: Double) -> Double { c > 0.04045 ? pow((c + 0.055) / 1.055, 2.4) : c / 12.92 }
        if !lights.isEmpty {
            t.lights = (0 ..< min(n, lights.count)).map { i in
                AnimTracks.LightTrack(light: i, keys: frames.enumerated().map { f, row in
                    let c = row[i], m = max(c[0], c[1], c[2])
                    return [Double(f) / fps, c[0], c[1], c[2], m < 0.01 ? 0 : lights[i].intensity]
                })
            }
        } else {
            guard let r = viewport?.renderer else { return }
            let glowing = (0 ..< r.scene.partCount).filter { $0 != r.scene.groundPart && (effectiveRecord($0)?.or("emisStr", 0) ?? 0) > 0 }
            guard !glowing.isEmpty else { viewport?.flash("No lights or glowing parts to take the colors.", seconds: 4); return }
            t.emis = glowing.prefix(n).enumerated().map { i, pi in
                let s = effectiveRecord(pi)?.or("emisStr", 0) ?? 1
                return AnimTracks.EmisTrack(part: pi, keys: frames.enumerated().map { f, row in
                    let c = row[i].map(linear), m = max(c[0], c[1], c[2])
                    return m < 0.003 ? [Double(f) / fps, 1, 1, 1, 0] : [Double(f) / fps, c[0] / m, c[1] / m, c[2] / m, s * m]
                })
            }
        }
        setTracks(t, action: "Load Colors")
        viewport?.flash("Colors loaded: \(n) \(lights.isEmpty ? "glowing part" : "light")\(n == 1 ? "" : "s"), \(frames.count) frames.", seconds: 3)
    }

    func trackClear() {
        guard anim.tracks != nil, !trackBusy() else { return }
        setTracks(nil, action: "Clear Tracks")
    }

    /// The Roll control: the camera turned about its sight line; one undo step on release.
    func setCameraRoll(_ deg: Double, final: Bool) {
        if undoManager?.isUndoing != true, undoManager?.isRedoing != true, viewport?.viewRests() == true { return }
        guard let vp = viewport, var c = vp.camera else { return }
        let from = rollDragStart ?? c.roll
        if rollDragStart == nil { rollDragStart = c.roll }
        c.roll = max(-45, min(45, deg))
        vp.camera = c
        if final {
            rollDragStart = nil
            if abs(from - c.roll) > 1e-9, !Self.mutated("trackNoUndo") {
                undoManager?.registerUndo(withTarget: self) { doc in MainActor.assumeIsolated { doc.setCameraRoll(from, final: true) } }
                undoManager?.setActionName("Camera Roll")
            }
            updateChangeCount(.changeDone)
        }
    }

    /// Labels on `parts` that ride no part yet take the part's corners, so they travel when the part is moved. One undo step.
    func anchorLabels(onParts parts: [Int]) {
        var st = labels
        var changed = false
        for pi in parts {
            guard var ls = Optional(st.list(pi)), ls.contains(where: { $0.anchor == nil }), let an = labelAnchor(pi) else { continue }
            for k in ls.indices where ls[k].anchor == nil { ls[k].anchor = an; changed = true }
            st.set(pi, ls)
        }
        if changed { commitLabels(st, from: labels, actionName: "Label Anchor") }
    }

    /// Film denoise (File: film.denoise): one undo step.
    func setFilmBlur(_ v: Double) {
        let b = FilmSettings.shutter(v)
        guard !movieRecording, !animPlaying, film.blur != b else { return }
        var f = film; f.blur = b
        setFilm(f)
    }

    func setFilmDenoise(_ on: Bool) {
        guard !movieRecording, !animPlaying, film.denoise != on else { return }
        var f = film; f.denoise = on
        if !Self.mutated("trackNoUndo") {
            undoManager?.registerUndo(withTarget: self) { doc in MainActor.assumeIsolated { doc.setFilmDenoise(!on) } }
            undoManager?.setActionName("Film Denoise")
        }
        setFilm(f)
    }
}
