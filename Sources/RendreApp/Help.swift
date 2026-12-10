import AppKit
import ApplicationServices

// MARK: - Show in Menu

/// Points at a menu-bar command the way the Help menu's search does: the command's menu opens under its title in the
/// menu bar and the command is drawn highlighted with an arrow beside it. A command inside a submenu points at the
/// submenu's item, which names the command. The document window comes forward first, so the menu validates against it.
@MainActor
enum MenuPointer {
    struct Record { var path: [String]; var pointed: String; var opened: Bool; var drawn: Bool; var at: NSPoint; var shot: String? }
    static var last: Record?
    /// Script runs: the menu closes itself after this many seconds, and is captured to `scriptShotPath` first.
    static var scriptHold: Double = 0.8
    static var scriptShotPath: String?

    static func point(at item: NSMenuItem) {
        var chain = [item]
        while let m = chain.last?.menu, let sup = m.supermenu, let host = sup.items.first(where: { $0.submenu === m }) { chain.append(host) }
        guard chain.count >= 2, let topMenu = chain.last?.submenu, let topTitle = chain.last?.title else { return }
        let row = chain[chain.count - 2]
        if let d = Document.helpDocument { d.window?.makeKeyAndOrderFront(nil) }
        topMenu.update()
        let width = max(topMenu.size.width, 220)
        let view = PointerItemView(item: row, detail: chain.count > 2 ? item.title : nil, width: width)
        let original = row.view
        row.view = view
        let at = menuOrigin(topTitle)
        final class Box: @unchecked Sendable { var rec: Record; weak var menu: NSMenu?; init(_ r: Record) { rec = r } }
        let box = Box(Record(path: MainMenu.path(of: item), pointed: row.title, opened: false, drawn: false, at: at, shot: nil))
        let menuID = ObjectIdentifier(topMenu)
        box.menu = topMenu
        let began = NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: nil) { n in
            if let m = n.object as AnyObject?, ObjectIdentifier(m) == menuID { box.rec.opened = true }
        }
        let pulse = Timer(timeInterval: 0.45, repeats: true) { _ in MainActor.assumeIsolated { view.bright.toggle() } }
        RunLoop.main.add(pulse, forMode: .common)
        var closer: Timer?
        if TestScript.path != nil {
            let shotPath = scriptShotPath
            closer = Timer(timeInterval: scriptHold, repeats: false) { _ in
                MainActor.assumeIsolated {
                    if let p = shotPath {
                        let H = NSScreen.screens.first?.frame.height ?? 0
                        let r = NSRect(x: at.x - 20, y: H - at.y - 30, width: width + 80, height: (box.menu?.size.height ?? 400) + 60)
                        let pr = Process()
                        pr.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                        pr.arguments = ["-x", "-R\(Int(r.minX)),\(Int(r.minY)),\(Int(r.width)),\(Int(r.height))", p]
                        if (try? pr.run()) != nil { pr.waitUntilExit(); box.rec.shot = p }
                    }
                    box.menu?.cancelTracking()
                }
            }
            RunLoop.main.add(closer!, forMode: .common)
        }
        topMenu.popUp(positioning: nil, at: at, in: nil)
        pulse.invalidate(); closer?.invalidate()
        NotificationCenter.default.removeObserver(began)
        box.rec.drawn = view.drawCount > 0
        row.view = original
        last = box.rec
        if view.clicked, let act = item.action { NSApp.sendAction(act, to: item.target, from: item) }
    }

    /// The top-left of the menu a menu-bar title drops: its frame as Accessibility reports it, else the titles laid
    /// out from the left of the menu bar in the menu-bar font.
    static func menuOrigin(_ title: String) -> NSPoint {
        let main = NSScreen.screens.first
        let screen = main?.frame ?? .zero
        // the visible frame stops at the menu bar's real bottom, which sits lower than menuBarHeight on a notched display
        let barBottom = min(main?.visibleFrame.maxY ?? screen.maxY, screen.maxY - NSApp.mainMenu!.menuBarHeight)
        if let f = axMenuBarFrame(title) { return NSPoint(x: f.minX, y: screen.maxY - f.maxY) }
        var x = screen.minX + 44
        for it in NSApp.mainMenu?.items ?? [] {
            if it.title == title { return NSPoint(x: x, y: barBottom) }
            let font = it === NSApp.mainMenu?.items.first ? NSFont.boldSystemFont(ofSize: NSFont.systemFontSize) : NSFont.menuBarFont(ofSize: 0)
            x += (it.title as NSString).size(withAttributes: [.font: font]).width + 20
        }
        return NSPoint(x: x, y: barBottom)
    }

    /// The menu-bar title's frame in screen coordinates with a top-left origin, when this process may read its own
    /// Accessibility tree.
    static func axMenuBarFrame(_ title: String) -> NSRect? {
        let app = AXUIElementCreateApplication(getpid())
        AXUIElementSetMessagingTimeout(app, 0.25)
        var bar: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXMenuBarAttribute as CFString, &bar) == .success, let barEl = bar,
              CFGetTypeID(barEl) == AXUIElementGetTypeID() else { return nil }
        var kids: CFTypeRef?
        guard AXUIElementCopyAttributeValue(barEl as! AXUIElement, kAXChildrenAttribute as CFString, &kids) == .success,
              let list = kids as? [AXUIElement] else { return nil }
        for el in list {
            var t: CFTypeRef?
            guard AXUIElementCopyAttributeValue(el, kAXTitleAttribute as CFString, &t) == .success, t as? String == title else { continue }
            var pv: CFTypeRef?, sv: CFTypeRef?
            guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &pv) == .success,
                  AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sv) == .success else { return nil }
            var p = CGPoint.zero, s = CGSize.zero
            AXValueGetValue(pv as! AXValue, .cgPoint, &p); AXValueGetValue(sv as! AXValue, .cgSize, &s)
            return s.width > 0 ? NSRect(origin: p, size: s) : nil
        }
        return nil
    }
}

/// The pointed-at row while its menu is open: the selection color, the title and key equivalent in white, and an
/// arrow at the trailing edge. A click on it chooses the command.
final class PointerItemView: NSView {
    let title: String, key: String, detail: String?
    var bright = true { didSet { needsDisplay = true } }
    private(set) var drawCount = 0
    private(set) var clicked = false

    @MainActor init(item: NSMenuItem, detail: String?, width: CGFloat) {
        title = item.title; key = MainMenu.keyLabel(item); self.detail = detail
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: 24))
    }
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirty: NSRect) {
        drawCount += 1
        let box = bounds.insetBy(dx: 5, dy: 1)
        NSColor.selectedContentBackgroundColor.withAlphaComponent(bright ? 1 : 0.6).setFill()
        NSBezierPath(roundedRect: box, xRadius: 5, yRadius: 5).fill()
        let font = NSFont.menuFont(ofSize: 0)
        let a: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.white]
        let t = detail.map { "\(title) ▸ \($0)" } ?? title
        let h = (t as NSString).size(withAttributes: a).height
        (t as NSString).draw(at: NSPoint(x: 20, y: (bounds.height - h) / 2), withAttributes: a)
        let arrow = NSImage(systemSymbolName: "arrowtriangle.left.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 10, weight: .bold).applying(.init(paletteColors: [.white])))
        let ax = bounds.maxX - 24
        arrow?.draw(in: NSRect(x: ax, y: (bounds.height - 12) / 2, width: 12, height: 12))
        if !key.isEmpty {
            let kw = (key as NSString).size(withAttributes: a).width
            (key as NSString).draw(at: NSPoint(x: ax - 8 - kw, y: (bounds.height - h) / 2), withAttributes: a)
        }
    }

    override func mouseUp(with e: NSEvent) {
        clicked = true
        enclosingMenuItem?.menu?.cancelTracking()
    }
}

// MARK: - Show Me

/// A pulsing accent outline around a control, drawn above it in its window for a few seconds; it never takes a click.
@MainActor
enum Ring {
    struct Record { var name: String; var frame: NSRect; var onScreen: Bool }
    static var last: Record?
    private static weak var current: NSView?

    static func ring(_ v: NSView, name: String) {
        guard let cv = v.window?.contentView else { return }
        current?.removeFromSuperview()
        let f = v.convert(v.bounds, to: cv).insetBy(dx: -5, dy: -5)
        let r = RingView(frame: f)
        cv.addSubview(r, positioned: .above, relativeTo: nil)
        current = r
        let mid = NSPoint(x: f.midX, y: f.midY)
        let hit = cv.hitTest(cv.superview?.convert(mid, from: cv) ?? mid)
        let onScreen = !v.isHiddenOrHasHiddenAncestor && cv.bounds.contains(mid) && (hit.map { $0 === v || $0.isDescendant(of: v) || v.isDescendant(of: $0) } ?? false)
        last = Record(name: name, frame: f, onScreen: onScreen)
        for k in 1 ... 10 {
            Timer.scheduledTimer(withTimeInterval: 0.3 * Double(k), repeats: false) { _ in
                MainActor.assumeIsolated {
                    r.alphaValue = k % 2 == 0 ? 1 : 0.35
                    if k == 10 { r.removeFromSuperview() }
                }
            }
        }
    }
}

final class RingView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirty: NSRect) {
        NSColor.controlAccentColor.setStroke()
        let p = NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 2), xRadius: 8, yRadius: 8)
        p.lineWidth = 3
        p.stroke()
    }
}

extension Document {
    /// The document Help acts on: the current one, else the frontmost open.
    @MainActor static var helpDocument: Document? {
        (NSDocumentController.shared.currentDocument as? Document) ?? NSDocumentController.shared.documents.last as? Document
    }

    /// The on-screen control a Help topic names, its drawer or fold opened first so it shows.
    func helpControl(_ name: String) -> NSView? {
        guard let vp = viewport else { return nil }
        switch name {
        case "nav": return vp.navViews.first?.superview
        case "nav.gumball": return vp.gumballButton
        case "look.angles", "look.shift":
            if !vp.controls.look.open[4] { vp.controls.look.setOpen(4, true) }
            return name == "look.angles" ? vp.controls.look.angles : vp.controls.look.shiftV
        case "look.quality":
            if !vp.controls.lookOpen { vp.controls.setLookOpen(true) }
            if !vp.controls.look.open[0] { vp.controls.look.setOpen(0, true) }
            return vp.controls.look.quality
        case "look.advancedFold":
            if !vp.controls.lookOpen { vp.controls.setLookOpen(true) }
            return vp.controls.look.advancedFold
        case "look.styleFold":
            if !vp.controls.lookOpen { vp.controls.setLookOpen(true) }
            if !vp.controls.look.open[3] { vp.controls.look.setOpen(3, true) }
            return vp.controls.look.styleFold
        case "parts":
            if vp.parts.isCollapsed { vp.parts.setCollapsed(false) }
            return vp.parts
        case "tab.environment": return tabs?.tabViews[0]
        case "tab.materials": return tabs?.tabViews[1]
        case "tab.editor": return tabs?.tabViews[2]
        case "editor.pattern":
            // the Pattern menu when a part's editor shows it, else the editor tab
            showTab(2)
            if let r = editor?.patternRow, editorPart >= 0, !r.isHidden { r.scrollToVisible(r.bounds); return r.popup }
            return tabs?.tabViews[2]
        case "tab.batch": return tabs?.tabViews[3]
        case "env.rot":
            showTab(0)
            return envDrawer?.sliderControl("rot")?.superview
        case "rig.add", "rig.light", "rig.highlight":
            showTab(0)
            envDrawer?.rig.setOpen(true)
            guard let rig = envDrawer?.rig else { return nil }
            if name == "rig.light", let r = rig.rows.first { r.scrollToVisible(r.bounds); return r }
            if name == "rig.highlight" { rig.highlightButton.scrollToVisible(rig.highlightButton.bounds); return rig.highlightButton }
            rig.addButton.scrollToVisible(rig.addButton.bounds)
            return rig.addButton
        default:
            let c = vp.controls
            if c.isCollapsed { c.setCollapsed(false) }
            if name == "stage.collapse" { return c.collapseButton }
            let look: [String: NSButton] = ["stage.ab": c.abButton, "stage.lens": c.lensButton, "stage.moods": c.moodsButton, "stage.looks": c.looksButton, "stage.explodre": c.explodreButton, "stage.shots": c.shotsButton, "stage.film": c.filmButton, "stage.motion": c.motionButton,
                                            "stage.turntable": c.turnButton]
            if let b = look[name] {
                if b.isDescendant(of: c.animBox) { if !c.animOpen { c.setAnimationOpen(true) } } else if !c.lookOpen { c.setLookOpen(true) }
                return b
            }
            if name == "stage.animation" { if !c.animOpen { c.setAnimationOpen(true) }; return c.animBox.playButton }
            let rest: [String: NSView] = ["stage.import": c.importButton, "stage.addToScene": c.addToSceneBox, "stage.modelSize": c.sceneSize, "stage.clear": c.clearButton, "stage.fili": c.filiBox,
                                          "stage.render": c.renderButton, "stage.renderAnimation": c.animRenderButton, "stage.export": c.exportButton]
            // a row in a folded SCENE or VIEW opens its drawer first
            if let v = rest[name] { for (i, box) in [c.sceneBox, c.viewBox].enumerated() where v.isDescendant(of: box) && box.isHidden { c.setDrawer(i, true) } }
            return rest[name]
        }
    }
}
