import AppKit
import RendreDoc

/// Crash restore asks first. At launch, stores left by a
/// crash open nothing: a small floating card lists each scene by name with its source size, and offers Reopen (every
/// listed scene comes back, as restoreAll always did), Not now (the stores stay; File › Reopen Last Session brings the card's
/// choice back while any store exists) and Discard (the stores are deleted). Not modal, and the buttons are plain actions,
/// so the test script presses the real buttons (TestScript ops restoreAskLaunch, restoreAskPress, restoreAskState).
/// Red restoreAskAutoOpens: the old behaviour, every store reopened at launch without asking.
@MainActor
enum RestoreAsk {
    struct Item { let id: String; let name: String; let size: Int64 }
    private(set) static var items: [Item] = []
    static var panel: NSPanel?

    /// Stores no open window owns: what a crash left, or what Not now kept.
    static func available() -> [String] {
        let open = Set(NSDocumentController.shared.documents.compactMap { ($0 as? Document)?.autosave?.id })
        return Autosave.storedSessions().filter { !open.contains($0) }
    }
    static var hasStored: Bool { !available().isEmpty }

    /// Name and source size of a store, read from its latest record (nil when it can't be read: it is still listed).
    static func summarize(_ id: String) -> Item {
        let fm = FileManager.default
        guard let core = try? PersistCore(dir: Autosave.sessions.appendingPathComponent(id, isDirectory: true)),
              let rec = { let r = core.recover(); return r.journal.last ?? r.snapshot }(),
              case .object(let o)? = try? JSONCodec.parse(rec) else { return Item(id: id, name: "A scene Rendre couldn’t read", size: 0) }
        func size(_ u: URL?) -> Int64 { u.flatMap { (try? fm.attributesOfItem(atPath: $0.path)[.size]) as? Int64 } ?? 0 }
        var src: URL? = nil, file: URL? = nil
        if let so = o["source"]?.object { src = Autosave.resolve(so) }
        if let fo = o["file"]?.object { file = Autosave.resolve(fo) }
        var name = "Untitled scene"
        if let f = file { name = f.lastPathComponent }
        else if let n = o["importedName"]?.string { name = n }
        else if let u = src, !u.path.contains("/blobs/"), u.lastPathComponent != "default_object.glb" { name = u.lastPathComponent }
        return Item(id: id, name: name, size: size(src) > 0 ? size(src) : size(file))
    }

    /// The launch decision: nothing stored → false (the caller opens the starter scene); else the card, and nothing opened.
    @discardableResult
    static func launch() -> Bool {
        let ids = available()
        guard !ids.isEmpty else { return false }
        if Document.mutated("restoreAskAutoOpens") { Autosave.restoreAll(only: ids); return false }
        items = ids.map(summarize)
        showCard()
        return true
    }

    private static func showCard() {
        panel?.close()
        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 420, height: 100), styleMask: [.titled, .utilityWindow], backing: .buffered, defer: false)
        p.title = "Rendre"
        p.isFloatingPanel = true; p.hidesOnDeactivate = false; p.isReleasedWhenClosed = false
        let head = NSTextField(labelWithString: items.count == 1 ? "Rendre stopped without quitting. Reopen this unsaved scene?" : "Rendre stopped without quitting. Reopen these unsaved scenes?")
        head.font = .systemFont(ofSize: 13, weight: .semibold); head.lineBreakMode = .byWordWrapping; head.maximumNumberOfLines = 2
        head.preferredMaxLayoutWidth = 384
        var rows: [NSView] = [head]
        for it in items {
            let r = NSTextField(labelWithString: it.size > 0 ? "\(it.name)  —  \(ByteCountFormatter.string(fromByteCount: it.size, countStyle: .file))" : it.name)
            r.font = .systemFont(ofSize: 12); r.lineBreakMode = .byTruncatingMiddle
            rows.append(r)
        }
        func button(_ t: String, _ sel: Selector, tip: String) -> NSButton {
            let b = NSButton(title: t, target: Handler.shared, action: sel); b.toolTip = tip; b.bezelStyle = .rounded; return b
        }
        let reopen = button("Reopen", #selector(Handler.reopen), tip: "Open the unsaved scenes again")
        reopen.keyEquivalent = "\r"
        let discard = button("Discard", #selector(Handler.discard), tip: "Delete the unsaved work for good")
        discard.hasDestructiveAction = true
        let later = button("Not now", #selector(Handler.notNow), tip: "Keep it; File, Reopen Last Session brings it back")
        later.keyEquivalent = "\u{1b}"   // Escape keeps the work
        let row = NSStackView(views: [discard, later, reopen])
        row.spacing = 8
        let stack = NSStackView(views: rows + [row]); stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 18, bottom: 14, right: 18)
        stack.setCustomSpacing(14, after: rows.last!)
        p.contentView = stack
        p.setContentSize(stack.fittingSize.width < 420 ? NSSize(width: 420, height: stack.fittingSize.height) : stack.fittingSize)
        if let w = NSApp.windows.first(where: { $0.isVisible && !($0 is NSPanel) }) { p.setFrameOrigin(NSPoint(x: w.frame.midX - p.frame.width / 2, y: w.frame.midY - p.frame.height / 2)) } else { p.center() }
        p.orderFrontRegardless()
        panel = p
    }

    static func button(_ title: String) -> NSButton? {
        func find(_ v: NSView) -> NSButton? { if let b = v as? NSButton, b.title == title { return b }; for s in v.subviews { if let f = find(s) { return f } }; return nil }
        return panel?.contentView.flatMap(find)
    }

    private static func dismiss() { panel?.close(); panel = nil }

    /// Reopen: every listed store comes back; an untouched starter window is closed (it was only the empty launch).
    static func reopen() {
        let ids = items.isEmpty ? available() : items.map(\.id)
        let starters = NSDocumentController.shared.documents.compactMap { $0 as? Document }.filter { $0.fileURL == nil && !$0.isDocumentEdited && $0.autosave.map { !ids.contains($0.id) } ?? true }
        dismiss(); items = []
        if Autosave.restoreAll(only: ids) { starters.forEach { $0.close() } }
    }
    static func notNow() { dismiss(); items = [] }
    static func discard() {
        let ids = items.isEmpty ? available() : items.map(\.id)
        dismiss(); items = []
        for id in ids { try? FileManager.default.removeItem(at: Autosave.sessions.appendingPathComponent(id, isDirectory: true)) }
        Autosave.collectBlobs()
    }

    @MainActor final class Handler: NSObject {
        static let shared = Handler()
        @objc func reopen() { RestoreAsk.reopen() }
        @objc func notNow() { RestoreAsk.notNow() }
        @objc func discard() { RestoreAsk.discard() }
    }
}
