import AppKit
import RendreDoc
import RendreScene
import RendreShared
import RendreSuperimpute

/// What a movie's frame farm did, for its end line and the gates.
struct FarmSummary {
    var line = ""
    /// Frames each computer rendered, this Mac first.
    var shares: [(name: String, frames: Int)] = []
    var states: [String] = []
    var bytesIn = 0, bytesUp = 0
    var aloneSeconds = 0.0
    /// Frames given back to this Mac, with why.
    var givenBack: [String] = []
}

extension Document {
    /// Why this movie's frames cannot go to another computer (nil: they can). Each is something a frame's scene file does not carry, so
    /// the other computer would render another picture.
    /// Another computer draws no video, glow or round crop on a label: it would show the saved still, so a scene wearing one is
    /// traced only on this Mac.
    func labelFarmBlocker() -> String? {
        if let why = lightFarmBlocker() { return why }
        guard !Self.mutated("labelFarmAllowed") else { return nil }
        let ls = labels.all.filter { !$0.hidden }
        if ls.contains(where: { $0.video != nil }) { return "a video label plays only on this Mac" }
        if ls.contains(where: { $0.emissive > 0 }) { return "a glowing label is lit only on this Mac" }
        if ls.contains(where: { $0.round }) { return "a round label is cropped only on this Mac" }
        return nil
    }

    /// Another computer's kernel samples at most 8 lights and has no light-emitting faces: a rig of more, or a material that
    /// emits light, would be drawn there as another picture.
    func lightFarmBlocker() -> String? {
        guard !Self.mutated("lightsFarmAllowed") else { return nil }
        if lights.count > 8 { return "more than 8 lights draw only on this Mac" }
        if let r = viewport?.renderer {
            for pi in 0 ..< r.scene.partCount where pi != r.scene.groundPart {
                if let rec = effectiveRecord(pi), MatRecord.truthy(rec["emitsLight"]) { return "a material that emits light draws only on this Mac" }
            }
        }
        return nil
    }

    func frameFarmBlocker(_ m: MovieSpec) -> String? {
        guard let r = viewport?.renderer else { return "nothing is on the stage" }
        if Self.mutated("farmEverything") { return nil }
        if m.blur > 0 { return "motion blur draws only on this Mac" }
        if let why = labelFarmBlocker() { return why }
        // the two editions resample a photo a few levels apart at its edges, more than a frame may differ
        if viewport?.renderer?.photoShown == true { return "a photo behind the model draws only on this Mac" }
        if m.hasTracks, let why = partTracksFarmBlocker() { return why }
        if let why = cutFarmBlocker() { return why }
        if EnvLibrary.isDropped(env.slug) { return "an environment made from a picture stays on this Mac" }
        if r.scene.fieldPart >= 0 { return "a moving volume field draws only on this Mac" }
        if speckMotion.contains(where: { $0.drift > 0 }) { return "drifting specks move only on this Mac" }
        if film.animateBreakup && !lights.isEmpty { return "Animate Breakup draws only on this Mac" }
        if lights.contains(where: { $0.audioReact.on }) { return "audio-reactive lights draw only on this Mac" }
        if r.scene.accumBlocks != 1 { return "Filigrana opacity draws only on this Mac" }
        return nil
    }

    /// Part tracks move on another computer as they do here; what rides the moving parts and is worked out from them does not.
    func partTracksFarmBlocker() -> String? {
        guard let tr = anim.tracks, tr.movesParts else { return nil }
        let moving = Set(tr.parts.flatMap(\.parts))
        if labels.all.contains(where: { !$0.hidden && $0.anchor != nil }) { return "a label on a moving scene draws only on this Mac" }
        if lights.contains(where: { l in l.aim.map { uid in moving.contains { $0 < partUids.count && partUids[$0] == uid } } == true }) { return "a light aimed at a moving part draws only on this Mac" }
        return nil
    }

    /// Surfaces cut finer for the view (3DM, STEP) go to another computer as their own file; painted ones do not, since the
    /// paint lies on the cut's triangles.
    func cutFarmBlocker() -> String? {
        recut.drawn.keys.contains { !(paintLogs[$0] ?? []).isEmpty } ? "paint on a refined surface draws only on this Mac" : nil
    }

    /// The scene's meshes as the stage traces them when surfaces are cut finer for the view than the file holds: a second file for
    /// another computer, which traces it under the first file's lights and floor. Nil when the file's own meshes are what is drawn.
    func farmGeometry(_ doc: RendreDocument) -> (data: Data, hash: String)? {
        guard !recut.drawn.isEmpty, let sc = viewport?.renderer?.scene, !Self.mutated("farmNoCut") else { return nil }
        var parts = doc.parts
        let imports = parts.indices.filter { parts[$0].src == "import" }
        let n = imports.count, order = partOrder.count == n && Set(partOrder) == Set(0 ..< n) ? partOrder : Array(0 ..< n)
        for (k, slot) in imports.enumerated() where recut.drawn[order[k]] != nil {
            let soup = sc.drawnRestSoup(part: order[k])
            guard !soup.pos.isEmpty else { continue }
            parts[slot].mesh = RendreMesh(positions: RendreGeometry(values: soup.pos), normals: RendreGeometry(values: soup.nrm))
            parts[slot].nrmFlat = false
            for key in ["paint", "exact", "posFromExact", Placement.key] { parts[slot].raw[key] = nil }
        }
        let data = RendreGzip.compress(Self.encoded(doc.copy(parts: parts), forDisk: false))
        return (data, Superimpute.sha256(data))
    }

    /// The parts as they stand when a track moves them, a row per part for another computer, by the part's place in the scene
    /// file's import order: [index, d, axis, radians, pivot]. Nil when nothing has moved.
    func farmMovedRows() -> [[Double]]? {
        guard let now = viewport?.renderer?.scene.moved?.current, viewport?.renderer?.scene.moved != nil, !Self.mutated("farmNoMoved") else { return nil }
        let n = partUids.count, order = partOrder.count == n && Set(partOrder) == Set(0 ..< n) ? partOrder : Array(0 ..< n)
        return now.sorted { $0.key < $1.key }.map { pi, x in
            let a = x.ax ?? .zero
            return [Double(order.firstIndex(of: pi) ?? pi), x.d.x, x.d.y, x.d.z, a.x, a.y, a.z, x.ang, x.piv.x, x.piv.y, x.piv.z]
        }
    }

    /// The computers that may render this movie's frames: Use Other Computers on and one enabled.
    func frameFarmComputers() -> [Computer] {
        Prefs.useOtherComputers ? Computers.load().filter(\.enabled) : []
    }

    /// The scene as it stands on the stage at this frame, as a file another computer renders: the pose is the points (a rig's record,
    /// which would pose it again, is taken out), the film's keys and the queue are left out, and the camera is the same in every frame's
    /// file (the job carries the frame's own), so a movie that only moves its camera sends its scene once.
    func frameFarmBundle(camera frozen: OrbitCamera) throws -> (data: Data, hash: String, geometry: (data: Data, hash: String)?) {
        let doc: RendreDocument
        if let u = sourceURL { doc = try SceneSource.document(from: u) } else {
            var root = JSONObject(); root["parts"] = .array([]); doc = try RendreDocument(root: root)
        }
        try compose(into: doc)
        if !Self.mutated("placeNotBaked") { Placement.bake(doc) }
        for k in doc.parts.indices { doc.parts[k].raw[RigRecord.key] = nil; doc.parts[k].raw[ClipRecord.key] = nil }
        doc.batch = nil; doc.customShots = nil; doc.keys = nil
        for key in ["looks", "thumb", "keysActive", "anim", "film"] { doc.scene[key] = nil }
        var cam = doc.camera ?? RendreCamera()
        cam.position = frozen.position; cam.target = frozen.target; cam.fovDegrees = frozen.fovDegrees; cam.shift = frozen.shift
        cam.raw["roll"] = frozen.roll == 0 ? nil : .num(frozen.roll)
        doc.camera = cam
        let data = RendreGzip.compress(Self.encoded(doc, forDisk: false))
        return (data, Superimpute.sha256(data), farmGeometry(doc))
    }

    /// The camera a job or a frame carries. Roll and shift are sent when set; a shift needs a worker that says "shift".
    nonisolated static func cameraJSON(_ c: OrbitCamera) -> [String: Any] {
        var o: [String: Any] = ["pos": [c.position.x, c.position.y, c.position.z], "tgt": [c.target.x, c.target.y, c.target.z], "fov": c.fovDegrees]
        if c.roll != 0, !mutated("farmNoRoll") { o["roll"] = c.roll }
        if c.shift != .zero { o["shift"] = [c.shift.x, c.shift.y] }
        return o
    }

    /// "Rendered in 6 min 10 s with Studio PC (it rendered 17 of 48 frames). This Mac alone: about 9 min.", or what stopped and why.
    nonisolated static func farmSummary(_ farm: FrameFarm, macFrames: Int, macLanded: Int, macSeconds: Double, frames N: Int, seconds: Double, otherSeconds: Double,
                                        givenBack: [String]) -> FarmSummary {
        var s = FarmSummary()
        let shares = farm.shares()
        // frames that stand in the film (a frame both computers rendered counts for the copy that landed first), so the shares add up to N
        s.shares = [("This Mac", Self.mutated("farmCountsEarly") ? macFrames : macLanded)] + shares.map { ($0.name, $0.frames) }
        s.states = farm.states(); s.bytesIn = farm.bytesIn; s.bytesUp = farm.bytesUp; s.givenBack = givenBack
        let helped = shares.filter { $0.frames > 0 }
        let failed = farm.rows(total: N).filter(\.failed)
        // this Mac alone: the rate it rendered at over every frame; no claim from fewer than 3 frames or under 4 s of tracing
        if macFrames >= 3, macSeconds >= 4 { s.aloneSeconds = macSeconds / Double(macFrames) * Double(N) + otherSeconds }
        if helped.isEmpty {
            let why = failed.isEmpty ? farm.idleReasons().map { "\($0.name) \($0.why)" } : failed.map { "\($0.name) \($0.word)" }
            s.line = "Rendered in \(duration(seconds)) on this Mac alone" + (why.isEmpty ? "." : ": " + why.joined(separator: "; ") + ".")
            return s
        }
        let who = helped.map { "\($0.name) (it rendered \($0.frames) of \(N) frames)" }.joined(separator: " and ")
        s.line = "Rendered in \(duration(seconds)) with \(who)." + (s.aloneSeconds > 0 ? " This Mac alone: about \(duration(s.aloneSeconds))." : "")
        if !failed.isEmpty { s.line += " " + failed.map { "\($0.name) \($0.word); this Mac rendered its frames." }.joined(separator: " ") }
        return s
    }
}
