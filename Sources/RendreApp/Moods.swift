import AppKit
import RendreDoc
import RendreScene
import RendreShared

/// What a mood writes, as one value: every part's material (the Floor's too) and material link, the environment, the
/// rig, the image style, the background and the mood worn. One undo step swaps two of them.
struct MoodState: Equatable {
    struct Pick: Equatable { var id: String; var seed: Int }
    var parts: [Document.PartMaterial]
    var links: [Int: String]
    var env: EnvironmentState
    var lights: [SceneLight]
    var envBeforeRig: Double?
    var style: ImageStyle
    var bg: [Double]
    var mood: Pick?
    var exposure = 1.0
}

extension Document {
    static let moodSeedMax = 999_999
    static func moodSeed(_ v: Double) -> Int { v.isFinite ? min(moodSeedMax, max(1, Int(v.rounded()))) : 1 }

    var moodTable: MoodTable? {
        if Self.moodCache == nil { Self.moodCache = try? SharedData.moods(in: AppPaths.shared) }
        return Self.moodCache
    }
    nonisolated(unsafe) static var moodCache: MoodTable?

    func wireMoods(_ vp: Viewport) {
        let c = vp.controls, p = c.moods
        c.onMoods = { [weak self, weak c] in guard let self, let c else { return }; c.setMoodsOpen(c.moodsButton.state == .on); self.refreshMoods() }
        p.onPick = { [weak self] id in self?.pickMood(id) }
        p.onRoll = { [weak self] in self?.rollMood() }
        p.onUndo = { [weak self] in self?.moodUndo() }
        p.onSeed = { [weak self] s in guard let self, let m = self.mood, s != m.seed else { return }; self.applyMood(m.id, seed: s) }
        p.onSet = { [weak self] _ in self?.refreshMoods() }
        if let t = moodTable { p.build(t.moods.map { ($0.id, $0.name, $0.palette, $0.light) }) }
        refreshMoods()
    }

    func refreshMoods() {
        guard let p = viewport?.controls.moods else { return }
        let name = mood.flatMap { m in m.id == "mix" ? "Mix" : moodTable?.moods.first { $0.id == m.id }?.name }
        p.show(current: mood?.id, seed: mood?.seed, name: name, set: mood.map { moodSet($0.id) })
        p.undoButton.isEnabled = moodCanUndo
    }

    var moodState: MoodState {
        let n = viewport?.renderer?.scene.partCount ?? 0
        return MoodState(parts: (0 ..< n).map(partMaterial), links: partLink, env: env, lights: lights, envBeforeRig: envBeforeRig,
                         style: look.style, bg: bgColor, mood: mood, exposure: look.exposure)
    }

    /// A state on the stage without an undo step.
    func setMoodState(_ s: MoodState) {
        guard let vp = viewport, let r = vp.renderer else { return }
        for pi in 0 ..< min(s.parts.count, r.scene.partCount) where partMaterial(pi) != s.parts[pi] { applyPart(pi, s.parts[pi]) }
        partLink = s.links
        if s.env != env { setEnv(s.env) }
        lights = s.lights; envBeforeRig = s.envBeforeRig
        pushLights(trace: true)
        var l = look; l.style = s.style; l.exposure = s.exposure
        if l != look { setLook(l); lookEdited = true }
        if s.bg != bgColor { applyBackground(s.bg) }
        mood = s.mood
        refreshParts()
        refreshMoods()
        autosaveSoon()
    }

    /// One undo step from `old` to `s` (a step that changes nothing is not registered).
    func commitMoodState(_ s: MoodState, from old: MoodState, action: String) {
        if s != old, let um = undoManager {
            flushPendingEnvUndo()
            let own = um.groupingLevel == 0, byEvent = um.groupsByEvent
            if own { um.groupsByEvent = false; um.beginUndoGrouping() }
            um.registerUndo(withTarget: self) { doc in MainActor.assumeIsolated { doc.commitMoodState(old, from: s, action: action) } }
            um.setActionName(action)
            if own { um.endUndoGrouping(); um.groupsByEvent = byEvent }
        }
        setMoodState(s)
    }

    /// The covered parts (every import, never the Floor) with their names and bounding-box diagonals.
    func moodParts() -> [(index: Int, name: String, size: Double)] {
        guard let r = viewport?.renderer else { return [] }
        return (0 ..< r.scene.partCount).filter { $0 != r.scene.groundPart }.map { pi in
            var size = 0.0
            if pi < partBoxes.count, let b = partBoxes[pi] {
                let d = b.mx - b.mn
                size = (d.x * d.x + d.y * d.y + d.z * d.z).squareRoot()
            }
            return (pi, pi < partNames.count ? partNames[pi] : "part", size)
        }
    }

    func moodPlan(_ id: String, seed: Int) -> (plan: MoodPlan, index: [Int])? {
        guard let t = moodTable else { return nil }
        let ps = moodParts()
        let s = Self.mutated("seedNotDeterministic") ? UInt32.random(in: 1 ... UInt32(Self.moodSeedMax)) : UInt32(seed)
        guard let p = Moods.plan(id, seed: s, parts: ps.map { ($0.name, $0.size) }, t) else { return nil }
        return (p, ps.map(\.index))
    }

    /// The state a plan puts up: each part's library row and edited copy (the editor's first-edit record in the
    /// plan's color), the Floor tinted, the rig (a non-empty rig keeps the intensity it dimmed from), the studio, the
    /// image style and the background.
    func moodStateFor(_ plan: MoodPlan, index: [Int], pick: MoodState.Pick) -> MoodState {
        var s = moodState
        let lib = Swatches.shared.catalog?.library
        var roleLink: [String: String] = [:]
        for (k, pi) in index.enumerated() where pi < s.parts.count {
            let e = plan.parts[k]
            guard let want = e.mat else { continue }   // a light mood: the part keeps its material
            guard let mi = lib.flatMap({ l in l.materials.firstIndex { $0.name == want } ?? l.renamed[want].flatMap { to in l.materials.firstIndex { $0.name == to } } }),
                  mi < matRows.count else { continue }
            var ov: MatRecord?
            if let c = e.color {
                var o = Self.overrideRecord(from: matRows[mi])
                o.fields["base"] = .array(c.map { .number($0) })
                if var w = o.fields["woven"]?.object, let c2 = e.color2 { w["thread2"] = .array(c2.map { .number($0) }); o.fields["woven"] = .object(w) }
                ov = o
            }
            s.parts[pi] = PartMaterial(libRow: mi, override: ov, sceneRecord: nil, assigned: mi)
            s.links[pi] = nil
            if Self.mutated("moodLinksMaterials"), e.color != nil {
                s.links[pi] = roleLink[e.role] ?? { let g = "lgmood" + e.role; roleLink[e.role] = g; return g }()
            }
        }
        if let f = plan.floor, let g = viewport?.renderer?.scene.groundPart, g >= 0, g < s.parts.count {
            var gp = s.parts[g]
            if var o = gp.override { o.fields["base"] = .array(f.map { .number($0) }); gp.override = o }
            else if gp.libRow < matRows.count {
                var m = gp.sceneRecord ?? matRows[gp.libRow]
                m.fields["base"] = .array(f.map { .number($0) })
                if m.string("cat") == "scene-ground" { m.fields["chosen"] = .bool(true) }
                if isScene(gp.libRow) { gp.sceneRecord = m } else { gp.override = Self.overrideRecord(from: m) }
            }
            s.parts[g] = gp
        }
        s.lights = plan.lights.map { SceneLight(json: jsonObject($0)) }
        s.envBeforeRig = plan.lights.isEmpty ? nil : (s.envBeforeRig ?? env.intensity)
        var e = env
        if e.slug != plan.envSlug { e.hdriRecipe = nil }
        e.slug = plan.envSlug; e.rot = plan.envRot; e.intensity = plan.envIntensity; e.visible = plan.envVisible; e.height = plan.envHeight
        if e.slug == env.slug { e.hdriRecipe = nil }
        s.env = e
        s.style = ImageStyle(wb: plan.style["wb"] ?? 6500, contrast: plan.style["contrast"] ?? 1, saturation: plan.style["saturation"] ?? 1,
                             vignette: plan.style["vignette"] ?? 0, sharpen: plan.style["sharpen"] ?? 0,
                             trueColor: look.style.trueColor).clamped   // a mood keeps the tone map chosen
        s.bg = plan.bg
        s.mood = pick
        s.exposure = 1
        return s
    }

    /// rtWashedMask: per pixel of top-down RGBA8, 1 where it and its eight neighbours are all at 245 or more in every
    /// channel.
    static func washedMask(_ d: [UInt8], _ W: Int, _ H: Int) -> [UInt8] {
        var w = [UInt8](repeating: 0, count: W * H), out = [UInt8](repeating: 0, count: W * H)
        for i in 0 ..< W * H where d[i * 4] >= 245 && d[i * 4 + 1] >= 245 && d[i * 4 + 2] >= 245 { w[i] = 1 }
        guard W > 2, H > 2 else { return out }
        for y in 1 ..< H - 1 { for x in 1 ..< W - 1 {
            let i = y * W + x; if w[i] == 0 { continue }
            out[i] = w[i - W - 1] & w[i - W] & w[i - W + 1] & w[i - 1] & w[i + 1] & w[i + W - 1] & w[i + W] & w[i + W + 1]
        } }
        return out
    }

    /// rtMoodExposureFit (RT_MOOD_FIT): with the mood on the stage at exposure 1, small stills from the current camera
    /// hold it to the product in front of it. Washed means an area gone white (rtWashedMask): a light's glint in chrome
    /// stays white at any exposure and is left alone. While more than 1% of the product (and of the floor, under a backdrop
    /// that is not white) is washed to white, exposure steps down, harder the more is washed (rtMoodFitStep); a product
    /// whose brightest 5% reads under 0.15 is lifted once, at most 2×. Up to eight stills of 128 px at 16 samples,
    /// undenoised as the web's are; the ids come with each.
    func moodExposureFit() async -> Double {
        var exp = 1.0
        guard !Self.mutated("moodNoExposureFit"), let vp = viewport, let r = vp.renderer else { return exp }
        let A = Double(vp.bounds.width) / Double(max(vp.bounds.height, 1))
        let W = 128, H = max(32, Int((128 / A).rounded()))
        let g = r.scene.groundPart, floorId: UInt32? = g >= 0 && g < r.scene.partCount ? UInt32(g + 1) : nil
        let floorCounts = !bgColor.allSatisfy { $0 >= 0.9 }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("rendre-moodfit-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        func lin(_ v: UInt8) -> Double { let x = Double(v) / 255; return x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4) }
        var lifted = false
        for k in 0 ..< 8 {
            // the person set the exposure while the fit ran (a slider, an undo): theirs stands, the fit stops
            if let w = moodFitExposure, abs(look.exposure - w) > 1e-5 * max(1, abs(w)), !Self.mutated("moodFitOverwritesEdits") { break }
            var l = look; l.exposure = exp; if l != look { setLook(l) }
            moodFitExposure = exp
            let end = Date().addingTimeInterval(60)
            while !environmentSettled && Date() < end { try? await Task.sleep(nanoseconds: 20_000_000) }
            var st = stillSettings
            st.width = W; st.height = H; st.samples = 16; st.denoise = false; st.format = .png8
            st.transparent = false; st.shadowCatcher = false; st.mattes = false; st.backplate = nil
            let u = tmp.appendingPathComponent("fit\(k).png"), ip = tmp.appendingPathComponent("fit\(k).ids").path
            let res: Result<StillResult, Error> = await withCheckedContinuation { cont in
                startStill(st, to: u, debug: StillDebug(idsPath: ip), viewAspect: A, hudPrefix: "Fitting the mood", announce: false, remember: false) {
                    cont.resume(returning: $0)
                }
            }
            guard case .success(let o) = res, o.saved, let src = CGImageSourceCreateWithURL(u as CFURL, nil),
                  let img = CGImageSourceCreateImageAtIndex(src, 0, nil), let idd = FileManager.default.contents(atPath: ip),
                  idd.count >= W * H * 4 else { break }
            var px = [UInt8](repeating: 0, count: W * H * 4)
            guard let cg = CGContext(data: &px, width: W, height: H, bitsPerComponent: 8, bytesPerRow: W * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                     bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { break }
            cg.draw(img, in: CGRect(x: 0, y: 0, width: W, height: H))
            let ids = idd.withUnsafeBytes { Array($0.bindMemory(to: UInt32.self).prefix(W * H)) }
            // top-down RGBA rows, as the ids run
            var td = [UInt8](repeating: 0, count: W * H * 4)
            for y in 0 ..< H { let a = (H - 1 - y) * W * 4; td.replaceSubrange(y * W * 4 ..< (y + 1) * W * 4, with: px[a ..< a + W * 4]) }
            let white = Self.washedMask(td, W, H)
            var n = 0, hot = 0, lum: [Double] = []
            for i in 0 ..< W * H {
                // the context's rows run bottom-up; the ids top-down
                let row = H - 1 - i / W, j = (row * W + i % W) * 4, id = ids[i]
                let onFloor = floorId != nil && id == floorId!, onProduct = !onFloor && id != 0
                guard onProduct || (onFloor && floorCounts) else { continue }
                let rr = px[j], gg = px[j + 1], bb = px[j + 2]
                n += 1; if white[i] != 0 { hot += 1 }
                if onProduct { lum.append(0.2126 * lin(rr) + 0.7152 * lin(gg) + 0.0722 * lin(bb)) }
            }
            if n == 0 { break }
            lum.sort()
            let p95 = lum.isEmpty ? 1 : lum[Int(0.95 * Double(lum.count - 1))]
            let share = Double(hot) / Double(n)
            if share > 0.01 { exp *= share > 0.2 ? 0.5 : share > 0.05 ? 0.7 : 0.85; continue }
            if !lifted && p95 < 0.15 { lifted = true; exp *= min(2, 0.15 / max(p95, 1e-3)); continue }
            break
        }
        return exp
    }

    /// A mood worn at a seed: one undo step ("Apply Mood"); everything it set stays ordinary.
    @discardableResult
    func applyMood(_ id: String, seed: Int) -> MoodPlan? {
        guard let vp = viewport, vp.renderer != nil else { return nil }
        if moodFitting { vp.flash("Still fitting the last mood’s exposure; pick again in a moment.", seconds: 2.4); return nil }
        if stageBusy { vp.flash(hdriEditor != nil && !jobRunning ? "Close the studio editor to pick a mood." : "A render is running; pick a mood when it finishes.", seconds: 2.8); return nil }
        guard !moodParts().isEmpty else { vp.flash("Import a model first, then pick a mood.", seconds: 3); return nil }
        let s = Self.moodSeed(Double(seed))
        guard let (plan, index) = moodPlan(id, seed: s) else { return nil }
        // up without an undo step, fitted, then one undo step from the scene before
        let old = moodState
        if !moodCanUndo { preMood = old }
        var st = moodStateFor(plan, index: index, pick: .init(id: id, seed: s))
        setMoodState(st)
        moodFitting = true
        moodFitExposure = st.exposure
        let rollbacks0 = envRollbacks
        let snap0 = moodState   // the stage as the mood left it (the studio may still be loading: `env` lags the request)
        Task { @MainActor in
            let fitted = await self.moodExposureFit()
            if Self.mutated("moodFitOverwritesEdits") {
                st.exposure = fitted   // red: the old behaviour, the pre-fit state over whatever was edited during the fit
            } else {
                // the mood's own state, except each field the person changed while the fit ran (its live value differs from what
                // the mood left): theirs stands. A field that is unchanged keeps the mood's value, so a studio still loading
                // (the drawn `env` lags the request) is not mistaken for an edit. The exposure is the fit's, unless the person set it.
                let cur = self.moodState
                for i in 0 ..< min(st.parts.count, cur.parts.count, snap0.parts.count) where cur.parts[i] != snap0.parts[i] { st.parts[i] = cur.parts[i] }
                if cur.links != snap0.links { st.links = cur.links }
                // a dome that failed to load puts the window back on the last settled studio (rollBackEnvironment): the system's, not an edit
                if cur.env != snap0.env, envRollbacks == rollbacks0 { st.env = cur.env }
                if cur.lights != snap0.lights { st.lights = cur.lights }
                if cur.envBeforeRig != snap0.envBeforeRig { st.envBeforeRig = cur.envBeforeRig }
                if cur.style != snap0.style { st.style = cur.style }
                if cur.bg != snap0.bg { st.bg = cur.bg }
                if let w = self.moodFitExposure, abs(cur.exposure - w) < 1e-5 * max(1, abs(w)) { st.exposure = fitted } else { st.exposure = cur.exposure }
            }
            self.moodFitExposure = nil
            self.commitMoodState(st, from: old, action: "Apply Mood")
            self.moodFitting = false
        }
        vp.flash("\(plan.name) · seed \(s)", seconds: 1.6)
        return plan
    }

    /// ↺: the whole look from before the first mood (parts' materials and links, the Floor's row, rig, studio, style, background,
    /// exposure and the mood worn), as one undo step.
    var moodCanUndo: Bool {
        guard let k = preMood, k.parts.count == (viewport?.renderer?.scene.partCount ?? -1) else { return false }
        return k != moodState
    }

    @discardableResult
    func moodUndo() -> Bool {
        guard let vp = viewport, !moodFitting, !stageBusy, moodCanUndo, let k = preMood else { return false }
        var back = k
        if Self.mutated("moodUndoPartial") { back = moodState; back.parts = k.parts }
        commitMoodState(back, from: moodState, action: "Undo Mood")
        preMood = nil
        refreshMoods()
        vp.flash("Back to the look before the mood.", seconds: 1.6)
        return true
    }

    /// A fresh seed, never the one worn: each pick of a tile comes out different, and the field shows it so it can be
    /// typed back.
    var freshMoodSeed: Int {
        var s = Int.random(in: 1 ... Self.moodSeedMax)
        if s == mood?.seed { s = s % Self.moodSeedMax + 1 }
        return s
    }

    /// A tile: the mood at a fresh seed.
    @discardableResult
    func pickMood(_ id: String) -> MoodPlan? { applyMood(id, seed: freshMoodSeed) }

    /// ⚄: the mood worn (else the first) at a fresh seed.
    @discardableResult
    func rollMood() -> MoodPlan? { pickMood(mood?.id ?? moodTileIds.first ?? "mix") }

    /// "light" for a mood of the light set, else "color" (Mix too).
    func moodSet(_ id: String) -> String { moodTable?.moods.first { $0.id == id }?.light == true ? "light" : "color" }

    /// The tiles of the set the strip shows, in order: the color moods then Mix, or the light moods.
    var moodTileIds: [String] {
        let ms = moodTable?.moods ?? []
        if viewport?.controls.moods.set == "light" { return ms.filter(\.light).map(\.id) }
        return ms.filter { !$0.light }.map(\.id) + ["mix"]
    }

    /// ↓ / ↑ with the strip open: the next (d = 1) or previous (d = -1) tile after the mood worn, wrapping (none worn:
    /// ↓ the first, ↑ Mix), picked as a tile is (a fresh seed, one undo step).
    @discardableResult
    func stepMood(_ d: Int) -> MoodPlan? {
        let ids = moodTileIds, n = ids.count
        guard n > 0 else { return nil }
        let k = mood.flatMap { m in ids.firstIndex(of: m.id) }
        let j: Int
        if let k { j = Self.mutated("moodKeyStuck") ? k : ((k + d) % n + n) % n } else { j = d > 0 ? 0 : n - 1 }
        return pickMood(ids[j])
    }

    /// A key that reached the end of the responder chain: plain ↓ / ↑ step the moods while the strip is open. Anything
    /// that takes arrows itself (a text field's editor, the parts list, a slider, a table, a menu) has the key first and
    /// never passes it on, so only an arrow nothing else wanted lands here. True when it took the key.
    func moodKey(_ e: NSEvent) -> Bool {
        guard e.keyCode == 125 || e.keyCode == 126,
              e.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
              let c = viewport?.controls, c.moodsButton.state == .on, !c.moods.isHiddenOrHasHiddenAncestor else { return false }
        // a held key repeats faster than a mood fits; the repeats wait rather than queue or flash
        if e.isARepeat && (moodFitting || stageBusy) { return true }
        stepMood(e.keyCode == 125 ? 1 : -1)
        return true
    }

    /// The window's responder chain ends in a MoodKeys after the window controller, so an arrow no view used reaches
    /// moodKey instead of the beep.
    func installMoodKeys(_ wc: NSWindowController) {
        let k = MoodKeys(); k.doc = self
        k.nextResponder = wc.nextResponder
        wc.nextResponder = k
        moodKeys = k
    }

    /// The scene's `mood` key: {id, seed} of the last mood worn.
    static func readMood(_ j: JSON?) -> MoodState.Pick? {
        guard let o = j?.object, let id = o["id"]?.string, let s = o["seed"]?.double, s.isFinite else { return nil }
        return .init(id: id, seed: moodSeed(s))
    }

    func writeMood(into doc: RendreDocument) {
        doc.scene["mood"] = mood.map { m in var o = JSONObject(); o["id"] = .string(m.id); o["seed"] = .num(Double(m.seed)); return .object(o) }
    }
}

/// The end of a document window's responder chain: an arrow key no view took steps the moods (Document.moodKey), any
/// other key goes on as before.
@MainActor
final class MoodKeys: NSResponder {
    weak var doc: Document?
    override func keyDown(with e: NSEvent) {
        if doc?.moodKey(e) == true { return }
        super.keyDown(with: e)
    }
}

/// The Moods strip under its button: one full-width tile per mood (a palette stripe and the name; the last is Mix),
/// then ⚄ Roll and the seed, and the mood worn.
@MainActor
final class MoodsPanel: NSView, NSTextFieldDelegate {
    let grid = NSStackView()
    let rollButton = NSButton(title: "⚄ Roll", target: nil, action: nil)
    let undoButton = NSButton(title: "↺", target: nil, action: nil)
    let seedField = NSTextField(string: "1")
    let now = NSTextField(labelWithString: "Pick a mood.")
    private(set) var tiles: [(id: String, button: NSButton)] = []
    private var tileSet: [String: String] = [:]
    /// Color (the color moods and Mix) or Light (lighting setups that keep every part's material): one set shows at a
    /// time, so the strip stays as tall as it was. It follows the mood worn until a side is picked.
    let setControl = NSSegmentedControl(labels: ["Color", "Light"], trackingMode: .selectOne, target: nil, action: nil)
    private(set) var set = "color"
    private var setPicked = false
    var onSet: ((String) -> Void)?
    var onPick: ((String) -> Void)?, onRoll: (() -> Void)?, onUndo: (() -> Void)?, onSeed: ((Int) -> Void)?

    var seed: Int { Document.moodSeed(Double(seedField.stringValue.trimmingCharacters(in: .whitespaces)) ?? 1) }

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        grid.orientation = .vertical; grid.alignment = .leading; grid.spacing = 3
        grid.translatesAutoresizingMaskIntoConstraints = false
        rollButton.bezelStyle = .push; rollButton.controlSize = .small; rollButton.font = .systemFont(ofSize: 11)
        rollButton.target = self; rollButton.action = #selector(rollPressed(_:))
        tip(rollButton, "A new roll of this mood")
        undoButton.bezelStyle = .push; undoButton.controlSize = .small; undoButton.font = .systemFont(ofSize: 11); undoButton.isEnabled = false
        undoButton.target = self; undoButton.action = #selector(undoPressed(_:))
        tip(undoButton, "Back to the look before the first mood")
        undoButton.setAccessibilityLabel("Undo mood")
        seedField.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular); seedField.controlSize = .small
        let f = NumberFormatter(); f.allowsFloats = false; f.minimum = 1; f.maximum = NSNumber(value: Document.moodSeedMax)
        seedField.formatter = f
        seedField.delegate = self
        seedField.target = self; seedField.action = #selector(seedEntered(_:))
        tip(seedField, "The roll’s seed; type one to wear it")
        seedField.setAccessibilityLabel("Mood seed")
        now.font = .systemFont(ofSize: 11); now.textColor = .quietText; now.lineBreakMode = .byTruncatingTail
        let seedRow = NSStackView(views: [rollButton, undoButton, seedField]); seedRow.spacing = 4
        setControl.controlSize = .small; setControl.font = .systemFont(ofSize: 11); setControl.selectedSegment = 0
        setControl.segmentDistribution = .fillEqually
        setControl.target = self; setControl.action = #selector(setPressed(_:))
        setControl.setToolTip("Colors and finishes on the parts, with studio and lights", forSegment: 0)
        setControl.setToolTip("Lighting setups; the parts keep their materials", forSegment: 1)
        setControl.setAccessibilityLabel("Mood set")
        let col = NSStackView(views: [setControl, grid, seedRow, now])
        col.orientation = .vertical; col.alignment = .leading; col.spacing = 5
        col.translatesAutoresizingMaskIntoConstraints = false
        addSubview(col)
        for v in [setControl, grid, seedRow, now] { v.widthAnchor.constraint(equalTo: col.widthAnchor).isActive = true }
        NSLayoutConstraint.activate([
            col.leadingAnchor.constraint(equalTo: leadingAnchor), col.trailingAnchor.constraint(equalTo: trailingAnchor),
            col.topAnchor.constraint(equalTo: topAnchor), col.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    /// One tile per mood, then Mix (its stripe the moods' second colors).
    func build(_ moods: [(id: String, name: String, palette: [String], light: Bool)]) {
        guard tiles.isEmpty else { return }
        let col = moods.filter { !$0.light }
        let all = moods + [("mix", "Mix", Array(col.map { $0.palette.count > 1 ? $0.palette[1] : $0.palette.first ?? "#808080" }.prefix(8)), false)]
        for m in all {
            tileSet[m.id] = m.light ? "light" : "color"
            let b = NSButton(title: m.name, target: self, action: #selector(tilePressed(_:)))
            b.bezelStyle = .push; b.controlSize = .small; b.font = .systemFont(ofSize: 11)
            b.setButtonType(.pushOnPushOff)
            b.image = Self.stripe(m.palette); b.imagePosition = .imageLeading; b.alignment = .left; b.imageHugsTitle = true
            b.lineBreakMode = .byTruncatingTail
            b.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            b.setAccessibilityLabel("Mood: \(m.name)")
            tip(b, (m.id == "mix" ? "Mix: some of every mood, new each pick" : "\(m.name): new each pick") + "; ↓ ↑ steps")
            tiles.append((m.id, b))
            grid.addArrangedSubview(b)
            b.widthAnchor.constraint(equalTo: grid.widthAnchor).isActive = true
        }
        showSet()
    }

    private func showSet() {
        for t in tiles { t.button.isHidden = tileSet[t.id] != set }
        setControl.selectedSegment = set == "light" ? 1 : 0
    }

    /// The set a test or a click asks for.
    func showSet(_ s: String) {
        set = Document.mutated("moodSetStuck") ? "color" : s; setPicked = true
        showSet(); onSet?(set)
    }

    func show(current: String?, seed: Int?, name: String?, set worn: String? = nil) {
        if let w = worn, !setPicked { set = w }
        setPicked = false
        showSet()
        for t in tiles { t.button.state = t.id == current ? .on : .off }
        if let s = seed { seedField.stringValue = String(s) }
        now.stringValue = name.map { "\($0) · seed \(seed ?? 1)" } ?? "Pick a mood."
    }

    static func stripe(_ hexes: [String], _ size: NSSize = NSSize(width: 18, height: 12)) -> NSImage {
        let cols = hexes.map { h -> NSColor in
            let v = UInt32(h.dropFirst(), radix: 16) ?? 0x808080
            return NSColor(srgbRed: CGFloat(v >> 16 & 255) / 255, green: CGFloat(v >> 8 & 255) / 255, blue: CGFloat(v & 255) / 255, alpha: 1)
        }
        return NSImage(size: size, flipped: false) { r in
            let path = NSBezierPath(roundedRect: r.insetBy(dx: 0.5, dy: 0.5), xRadius: 3, yRadius: 3)
            path.addClip()
            let n = max(1, cols.count), w = r.width / CGFloat(n)
            for (k, c) in cols.enumerated() { c.setFill(); NSRect(x: r.minX + CGFloat(k) * w, y: r.minY, width: w + 0.5, height: r.height).fill() }
            NSColor.separatorColor.setStroke(); path.lineWidth = 1; path.stroke()
            return true
        }
    }

    /// By the button itself: tip() makes a control's identifier its tooltip text.
    @objc private func tilePressed(_ b: NSButton) { if let id = tiles.first(where: { $0.button === b })?.id { onPick?(id) } }
    @objc private func rollPressed(_ s: Any?) { onRoll?() }
    @objc private func setPressed(_ s: NSSegmentedControl) { showSet(s.selectedSegment == 1 ? "light" : "color") }
    @objc private func undoPressed(_ s: Any?) { onUndo?() }
    @objc private func seedEntered(_ s: Any?) { onSeed?(seed) }
    func controlTextDidEndEditing(_ n: Notification) { onSeed?(seed) }
}
