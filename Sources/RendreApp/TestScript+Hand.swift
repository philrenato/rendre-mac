import AppKit
import simd
import RendreScene

/// The `hand` op: what aimed lights, a locked view, the twist and the list's keys show, and the steps no other op takes.
extension TestScript {
    func handOp(_ a: [String: Any], _ rec: inout [String: Any]) async throws {
        let d = try doc()
        guard let vp = d.viewport, let r = vp.renderer else { throw TestError("no viewport") }
        switch a["do"] as? String ?? "state" {
        case "group":
            // the parts `parts` in one group, as ⌘-click and Group Parts make it
            d.groupPick = []
            d.selAdd(a["parts"] as? [Int] ?? [])
            d.groupPicked()
            closeUndoGroup()
        case "focusList":
            vp.parts.focusList()
        case "viewName":
            Document.scriptViewName = a["name"] as? String
        case "cameraCommand":
            // a command that moves the camera, by the call its menu item makes
            d.resetView(nil)
            d.cameraPreset("top")
            vp.dollyGesture(0.7)
            d.cameraSettled()
            closeUndoGroup()
        case "twist":
            // the trackpad's steps, [rotation, magnification, phase] each (NSEvent's gesture events can't be made)
            let phases: [String: NSEvent.Phase] = ["began": .began, "changed": .changed, "ended": .ended]
            for s in a["steps"] as? [[Any]] ?? [] where s.count == 3 {
                let turn = (s[0] as? NSNumber)?.doubleValue ?? 0, zoom = (s[1] as? NSNumber)?.doubleValue ?? 0
                let phase = phases[s[2] as? String ?? ""] ?? .changed
                if zoom != 0 { vp.pinch(zoom, phase: phase) } else { vp.twistStep(rotation: turn, magnification: 0, kind: Viewport.rotateGesture, phase: phase) }
                try await Task.sleep(nanoseconds: 30_000_000)
            }
            closeUndoGroup()
        case "ringDrag":
            // real presses: the grip dragged to `to` times its distance from the light
            let w = try window(d), o = vp.rigOverlay
            try await Task.sleep(nanoseconds: 300_000_000)
            guard case .one(let i)? = d.lightPick, let k = o.knob, let c = o.shape(i)?.center else {
                throw TestError("no size ring: picked \(String(describing: d.lightPick)), shown \(o.shown), ring \(o.ring?.count ?? 0), view \(vp.bounds.size)")
            }
            let f = a["to"] as? Double ?? 0.5
            let pts = (0 ... 6).map { n -> NSPoint in
                let s = 1 + (f - 1) * Double(n) / 6
                return o.convert(NSPoint(x: c.x + (k.x - c.x) * s, y: c.y + (k.y - c.y) * s), to: nil)
            }
            rec["hit"] = String(describing: type(of: w.contentView!.hitTest(w.contentView!.convert(pts[0], from: nil)) ?? NSView()))
            try await press(w, pts)
            closeUndoGroup()
        case "state": break
        default: throw TestError("hand: unknown step")
        }
        try await Task.sleep(nanoseconds: 100_000_000)
        func v(_ p: SIMD3<Double>) -> [Double] { [p.x, p.y, p.z] }
        let count = min(d.lights.count, 8)
        rec["lights"] = (0 ..< count).map { i -> [String: Any] in
            let w = r.lightWords(i).map(Double.init)
            return ["pos": [w[0], w[1], w[2]], "radius": w[3], "nrm": [w[4], w[5], w[6]],
                    "size": d.lights[i].radius, "aim": d.lights[i].aim ?? "", "part": d.aimedPart(i) ?? -1]
        }
        rec["subject"] = v(r.lightBounds.c)
        rec["centers"] = (0 ..< r.scene.partCount).map { i -> [Double] in
            guard let b = r.scene.shownBounds(part: i) else { return [] }
            return (0 ..< 3).map { Double(b.mn[$0] + b.mx[$0]) / 2 }
        }
        rec["names"] = d.partNames
        rec["lines"] = d.envDrawer?.rig.rows.map { $0.nameButton.attributedTitle.string } ?? []
        rec["armed"] = d.aimArmed ?? -1
        rec["selected"] = vp.selectedPart
        rec["envRot"] = d.env.rot
        if let c = vp.camera { rec["camera"] = CameraView(c).json }
        rec["views"] = d.cameraViews.map { ["name": $0.name, "lock": $0.lock] as [String: Any] }
        rec["viewTitles"] = vp.controls.look.views.itemTitles
        let p = vp.controls.look
        rec["lockButton"] = ["shown": !p.lockView.isHidden, "on": p.lockView.state == .on]
        rec["cameraControls"] = [p.angles.isEnabled, p.fit.isEnabled, p.lensChips.isEnabled, p.lens.slider.isEnabled, p.shiftV.slider.isEnabled, p.straighten.isEnabled]
        rec["cursor"] = vp.parts.headCursor ?? ""
        rec["groups"] = vp.parts.groupRows.map { ["id": $0.group.id, "collapsed": $0.group.collapsed, "members": $0.group.members] as [String: Any] }
        rec["undo"] = d.undoManager?.undoActionName ?? ""
        rec["ring"] = vp.rigOverlay.knob != nil
    }
}
