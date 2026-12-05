import AppKit
import MetalKit
import RendreGPU
import RendreScene
import RendreShared

/// The decoded AfterImage of a PNG on the GPU, in the present pass's layouts: accum (the base, w 1), idBuf (from the
/// mask: 0 background, 1 the floor, else an object), accumLights (one w·h layer per light), lightMix. The present pass
/// is the still's own (StillPipelines.present, rgba32Float), so an unedited mix gives back the still's picture.
final class AfterImageScene: @unchecked Sendable {
    let W: Int, H: Int, n: Int
    let payload: AfterImage.Payload
    let accum: MTLBuffer, ids: MTLBuffer, layers: MTLBuffer, mix: MTLBuffer
    let target: MTLTexture
    private var uni = [UInt32](repeating: 0, count: 328)
    /// The grade the still was saved with (meta.style), applied again on every remix.
    private(set) var style = ImageStyle()
    /// The environment layer split out (rtOpenAfterimageRetouch): base without it, and its delta (rgb per pixel).
    private var trueBase: [Float]?, envDelta: [Float]?
    var lights: [(color: [Double], intensity: Double, on: Bool)]
    var env: (on: Bool, intensity: Double)?

    struct Failure: Error, CustomStringConvertible { let description: String }

    /// `blankIds`: every id 0, as r396's retouch had it (a red run's fault).
    init(_ p: AfterImage.Payload, device dev: MTLDevice, blankIds: Bool = false) throws {
        payload = p; W = p.w; H = p.h; n = max(0, min(p.n, LightRig.kernelMax))
        let side = 1 ... AfterImage.maxSide
        guard side.contains(W), side.contains(H) else { throw Failure(description: "the image is \(W) × \(H)") }
        let np = W * H
        guard let base = RawPNG.decode(p.base), base.w == W, base.h == H else { throw Failure(description: "the base image did not decode") }
        // the real memory limit: the layers, the base, the ids and the picture must sit in the GPU's working set
        let need = np * (16 * (max(n, 1) + 1) + 4 + 16) + (p.env != nil ? np * 24 : 0)
        guard need <= Int(dev.recommendedMaxWorkingSetSize) else {
            throw Failure(description: String(format: "Remixing %d × %d with %d lights needs %.1f GB; this Mac’s GPU holds %.1f GB.", W, H, n,
                                              Double(need) / 1e9, Double(dev.recommendedMaxWorkingSetSize) / 1e9))
        }
        func buf(_ len: Int) throws -> MTLBuffer {
            guard let b = dev.makeBuffer(length: max(len, 16), options: .storageModeShared) else { throw Failure(description: "\(len) B did not fit on the GPU") }
            return b
        }
        accum = try buf(np * 16); ids = try buf(np * 4); layers = try buf(np * 16 * max(n, 1)); mix = try buf(max(n, 1) * 16)
        let bc = p.baseC
        if let e = p.env, let d = RawPNG.decode(e), d.w == W, d.h == H {
            let ec = p.envQCeil
            var delta = [Float](repeating: 0, count: np * 3), tb = [Float](repeating: 0, count: np * 3)
            for i in 0 ..< np * 3 { delta[i] = AfterImage.deq(d.rgba[(i / 3) * 4 + i % 3], ec); tb[i] = AfterImage.deq(base.rgba[(i / 3) * 4 + i % 3], bc) - delta[i] }
            envDelta = delta; trueBase = tb
            let eo = p.meta["env"] as? [String: Any]
            env = (on: eo?["on"] as? Bool ?? true, intensity: eo?["intensity"] as? Double ?? 1)
        }
        let id = ids.contents().assumingMemoryBound(to: UInt32.self)
        if let m = p.mask.flatMap(RawPNG.decode), m.w == W, m.h == H, !blankIds {
            for i in 0 ..< np { let v = m.rgba[i * 4]; id[i] = v < 64 ? 0 : (v < 192 ? 1 : 0xffff_fff0) }
        } else { for i in 0 ..< np { id[i] = blankIds ? 0 : 0xffff_fff0 } }
        let L = layers.contents().assumingMemoryBound(to: Float.self)
        if p.version < 2 {
            for g in 0 ..< p.lights.count {
                guard let d = RawPNG.decode(p.lights[g]), d.w == W, d.h == H else { continue }
                for k in 0 ..< 4 where g * 4 + k < n {
                    let li = g * 4 + k, c = p.ceil(light: li)
                    for i in 0 ..< np { let v = AfterImage.deq(d.rgba[i * 4 + k], c); let o = (li * np + i) * 4; L[o] = v; L[o + 1] = v; L[o + 2] = v; L[o + 3] = 1 }
                }
            }
        } else {
            for li in 0 ..< min(n, p.lights.count) {
                guard let d = RawPNG.decode(p.lights[li]), d.w == W, d.h == H else { throw Failure(description: "light \(li + 1)'s layer did not decode") }
                let c = p.ceil(light: li)
                for i in 0 ..< np {
                    let o = (li * np + i) * 4
                    L[o] = AfterImage.deq(d.rgba[i * 4], c); L[o + 1] = AfterImage.deq(d.rgba[i * 4 + 1], c); L[o + 2] = AfterImage.deq(d.rgba[i * 4 + 2], c); L[o + 3] = 1
                }
            }
        }
        lights = (0 ..< n).map { i in
            let r = i < p.lightRecords.count ? p.lightRecords[i] : [:]
            return (color: (r["color"] as? [Double]).flatMap { $0.count >= 3 ? $0 : nil } ?? [1, 1, 1], intensity: r["intensity"] as? Double ?? 0, on: r["on"] as? Bool ?? true)
        }
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: StillPipelines.format, width: W, height: H, mipmapped: false)
        td.usage = [.renderTarget, .shaderRead]; td.storageMode = GPUStorage.textureMode(dev)
        guard let t = dev.makeTexture(descriptor: td) else { throw Failure(description: "a \(W) × \(H) image did not fit on the GPU") }
        target = t
        func f(_ i: Int, _ v: Double) { uni[i] = Float(v).bitPattern }
        uni[16] = UInt32(W); uni[17] = UInt32(H); uni[27] = UInt32(bitPattern: -1)
        f(29, p.meta["exposure"] as? Double ?? 1)
        let bl = p.meta["bloom"] as? [String: Any], ca = p.meta["ca"] as? [String: Any]
        f(38, bl?["intensity"] as? Double ?? 0); f(39, bl?["spread"] as? Double ?? 0); f(40, bl?["threshold"] as? Double ?? 1)
        f(41, ca?["amount"] as? Double ?? 0); f(42, ca?["falloff"] as? Double ?? 2)
        f(43, Double(n))
        let bg = p.meta["bg"] as? [Double] ?? [1, 1, 1]
        f(24, bg.count > 0 ? bg[0] : 1); f(25, bg.count > 1 ? bg[1] : 1); f(26, bg.count > 2 ? bg[2] : 1)
        uni[32] = 0
        f(176, p.meta["whiteFloor"] as? Bool == true ? 1 : 0)
        style = ImageStyle(meta: p.meta["style"])
        f(46, Double(H))   // u.cutPos: the frame height StillPipelines.bandPresent reads
        if trueBase == nil {
            let a = accum.contents().assumingMemoryBound(to: Float.self)
            for i in 0 ..< np { for c in 0 ..< 3 { a[i * 4 + c] = AfterImage.deq(base.rgba[i * 4 + c], bc) }; a[i * 4 + 3] = 1 }
        } else { writeAccum() }
        writeMix()
    }

    /// rtOpenAfterimageRetouch's accum with the environment layer: base without it + the layer × its intensity (0 off).
    func writeAccum() {
        guard let tb = trueBase, let d = envDelta else { return }
        let a = accum.contents().assumingMemoryBound(to: Float.self), np = W * H
        let k = Float(env.map { $0.on ? $0.intensity : 0 } ?? 1)
        for i in 0 ..< np { for c in 0 ..< 3 { a[i * 4 + c] = tb[i * 3 + c] + k * d[i * 3 + c] }; a[i * 4 + 3] = 1 }
    }

    /// _rtAiUploadMix: color × intensity × RT_LIGHT_SCALE, 0 when off.
    func writeMix() {
        let m = mix.contents().assumingMemoryBound(to: Float.self)
        for (i, l) in lights.enumerated() {
            let k = l.on ? l.intensity * LightRig.lightScale : 0
            m[i * 4] = Float(l.color[0] * k); m[i * 4 + 1] = Float(l.color[1] * k); m[i * 4 + 2] = Float(l.color[2] * k); m[i * 4 + 3] = 0
        }
    }

    var mixFloats: [Float] { Array(UnsafeBufferPointer(start: mix.contents().assumingMemoryBound(to: Float.self), count: max(n, 1) * 4)) }

    /// The present pass into `target`.
    func present(_ k: Kernels, queue q: MTLCommandQueue) throws {
        let sp = try k.still()
        guard let cb = q.makeCommandBuffer() else { throw Failure(description: "no command buffer") }
        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = target; rp.colorAttachments[0].loadAction = .dontCare; rp.colorAttachments[0].storeAction = .store
        guard let enc = cb.makeRenderCommandEncoder(descriptor: rp) else { throw Failure(description: "no encoder") }
        enc.setRenderPipelineState(sp.present)
        uni.withUnsafeBytes { enc.setFragmentBytes($0.baseAddress!, length: 1312, index: 0) }
        enc.setFragmentBuffer(accum, offset: 0, index: 1); enc.setFragmentBuffer(ids, offset: 0, index: 2)
        enc.setFragmentBuffer(layers, offset: 0, index: 3); enc.setFragmentBuffer(mix, offset: 0, index: 4)
        var st = style.block(fullH: H)
        enc.setFragmentBytes(&st, length: 32, index: 5)
        var sizes: [UInt32] = [UInt32(clamping: accum.length), UInt32(clamping: ids.length), UInt32(clamping: layers.length), UInt32(clamping: mix.length)]
        enc.setFragmentBytes(&sizes, length: 16, index: 30)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
        cb.commit(); cb.waitUntilCompleted()
        if let e = cb.error { throw Failure(description: "the present pass failed: \(e.localizedDescription)") }
    }

    /// The presented picture as 8-bit RGBA, rounded as the still writes its PNG.
    func rgba8() -> [UInt8] {
        var f = [Float](repeating: 0, count: W * H * 4)
        try? f.withUnsafeMutableBytes { try GPUStorage.read(target, region: MTLRegionMake2D(0, 0, W, H), into: $0.baseAddress!, bytesPerRow: W * 16) }
        var o = [UInt8](repeating: 255, count: W * H * 4)
        for i in stride(from: 0, to: f.count, by: 4) { for c in 0 ..< 3 { o[i + c] = UInt8(min(max(f[i + c], 0), 1) * 255 + 0.5) } }
        return o
    }
}

/// The retouch window (rtOpenAfterimageRetouch's overlay): the picture, and a panel with only what remixes — the
/// environment layer when the PNG carries one, each light's On, color and Intensity — then ↓ Resave, ⇄ Swap image… and
/// ← Back to Rendre. Opening a PNG that carries AfterImage opens it; nothing of a scene is involved.
@MainActor
final class AfterImageRetouch: NSObject, NSWindowDelegate, MTKViewDelegate {
    nonisolated(unsafe) static var open: [AfterImageRetouch] = []
    /// A script run's answers to Resave's and Swap's panels.
    nonisolated(unsafe) static var scriptResaveURL: URL?
    nonisolated(unsafe) static var scriptSwapURL: URL?

    let window: NSWindow
    private(set) var scene: AfterImageScene
    private(set) var url: URL
    private let view: MTKView
    private let panel = NSStackView()
    private let k: Kernels
    private(set) var rows: [(on: NSButton, color: NSColorWell, intensity: SliderRow)] = []
    private(set) var envRow: (on: NSButton, intensity: SliderRow)?
    private(set) var resaveButton: NSButton!
    private(set) var swapButton: NSButton!
    private(set) var backButton: NSButton!
    private(set) var presents = 0
    private var colorTimer: Timer?
    private let note = NSTextField(labelWithString: "")
    /// The last Resave's file.
    private(set) var lastResave: URL?

    static func isAfterImage(_ url: URL) -> Bool {
        guard url.pathExtension.lowercased() == "png", let d = try? Data(contentsOf: url, options: .alwaysMapped) else { return false }
        return PNGText.read(d, "rendre-afterimage") != nil
    }

    /// Opens `url` in a retouch window; false (with the reason shown) when it carries no AfterImage.
    @discardableResult
    static func open(_ url: URL, from parent: NSWindow? = nil) -> Bool {
        do {
            let r = try AfterImageRetouch(url: url)
            open.append(r)
            r.window.makeKeyAndOrderFront(nil)
            return true
        } catch {
            let a = NSAlert()
            a.messageText = "\(url.lastPathComponent) can’t be remixed."
            a.informativeText = "\(error)"
            if let w = parent { a.beginSheetModal(for: w) } else if TestScript.path == nil { a.runModal() }
            return false
        }
    }

    static func load(_ url: URL, device: MTLDevice) throws -> AfterImageScene {
        let d = try Data(contentsOf: url)
        guard let p = AfterImage.read(d) else { throw AfterImageScene.Failure(description: "This image doesn’t carry AfterImage light data.") }
        return try AfterImageScene(p, device: device, blankIds: Document.mutated("aiBlankIds"))
    }

    init(url: URL) throws {
        k = try Kernels.shared()
        scene = try Self.load(url, device: k.ctx.device)
        self.url = url
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 700), styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        window.isRestorable = TestScript.path == nil
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        view = MTKView(frame: .zero, device: k.ctx.device)
        super.init()
        window.title = "AfterImage — \(url.lastPathComponent)"
        window.delegate = self
        view.colorPixelFormat = Kernels.format
        view.clearColor = MTLClearColor(red: 11 / 255, green: 10 / 255, blue: 13 / 255, alpha: 1)
        view.enableSetNeedsDisplay = true; view.isPaused = true
        view.delegate = self
        view.translatesAutoresizingMaskIntoConstraints = false
        let side = NSVisualEffectView()
        side.material = .sidebar; side.blendingMode = .behindWindow
        side.translatesAutoresizingMaskIntoConstraints = false
        let scroll = NSScrollView()
        scroll.drawsBackground = false; scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
        let doc = FlippedView()
        panel.orientation = .vertical; panel.alignment = .leading; panel.spacing = 8
        panel.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(panel)
        scroll.documentView = doc
        resaveButton = NSButton(title: "↓ Resave", target: self, action: #selector(resave(_:)))
        swapButton = NSButton(title: "⇄ Swap image…", target: self, action: #selector(swap(_:)))
        backButton = NSButton(title: "← Back to Rendre", target: self, action: #selector(back(_:)))
        tip(resaveButton, "Save this mix; the file stays remixable")
        tip(swapButton, "Open another AfterImage PNG here")
        tip(backButton, "Close the retouch")
        let buttons = NSStackView(views: [resaveButton, swapButton, backButton])
        buttons.orientation = .vertical; buttons.alignment = .leading; buttons.spacing = 6
        for b in [resaveButton!, swapButton!, backButton!] { b.bezelStyle = .rounded; b.controlSize = .regular }
        buttons.translatesAutoresizingMaskIntoConstraints = false
        note.font = .systemFont(ofSize: 11); note.textColor = .secondaryLabelColor
        note.translatesAutoresizingMaskIntoConstraints = false
        let root = NSView()
        for v in [view, side] as [NSView] { root.addSubview(v) }
        for v in [scroll, buttons, note] as [NSView] { side.addSubview(v) }
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: root.leadingAnchor), view.topAnchor.constraint(equalTo: root.topAnchor),
            view.bottomAnchor.constraint(equalTo: root.bottomAnchor), view.trailingAnchor.constraint(equalTo: side.leadingAnchor),
            side.trailingAnchor.constraint(equalTo: root.trailingAnchor), side.topAnchor.constraint(equalTo: root.topAnchor),
            side.bottomAnchor.constraint(equalTo: root.bottomAnchor), side.widthAnchor.constraint(equalToConstant: 280),
            scroll.leadingAnchor.constraint(equalTo: side.leadingAnchor, constant: 14), scroll.trailingAnchor.constraint(equalTo: side.trailingAnchor, constant: -8),
            scroll.topAnchor.constraint(equalTo: side.topAnchor, constant: 14), scroll.bottomAnchor.constraint(equalTo: note.topAnchor, constant: -8),
            note.leadingAnchor.constraint(equalTo: side.leadingAnchor, constant: 14), note.trailingAnchor.constraint(equalTo: side.trailingAnchor, constant: -12),
            note.bottomAnchor.constraint(equalTo: buttons.topAnchor, constant: -10),
            buttons.leadingAnchor.constraint(equalTo: side.leadingAnchor, constant: 14), buttons.bottomAnchor.constraint(equalTo: side.bottomAnchor, constant: -16),
            panel.leadingAnchor.constraint(equalTo: doc.leadingAnchor), panel.topAnchor.constraint(equalTo: doc.topAnchor),
            panel.widthAnchor.constraint(equalTo: scroll.widthAnchor, constant: -18),   // clear of the overlay scroller
        ])
        window.contentView = root
        window.center()
        buildPanel()
        try redraw()
    }

    private func buildPanel() {
        for v in panel.arrangedSubviews { panel.removeArrangedSubview(v); v.removeFromSuperview() }
        rows = []; envRow = nil
        let title = NSTextField(labelWithString: "AfterImage")
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        panel.addArrangedSubview(title)
        func full(_ v: NSView) { panel.addArrangedSubview(v); v.widthAnchor.constraint(equalTo: panel.widthAnchor).isActive = true }
        if scene.n == 0 && scene.env == nil {
            let t = NSTextField(labelWithString: "Nothing to remix in this render."); t.textColor = .tertiaryLabelColor; full(t)
        }
        if let e = scene.env {
            let on = toggle(e.on, tip: "Turn the environment on or off, instantly", #selector(envOn(_:)))
            let name = NSTextField(labelWithString: "Environment"); name.textColor = .secondaryLabelColor
            full(NSStackView(views: [on, name, NSView()]))
            let s = SliderRow(title: "Intensity", unit: "", lo: 0, hi: 5, k: 100, digits: 2, tip: "Environment intensity; 1 is as rendered")
            s.show(e.intensity)
            s.onChange = { [weak self] v, _ in self?.scene.env?.intensity = v; self?.envChanged() }
            full(s)
            envRow = (on, s)
        }
        for (i, l) in scene.lights.enumerated() {
            let on = toggle(l.on, tip: "Turn this light on or off, instantly", #selector(lightOn(_:)))
            on.tag = i
            let name = NSTextField(labelWithString: "Light \(i + 1)"); name.textColor = .secondaryLabelColor
            let cw = NSColorWell(style: .minimal)
            cw.color = NSColor(srgbRed: l.color[0], green: l.color[1], blue: l.color[2], alpha: 1)
            cw.tag = i; cw.target = self; cw.action = #selector(colorChanged(_:))
            cw.translatesAutoresizingMaskIntoConstraints = false
            cw.widthAnchor.constraint(equalToConstant: 34).isActive = true; cw.heightAnchor.constraint(equalToConstant: 20).isActive = true
            tip(cw, "This light's color, instantly")
            full(NSStackView(views: [on, name, NSView(), cw]))
            let s = SliderRow(title: "Intensity", unit: "", lo: 0, hi: 5, k: 100, digits: 2, tip: "This light's brightness, instantly")
            s.show(l.intensity)
            s.onChange = { [weak self] v, _ in self?.setIntensity(i, v) }
            full(s)
            let sep = NSBox(); sep.boxType = .separator; full(sep)
            rows.append((on, cw, s))
        }
        note.stringValue = "\(scene.W) × \(scene.H) · \(scene.n) light\(scene.n == 1 ? "" : "s")\(scene.env != nil ? " · environment" : "")"
        panel.layoutSubtreeIfNeeded()
        panel.superview?.frame = NSRect(x: 0, y: 0, width: 260, height: panel.fittingSize.height)
    }

    private func toggle(_ on: Bool, tip t: String, _ action: Selector) -> NSButton {
        let b = NSButton(title: on ? "On" : "Off", target: self, action: action)
        b.setButtonType(.pushOnPushOff); b.bezelStyle = .rounded; b.controlSize = .small
        b.state = on ? .on : .off
        tip(b, t)
        return b
    }

    /// A slider for light `i` moved: the mix only. A script's fault (aiWrongLight) moves the next light instead.
    func setIntensity(_ i: Int, _ v: Double) {
        let j = Document.mutated("aiWrongLight") ? (i + 1) % max(scene.n, 1) : i
        scene.lights[j].intensity = v
        remixed()
    }

    @objc private func lightOn(_ b: NSButton) {
        let i = b.tag
        scene.lights[i].on.toggle()
        b.title = scene.lights[i].on ? "On" : "Off"; b.state = scene.lights[i].on ? .on : .off
        remixed()
    }

    @objc private func colorChanged(_ w: NSColorWell) {
        guard let c = w.color.usingColorSpace(.sRGB) else { return }
        scene.lights[w.tag].color = [Double(c.redComponent), Double(c.greenComponent), Double(c.blueComponent)]
        remixed()
    }

    @objc private func envOn(_ b: NSButton) {
        scene.env?.on.toggle()
        b.title = scene.env?.on == true ? "On" : "Off"; b.state = scene.env?.on == true ? .on : .off
        envChanged()
    }

    private func envChanged() { scene.writeAccum(); try? redraw() }
    private func remixed() { scene.writeMix(); try? redraw() }

    func redraw() throws {
        try scene.present(k, queue: k.ctx.queue)
        presents += 1
        view.needsDisplay = true
    }

    // MARK: actions

    @objc func resave(_ sender: Any?) {
        func write(_ u: URL) {
            do { try resave(to: u); lastResave = u; note.stringValue = "Saved \(u.lastPathComponent) — still remixable, open it any time." }
            catch { NSAlert(error: error).beginSheetModal(for: window) }
        }
        if let u = Self.scriptResaveURL { write(u); return }
        let p = NSSavePanel()
        p.allowedContentTypes = [.png]
        p.nameFieldStringValue = url.deletingPathExtension().lastPathComponent + "-remix.png"
        p.beginSheetModal(for: window) { r in MainActor.assumeIsolated { if r == .OK, let u = p.url { write(u) } } }
    }

    /// The picture as the still writes it, then the source's layers carried forward with this mix in the meta.
    func resave(to u: URL) throws {
        try scene.present(k, queue: k.ctx.queue)
        let px = scene.rgba8()
        guard let prov = CGDataProvider(data: Data(px) as CFData),
              let img = CGImage(width: scene.W, height: scene.H, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: scene.W * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                provider: prov, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else { throw AfterImageScene.Failure(description: "the image") }
        let out = NSMutableData()
        guard let dst = CGImageDestinationCreateWithData(out, "public.png" as CFString, 1, nil) else { throw AfterImageScene.Failure(description: "no PNG writer") }
        CGImageDestinationAddImage(dst, img, nil)
        guard CGImageDestinationFinalize(dst) else { throw AfterImageScene.Failure(description: "the PNG did not encode") }
        let png = try AfterImage.carryForward(out as Data, source: scene.payload, lights: scene.lights, env: scene.env)
        try png.write(to: u, options: .atomic)
    }

    @objc func swap(_ sender: Any?) {
        func take(_ u: URL) {
            do {
                scene = try Self.load(u, device: k.ctx.device)
                url = u; window.title = "AfterImage — \(u.lastPathComponent)"
                buildPanel(); try redraw()
            } catch {
                let a = NSAlert(); a.messageText = "\(u.lastPathComponent) can’t be remixed."; a.informativeText = "\(error)"
                if TestScript.path == nil { a.beginSheetModal(for: window) } else { note.stringValue = "\(error)" }
            }
        }
        if let u = Self.scriptSwapURL { take(u); return }
        let p = NSOpenPanel()
        p.allowedContentTypes = [.png]
        p.beginSheetModal(for: window) { r in MainActor.assumeIsolated { if r == .OK, let u = p.url { take(u) } } }
    }

    @objc func back(_ sender: Any?) { window.close() }

    /// File › Save and File › Swap AfterImage… reach the retouch window as its delegate in the responder chain.
    @objc func saveDocument(_ sender: Any?) { resave(sender) }
    @objc func swapAfterImage(_ sender: Any?) { swap(sender) }

    func windowWillClose(_ notification: Notification) {
        Self.open.removeAll { $0 === self }
    }

    // MARK: drawing

    nonisolated func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}
    nonisolated func draw(in view: MTKView) {
        MainActor.assumeIsolated {
            guard let pass = view.currentRenderPassDescriptor, let drawable = view.currentDrawable, let cb = k.ctx.queue.makeCommandBuffer(),
                  let enc = cb.makeRenderCommandEncoder(descriptor: pass) else { return }
            let ds = view.drawableSize, a = Double(scene.W) / Double(scene.H)
            var w = Double(ds.width), h = w / a
            if h > Double(ds.height) { h = Double(ds.height); w = h * a }
            enc.setViewport(MTLViewport(originX: (Double(ds.width) - w) / 2, originY: (Double(ds.height) - h) / 2, width: w, height: h, znear: 0, zfar: 1))
            enc.setRenderPipelineState(k.blit)
            enc.setFragmentTexture(scene.target, index: 0)
            enc.setFragmentSamplerState(k.blitSampler, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            enc.endEncoding()
            cb.present(drawable); cb.commit()
        }
    }

    /// A control by name, for a script's real events: resave, swap, back, envOn, envIntensity, on:<i>, color:<i>, intensity:<i>.
    func control(_ name: String) -> NSView? {
        let parts = name.split(separator: ":").map(String.init)
        let i = parts.count > 1 ? Int(parts[1]) ?? 0 : 0
        switch parts[0] {
        case "resave": return resaveButton
        case "swap": return swapButton
        case "back": return backButton
        case "envOn": return envRow?.on
        case "envIntensity": return envRow?.intensity
        case "on": return i < rows.count ? rows[i].on : nil
        case "color": return i < rows.count ? rows[i].color : nil
        case "intensity": return i < rows.count ? rows[i].intensity : nil
        default: return nil
        }
    }
}
