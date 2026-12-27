import AppKit
import RendreSuperimpute

extension Document {
    @objc func toggleUseOtherComputers(_ sender: Any?) {
        let v = !Prefs.useOtherComputers
        if TestScript.path != nil { Prefs.scriptUseOtherComputers = v } else { UserDefaults.standard.set(v, forKey: Prefs.useOtherComputersKey) }
    }
    @objc func showComputers(_ sender: Any?) { ComputersWindow.shared.show() }
}

/// Preferences › Computers: the computers a still may also trace on, each added by hand (a name, the address it answers at, the
/// user to sign in as, the worker program there). Each row: on/off, last seen, its Rendre release, its GPU, Test and Remove.
@MainActor
final class ComputersWindow: NSObject {
    static let shared = ComputersWindow()
    private(set) var window: NSWindow?
    private let list = NSStackView()
    private let name = NSTextField(), address = NSTextField(), user = NSTextField(), worker = NSTextField()
    private(set) var status = NSTextField(labelWithString: "")

    func show() {
        if window == nil { build() }
        reload()
        window?.makeKeyAndOrderFront(nil)
    }

    private func build() {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 360), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        w.title = "Computers"
        w.isReleasedWhenClosed = false
        list.orientation = .vertical; list.alignment = .leading; list.spacing = 6
        let intro = NSTextField(wrappingLabelWithString: "With Render › Use Other Computers on, stills and movies also render on the computers here that are on. "
            + "Rendre reaches each by SSH at its address; it never searches the network.")
        intro.font = .systemFont(ofSize: 11); intro.textColor = .secondaryLabelColor
        for (f, p) in [(name, "Name"), (address, "Address (name.local or IP)"), (user, "User"), (worker, "Worker program on that computer")] {
            f.placeholderString = p; f.font = .systemFont(ofSize: 12)
        }
        // where Rendre for Windows installs its worker, for whoever signs in (the PC's shell expands the variable)
        worker.stringValue = Computers.windowsWorker
        let add = NSButton(title: "Add", target: self, action: #selector(addPressed(_:)))
        let form = NSStackView(views: [name, address, user, add]); form.spacing = 8
        name.widthAnchor.constraint(equalToConstant: 120).isActive = true
        address.widthAnchor.constraint(equalToConstant: 200).isActive = true
        user.widthAnchor.constraint(equalToConstant: 90).isActive = true
        status.font = .systemFont(ofSize: 11); status.lineBreakMode = .byTruncatingTail
        let col = NSStackView(views: [intro, list, form, worker, status])
        col.orientation = .vertical; col.alignment = .leading; col.spacing = 12
        col.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)
        worker.widthAnchor.constraint(equalToConstant: 420).isActive = true
        intro.widthAnchor.constraint(equalToConstant: 600).isActive = true
        w.contentView = col
        w.center()
        window = w
    }

    func reload() {
        for v in list.arrangedSubviews { list.removeArrangedSubview(v); v.removeFromSuperview() }
        let all = Computers.load()
        if all.isEmpty { list.addArrangedSubview(NSTextField(labelWithString: "No computers yet.")) }
        for (i, c) in all.enumerated() {
            let on = NSButton(checkboxWithTitle: c.name, target: self, action: #selector(togglePressed(_:)))
            on.state = c.enabled ? .on : .off; on.tag = i
            var bits = [c.address]
            if let r = c.release { bits.append("r\(r)") }
            if let g = c.gpu { bits.append(g) }
            bits.append(c.lastSeen.map { "seen " + RelativeDateTimeFormatter().localizedString(for: $0, relativeTo: Date()) } ?? "never seen")
            let info = NSTextField(labelWithString: bits.joined(separator: " · "))
            info.font = .systemFont(ofSize: 11); info.textColor = .secondaryLabelColor
            let test = NSButton(title: "Test", target: self, action: #selector(testPressed(_:))); test.tag = i
            let remove = NSButton(title: "Remove", target: self, action: #selector(removePressed(_:))); remove.tag = i
            let row = NSStackView(views: [on, info, test, remove]); row.spacing = 10
            list.addArrangedSubview(row)
        }
    }

    @objc private func addPressed(_ sender: Any?) {
        let c = Computer(name: name.stringValue.trimmingCharacters(in: .whitespaces), address: address.stringValue.trimmingCharacters(in: .whitespaces),
                         user: user.stringValue.trimmingCharacters(in: .whitespaces), worker: worker.stringValue.trimmingCharacters(in: .whitespaces))
        guard !c.name.isEmpty, !c.address.isEmpty, !c.user.isEmpty, !c.worker.isEmpty else { status.stringValue = "A computer needs a name, an address, a user and the worker program."; return }
        do { try add(c); status.stringValue = "Added \(c.name). Test it to pin its host key." } catch { status.stringValue = "\(error)" }
        reload()
    }

    func add(_ c: Computer) throws {
        guard Link.commandLineSafe(c) else { throw SuperimputeError("\(c.name)'s address, user or worker path has characters Rendre does not use.") }
        var all = Computers.load()
        all.removeAll { $0.name == c.name }
        all.append(c)
        try Computers.save(all)
    }

    @objc private func togglePressed(_ sender: NSButton) {
        var all = Computers.load()
        guard all.indices.contains(sender.tag) else { return }
        all[sender.tag].enabled = sender.state == .on
        try? Computers.save(all)
    }

    @objc private func removePressed(_ sender: NSButton) {
        var all = Computers.load()
        guard all.indices.contains(sender.tag) else { return }
        all.remove(at: sender.tag)
        try? Computers.save(all)
        reload()
    }

    @objc private func testPressed(_ sender: NSButton) {
        let all = Computers.load()
        guard all.indices.contains(sender.tag) else { return }
        status.stringValue = "Testing \(all[sender.tag].name)…"
        sender.isEnabled = false   // the rows are made again when it answers
        let c = all[sender.tag]
        Task { @MainActor in
            let line = await Self.test(c)
            self.status.stringValue = line
            self.reload()
        }
    }

    /// Connects (pinning the host key on first contact), reads the worker's hello and says what it is; records it as last seen.
    static func test(_ c: Computer) async -> String {
        let key = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh/id_ed25519").path
        return await withCheckedContinuation { cont in
            let once = OnceBox(cont)
            do {
                let link = try Link(c, firstContact: true, identity: FileManager.default.fileExists(atPath: key) ? key : nil)
                link.onFrame = { f in
                    guard f.type == "hello" else { return }
                    let m = f.message
                    let release = m["r"] as? String, gpu = m["adapter"] as? String
                    let busy = (m["busy"] as? String).map { " Busy now: \($0)." } ?? ""
                    let line = "\(c.name) answered: Rendre r\(m["r"] ?? "?"), \(m["adapter"] ?? "?") (\(m["backend"] ?? "?")).\(busy)"
                    // the list is read, changed and written on the main thread only, where its checkboxes also write it
                    DispatchQueue.main.async {
                        var all = Computers.load()
                        if let i = all.firstIndex(where: { $0.name == c.name }) {
                            all[i].lastSeen = Date(); all[i].release = release; all[i].gpu = gpu
                            try? Computers.save(all)
                        }
                        once.resume(line)
                    }
                    link.close("tested")
                }
                link.onEnd = { why in if why != "tested" { once.resume("\(c.name) did not answer: \(why)") } }
                // a computer that takes the connection and never says hello
                DispatchQueue.global().asyncAfter(deadline: .now() + 40) { [weak link] in link?.close("nothing in 40 s") }
            } catch { once.resume("\(c.name): \(error)") }
        }
    }
}

/// Resumes a continuation once, from whichever callback comes first.
final class OnceBox: @unchecked Sendable {
    private var cont: CheckedContinuation<String, Never>?
    private let lock = NSLock()
    init(_ c: CheckedContinuation<String, Never>) { cont = c }
    func resume(_ s: String) { lock.lock(); let c = cont; cont = nil; lock.unlock(); c?.resume(returning: s) }
}
