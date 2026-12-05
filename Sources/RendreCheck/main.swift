import AppKit
import Foundation
import RendreGPU

// RendreCheck: the Intel check. Double-clicked it runs by itself, shows each step in a window, and writes one zip
// to the Desktop. `--headless [--out DIR] [--device N] [--scenes a,b]` runs the same checks with no window.
// Check 2 (the default) times a second launch's kernel compile; `--full` runs check 1 (every kernel, scene and feature).

let version = "Rendre Intel Check 2"
let args = CommandLine.arguments
let headless = args.contains("--headless")
func argValue(_ n: String) -> String? { args.firstIndex(of: n).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } }
let full = args.contains("--full")
if args.contains("--child") { runChild() }

func makeOutDir(_ explicit: String?) -> URL {
    if let e = explicit { let u = URL(fileURLWithPath: e, isDirectory: true); try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true); return u }
    let f = DateFormatter(); f.dateFormat = "yyyyMMdd-HHmmss"; f.locale = Locale(identifier: "en_US_POSIX")
    let u = FileManager.default.temporaryDirectory.appendingPathComponent("RendreCheck-\(f.string(from: Date()))", isDirectory: true)
    try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
    return u
}

func options(out: URL) -> CheckOptions {
    var o = CheckOptions(outDir: out)
    if let d = argValue("--device").flatMap({ Int($0) }) { o.onlyDevice = d }
    if let s = argValue("--scenes") { o.scenes = Set(s.split(separator: ",").map(String.init)) }
    if !full { o.compileLimit = 900 }
    if let l = argValue("--compile-limit").flatMap({ Double($0) }) { o.compileLimit = l }
    return o
}

/// Runs everything and writes report.json and report.txt into the folder.
func runChecks(out: URL, reporter: Reporter) -> [String: Any] {
    let run = CheckRun(resources: CheckResources.locate(), options: options(out: out), reporter: reporter)
    let report = full ? run.run() : run.runCache()
    if let d = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) {
        try? d.write(to: out.appendingPathComponent("report.json"))
    }
    return report
}

/// One zip of the folder on the Desktop (the Documents folder when the Desktop refuses it); returns where it landed.
func zipFolder(_ out: URL) -> URL? {
    let f = DateFormatter(); f.dateFormat = "yyyyMMdd-HHmm"; f.locale = Locale(identifier: "en_US_POSIX")
    let name = "Rendre-Intel-Check\(full ? "" : "-2")-\(f.string(from: Date())).zip"
    let homes = [FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first,
                 FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first,
                 FileManager.default.temporaryDirectory].compactMap { $0 }
    for dir in homes {
        let dest = dir.appendingPathComponent(name)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        p.arguments = ["-c", "-k", "--keepParent", out.path, dest.path]
        p.standardError = Pipe()
        do { try p.run(); p.waitUntilExit() } catch { continue }
        if p.terminationStatus == 0, FileManager.default.fileExists(atPath: dest.path) { return dest }
    }
    return nil
}

if headless {
    let out = makeOutDir(argValue("--out"))
    let rep = Reporter(log: out.appendingPathComponent("log.txt"))
    _ = NSApplication.shared
    Thread.detachNewThread {
        _ = runChecks(out: out, reporter: rep)
        if args.contains("--zip"), let z = zipFolder(out) { print("zip \(z.path)") }
        print("folder \(out.path)")
        exit(0)
    }
    RunLoop.main.run()
}

@MainActor final class CheckWindow: NSObject, NSApplicationDelegate {
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 520), styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
    let text = NSTextView()
    let bar = NSProgressIndicator()
    let status = NSTextField(labelWithString: "Starting")
    let skip = NSButton(title: "Skip this step", target: nil, action: nil)
    let stop = NSButton(title: "Stop and send what there is", target: nil, action: nil)
    var reporter: Reporter!
    var activity: NSObjectProtocol?

    func applicationDidFinishLaunching(_ n: Notification) {
        window.title = full ? "Rendre Intel Check" : "Rendre Intel Check 2"
        window.center()
        let content = window.contentView!
        let scroll = NSScrollView(frame: .zero)
        scroll.hasVerticalScroller = true
        text.isEditable = false
        text.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        text.textContainerInset = NSSize(width: 8, height: 8)
        scroll.documentView = text
        scroll.translatesAutoresizingMaskIntoConstraints = false
        bar.isIndeterminate = false; bar.minValue = 0; bar.maxValue = 1; bar.doubleValue = 0
        bar.translatesAutoresizingMaskIntoConstraints = false
        status.translatesAutoresizingMaskIntoConstraints = false
        status.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        skip.target = self; skip.action = #selector(skipTapped); skip.translatesAutoresizingMaskIntoConstraints = false
        stop.target = self; stop.action = #selector(stopTapped); stop.translatesAutoresizingMaskIntoConstraints = false
        for v in [scroll, bar, status, skip, stop] as [NSView] { content.addSubview(v) }
        NSLayoutConstraint.activate([
            status.topAnchor.constraint(equalTo: content.topAnchor, constant: 14),
            status.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            status.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            bar.topAnchor.constraint(equalTo: status.bottomAnchor, constant: 8),
            bar.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            bar.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            scroll.topAnchor.constraint(equalTo: bar.bottomAnchor, constant: 10),
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            scroll.bottomAnchor.constraint(equalTo: skip.topAnchor, constant: -10),
            skip.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            skip.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -14),
            stop.leadingAnchor.constraint(equalTo: skip.trailingAnchor, constant: 10),
            stop.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -14),
        ])
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "Rendre Intel Check")

        let out = makeOutDir(nil)
        let rep = Reporter(log: out.appendingPathComponent("log.txt"))
        reporter = rep
        rep.onLine = { [weak self] s in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.append(s) } }
        }
        rep.onProgress = { [weak self] d, t, title in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.bar.doubleValue = Double(d) / Double(max(t, 1)); self?.status.stringValue = title } }
        }
        Thread.detachNewThread { [weak self] in
            let report = runChecks(out: out, reporter: rep)
            let problems = (report["problems"] as? [String])?.count ?? 0
            rep.say("Finished. \(problems == 0 ? "No problems found." : "\(problems) problem(s) are in the report.")")
            let z = zipFolder(out)
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.finished(zip: z, folder: out) } }
        }
    }

    func append(_ s: String) {
        text.textStorage?.append(NSAttributedString(string: s + "\n", attributes: [.font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular),
                                                                                    .foregroundColor: NSColor.textColor]))
        text.scrollToEndOfDocument(nil)
    }

    @objc func skipTapped() { reporter?.requestSkip(); append("Skipping.") }
    @objc func stopTapped() { reporter?.cancel(); append("Stopping after this step.") }

    func finished(zip: URL?, folder: URL) {
        if let a = activity { ProcessInfo.processInfo.endActivity(a) }
        bar.doubleValue = 1; skip.isEnabled = false; stop.isEnabled = false
        let a = NSAlert()
        if let zip {
            status.stringValue = "Done. The report is \(zip.lastPathComponent)"
            a.messageText = "Done"
            a.informativeText = "The report is one file, \(zip.lastPathComponent), in \(zip.deletingLastPathComponent().lastPathComponent). Please send it back by email or message. It holds hardware facts and test pictures, no names or files of yours."
            NSWorkspace.shared.activateFileViewerSelecting([zip])
        } else {
            status.stringValue = "Done, but the zip could not be written"
            a.messageText = "The report could not be saved as a zip"
            a.informativeText = "Please send the folder that opens next."
            NSWorkspace.shared.activateFileViewerSelecting([folder])
        }
        a.addButton(withTitle: "Quit")
        a.runModal()
        NSApp.terminate(nil)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let delegate = CheckWindow()
app.delegate = delegate
app.run()
