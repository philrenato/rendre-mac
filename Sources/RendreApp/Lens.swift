import AppKit
import Metal
import RendreScene

/// The lens: a movable circle on the stage that shows a what-if inside it. A material dropped on it dresses the part
/// under its center; an environment dropped on it replaces the whole environment inside it. Inside the disc is a
/// second, small render of the same camera through an off-axis frustum cropped to the lens's square (the trace kernel
/// builds rays from camFwd + camRight·x + camUp·y without normalizing camFwd, so shifting camFwd along right and up moves
/// the frustum), traced with its own accum and idBuf and the swap bound in place of the stage's partMats, envTex and
/// envAux. The stage's accumulation is never touched; the disc is drawn over the stage's presented image.
enum Lens {
    static let magnifyRange = 1.0 ... 1.8

    /// Pgon's LENS_FS at uMag 1 (the crop does the magnifying): r < 0.85 is the lens image texel for texel; in the
    /// outer 15% R and B read at slightly different radii (the prism rim), the split returning to zero at the rim;
    /// a one-sided highlight from the upper left rides r 0.86–0.985; `glow` brightens that band while a drop is over
    /// the lens. Coordinates are trace pixels, row 0 at the top; `square` draws the whole square (a red run).
    static let compositeMSL = """
    #include <metal_stdlib>
    using namespace metal;
    struct VO { float4 p [[position]]; float2 uv; };
    vertex VO blitV(uint vi [[vertex_id]]) {
        const float2 q[3] = { float2(-1.0, -3.0), float2(-1.0, 1.0), float2(3.0, 1.0) };
        VO o; o.p = float4(q[vi], 0.0, 1.0); o.uv = float2((q[vi].x + 1.0) * 0.5, (1.0 - q[vi].y) * 0.5); return o;
    }
    struct LensU { float2 center; float2 origin; float2 size; float radius; float split; float glow; float square; };
    float3 tap(texture2d<float> t, sampler s, constant LensU& L, float2 q) { return t.sample(s, (L.center + q - L.origin) / L.size).rgb; }
    fragment float4 lensF(VO i [[stage_in]], texture2d<float> src [[texture(0)]], sampler s [[sampler(0)]], constant LensU& L [[buffer(0)]]) {
        float2 p = i.p.xy - L.center;
        float r = length(p) / L.radius;
        if (r > 1.0 && L.square < 0.5) discard_fragment();
        float split = L.split * 0.015 * smoothstep(0.85, 0.94, r) * (1.0 - smoothstep(0.96, 1.0, r));
        float3 col;
        if (split > 0.0) {
            col = float3(tap(src, s, L, p * (1.0 - split)).r, tap(src, s, L, p).g, tap(src, s, L, p * (1.0 + split)).b);
        } else {
            uint2 c = uint2(clamp(i.p.xy - L.origin, float2(0.0), L.size - 1.0));
            col = src.read(c).rgb;
        }
        float band = smoothstep(0.86, 0.90, r) * (1.0 - smoothstep(0.95, 0.985, r));
        float2 up = float2(-0.7071, -0.7071);
        float facing = r > 0.0 ? max(dot(p / (r * L.radius), up), 0.0) : 0.0;
        col += 0.12 * pow(facing, 3.0) * band + L.glow * 0.18 * band;
        return float4(col, 1.0);
    }
    """
}

/// The lens's square at the stage's trace size: origin (x0, y0), side d (the disc's diameter), the stage's W × H.
struct LensGeometry: Equatable {
    var x0: Int, y0: Int, d: Int, W: Int, H: Int, magnify: Double
    var centerX: Double { Double(x0) + Double(d) / 2 }
    var centerY: Double { Double(y0) + Double(d) / 2 }
}

/// One open lens: where it sits (view points), what it holds, and its own accumulation.
@MainActor
final class LensSession {
    var center: NSPoint
    var radius: CGFloat
    var magnify = 1.0 { didSet { if magnify != oldValue { dirty = true } } }
    /// A material row (a library swatch's index, or the row a stage part wore when Swap took it), worn by `target`
    /// inside the lens.
    var material: Int? { didSet { if material != oldValue { dirty = true } } }
    /// What the stage wore when Swap took it into the lens (its record, which may be an edited copy); nil for a swatch
    /// dropped on the lens.
    var heldMaterial: (state: Document.PartMaterial, name: String, image: NSImage?)?
    /// A Look worn inside the lens: each covered part's partMats word, and the edited copies it packs as rows after the
    /// stage's.
    struct LensLook { var look: SavedLook; var words: [Int: UInt32]; var rows: [[Float]] }
    var look: LensLook? { didSet { dirty = true } }
    private var lookMats: MTLBuffer?
    /// An environment and its packed resources (envTex, envAux, the CDF size).
    private(set) var environment: EnvironmentState?
    private var envResources: (tex: MTLTexture, aux: MTLBuffer, logical: Int, cw: Int, ch: Int)?
    /// The part under the lens center (from the stage's idBuf); −1 is none.
    private(set) var target = -1
    /// True while a drop hovers over the disc.
    var glow = false
    private(set) var renderer: LiveRenderer?
    /// The stage renderer's view frame (its own renderer is a sharing copy without one).
    private var stageFrame: ViewFrame?
    private(set) var spp = 0
    private var frame: UInt32 = 0
    private(set) var geometry: LensGeometry?
    /// Set by any change to what the lens shows; the samples so far no longer count.
    private var dirty = true { didSet { if dirty { spp = 0 } } }
    private var partMats: MTLBuffer?
    let overlay = LensOverlay()
    let panel = LensPanel()
    /// The glass and outline that join the panel to the circle.
    let frameView = LensFrameView(frame: .zero)

    init(center: NSPoint, radius: CGFloat) { self.center = center; self.radius = radius }

    var hasSwap: Bool { material != nil || environment != nil || look != nil }

    func setEnvironment(_ e: EnvironmentState?, _ p: EnvPack.Packed?, device: MTLDevice) throws {
        if let e, let p {
            let (t, b, n) = try GPUScene.environmentResources(p, device: device)
            envResources = (t, b, n, p.aux.cw, p.aux.ch)
            environment = e
        } else { envResources = nil; environment = nil }
        dirty = true
    }

    /// The accumulation restarts at the next frame (the stage's scene, camera or look changed).
    func invalidate() { dirty = true }

    /// The stage let its scene go (a load or swap began): the lens lets go of it too, so it is freed before the next
    /// scene is built, not after.
    func releaseScene() { renderer = nil; dirty = true }

    /// The square for the stage's trace size W × H and the view's bounds.
    func geometry(bounds b: NSRect, W: Int, H: Int) -> LensGeometry {
        let sx = Double(W) / Double(max(b.width, 1)), sy = Double(H) / Double(max(b.height, 1))
        let d = max(8, Int((2 * Double(radius) * sx).rounded()))
        let cx = Double(center.x) * sx, cy = Double(b.height - center.y) * sy
        return LensGeometry(x0: Int((cx - Double(d) / 2).rounded()), y0: Int((cy - Double(d) / 2).rounded()), d: d, W: W, H: H, magnify: magnify)
    }

    /// Readies the lens for this frame against the stage renderer `r`: the square, the target part (read from the
    /// stage's idBuf, so only once the stage has a frame), and on any change the targets, the stage's look and the
    /// swap rebound, the accumulation restarted. False while the target cannot be read yet.
    func prepare(_ r: LiveRenderer, bounds: NSRect, stageHasFrame: Bool, resetSeed: Bool) -> Bool {
        let g = geometry(bounds: bounds, W: r.width, H: r.height)
        if stageFrame != r.viewFrame { stageFrame = r.viewFrame; dirty = true }   // the stage's frame: the lens traces its rays
        if renderer == nil || renderer!.scene !== r.scene { renderer = LiveRenderer(sharing: r); dirty = true }
        if g != geometry { geometry = g; dirty = true }
        if stageHasFrame {
            let t = r.part(atPixel: Int(g.centerX), Int(g.centerY))
            if t != target { target = t; if material != nil { dirty = true } }
        } else if material != nil { return false }
        if dirty { rebuild(r, g); dirty = false; spp = 0; if resetSeed { frame = 0 } }
        return true
    }

    private func rebuild(_ r: LiveRenderer, _ g: LensGeometry) {
        guard let lr = renderer else { return }
        lr.adopt(r)
        _ = lr.ensureTargets(width: g.d, height: g.d)
        lr.bufferOverrides = [:]; lr.textureOverrides = [:]; lr.filterBitsOverride = nil
        if let m = material, target >= 0, target < r.scene.partCount {
            var pm = r.scene.partMatsData
            pm.withUnsafeMutableBytes { p in
                let w = p.bindMemory(to: UInt32.self)
                w[target] = UInt32(m) | (w[target] & 0x8000_0000)
            }
            if partMats == nil || partMats!.length < pm.count {
                partMats = r.k.ctx.device.makeBuffer(length: max(pm.count, 16), options: .storageModeShared)
            }
            if let b = partMats {
                pm.withUnsafeBytes { _ = memcpy(b.contents(), $0.baseAddress!, pm.count) }
                lr.bufferOverrides["partMats"] = (b, pm.count)
                lr.filterBitsOverride = r.scene.filterBits(partMats: pm)
            }
        }
        if let lk = look, !Document.mutated("lensIgnoresSwap") {
            var pm = r.scene.partMatsData
            pm.withUnsafeMutableBytes { p in
                let w = p.bindMemory(to: UInt32.self)
                for (pi, word) in lk.words where pi < w.count { w[pi] = word }
            }
            var mats = r.scene.materialsData
            for row in lk.rows { row.withUnsafeBytes { mats.append(contentsOf: $0) } }
            if partMats == nil || partMats!.length < pm.count {
                partMats = r.k.ctx.device.makeBuffer(length: max(pm.count, 16), options: .storageModeShared)
            }
            if lookMats == nil || lookMats!.length < mats.count {
                lookMats = r.k.ctx.device.makeBuffer(length: max(mats.count, 16), options: .storageModeShared)
            }
            if let b = partMats, let mb = lookMats {
                pm.withUnsafeBytes { _ = memcpy(b.contents(), $0.baseAddress!, pm.count) }
                mats.withUnsafeBytes { _ = memcpy(mb.contents(), $0.baseAddress!, mats.count) }
                lr.bufferOverrides["partMats"] = (b, pm.count)
                lr.bufferOverrides["mats"] = (mb, mats.count)
                lr.filterBitsOverride = r.scene.filterBits(partMats: pm, mats: mats)
            }
        }
        if let e = environment, let res = envResources {
            lr.textureOverrides["envTex"] = res.tex
            lr.bufferOverrides["envAux"] = (res.aux, res.logical)
            lr.setEnvironment(e, cdfWidth: res.cw, cdfHeight: res.ch)
        }
    }

    /// The lens frame's uniforms: the stage camera's frustum cut to the square around the lens center, its half-extent
    /// divided by the magnification. At 1:1 lens pixel (x, y) traces stage pixel (x0 + x, y0 + y)'s ray.
    private func uniform(_ c: OrbitCamera, _ g: LensGeometry, spp s: Int) -> [UInt32] {
        // the stage's own field around its slid axis (ViewFrame), then the lens's square inside it
        let tc = tan(c.fovDegrees * Double.pi / 360), vf = stageFrame
        let t = vf?.viewTan(tc) ?? tc, o = vf?.axisOffset(tc) ?? .zero, a = Double(g.W) / Double(max(g.H, 1))
        let sx = (2 * g.centerX / Double(g.W) - 1) * a * t + o.x, sy = (1 - 2 * g.centerY / Double(g.H)) * t + o.y
        let m = Document.mutated("lensMagIgnored") ? 1 : g.magnify
        if renderer!.photoShown {   // the photo's frame as the stage has it, seen through the square
            let k = Double(g.W) / Double(vf?.view.width ?? CGFloat(g.W))
            let fx = vf.map { Double($0.rect.midX) * k } ?? Double(g.W) / 2, fy = vf.map { Double($0.view.height - $0.rect.midY) * k } ?? Double(g.H) / 2
            let fh = vf.map { Double($0.rect.height) * k } ?? Double(g.H)
            renderer!.photoPlace = PhotoPlacement(camera: c, tanFov: tc, cx: Double(g.d) / 2 + (fx - Double(g.centerX)) * m,
                                                  cy: Double(g.d) / 2 + (fy - Double(g.centerY)) * m, fh: fh * m,
                                                  aspect: vf.map { Double($0.rect.width / $0.rect.height) } ?? a)
        }
        return renderer!.uniform(camera: c, width: g.d, height: g.d, tanFov: Double(g.d) * t / (m * Double(g.H)),
                                 forwardShift: sy, rightShift: sx, frame: frame, spp: Float(s), selected: -1)
    }

    /// Encodes up to `n` lens frames; returns how many.
    func encodeTrace(_ cb: MTLCommandBuffer, camera c: OrbitCamera, upTo n: Int, limit: Int) -> Int {
        guard let lr = renderer, let g = geometry, spp < limit else { return 0 }
        let k = min(n, limit - spp)
        for _ in 0 ..< k {
            lr.encodeTrace(cb, uniform(c, g, spp: spp))
            spp += 1; frame &+= 1
        }
        return k
    }

    /// Presents the lens accumulation and draws the disc over `image` (the stage's presented picture).
    func encodeComposite(_ cb: MTLCommandBuffer, camera c: OrbitCamera, into image: MTLTexture?) {
        guard let lr = renderer, let g = geometry, spp > 0, let image, let src = lr.image,
              let pipe = try? lr.k.lensComposite() else { return }
        lr.encodePresent(cb, uniform(c, g, spp: spp - 1))
        let x0 = max(0, g.x0), y0 = max(0, g.y0), x1 = min(image.width, g.x0 + g.d), y1 = min(image.height, g.y0 + g.d)
        guard x1 > x0, y1 > y0 else { return }
        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = image; rp.colorAttachments[0].loadAction = .load; rp.colorAttachments[0].storeAction = .store
        guard let enc = cb.makeRenderCommandEncoder(descriptor: rp) else { return }
        enc.setScissorRect(MTLScissorRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0))
        enc.setRenderPipelineState(pipe)
        enc.setFragmentTexture(src, index: 0)
        enc.setFragmentSamplerState(lr.k.blitSampler, index: 0)
        var u: [Float] = [Float(g.centerX), Float(g.centerY), Float(g.x0), Float(g.y0), Float(g.d), Float(g.d), Float(g.d) / 2,
                          1, glow ? 1 : 0, Document.mutated("lensSquare") ? 1 : 0]
        enc.setFragmentBytes(&u, length: u.count * 4, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
    }

    /// The lens idBuf (part + 1 per pixel, row 0 at the top) as its last spp-0 frame wrote it.
    func idSnapshot() -> [UInt32] { renderer?.idSnapshot() ?? [] }
}

/// The lens on the stage: takes presses on the disc (a drag moves it, so a drag that starts inside never orbits) and
/// on the knob (a drag resizes it); the wheel over it resizes it too. Draws a hairline rim and the knob; the picture
/// inside is the Metal composite beneath.
@MainActor
final class LensOverlay: NSView {
    var onMove: ((NSPoint) -> Void)?
    var onResize: ((CGFloat) -> Void)?
    var onMoveEnded: (() -> Void)?
    var onCancel: (() -> Void)?
    var radius: CGFloat = 60 { didSet { needsDisplay = true } }
    var glow = false { didSet { if glow != oldValue { needsDisplay = true } } }
    static let knobR: CGFloat = 7
    private enum Grab { case move(NSPoint, NSPoint), resize }
    private var grab: Grab?

    override var isFlipped: Bool { false }
    override var isOpaque: Bool { false }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// The lens center in this view.
    private var mid: NSPoint { NSPoint(x: bounds.midX, y: bounds.midY) }
    /// The knob's center: on the rim at the lower right.
    var knobPoint: NSPoint { NSPoint(x: mid.x + radius * 0.7071, y: mid.y - radius * 0.7071) }

    override func hitTest(_ p: NSPoint) -> NSView? {
        guard !isHidden, let sv = superview else { return nil }
        let q = convert(p, from: sv)
        if hypot(q.x - knobPoint.x, q.y - knobPoint.y) <= Self.knobR + 4 { return self }
        return hypot(q.x - mid.x, q.y - mid.y) <= radius ? self : nil
    }

    override func draw(_ dirty: NSRect) {
        let ring = NSBezierPath(ovalIn: NSRect(x: mid.x - radius + 0.5, y: mid.y - radius + 0.5, width: 2 * radius - 1, height: 2 * radius - 1))
        ring.lineWidth = glow ? 2.5 : 1
        NSColor.black.withAlphaComponent(0.25).setStroke(); ring.stroke()
        let inner = NSBezierPath(ovalIn: NSRect(x: mid.x - radius + 1.5, y: mid.y - radius + 1.5, width: 2 * radius - 3, height: 2 * radius - 3))
        inner.lineWidth = 1
        (glow ? NSColor.controlAccentColor : NSColor.white.withAlphaComponent(0.6)).setStroke(); inner.stroke()
        let k = knobPoint, r = Self.knobR
        let knob = NSBezierPath(ovalIn: NSRect(x: k.x - r, y: k.y - r, width: 2 * r, height: 2 * r))
        NSColor.white.setFill(); knob.fill()
        NSColor.black.withAlphaComponent(0.35).setStroke(); knob.lineWidth = 1; knob.stroke()
    }

    override func resetCursorRects() {
        let k = knobPoint, r = Self.knobR + 4
        addCursorRect(NSRect(x: k.x - r, y: k.y - r, width: 2 * r, height: 2 * r), cursor: .crosshair)
    }

    override func mouseDown(with e: NSEvent) {
        window?.makeFirstResponder(self)
        guard let sv = superview else { return }
        let q = convert(e.locationInWindow, from: nil)
        if hypot(q.x - knobPoint.x, q.y - knobPoint.y) <= Self.knobR + 4 { grab = .resize; return }
        grab = .move(sv.convert(e.locationInWindow, from: nil), NSPoint(x: frame.midX, y: frame.midY))
        NSCursor.closedHand.push()
    }
    override func mouseDragged(with e: NSEvent) {
        guard let sv = superview, let g = grab else { return }
        let p = sv.convert(e.locationInWindow, from: nil)
        switch g {
        case .move(let start, let c0): onMove?(NSPoint(x: c0.x + p.x - start.x, y: c0.y + p.y - start.y))
        case .resize: onResize?(hypot(p.x - frame.midX, p.y - frame.midY))
        }
    }
    override func mouseUp(with e: NSEvent) {
        if case .move = grab { NSCursor.pop() }
        grab = nil
        onMoveEnded?()
    }
    override func scrollWheel(with e: NSEvent) {
        let dy = e.hasPreciseScrollingDeltas ? e.scrollingDeltaY : e.scrollingDeltaY * 6
        onResize?(radius * pow(1.004, dy))
    }
    override func cancelOperation(_ sender: Any?) { onCancel?() }
    override func keyDown(with e: NSEvent) { if e.keyCode == 53 { onCancel?() } else { super.keyDown(with: e) } }
}

/// The lens's panel beside the disc: a chip per swap (its picture, its name, ✕ to take it out), Magnify, Apply and
/// Discard. Glass, as the stage's other panels.
@MainActor
final class LensPanel: StagePanel {
    static let width: CGFloat = 196
    let hint = NSTextField(labelWithString: "Drop a material or studio on the lens")
    let materialChip = LensChip()
    let environmentChip = LensChip()
    let magnify = SliderRow(title: "Magnify", unit: "×", lo: 1, hi: 1.8, k: 10, digits: 1, tip: "Zoom the inside of the lens")
    let applyButton = NSButton(title: "Apply", target: nil, action: nil)
    let discardButton = NSButton(title: "Discard", target: nil, action: nil)
    let swapButton = NSButton(title: "Swap with stage", target: nil, action: nil)
    var onApply: (() -> Void)?, onDiscard: (() -> Void)?, onSwap: (() -> Void)?

    init() {
        super.init(frame: .zero)
        appearance = PanelFill.appearance   // its controls sit on the drawers' gray (LensFrameView), in Light mode too
        let head = ControlsPanel.head("LENS")
        hint.font = .systemFont(ofSize: 11); hint.textColor = .quietText
        hint.lineBreakMode = .byWordWrapping; hint.maximumNumberOfLines = 2; hint.preferredMaxLayoutWidth = Self.width - 20
        applyButton.bezelStyle = .push; applyButton.bezelColor = .controlAccentColor; applyButton.keyEquivalent = ""
        discardButton.bezelStyle = .push
        applyButton.target = self; applyButton.action = #selector(applyPressed(_:))
        discardButton.target = self; discardButton.action = #selector(discardPressed(_:))
        swapButton.bezelStyle = .push
        swapButton.image = NSImage(systemSymbolName: "arrow.triangle.2.circlepath", accessibilityDescription: nil)
        swapButton.imagePosition = .imageLeading
        swapButton.target = self; swapButton.action = #selector(swapPressed(_:))
        tip(swapButton, "The stage takes the lens’s look, the lens takes the stage’s: press again to flip back")
        tip(applyButton, "Make the lens’s swap real: one undo step")
        tip(discardButton, "Put the lens away; nothing changes")
        tip(materialChip.clear, "Take the material out of the lens")
        tip(environmentChip.clear, "Take the studio out of the lens")
        let buttons = NSStackView(views: [applyButton, discardButton])
        buttons.orientation = .horizontal; buttons.distribution = .fillEqually; buttons.spacing = 8
        let col = NSStackView(views: [head, hint, materialChip, environmentChip, magnify, buttons, swapButton])
        col.orientation = .vertical; col.alignment = .leading; col.spacing = 8
        col.translatesAutoresizingMaskIntoConstraints = false
        addSubview(col)
        for v in [hint, materialChip, environmentChip, magnify, buttons, swapButton] as [NSView] { v.widthAnchor.constraint(equalTo: col.widthAnchor).isActive = true }
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: Self.width),
            col.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10), col.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            col.topAnchor.constraint(equalTo: topAnchor, constant: 10), col.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
        ])
        show(material: nil, environment: nil)
        // the frame behind draws this panel's glass and border, joined to the circle
        backdrop.isHidden = true
        layer?.borderWidth = 0
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Each swap's chip (nil hides it); the hint shows while the lens holds nothing, and Apply needs a swap.
    func show(material: (NSImage?, String)?, environment: (NSImage?, String)?) {
        materialChip.set(material); environmentChip.set(environment)
        hint.isHidden = material != nil || environment != nil
        applyButton.isEnabled = hint.isHidden
        swapButton.isEnabled = hint.isHidden
    }

    @objc private func applyPressed(_ s: Any?) { onApply?() }
    @objc private func discardPressed(_ s: Any?) { onDiscard?() }
    @objc private func swapPressed(_ s: Any?) { onSwap?() }
}

/// One swap in the lens panel: thumbnail, name, ✕.
@MainActor
final class LensChip: NSView {
    let image = NSImageView()
    let label = NSTextField(labelWithString: "")
    let clear = NSButton(image: NSImage(systemSymbolName: "xmark", accessibilityDescription: "Remove")!, target: nil, action: nil)
    var onClear: (() -> Void)?

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        image.imageScaling = .scaleProportionallyUpOrDown
        image.wantsLayer = true; image.layer?.cornerRadius = 4; image.layer?.masksToBounds = true
        label.font = .systemFont(ofSize: 12); label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        clear.bezelStyle = .regularSquare; clear.isBordered = false; clear.contentTintColor = .quietText
        clear.target = self; clear.action = #selector(clearPressed(_:))
        for v in [image, label, clear] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 22),
            image.leadingAnchor.constraint(equalTo: leadingAnchor), image.centerYAnchor.constraint(equalTo: centerYAnchor),
            image.widthAnchor.constraint(equalToConstant: 22), image.heightAnchor.constraint(equalToConstant: 22),
            label.leadingAnchor.constraint(equalTo: image.trailingAnchor, constant: 6), label.centerYAnchor.constraint(equalTo: centerYAnchor),
            clear.leadingAnchor.constraint(greaterThanOrEqualTo: label.trailingAnchor, constant: 4),
            clear.trailingAnchor.constraint(equalTo: trailingAnchor), clear.centerYAnchor.constraint(equalTo: centerYAnchor),
            clear.widthAnchor.constraint(equalToConstant: 18), clear.heightAnchor.constraint(equalToConstant: 18),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    func set(_ v: (NSImage?, String)?) {
        isHidden = v == nil
        image.image = v?.0; label.stringValue = v?.1 ?? ""
    }
    @objc private func clearPressed(_ s: Any?) { onClear?() }
}

/// The lens panel docked to the circle (Unreason's lensChooseFrame / lensFramePath): one outline runs round the circle
/// and the panel together, joined by concave fillets where the panel's edges cross the circle, and the panel takes the
/// side the stage has room for. Coordinates are y-down (top-left origin) within the stage; `Ro` is the circle the
/// outline follows.
enum LensFrame {
    static let gap: CGFloat = 6, pad: CGFloat = 10, fillet: CGFloat = 6, corner: CGFloat = 8

    struct Rect: Equatable { var x0, y0, x1, y1: CGFloat }
    struct Tab: Equatable { var kind: String; var rect: Rect; var content: CGPoint }

    /// lensFrameTab: the panel's tab and where its content sits for one layout; nil when it cannot attach that way.
    static func tab(_ kind: String, cx: CGFloat, cy: CGFloat, Ro: CGFloat, w: CGFloat, h: CGFloat) -> Tab? {
        let P = pad, W = w + 2 * P, H = h + 2 * P, g = gap
        func ext(_ top: CGFloat, _ bot: CGFloat) -> CGFloat {
            top <= cy && bot >= cy ? Ro : (max(0, Ro * Ro - min((top - cy) * (top - cy), (bot - cy) * (bot - cy)))).squareRoot()
        }
        func side(_ dir: CGFloat, _ vert: String) -> Tab? {
            let top = vert == "mid" ? cy - H / 2 : vert == "low" ? cy + Ro + g - H : cy - Ro - g
            let bot = top + H
            if vert == "mid" && H / 2 > Ro * 0.8 { return nil }
            let e = ext(top, bot)
            let inner: CGFloat = vert == "mid" ? (Ro * Ro - (H / 2) * (H / 2)).squareRoot() - 10
                : ((vert == "low" ? top : bot) - cy) * (vert == "low" ? 1 : -1) > 0 ? e * 0.5 : 0
            let near = cx + dir * inner, far = cx + dir * (e + g + W)
            return Tab(kind: "", rect: Rect(x0: min(near, far), y0: top, x1: max(near, far), y1: bot),
                       content: CGPoint(x: dir > 0 ? cx + e + g + P : cx - e - g - W + P, y: top + P))
        }
        func cap(_ dir: CGFloat) -> Tab {
            let x0 = cx - W / 2, x1 = cx + W / 2
            let half = W / 2 < Ro * 0.9 ? (Ro * Ro - (W / 2) * (W / 2)).squareRoot() - 10 : Ro * 0.5
            if dir > 0 { return Tab(kind: "", rect: Rect(x0: x0, y0: cy + half, x1: x1, y1: cy + Ro + g + H), content: CGPoint(x: x0 + P, y: cy + Ro + g + P)) }
            return Tab(kind: "", rect: Rect(x0: x0, y0: cy - Ro - g - H, x1: x1, y1: cy - half), content: CGPoint(x: x0 + P, y: cy - Ro - g - H + P))
        }
        let ab = kind.split(separator: "-").map(String.init)
        var t: Tab?
        if ab[0] == "bottom" { t = cap(1) } else if ab[0] == "top" { t = cap(-1) } else { t = side(ab[0] == "right" ? 1 : -1, ab.count > 1 ? ab[1] : "mid") }
        t?.kind = kind
        return t
    }

    /// lensChooseFrame: the first layout that fits the area whole, in order — the side with more room level with the
    /// center (low or high near the top or bottom third), the other side, then below or above; else the one that spills
    /// least, slid back inside.
    static func choose(cx: CGFloat, cy: CGFloat, Ro: CGFloat, w: CGFloat, h: CGFloat, area: Rect) -> Tab {
        func fits(_ t: Tab?) -> Bool {
            guard let t else { return false }
            return t.rect.x0 >= area.x0 + 4 && t.rect.x1 <= area.x1 - 4 && t.rect.y0 >= area.y0 + 4 && t.rect.y1 <= area.y1 - 4
        }
        let sideFirst = cx - area.x0 > area.x1 - cx ? ["left", "right"] : ["right", "left"]
        let third = (cy - area.y0) / max(1, area.y1 - area.y0)
        let verts = third < 0.34 ? ["low", "mid", "high"] : third > 0.66 ? ["high", "mid", "low"] : ["mid", "low", "high"]
        var order: [String] = []
        for sd in sideFirst { for v in verts { order.append("\(sd)-\(v)") } }
        order += third < 0.5 ? ["bottom", "top"] : ["top", "bottom"]
        for k in order { if let t = tab(k, cx: cx, cy: cy, Ro: Ro, w: w, h: h), fits(t) { return t } }
        func spill(_ t: Tab) -> CGFloat {
            max(0, area.x0 + 4 - t.rect.x0) + max(0, t.rect.x1 - (area.x1 - 4)) + max(0, area.y0 + 4 - t.rect.y0) + max(0, t.rect.y1 - (area.y1 - 4))
        }
        var best: Tab?
        for k in order { if let t = tab(k, cx: cx, cy: cy, Ro: Ro, w: w, h: h), best == nil || spill(t) < spill(best!) { best = t } }
        var t = best!
        let dx = max(0, area.x0 + 4 - t.rect.x0) - max(0, t.rect.x1 - (area.x1 - 4))
        let dy = max(0, area.y0 + 4 - t.rect.y0) - max(0, t.rect.y1 - (area.y1 - 4))
        t.rect = Rect(x0: t.rect.x0 + dx, y0: t.rect.y0 + dy, x1: t.rect.x1 + dx, y1: t.rect.y1 + dy)
        t.content = CGPoint(x: t.content.x + dx, y: t.content.y + dy)
        return t
    }

    /// Where the tab's edges cross the circle (edge index, parameter along it, point).
    static func crossings(cx: CGFloat, cy: CGFloat, Ro: CGFloat, rect r: Rect) -> [(i: Int, t: CGFloat, p: CGPoint)] {
        let C = [CGPoint(x: r.x0, y: r.y0), CGPoint(x: r.x1, y: r.y0), CGPoint(x: r.x1, y: r.y1), CGPoint(x: r.x0, y: r.y1)]
        var hits: [(Int, CGFloat, CGPoint)] = []
        for i in 0 ..< 4 {
            let A = C[i], B = C[(i + 1) % 4], d = CGPoint(x: B.x - A.x, y: B.y - A.y), f = CGPoint(x: A.x - cx, y: A.y - cy)
            let qa = d.x * d.x + d.y * d.y, qb = 2 * (f.x * d.x + f.y * d.y), qc = f.x * f.x + f.y * f.y - Ro * Ro
            let disc = qb * qb - 4 * qa * qc
            if disc < 0 || !(qa > 0) { continue }
            for sg: CGFloat in [-1, 1] {
                let t = (-qb + sg * disc.squareRoot()) / (2 * qa)
                if t > 1e-6 && t < 1 - 1e-6 { hits.append((i, t, CGPoint(x: A.x + t * d.x, y: A.y + t * d.y))) }
            }
        }
        return hits
    }

    /// lensFramePath: the circle and the tab as one outline, a concave fillet at each of the two crossings; nil when the
    /// tab's edges do not cross the circle twice.
    static func path(cx: CGFloat, cy: CGFloat, Ro: CGFloat, rect r: Rect) -> CGPath? {
        var hits = crossings(cx: cx, cy: cy, Ro: Ro, rect: r)
        guard hits.count == 2 else { return nil }
        let C = [CGPoint(x: r.x0, y: r.y0), CGPoint(x: r.x1, y: r.y0), CGPoint(x: r.x1, y: r.y1), CGPoint(x: r.x0, y: r.y1)]
        let N = [CGPoint(x: 0, y: -1), CGPoint(x: 1, y: 0), CGPoint(x: 0, y: 1), CGPoint(x: -1, y: 0)]
        func inside(_ q: CGPoint) -> Bool { (q.x - cx) * (q.x - cx) + (q.y - cy) * (q.y - cy) < Ro * Ro }
        func perim(_ s: CGFloat) -> CGPoint {
            let i = Int(s.rounded(.down)) % 4, t = s - s.rounded(.down), A = C[i], B = C[(i + 1) % 4]
            return CGPoint(x: A.x + t * (B.x - A.x), y: A.y + t * (B.y - A.y))
        }
        hits.sort { CGFloat($0.i) + $0.t < CGFloat($1.i) + $1.t }
        var S = hits[0], E = hits[1]
        func span(_ a: (i: Int, t: CGFloat, p: CGPoint), _ b: (i: Int, t: CGFloat, p: CGPoint)) -> (CGFloat, CGFloat) {
            var e = CGFloat(b.i) + b.t; let s0 = CGFloat(a.i) + a.t
            if e <= s0 { e += 4 }
            return (s0, e)
        }
        var (s0, s1) = span(S, E)
        if inside(perim((s0 + s1) / 2)) { swap(&S, &E); (s0, s1) = span(S, E) }
        let f = fillet
        func fil(_ h: (i: Int, t: CGFloat, p: CGPoint)) -> (F: CGPoint, onCircle: CGPoint, onLine: CGPoint)? {
            let n = N[h.i], lineD = n.x * h.p.x + n.y * h.p.y + f
            let t = CGPoint(x: -n.y, y: n.x), base = CGPoint(x: n.x * lineD, y: n.y * lineD)
            let oc = CGPoint(x: base.x - cx, y: base.y - cy), bq = oc.x * t.x + oc.y * t.y, cq = oc.x * oc.x + oc.y * oc.y - (Ro + f) * (Ro + f)
            let dq = bq * bq - cq
            if dq < 0 { return nil }
            let cands = [-1.0, 1.0].map { sg -> CGPoint in let k = -bq + CGFloat(sg) * dq.squareRoot(); return CGPoint(x: base.x + k * t.x, y: base.y + k * t.y) }
            let F = cands.min { hypot($0.x - h.p.x, $0.y - h.p.y) < hypot($1.x - h.p.x, $1.y - h.p.y) }!
            return (F, CGPoint(x: cx + (F.x - cx) * Ro / (Ro + f), y: cy + (F.y - cy) * Ro / (Ro + f)), CGPoint(x: F.x - n.x * f, y: F.y - n.y * f))
        }
        guard let fs = fil(S), let fe = fil(E) else { return nil }
        let p = CGMutablePath()
        p.move(to: fs.onLine)
        let rc = corner
        var k = Int(s0.rounded(.down)) + 1
        while CGFloat(k) < s1 {
            let i = k % 4, Q = C[i], prev = C[(i + 3) % 4], next = C[(i + 1) % 4]
            let din = CGPoint(x: (Q.x - prev.x).sign == .minus ? -1 : (Q.x == prev.x ? 0 : 1), y: (Q.y - prev.y).sign == .minus ? -1 : (Q.y == prev.y ? 0 : 1))
            let dout = CGPoint(x: (next.x - Q.x).sign == .minus ? -1 : (next.x == Q.x ? 0 : 1), y: (next.y - Q.y).sign == .minus ? -1 : (next.y == Q.y ? 0 : 1))
            p.addLine(to: CGPoint(x: Q.x - din.x * rc, y: Q.y - din.y * rc))
            p.addQuadCurve(to: CGPoint(x: Q.x + dout.x * rc, y: Q.y + dout.y * rc), control: Q)
            k += 1
        }
        p.addLine(to: fe.onLine)
        arc(p, center: fe.F, radius: f, from: fe.onLine, to: fe.onCircle, shortest: true)
        // round the circle the way that stays outside the tab
        let a0 = atan2(fe.onCircle.y - cy, fe.onCircle.x - cx), a1 = atan2(fs.onCircle.y - cy, fs.onCircle.x - cx)
        var cw = a1 - a0
        while cw <= 0 { cw += 2 * .pi }
        let mid = a0 + cw / 2, mq = CGPoint(x: cx + Ro * cos(mid), y: cy + Ro * sin(mid))
        let inRect = mq.x > r.x0 && mq.x < r.x1 && mq.y > r.y0 && mq.y < r.y1
        p.addArc(center: CGPoint(x: cx, y: cy), radius: Ro, startAngle: a0, endAngle: inRect ? a1 - 2 * .pi : a1, clockwise: inRect)
        arc(p, center: fs.F, radius: f, from: fs.onCircle, to: fs.onLine, shortest: true)
        p.closeSubpath()
        return p
    }

    /// The tab and its joined outline. A tab corner that lands on the circle leaves one crossing: the rect grown by 3 px
    /// at its top or bottom edge, under the glass, gives two. Nil when no variant joins.
    static func joined(cx: CGFloat, cy: CGFloat, Ro: CGFloat, rect r: Rect) -> (rect: Rect, path: CGPath)? {
        let grows: [(CGFloat, CGFloat)] = Document.mutated("lensCornerUnjoined") ? [(0, 0)] : [(0, 0), (-3, 0), (0, 3), (-3, 3)]
        for (a, b) in grows {
            let q = Rect(x0: r.x0, y0: r.y0 + a, x1: r.x1, y1: r.y1 + b)
            if let p = path(cx: cx, cy: cy, Ro: Ro, rect: q) { return (q, p) }
        }
        return nil
    }

    /// The short arc of a circle from one point on it to another.
    private static func arc(_ p: CGMutablePath, center c: CGPoint, radius r: CGFloat, from a: CGPoint, to b: CGPoint, shortest: Bool) {
        let s = atan2(a.y - c.y, a.x - c.x), e = atan2(b.y - c.y, b.x - c.x)
        var d = e - s
        while d > .pi { d -= 2 * .pi }
        while d < -.pi { d += 2 * .pi }
        p.addArc(center: c, radius: r, startAngle: s, endAngle: s + d, clockwise: d < 0)
    }
}

/// The glass behind the lens panel and around the lens, cut to the joined outline (the circle itself left clear so the
/// lens shows through), and the outline drawn over its edge.
@MainActor
final class LensFrameView: NSView {
    let fill: NSView
    let backdrop: NSView
    private let maskLayer = CAShapeLayer()
    private let line = CAShapeLayer()
    /// The outline as last laid out (y-down stage coordinates), and whether it joined the circle.
    private(set) var joined = false
    private(set) var tab: LensFrame.Tab?

    override init(frame: NSRect) {
        fill = FlippedView(frame: .zero)
        backdrop = GlassBackground.make(.panel)
        super.init(frame: frame)
        wantsLayer = true
        fill.wantsLayer = true
        fill.autoresizingMask = [.width, .height]
        addSubview(fill)
        GlassBackground.install(backdrop, in: fill)
        maskLayer.fillRule = .evenOdd
        fill.layer?.mask = maskLayer
        line.fillColor = nil; line.lineWidth = 1
        layer?.addSublayer(line)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ p: NSPoint) -> NSView? { nil }
    override var isFlipped: Bool { true }

    /// The outline for the circle (cx, cy, Ro) and `t`, in this view's coordinates (its frame's origin at the stage's
    /// top-left offset `o`).
    func show(cx: CGFloat, cy: CGFloat, Ro: CGFloat, tab t: LensFrame.Tab, origin o: CGPoint) {
        tab = t
        var tr = CGAffineTransform(translationX: -o.x, y: -o.y)
        let circle = CGPath(ellipseIn: CGRect(x: cx - Ro, y: cy - Ro, width: 2 * Ro, height: 2 * Ro), transform: &tr)
        let r = t.rect
        let box = CGPath(roundedRect: CGRect(x: r.x0, y: r.y0, width: r.x1 - r.x0, height: r.y1 - r.y0), cornerWidth: LensFrame.corner,
                         cornerHeight: LensFrame.corner, transform: &tr)
        if let d = LensFrame.path(cx: cx, cy: cy, Ro: Ro, rect: r), let dd = d.copy(using: &tr) {
            joined = true
            let m = CGMutablePath(); m.addPath(dd); m.addPath(circle)
            maskLayer.path = m
            line.path = dd
        } else {
            joined = false
            maskLayer.path = box
            let m = CGMutablePath(); m.addPath(box); m.addPath(circle)
            line.path = m
        }
        fill.frame = bounds
        maskLayer.frame = fill.bounds
        effectiveAppearance.performAsCurrentDrawingAppearance { line.strokeColor = NSColor.separatorColor.cgColor }
    }
}
