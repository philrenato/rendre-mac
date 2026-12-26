import AppKit
import simd
import RendreScene

/// Aim at… (the web's rtAim*): armed from a light's menu, a press on a part, on the stage or on its row in PARTS, keeps
/// the light pointed at it. Only the disk turns; the light stays where it was put. One undo step.
extension Document {
    static let aimHint = "Click a part: the light keeps pointing at it. Esc to stop."

    /// Waits for a part for light `i`; nil stops waiting.
    func armAim(_ i: Int?) {
        guard let vp = viewport else { return }
        let i = i.flatMap { $0 >= 0 && $0 < lights.count && vp.renderer != nil ? $0 : nil }
        guard i != aimArmed else { return }
        aimArmed = i
        if let i {
            if focusArmed { armFocusPick(false) }
            if highlightArmed { armHighlight(false) }
            if lightPick != .one(i) { pickLight(i) }
            vp.flash(Self.aimHint, seconds: 600)
            vp.window?.makeFirstResponder(vp)
            NSCursor.crosshair.set()
        } else {
            vp.unflash(Self.aimHint)
            NSCursor.arrow.set()
        }
        gumball?.sync()
        syncLightLines()
    }

    /// The part light `i` points at; nil for the subject, which a deleted part reads as.
    func aimedPart(_ i: Int) -> Int? {
        guard i >= 0, i < lights.count, let u = lights[i].aim, let pi = partUids.firstIndex(of: u),
              pi != viewport?.renderer?.scene.groundPart else { return nil }
        return pi
    }

    /// A light's line in the Light Rig: its number and, when it points at a part, the part's name.
    func lightLine(_ i: Int) -> String {
        if aimArmed == i { return "Light \(i + 1) →\u{a0}…" }
        return "Light \(i + 1)" + (aimedPart(i).map { " →\u{a0}" + ($0 < partNames.count ? partNames[$0] : "part") } ?? "")
    }

    func syncLightLines() { envDrawer?.rig.showLines(lights.indices.map(lightLine)) }

    /// The part's uid, one made for it when the file gave none.
    private func aimUid(_ pi: Int) -> String? {
        guard pi < partUids.count else { return nil }
        if let u = partUids[pi] { return u }
        let u = "u" + String(UInt32.random(in: 0 ... .max), radix: 36)
        partUids[pi] = u
        viewport?.renderer?.partUids = partUids
        return u
    }

    /// Points light `i` at part `pi`; nil, at the subject again.
    func aimLight(_ i: Int, at pi: Int?) {
        guard i >= 0, i < lights.count else { return }
        var s = rigState
        if let pi {
            guard pi != viewport?.renderer?.scene.groundPart, let u = aimUid(pi) else { return }
            s.lights[i].aim(at: u)
        } else { s.lights[i].aim(at: nil) }
        commitRig(s, from: rigState, trace: true, action: "Aim Light")
    }

    /// The part a press gave the armed light; a miss and the Floor say so and stay armed.
    func aimAt(_ pi: Int) {
        guard let i = aimArmed, let vp = viewport, let r = vp.renderer else { return }
        guard pi >= 0, pi < r.scene.partCount, pi != r.scene.groundPart else {
            vp.flash("Click a part of the model to aim the light at it.", seconds: 3); return
        }
        armAim(nil)
        aimLight(i, at: pi)
        vp.flash("Light \(i + 1) points at \(pi < partNames.count ? partNames[pi] : "the part").", seconds: 3)
    }

    /// The armed click on the stage.
    func aimClick(_ p: NSPoint) -> Bool {
        guard aimArmed != nil, let vp = viewport else { return false }
        aimAt(vp.part(at: p))
        return true
    }

    /// A press on a PARTS row while a light waits.
    func aimRow(_ pi: Int) -> Bool {
        guard aimArmed != nil else { return false }
        aimAt(pi)
        return true
    }

    /// Esc while armed.
    func aimEscape() -> Bool {
        guard aimArmed != nil else { return false }
        armAim(nil)
        return true
    }
}
