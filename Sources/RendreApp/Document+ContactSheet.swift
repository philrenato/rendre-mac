import AppKit
import RendreDoc
import RendreScene
import UniformTypeIdentifiers

/// The crit contact sheet (rtContactSheet): the model under six studios (one look, six lights), in six finishes
/// (one studio, six materials on every part), in every saved Look or in every mood at the seed worn, each a 600-wide cell at 192 samples in the stage's shape, composed into
/// one captioned grid PNG, three columns. The scene comes back as it was; Stop keeps the cells already rendered.
extension Document {
    static let contactStudios = ["three-point-high-contrast", "soft-light", "rimlit-three-point", "five-light-studio", "photo-studio-sienna", "underlit-square"]
    static let contactFinishes = ["chrome", "brushed", "rubber", "glass", "lacquer", "marmo"]
    /// A script's answer for the save panel.
    nonisolated(unsafe) static var scriptContactURL: URL?
    /// A script's cell samples (a quick sheet).
    nonisolated(unsafe) static var contactSamples: Int?
    /// A script's cell aspect (width / height) in place of the stage's.
    nonisolated(unsafe) static var contactAspect: Double?

    @objc func contactSheetStudios(_ sender: Any?) { askContactSheet("studios") }
    @objc func contactSheetFinishes(_ sender: Any?) { askContactSheet("finishes") }
    @objc func contactSheetLooks(_ sender: Any?) { askContactSheet("looks") }
    @objc func contactSheetMoods(_ sender: Any?) { askContactSheet("moods") }

    /// Render › Contact Sheet…: one save panel whose chooser picks the sheet (studios, finishes, looks or moods).
    @objc func contactSheet(_ sender: Any?) { askContactSheet(nil) }

    static let contactModes: [(mode: String, title: String)] = [("studios", "Six studios"), ("finishes", "Six finishes"),
                                                                 ("looks", "All looks"), ("moods", "All moods")]
    static let contactModeKey = "contactSheetMode"

    private func askContactSheet(_ fixed: String?) {
        guard viewport?.renderer != nil, !stageBusy else { return }
        if let u = Self.scriptContactURL { Task { await contactSheet(fixed ?? "studios", to: u) }; return }
        guard let w = window else { return }
        let p = NSSavePanel()
        p.allowedContentTypes = [.png]
        let pop = NSPopUpButton()
        pop.autoenablesItems = false
        for c in Self.contactModes {
            pop.addItem(withTitle: c.title)
            pop.lastItem?.isEnabled = c.mode != "looks" || !looks.isEmpty
        }
        let saved = fixed ?? UserDefaults.standard.string(forKey: Self.contactModeKey) ?? "studios"
        var k = Self.contactModes.firstIndex { $0.mode == saved } ?? 0
        if pop.item(at: k)?.isEnabled != true { k = 0 }
        pop.selectItem(at: k)
        tip(pop, "What each cell of the grid shows")
        let name = { "rendre-contact-\(Self.contactModes[max(0, pop.indexOfSelectedItem)].mode).png" }
        p.nameFieldStringValue = name()
        final class Picked: NSObject {
            let act: () -> Void
            init(_ a: @escaping () -> Void) { act = a }
            @objc func picked(_ s: Any?) { act() }
        }
        let picked = Picked { p.nameFieldStringValue = name() }
        pop.target = picked; pop.action = #selector(Picked.picked(_:))
        let label = NSTextField(labelWithString: "Contact sheet")
        let note = NSTextField(labelWithString: "One labeled grid PNG of your model, four ways.")
        note.font = .systemFont(ofSize: 11); note.textColor = .secondaryLabelColor
        let row = NSStackView(views: [label, pop]); row.spacing = 8
        let col = NSStackView(views: [row, note]); col.orientation = .vertical; col.alignment = .leading; col.spacing = 4
        col.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)
        p.accessoryView = col
        p.beginSheetModal(for: w) { [weak self] r in
            MainActor.assumeIsolated {
                _ = picked
                let mode = Self.contactModes[max(0, pop.indexOfSelectedItem)].mode
                guard r == .OK, let u = p.url else { return }
                UserDefaults.standard.set(mode, forKey: Self.contactModeKey)
                Task { await self?.contactSheet(mode, to: u) }
            }
        }
    }

    /// The conditions: studios the library holds, else the first library material per keyword, each once.
    func contactConditions(_ mode: String) -> [(label: String, slug: String?, material: Int?)] {
        if mode == "looks" { return looks.map { ($0.name, nil, nil) } }
        if mode == "moods" { return (moodTable?.moods ?? []).map { ($0.name, nil, nil) } }
        if mode == "studios" {
            return Self.contactStudios.compactMap { s in EnvLibrary.shared.entry(s).map { ($0.name, s, nil) } }
        }
        let mats = Swatches.shared.catalog?.library.materials ?? []
        var seen = Set<Int>(), out: [(String, String?, Int?)] = []
        for kw in Self.contactFinishes {
            if let i = mats.indices.first(where: { !seen.contains($0) && mats[$0].name.lowercased().contains(kw) }) { seen.insert(i); out.append((mats[i].name, nil, i)) }
        }
        return out
    }

    func contactSheet(_ mode: String, to url: URL) async {
        guard let vp = viewport, let r = vp.renderer else { return }
        let conds = contactConditions(mode)
        guard !conds.isEmpty else { vp.flash("No \(mode) available for a contact sheet.", seconds: 4); return }
        contactRunning = true
        defer { contactRunning = false }
        let cw = Self.contactAspect ?? max(1, Double(vp.bounds.width)), ch = Self.contactAspect == nil ? max(1, Double(vp.bounds.height)) : 1
        let CELLW = 600, CELLH = max(2, Int((600 * ch / cw).rounded())), SPP = Self.contactSamples ?? 192
        let origEnv = env, origParts = (0 ..< r.scene.partCount).map(partMaterial), g = r.scene.groundPart
        let origShown = (0 ..< r.scene.partCount).map(isPartVisible), sheetLooks = looks
        let origMood = moodState, sheetMoods = moodTable?.moods ?? [], moodSeed = mood?.seed ?? 1
        // the moods sheet frames the product as Poster does, for the cell's shape, so its colors and finishes read; the
        // camera comes back after
        let origCam = vp.camera, origFit = frameFit
        if mode == "moods", let (c, _) = posterCamera(width: cw, height: ch) { vp.camera = c }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("rendre-contact-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        var cells: [(CGImage, String)] = []
        for (k, c) in conds.enumerated() {
            if let slug = c.slug {
                var s = env; s.slug = slug; s.hdriRecipe = nil
                if let e = EnvLibrary.shared.entry(slug) { s.rot = e.rot; s.intensity = e.intensity }
                setEnv(s)
                let end = Date().addingTimeInterval(60)
                while !environmentSettled && Date() < end { try? await Task.sleep(nanoseconds: 20_000_000) }
            } else if mode == "looks" {
                showLook(sheetLooks[k])
            } else if mode == "moods" {
                if let (plan, index) = moodPlan(sheetMoods[k].id, seed: moodSeed) {
                    var ms = moodStateFor(plan, index: index, pick: .init(id: sheetMoods[k].id, seed: moodSeed))
                    setMoodState(ms)
                    ms.exposure = await moodExposureFit()
                    setMoodState(ms)
                }
                let end = Date().addingTimeInterval(60)
                while !environmentSettled && Date() < end { try? await Task.sleep(nanoseconds: 20_000_000) }
            } else if let mi = c.material {
                for pi in 0 ..< r.scene.partCount where pi != g { applyPart(pi, PartMaterial(libRow: mi, override: nil, sceneRecord: nil, assigned: mi)) }
            }
            var st = stillSettings
            st.width = CELLW; st.height = CELLH; st.samples = SPP; st.denoise = true; st.format = .png8
            st.transparent = false; st.shadowCatcher = false; st.mattes = false
            let cu = tmp.appendingPathComponent("cell\(k).png")
            let res: Result<StillResult, Error> = await withCheckedContinuation { cont in
                startStill(st, to: cu, viewAspect: cw / ch, hudPrefix: "Contact sheet \(k + 1)/\(conds.count) · \(c.label)", announce: false, remember: false) {
                    cont.resume(returning: $0)
                }
            }
            if case .success(let o) = res, o.saved, let src = CGImageSourceCreateWithURL(cu as CFURL, nil), let img = CGImageSourceCreateImageAtIndex(src, 0, nil) {
                cells.append((img, c.label))
            }
            if case .success(let o) = res, o.stopped { break }
            if case .failure = res { break }
        }
        // the scene as it was
        if mode == "moods" {
            setMoodState(origMood)
            vp.camera = origCam; frameFit = origFit
            let end = Date().addingTimeInterval(60)
            while !environmentSettled && Date() < end { try? await Task.sleep(nanoseconds: 20_000_000) }
        } else if mode == "studios" {
            setEnv(origEnv)
            let end = Date().addingTimeInterval(60)
            while !environmentSettled && Date() < end { try? await Task.sleep(nanoseconds: 20_000_000) }
        } else {
            for (pi, pm) in origParts.enumerated() where partMaterial(pi) != pm { applyPart(pi, pm) }
            if mode == "looks" { for (pi, on) in origShown.enumerated() where pi != g { showPart(pi, on) } }
        }
        guard !cells.isEmpty else { vp.flash("The contact sheet produced nothing.", seconds: 4); return }
        do {
            try Self.writeContactSheet(cells, cellW: CELLW, cellH: CELLH, to: url)
            if Prefs.embedRecipe, let rec = stillRecipe() { Self.embedRecipe(rec, spp: SPP, in: url) }
            lastContactSheet = (url, cells.count, conds.count)
            vp.flash("Saved \(url.lastPathComponent): the model in \(cells.count) \(mode), one labeled grid.", seconds: 6)
        } catch { vp.flash("Couldn’t save the contact sheet: \(error.localizedDescription)", seconds: 6) }
    }

    /// The grid: three columns, 10 px gaps on #0b0a0e, each cell over a 34 px #7fb8ff caption in 17 px semibold mono.
    nonisolated static func writeContactSheet(_ cells: [(CGImage, String)], cellW: Int, cellH: Int, to url: URL) throws {
        let cols = min(3, cells.count), rows = (cells.count + cols - 1) / cols, CAPH = 34, PAD = 10
        let GW = cols * cellW + (cols + 1) * PAD, GH = rows * (cellH + CAPH) + (rows + 1) * PAD
        guard let ctx = CGContext(data: nil, width: GW, height: GH, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw StillJob.Failure(description: "no context") }
        func rgb(_ h: UInt32) -> CGColor { CGColor(srgbRed: CGFloat(h >> 16 & 255) / 255, green: CGFloat(h >> 8 & 255) / 255, blue: CGFloat(h & 255) / 255, alpha: 1) }
        ctx.setFillColor(rgb(0x0b0a0e)); ctx.fill(CGRect(x: 0, y: 0, width: GW, height: GH))
        let font = NSFont.monospacedSystemFont(ofSize: 17, weight: .semibold)
        let ns = NSGraphicsContext(cgContext: ctx, flipped: false)
        NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = ns
        for (k, (img, label)) in cells.enumerated() {
            let r = k / cols, c = k % cols
            let x = PAD + c * (cellW + PAD), top = PAD + r * (cellH + CAPH + PAD)
            // CoreGraphics is y-up: a row's top in grid pixels becomes GH − top
            ctx.draw(img, in: CGRect(x: x, y: GH - top - cellH, width: cellW, height: cellH))
            ctx.setFillColor(rgb(0x7fb8ff)); ctx.fill(CGRect(x: x, y: GH - top - cellH - CAPH, width: cellW, height: CAPH))
            let s = NSAttributedString(string: " " + label, attributes: [.font: font, .foregroundColor: NSColor(cgColor: rgb(0x0b0a0e))!])
            s.draw(at: NSPoint(x: x + 8, y: GH - top - cellH - CAPH + (CAPH - Int(s.size().height)) / 2))
        }
        NSGraphicsContext.restoreGraphicsState()
        guard let out = ctx.makeImage() else { throw StillJob.Failure(description: "no image") }
        let tmp = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(getpid()).part")
        guard let d = CGImageDestinationCreateWithURL(tmp as CFURL, UTType.png.identifier as CFString, 1, nil) else { throw StillJob.Failure(description: "can't write") }
        CGImageDestinationAddImage(d, out, nil)
        guard CGImageDestinationFinalize(d) else { throw StillJob.Failure(description: "can't write") }
        try swapIn(tmp, at: url)
    }
}
