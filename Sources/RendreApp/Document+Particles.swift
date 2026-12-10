import AppKit
import RendreDoc
import RendreScene
import RendreShared

/// Particles in a medium (Particles): the specks are derived render parts after the cage's, built when the scene is packed.
/// A change to a part's `medium.particles` rebuilds the stage the way Filigrana's switch does (a scene swap, no undo step of
/// its own: the material edit that caused it is the one step, and undoing it rebuilds again).
extension Document {
    /// medium.particles of a record when it is on (count 1 or more), else nil.
    static func particleNumbers(_ r: MatRecord?) -> [String: JSONValue]? {
        guard let p = r?.sub("medium")?.sub("particles"), p.num("count", 0) >= 1 else { return nil }
        return p.fields
    }

    /// What every part's material asks for now, by part index.
    func currentParticles() -> [Int: [String: JSONValue]] {
        var out: [Int: [String: JSONValue]] = [:]
        for pi in 0 ..< libRows.count { if let p = Self.particleNumbers(effectiveRecord(pi)) { out[pi] = p } }
        return out
    }

    /// The load's end: what was built, and which render parts are each part's specks.
    func adoptParticles(_ t: MaterialTable, partCount: Int) {
        particleBuilt = currentParticles()
        speckParts = []
        var i = 0
        for o in t.overrides where o.string("cat") == "Filigrana" || o.string("cat") == "Particles" {
            if o.string("cat") == "Particles", let k = o["owner"]?.double { speckParts.append((partCount + i, Int(k))) }
            i += 1
        }
    }

    /// After a material commit: the stage rebuilds when the particle numbers no longer match what was built.
    func particlesCommitted() {
        guard !loading, viewport?.renderer != nil, canSwapScene else { return }
        let now = currentParticles()
        guard now != particleBuilt, !Self.mutated("particlesNoRebuild") else { return }
        particleBuilt = now
        rebuildForParticles()
    }

    func rebuildForParticles() {
        guard let vp = viewport else { return }
        do {
            let cur = try RendreDocument.load(data: data(ofType: DocumentTypes.rendre))
            if vp.selectedPart >= 0 { pendingSelection = vp.selectedPart }
            reopenEditorPart = editorPart
            swapScene(to: cur, actionName: "Particles", message: nil, undoable: false)
        } catch {
            vp.flash("Couldn’t rebuild the specks: \(error)", seconds: 5)
        }
    }

    /// The editor was open on a part when the stage rebuilt: it opens again on it.
    func reopenEditorAfterRebuild() {
        let pi = reopenEditorPart
        reopenEditorPart = -1
        if pi >= 0 { openEditor(pi) }
    }

    /// A part shown or hidden: its specks follow.
    func followSpecks(_ pi: Int, hidden: Bool) {
        guard let r = viewport?.renderer else { return }
        for (rp, owner) in speckParts where owner == pi && rp < r.scene.renderPartCount {
            let w = r.scene.partWord(rp)
            r.scene.setPartWord(rp, hidden ? (w | 0x8000_0000) : (w & 0x7fff_ffff))
        }
    }
}

extension Document {
    /// The specks at a fraction u of the film's loop (u 0 and 1 are the still places). Only the sphere data and the sphere
    /// structure are rewritten; the triangle structure is left alone. Cost of the last step in `lastSpeckStepSeconds`.
    func stepSpecks(u: Double) {
        guard speckMotion.contains(where: { $0.drift > 0 }), let r = viewport?.renderer, u != speckLoopU else { return }
        let t0 = Date()
        var cs: [SIMD3<Float>] = [], rs: [Float] = []
        for d in speckMotion {
            for k in d.specks {
                cs.append(d.drift > 0 && !Self.mutated("driftStill") ? Particles.position(k, u: u, speed: d.speed) : SIMD3(k.x, k.y, k.z)); rs.append(k.r)
            }
        }
        do {
            try r.scene.moveSpheres(first: speckFirstSphere, centres: cs, radii: rs)
            speckLoopU = u
            Self.lastSpeckStepSeconds = Date().timeIntervalSince(t0)
            viewport?.materialChanged()
        } catch { viewport?.flash("Specks: \(error)", seconds: 4) }
    }
    nonisolated(unsafe) static var lastSpeckStepSeconds = 0.0
}
