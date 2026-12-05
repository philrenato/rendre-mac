import AppKit
import RendreDoc

/// Where a send from Rhino, Unreason or PolarEco goes. A .rendrelink opened by Rendre (Finder, `open`, the command line, an Apple Event at
/// launch) never opens as a document: DocController hands it here. By its linkId:
///  1. a window whose scene carries that link: updated, brought forward;
///  2. else the link's last saved .rendre (LinkRegistry), when it still exists and carries the link: opened, then updated;
///  3. else a new window: the first send.
/// A send that arrives while the app is still launching waits for didFinishLaunching, and counts as a file opened at
/// launch (no crash-backup restore, no untitled window). A window that is rendering keeps the latest send and applies it
/// when the job ends.
@MainActor
enum LinkRouter {
    private static var launched = false
    private static var waiting: [URL] = []
    /// A send arrived before the app finished launching: the launch is a file open.
    private(set) static var launchedWithLink = false
    /// For the gates: the last refusal, and counts of sends applied and refused.
    private(set) static var lastRefusal: String?
    private(set) static var refused = 0
    static var applied = 0

    static func open(_ url: URL) {
        guard launched else {
            // a launch argument comes twice (AppKit's open event and the delegate's argument files): keep it once
            let key = url.standardizedFileURL.resolvingSymlinksInPath()
            if !waiting.contains(where: { $0.standardizedFileURL.resolvingSymlinksInPath() == key }) { waiting.append(url) }
            launchedWithLink = true; return
        }
        route(url)
    }

    /// AppDelegate.applicationDidFinishLaunching: every send that came with the launch, in order.
    static func finishLaunching() {
        launched = true
        let w = waiting
        waiting = []
        for u in w { route(u) }
    }

    static func route(_ url: URL) {
        let env: LinkEnvelope, model: URL
        do {
            env = try LinkEnvelope.parse(try RhinoLink.read(url))
            model = try RhinoLink.model(of: env, at: url)
        } catch { refuse("\(error)"); return }
        let docs = NSDocumentController.shared.documents.compactMap { $0 as? Document }
        // the window whose stage carries the link, or one already holding a send of it (queued, or merging and not yet loaded)
        if let d = docs.first(where: { $0.pendingLink?.env.linkId == env.linkId || $0.receivingLinkId == env.linkId || $0.linkId == env.linkId }) {
            d.showWindows()
            d.queueLink(env, model: model, envelope: url)
            return
        }
        if let saved = LinkRegistry.file(for: env.linkId), FileManager.default.fileExists(atPath: saved.path),
           (try? RendreDocument.load(url: saved))?.scene[RhinoLink.key]?.object?["id"]?.string == env.linkId {
            NSDocumentController.shared.openDocument(withContentsOf: saved, display: true) { doc, _, err in
                MainActor.assumeIsolated {
                    if let d = doc as? Document { d.queueLink(env, model: model, envelope: url) } else { refuse("The linked scene \(saved.lastPathComponent) didn’t open: \(err.map { "\($0.localizedDescription)" } ?? "unknown")") }
                }
            }
            return
        }
        do {
            guard let d = try NSDocumentController.shared.openUntitledDocumentAndDisplay(true) as? Document else { refuse("Rendre couldn’t open a window for the send from \(env.app.name)."); return }
            d.queueLink(env, model: model, envelope: url)
        } catch { refuse("Rendre couldn’t open a window for the send from \(env.app.name): \(error.localizedDescription)") }
    }

    static func refuse(_ sentence: String) {
        lastRefusal = sentence
        refused += 1
        NSLog("Rendre: a linked send was refused: %@", sentence)
        let front = (NSDocumentController.shared.currentDocument ?? NSDocumentController.shared.documents.last) as? Document
        front?.viewport?.flash(sentence, seconds: 6)
    }
}

/// linkId → the link's last saved .rendre. UserDefaults "rendreLinks" {linkId: {file: path}}; with RENDRE_LINK_ROOT (a
/// dev build's test root) a registry.json in that root; a script run without one keeps it in memory, so a test never
/// writes a person's defaults.
@MainActor
enum LinkRegistry {
    static let defaultsKey = "rendreLinks"
    private static var memory: [String: String] = [:]
    private static var fileURL: URL? {
        AppPaths.env("RENDRE_LINK_ROOT").map { URL(fileURLWithPath: $0, isDirectory: true).appendingPathComponent("registry.json") }
    }

    private static func all() -> [String: String] {
        if let f = fileURL {
            guard let d = FileManager.default.contents(atPath: f.path), let o = (try? JSONCodec.parse(d))?.object else { return [:] }
            return Dictionary(uniqueKeysWithValues: o.entries.compactMap { k, v in v.object?["file"]?.string.map { (k, $0) } })
        }
        if TestScript.path != nil { return memory }
        guard let o = UserDefaults.standard.dictionary(forKey: defaultsKey) else { return [:] }
        return o.compactMapValues { ($0 as? [String: Any])?["file"] as? String }
    }

    static func file(for id: String) -> URL? { all()[id].map { URL(fileURLWithPath: $0) } }

    static func record(_ id: String, file: URL) {
        var m = all()
        m[id] = file.path
        if let f = fileURL {
            var o = JSONObject()
            for (k, v) in m.sorted(by: { $0.key < $1.key }) { var e = JSONObject(); e["file"] = .string(v); o[k] = .object(e) }
            try? JSONCodec.serialize(.object(o)).write(to: f, options: .atomic)
            return
        }
        if TestScript.path != nil { memory = m; return }
        UserDefaults.standard.set(m.mapValues { ["file": $0] }, forKey: defaultsKey)
    }
}
