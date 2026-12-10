import AppKit

// AboutCredits.swift: the renato.design suite's About panel with credits (standard: coherence/ABOUT_CREDITS_STANDARD.md).
// One self-contained AppKit file with no app-specific code: copy it into an app as it is, build an `AboutCredits` and call
// `AboutCreditsPanel.show(_:)` from the About menu item. Shows the icon, name, version line, one-line description,
// "By Phil Renato", "Built with Claude, by Anthropic", the app's page, an "Open-source licenses" button and the copyright
// line. The panel and the licenses window float, never run modally and let the app's other windows stay usable.

/// What an app tells the panel. `licensesBundlePath` is the OpenSourceLicenses.json the build wrote into the app.
public struct AboutCredits {
    public var name: String
    public var version: String
    public var description: String
    public var appURL: URL?
    public var licensesBundlePath: String?
    public var icon: NSImage? = nil
    /// Dark appearance for apps whose chrome is dark.
    public var dark = false
    public var floating = true
    public var copyright = "© 2026 Phil Renato"
    public var authorURL = URL(string: "https://renato.design")!
    public var claudeURL = URL(string: "https://www.anthropic.com/claude")!
    /// A gate's red: components the licenses window drops.
    public var licensesFilter: ((OpenSourceLicenses.Component) -> Bool)? = nil

    public init(name: String, version: String, description: String, appURL: URL?, licensesBundlePath: String?) {
        self.name = name; self.version = version; self.description = description
        self.appURL = appURL; self.licensesBundlePath = licensesBundlePath
    }

    /// "r00000-487 (202612051509)": CFBundleShortVersionString and CFBundleVersion.
    public static func bundleVersion(_ b: Bundle = .main) -> String {
        let info = b.infoDictionary ?? [:]
        guard let v = info["CFBundleShortVersionString"] as? String else { return "development build" }
        guard let n = info["CFBundleVersion"] as? String, n != v else { return v }
        return "\(v) (\(n))"
    }
}

/// The licenses data the build writes (scripts/make_licenses_bundle.py).
public struct OpenSourceLicenses: Decodable {
    public struct Text: Decodable { public var title: String; public var text: String }
    public struct Component: Decodable {
        public var name: String, notices: String, version: String, license: String, copyright: String, url: String, notes: String
        public var texts: [Text]
    }
    public var components: [Component]
    public var own: [Text]

    public static func load(_ path: String?) -> OpenSourceLicenses? {
        guard let path, let d = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return nil }
        return try? JSONDecoder().decode(OpenSourceLicenses.self, from: d)
    }
}

@MainActor
public enum AboutCreditsPanel {
    private static var panel: NSPanel?
    private static var credits: AboutCredits?
    /// The level the panel was given at opening (a script run pushes every window behind, so the live level proves nothing).
    private static var openedLevel = NSWindow.Level.normal

    public static func show(_ c: AboutCredits) {
        if let p = panel, p.isVisible { p.makeKeyAndOrderFront(nil); return }
        credits = c
        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 360, height: 300), styleMask: [.titled, .closable],
                        backing: .buffered, defer: false)
        p.title = "About \(c.name)"
        p.isFloatingPanel = c.floating
        p.level = c.floating ? .floating : .normal
        openedLevel = p.level
        p.hidesOnDeactivate = false
        p.becomesKeyOnlyIfNeeded = false
        p.isReleasedWhenClosed = false
        if c.dark { p.appearance = NSAppearance(named: .darkAqua) }

        func label(_ s: String, size: CGFloat, weight: NSFont.Weight = .regular, color: NSColor = .labelColor, id: String) -> NSTextField {
            let f = NSTextField(labelWithString: s)
            f.font = .systemFont(ofSize: size, weight: weight); f.textColor = color
            f.alignment = .center; f.lineBreakMode = .byWordWrapping; f.maximumNumberOfLines = 0
            f.preferredMaxLayoutWidth = 300; f.isSelectable = true
            f.identifier = NSUserInterfaceItemIdentifier(id)
            return f
        }
        func link(_ s: String, _ url: URL, id: String) -> NSTextField {
            let f = NSTextField(labelWithAttributedString: NSAttributedString(string: s, attributes: [
                .font: NSFont.systemFont(ofSize: 12), .link: url, .foregroundColor: NSColor.linkColor,
                .underlineStyle: NSUnderlineStyle.single.rawValue]))
            f.allowsEditingTextAttributes = true; f.isSelectable = true; f.alignment = .center
            f.identifier = NSUserInterfaceItemIdentifier(id)
            return f
        }
        func button(_ title: String, id: String, plain: Bool = false, _ action: @escaping @MainActor () -> Void) -> NSButton {
            let b = ActionButton(title: title, action: action)
            b.identifier = NSUserInterfaceItemIdentifier(id)
            if plain {
                b.isBordered = false
                b.attributedTitle = NSAttributedString(string: title, attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.linkColor])
            } else { b.bezelStyle = .rounded }
            return b
        }

        let icon = NSImageView(image: c.icon ?? NSApp.applicationIconImage)
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.widthAnchor.constraint(equalToConstant: 72).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 72).isActive = true
        icon.identifier = NSUserInterfaceItemIdentifier("about.icon")

        var views: [NSView] = [icon,
            label(c.name, size: 20, weight: .semibold, id: "about.name"),
            label(c.version, size: 11, color: .quietText, id: "about.version"),
            label(c.description, size: 12, id: "about.description"),
            link("By Phil Renato", c.authorURL, id: "about.author"),
            link("Built with Claude, by Anthropic", c.claudeURL, id: "about.claude")]
        if let u = c.appURL { views.append(link(u.host.map { $0 + u.path } ?? u.absoluteString, u, id: "about.app")) }
        let licenses = OpenSourceLicenses.load(c.licensesBundlePath)
        views.append(button("Open-source licenses", id: "about.licenses") { LicensesPanel.show(c) })
        let foot = NSStackView(views: [label(c.copyright, size: 10, color: .quietText, id: "about.copyright")]
            + (licenses?.own ?? []).map { t in button(t.title, id: "about.own." + t.title.lowercased(), plain: true) { LicensesPanel.showText(t, c) } })
        foot.orientation = .horizontal; foot.spacing = 8
        views.append(foot)

        let stack = NSStackView(views: views)
        stack.orientation = .vertical; stack.alignment = .centerX; stack.spacing = 6
        stack.setCustomSpacing(12, after: icon); stack.setCustomSpacing(10, after: views[3]); stack.setCustomSpacing(12, after: views[views.count - 2])
        stack.edgeInsets = NSEdgeInsets(top: 24, left: 30, bottom: 18, right: 30)
        stack.identifier = NSUserInterfaceItemIdentifier("about.stack")
        p.contentView = stack
        stack.layoutSubtreeIfNeeded()
        p.setContentSize(NSSize(width: 360, height: stack.fittingSize.height))
        p.center()
        p.makeKeyAndOrderFront(nil)
        panel = p
    }

    public static func close() { panel?.close() }
    /// For gates and screenshots.
    public static var window: NSWindow? { panel }

    /// For gates: how the panel stands and what it shows.
    public static func state() -> [String: Any] {
        guard let p = panel else { return ["open": false] }
        var lines: [String: Any] = [:]
        func walk(_ v: NSView) {
            if let id = v.identifier?.rawValue, id.hasPrefix("about.") {
                if let f = v as? NSTextField {
                    var e: [String: Any] = ["text": f.stringValue]
                    if f.attributedStringValue.length > 0, let l = f.attributedStringValue.attribute(.link, at: 0, effectiveRange: nil) {
                        e["link"] = (l as? URL)?.absoluteString ?? "\(l)"
                    }
                    lines[id] = e
                } else if let b = v as? NSButton { lines[id] = ["text": b.title, "button": true] }
                else { lines[id] = ["view": true] }
            }
            v.subviews.forEach(walk)
        }
        if let c = p.contentView { walk(c) }
        return ["open": p.isVisible, "title": p.title, "floating": p.isFloatingPanel, "level": openedLevel.rawValue,
                "floatingLevel": NSWindow.Level.floating.rawValue, "modal": NSApp.modalWindow === p || NSApp.modalWindow != nil,
                "resizable": p.styleMask.contains(.resizable), "isPanel": true, "lines": lines,
                "appearance": p.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua])?.rawValue ?? "-",
                "frame": [p.frame.origin.x, p.frame.origin.y, p.frame.width, p.frame.height]]
    }

    /// For gates: the About button's click path.
    public static func press(_ id: String) -> Bool {
        func find(_ v: NSView) -> NSButton? {
            if let b = v as? NSButton, b.identifier?.rawValue == id { return b }
            for s in v.subviews { if let b = find(s) { return b } }
            return nil
        }
        guard let c = panel?.contentView, let b = find(c) else { return false }
        b.performClick(nil)
        return true
    }
}

@MainActor
private final class ActionButton: NSButton {
    private let handler: @MainActor () -> Void
    init(title: String, action: @escaping @MainActor () -> Void) {
        handler = action
        super.init(frame: .zero)
        self.title = title
        target = self; self.action = #selector(fire)
    }
    required init?(coder: NSCoder) { fatalError() }
    @objc private func fire() { handler() }
}

/// The read-only, scrollable license list (and one text on its own, for the app's License and Disclaimer).
@MainActor
public enum LicensesPanel {
    private static var panels: [String: NSPanel] = [:]
    private static var shown: OpenSourceLicenses?

    public static func show(_ c: AboutCredits) {
        guard var doc = OpenSourceLicenses.load(c.licensesBundlePath) else {
            present(key: "licenses", title: "Open-source licenses", c, NSAttributedString(string: "The license list is not in this build."))
            return
        }
        if let keep = c.licensesFilter { doc.components = doc.components.filter(keep) }
        shown = doc
        present(key: "licenses", title: "\(c.name): open-source licenses", c, attributed(doc))
    }

    public static func showText(_ t: OpenSourceLicenses.Text, _ c: AboutCredits) {
        present(key: "text." + t.title, title: "\(c.name): \(t.title)", c, NSAttributedString(string: t.text, attributes: body))
    }

    private static let body: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedSystemFont(ofSize: 10, weight: .regular), .foregroundColor: NSColor.labelColor]

    static func attributed(_ d: OpenSourceLicenses) -> NSAttributedString {
        let out = NSMutableAttributedString()
        func add(_ s: String, _ a: [NSAttributedString.Key: Any]) { out.append(NSAttributedString(string: s, attributes: a)) }
        let sub: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.labelColor]
        let dim: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.quietText]
        for (i, c) in d.components.enumerated() {
            if i > 0 { add("\n\n", sub) }
            add(c.name + (c.version.isEmpty ? "" : " " + c.version) + "\n", [.font: NSFont.systemFont(ofSize: 14, weight: .semibold), .foregroundColor: NSColor.labelColor])
            add(c.license + "\n", sub)
            if !c.copyright.isEmpty { add(c.copyright + "\n", dim) }
            if let u = URL(string: c.url), !c.url.isEmpty { add(c.url + "\n", [.font: NSFont.systemFont(ofSize: 11), .link: u]) }
            if !c.notes.isEmpty { add(c.notes + "\n", dim) }
            for t in c.texts { add("\n" + t.title + "\n", [.font: NSFont.systemFont(ofSize: 11, weight: .medium), .foregroundColor: NSColor.labelColor]); add(t.text + "\n", body) }
        }
        return out
    }

    private static func present(key: String, title: String, _ c: AboutCredits, _ text: NSAttributedString) {
        if let p = panels[key] {
            p.title = title
            ((p.contentView as? NSScrollView)?.documentView as? NSTextView)?.textStorage?.setAttributedString(text)
            p.makeKeyAndOrderFront(nil); return
        }
        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 620, height: 520), styleMask: [.titled, .closable, .resizable],
                        backing: .buffered, defer: false)
        p.title = title
        p.isFloatingPanel = c.floating; p.level = c.floating ? .floating : .normal
        p.hidesOnDeactivate = false; p.isReleasedWhenClosed = false
        if c.dark { p.appearance = NSAppearance(named: .darkAqua) }
        let tv = NSTextView(frame: NSRect(x: 0, y: 0, width: 620, height: 520))
        tv.isEditable = false; tv.isSelectable = true; tv.isRichText = true
        tv.textContainerInset = NSSize(width: 14, height: 12)
        tv.isVerticallyResizable = true; tv.isHorizontallyResizable = false
        tv.autoresizingMask = [.width]
        tv.textContainer?.widthTracksTextView = true
        tv.drawsBackground = false
        tv.identifier = NSUserInterfaceItemIdentifier("licenses.text")
        tv.textStorage?.setAttributedString(text)
        let sv = NSScrollView(frame: tv.frame)
        sv.hasVerticalScroller = true; sv.documentView = tv; sv.drawsBackground = true
        sv.backgroundColor = .textBackgroundColor
        p.contentView = sv
        p.center()
        p.makeKeyAndOrderFront(nil)
        tv.scrollToBeginningOfDocument(nil)
        panels[key] = p
    }

    public static func close() { panels.values.forEach { $0.close() } }
    public static var window: NSWindow? { panels["licenses"] }

    /// For gates: the license window's state, the components it lists and its text.
    public static func state() -> [String: Any] {
        guard let p = panels["licenses"] else { return ["open": false] }
        let tv = (p.contentView as? NSScrollView)?.documentView as? NSTextView
        return ["open": p.isVisible, "title": p.title, "floating": p.isFloatingPanel, "level": p.level.rawValue,
                "modal": NSApp.modalWindow != nil, "editable": tv?.isEditable ?? true, "isPanel": true,
                "scrollable": ((p.contentView as? NSScrollView)?.hasVerticalScroller ?? false),
                "components": shown?.components.map(\.notices) ?? [], "names": shown?.components.map(\.name) ?? [],
                "textLength": tv?.string.count ?? 0,
                "textsShown": shown.map { d in d.components.allSatisfy { c in c.texts.allSatisfy { t in tv?.string.contains(String(t.text.prefix(80))) ?? false } } } ?? false]
    }
}
