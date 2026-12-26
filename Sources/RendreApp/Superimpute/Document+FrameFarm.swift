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
        if lights.count > 8 { return "more than 8 lights are traced only on this Mac" }
        if let r = viewport?.renderer {
            for pi in 0 ..< r.scene.partCount where pi != r.scene.groundPart {
                if let rec = effectiveRecord(pi), MatRecord.truthy(rec["emitsLight"]) { return "a material that emits light is traced only on this Mac" }
            }
        }
        return nil
    }

    func frameFarmBlocker(_ m: MovieSpec) -> String? {
        guard let r = viewport?.renderer else { return "nothing is on the stage" }
        if m.alpha { return "a transparent movie is traced only on this Mac" }
        if r.photoShown { return "a movie with a photo is traced only on this Mac" }
        if m.denoise, !Self.mutated("denoiseFarmAllowed") { return "a denoised movie is traced and denoised only on this Mac" }
        if m.hasTracks || (anim.tracks != nil && Self.mutated("tracksFarmFromLive")), !Self.mutated("tracksFarmAllowed") { return "this animation's tracks (camera roll, moved parts, lights, emission) are stepped only on this Mac" }
        if Self.mutated("farmEverything") { return nil }
        if let why = labelFarmBlocker() { return why }
        if recut.base != nil && Prefs.viewCut { return "this scene's exact surfaces are cut to each frame's view, which only this Mac does" }
        if EnvLibrary.isDropped(env.slug) { return "the environment is a picture opened on this Mac, not in the scene file" }
        if r.scene.fieldPart >= 0 { return "this scene's volume field moves with the film's clock, which only this Mac traces" }
        if film.animateBreakup && !lights.isEmpty { return "Animate Breakup moves the lights with the film's clock, which only this Mac traces" }
        if lights.contains(where: { $0.audioReact.on }) { return "audio-reactive lights follow the track, which only this Mac traces" }
        if r.scene.accumBlocks != 1 { return "this scene's Filigrana opacity traces two accumulations, which only this Mac does" }
        return nil
    }

    /// The computers that may render this movie's frames: Use Other Computers on and one enabled.
    func frameFarmComputers() -> [Computer] {
        Prefs.useOtherComputers ? Computers.load().filter(\.enabled) : []
    }

    /// The scene as it stands on the stage at this frame, as a file another computer renders: the pose is the points (a rig's record,
    /// which would pose it again, is taken out), the film's keys and the queue are left out, and the camera is the same in every frame's
    /// file (the job carries the frame's own), so a movie that only moves its camera sends its scene once.
    func frameFarmBundle(camera frozen: OrbitCamera) throws -> (data: Data, hash: String) {
        let doc: RendreDocument
        if let u = sourceURL { doc = try SceneSource.document(from: u) } else {
            var root = JSONObject(); root["parts"] = .array([]); doc = try RendreDocument(root: root)
        }
        try compose(into: doc)
        if !Self.mutated("placeNotBaked") { Placement.bake(doc) }
        for k in doc.parts.indices { doc.parts[k].raw[RigRecord.key] = nil }
        doc.batch = nil; doc.customShots = nil; doc.keys = nil
        for key in ["looks", "thumb", "keysActive", "anim", "film"] { doc.scene[key] = nil }
        var cam = doc.camera ?? RendreCamera()
        cam.position = frozen.position; cam.target = frozen.target; cam.fovDegrees = frozen.fovDegrees; cam.shift = .zero
        doc.camera = cam
        let data = RendreGzip.compress(Self.encoded(doc, forDisk: false))
        return (data, Superimpute.sha256(data))
    }

    nonisolated static func cameraJSON(_ c: OrbitCamera) -> [String: Any] {
        ["pos": [c.position.x, c.position.y, c.position.z], "tgt": [c.target.x, c.target.y, c.target.z], "fov": c.fovDegrees]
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
            s.line = "Rendered in \(duration(seconds)) on this Mac alone" + (failed.isEmpty ? "." : ": " + failed.map { "\($0.name) \($0.word)" }.joined(separator: "; ") + ".")
            return s
        }
        let who = helped.map { "\($0.name) (it rendered \($0.frames) of \(N) frames)" }.joined(separator: " and ")
        s.line = "Rendered in \(duration(seconds)) with \(who)." + (s.aloneSeconds > 0 ? " This Mac alone: about \(duration(s.aloneSeconds))." : "")
        if !failed.isEmpty { s.line += " " + failed.map { "\($0.name) \($0.word); this Mac rendered its frames." }.joined(separator: " ") }
        return s
    }
}
