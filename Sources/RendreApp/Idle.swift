import AppKit

/// Preferences › Auto-rotate when idle (prefs.autoRotate, off here by default: a drifting view never converges): after
/// 4 s with no mouse, trackpad or key input the front stage turns about its target at OrbitControls' autoRotateSpeed,
/// rotate speed × 2, one turn in 30 s at 1×. A drift registers no undo step and leaves the scene unedited.
@MainActor
enum AutoRotate {
    static let onKey = "autoRotate", speedKey = "rotSpeed"
    static var on: Bool { scriptOn ?? (TestScript.path == nil && UserDefaults.standard.bool(forKey: onKey)) }
    /// A script run's setting and stage (a script's app is never active, so it has no main window to drift).
    static var scriptOn: Bool?
    static weak var scriptStage: Document?
    static var speed: Double { let v = UserDefaults.standard.double(forKey: speedKey); return v >= 0.2 && v <= 4 ? v : 1 }
    static let idleSeconds = 4.0
    static var lastInput = CACurrentMediaTime()
    private static var monitor: Any?, timer: Timer?, lastTick = 0.0

    static func start() {
        guard monitor == nil else { refresh(); return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .leftMouseDragged,
                                                              .rightMouseDragged, .scrollWheel, .magnify, .keyDown]) { e in
            MainActor.assumeIsolated { lastInput = CACurrentMediaTime() }
            return e
        }
        refresh()
    }

    static func refresh() {
        timer?.invalidate(); timer = nil
        guard on else { return }
        lastInput = CACurrentMediaTime(); lastTick = lastInput
        let t = Timer(timeInterval: 1.0 / 60, repeats: true) { _ in MainActor.assumeIsolated { tick() } }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private static func tick() {
        let now = CACurrentMediaTime()
        defer { lastTick = now }
        guard now - lastInput > idleSeconds,
              let doc = scriptStage ?? (NSApp.isActive ? NSApp.mainWindow.flatMap({ NSDocumentController.shared.document(for: $0) }) as? Document : nil) else { return }
        doc.drift(min(0.1, now - lastTick) * speed * 2 * Double.pi / 30)
    }
}

/// Preferences › Reference image: a photo ghosted over every stage, under the panels, to compare a real object's
/// proportions against. Never rendered, saved or exported.
@MainActor
enum ReferenceImage {
    static var image: NSImage? { didSet { changed() } }
    /// 0.05…0.9, and the share of the stage's width (0.95 × of its height) the photo may fill, 0.2…1.
    static var opacity = 0.35 { didSet { changed() } }
    static var size = 0.7 { didSet { changed() } }
    static let changedNote = Notification.Name("RendreReferenceImage")
    private static func changed() { NotificationCenter.default.post(name: changedNote, object: nil) }
}

final class ReferenceImageView: NSImageView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// Centered in `area`, the image's aspect kept, inside size × the width and 0.95 size × the height.
    func update(in area: NSRect) {
        guard let img = ReferenceImage.image, img.size.width > 0, img.size.height > 0 else { isHidden = true; image = nil; return }
        if image !== img { image = img }
        imageScaling = .scaleProportionallyUpOrDown
        alphaValue = ReferenceImage.opacity
        let s = ReferenceImage.size
        let k = min(area.width * s / img.size.width, area.height * s * 0.95 / img.size.height)
        let w = img.size.width * k, h = img.size.height * k
        frame = NSRect(x: area.midX - w / 2, y: area.midY - h / 2, width: w, height: h)
        isHidden = false
    }
}

extension Document {
    /// One step of the idle drift on this stage, unless a job, a tool or a held camera owns the view.
    func drift(_ angle: Double) {
        guard let vp = viewport, vp.window?.isVisible == true, vp.window?.isMiniaturized == false, canSwapScene, !settling, !paintOn,
              markupView == nil, !measureOn, !focusArmed, !vp.cameraLocked, vp.lockedView == nil, vp.lens == nil, vp.region == nil else { return }
        vp.drift(angle)
    }
}
