import AppKit
import MetalKit
import RendreGPU
import QuartzCore
import simd

/// The window's stage: progressive path tracing into the accumulation, presented through the web's
/// present pass and scaled onto the drawable. While the camera moves the trace runs at `motionScale`
/// of the drawable (the web's rtNoteMotion: frames slower than 24 ms step it down by 0.85, a whole
/// move held under 18 ms steps it up by 1.1 at the next move) and returns to full drawable
/// resolution 220 ms after the last change. One command buffer in flight at a time, so input and
/// the main thread never wait on the GPU.
@MainActor
final class Viewport: MTKView, MTKViewDelegate {
    var renderer: LiveRenderer? {
        didSet {
            if renderer == nil, !Document.mutated("lensHoldsScene") { lens?.releaseScene() }
            renderer?.viewFrame = Document.mutated("traceIgnoresFrame") ? nil : viewFrame
            selectedPart = -1; restart(); isPaused = renderer == nil; updateStatus()
        }
    }
    /// Runs when the camera changes (the view cut waits for it to settle).
    var onCameraChanged: (() -> Void)?
    /// The drawable size the view's cut was last asked at.
    var cutSizeRef = CGSize.zero
    var camera: OrbitCamera? { didSet { if let c = camera { orbitHeld = OrbitCamera.held(orbitHeld, distance: c.distance, subjectRadius: subjectRadius) }; if camera != oldValue { onCameraChanged?(); restart(); gumball?.needsDisplay = true; rigOverlay.needsDisplay = true; compass.basis = camera?.basis; if camera?.shift != oldValue?.shift { let z = camera?.shift ?? .zero; controls.look.shiftV.show(z.y); controls.look.shiftH.show(z.x) }; if let f = camera?.fovDegrees, f != oldValue?.fovDegrees { controls.look.showLens(fov: f) }; if !Document.mutated("decalOutlineStale") { refreshDecalOutline() } } } }
    let rigOverlay = RigOverlayView()
    /// The gumball over the selected part (Gumball.swift), and the nav cluster's toggle for it.
    weak var gumball: GumballView?
    /// The nav stack starts well below the top edge (a full-screen mouse at the top reveals the menu bar); a short stage shrinks this gap first.
    private lazy var navDrop: NSLayoutConstraint = { let c = nav.topAnchor.constraint(equalTo: topAnchor, constant: Document.mutated("navHigh") ? 10 : 70); c.priority = .init(750); return c }()
    /// The first nav button's top below the stage's top, and the stack's bottom above the stage's foot (the gate reads them).
    var navGaps: (top: CGFloat, bottom: CGFloat) { layoutSubtreeIfNeeded(); let f = convert(nav.bounds, from: nav); return (bounds.maxY - f.maxY, f.minY) }
    /// The axis compass under the nav cluster.
    let compass = CompassView()
    private(set) var gumballButton: NavHandle?
    var onGumballToggle: (() -> Void)?
    var onOpenRequest: (([URL]) -> Void)?
    /// A picture dropped on a part (part index ≥ 0): true when it became that part's image.
    var onImageDrop: ((URL, Int) -> Bool)?
    /// A .hdr dropped on the stage.
    var onEnvironmentFile: ((URL) -> Void)?
    static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "webp", "gif", "bmp"]
    var onCameraGestureEnded: (() -> Void)?
    /// A click picked a part (or -1 for none).
    var onSelectionChanged: ((Int) -> Void)?
    /// A part was double-clicked (the web's canvas dblclick → pbrOpen).
    var onPartDoubleClick: ((Int) -> Void)?
    /// A drawer swatch (library index) was dropped on a part.
    var onMaterialDrop: ((Int, Int) -> Void)?
    /// The drop rule (Document.materialDropped): material, part under the drop (-1 none), the window point, and the
    /// selection and primary as the drag began. Without it a drop goes to the part under it (onMaterialDrop).
    var onMaterialDropRule: ((Int, Int, NSPoint, [Int], Int) -> Bool)?
    /// The selected parts (Document.selection), read when a swatch drag enters; a plain click and a ⇧/⌘-click.
    var selectionQuery: (() -> [Int])?
    var onSelectOne: ((Int) -> Void)?
    var onTogglePick: ((Int) -> Void)?
    /// The selection when the swatch drag entered (the hover moves the primary).
    private var dragSel0: [Int]?
    private var dragPrim0 = -1
    /// A studio tile (slug) was dropped on the stage outside the lens.
    var onEnvironmentDrop: ((String) -> Void)?
    /// A swatch (library index) or a studio (slug) was dropped on the lens.
    var onLensMaterialDrop: ((Int) -> Void)?
    var onLensEnvironmentDrop: ((String) -> Void)?
    /// The nav column's fit button: Frame All.
    var onFitView: (() -> Void)?

    /// Every live viewport, for the swatch renderer's turn-taking.
    static let all = NSHashTable<Viewport>.weakObjects()
    /// True while any viewport is still accumulating or has a selection to present.
    static var anyWantsFrame: Bool { all.allObjects.contains { $0.renderer != nil && !$0.isPaused } }
    /// True while any window's camera moves or any viewport frame is on the GPU.
    static var anyBusy: Bool { all.allObjects.contains { $0.renderer != nil && ($0.inFlight || $0.isMoving) } }
    /// Gate runs set this: a restart also restarts the frame counter, so the same scene and camera trace
    /// the same samples and two renders compare bit for bit.
    static var resetSeedOnRestart = false
    /// Gate runs cap accumulation here, so an image taken "at n samples" holds exactly n.
    static var sampleCap: Int?
    /// A region keeps accumulating past the frame's cap: four times its samples go into the box.
    var sampleLimit: Int { min(Self.maxSamples, Self.sampleCap ?? Self.liveStop ?? Self.maxSamples) * (region != nil ? 4 : 1) }
    /// Preferences › Live preview auto-stop (rt.sppStop): the stage stops accumulating here; a render is never capped.
    nonisolated(unsafe) static var liveStop: Int? = Prefs.liveStop

    /// The part the present pass outlines (u.selPart); -1 is none. Changing it re-presents without a restart.
    /// A click (no drag) in view coordinates, before selection; true takes it (a label's Click to place).
    var onClickPoint: ((NSPoint) -> Bool)?
    var selectedPart: Int = -1 {
        didSet {
            guard selectedPart != oldValue else { return }
            renderer?.selectedPart = selectedPart
            gumball?.sync()
            needsPresent = true
            if renderer != nil { isPaused = false }
        }
    }
    private var needsPresent = false
    /// Presents counted since the renderer was set (a remix re-presents without tracing).
    private(set) var presentCount = 0
    /// Accumulation restarts so far (a gate reads it: a look change that only re-presents must not move it).
    private(set) var restartCount = 0
    private var mouseTravel = 0.0
    /// Explodre's drag-to-aim: where a drag starting on the selected part aims its travel from (nil: the drag
    /// orbits), each move in world units, and the drag's end.
    var aimAnchor: ((Int) -> SIMD3<Double>?)?
    var onAim: ((Int, SIMD3<Double>) -> Void)?
    var onAimEnd: ((Int) -> Void)?
    /// The aim under way: the part and the last point under the pointer on the plane facing the camera through it.
    private var aiming: (part: Int, last: SIMD3<Double>, at: SIMD3<Double>, n: SIMD3<Double>)?
    /// CACurrentMediaTime of the last material change, until the first frame traced after it completes.
    private var applyStart: CFTimeInterval?
    private var applyGeneration = 0, frameGeneration = 0
    /// Milliseconds from the last material change to the completion of its first frame.
    private(set) var lastApplyMs: Double?

    static let maxSamples = 4096
    private(set) var spp = 0
    private var frameIndex: UInt32 = 0
    private var inFlight = false
    private var movingUntil: CFTimeInterval = 0
    private var motionScale = 0.5
    private var moveWorstMs = 0.0, moveCoolUntil: CFTimeInterval = 0
    private var restFramesPerDraw = 1

    /// The web's controls panel at the stage's top-left and its parts panel at the bottom-left.
    let controls = ControlsPanel()
    let parts = PartsPanel()
    /// Compare A / B holds the camera between its two captures: orbit, pan and zoom do nothing.
    var cameraLocked = false
    /// The picked view's name while it is locked: orbit, pan, zoom and roll rest until another view is picked.
    var lockedView: String?
    /// The twist under way; `onTwistTake` says whether the studio may have it, `onTwist` turns it (degrees from where it was taken).
    var twist: TwistGesture?
    var onTwistTake: (() -> Bool)?
    var onTwist: ((Double, Bool) -> Void)?
    /// True while a render runs: a person's gestures leave the view where the render started it (Document.viewHeldForJob).
    var jobHoldsView: (() -> Bool)?
    private var lastHoldNote = Date.distantPast
    /// The product's bounding radius as the rig is placed against it: the dolly's limits follow it.
    var subjectRadius: Double { renderer?.lightBounds.r ?? 0 }
    /// A camera distance set from data past the orbit's limits (OrbitCamera.held); a scene's open clears it.
    var orbitHeld = 0.0
    /// The A / B pair over the stage while it shows.
    var compareView: ABCompareView?
    private let progressBox = GlassPanel(frame: .zero, role: .hud, cornerRadius: 10)
    /// View › Show Render Stats.
    private let statsHUD = StatsHUDView()
    /// When this accumulation's first sample went in (nil after a restart), and the counts the rate reads over ~0.75 s.
    private var accumStart: CFTimeInterval?, accumEnd: CFTimeInterval = 0
    private var rateMarks: [(t: CFTimeInterval, spp: Int)] = []
    private var statsFrozenSpp: Int?
    private let progressLabel = NSTextField(labelWithString: "")
    private let progressBar = NSProgressIndicator()
    private let hint = NSStackView()
    private let nav = NSStackView()
    private var statusTimer: Timer?
    private let safeBox = SafeBoxView()
    /// The render aspect the safe box frames (camera = viewport: a still renders what the box holds).
    var safeAspect: Double = StillSettings.savedAspect { didSet { safeBox.aspect = safeAspect; updateViewFrame() } }
    /// The view frame (ViewFrame): where the safe box sits and what the camera's field means. Measured again on every
    /// layout, panel put away or shown, and aspect change.
    private(set) var viewFrame = ViewFrame.whole(.zero)
    /// The chrome the frame keeps clear of, in view points: the left column (or its tabs) and the nav column.
    var frameChrome: [CGRect] {
        var r: [CGRect] = [navColumnFrame]
        r.append(controls.isCollapsed ? controls.showButton.frame : controls.frame)
        r.append(parts.isCollapsed ? parts.showButton.frame : parts.frame)
        return r.filter { $0.width > 0 && $0.height > 0 }
    }
    /// Measures the frame again; when it moved, the box, the trace and the overlays follow.
    func updateViewFrame() {
        rigOverlay.needsDisplay = true
        let f = ViewFrame.make(in: bounds.size, chrome: frameChrome, aspect: safeAspect)
        placeProgress(f.clear)
        guard f != viewFrame else { return }
        viewFrame = f
        safeBox.frameRect = f.rect
        for case let m as MatchView in subviews { m.follow() }
        renderer?.viewFrame = Document.mutated("traceIgnoresFrame") ? nil : f
        restart()
        gumball?.needsDisplay = true
        refreshDecalOutline()
    }
    /// The stage's Render button (bound to its window's document, so a first click on an inactive window renders too).
    var onRenderStill: (() -> Void)?
    private let stillHUD = GlassPanel(frame: .zero, role: .hud, cornerRadius: 10)
    /// Render progress centers on the clear area the view frame is centered in (r00000-460: the still's bar, the
    /// opening progress and the live preview sat on the window's center, left of the frame's), and stays within it.
    private lazy var stillHUDCenter = stillHUD.centerXAnchor.constraint(equalTo: leadingAnchor, constant: bounds.midX)
    private lazy var stillHUDWidth = stillHUD.widthAnchor.constraint(equalToConstant: 580)
    private lazy var progressBoxCenter = progressBox.centerXAnchor.constraint(equalTo: leadingAnchor, constant: bounds.midX)
    private lazy var progressBoxWidth = progressBox.widthAnchor.constraint(equalToConstant: 300)
    private var previewCenterX: NSLayoutConstraint?, previewCenterY: NSLayoutConstraint?
    private var previewMaxW: NSLayoutConstraint?, previewMaxH: NSLayoutConstraint?
    /// The area render progress centers in (a script reads it).
    private(set) var progressArea = CGRect.zero

    /// Centers the progress on `clear`: the area itself, or the window's center for RENDRE_GATE_MUTATION progressOnWindowCenter.
    private func placeProgress(_ clear: CGRect) {
        let c = Document.mutated("progressOnWindowCenter") || clear.width <= 0 ? CGRect(origin: .zero, size: bounds.size) : clear
        progressArea = c
        func set(_ k: NSLayoutConstraint?, _ v: CGFloat) { if let k, k.constant != v { k.constant = v } }
        set(stillHUDCenter, c.midX); set(progressBoxCenter, c.midX)
        set(stillHUDWidth, max(200, min(580, c.width - 16))); set(progressBoxWidth, max(160, min(300, c.width - 16)))
        // the preview sits in the clear area, 20 pt above its middle (constraints run down from the top; `clear` is y-up)
        set(previewCenterX, c.midX); set(previewCenterY, bounds.height - c.midY - 20)
        set(previewMaxW, max(80, min(860, c.width * 0.9))); set(previewMaxH, max(60, min(620, c.height * 0.6)))
    }
    private let stillLabel = NSTextField(labelWithString: "")
    private let stillBar = NSProgressIndicator()
    /// Superimpute: a thin row per computer under the still's bar (name, bar, one state word, red with the reason when it stops).
    private let stillMachines = NSStackView()
    /// With other computers the still's bar fills from both ends: this Mac's share from the left, theirs from the right.
    private let stillDual = DualBar()
    private(set) var machineLines: [String] = []
    /// Every distinct machine line shown since the last still began (a script reads what was on screen).
    var machineLinesSeen: [String] = []
    private let stillStop = NSButton(title: "Stop", target: nil, action: nil)
    /// The Stop button on the render progress.
    var onStillStop: (() -> Void)?
    private let stillPause = NSButton(title: "Pause", target: nil, action: nil)
    /// The Pause button on the render progress (shown while a batch runs).
    var onStillPause: (() -> Void)?
    private var renderButton: NSButton { controls.renderButton }
    private var shotsButton: NSButton { controls.shotsButton }
    private var turnButton: NSButton { controls.turnButton }
    private var filmButton: NSButton { controls.filmButton }
    private var motionButton: NSButton { controls.motionButton }
    var onShots: (() -> Void)?
    var onTurntable: (() -> Void)?
    var onFilm: (() -> Void)?
    var onMotion: (() -> Void)?
    /// The floating card over the stage (Shots, Film, Turntable), centered at the top as the web's dialogs are.
    private(set) var card: NSView?
    /// Seconds per sample per megapixel of the last full-resolution frame at rest (the estimate before any still).
    private(set) var restSecondsPerSampleMP: Double?
    private let toast = NSTextField(labelWithString: "")
    private let toastPill = NSView()
    private var toastTimer: Timer?
    /// The toast sits at the stage's bottom center, or above the render progress while that shows.
    private var toastLow: NSLayoutConstraint!, toastHigh: NSLayoutConstraint!
    static let materialType = NSPasteboard.PasteboardType("design.renato.rendre.material")
    static let environmentType = NSPasteboard.PasteboardType("design.renato.rendre.environment")

    init(frame: NSRect, device: MTLDevice) {
        super.init(frame: frame, device: device)
        delegate = self
        colorPixelFormat = Kernels.format
        colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        framebufferOnly = true
        preferredFramesPerSecond = 60
        clearColor = MTLClearColor(red: 0.12, green: 0.12, blue: 0.13, alpha: 1)
        isPaused = true
        enableSetNeedsDisplay = false
        registerForDraggedTypes([.fileURL, Self.materialType, Self.environmentType])
        Self.all.add(self)
        buildOverlays()
        statusTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] t in
            guard self != nil else { t.invalidate(); return }
            MainActor.assumeIsolated { self?.updateStatus() }
        }
    }
    required init(coder: NSCoder) { fatalError() }

    // MARK: overlays

    private let referenceView = ReferenceImageView()

    private func buildOverlays() {
        referenceView.isHidden = true
        addSubview(referenceView)
        NotificationCenter.default.addObserver(forName: ReferenceImage.changedNote, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.layoutReference() }
        }
        safeBox.frame = bounds
        safeBox.autoresizingMask = [.width, .height]
        safeBox.aspect = safeAspect
        addSubview(safeBox)
        rigOverlay.frame = bounds
        rigOverlay.autoresizingMask = [.width, .height]
        addSubview(rigOverlay)

        progressBox.translatesAutoresizingMaskIntoConstraints = false
        progressLabel.font = .systemFont(ofSize: 13, weight: .medium)
        progressBar.style = .bar; progressBar.isIndeterminate = false; progressBar.minValue = 0; progressBar.maxValue = 5
        let ps = NSStackView(views: [progressLabel, progressBar])
        ps.orientation = .vertical; ps.spacing = 8; ps.translatesAutoresizingMaskIntoConstraints = false
        progressBox.addSubview(ps)
        progressBox.isHidden = true
        addSubview(progressBox)
        addSubview(statsHUD)
        statsHUD.onHold = { [weak self] on in self?.showsRaw = on }
        NSLayoutConstraint.activate([
            statsHUD.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            statsHUD.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12),
        ])

        let hl = NSTextField(labelWithString: "Drop a model here, or open one.")
        hl.font = .systemFont(ofSize: 15); hl.textColor = .white
        let ob = NSButton(title: "Import…", target: nil, action: #selector(Document.importModel(_:)))
        ob.bezelStyle = .rounded
        tip(ob, "Import a model")
        hint.setViews([hl, ob], in: .center)
        hint.orientation = .vertical; hint.spacing = 10; hint.isHidden = true
        hint.translatesAutoresizingMaskIntoConstraints = false
        addSubview(hint)

        nav.orientation = .vertical; nav.spacing = 6; nav.translatesAutoresizingMaskIntoConstraints = false
        let orbit = NavHandle(symbol: "rotate.3d", tip: "Drag to orbit") { [weak self] dx, dy in self?.gesture { $0.orbit(dx: dx, dy: dy, height: $1) } }
        let pan = NavHandle(symbol: "arrow.up.and.down.and.arrow.left.and.right", tip: "Drag to pan") { [weak self] dx, dy in
            self?.gesture { $0.pan(dx: dx, dy: dy, height: self?.panHeight ?? $1) } }
        let zoom = NavHandle(symbol: "plus.magnifyingglass", tip: "Drag up to zoom in") { [weak self] _, dy in
            self?.gesture { [weak self] c, _ in c.dolly(exp(dy * 0.006), subjectRadius: self?.subjectRadius ?? 0, held: self?.orbitHeld ?? 0) } }
        for h in [orbit, pan, zoom] { h.onEnd = { [weak self] in self?.onCameraGestureEnded?() } }
        orbit.axName = "Orbit"; pan.axName = "Pan"; zoom.axName = "Zoom"
        orbit.steps = [("Orbit left", -40, 0), ("Orbit right", 40, 0), ("Orbit up", 0, -30), ("Orbit down", 0, 30)]
        pan.steps = [("Pan left", -40, 0), ("Pan right", 40, 0), ("Pan up", 0, -30), ("Pan down", 0, 30)]
        zoom.steps = [("Zoom out", 0, -60), ("Zoom in", 0, 60)]
        // fit is a handle that takes a click: the same glass and glyph as the three above it
        let fit = NavHandle(symbol: "arrow.up.left.and.arrow.down.right", tip: "Fit to window: frame every shown part") { _, _ in }
        fit.onClick = { [weak self] in self?.onFitView?() }
        fit.axName = "Fit to window"
        let giz = NavHandle(symbol: "move.3d", tip: "Show the gumball: move, turn and resize the selected part") { _, _ in }
        giz.onClick = { [weak self] in self?.onGumballToggle?() }
        giz.axName = "Gumball"
        gumballButton = giz
        for v in [orbit, pan, zoom, fit, giz] { nav.addArrangedSubview(v) }
        compass.setAccessibilityElement(false)
        nav.addArrangedSubview(compass)
        addSubview(GlassBackground.group(nav))

        controls.onShots = { [weak self] in self?.onShots?() }
        controls.onTurntable = { [weak self] in self?.onTurntable?() }
        controls.onFilm = { [weak self] in self?.onFilm?() }
        controls.onMotion = { [weak self] in self?.onMotion?() }
        controls.onRender = { [weak self] in self?.onRenderStill?() }
        controls.translatesAutoresizingMaskIntoConstraints = false
        parts.translatesAutoresizingMaskIntoConstraints = false
        parts.showButton.translatesAutoresizingMaskIntoConstraints = false
        controls.showButton.translatesAutoresizingMaskIntoConstraints = false
        for v in [controls, parts, parts.showButton, controls.showButton] as [NSView] { addSubview(v) }
        controls.onCollapse = { [weak self] _ in self?.panelsShown() }
        parts.onCollapse = { [weak self] _ in self?.panelsShown() }
        // the left column's room: from its top margin down to PARTS (or the stage's foot when PARTS is put away)
        controls.room = { [unowned self] in
            bounds.height - 12 - (!parts.isHidden ? parts.frame.maxY + 12 : !parts.showButton.isHidden ? parts.showButton.frame.maxY + 12 : 12)
        }
        partsBelow = parts.topAnchor.constraint(greaterThanOrEqualTo: controls.bottomAnchor, constant: 12)
        partsBelow.priority = .init(490)   // under windowSizeStayPut: a taller column never resizes the window; the column scrolls
        // PARTS put away: the column stops above its tab instead
        tabBelow = parts.showButton.topAnchor.constraint(greaterThanOrEqualTo: controls.bottomAnchor, constant: 12)
        tabBelow.priority = .init(490)
        NSLayoutConstraint.activate([
            controls.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            controls.topAnchor.constraint(equalTo: topAnchor, constant: 12),
            parts.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            parts.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12),
            partsBelow,
            parts.showButton.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            parts.showButton.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12),
            controls.showButton.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            controls.showButton.topAnchor.constraint(equalTo: topAnchor, constant: 12),
        ])

        stillHUD.translatesAutoresizingMaskIntoConstraints = false
        stillLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        stillLabel.lineBreakMode = .byTruncatingTail
        stillBar.style = .bar; stillBar.isIndeterminate = false; stillBar.minValue = 0; stillBar.maxValue = 1
        stillStop.bezelStyle = .rounded
        stillStop.target = self; stillStop.action = #selector(stopPressed(_:))
        stillStop.setContentCompressionResistancePriority(.required, for: .horizontal)
        stillStop.setContentHuggingPriority(.required, for: .horizontal)
        stillLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        tip(stillStop, "Stop the render")
        stillPause.bezelStyle = .rounded
        stillPause.target = self; stillPause.action = #selector(pausePressed(_:))
        stillPause.setContentCompressionResistancePriority(.required, for: .horizontal)
        stillPause.setContentHuggingPriority(.required, for: .horizontal)
        stillPause.isHidden = true
        tip(stillPause, "Hold the batch between items")
        stillMachines.orientation = .vertical; stillMachines.alignment = .leading; stillMachines.spacing = 3
        stillMachines.isHidden = true
        stillDual.isHidden = true
        let col = NSStackView(views: [stillLabel, stillBar, stillDual, stillMachines])
        col.orientation = .vertical; col.alignment = .leading; col.spacing = 6
        let row = NSStackView(views: [col, stillPause, stillStop])
        row.orientation = .horizontal; row.spacing = 12; row.translatesAutoresizingMaskIntoConstraints = false
        stillHUD.addSubview(row)
        stillHUD.isHidden = true
        addSubview(stillHUD)
        NSLayoutConstraint.activate([
            stillHUDCenter,
            stillHUD.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -14),
            stillHUDWidth,
            row.leadingAnchor.constraint(equalTo: stillHUD.leadingAnchor, constant: 14),
            row.trailingAnchor.constraint(equalTo: stillHUD.trailingAnchor, constant: -12),
            row.topAnchor.constraint(equalTo: stillHUD.topAnchor, constant: 10),
            row.bottomAnchor.constraint(equalTo: stillHUD.bottomAnchor, constant: -10),
            stillBar.widthAnchor.constraint(equalTo: col.widthAnchor),
            stillMachines.widthAnchor.constraint(equalTo: col.widthAnchor),
            stillDual.widthAnchor.constraint(equalTo: col.widthAnchor), stillDual.heightAnchor.constraint(equalToConstant: 6),
            col.widthAnchor.constraint(greaterThanOrEqualToConstant: 260),
        ])

        toast.font = .systemFont(ofSize: 12, weight: .medium)
        toast.translatesAutoresizingMaskIntoConstraints = false
        if GlassBackground.isGlass {
            GlassBackground.install(GlassBackground.make(.hud, cornerRadius: 11), in: toastPill)
        } else {
            toast.textColor = .white
            toastPill.wantsLayer = true
            toastPill.layer?.cornerRadius = 11
            toastPill.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.5).cgColor
        }
        toastPill.translatesAutoresizingMaskIntoConstraints = false
        toastPill.isHidden = true
        toastPill.addSubview(toast)
        addSubview(toastPill)
        toastLow = toastPill.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -18)
        toastHigh = toastPill.bottomAnchor.constraint(equalTo: stillHUD.topAnchor, constant: -10)
        toastLow.isActive = true

        NSLayoutConstraint.activate([
            toast.leadingAnchor.constraint(equalTo: toastPill.leadingAnchor, constant: 12),
            toast.trailingAnchor.constraint(equalTo: toastPill.trailingAnchor, constant: -12),
            toast.topAnchor.constraint(equalTo: toastPill.topAnchor, constant: 4),
            toast.bottomAnchor.constraint(equalTo: toastPill.bottomAnchor, constant: -4),
            toastPill.centerXAnchor.constraint(equalTo: centerXAnchor),
            progressBoxCenter,
            progressBox.centerYAnchor.constraint(equalTo: centerYAnchor),
            progressBoxWidth,
            ps.leadingAnchor.constraint(equalTo: progressBox.leadingAnchor, constant: 16),
            ps.trailingAnchor.constraint(equalTo: progressBox.trailingAnchor, constant: -16),
            ps.topAnchor.constraint(equalTo: progressBox.topAnchor, constant: 14),
            ps.bottomAnchor.constraint(equalTo: progressBox.bottomAnchor, constant: -14),
            progressBar.widthAnchor.constraint(equalTo: ps.widthAnchor),
            hint.centerXAnchor.constraint(equalTo: centerXAnchor),
            hint.centerYAnchor.constraint(equalTo: centerYAnchor),
            nav.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            nav.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: 10),
            nav.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -10),
            navDrop,
        ])
    }

    func showProgress(_ text: String?, step: Int = 0) { showProgress(text, fraction: Double(step) / 5) }

    /// The progress box over the stage (nil hides it), its bar at `fraction` of full.
    func showProgress(_ text: String?, fraction: Double) {
        progressBox.isHidden = text == nil
        progressLabel.stringValue = text ?? ""
        progressBar.doubleValue = fraction * progressBar.maxValue
        if text != nil { hint.isHidden = true }
    }

    /// The progress bar's fraction while the box shows, else nil (a script reads it).
    var progressFraction: Double? { progressBox.isHidden ? nil : progressBar.doubleValue / progressBar.maxValue }

    func showHint(_ on: Bool) { hint.isHidden = !on }

    /// The still's progress over the stage (nil hides it); `stop` names the Stop button, nil disables it.
    func showStill(_ text: String?, fraction: Double = 0, stop: String? = "Stop") {
        stillHUD.isHidden = text == nil
        stillLabel.stringValue = text ?? ""
        stillBar.doubleValue = fraction
        stillStop.title = stop ?? "Stop"
        stillStop.isEnabled = stop != nil
        stillShowing = text != nil
        panelsShown()
        if text == nil { toastHigh.isActive = false; toastLow.isActive = true } else { toastLow.isActive = false; toastHigh.isActive = true }
    }

    private var stillShowing = false
    private var partsBelow: NSLayoutConstraint!, tabBelow: NSLayoutConstraint!
    /// The left panels and their tabs: a still's HUD hides all four; otherwise each panel or its tab.
    func panelsShown() {
        controls.isHidden = stillShowing || controls.isCollapsed
        controls.showButton.isHidden = stillShowing || !controls.isCollapsed
        parts.isHidden = stillShowing || parts.isCollapsed
        parts.showButton.isHidden = stillShowing || !parts.isCollapsed
        partsBelow.isActive = !parts.isCollapsed; tabBelow.isActive = parts.isCollapsed
        // the column's room changed (or it was fitted while hidden): fit it again once the frames settle
        controls.needsLayout = true
        needsLayout = true
        DispatchQueue.main.async { [weak self] in self?.controls.needsLayout = true; self?.layoutSubtreeIfNeeded(); self?.updateViewFrame() }
    }

    /// The Pause button's title while a batch runs; nil hides it.
    func setStillPause(_ title: String?) {
        stillPause.isHidden = title == nil
        stillPause.title = title ?? "Pause"
    }
    var stillPauseButton: NSButton { stillPause }
    var shotsStageButton: NSButton { shotsButton }
    var turntableStageButton: NSButton { turnButton }
    var filmStageButton: NSButton { filmButton }
    var motionStageButton: NSButton { motionButton }

    /// The Key button's count of captured keys.

    /// Shows `v` as the stage's floating card, centered at the top and clear of the controls panel and the nav
    /// column (nil removes it); one card at a time. A card dragged by its title row stays where it was put, and the
    /// next card of its kind opens there (the web's dialogs keep their dragged place); either way its bottom stops
    /// above the stage's foot and its rows scroll.
    func showCard(_ v: NSView?) {
        card?.removeFromSuperview()
        cardPlacement = []
        card = v
        guard let v else { return }
        v.translatesAutoresizingMaskIntoConstraints = false
        addSubview(v, positioned: .below, relativeTo: stillHUD)
        NSLayoutConstraint.activate([
            v.leadingAnchor.constraint(greaterThanOrEqualTo: controls.trailingAnchor, constant: 12),
            v.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -56),
        ])
        if let c = v as? StageCard { c.onMove = { [weak self, weak c] p in if let self, let c, self.card === c { self.moveCard(to: p) } } }
        if let spot = cardSpots[ObjectIdentifier(type(of: v))] { placeCard(at: spot) } else {
            let center = v.centerXAnchor.constraint(equalTo: centerXAnchor)
            center.priority = .defaultHigh
            let clearNav = v.trailingAnchor.constraint(lessThanOrEqualTo: nav.leadingAnchor, constant: -10)
            clearNav.priority = .init(900)
            cardPlacement = [center, clearNav, v.topAnchor.constraint(equalTo: topAnchor, constant: 12)]
            NSLayoutConstraint.activate(cardPlacement)
        }
    }

    /// The constraints that place the shown card: centered at the top, or at its dragged spot.
    private var cardPlacement: [NSLayoutConstraint] = []
    /// Each kind of card's dragged top-left (y down), as the drag left it; the stage clamps it as it is now.
    private var cardSpots: [ObjectIdentifier: CGPoint] = [:]
    /// The room a card keeps below its top edge when dragged down: the title and a few rows (it scrolls the rest).
    static let cardKeep: CGFloat = 160

    /// Where a card's top-left may sit (y down): right of the left column, left of the nav column, its title row
    /// below the stage's top and `cardKeep` above the foot the card's bottom stops at.
    func cardBox(width w: CGFloat) -> (x0: CGFloat, y0: CGFloat, x1: CGFloat, y1: CGFloat) {
        let leftCol = max(controls.frame.maxX, parts.isHidden ? 0 : parts.frame.maxX)
        let x0 = leftCol + 12, x1 = max(x0, navColumnFrame.minX - 10 - w)
        let y0: CGFloat = 12, y1 = max(y0, bounds.height - 56 - Self.cardKeep)
        return (x0, y0, x1, y1)
    }
    private func clampCard(_ p: CGPoint, width w: CGFloat) -> CGPoint {
        let b = cardBox(width: w)
        return CGPoint(x: min(max(p.x, b.x0), b.x1).rounded(), y: min(max(p.y, b.y0), b.y1).rounded())
    }
    private var cardWidth: CGFloat { card.map { $0.frame.width > 0 ? $0.frame.width : $0.fittingSize.width } ?? StageCard.width }

    /// A drag on the card's title row: the card goes to `p` (top-left, y down), kept inside the stage, and its kind
    /// remembers the spot.
    private func moveCard(to p: CGPoint) {
        guard let v = card else { return }
        let q = clampCard(p, width: cardWidth)
        cardSpots[ObjectIdentifier(type(of: v))] = q
        placeCard(at: q)
        layoutSubtreeIfNeeded()
    }

    private func placeCard(at p: CGPoint) {
        guard let v = card else { return }
        let q = clampCard(p, width: cardWidth)
        if cardPlacement.count == 2, cardPlacement[0].firstAttribute == .leading {
            if cardPlacement[0].constant != q.x { cardPlacement[0].constant = q.x }
            if cardPlacement[1].constant != q.y { cardPlacement[1].constant = q.y }
            return
        }
        NSLayoutConstraint.deactivate(cardPlacement)
        let x = v.leadingAnchor.constraint(equalTo: leadingAnchor, constant: q.x), y = v.topAnchor.constraint(equalTo: topAnchor, constant: q.y)
        x.priority = .init(950); y.priority = .init(950)
        cardPlacement = [x, y]
        NSLayoutConstraint.activate(cardPlacement)
    }

    /// The stage resized or its side panels came or went: a dragged card is clamped again from its spot, so it comes
    /// back to the spot when the room does.
    @discardableResult
    private func reclampCard() -> Bool {
        guard let v = card, let spot = cardSpots[ObjectIdentifier(type(of: v))], cardPlacement.count == 2 else { return false }
        let was = cardPlacement.map { $0.constant }
        placeCard(at: spot)
        return was != cardPlacement.map { $0.constant }
    }

    /// The shown card's frame, y down (a script reads it).
    var cardRectTopDown: CGRect? { card.map { CGRect(x: $0.frame.minX, y: bounds.height - $0.frame.maxY, width: $0.frame.width, height: $0.frame.height) } }
    /// The shown card's clamp box for its top-left, y down (a script reads it).
    var cardBoxNow: [Double] { let b = cardBox(width: cardWidth); return [b.x0, b.y0, b.x1, b.y1].map(Double.init) }
    /// The shown card's kind has a dragged spot.
    var cardMoved: Bool { card.map { cardSpots[ObjectIdentifier(type(of: $0))] != nil } ?? false }
    var stillText: String? { stillHUD.isHidden ? nil : stillLabel.stringValue }
    /// The two-ended bar's fills (this Mac's, the others'), nil while it isn't shown.
    var dualFractions: (left: Double, right: Double)? { stillDual.isHidden ? nil : (stillDual.left, stillDual.right) }

    /// The still's per-computer rows (empty hides them): name, fraction, state word, failed (drawn red with its reason).
    func showMachines(_ rows: [(name: String, fraction: Double, word: String, failed: Bool)]) {
        machineLines = rows.map { "\($0.name): \(Int(($0.fraction * 100).rounded()))% \($0.word)" }
        for r in rows { let k = "\(r.name): \(r.word)"; if !machineLinesSeen.contains(k) { machineLinesSeen.append(k) } }
        stillMachines.isHidden = rows.isEmpty
        let dual = rows.count >= 2
        stillDual.isHidden = !dual; stillBar.isHidden = dual
        if dual { stillDual.left = rows[0].fraction; stillDual.right = min(1 - rows[0].fraction, rows.dropFirst().reduce(0) { $0 + $1.fraction }) }
        while stillMachines.arrangedSubviews.count > rows.count { let v = stillMachines.arrangedSubviews.last!; stillMachines.removeArrangedSubview(v); v.removeFromSuperview() }
        while stillMachines.arrangedSubviews.count < rows.count {
            let name = NSTextField(labelWithString: ""), word = NSTextField(labelWithString: ""), bar = NSProgressIndicator()
            name.font = .systemFont(ofSize: 10.5, weight: .medium); word.font = .systemFont(ofSize: 10.5)
            word.lineBreakMode = .byTruncatingTail; word.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            bar.style = .bar; bar.isIndeterminate = false; bar.minValue = 0; bar.maxValue = 1; bar.controlSize = .mini
            name.widthAnchor.constraint(equalToConstant: 92).isActive = true
            bar.widthAnchor.constraint(equalToConstant: 150).isActive = true
            let r = NSStackView(views: [name, bar, word]); r.orientation = .horizontal; r.spacing = 8
            stillMachines.addArrangedSubview(r)
        }
        for (v, row) in zip(stillMachines.arrangedSubviews, rows) {
            guard let r = v as? NSStackView, r.arrangedSubviews.count == 3, let name = r.arrangedSubviews[0] as? NSTextField,
                  let bar = r.arrangedSubviews[1] as? NSProgressIndicator, let word = r.arrangedSubviews[2] as? NSTextField else { continue }
            name.stringValue = row.name; bar.doubleValue = row.fraction; word.stringValue = row.word
            word.textColor = row.failed ? .alertText : .quietText
            word.toolTip = row.word
        }
    }
    var progressText: String? { progressBox.isHidden ? nil : progressLabel.stringValue }

    // MARK: live preview

    /// The still as it renders (rtLivePreviewWrap): an approximate picture in its own shape, centered over the stage,
    /// at most 860 × 620 points; nil takes it away.
    func showStillPreview(_ img: CGImage?) {
        guard let img else {
            livePreview?.removeFromSuperview(); livePreview = nil
            previewCenterX = nil; previewCenterY = nil; previewMaxW = nil; previewMaxH = nil
            return
        }
        if livePreview == nil {
            let card = NSView(); card.wantsLayer = true
            card.layer?.cornerRadius = 8; card.layer?.masksToBounds = true
            card.layer?.borderWidth = 1; card.layer?.borderColor = NSColor.separatorColor.cgColor
            card.layer?.backgroundColor = NSColor.black.cgColor
            card.translatesAutoresizingMaskIntoConstraints = false
            let iv = NSImageView(); iv.imageScaling = .scaleProportionallyUpOrDown; iv.translatesAutoresizingMaskIntoConstraints = false
            for o in [NSLayoutConstraint.Orientation.horizontal, .vertical] { iv.setContentCompressionResistancePriority(.init(1), for: o); iv.setContentHuggingPriority(.init(1), for: o) }
            let tag = NSTextField(labelWithString: "Live preview · approximate")
            tag.font = .systemFont(ofSize: 10, weight: .medium); tag.textColor = .white
            tag.wantsLayer = true; tag.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.55).cgColor; tag.layer?.cornerRadius = 4
            tag.translatesAutoresizingMaskIntoConstraints = false
            card.addSubview(iv); card.addSubview(tag)
            card.setAccessibilityElement(true); card.setAccessibilityRole(.image); card.setAccessibilityLabel("Live preview of the render, approximate")
            addSubview(card, positioned: .below, relativeTo: stillHUD)
            // the card takes the render's shape exactly; rows not traced yet stay clear, not a black strip
            card.layer?.backgroundColor = NSColor.clear.cgColor
            let aspect = card.widthAnchor.constraint(equalTo: card.heightAnchor, multiplier: CGFloat(img.width) / CGFloat(max(1, img.height)))
            // as wide as the caps allow, below the window's own size (500): a preview never resizes the window,
            // which would reframe every render after it
            let w = card.widthAnchor.constraint(equalToConstant: 860); w.priority = Document.mutated("previewGrowsWindow") ? .defaultHigh : .init(490)
            let cx = card.centerXAnchor.constraint(equalTo: leadingAnchor, constant: bounds.midX)
            let cy = card.centerYAnchor.constraint(equalTo: topAnchor, constant: bounds.midY - 20)
            // the mutation is the layout from before r460: caps that are shares of the stage, which the card can push wider
            let grows = Document.mutated("previewGrowsWindow")
            let mw = grows ? card.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, multiplier: 0.9) : card.widthAnchor.constraint(lessThanOrEqualToConstant: 860)
            let mh = grows ? card.heightAnchor.constraint(lessThanOrEqualTo: heightAnchor, multiplier: 0.6) : card.heightAnchor.constraint(lessThanOrEqualToConstant: 620)
            previewCenterX = cx; previewCenterY = cy; previewMaxW = grows ? nil : mw; previewMaxH = grows ? nil : mh
            NSLayoutConstraint.activate([
                cx, cy, mw, mh,
                aspect, w,
                iv.leadingAnchor.constraint(equalTo: card.leadingAnchor), iv.trailingAnchor.constraint(equalTo: card.trailingAnchor),
                iv.topAnchor.constraint(equalTo: card.topAnchor), iv.bottomAnchor.constraint(equalTo: card.bottomAnchor),
                tag.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 8), tag.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -8),
            ])
            livePreview = card; livePreviewImage = iv
            placeProgress(viewFrame.clear)
        }
        livePreviewImage?.image = NSImage(cgImage: img, size: NSSize(width: img.width, height: img.height))
        livePreviewPaints += 1
    }
    private var livePreview: NSView?
    /// The live preview card's frame in view points (a script reads it).
    var livePreviewFrame: CGRect? { livePreview?.frame }
    /// The still progress panel's frame, nil when hidden.
    var stillHUDFrame: CGRect? { stillHUD.isHidden ? nil : stillHUD.frame }
    private var livePreviewImage: NSImageView?
    /// Pictures the preview has shown (a script reads it).
    private(set) var livePreviewPaints = 0
    var livePreviewShown: Bool { livePreview != nil }
    var stillStopButton: NSButton { stillStop }
    var renderStillButton: NSButton { renderButton }
    func guidesChanged() { safeBox.guides = Prefs.safeGuides }
    var safeGuidesShown: String { safeBox.guides }
    /// The background's lightness behind the picture, and the view frame's middle.
    var safeBoxEdgeGray: Double { safeBox.edgeGray }
    var safeBoxMiddle: NSPoint { NSPoint(x: viewFrame.rect.midX, y: viewFrame.rect.midY) }
    /// The safe box (the view frame) in y-down view points, as the web's rtSafeBox places it.
    var safeBoxRect: CGRect? { let r = viewFrame.rect; return CGRect(x: r.minX, y: bounds.height - r.maxY, width: r.width, height: r.height) }

    @objc private func stopPressed(_ sender: Any?) { onStillStop?() }
    @objc private func pausePressed(_ sender: Any?) { onStillPause?() }
    /// The convergence line under Export… as it reads now.
    var statusText: String { controls.status.stringValue }

    /// One line at the top of the viewport for a few seconds (the web's showOk / showErr).
    /// The line flash shows, while it shows.
    var flashShown: String { toastPill.isHidden ? "" : toast.stringValue }

    func flash(_ text: String, seconds: Double = 2.6) {
        toast.stringValue = text
        toastPill.isHidden = false
        toastTimer?.invalidate()
        toastTimer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.toastPill.isHidden = true }
        }
    }

    /// Takes the line down early when it still reads `text` (a hint whose tool was let go).
    func unflash(_ text: String) {
        guard !toastPill.isHidden, toast.stringValue == text else { return }
        toastTimer?.invalidate(); toastPill.isHidden = true
    }

    /// The message showing at the top of the viewport, nil when none is.
    var flashText: String? { toastPill.isHidden ? nil : toast.stringValue }
    /// The progress boxes over the stage, by name.
    var hudPanels: [(String, GlassPanel)] { [("progress", progressBox), ("still", stillHUD)] }
    /// The nav column's handles and the fit button.
    var navViews: [NSView] { nav.arrangedSubviews.filter { !($0 is CompassView) } }

    private func updateStatus() {
        controls.setStatus(spp: renderer == nil ? nil : spp)
        refreshStats()
        followGround()
    }

    /// The stats readout (about 4 times a second, off the render's path): shown while it is on, a scene is open, and no render,
    /// opening progress or Compare A / B owns the stage.
    func refreshStats() {
        let show = Prefs.statsHUD && renderer != nil && !stillShowing && progressBox.isHidden && compareView == nil
        if statsHUD.isHidden == show { statsHUD.isHidden = !show }
        guard show, let r = renderer else { rateMarks = []; return }
        let now = CACurrentMediaTime()
        if rateMarks.last.map({ spp < $0.spp }) == true { rateMarks = [] }
        rateMarks.append((now, spp))
        while rateMarks.count > 2, now - rateMarks[1].t >= 0.75 { rateMarks.removeFirst() }
        var rate = 0.0
        if let a = rateMarks.first, let b = rateMarks.last, b.t > a.t { rate = Double(b.spp - a.spp) / (b.t - a.t) }
        if spp < sampleLimit && !isPaused || inFlight { accumEnd = now }
        statsHUD.holds = r.smooths(at: spp)
        let shown = Document.mutated("statsFrozen") ? (statsFrozenSpp ?? spp) : spp
        if statsFrozenSpp == nil { statsFrozenSpp = spp }
        let seconds = accumStart.map { max(0, (spp >= sampleLimit || isPaused ? accumEnd : now) - $0) } ?? 0
        statsHUD.set(StatsReadout(spp: shown, cap: sampleLimit, perSecond: rate, seconds: seconds, width: r.width, height: r.height,
                                  backend: r.k.backend == .lean ? "RT" : "BVH", bounces: r.bounces,
                                  regionSpp: region != nil ? max(0, spp - outsideSpp) : nil).lines)
    }

    /// The stage without the preview's denoise while the readout is held: the same samples presented again, nothing restarts.
    var showsRaw: Bool {
        get { renderer?.presentsRaw ?? false }
        set {
            guard let r = renderer, r.presentsRaw != newValue else { return }
            r.presentsRaw = newValue
            needsPresent = true; isPaused = false
        }
    }
    var statsFrame: NSRect { statsHUD.frame }
    /// Whether the readout takes a press now (a script reads it).
    var statsHolds: Bool { statsHUD.holds }

    /// What the readout shows now (a script reads it): its text, whether it is up, and the viewport's own count and cap.
    var statsState: (visible: Bool, text: String, spp: Int, cap: Int) { (!statsHUD.isHidden, statsHUD.text, spp, sampleLimit) }

    private var groundReadAt = Date.distantPast
    /// The ground the frame's edge sits on, read from the presented picture about once a second: a strip just inside
    /// each side of the frame. The edge is that gray moved 18% toward the far end, so it reads on any ground.
    private func followGround() {
        guard Date().timeIntervalSince(groundReadAt) > 0.9, let r = renderer, r.width > 0, bounds.width > 0, bounds.height > 0,
              let box = safeBoxRect, box.width > 24, box.height > 24 else { return }
        groundReadAt = Date()
        let kx = Double(r.width) / Double(bounds.width), ky = Double(r.height) / Double(bounds.height)
        let b = CGRect(x: box.minX * kx, y: box.minY * ky, width: box.width * kx, height: box.height * ky)
        let t = max(3, 6 * ky), w = min(96, b.width / 3), h = min(96, b.height / 3)
        let strips = [CGRect(x: b.midX - w / 2, y: b.minY + 2, width: w, height: t), CGRect(x: b.midX - w / 2, y: b.maxY - 2 - t, width: w, height: t),
                      CGRect(x: b.minX + 2, y: b.midY - h / 2, width: t, height: h), CGRect(x: b.maxX - 2 - t, y: b.midY - h / 2, width: t, height: h)]
        guard let v = r.meanGray(strips) else { return }
        groundGray = v
        safeBox.edgeGray = max(0, min(1, v < 0.52 ? v + 0.18 : v - 0.18))
    }
    /// The last ground read (gate).
    private(set) var groundGray: Double?
    var frameEdgeGray: Double { safeBox.edgeGray }

    // MARK: rendering

    // MARK: region render

    /// View › Region Render arms a drag that draws the box; the box is the only area traced until a restart clears it.
    var regionArmed = false { didSet { controls.showRegion(region != nil || regionArmed) } }
    private(set) var region: (x0: Int, y0: Int, x1: Int, y1: Int)? { didSet { controls.showRegion(region != nil || regionArmed) } }
    /// The samples the frame outside the box holds (frozen when the box was drawn).
    private(set) var outsideSpp = 0
    private var regionStart: NSPoint?
    private lazy var regionLayer: CAShapeLayer = {
        let l = CAShapeLayer()
        l.fillColor = nil; l.strokeColor = NSColor.systemYellow.cgColor; l.lineWidth = 1.5; l.lineDashPattern = [6, 4]
        wantsLayer = true; layer?.addSublayer(l)
        return l
    }()

    /// Starts refining box `g` (trace pixels, row 0 at the top): the box keeps the frame's samples and adds to them.
    func setRegion(_ g: (x0: Int, y0: Int, x1: Int, y1: Int)) {
        guard let r = renderer, let cam = camera, spp >= 1, g.x1 > g.x0, g.y1 > g.y0, let cb = r.k.ctx.queue.makeCommandBuffer() else { return }
        outsideSpp = spp
        r.region = nil
        r.freezeImage(cb, r.uniform(camera: cam, frame: frameIndex, spp: Float(spp - 1)))   // u.spp: the samples before the last frame; after any frame in flight (the queue is serial)
        cb.commit()
        region = g; r.region = g
        let a = point(atPixel: g.x0, g.y0) ?? .zero, b = point(atPixel: g.x1 - 1, g.y1 - 1) ?? .zero
        regionLayer.path = CGPath(rect: CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(b.x - a.x), height: abs(b.y - a.y)), transform: nil)
        regionLayer.isHidden = false
        isPaused = false; updateStatus()
    }

    func clearRegion() {
        guard region != nil || regionArmed else { return }
        region = nil; renderer?.region = nil; regionArmed = false
        regionLayer.isHidden = true
        restart()
    }

    private func restart() {
        restartCount += 1
        if region != nil { region = nil; renderer?.region = nil; regionLayer.isHidden = true }
        lens?.invalidate()
        spp = 0
        accumStart = nil; rateMarks = []
        if Self.resetSeedOnRestart { frameIndex = 0 }
        if renderer != nil { isPaused = false }
    }

    /// The light mix changed (color, intensity, on/off): the samples already traced are presented again, nothing restarts.
    func remixChanged() {
        lens?.invalidate()
        needsPresent = true
        if renderer != nil { isPaused = false }
    }

    /// A material changed on the GPU: accumulation restarts and the time to the first new frame is measured.
    func materialChanged() {
        renderer?.refreshAim()   // every change to the geometry comes through here
        rigOverlay.needsDisplay = true
        lastApplyMs = nil
        applyStart = CACurrentMediaTime()
        applyGeneration = frameGeneration + 1
        restart()
    }

    /// A live slider drag (material, light, depth of field): the preview takes the camera's motion scale while it lasts, full size 0.22 s after the last tick.
    func noteDrag() { if !Document.mutated("dragNoMotionScale") { noteMotion() } }

    private func noteMotion() {
        let now = CACurrentMediaTime()
        if now >= movingUntil {   // a new move: step up when the whole last one held the display rate
            if moveWorstMs > 0 && moveWorstMs < 18 && motionScale < 1 { motionScale = min(1, motionScale * 1.1) }
            moveWorstMs = 0
        }
        movingUntil = now + 0.22
    }

    nonisolated func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        MainActor.assumeIsolated {
            restart()
            // a view that grows may show faces the cut left coarse; a shrink of 10% or less shows nothing new
            let r = cutSizeRef, grows = size.width > r.width + 0.5 || size.height > r.height + 0.5
            let shrinks = size.width < 0.9 * r.width || size.height < 0.9 * r.height
            if Document.mutated("recutOnResize") || (!Document.mutated("resizeNoRecheck") && (r.width <= 0 || r.height <= 0 || grows || shrinks)) {
                cutSizeRef = size; onCameraChanged?()
            }
        }
    }

    nonisolated func draw(in view: MTKView) {
        MainActor.assumeIsolated { drawFrame() }
    }

    /// The benchmark holds every stage, so its timing is the trace alone.
    nonisolated(unsafe) static var held = false

    /// While a still renders or a batch runs, the stage traces only while it moves (at the reduced motion resolution) and
    /// one sample at a quarter of the resolution or less after any other change; otherwise it keeps the picture it has. One full-resolution sample of a heavy scene is one command buffer of seconds
    /// (0.7–3.0 s for a 5-million-triangle glass scene on an M1 Max), and while it runs macOS stops the still's own
    /// buffers beside it ("Impacting Interactivity", kIOGPUCommandBufferCallbackErrorImpactingInteractivity).
    var holdsForStill = false {
        didSet { rigOverlay.needsDisplay = true; if oldValue && !holdsForStill && renderer != nil { isPaused = false } }
    }

    private func drawFrame() {
        guard !Self.held, let r = renderer, let cam = camera, !inFlight, !Swatches.shared.inFlight else { return }
        let now = CACurrentMediaTime()
        let moving = now < movingUntil
        let held = holdsForStill && !Document.mutated("stageTracesDuringStill")
        if held && !moving && spp >= 1 { isPaused = true; return }
        let ds = drawableSize
        guard ds.width >= 1, ds.height >= 1 else { return }
        let scale = moving ? motionScale : held ? min(motionScale, 0.25) : 1
        let w = max(1, Int(ds.width * scale)), h = max(1, Int(ds.height * scale))
        if r.ensureTargets(width: w, height: h) { restart() }
        r.viewHeightPoints = Double(bounds.height)
        let lensReady = lens?.prepare(r, bounds: bounds, stageHasFrame: spp >= 1, resetSeed: Self.resetSeedOnRestart) ?? false
        let lensDue = lensReady && lens!.spp < lensLimit
        // at the cap while moving, the display link keeps running so the full-resolution restart follows the move
        if spp >= sampleLimit && moving && !lensDue { return }
        // u.spp is the samples before the last frame (the present divides by u.spp + 1)
        let atCap = r.uniform(camera: cam, frame: frameIndex, spp: Float(max(0, spp - 1)))
        if spp >= sampleLimit && !lensDue {
            if needsPresent, let cb = r.k.ctx.queue.makeCommandBuffer(), let pass = currentRenderPassDescriptor, let drawable = currentDrawable {
                needsPresent = false
                presentCount += 1
                r.encodePresent(cb, atCap, outsideSpp: region != nil ? outsideSpp : nil)
                if lensReady { lens!.encodeComposite(cb, camera: cam, into: r.image) }
                r.encodeBlit(cb, to: pass)
                cb.present(drawable)
                cb.commit()
            }
            isPaused = true; updateStatus(); return
        }
        needsPresent = false
        guard let cb = r.k.ctx.queue.makeCommandBuffer(), let pass = currentRenderPassDescriptor, let drawable = currentDrawable else { return }
        // the first frame after a restart goes alone, so a change shows after one frame's GPU time
        let n = spp >= sampleLimit ? 0 : moving || spp == 0 ? 1 : min(restFramesPerDraw, sampleLimit - spp)
        var u = atCap
        for _ in 0 ..< n {
            u = r.uniform(camera: cam, frame: frameIndex, spp: Float(spp))
            r.encodeTrace(cb, u)
            spp += 1; frameIndex &+= 1
        }
        if accumStart == nil { accumStart = now }
        if lensDue, let l = lens { _ = l.encodeTrace(cb, camera: cam, upTo: moving || l.spp == 0 ? 1 : 8, limit: lensLimit) }
        r.encodePresent(cb, u, outsideSpp: region != nil ? outsideSpp : nil)
        if lensReady { lens!.encodeComposite(cb, camera: cam, into: r.image) }
        presentCount += 1
        r.encodeBlit(cb, to: pass)
        cb.present(drawable)
        inFlight = true
        frameGeneration += 1
        let gen = frameGeneration
        cb.addCompletedHandler { [weak self] cb in
            let ms = n == 0 ? 0 : (cb.gpuEndTime - cb.gpuStartTime) * 1000 / Double(n), failed = cb.error != nil
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.frameDone(ms: ms, moving: moving, generation: gen, failed: failed) } }
        }
        cb.commit()
    }

    /// Frames in a row the graphics card refused or stopped.
    private(set) var failedFrames = 0

    private func frameDone(ms: Double, moving: Bool, generation: Int, failed: Bool) {
        inFlight = false
        if failed || Document.mutated("stageFrameFails") {
            // its samples were counted and never traced: start over, and after three in a row rest until something changes
            failedFrames += 1
            Swatches.shared.owedViewport = false
            Swatches.shared.pump()
            restart()
            if failedFrames >= 3 { failedFrames = 0; isPaused = true; flash("The graphics card stopped. Move the view to try again.", seconds: 6) }
            return
        }
        failedFrames = 0
        if let t0 = applyStart, generation >= applyGeneration {
            lastApplyMs = (CACurrentMediaTime() - t0) * 1000
            applyStart = nil
        }
        Swatches.shared.owedViewport = false
        Swatches.shared.pump()
        if moving {
            let now = CACurrentMediaTime()
            moveWorstMs = max(moveWorstMs, ms)
            if ms > 24 && motionScale > 0.26 && now >= moveCoolUntil {
                motionScale = max(0.25, motionScale * 0.85); moveCoolUntil = now + 0.3; moveWorstMs = 0
            }
        } else if ms > 0 {
            // at rest, batch frames into one command buffer up to ~30 ms of GPU work
            restFramesPerDraw = max(1, min(8, Int(30 / ms)))
            if isFullResolution, let r = renderer { restSecondsPerSampleMP = ms / 1000 / (Double(r.width * r.height) / 1e6) }
        }
    }

    var hasInFlight: Bool { inFlight }
    var isMoving: Bool { CACurrentMediaTime() < movingUntil }
    /// True when the trace targets are the drawable's size (no move's reduced resolution left).
    var isFullResolution: Bool { renderer.map { $0.width == Int(drawableSize.width) && $0.height == Int(drawableSize.height) } ?? false }
    /// True once a frame has completed since the last restart (idBuf holds the current scene).
    var hasFrame: Bool { spp >= 1 && !inFlight }
    /// True while a re-present (selection, light mix, lens closed) waits for the next draw.
    var presentPending: Bool { needsPresent }

    /// The present image drawn by the viewport's own blit into an offscreen target the size of the
    /// drawable: the bytes the window shows (bgra8, row 0 at the top).
    func blitSnapshot() -> (bytes: [UInt8], width: Int, height: Int)? {
        guard let r = renderer else { return nil }
        let w = Int(drawableSize.width), h = Int(drawableSize.height)
        guard w > 0, h > 0 else { return nil }
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: Kernels.format, width: w, height: h, mipmapped: false)
        td.usage = [.renderTarget]; td.storageMode = GPUStorage.textureMode(r.k.ctx.device)
        guard let t = r.k.ctx.device.makeTexture(descriptor: td), let cb = r.k.ctx.queue.makeCommandBuffer() else { return nil }
        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = t; rp.colorAttachments[0].loadAction = .clear; rp.colorAttachments[0].storeAction = .store
        r.encodeBlit(cb, to: rp)
        cb.commit(); cb.waitUntilCompleted()
        var px = [UInt8](repeating: 0, count: w * h * 4)
        guard (try? GPUStorage.read(t, region: MTLRegionMake2D(0, 0, w, h), into: &px, bytesPerRow: w * 4)) != nil else { return nil }
        return (px, w, h)
    }

    /// Waits for the frame in flight, then hands back the presented image as linear RGBA.
    func currentImage() -> (pixels: [Float], width: Int, height: Int)? {
        guard let r = renderer else { return nil }
        r.k.ctx.queue.makeCommandBuffer().map { $0.commit(); $0.waitUntilCompleted() }
        guard let px = r.imageLinearRGBA() else { return nil }
        return (px, r.width, r.height)
    }

    // MARK: lens

    /// The open lens, nil when none is.
    private(set) var lens: LensSession?
    /// The lens accumulates to the frame's cap (a region's ×4 is the stage's own).
    var lensLimit: Int { min(Self.maxSamples, Self.sampleCap ?? Self.maxSamples) }
    var onLensSwap: (() -> Void)?
    var onLensApply: (() -> Void)?, onLensDiscard: (() -> Void)?, onLensClearMaterial: (() -> Void)?, onLensClearEnvironment: (() -> Void)?

    /// Opens the lens at the stage center, 30% of the stage's short side across.
    func openLens() {
        guard lens == nil, renderer != nil else { return }
        let l = LensSession(center: NSPoint(x: bounds.midX, y: bounds.midY), radius: max(40, min(bounds.width, bounds.height) * 0.15))
        lens = l
        l.overlay.onMove = { [weak self] p in self?.moveLens(to: p) }
        l.overlay.onResize = { [weak self] r in self?.resizeLens(r) }
        l.overlay.onCancel = { [weak self] in self?.onLensDiscard?() }
        l.panel.onApply = { [weak self] in self?.onLensApply?() }
        l.panel.onDiscard = { [weak self] in self?.onLensDiscard?() }
        l.panel.onSwap = { [weak self] in self?.onLensSwap?() }
        l.panel.materialChip.onClear = { [weak self] in self?.onLensClearMaterial?() }
        l.panel.environmentChip.onClear = { [weak self] in self?.onLensClearEnvironment?() }
        l.panel.magnify.onChange = { [weak self] v, _ in self?.setLensMagnify(v) }
        l.panel.magnify.show(1)
        addSubview(l.frameView, positioned: .below, relativeTo: controls)
        addSubview(l.overlay, positioned: .below, relativeTo: controls)
        addSubview(l.panel, positioned: .below, relativeTo: controls)
        layoutLens()
        window?.makeFirstResponder(l.overlay)
        isPaused = false
    }

    /// Closes the lens; the stage shows its own picture again at the next draw.
    func closeLens() {
        guard let l = lens else { return }
        l.overlay.removeFromSuperview(); l.panel.removeFromSuperview(); l.frameView.removeFromSuperview()
        lens = nil
        needsPresent = true
        if renderer != nil { isPaused = false }
    }

    /// The lens center, kept on the stage.
    func moveLens(to p: NSPoint) {
        guard let l = lens else { return }
        l.center = NSPoint(x: max(0, min(bounds.width, p.x)), y: max(0, min(bounds.height, p.y)))
        l.invalidate(); layoutLens(); isPaused = false
    }

    func resizeLens(_ r: CGFloat) {
        guard let l = lens else { return }
        l.radius = max(30, min(r, min(bounds.width, bounds.height) * 0.45))
        l.invalidate(); layoutLens(); isPaused = false
    }

    func setLensMagnify(_ v: Double) {
        guard let l = lens else { return }
        l.magnify = max(Lens.magnifyRange.lowerBound, min(Lens.magnifyRange.upperBound, v))
        isPaused = false
    }

    /// The lens's swap changed (material, environment): the lens restarts at the next draw.
    func lensChanged() { lens?.invalidate(); isPaused = false }

    /// The overlay over the disc, and the panel beside it on the side with room, clear of the nav column.
    func layoutLens() {
        guard let l = lens else { return }
        let r = l.radius, pad = LensOverlay.knobR + 4
        l.overlay.radius = r
        l.overlay.frame = NSRect(x: l.center.x - r - pad, y: l.center.y - r - pad, width: 2 * (r + pad), height: 2 * (r + pad))
        l.overlay.window?.invalidateCursorRects(for: l.overlay)
        let size = l.panel.fittingSize
        if Document.mutated("lensFrameNaive") {
            let right = l.center.x + r + 14, y = max(8, min(bounds.height - size.height - 8, l.center.y - size.height / 2))
            l.panel.frame = NSRect(x: max(8, min(bounds.width - size.width - 8, right)), y: y, width: size.width, height: size.height)
            l.frameView.isHidden = true
            return
        }
        // the panel docks to the circle (LensFrame), y-down within the stage, clear of the left column and the nav column
        let H = bounds.height, a = lensArea
        let cx = l.center.x, cy = H - l.center.y, Ro = r + LensOverlay.knobR
        var t = LensFrame.choose(cx: cx, cy: cy, Ro: Ro, w: size.width, h: size.height, area: a)
        if let j = LensFrame.joined(cx: cx, cy: cy, Ro: Ro, rect: t.rect) { t.rect = j.rect }
        l.panel.frame = NSRect(x: t.content.x, y: H - t.content.y - size.height, width: size.width, height: size.height)
        let x0 = min(cx - Ro, t.rect.x0) - 2, x1 = max(cx + Ro, t.rect.x1) + 2, y0 = min(cy - Ro, t.rect.y0) - 2, y1 = max(cy + Ro, t.rect.y1) + 2
        l.frameView.isHidden = false
        l.frameView.frame = NSRect(x: x0, y: H - y1, width: x1 - x0, height: y1 - y0)
        l.frameView.show(cx: cx, cy: cy, Ro: Ro, tab: t, origin: CGPoint(x: x0, y: y0))
    }


    override func layout() {
        super.layout()
        controls.needsLayout = true
        layoutReference()
        updateViewFrame()
        // moving the card's constraint inside this pass leaves its frame behind: lay out once more
        if reclampCard() { DispatchQueue.main.async { [weak self] in self?.needsLayout = true } }
    }

    /// The reference photo over the stage between the left column and the nav column.
    func layoutReference() {
        let a = lensArea
        if Document.mutated("referenceOverPanels"), subviews.last !== referenceView { addSubview(referenceView) }
        referenceView.update(in: NSRect(x: a.x0, y: 0, width: max(1, a.x1 - a.x0), height: bounds.height))
    }
    var referenceShown: Bool { !referenceView.isHidden }

    /// The nav column's frame (orbit, pan, zoom, fit).
    var navColumnFrame: NSRect { nav.superview.map { $0 === self ? nav.frame : $0.frame } ?? nav.frame }

    /// The stage area the lens panel stays inside (y-down): right of the left column, left of the nav column.
    var lensArea: LensFrame.Rect {
        let leftCol = [controls, parts].filter { !$0.isHidden }.map(\.frame.maxX).max() ?? 0
        let navLeft = navColumnFrame.minX
        return LensFrame.Rect(x0: leftCol + 6, y0: 0, x1: navLeft - 6, y1: bounds.height)
    }

    /// True when view point `p` falls on the lens disc.
    func onLens(_ p: NSPoint) -> Bool {
        guard let l = lens else { return false }
        return hypot(p.x - l.center.x, p.y - l.center.y) <= l.radius
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        if lens != nil { moveLens(to: lens!.center); resizeLens(lens!.radius) }
        refreshDecalOutline()
    }

    // MARK: label outline

    /// The selected label's outline (the web's _rtDecalPreviewUpdate): a closed polygon of world points, or nil when
    /// there is nothing to show.
    var decalOutline: (() -> [SIMD3<Double>]?)?
    private lazy var decalLayer: CAShapeLayer = {
        let l = CAShapeLayer()
        l.fillColor = nil; l.strokeColor = NSColor(srgbRed: 0x7f / 255, green: 0xb8 / 255, blue: 1, alpha: 0.9).cgColor; l.lineWidth = 1.5
        l.isHidden = true
        wantsLayer = true; layer?.addSublayer(l)
        return l
    }()
    /// The outline as drawn (view points), empty when hidden.
    private(set) var decalOutlinePoints: [NSPoint] = []

    /// Redraws the outline from the live camera; a point behind the camera hides it.
    func refreshDecalOutline() {
        let w = decalOutline?() ?? []
        let pts = w.compactMap(viewPoint)
        decalOutlinePoints = pts.count >= 3 && pts.count == w.count ? pts : []
        CATransaction.begin(); CATransaction.setDisableActions(true)
        if decalOutlinePoints.isEmpty { decalLayer.isHidden = true } else {
            let p = CGMutablePath(); p.addLines(between: pts); p.closeSubpath()
            decalLayer.path = p; decalLayer.frame = bounds; decalLayer.isHidden = false
        }
        CATransaction.commit()
    }

    /// The view point a world point shows at (the inverse of ray(at:)); nil behind the camera.
    func viewPoint(_ q: SIMD3<Double>) -> NSPoint? {
        guard let c = camera, bounds.width > 0, bounds.height > 0 else { return nil }
        let b = c.basis, v = q - c.position, z = simd_dot(v, b.forward)
        guard z > 1e-6 else { return nil }
        // the frame is the camera's picture: tan offsets from its axis, over tan per point, from the frame's center
        let t = tan(c.fovDegrees * Double.pi / 360), f = viewFrame, k = f.tanPerPoint(t), s = c.shiftTan
        return NSPoint(x: Double(f.rect.midX) + (simd_dot(v, b.right) / z - s.x) / k, y: Double(f.rect.midY) + (simd_dot(v, b.up) / z - s.y) / k)
    }

    /// Accelerators beside the menu items (the web's keys): Delete removes the selected part, F frames everything.
    var onDeleteKey: (() -> Void)?
    var onFrameKey: (() -> Void)?
    /// Esc for an armed pick: true when it let one go.
    var onEscapeKey: (() -> Bool)?
    override func keyDown(with e: NSEvent) {
        if e.keyCode == 53, lens != nil { onLensDiscard?(); return }
        if e.keyCode == 53, onEscapeKey?() == true { return }
        let plain = e.modifierFlags.intersection([.command, .control, .option]).isEmpty
        if plain, e.keyCode == 51 || e.keyCode == 117, selectedPart >= 0 { onDeleteKey?(); return }
        if plain, e.charactersIgnoringModifiers?.lowercased() == "f" { onFrameKey?(); return }
        super.keyDown(with: e)
    }

    // MARK: input

    /// The idle auto-rotate's step: a move (reduced resolution while it lasts) with no gesture end, so no undo step.
    func drift(_ angle: Double) {
        guard var c = camera else { return }
        c.spin(angle)
        noteMotion()
        camera = c
        if Document.mutated("driftUndoes") { onCameraGestureEnded?() }
    }

    /// The scroll wheel's dolly, `factor` times the distance (a gate's zoom through the gesture path and its limits).
    func dollyGesture(_ factor: Double) { gesture { [weak self] c, _ in c.dolly(factor, subjectRadius: self?.subjectRadius ?? 0, held: self?.orbitHeld ?? 0) } }

    /// Points per 2·tan of the camera's field: the frame's height (a pan follows the hand at the frame's scale).
    var panHeight: Double { Double(max(viewFrame.rect.height, 1)) }
    private func gesture(_ change: (inout OrbitCamera, Double) -> Void) {
        if jobHoldsView?() == true {
            if Date().timeIntervalSince(lastHoldNote) > 2.5 { lastHoldNote = Date(); flash("The view holds still while this renders.", seconds: 2.5) }
            return
        }
        guard !cameraLocked, var c = camera, !viewRests() else { return }
        change(&c, Double(max(bounds.height, 1)))   // orbit turns per view height; pan reads the frame's (panHeight)
        noteMotion()
        camera = c
    }

    // MARK: placing the photo

    /// With the photo's Lock off the stage's own gestures place the photo instead of moving the camera.
    var photoLoose: (() -> Bool)?
    /// About a point, scaled and turned (degrees, clockwise), then moved; points and moves in frame heights from the
    /// frame's center, y down. `final` ends the gesture.
    var onPhotoPlace: ((_ about: SIMD2<Double>, _ scale: Double, _ turn: Double, _ by: SIMD2<Double>, _ final: Bool) -> Void)?
    private var photoRest: DispatchWorkItem?
    private var placing: Bool { photoLoose?() == true && jobHoldsView?() != true }
    private func frameSpot(_ e: NSEvent) -> SIMD2<Double> {
        let p = convert(e.locationInWindow, from: nil), r = viewFrame.rect
        return SIMD2(Double(p.x - r.midX), Double(r.midY - p.y)) / Double(max(r.height, 1))
    }
    private func placeDone() { photoRest?.cancel(); photoRest = nil; onPhotoPlace?(.zero, 1, 0, .zero, true) }
    /// A wheel has no release: the gesture ends when it rests.
    private func placeRests() {
        photoRest?.cancel()
        let w = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.placeDone() } }
        photoRest = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: w)
    }
    override func rotate(with e: NSEvent) {
        guard placing else { twistStep(rotation: Double(e.rotation), magnification: 0, kind: Self.rotateGesture, phase: e.phase); return }
        onPhotoPlace?(frameSpot(e), 1, -Double(e.rotation), .zero, false)
        if e.phase == .ended { placeDone() } else { placeRests() }
    }

    /// True on a locked view, saying so (not at every step of a gesture).
    func viewRests() -> Bool {
        guard let name = lockedView, !Document.mutated("lockIgnored") else { return false }
        if Date().timeIntervalSince(lastHoldNote) > 2.5 { lastHoldNote = Date(); flash("Camera locked at “\(name)”.", seconds: 2) }
        return true
    }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with e: NSEvent) {
        mouseTravel = 0
        aiming = nil
        let p = convert(e.locationInWindow, from: nil)
        if regionArmed { regionStart = p; return }
        if jobHoldsView?() != true, !placing, selectedPart >= 0, part(at: p) == selectedPart, let a = aimAnchor?(selectedPart), let n = camera?.basis.forward,
           let h = planeHit(p, a, n) { aiming = (selectedPart, h, a, n) }
    }
    /// Where the camera ray through view point p meets the plane through a with normal n.
    private func planeHit(_ p: NSPoint, _ a: SIMD3<Double>, _ n: SIMD3<Double>) -> SIMD3<Double>? {
        guard let r = ray(at: p) else { return nil }
        let den = simd_dot(r.dir, n)
        guard abs(den) > 1e-9 else { return nil }
        return r.origin + r.dir * (simd_dot(a - r.origin, n) / den)
    }
    override func mouseDragged(with e: NSEvent) {
        if let a = regionStart {
            let b = convert(e.locationInWindow, from: nil)
            regionLayer.path = CGPath(rect: CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(b.x - a.x), height: abs(b.y - a.y)), transform: nil)
            regionLayer.isHidden = false
            return
        }
        mouseTravel += hypot(Double(e.deltaX), Double(e.deltaY))
        if let g = aiming {
            if mouseTravel > 6, let h = planeHit(convert(e.locationInWindow, from: nil), g.at, g.n) {
                aiming!.last = h
                onAim?(g.part, h - g.last)
            }
            return
        }
        if placing {
            let h = Double(max(viewFrame.rect.height, 1))
            onPhotoPlace?(.zero, 1, 0, SIMD2(Double(e.deltaX), Double(e.deltaY)) / h, false)
            return
        }
        gesture { $0.orbit(dx: Double(e.deltaX), dy: Double(e.deltaY), height: $1) }
    }
    override func rightMouseDragged(with e: NSEvent) {
        gesture { c, _ in c.pan(dx: Double(e.deltaX), dy: Double(e.deltaY), height: panHeight) }
    }
    override func otherMouseDragged(with e: NSEvent) { rightMouseDragged(with: e) }
    /// A click that did not travel more than 6 points selects the part under it (the web's pointerup rule).
    override func mouseUp(with e: NSEvent) {
        if let a = regionStart, let r = renderer, bounds.width > 0, bounds.height > 0 {
            regionStart = nil; regionArmed = false
            let b = convert(e.locationInWindow, from: nil)
            func px(_ p: NSPoint) -> (Int, Int) {
                (max(0, min(r.width, Int((p.x / bounds.width * Double(r.width)).rounded()))),
                 max(0, min(r.height, Int(((bounds.height - p.y) / bounds.height * Double(r.height)).rounded()))))
            }
            let (ax, ay) = px(a), (bx, by) = px(b)
            if abs(bx - ax) >= 4 && abs(by - ay) >= 4 { setRegion((min(ax, bx), min(ay, by), max(ax, bx), max(ay, by))) }
            else { regionLayer.isHidden = true; flash("Drag a box over the area to refine.", seconds: 3) }
            return
        }
        if let g = aiming, mouseTravel > 6 { aiming = nil; onAimEnd?(g.part); return }
        aiming = nil
        if placing && mouseTravel > 0 { placeDone(); if mouseTravel > 6 { return } }
        if mouseTravel <= 6 {
            if let take = onClickPoint, take(convert(e.locationInWindow, from: nil)) { return }
            if !e.modifierFlags.intersection([.shift, .command]).isEmpty {
                // ⇧/⌘-click: the part joins or leaves the selection; a miss (or the Floor) keeps it
                let pi = part(at: convert(e.locationInWindow, from: nil))
                if pi >= 0, pi != renderer?.scene.groundPart { onTogglePick?(pi) }
                if mouseTravel > 0 { onCameraGestureEnded?() }
                return
            }
            clickSelect(at: convert(e.locationInWindow, from: nil))
            if e.clickCount >= 2 && selectedPart >= 0 { onPartDoubleClick?(selectedPart) }
        }
        if mouseTravel > 0 { onCameraGestureEnded?() }
    }

    /// The part menu for a part under a right-click (the Floor's own when it is the Floor).
    var partMenu: ((Int) -> NSMenu?)?
    /// The stage's menu under a right-click: the Floor's with the stage's own items, or the stage's alone over empty space.
    var stageMenu: ((Int) -> NSMenu?)?
    override func menu(for event: NSEvent) -> NSMenu? {
        let pi = part(at: convert(event.locationInWindow, from: nil))
        if pi >= 0, pi != renderer?.scene.groundPart { return partMenu?(pi) }
        return stageMenu?(pi)
    }

    /// The part under a point in view coordinates, read from idBuf; -1 for none.
    func part(at p: NSPoint) -> Int {
        guard let r = renderer, r.width > 0, bounds.width > 0, bounds.height > 0 else { return -1 }
        let x = Int(p.x / bounds.width * Double(r.width)), y = Int((bounds.height - p.y) / bounds.height * Double(r.height))
        return r.part(atPixel: x, y)
    }

    /// The camera ray through a view point: the trace kernel's primary ray at that spot (no lens jitter).
    func ray(at p: NSPoint) -> (origin: SIMD3<Double>, dir: SIMD3<Double>)? {
        guard let c = camera, bounds.width > 0, bounds.height > 0 else { return nil }
        let b = c.basis, t = tan(c.fovDegrees * Double.pi / 360), f = viewFrame, k = f.tanPerPoint(t)
        let sx = Double(p.x - f.rect.midX) * k, sy = Double(p.y - f.rect.midY) * k
        let s = c.shiftTan
        return (c.position, simd_normalize(b.forward + b.right * (sx + s.x) + b.up * (sy + s.y)))
    }

    /// The view point at the center of trace pixel (x, y).
    func point(atPixel x: Int, _ y: Int) -> NSPoint? {
        guard let r = renderer, r.width > 0 else { return nil }
        return NSPoint(x: (Double(x) + 0.5) / Double(r.width) * bounds.width,
                       y: bounds.height - (Double(y) + 0.5) / Double(r.height) * bounds.height)
    }

    func clickSelect(at p: NSPoint) {
        let pi = part(at: p)
        if let one = onSelectOne { one(pi); return }   // a plain click: this part alone, the selection set cleared
        selectedPart = pi
        onSelectionChanged?(selectedPart)
    }
    override func rightMouseUp(with e: NSEvent) { onCameraGestureEnded?() }

    /// Trackpad two-finger drag pans (content follows the fingers); a mouse wheel zooms, wheel
    /// away from you moving in, as OrbitControls' dolly.
    override func scrollWheel(with e: NSEvent) {
        if placing {
            let raw = e.scrollingDeltaY != 0 ? e.scrollingDeltaY : e.scrollingDeltaX   // Shift turns a wheel sideways
            let d = Double(raw) * (e.hasPreciseScrollingDeltas ? 1 : 16) * (e.isDirectionInvertedFromDevice ? -1 : 1)
            if e.modifierFlags.contains(.shift) { onPhotoPlace?(frameSpot(e), 1, d * 0.05, .zero, false) }
            else { onPhotoPlace?(frameSpot(e), exp(d * 0.0015), 0, .zero, false) }
            placeRests()
            return
        }
        if twist?.taken == true { return }
        if e.hasPreciseScrollingDeltas {
            let s: Double = e.isDirectionInvertedFromDevice ? 1 : -1
            gesture { c, _ in c.pan(dx: s * Double(e.scrollingDeltaX), dy: s * Double(e.scrollingDeltaY), height: panHeight) }
        } else {
            let dy = Double(e.scrollingDeltaY) * (e.isDirectionInvertedFromDevice ? -1 : 1)
            gesture { [weak self] c, _ in c.dolly(pow(0.95, dy), subjectRadius: self?.subjectRadius ?? 0, held: self?.orbitHeld ?? 0) }
        }
        if e.phase == .ended || e.momentumPhase == .ended { onCameraGestureEnded?() }
    }

    override func magnify(with e: NSEvent) {
        if placing {
            onPhotoPlace?(frameSpot(e), max(0.2, 1 + Double(e.magnification)), 0, .zero, false)
            if e.phase == .ended { placeDone() } else { placeRests() }
            return
        }
        pinch(Double(e.magnification), phase: e.phase)
    }

    /// A pinch step: the camera's zoom, unless the gesture has become a twist.
    func pinch(_ m: Double, phase: NSEvent.Phase) {
        if twistStep(rotation: 0, magnification: m, kind: Self.pinchGesture, phase: phase) { return }
        gesture { [weak self] c, _ in c.dolly(1 / max(0.2, 1 + m), subjectRadius: self?.subjectRadius ?? 0, held: self?.orbitHeld ?? 0) }
        if phase == .ended { onCameraGestureEnded?() }
    }

    // MARK: drag and drop

    private func droppedURLs(_ pb: NSPasteboard) -> [URL] {
        let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        return urls.filter { DocumentTypes.isOpenable($0) || Self.imageExtensions.contains($0.pathExtension.lowercased()) || $0.pathExtension.lowercased() == "hdr" }
    }
    private func draggedMaterial(_ pb: NSPasteboard) -> Int? { pb.string(forType: Self.materialType).flatMap(Int.init) }
    private func draggedEnvironment(_ pb: NSPasteboard) -> String? { pb.string(forType: Self.environmentType) }

    /// The lens rim brightens while a swatch or studio hovers over the disc.
    private func setLensGlow(_ on: Bool) {
        guard let l = lens, l.glow != on else { return }
        l.glow = on; l.overlay.glow = on
        needsPresent = true; isPaused = false
    }

    /// A swatch dragged over the model selects the part under it, as the web's drag does; over the lens it lights the
    /// rim and selects nothing. A studio is taken anywhere on the stage.
    private func dragUpdate(_ info: NSDraggingInfo) -> NSDragOperation {
        let p = convert(info.draggingLocation, from: nil), pb = info.draggingPasteboard
        let swap = draggedMaterial(pb) != nil || draggedEnvironment(pb) != nil
        setLensGlow(swap && onLens(p))
        if swap && onLens(p) { selectedPart = -1; return .copy }
        if draggedEnvironment(pb) != nil { return renderer != nil ? .copy : [] }
        if draggedMaterial(pb) != nil {
            if dragSel0 == nil { dragSel0 = selectionQuery?() ?? []; dragPrim0 = selectedPart }
            selectedPart = part(at: p)
            // two or more selected: the empty stage takes the drop too (it goes to the selection)
            return selectedPart >= 0 || (dragSel0?.count ?? 0) >= 2 ? .copy : []
        }
        return droppedURLs(pb).isEmpty ? [] : .copy
    }
    override func draggingEntered(_ info: NSDraggingInfo) -> NSDragOperation { dragUpdate(info) }
    override func draggingUpdated(_ info: NSDraggingInfo) -> NSDragOperation { dragUpdate(info) }
    override func draggingExited(_ info: NSDraggingInfo?) {
        setLensGlow(false)
        if let info, draggedMaterial(info.draggingPasteboard) != nil { selectedPart = dragSel0 != nil ? dragPrim0 : -1 }
        dragSel0 = nil   // draggingEnded may never come here once the drag left; coming back reads the selection afresh
    }
    /// The session is over (dropped here, elsewhere or cancelled): the next drag reads the selection afresh.
    override func draggingEnded(_ info: NSDraggingInfo) { dragSel0 = nil }
    override func performDragOperation(_ info: NSDraggingInfo) -> Bool {
        let p = convert(info.draggingLocation, from: nil), pb = info.draggingPasteboard
        setLensGlow(false)
        if onLens(p) {
            if let mi = draggedMaterial(pb) { selectedPart = -1; onSelectionChanged?(-1); onLensMaterialDrop?(mi); return true }
            if let slug = draggedEnvironment(pb) { onLensEnvironmentDrop?(slug); return true }
        }
        if let slug = draggedEnvironment(pb) { onEnvironmentDrop?(slug); return renderer != nil }
        if draggedMaterial(pb) != nil { return dropMaterial(pb, at: p) }
        let urls = droppedURLs(info.draggingPasteboard)
        // a Radiance .hdr is a light: it becomes the environment wherever it lands
        if let u = urls.first, u.pathExtension.lowercased() == "hdr", renderer != nil { onEnvironmentFile?(u); return true }
        if let u = urls.first, Self.imageExtensions.contains(u.pathExtension.lowercased()),
           onImageDrop?(u, part(at: convert(info.draggingLocation, from: nil))) == true { return true }
        return openDropped(info.draggingPasteboard)
    }

    /// Applies the swatch on a drag pasteboard to the part under `p`; the selection then clears (rtWireSwatch's finish).
    func dropMaterial(_ pb: NSPasteboard, at p: NSPoint) -> Bool {
        guard let mi = draggedMaterial(pb) else { return false }
        let pi = part(at: p)
        if let rule = onMaterialDropRule {
            let sel = dragSel0 ?? selectionQuery?() ?? [], prim = dragSel0 != nil ? dragPrim0 : selectedPart
            dragSel0 = nil
            return rule(mi, pi, convert(p, to: nil), sel, prim)
        }
        if pi >= 0 { onMaterialDrop?(mi, pi) }
        selectedPart = -1
        onSelectionChanged?(-1)
        return pi >= 0
    }

    /// Opens the openable files on a drag pasteboard; false when it holds none.
    func openDropped(_ pb: NSPasteboard) -> Bool {
        let urls = droppedURLs(pb)
        guard !urls.isEmpty else { return false }
        onOpenRequest?(urls)
        return true
    }
}

/// A drag handle in the viewport's nav column: the visible control for orbit, pan and zoom.
@MainActor
final class NavHandle: NSView {
    private let image: NSImageView
    private let onDrag: (Double, Double) -> Void
    var onEnd: (() -> Void)?
    /// A press released without a drag (the fit and gumball buttons).
    var onClick: (() -> Void)?
    private var baseTint: NSColor?
    /// A toggle that is on shows its glyph in the accent color (the gumball button).
    var lit = false { didSet { image.contentTintColor = lit ? .controlAccentColor : baseTint } }
    private var dragged = false

    init(symbol: String, tip: String, onDrag: @escaping (Double, Double) -> Void) {
        self.onDrag = onDrag
        image = NSImageView(image: NSImage(systemSymbolName: symbol, accessibilityDescription: tip)!)
        super.init(frame: .zero)
        identifier = NSUserInterfaceItemIdentifier(tip)
        Tooltips.set(self, tip)
        // The glyph sits in the glass's content view: the nav column's glass container lifts glass above its siblings.
        let holder = NSView()
        if GlassBackground.isGlass, #available(macOS 26, *), let g = GlassBackground.make(.hud, cornerRadius: 15) as? NSGlassEffectView {
            GlassBackground.install(g, in: self)
            g.contentView = holder
            image.contentTintColor = .labelColor
        } else {
            let fill = PanelFill(cornerRadius: 15)
            GlassBackground.install(fill, in: self)
            GlassBackground.install(holder, in: fill)   // the glyph over the fill, not behind it
            image.contentTintColor = .labelColor
        }
        baseTint = image.contentTintColor
        image.symbolConfiguration = .init(pointSize: 14, weight: .regular)
        image.translatesAutoresizingMaskIntoConstraints = false
        if holder.superview == nil { holder.translatesAutoresizingMaskIntoConstraints = false; GlassBackground.install(holder, in: self) }
        holder.addSubview(image)
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 30), heightAnchor.constraint(equalToConstant: 30),
            image.centerXAnchor.constraint(equalTo: centerXAnchor), image.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    /// The whole handle takes the press, its glass and glyph included.
    override func hitTest(_ p: NSPoint) -> NSView? { !isHidden && frame.contains(p) ? self : nil }
    override func mouseDown(with e: NSEvent) { dragged = false; if onClick == nil { NSCursor.closedHand.push() } }
    override func mouseDragged(with e: NSEvent) { dragged = true; onDrag(Double(e.deltaX), Double(e.deltaY)) }
    override func mouseUp(with e: NSEvent) {
        if let c = onClick { if !dragged && bounds.contains(convert(e.locationInWindow, from: nil)) { c() }; return }
        NSCursor.pop(); onEnd?()
    }
    override func resetCursorRects() { addCursorRect(bounds, cursor: onClick == nil ? .openHand : .pointingHand) }

    // VoiceOver: a drag handle is a button whose named steps move the view as a short drag would (one undo step each);
    // the fit and gumball handles press
    var axName = ""
    var steps: [(name: String, dx: Double, dy: Double)] = []
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .button }
    override func accessibilityLabel() -> String? { axName }
    override func accessibilityPerformPress() -> Bool {
        if let c = onClick { c(); return true }
        guard let f = steps.first else { return false }
        step(f.dx, f.dy); return true
    }
    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        steps.isEmpty ? nil : steps.map { s in NSAccessibilityCustomAction(name: s.name) { [weak self] in self?.step(s.dx, s.dy); return true } }
    }
    override func accessibilityPerformIncrement() -> Bool { guard steps.count > 1 else { return false }; step(steps[1].dx, steps[1].dy); return true }
    override func accessibilityPerformDecrement() -> Bool { guard let f = steps.first else { return false }; step(f.dx, f.dy); return true }
    func step(_ dx: Double, _ dy: Double) { onDrag(dx, dy); onEnd?() }
}

/// Every control's tooltip, kept with the control so the Preferences toggle can take them all off and put them back.
@MainActor
enum Tooltips {
    private static let texts = NSMapTable<NSView, NSString>.weakToStrongObjects()

    /// Gives `v` the tooltip `text`, shown while Show tooltips is on.
    static func text(_ v: NSView) -> String? { texts.object(forKey: v) as String? }

    static func set(_ v: NSView, _ text: String?) {
        if let text { texts.setObject(text as NSString, forKey: v) } else { texts.removeObject(forKey: v) }
        v.toolTip = Prefs.tooltips || Document.mutated("tooltipsIgnorePref") ? text : nil
    }

    /// Applies the toggle to every control that has a tooltip, in every window.
    static func refresh() {
        guard !Document.mutated("tooltipsIgnorePref") else { return }
        let on = Prefs.tooltips
        for case let v as NSView in texts.keyEnumerator().allObjects { v.toolTip = on ? texts.object(forKey: v) as String? : nil }
    }
}

/// A control's tooltip; the text also becomes its identifier (scripts read it) unless the control already has one.
@MainActor
func tip(_ v: NSView, _ text: String) {
    if v.identifier == nil || v.identifier?.rawValue == Tooltips.text(v) { v.identifier = NSUserInterfaceItemIdentifier(text) }
    Tooltips.set(v, text)
}

/// The camera safe box: the view frame (ViewFrame, y-up view points), the stage outside it dimmed and a thin line on
/// its edge (rtSafeBox). Never takes a click.
final class SafeBoxView: NSView {
    var aspect = 1.7778 { didSet { needsDisplay = true } }
    var frameRect: CGRect? { didSet { if frameRect != oldValue { needsDisplay = true } } }
    /// Prefs.safeGuides: thirds lines and center lines over the framed area (the whole stage when the box is hidden).
    var guides = Prefs.safeGuides { didSet { if guides != oldValue { needsDisplay = true } } }
    /// The edge's gray (Viewport.followGround): the ground under it moved 18% toward the far end.
    var edgeGray = 1.0 { didSet { if abs(edgeGray - oldValue) > 1.0 / 255 { needsDisplay = true } } }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override var isOpaque: Bool { false }
    override func setFrameSize(_ newSize: NSSize) { super.setFrameSize(newSize); needsDisplay = true }
    override func draw(_ dirty: NSRect) {
        guard let box = frameRect, box.width > 0, box.height > 0 else { drawGuides(in: bounds); return }
        defer { drawGuides(in: box) }
        NSColor(red: 6 / 255, green: 5 / 255, blue: 10 / 255, alpha: 0.18).setFill()
        let outside = NSBezierPath(rect: bounds)
        outside.append(NSBezierPath(rect: box))
        outside.windingRule = .evenOdd
        outside.fill()
        NSColor(white: edgeGray, alpha: 0.9).setStroke()
        let edge = NSBezierPath(rect: box.insetBy(dx: 0.5, dy: 0.5))
        edge.lineWidth = 1
        edge.stroke()
    }

    /// Each line is a dark and a light hairline side by side, so it shows on a white picture and on a black one.
    private func drawGuides(in r: NSRect) {
        guard guides != "off" else { return }
        func lines(_ at: [Double], dash: [CGFloat]?) {
            for (ink, o) in [(NSColor.black.withAlphaComponent(0.5), 1.5), (NSColor.white.withAlphaComponent(0.75), 0.5)] {
                let p = NSBezierPath(); p.lineWidth = 1
                if let dash { p.setLineDash(dash, count: dash.count, phase: 0) }
                for f in at {
                    let x = (r.minX + r.width * f).rounded() + o, y = (r.minY + r.height * f).rounded() + o
                    p.move(to: NSPoint(x: x, y: r.minY)); p.line(to: NSPoint(x: x, y: r.maxY))
                    p.move(to: NSPoint(x: r.minX, y: y)); p.line(to: NSPoint(x: r.maxX, y: y))
                }
                ink.setStroke(); p.stroke()
            }
        }
        if guides == "thirds" || guides == "both" { lines([1.0 / 3, 2.0 / 3], dash: nil) }
        if guides == "center" || guides == "both" { lines([0.5], dash: [4, 4]) }
    }
}


/// A thin bar filled from both ends: `left` from the left edge, `right` from the right, as fractions of the whole.
final class DualBar: NSView {
    var left = 0.0 { didSet { needsDisplay = true } }
    var right = 0.0 { didSet { needsDisplay = true } }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 6) }
    override func draw(_ dirtyRect: NSRect) {
        let r = bounds.insetBy(dx: 0, dy: 0.5)
        NSColor.quaternaryLabelColor.setFill(); NSBezierPath(roundedRect: r, xRadius: r.height / 2, yRadius: r.height / 2).fill()
        let l = max(0, min(1, left)), rt = max(0, min(1 - l, right))
        NSColor.controlAccentColor.setFill()
        NSBezierPath(roundedRect: NSRect(x: r.minX, y: r.minY, width: r.width * l, height: r.height), xRadius: r.height / 2, yRadius: r.height / 2).fill()
        NSColor.systemTeal.setFill()
        NSBezierPath(roundedRect: NSRect(x: r.maxX - r.width * rt, y: r.minY, width: r.width * rt, height: r.height), xRadius: r.height / 2, yRadius: r.height / 2).fill()
    }
}
