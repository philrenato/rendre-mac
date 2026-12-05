import AppKit
import CoreText

/// The Rendre wordmark and the build pill in the window's title bar, where the web keeps them in its top bar
/// (#rendreMark, #ver): Syne Bold, "Ren" in ink and "dre" in the accent, letter-spacing −0.03 em. The web's undo,
/// redo, Help and Settings buttons beside it are the Edit menu, the Help menu and Rendre › Preferences… here.
@MainActor
enum Wordmark {
    /// Syne Bold from the web edition's vendored woff2 (SIL OFL 1.1; NOTICES.txt), nil when the file is missing.
    static let font: NSFont? = {
        guard let d = try? Data(contentsOf: AppPaths.wordmarkFont),
              let descs = CTFontManagerCreateFontDescriptorsFromData(d as CFData) as? [CTFontDescriptor], let f = descs.first else { return nil }
        return CTFontCreateWithFontDescriptor(f, 19, nil) as NSFont
    }()

    static let ink = NSColor(name: nil) { a in
        a.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(srgbRed: 0xf3 / 255, green: 0xf1 / 255, blue: 0xf6 / 255, alpha: 1)
                                                           : NSColor(srgbRed: 0x2f / 255, green: 0x2b / 255, blue: 0x36 / 255, alpha: 1)
    }
    static let accent = NSColor(name: nil) { a in
        a.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(srgbRed: 0x7f / 255, green: 0xa8 / 255, blue: 1, alpha: 1)
                                                           : NSColor(srgbRed: 0x2f / 255, green: 0x6f / 255, blue: 0xd6 / 255, alpha: 1)
    }

    static func title() -> NSAttributedString {
        let f = font ?? .systemFont(ofSize: 19, weight: .bold)
        let k = -0.03 * f.pointSize
        let s = NSMutableAttributedString(string: "Ren", attributes: [.font: f, .foregroundColor: ink, .kern: k])
        s.append(NSAttributedString(string: "dre", attributes: [.font: f, .foregroundColor: accent, .kern: k]))
        return s
    }

    /// The web build this app is in parity with (make_app.sh stamps rendre.html's #ver into the bundle), shown alone as
    /// the web shows its own; "dev" for an unbundled run. The Mac's build number is second, in About.
    static var build: String {
        let v = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "dev"
        return Document.mutated("pillNotStamp") ? v + "x" : v
    }

    /// The title bar accessory: wordmark, then the build pill (a click checks for a newer build; Updates.swift).
    static func accessory() -> NSTitlebarAccessoryViewController {
        let mark = NSTextField(labelWithAttributedString: title())
        mark.setAccessibilityLabel("Rendre")
        mark.identifier = NSUserInterfaceItemIdentifier("wordmark")
        let pill = NSButton(title: build, target: NSApp.delegate, action: #selector(AppDelegate.checkForUpdates(_:)))
        pill.isBordered = false; pill.bezelStyle = .regularSquare
        pill.font = .monospacedSystemFont(ofSize: 10, weight: .medium)
        pill.contentTintColor = .white
        pill.attributedTitle = NSAttributedString(string: build, attributes: [.font: NSFont.monospacedSystemFont(ofSize: 10, weight: .medium), .foregroundColor: NSColor.white])
        pill.wantsLayer = true; pill.layer?.cornerRadius = 7
        pill.layer?.backgroundColor = NSColor(srgbRed: 10 / 255, green: 8 / 255, blue: 13 / 255, alpha: 0.62).cgColor
        pill.identifier = NSUserInterfaceItemIdentifier("build")
        tip(pill, "This build — click to check for updates")
        pill.translatesAutoresizingMaskIntoConstraints = false
        let row = NSStackView(views: [mark, pill])
        row.orientation = .horizontal; row.spacing = 10; row.alignment = .centerY
        row.edgeInsets = NSEdgeInsets(top: 0, left: 8, bottom: 0, right: 0)
        let host = NSView()
        host.translatesAutoresizingMaskIntoConstraints = false
        row.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: host.leadingAnchor), row.trailingAnchor.constraint(equalTo: host.trailingAnchor, constant: -8),
            row.centerYAnchor.constraint(equalTo: host.centerYAnchor), host.heightAnchor.constraint(equalToConstant: 28),
            pill.heightAnchor.constraint(equalToConstant: 17), pill.widthAnchor.constraint(equalToConstant: pill.intrinsicContentSize.width + 14),
        ])
        host.frame.size = host.fittingSize
        let vc = NSTitlebarAccessoryViewController()
        vc.view = host
        vc.layoutAttribute = .leading
        return vc
    }
}
