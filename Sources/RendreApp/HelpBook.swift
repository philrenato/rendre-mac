import AppKit

/// Rendre Help as an Apple Help Book. `scripts/make_app.sh` runs the app with `--write-help-book <dir>` to write one
/// page per HelpTopics topic plus index.html into Rendre.help, then indexes it with hiutil; the Help menu's search
/// field lists the book's pages beside the menu commands. A page's command links (`rendre-help://menu/<item id>`)
/// open that command's menu with it highlighted (MenuPointer); its Show Me link (`rendre-help://show/<control>`)
/// rings the control (Ring). Help Viewer hands the links to Rendre through LaunchServices (CFBundleURLTypes).
@MainActor
enum HelpBook {
    static let bookName = "design.renato.rendre.help"
    static let scheme = "rendre-help"
    static let title = "Rendre Help"
    /// Set when Help › Rendre Help asked the system to show the book (a script reads it).
    static var openedAt: Date?

    static func register() { NSHelpManager.shared.registerBooks(in: .main) }

    static func show() {
        openedAt = Date()
        NSHelpManager.shared.openHelpAnchor("index", inBook: bookName)
    }

    // MARK: pages

    private static func esc(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }

    private static let style = """
    <style>
    :root { color-scheme: light dark; }
    body { font: 13px/1.5 -apple-system, sans-serif; margin: 28px 32px; max-width: 560px; }
    h1 { font-size: 20px; font-weight: 600; margin: 0 0 12px; }
    ul { padding-left: 18px; } li { margin: 4px 0; }
    a { color: LinkText; text-decoration: none; } a:hover { text-decoration: underline; }
    .key { color: GrayText; margin-left: 6px; }
    .back { font-size: 12px; margin-bottom: 18px; display: block; }
    </style>
    """

    private static func head(_ title: String, description: String, keywords: [String], appleTitle: Bool = false) -> String {
        """
        <!DOCTYPE html>
        <html lang="en"><head><meta charset="utf-8">
        <title>\(esc(title))</title>
        \(appleTitle ? "<meta name=\"AppleTitle\" content=\"\(esc(Self.title))\">\n" : "")<meta name="description" content="\(esc(description))">
        <meta name="keywords" content="\(esc(keywords.joined(separator: ", ")))">
        \(style)
        </head>
        """
    }

    static func page(_ t: HelpTopic) -> String {
        var cmds = ""
        for id in t.commands {
            guard let it = MainMenu.item(id: id) else { continue }
            let key = MainMenu.keyLabel(it)
            cmds += "<li><a href=\"\(scheme)://menu/\(id)\">\(esc(MainMenu.path(of: it).joined(separator: " › ")))</a>"
                + (key.isEmpty ? "" : "<span class=\"key\">\(esc(key))</span>") + "</li>\n"
        }
        let showMe = t.control.map { "<p><a href=\"\(scheme)://show/\($0)\">Show me in the window</a></p>\n" } ?? ""
        return head(t.title, description: t.text, keywords: t.aliases) + """
        <body><a name="\(t.id)"></a>
        <a class="back" href="index.html">\(esc(title))</a>
        <h1>\(esc(t.title))</h1>
        <p>\(esc(t.text))</p>
        \(cmds.isEmpty ? "" : "<p>Show in Menu:</p>\n<ul>\n\(cmds)</ul>\n")\(showMe)</body></html>

        """
    }

    static func index() -> String {
        let rows = HelpTopics.all.map { "<li><a href=\"\($0.id).html\">\(esc($0.title))</a></li>" }.joined(separator: "\n")
        return head(title, description: "Rendre renders product images on the Mac's GPU.", keywords: ["rendre", "help"], appleTitle: true) + """
        <body><a name="index"></a>
        <h1>\(esc(title))</h1>
        <ul>
        \(rows)
        </ul>
        </body></html>

        """
    }

    /// Writes index.html and one `<topic id>.html` per topic into `dir` (the book's en.lproj).
    static func write(to dir: URL) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try index().write(to: dir.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)
        for t in HelpTopics.all {
            try page(t).write(to: dir.appendingPathComponent("\(t.id).html"), atomically: true, encoding: .utf8)
        }
    }

    // MARK: links

    /// A `rendre-help://` link from a book page. Rendre asks to come forward and acts at once: MenuPointer brings the
    /// document window forward itself, and LaunchServices activates Rendre when Help hands it the link.
    @discardableResult
    static func open(_ url: URL) -> Bool {
        guard url.scheme == scheme, let kind = url.host, ["menu", "show"].contains(kind) else { return false }
        NSApp.activate()
        let arg = String(url.path.drop { $0 == "/" })
        if kind == "menu" {
            guard var it = MainMenu.item(id: arg) else { return false }
            if Document.mutated("helpPointWrong") { it = MainMenu.item(id: "app.about") ?? it }
            MenuPointer.point(at: it)
        } else if let d = Document.helpDocument {
            d.window?.makeKeyAndOrderFront(nil)
            if let v = d.helpControl(arg) { Ring.ring(v, name: arg) }
        }
        return true
    }
}
