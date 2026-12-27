import AppKit

// MARK: - Find a control

/// One control Help can find: where it lives (`host`), what it is called and where (`name`, `place`), and the words a
/// search matches (`hay`, lowercased). `key` finds the same control again in a live window: host / name # ordinal.
struct ControlEntry: Sendable, Equatable {
    let host: String
    let key: String
    let name: String
    let place: String
    let hay: String
    var title: String { place.isEmpty ? name : "\(name) — \(place)" }
}

/// Help finds every control a person can reach. The index is read off the views — a control's row label, title,
/// tooltip, a segment's or menu's words, the heading above it — never written; the only hand-written words are
/// `aliases`, what the same idea is called elsewhere. Hosts that are not on screen (the Render sheet, the stage
/// cards, Preferences) are built off screen once to be read. A hit opens what holds the control and rings it.
@MainActor
enum ControlIndex {
    enum Host: String, CaseIterable, Sendable {
        case window, render, animation, film, turntable, shots, export, preferences, rightclick
        var title: String {
            switch self {
            case .window: ""
            case .rightclick: "Right-click"
            case .render: "Render…"
            case .animation: "Render animation…"
            case .film: "Film"
            case .turntable: "Turntable"
            case .shots: "Shots"
            case .export: "Export…"
            case .preferences: "Preferences"
            }
        }
    }

    /// The words a person may type for a control, keyed by its name (lowercased). A key must name a control (gate find).
    nonisolated static let aliases: [String: String] = [
        "aspect": "aspect ratio frame shape crop format widescreen square portrait landscape vertical instagram custom aspect",
        "aspect width": "custom aspect ratio",
        "aspect height": "custom aspect ratio",
        "width": "image size print size resolution inches cm",
        "height": "image size print size resolution inches cm",
        "units": "inches cm centimeters print size dpi image size",
        "dpi": "print resolution ppi print size",
        "lock aspect": "lock aspect ratio constrain proportions keep proportions",
        "views": "save camera camera view add camera cycle cameras saved view camera list",
        "save view": "save camera camera view add camera",
        "photo": "backplate back plate background image background photo background plate",
        "floor shadow": "ground shadow ground shadows shadow off",
        "floor reflection": "ground reflection ground reflections reflections off",
        "region": "region render render region",
        "guides": "grid overlay rule of thirds composition",
        "looks": "multi-material multi material colorway colorways model set studio set variant",
        "batch": "render queue queue",
        "isolate": "solo show only",
        "default render aspect": "aspect ratio frame shape crop widescreen square portrait landscape",
        "size": "resolution pixels dimensions width height long edge image size",
        "samples": "spp quality noise grain passes",
        "lens": "focal length fov field of view zoom mm orthographic ortho",
        "exposure": "brightness ev bright dark",
        "aperture": "f-stop bokeh blur",
        "focus": "focus distance sharp blur",
        "transparent background": "alpha cutout transparency png",
        "white balance": "temperature warm cool kelvin",
        "denoise": "noise grain oidn clean",
        "denoise preview": "noise grain oidn clean",
        "frame rate": "fps",
        "format": "file type png exr jpeg jpg heic hdr tiff tif psd",
        "bounces": "light bounces depth glass",
        "quality": "draft studio final lighting preset",
        "model size": "units scale real size scene units millimeters set units model scale",
    ]

    final class Store: @unchecked Sendable {
        let lock = NSLock()
        var entries: [ControlEntry] = []
        var built = Date.distantPast
    }
    nonisolated static let store = Store()

    nonisolated static var entries: [ControlEntry] { store.lock.withLock { store.entries } }
    nonisolated static func entry(_ key: String) -> ControlEntry? { entries.first { $0.key == key } }

    /// Entries for a search: every word of it in the hay, ranked by a name that carries every word, then one that
    /// starts with the first, then the shortest name.
    nonisolated static func search(_ query: String, in list: [ControlEntry]? = nil) -> [ControlEntry] {
        let words = query.lowercased().split(whereSeparator: { $0 == " " }).map(String.init)
        guard !words.isEmpty else { return [] }
        let all = list ?? entries
        func score(_ e: ControlEntry) -> Int {
            let n = e.name.lowercased()
            if n == words.joined(separator: " ") { return 100 }
            var s = 0
            if words.allSatisfy(n.contains) { s += 50 }
            if n.hasPrefix(words[0]) { s += 10 }
            if let a = aliases[n], words.allSatisfy(a.contains) { s += 20 }
            return s
        }
        struct Hit { let i: Int; let e: ControlEntry; let s: Int }
        var hits: [Hit] = []
        for (i, e) in all.enumerated() where words.allSatisfy({ e.hay.contains($0) }) { hits.append(Hit(i: i, e: e, s: score(e))) }
        hits.sort { a, b in
            if a.s != b.s { return a.s > b.s }
            if a.e.name.count != b.e.name.count { return a.e.name.count < b.e.name.count }
            return a.i < b.i
        }
        return hits.map(\.e)
    }

    // MARK: building

    /// Hosts built off screen, read once (their controls do not change with the scene).
    private static var offscreenCache: [Host: [ControlEntry]] = [:]

    /// Reads the document window afresh (its drawers change) and each other host from its open copy or once off screen.
    static func refresh(_ d: Document? = Document.helpDocument) {
        guard let d else { return }
        var out: [ControlEntry] = []
        for h in Host.allCases {
            if h == .rightclick { out += rightClickEntries(d); continue }
            if let root = live(h, d) { out += read(h, root: root, d) }
            else if let cached = offscreenCache[h] { out += cached }
            else if let root = offscreen(h, d) { let e = read(h, root: root, d); offscreenCache[h] = e; out += e }
        }
        store.lock.withLock { store.entries = out; store.built = Date() }
    }

    static func refreshIfStale() {
        if store.lock.withLock({ Date().timeIntervalSince(store.built) }) > 2 { refresh() }
    }

    /// The host's root view while it is open.
    static func live(_ h: Host, _ d: Document) -> NSView? {
        switch h {
        case .rightclick: nil
        case .window: d.windowControllers.first?.window?.contentView
        case .render: d.stillSheetOpen?.window.contentView
        case .animation: d.animRenderCard
        case .film: d.filmCard
        case .turntable: d.turntableCard
        case .shots: d.shotsCard
        case .export: d.exportCard
        case .preferences: (NSApp.delegate as? AppDelegate)?.preferencesIfBuilt?.contentView
        }
    }

    /// A copy built to be read, never shown.
    private static func offscreen(_ h: Host, _ d: Document) -> NSView? {
        switch h {
        case .window, .rightclick: nil
        case .render: StillSheet(settings: d.stillSettings).window.contentView
        case .animation: RenderAnimCard(document: d)
        case .film: FilmCard(document: d)
        case .turntable: TurntableCard(document: d)
        case .shots: ShotsCard(document: d)
        case .export: ExportCard()
        case .preferences: (NSApp.delegate as? AppDelegate)?.preferencesWindow().contentView
        }
    }

    /// Opens the host the way its button or menu item does.
    private static func open(_ h: Host, _ d: Document) {
        switch h {
        case .window, .rightclick: break
        case .render: if d.stillSheetOpen == nil { d.renderStill(nil) }
        case .animation: d.openAnimRender()
        case .film: d.openFilm()
        case .turntable: d.openTurntable()
        case .shots: if d.shotsCard == nil { d.openShots() }
        case .export: if d.exportCard == nil { d.openExport(nil) }
        case .preferences: (NSApp.delegate as? AppDelegate)?.showPreferences(nil)
        }
    }

    struct Found { let view: NSView; let name: String; let heading: String; let words: [String] }

    private static func read(_ h: Host, root: NSView, _ d: Document) -> [ControlEntry] {
        var count: [String: Int] = [:]
        return walk(root).map { f in
            let n = count[f.name, default: 0]; count[f.name] = n + 1
            let area = h == .window ? d.helpArea(of: f.view) : h.title
            let place = [area, f.heading].filter { !$0.isEmpty && $0.lowercased() != f.name.lowercased() }.joined(separator: " › ")
            let hay = ([f.name, place, aliases[f.name.lowercased()] ?? ""] + f.words).joined(separator: " ").lowercased()
            return ControlEntry(host: h.rawValue, key: "\(h.rawValue)/\(f.name)#\(n)", name: f.name, place: place, hay: hay)
        }
    }

    /// Every named control under `root`, in view order; a stage card inside the window is its own host.
    static func walk(_ root: NSView) -> [Found] {
        var out: [Found] = []
        func visit(_ v: NSView) {
            if v !== root && v is StageCard { return }
            if v is NSCollectionView || v is NSScroller || v is RingView { return }
            if let s = v as? SliderRow {
                let n = Document.mutated("findUnitsInNames") ? firstLabel(in: s) ?? s.title : s.title
                out.append(Found(view: s, name: n, heading: heading(of: s), words: [Tooltips.text(s.slider) ?? "", firstLabel(in: s) ?? ""]))
                return
            }
            if let s = v as? SceneSizeRow {
                if let n = firstLabel(in: s) { out.append(Found(view: s, name: n, heading: heading(of: s), words: [Tooltips.text(s.slider) ?? "", s.source.stringValue])) }
                return
            }
            if isControl(v) {
                if let n = name(of: v) { out.append(Found(view: v, name: n, heading: heading(of: v), words: words(of: v))) }
                if v is NSControl { return }
            }
            v.subviews.forEach(visit)
        }
        visit(root)
        return out
    }

    private static func isLabel(_ v: NSView) -> Bool {
        guard let t = v as? NSTextField else { return false }
        return !t.isEditable && !t.isBezeled
    }

    private static func isControl(_ v: NSView) -> Bool {
        if isLabel(v) { return false }
        if v is NSControl { return true }
        return Tooltips.text(v) != nil
    }

    private static func firstLabel(in v: NSView) -> String? {
        for s in v.subviews {
            if isLabel(s), let t = (s as? NSTextField)?.stringValue.trimmingCharacters(in: .whitespaces), !t.isEmpty { return t }
            if let t = firstLabel(in: s) { return t }
        }
        return nil
    }

    /// A button's own words, its leading glyph taken off.
    private static func buttonTitle(_ v: NSView) -> String? {
        guard let b = v as? NSButton, !(v is NSPopUpButton) else { return nil }
        // a tile says its name on the first line, what it is for below
        let t = HelpTopic.stripGlyphs(b.title.components(separatedBy: "\n")[0]).trimmingCharacters(in: CharacterSet(charactersIn: "◂▸◆+ ")).trimmingCharacters(in: .whitespaces)
        guard t.count > 1 else { return nil }
        // a fold reads in capitals: say it as a name
        return t == t.uppercased() && t.contains(where: \.isLetter) ? t.prefix(1) + t.dropFirst().lowercased() : t
    }

    /// The label that names the row the control sits in: column 0 of its grid row, or a label before it in its
    /// horizontal stack.
    private static func rowLabel(_ v: NSView) -> String? {
        var a: NSView? = v
        for _ in 0 ..< 4 {
            guard let x = a, let sup = x.superview else { return nil }
            if let g = sup as? NSGridView {
                let cell = g.cell(for: x)
                if let row = cell?.row, let l = row.cell(at: 0).contentView, l !== x, isLabel(l),
                   let t = (l as? NSTextField)?.stringValue, !t.isEmpty { return t }
                return nil
            }
            if let st = sup as? NSStackView, st.orientation == .horizontal, let i = st.arrangedSubviews.firstIndex(where: { $0 === x }) {
                if let l = st.arrangedSubviews[..<i].first(where: { isLabel($0) && !(($0 as? NSTextField)?.stringValue ?? "").isEmpty }) as? NSTextField,
                   l.stringValue.count > 2 { return l.stringValue }
            }
            a = sup
        }
        return nil
    }

    private static let genericTitles: Set<String> = ["Load…", "Choose…", "Clear", "Load", "Copy", "Reset", "Edit…"]

    static func name(of v: NSView) -> String? {
        let row = rowLabel(v), title = buttonTitle(v)
        if let title, !genericTitles.contains(title) { return title }
        // a short label given for assistive apps names a control better than its row or its tooltip sentence
        if let a = v.accessibilityLabel(), !a.isEmpty, a.split(separator: " ").count <= 3 { return a }
        if let row { return title.map { "\(row): \($0)" } ?? row }
        if let title { return title }
        if let t = Tooltips.text(v), !t.isEmpty { return t }
        if let a = v.accessibilityLabel(), !a.isEmpty { return a }
        if let a = (v as? NSButton)?.image?.accessibilityDescription, !a.isEmpty { return a }
        return nil
    }

    private static func words(of v: NSView) -> [String] {
        var w = [Tooltips.text(v) ?? "", rowLabel(v) ?? ""]
        if let b = v as? NSButton, !(v is NSPopUpButton) { w.append(b.title) }
        if let s = v as? NSSegmentedControl {
            for i in 0 ..< s.segmentCount { w.append(s.label(forSegment: i) ?? ""); w.append(s.toolTip(forSegment: i) ?? "") }
        }
        if let p = v as? NSPopUpButton { w += p.itemTitles }
        return w
    }

    /// The section a control sits under: the nearest capitalized label or fold before it in a column.
    private static func heading(of v: NSView) -> String {
        func isHead(_ x: NSView) -> String? {
            let t: String
            if let l = x as? NSTextField, isLabel(l) { t = l.stringValue }
            else if let b = x as? NSButton, !b.isBordered, !(b is NSPopUpButton) { t = b.title }
            else { return nil }
            guard t.count > 2, t == t.uppercased(), t.contains(where: \.isLetter) else { return nil }
            return t.prefix(1) + t.dropFirst().lowercased()
        }
        var a: NSView? = v
        while let x = a, let sup = x.superview {
            if let st = sup as? NSStackView, st.orientation == .vertical, let i = st.arrangedSubviews.firstIndex(where: { $0 === x }) {
                for p in st.arrangedSubviews[..<i].reversed() { if let h = isHead(p) { return h } }
            }
            a = sup
        }
        return ""
    }

    // MARK: right-click menus

    /// The part menu (on a part) and the Floor's menu, item by item: a hit opens that menu on the stage with the item
    /// under the pointer.
    static func rightClickEntries(_ d: Document) -> [ControlEntry] {
        guard let r = d.viewport?.renderer else { return [] }
        let g = r.scene.groundPart
        var out: [ControlEntry] = []
        func add(_ menu: NSMenu?, _ place: String) {
            for i in menu?.items ?? [] where !i.isSeparatorItem {
                guard let id = i.identifier?.rawValue else { continue }
                let n = HelpTopic.stripGlyphs(i.title).trimmingCharacters(in: CharacterSet(charactersIn: "…").union(.whitespaces))
                let hay = ([n, place, "right-click", "context menu", aliases[n.lowercased()] ?? menuAliases[n.lowercased()] ?? ""]).joined(separator: " ").lowercased()
                let kind = place == floorPlace ? "floor" : place == lightPlace ? "light" : place == rigPlace ? "rig" : "part"
                out.append(ControlEntry(host: Host.rightclick.rawValue, key: "rightclick/\(kind)/\(id)", name: n, place: place, hay: hay))
            }
        }
        if let p = rightClickPart(d) { add(d.partMenu(p, select: false), partPlace) }
        if g >= 0 { add(d.partMenu(g, select: false), floorPlace) }
        if !d.lights.isEmpty { add(d.lightMenu(rightClickLight(d)), lightPlace); add(d.lightMenu(-1), rigPlace) }
        return out
    }
    static let partPlace = "Right-click a part", floorPlace = "Right-click the Floor"
    static let lightPlace = "Right-click a light", rigPlace = "Right-click LIGHTS"
    /// Words for a right-click item that exists only while its menu does (a light's, once the scene has lights); gate
    /// lightedit checks each one finds its item.
    nonisolated static let menuAliases: [String: String] = [
        "edit light": "light properties light settings edit lights",
        "edit light rig": "light properties light settings edit lights",
    ]

    /// The light a light-menu hit opens on: the picked one, else Light 1.
    static func rightClickLight(_ d: Document) -> Int {
        if case .one(let i)? = d.lightPick, i < d.lights.count { return i }
        return 0
    }

    /// The part a part-menu hit opens on: the selected one, else the largest shown part.
    static func rightClickPart(_ d: Document) -> Int? {
        guard let vp = d.viewport, let r = vp.renderer else { return nil }
        let g = r.scene.groundPart
        if vp.selectedPart >= 0, vp.selectedPart != g { return vp.selectedPart }
        var best: (Int, Double)?
        for (i, b) in d.partBoxes.enumerated() where i != g && i < r.scene.partCount && r.scene.partWord(i) & 0x8000_0000 == 0 {
            guard let b else { continue }
            let e = b.mx - b.mn, v = e.x * e.y * e.z
            if best == nil || v > best!.1 { best = (i, v) }
        }
        return best?.0
    }

    /// The menu the last right-click hit opened: its titles and the item placed under the pointer (scripts read it).
    static var lastMenu: (titles: [String], positioned: String, part: Int)?

    private static func showRightClick(_ e: ControlEntry, _ d: Document) {
        guard let vp = d.viewport, let r = vp.renderer else { return }
        if e.key.hasPrefix("rightclick/light/") || e.key.hasPrefix("rightclick/rig/") {
            // the light's own row in PARTS, its menu under the pointer there
            let li = e.key.hasPrefix("rightclick/rig/") ? -1 : rightClickLight(d)
            if d.lightsCollapsed, li >= 0 { d.lightsCollapsed = false; d.refreshParts() }
            vp.parts.setCollapsed(false)
            guard let row = vp.parts.lightRows.first(where: { $0.light.index == li }) else { return }
            row.scrollToVisible(row.bounds)
            let menu = d.lightMenu(li), id = String(e.key.split(separator: "/").last ?? "")
            let item = menu.items.first { $0.identifier?.rawValue == id }
            lastMenu = (menu.items.map(\.title), item?.title ?? "", li)
            lastNote = "\(e.place) › \(e.name)"
            if TestScript.path != nil {
                let m = Unchecked(menu), t = Timer(timeInterval: 0.8, repeats: false) { _ in MainActor.assumeIsolated { m.value.cancelTracking() } }
                RunLoop.main.add(t, forMode: .common)
            }
            menu.popUp(positioning: item, at: NSPoint(x: row.bounds.midX, y: row.bounds.midY), in: row)
            return
        }
        let floor = e.key.hasPrefix("rightclick/floor/")
        guard let pi = floor ? r.scene.groundPart : rightClickPart(d), pi >= 0, let menu = d.partMenu(pi) else { return }
        let id = String(e.key.split(separator: "/").last ?? "")
        let item = menu.items.first { $0.identifier?.rawValue == id }
        var at = NSPoint(x: vp.bounds.midX, y: vp.bounds.midY)
        if !floor, pi < d.partBoxes.count, let b = d.partBoxes[pi], let p = d.stagePoint((b.mn + b.mx) / 2) { at = p }
        if floor, let c = vp.camera, let p = d.stagePoint(SIMD3(c.target.x, d.groundY, c.target.z)) { at = p }
        lastMenu = (menu.items.map(\.title), item?.title ?? "", pi)
        lastNote = "\(e.place) › \(e.name)"
        if TestScript.path != nil {
            let m = Unchecked(menu), t = Timer(timeInterval: 0.8, repeats: false) { _ in MainActor.assumeIsolated { m.value.cancelTracking() } }
            RunLoop.main.add(t, forMode: .common)
        }
        menu.popUp(positioning: item, at: at, in: vp)
    }

    // MARK: showing

    /// Opens the control's host, opens the fold or drawer holding it, scrolls it into view and rings it. A control
    /// shown only while a feature is on rings the switch that turns it on.
    /// The line the last show said (a control shown only while a feature is on); scripts read it.
    static var lastNote: String?

    static func show(_ key: String) {
        guard let e = entry(key), let h = Host(rawValue: e.host), let d = Document.helpDocument else { return }
        d.windowControllers.first?.window?.makeKeyAndOrderFront(nil)
        if h == .rightclick { showRightClick(e, d); return }
        if !Document.mutated("findNoOpen") { open(h, d) }
        guard let root = live(h, d) else {
            if h == .animation, !d.animDoesMove { return }   // opening it said what is missing
            d.viewport?.flash("“\(e.name)” is in \(h.title), which can’t open while the stage is busy", seconds: 4)
            return
        }
        var count: [String: Int] = [:]
        let found = walk(root).first { f in
            let n = count[f.name, default: 0]; count[f.name] = n + 1
            return "\(h.rawValue)/\(f.name)#\(n)" == key
        }
        guard let v = found?.view else { return }
        var target = v, note: String?
        if h == .window && !Document.mutated("findNoOpen") { (target, note) = d.revealControl(v, name: e.name) }
        target.window?.contentView?.layoutSubtreeIfNeeded()
        target.scrollToVisible(target.bounds)
        Ring.ring(target, name: e.name)
        lastNote = note
        if let note { d.viewport?.flash(note, seconds: 4) }
    }
}

/// The Help menu's search field asks this for controls (macOS adds the menu commands and the Help Book's topics
/// itself). The system may ask off the main thread: search and titles read only the stored snapshot.
final class ControlSearch: NSObject, NSUserInterfaceItemSearching, @unchecked Sendable {
    static let shared = ControlSearch()

    func searchForItems(withSearch searchString: String, resultLimit: Int, matchedItemHandler handleMatchedItems: @escaping ([Any]) -> Void) {
        if Thread.isMainThread { MainActor.assumeIsolated { ControlIndex.refreshIfStale() } }
        else { DispatchQueue.main.async { MainActor.assumeIsolated { ControlIndex.refreshIfStale() } } }
        handleMatchedItems(ControlIndex.search(searchString).prefix(max(0, resultLimit)).map(\.key))
    }

    func localizedTitles(forItem item: Any) -> [String] {
        (item as? String).flatMap(ControlIndex.entry).map { [$0.title] } ?? []
    }

    func performAction(forItem item: Any) {
        guard let key = item as? String else { return }
        DispatchQueue.main.async { MainActor.assumeIsolated { ControlIndex.show(key) } }
    }
}

extension Document {
    /// Where a window control lives, as a person names it.
    func helpArea(of v: NSView) -> String {
        func inside(_ a: NSView?) -> Bool { a.map { v === $0 || v.isDescendant(of: $0) } ?? false }
        if inside(envDrawer) { return "Environment" }
        if inside(drawer) { return "Materials" }
        if inside(editor) { return "Editor" }
        if inside(batchDrawer) { return "Batch" }
        guard let vp = viewport else { return "" }
        if inside(vp.parts) { return "Parts" }
        if inside(vp.controls) { return "Main panel" }
        return ""
    }

    /// Opens what holds a window control (the main panel, SCENE / VIEW, LOOK / ANIMATION, a look fold, a sidebar
    /// tab, the Light Rig, PARTS). A control still hidden after that shows only while a feature is on: its switch is
    /// returned to ring instead, with a line saying so.
    func revealControl(_ v: NSView, name: String) -> (NSView, String?) {
        guard let vp = viewport else { return (v, nil) }
        func inside(_ a: NSView?) -> Bool { a.map { v === $0 || v.isDescendant(of: $0) } ?? false }
        let c = vp.controls
        if inside(c) && c.isCollapsed { c.setCollapsed(false) }
        for (i, box) in [c.sceneBox, c.viewBox].enumerated() where inside(box) && box.isHidden { c.setDrawer(i, true) }
        if !c.lookOpen && inside(c.lookDrawer) { c.setLookOpen(true) }
        if !c.animOpen && inside(c.animBox) { c.setAnimationOpen(true) }
        let lk = c.look
        for (i, rows) in [lk.styleRows, lk.cameraRows, [lk.exposure], lk.imageRows].enumerated()
        where !lk.open[i] && rows.contains(where: inside) { lk.setOpen(i, true) }
        for (i, dr) in ([envDrawer, drawer, editor, batchDrawer] as [NSView?]).enumerated() where inside(dr) {
            if dr?.isHidden == true || sidebarCollapsed { showTab(i) }
        }
        if let rig = envDrawer?.rig, inside(rig.body), rig.body.isHidden { rig.setOpen(true) }
        if inside(vp.parts) && vp.parts.isCollapsed { vp.parts.setCollapsed(false) }
        guard v.isHiddenOrHasHiddenAncestor else { return (v, nil) }
        let doors: [(NSView, NSButton, String)] = [(c.explodre, c.explodreButton, "Explodre"), (c.moods, c.moodsButton, "Moods"), (c.looks, c.looksButton, "Looks"), (c.sectionRow, c.sectionButton, "Section")]
        if let (_, door, feature) = doors.first(where: { inside($0.0) }), !door.isHiddenOrHasHiddenAncestor {
            return (door, "“\(name)” shows while \(feature) is on")
        }
        var a = v.superview
        while let x = a, x.isHiddenOrHasHiddenAncestor { a = x.superview }
        return (a ?? v, "“\(name)” shows when it applies to what’s on the stage")
    }
}
