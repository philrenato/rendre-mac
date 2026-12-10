import AppKit

/// File › Revert To: Last Opened, Last Saved, the explicit saves (⌘S, Save As), Browse All Versions.
/// A history point is made only by an explicit save: a copy of the saved file goes to the system version store
/// (NSFileVersion), where macOS's own Browse All Versions reads it. No background save, no point on the crash backup.
/// Each point is a full copy of the file; the last `Document.historyKept` are kept.
extension Document {
    static let historyKept = 20
    

    /// The file this window holds on disk is a scene there is a history for.
    var hasHistoryFile: Bool {
        guard let f = fileURL, fileType == DocumentTypes.rendre else { return false }
        return FileManager.default.fileExists(atPath: f.path)
    }

    /// Saves of this file, newest first.
    var historyVersions: [NSFileVersion] {
        guard hasHistoryFile, let f = fileURL else { return [] }
        return (NSFileVersion.otherVersionsOfItem(at: f) ?? []).filter { !$0.isConflict }
            .sorted { ($0.modificationDate ?? .distantPast) > ($1.modificationDate ?? .distantPast) }
    }

    /// What Last Opened restores: the copy made before the first save of this window, else the file itself.
    var lastOpenedURL: URL? { openedCopy ?? (hasHistoryFile ? fileURL : nil) }

    // MARK: making points

    /// The file as it stands, kept before the first save over it replaces it (a clone on APFS).
    func keepOpenedCopy() {
        guard openedCopy == nil, hasHistoryFile, let f = fileURL, !Self.mutated("openedNotKept") else { return }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rendre-opened-\(UUID().uuidString)", isDirectory: true)
        let dst = dir.appendingPathComponent(f.lastPathComponent)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: f, to: dst)
            openedCopy = dst
        } catch { try? FileManager.default.removeItem(at: dir) }
    }

    func dropOpenedCopy() {
        if let o = openedCopy { try? FileManager.default.removeItem(at: o.deletingLastPathComponent()) }
        openedCopy = nil
    }

    /// A save the person asked for is a point. Never called for a crash-backup write.
    func recordHistoryPoint(_ url: URL) {
        guard !Self.mutated("noVersions") else { return }
        _ = try? NSFileVersion.addOfItem(at: url, withContentsOf: url, options: [])
        for v in (NSFileVersion.otherVersionsOfItem(at: url) ?? [])
            .sorted(by: { ($0.modificationDate ?? .distantPast) > ($1.modificationDate ?? .distantPast) }).dropFirst(Self.historyKept) {
            try? v.remove()
        }
    }

    // MARK: going back

    @objc func revertToLastOpened(_ sender: Any?) { restoreHistory(from: lastOpenedURL) }
    @objc func revertToLastSaved(_ sender: Any?) { restoreHistory(from: hasHistoryFile ? fileURL : nil) }
    @objc func revertToVersion(_ sender: Any?) {
        restoreHistory(from: ((sender as? NSMenuItem)?.representedObject as? NSFileVersion)?.url)
    }

    /// Edits not saved are lost by a revert, so a window with edits asks first (a script run answers itself).
    private func restoreHistory(from src: URL?) {
        guard let src, hasHistoryFile else { return }
        revertAsked = isDocumentEdited
        guard isDocumentEdited, TestScript.path == nil, let w = windowControllers.first?.window else { return performRestore(src) }
        let a = NSAlert()
        a.messageText = "Revert to this version?"
        a.informativeText = "Changes since the last save are lost."
        a.addButton(withTitle: "Revert"); a.addButton(withTitle: "Cancel")
        a.beginSheetModal(for: w) { [weak self] r in if r == .alertFirstButtonReturn { self?.performRestore(src) } }
    }

    /// The file on disk becomes `src`, then the window reads it again. What was on disk stays reachable: Last Opened
    /// keeps its copy, and a save not yet among the points is added first.
    private func performRestore(_ src: URL) {
        guard let f = fileURL, let t = fileType else { return }
        do {
            keepOpenedCopy()
            let fm = FileManager.default
            let newest = historyVersions.first?.url
            if newest == nil || !fm.contentsEqual(atPath: newest!.path, andPath: f.path) { recordHistoryPoint(f) }
            let tmp = fm.temporaryDirectory.appendingPathComponent("rendre-revert-\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: tmp) }
            let copy = tmp.appendingPathComponent(f.lastPathComponent)
            try fm.copyItem(at: src, to: copy)
            var coordErr: NSError?, thrown: Error?
            NSFileCoordinator(filePresenter: self).coordinate(writingItemAt: f, options: .forReplacing, error: &coordErr) { u in
                do { _ = try fm.replaceItemAt(u, withItemAt: copy) } catch { thrown = error }
            }
            if let e = thrown ?? coordErr { throw e }
            try revert(toContentsOf: f, ofType: t)
        } catch { presentError(error) }
    }

    func validateHistoryItem(_ item: NSValidatedUserInterfaceItem) -> Bool? {
        switch item.action {
        case #selector(revertToLastOpened(_:)): return lastOpenedURL != nil
        case #selector(revertToLastSaved(_:)): return hasHistoryFile && isDocumentEdited
        case #selector(revertToVersion(_:)): return hasHistoryFile && ((item as? NSMenuItem)?.representedObject is NSFileVersion)
        case #selector(browseVersions(_:)): return !historyVersions.isEmpty
        default: return nil
        }
    }
}

/// File › Revert To's rows, made each time it opens.
@MainActor
final class RevertMenuSource: NSObject, NSMenuDelegate {
    static let shared = RevertMenuSource()
    /// A script's document (a script run's app is never active, so it has no key window).
    var scriptDocument: Document?

    static func submenu() -> NSMenuItem {
        let host = MainMenu.item("file.revert", "Revert To", nil)
        let m = NSMenu(title: "Revert To")
        m.delegate = shared
        host.submenu = m
        return host
    }

    static let timeFormat: DateFormatter = {
        let f = DateFormatter(); f.dateStyle = .medium; f.timeStyle = .medium; f.doesRelativeDateFormatting = true
        return f
    }()

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let doc = scriptDocument ?? (NSApp.keyWindow?.windowController?.document as? Document) ?? (NSDocumentController.shared.currentDocument as? Document)
        if !Document.mutated("revertNoOpened") {
            menu.addItem(MainMenu.item("file.revert.opened", "Last Opened", #selector(Document.revertToLastOpened(_:))))
        }
        menu.addItem(MainMenu.item("file.revert.saved", "Last Saved", #selector(Document.revertToLastSaved(_:))))
        let vs = doc?.historyVersions.prefix(Self.shown) ?? []
        if !vs.isEmpty {
            menu.addItem(.separator())
            for (i, v) in vs.enumerated() {
                let it = MainMenu.item("file.revert.v\(i)", Self.timeFormat.string(from: v.modificationDate ?? Date()), #selector(Document.revertToVersion(_:)))
                it.representedObject = v
                menu.addItem(it)
            }
        }
        menu.addItem(.separator())
        menu.addItem(MainMenu.item("file.revert.browse", "Browse All Versions…", #selector(NSDocument.browseVersions(_:))))
    }
    private static let shown = 10
}
