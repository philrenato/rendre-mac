import AppKit

enum Prefs {
    static let tooltipsKey = "tooltips"
    static var tooltips: Bool { UserDefaults.standard.bool(forKey: tooltipsKey) }
    static let changed = Notification.Name("RendrePrefsChanged")
    /// Recipe in movies (experimental, off by default): every opaque Film movie carries the keyed scene.
    static let embedMovieRecipeKey = "embedMovieRecipe"
    /// A script run's setting, so a script never writes the user's defaults.
    nonisolated(unsafe) static var scriptEmbedMovieRecipe: Bool?
    static var embedMovieRecipe: Bool { scriptEmbedMovieRecipe ?? stored(embedMovieRecipeKey, default: false) }
    /// Recipe in renders (off by default): every saved still PNG carries the scene that made it (rtBuildRecipe).
    static let embedRecipeKey = "embedRecipe"
    nonisolated(unsafe) static var scriptEmbedRecipe: Bool?
    static var embedRecipe: Bool { scriptEmbedRecipe ?? stored(embedRecipeKey, default: false) }
    /// AfterImage in renders (on by default): a still saved with the Light Rig on carries its light layers.
    static let embedAfterImageKey = "embedAfterImage"
    nonisolated(unsafe) static var scriptEmbedAfterImage: Bool?
    static var embedAfterImage: Bool { scriptEmbedAfterImage ?? stored(embedAfterImageKey, default: true) }
    /// AfterImage: environment layer (off by default; a second pass, roughly doubling the render).
    static let embedAfterImageEnvKey = "embedAfterImageEnv"
    nonisolated(unsafe) static var scriptEmbedAfterImageEnv: Bool?
    static var embedAfterImageEnv: Bool { scriptEmbedAfterImageEnv ?? stored(embedAfterImageEnvKey, default: false) }
    /// Superimpute: Use Other Computers (Render menu, off by default): a still also traces on the computers enabled in
    /// Computers…, over SSH.
    static let useOtherComputersKey = "superimputeUseOthers"
    nonisolated(unsafe) static var scriptUseOtherComputers: Bool?
    static var useOtherComputers: Bool { scriptUseOtherComputers ?? stored(useOtherComputersKey, default: false) }
    /// Advanced dispersion (off by default): a continuous-rainbow glass and gem fire in place of the 3-color pick; a
    /// scene's own look.dispersionAdvanced wins.
    static let dispersionAdvancedKey = "dispersionAdvanced"
    static var dispersionAdvanced: Bool { stored(dispersionAdvancedKey, default: false) }
    /// Camera may go below the floor (off by default: under the ground the swept cove drops out).
    /// Section tool (an advanced tool, off by default): the VIEW column's Section button.
    static let sectionToolKey = "sectionTool"
    nonisolated(unsafe) static var scriptSectionTool: Bool?
    static var sectionTool: Bool { scriptSectionTool ?? stored(sectionToolKey, default: false) }
    /// Live preview auto-stop (off by default): the stage's samples cap, 64…4096.
    static let liveStopKey = "liveStop", liveStopOnKey = "liveStopOn"
    static var liveStop: Int? {
        guard TestScript.path == nil, !MovieCommand.running, UserDefaults.standard.bool(forKey: liveStopOnKey) else { return nil }
        let n = UserDefaults.standard.integer(forKey: liveStopKey)
        return n >= 64 && n <= 4096 ? n : 512
    }
    /// View › Show Render Stats (off by default): the stage's samples readout. A script run keeps it in the suite named by
    /// RENDRE_GATE_DEFAULTS_SUITE (the persistence gate's relaunch), or off, and never writes the user's defaults.
    static let statsHUDKey = "statsHUD"
    private static var statsStore: UserDefaults? {
        if TestScript.path == nil { return .standard }
        return ProcessInfo.processInfo.environment["RENDRE_GATE_DEFAULTS_SUITE"].flatMap { UserDefaults(suiteName: $0) }
    }
    static var statsHUD: Bool { statsStore?.bool(forKey: statsHUDKey) ?? false }
    static func setStatsHUD(_ on: Bool) { statsStore?.set(on, forKey: statsHUDKey) }
    /// Composition guides on the safe box (View › Composition Guides): off, thirds, center or both; never rendered.
    static let safeGuidesKey = "safeGuides"
    static let safeGuideIds = ["off", "thirds", "center", "both"]
    nonisolated(unsafe) static var scriptSafeGuides: String?
    static var safeGuides: String {
        if let s = scriptSafeGuides { return s }
        guard TestScript.path == nil, let s = UserDefaults.standard.string(forKey: safeGuidesKey), safeGuideIds.contains(s) else { return "off" }
        return s
    }
    /// Exact surfaces (on by default): a .3dm's Breps, Extrusions and surfaces and a STEP/IGES file's bodies are cut from
    /// their NURBS (ExactImport); off, a .3dm's render meshes are read, and a STEP/IGES file takes OpenCascade's mesh.
    static let exact3dmKey = "exact3dm"
    nonisolated(unsafe) static var scriptExact3dm: Bool?
    static var exact3dm: Bool { scriptExact3dm ?? (TestScript.path != nil || MovieCommand.running ? true : UserDefaults.standard.bool(forKey: exact3dmKey)) }
    /// The view cut (Document+Recut): on, except under a test script unless the script turns it on.
    nonisolated(unsafe) static var scriptViewCut: Bool?
    static var viewCut: Bool { scriptViewCut ?? (TestScript.path == nil) }
    /// Surface accuracy: the view cut's chord in pixels, 0.25–4.
    static let surfacePxKey = "surfacePx"
    nonisolated(unsafe) static var scriptSurfacePx: Double?
    static var surfacePx: Double {
        if let v = scriptSurfacePx { return v }
        let v = TestScript.path != nil || MovieCommand.running ? 0.5 : UserDefaults.standard.double(forKey: surfacePxKey)
        return min(4, max(0.25, v > 0 ? v : 0.5))
    }
    static let camBelowFloorKey = "camBelowFloor"
    static var camBelowFloor: Bool { stored(camBelowFloorKey, default: false) }

    /// The person's setting; under a test script the default, so a run reads the same on every Mac.
    private static func stored(_ key: String, default d: Bool) -> Bool {
        TestScript.path != nil || MovieCommand.running ? d : UserDefaults.standard.bool(forKey: key)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSMenuItemValidation {
    private var prefsWindow: NSWindow?
    private let recentMenu = NSMenu(title: "Open Recent")

    /// Files named on the command line (`open Rendre.app --args model.stl`, or the bare executable).
    private lazy var argumentFiles: [URL] = CommandLine.arguments.dropFirst()
        .filter { !$0.hasPrefix("-") }
        .map { URL(fileURLWithPath: $0) }
        .filter { FileManager.default.fileExists(atPath: $0.path) && (DocumentTypes.isOpenable($0) || $0.pathExtension.lowercased() == DocumentTypes.linkExtension) }

    func applicationWillFinishLaunching(_ n: Notification) {
        Autosave.launched = Date()
        UserDefaults.standard.register(defaults: [Prefs.tooltipsKey: true, Prefs.embedAfterImageKey: true, Prefs.exact3dmKey: true, Prefs.surfacePxKey: 0.5])
        NSApp.mainMenu = MainMenu.build(app: self, recent: recentMenu)
        recentMenu.delegate = self
        HelpBook.register()
        NSAppleEventManager.shared().setEventHandler(self, andSelector: #selector(handleURL(_:reply:)),
                                                     forEventClass: AEEventClass(kInternetEventClass), andEventID: AEEventID(kAEGetURL))
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        OrbitCamera.belowFloor = Prefs.camBelowFloor
        for u in argumentFiles { NSDocumentController.shared.openDocument(withContentsOf: u, display: true) { _, _, _ in } }
        // sends from Rhino that came with the launch (an open event before this point waited); a launch with one is a
        // launch with a file: no crash-backup restore, no untitled window
        let withLink = LinkRouter.launchedWithLink || argumentFiles.contains { $0.pathExtension.lowercased() == DocumentTypes.linkExtension }
        LinkRouter.finishLaunching()
        NSApp.registerUserInterfaceItemSearchHandler(ControlSearch.shared)
        if let script = TestScript.path { TestScript.run(script); return }
        Updates.start()
        AutoRotate.start()
        if argumentFiles.isEmpty && !withLink { RestoreAsk.launch() }
        NSApp.activate()
    }

    /// File › New's default scene only when there is no working scene to reopen.
    func applicationShouldOpenUntitledFile(_ sender: NSApplication) -> Bool {
        argumentFiles.isEmpty && !LinkRouter.launchedWithLink && TestScript.path == nil
    }



    @objc func checkForUpdates(_ sender: Any?) { Updates.check() }

    // MARK: menus

    private func item(_ title: String, _ action: Selector?, target: AnyObject? = nil) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: "")
        i.target = target
        return i
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === NSApp.helpMenu { ControlIndex.refresh(); return }
        guard menu === recentMenu else { return }
        menu.removeAllItems()
        for u in NSDocumentController.shared.recentDocumentURLs {
            let i = item(u.lastPathComponent, #selector(openRecent(_:)), target: self)
            i.representedObject = u
            i.image = NSWorkspace.shared.icon(forFile: u.path)
            i.image?.size = NSSize(width: 16, height: 16)
            menu.addItem(i)
        }
        if !menu.items.isEmpty { menu.addItem(.separator()) }
        menu.addItem(item("Clear Menu", #selector(NSDocumentController.clearRecentDocuments(_:))))
    }

    @objc func openRecent(_ sender: NSMenuItem) {
        guard let u = sender.representedObject as? URL else { return }
        NSDocumentController.shared.openDocument(withContentsOf: u, display: true) { _, _, err in
            if let err { MainActor.assumeIsolated { _ = NSAlert(error: err).runModal() } }
        }
    }

    /// File › Reopen Last Session: the unsaved scenes a crash left (and Not now kept), reopened.
    @objc func reopenLastSession(_ sender: Any?) { RestoreAsk.reopen() }

    func validateMenuItem(_ i: NSMenuItem) -> Bool {
        i.action == #selector(reopenLastSession(_:)) ? RestoreAsk.hasStored : true
    }

    @objc func showAbout(_ sender: Any?) { RendreAbout.show() }

    @objc func showHelp(_ sender: Any?) { HelpBook.show() }

    /// A `rendre-help://` link clicked in Rendre Help (Help Viewer).
    @objc func handleURL(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        guard let s = event.paramDescriptor(forKeyword: keyDirectObject)?.stringValue, let u = URL(string: s) else { return }
        HelpBook.open(u)
    }

    @objc func showPreferences(_ sender: Any?) { preferencesWindow().makeKeyAndOrderFront(nil) }

    /// Preferences as built, or nil before its first showing (Help reads it while open).
    var preferencesIfBuilt: NSWindow? { prefsWindow?.isVisible == true ? prefsWindow : nil }

    /// The Preferences window, built on first use (Help builds it to read its controls without showing it).
    func preferencesWindow() -> NSWindow {
        if prefsWindow == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 380, height: 200), styleMask: [.titled, .closable],
                             backing: .buffered, defer: false)
            w.title = "Preferences"
            w.isReleasedWhenClosed = false
            func check(_ title: String, _ on: Bool, _ action: Selector, _ text: String? = nil) -> NSButton {
                let b = ChoiceButton(checkboxWithTitle: title, target: self, action: action)
                b.state = on ? .on : .off
                if let text { tip(b, text) }
                return b
            }
            func section(_ title: String) -> NSTextField {
                let l = NSTextField(labelWithString: title.uppercased())
                l.font = .systemFont(ofSize: 10.5, weight: .semibold); l.textColor = .quietText
                return l
            }
            func button(_ title: String, _ action: Selector, _ text: String) -> NSButton {
                let b = NSButton(title: title, target: self, action: action)
                b.bezelStyle = .rounded; b.controlSize = .small
                tip(b, text)
                return b
            }
            func indent(_ v: NSView) -> NSView {
                let s = NSStackView(views: [v]); s.edgeInsets = NSEdgeInsets(top: 0, left: 20, bottom: 0, right: 0)
                v.widthAnchor.constraint(equalToConstant: 240).isActive = true
                return s
            }

            let stopN = SliderRow(title: "Stop the viewport at", unit: "", lo: 64, hi: 4096, k: 1.0 / 32, digits: 0, tip: "Samples the live view stops at")
            stopN.show(Double(Prefs.liveStop ?? 512))
            stopN.onChange = { v, _ in
                if TestScript.path == nil { UserDefaults.standard.set(Int(v), forKey: Prefs.liveStopKey) }
                if Viewport.liveStop != nil { Viewport.liveStop = Int(v); AppDelegate.refreshStages() }
            }
            liveStopRow = stopN
            let stopRow = indent(stopN)
            stopRow.isHidden = Prefs.liveStop == nil
            liveStopBox = stopRow

            let accuracy = SliderRow(title: "Surface accuracy", unit: "px", lo: 0.25, hi: 4, k: 100, digits: 2, tip: "How closely curved surfaces follow the model")
            accuracy.show(Prefs.surfacePx)
            accuracy.onChange = { v, final in
                if TestScript.path == nil { UserDefaults.standard.set(v, forKey: Prefs.surfacePxKey) } else { Prefs.scriptSurfacePx = v }
                if final { for case let d as Document in NSDocumentController.shared.documents { d.recutSoon() } }
            }
            accuracy.setAccessibilityIdentifier("prefs.surfacePx")

            let speed = SliderRow(title: "Rotate speed", unit: "×", lo: 0.2, hi: 4, k: 100, digits: 2, tip: "How fast the idle view turns")
            speed.show(AutoRotate.speed)
            speed.onChange = { v, _ in UserDefaults.standard.set(v, forKey: AutoRotate.speedKey) }
            let speedRow = indent(speed)
            speedRow.isHidden = !AutoRotate.on
            autoRotateBox = speedRow

            let aspLabel = NSTextField(labelWithString: "Default render aspect")
            let asp = NSPopUpButton()
            asp.addItems(withTitles: StillSettings.aspects.map(\.label))
            asp.selectItem(at: StillSettings.aspects.firstIndex { abs($0.value - StillSettings.savedAspect) < 1e-3 } ?? 0)
            asp.target = self; asp.action = #selector(defaultAspectPicked(_:))
            tip(asp, "The aspect new windows, Render, Film and Turntable start from")
            let aspRow = NSStackView(views: [aspLabel, asp]); aspRow.spacing = 8

            let refLoad = button("Load…", #selector(loadReference(_:)), "Ghost a photo over the stage")
            refLoadButton = refLoad
            let refRow = NSStackView(views: [NSTextField(labelWithString: "Trace over a photo"), refLoad]); refRow.spacing = 8
            let refOpacity = SliderRow(title: "Opacity", unit: "%", lo: 5, hi: 90, k: 1, digits: 0, tip: "How strongly the photo shows")
            refOpacity.show(ReferenceImage.opacity * 100)
            refOpacity.onChange = { v, _ in ReferenceImage.opacity = v / 100 }
            let refSize = SliderRow(title: "Size", unit: "%", lo: 20, hi: 100, k: 1, digits: 0, tip: "The share of the stage the photo fills")
            refSize.show(ReferenceImage.size * 100)
            refSize.onChange = { v, _ in ReferenceImage.size = v / 100 }
            let refClear = button("Clear", #selector(clearReference(_:)), "Remove the reference photo")
            let refControls = NSStackView(views: [indent(refOpacity), indent(refSize), indent(refClear)])
            refControls.orientation = .vertical; refControls.alignment = .leading; refControls.spacing = 6
            refControls.isHidden = ReferenceImage.image == nil
            referenceBox = refControls

            let torch = button("Torch: nested joints, off-axis", #selector(openTestScene(_:)), "A jeweler’s torch: eight parts, three nested joints")
            torch.identifier = NSUserInterfaceItemIdentifier("scene_torch")
            let meter = button("Light meter: an enclosed cell", #selector(openTestScene(_:)), "A cell fully enclosed between the body pocket and its door")
            meter.identifier = NSUserInterfaceItemIdentifier("scene_meter")
            // a scene that is not in the bundle (a source build without it) has no entry
            for (b, name) in [(torch, "scene_torch"), (meter, "scene_meter")] where Bundle.main.url(forResource: name, withExtension: "rendre", subdirectory: "scenes") == nil { b.isHidden = true }

            let bench = button("Benchmark this computer", #selector(runBenchmark(_:)), "Renders a fixed test object and times it, a few seconds")
            benchButton = bench
            let score = NSTextField(labelWithString: Benchmark.text(Benchmark.stored))
            score.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
            benchScore = score
            let copy = button("Copy Score", #selector(copyBenchmark(_:)), "Copy your score to share")
            copy.isHidden = Benchmark.stored == nil
            benchCopy = copy
            let benchRow = NSStackView(views: [bench, copy]); benchRow.spacing = 8

            var rows: [NSView] = [
                section("General"),
                check("Show tooltips", Prefs.tooltips, #selector(toggleTooltips(_:))),
                aspRow,
                section("View"),
                check("Auto-rotate when idle", AutoRotate.on, #selector(toggleAutoRotate(_:)), "The view drifts after 4 seconds without input"),
                speedRow,
                check("Live preview auto-stop", Prefs.liveStop != nil, #selector(toggleLiveStop(_:)),
                      "Stop the live view accumulating past a chosen sample count; renders are never capped"),
                stopRow,
                check("Camera may go below the floor", Prefs.camBelowFloor, #selector(toggleBelowFloor(_:)),
                      "For a cutout with no floor; under the ground the studio’s cove drops out"),
                check("Section tool", Prefs.sectionTool, #selector(toggleSectionTool(_:)), "A Section button in VIEW: slice the model with a plane to see inside it"),
                check("Advanced dispersion (slower)", Prefs.dispersionAdvanced, #selector(toggleDispersion(_:)),
                      "A continuous-rainbow glass and gem fire in place of the basic 3-color approximation"),
                section("Renders"),
                check("Recipe in renders", Prefs.embedRecipe, #selector(toggleRecipe(_:)), "Embed this scene’s recipe inside every saved render PNG"),
                check("Recipe in movies (experimental)", Prefs.embedMovieRecipe, #selector(toggleMovieRecipe(_:)), "Embed the keyed scene inside every exported movie"),
                check("AfterImage in renders", Prefs.embedAfterImage, #selector(toggleAfterImage(_:)), "Carry per-light layers in stills saved with the Light Rig on"),
                check("AfterImage: environment layer (slower)", Prefs.embedAfterImageEnv, #selector(toggleAfterImageEnv(_:)),
                      "Also embed the environment as a layer; roughly doubles the render"),
                section("Import"),
                check("Exact surfaces", Prefs.exact3dm, #selector(toggleExact3dm(_:)), "Cut 3DM, STEP and IGES surfaces from their NURBS, not a mesh"),
                indent(accuracy),
                section("Material templates"),
                TemplatesSection(),
                section("System benchmark"),
                benchRow, score,
            ]
            if !(torch.isHidden && meter.isHidden) { rows += [section("Test scenes"), torch, meter] }
            rows += [
                section("Reference image"),
                refRow, refControls,
                section("Reset"),
                button("Reset All Preferences…", #selector(resetPreferences(_:)), "Every preference back to its default; scenes are left alone"),
            ]
            let stack = NSStackView(views: rows)
            stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 9
            for v in rows where (v as? NSTextField)?.font?.pointSize == 10.5 { stack.setCustomSpacing(4, after: v) }
            for (i, v) in rows.enumerated() where i > 0 && (v as? NSTextField)?.font?.pointSize == 10.5 { stack.setCustomSpacing(16, after: rows[i - 1]) }
            stack.translatesAutoresizingMaskIntoConstraints = false
            w.contentView!.addSubview(stack)
            NSLayoutConstraint.activate([
                stack.leadingAnchor.constraint(equalTo: w.contentView!.leadingAnchor, constant: 24),
                stack.trailingAnchor.constraint(lessThanOrEqualTo: w.contentView!.trailingAnchor, constant: -24),
                stack.topAnchor.constraint(equalTo: w.contentView!.topAnchor, constant: 20),
                stack.bottomAnchor.constraint(equalTo: w.contentView!.bottomAnchor, constant: -20),
                w.contentView!.widthAnchor.constraint(greaterThanOrEqualToConstant: 380),
            ])
            w.center()
            prefsWindow = w
        }
        return prefsWindow!
    }

    private var benchButton: NSButton?, benchScore: NSTextField?, benchCopy: NSButton?

    @objc func runBenchmark(_ sender: Any?) {
        guard !Benchmark.running else { return }
        if NSDocumentController.shared.documents.contains(where: { ($0 as? Document)?.jobRunning == true }) {
            benchScore?.stringValue = "Wait for the render to finish, then try again."; return
        }
        benchButton?.isEnabled = false; benchButton?.title = "Benchmarking…"
        Benchmark.run { [weak self] r, err in
            guard let self else { return }
            benchButton?.isEnabled = true; benchButton?.title = "Benchmark this computer"
            benchScore?.stringValue = r.map { Benchmark.text($0) } ?? "Benchmark failed: \(err ?? "")"
            benchCopy?.isHidden = Benchmark.stored == nil && r == nil
        }
    }
    @objc func copyBenchmark(_ sender: Any?) {
        guard let r = Benchmark.stored else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("Rendre Twist (Mac): " + Benchmark.text(r), forType: .string)
    }

    private var liveStopBox: NSView?, autoRotateBox: NSView?, referenceBox: NSView?, refLoadButton: NSButton?

    @objc func toggleAutoRotate(_ sender: NSButton) {
        if TestScript.path == nil { UserDefaults.standard.set(sender.state == .on, forKey: AutoRotate.onKey) }
        autoRotateBox?.isHidden = sender.state != .on
        AutoRotate.refresh()
    }

    @objc func loadReference(_ sender: Any?) {
        let p = NSOpenPanel()
        p.allowedContentTypes = [.image]
        p.message = "A photo to ghost over the stage"
        guard p.runModal() == .OK, let u = p.url else { return }
        // a picture that does not open leaves the one there, and says so
        guard let img = NSImage(contentsOf: u) else { NSApp.presentError(CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: u.path])); return }
        setReference(img)
    }
    @objc func clearReference(_ sender: Any?) { setReference(nil) }
    func setReference(_ img: NSImage?) {
        ReferenceImage.image = img
        referenceBox?.isHidden = img == nil
        refLoadButton?.title = img == nil ? "Load…" : "Replace…"
    }

    /// The bundled assemblies (built by the web's a test), each opened as a new untitled
    /// scene so a save never writes into the app.
    @objc func openTestScene(_ sender: NSButton) {
        guard let name = sender.identifier?.rawValue, let u = Bundle.main.url(forResource: name, withExtension: "rendre", subdirectory: "scenes") else {
            NSSound.beep(); return
        }
        do { _ = try NSDocumentController.shared.duplicateDocument(withContentsOf: u, copying: false, displayName: nil) }
        catch { NSApp.presentError(error) }
    }

    /// Reset everything, as the Mac reads it: scenes are files, so only the app's own settings go. Sparkle's keys stay.
    @objc func toggleExact3dm(_ sender: NSButton) {
        if TestScript.path == nil { UserDefaults.standard.set(sender.state == .on, forKey: Prefs.exact3dmKey) } else { Prefs.scriptExact3dm = sender.state == .on }
    }

    @objc func resetPreferences(_ sender: Any?) {
        let a = NSAlert()
        a.messageText = "Reset all preferences?"
        a.informativeText = "Every preference returns to its default. Open and saved scenes are not touched. This cannot be undone."
        a.addButton(withTitle: "Reset"); a.addButton(withTitle: "Cancel")
        a.buttons[0].hasDestructiveAction = true
        guard a.runModal() == .alertFirstButtonReturn else { return }
        AppDelegate.resetDefaults()
        setReference(nil)
        prefsWindow?.close(); prefsWindow = nil
        showPreferences(nil)
    }

    /// `domain` is the app's own; a script run passes a scratch suite, so it never clears the person's settings.
    static func resetDefaults(_ d: UserDefaults = .standard, domain: String? = TestScript.path == nil ? Bundle.main.bundleIdentifier : nil) {
        if let id = domain {
            for k in d.persistentDomain(forName: id).map({ Array($0.keys) }) ?? [] where !k.hasPrefix("SU") && !Document.mutated("resetKeepsPrefs") { d.removeObject(forKey: k) }
        }
        OrbitCamera.belowFloor = Prefs.camBelowFloor
        Viewport.liveStop = Prefs.liveStop
        AutoRotate.refresh()
        Tooltips.refresh()
        refreshStages()
        NotificationCenter.default.post(name: Prefs.changed, object: nil)
    }

    @objc func toggleMovieRecipe(_ sender: NSButton) {
        if TestScript.path != nil { Prefs.scriptEmbedMovieRecipe = sender.state == .on; return }
        UserDefaults.standard.set(sender.state == .on, forKey: Prefs.embedMovieRecipeKey)
    }

    @objc func toggleRecipe(_ sender: NSButton) { setEmbedRecipe(sender.state == .on) }

    /// Recipe in renders, from Preferences or the Render menu; the Preferences checkbox follows.
    func setEmbedRecipe(_ on: Bool) {
        if TestScript.path != nil { Prefs.scriptEmbedRecipe = on } else { UserDefaults.standard.set(on, forKey: Prefs.embedRecipeKey) }
        func box(_ v: NSView) -> NSButton? { if let b = v as? NSButton, b.title == "Recipe in renders" { return b }; return v.subviews.lazy.compactMap(box).first }
        prefsWindow?.contentView.flatMap(box)?.state = on ? .on : .off
    }

    @objc func toggleAfterImage(_ sender: NSButton) {
        if TestScript.path != nil { Prefs.scriptEmbedAfterImage = sender.state == .on; return }
        UserDefaults.standard.set(sender.state == .on, forKey: Prefs.embedAfterImageKey)
    }

    @objc func toggleAfterImageEnv(_ sender: NSButton) {
        if TestScript.path != nil { Prefs.scriptEmbedAfterImageEnv = sender.state == .on; return }
        UserDefaults.standard.set(sender.state == .on, forKey: Prefs.embedAfterImageEnvKey)
    }

    @objc func toggleDispersion(_ sender: NSButton) {
        if TestScript.path == nil { UserDefaults.standard.set(sender.state == .on, forKey: Prefs.dispersionAdvancedKey) }
        for case let d as Document in NSDocumentController.shared.documents { d.setDispersionAdvanced(sender.state == .on) }
        Swatches.shared.setDispersionAdvanced(sender.state == .on)
    }

    @objc func toggleSectionTool(_ sender: NSButton) {
        if TestScript.path == nil { UserDefaults.standard.set(sender.state == .on, forKey: Prefs.sectionToolKey) } else { Prefs.scriptSectionTool = sender.state == .on }
        for case let d as Document in NSDocumentController.shared.documents { d.sectionToolChanged() }
    }

    private var liveStopRow: SliderRow?

    @objc func toggleLiveStop(_ sender: NSButton) {
        if TestScript.path == nil { UserDefaults.standard.set(sender.state == .on, forKey: Prefs.liveStopOnKey) }
        Viewport.liveStop = sender.state == .on ? Int(liveStopRow?.slider.doubleValue ?? 16) * 32 : nil
        liveStopBox?.isHidden = sender.state != .on
        AppDelegate.refreshStages()
    }

    /// Every open stage takes up its frame again (a cap raised or removed resumes the trace).
    static func refreshStages() {
        for case let d as Document in NSDocumentController.shared.documents { d.viewport?.remixChanged() }
    }

    @objc func toggleBelowFloor(_ sender: NSButton) {
        if TestScript.path == nil { UserDefaults.standard.set(sender.state == .on, forKey: Prefs.camBelowFloorKey) }
        OrbitCamera.belowFloor = sender.state == .on
    }

    @objc func defaultAspectPicked(_ sender: NSPopUpButton) {
        let i = sender.indexOfSelectedItem
        guard i >= 0, i < StillSettings.aspects.count, TestScript.path == nil else { return }
        UserDefaults.standard.set(StillSettings.aspects[i].value, forKey: StillSettings.aspectKey)
    }

    @objc func toggleTooltips(_ sender: NSButton) {
        UserDefaults.standard.set(sender.state == .on, forKey: Prefs.tooltipsKey)
        Tooltips.refresh()
        NotificationCenter.default.post(name: Prefs.changed, object: nil)
    }
}

// `Rendre --link-run <job.json>` (the gates' rhinolink): a send from Rhino merged with no window, written to a file.
if AppPaths.devBuild, let i = CommandLine.arguments.firstIndex(of: "--link-run"), i + 1 < CommandLine.arguments.count {
    let ok = MainActor.assumeIsolated { RhinoLink.runJob(CommandLine.arguments[i + 1]) }
    exit(ok ? 0 : 1)
}

// `Rendre --write-help-book <dir>` (scripts/make_app.sh): writes Rendre Help's pages and exits.
if AppPaths.devBuild, let i = CommandLine.arguments.firstIndex(of: "--write-help-book"), i + 1 < CommandLine.arguments.count {
    let dir = URL(fileURLWithPath: CommandLine.arguments[i + 1])
    let ok = MainActor.assumeIsolated { () -> Bool in
        _ = NSApplication.shared
        let app = AppDelegate(); defer { withExtendedLifetime(app) {} }   // the menus hold it weakly
        NSApp.mainMenu = MainMenu.build(app: app, recent: NSMenu())
        do { try HelpBook.write(to: dir); return true } catch { print("help book: \(error)"); return false }
    }
    exit(ok ? 0 : 1)
}

// `Rendre --bake-swatches <dir>` (scripts/make_app.sh): traces every library swatch missing from <dir> into it and exits.
if AppPaths.devBuild, let i = CommandLine.arguments.firstIndex(of: "--bake-swatches"), i + 1 < CommandLine.arguments.count {
    setenv("RENDRE_SWATCH_CACHE", CommandLine.arguments[i + 1], 1)
    setenv("RENDRE_SWATCH_NO_BUNDLE", "1", 1)
    setenv("RENDRE_SWATCH_DISPERSION", "basic", 1)
    let ok = MainActor.assumeIsolated { () -> Bool in
        _ = NSApplication.shared
        let sw = Swatches.shared
        guard sw.catalog != nil else { print("bake: no material library"); return false }
        let t0 = Date()
        var last = -1
        // both modes of Advanced dispersion: basic for every row, then advanced for the rows that split light
        for pass in 0 ..< 2 {
            if pass == 1 { sw.setDispersionAdvanced(true) }
            while sw.pending > 0 || sw.inFlight {
                if sw.stageFailed { print("bake: the swatch stage failed"); return false }
                if sw.pending != last, sw.pending % 50 == 0 { print("bake: \(sw.pending) to go"); last = sw.pending }
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
                sw.pump()
            }
        }
        print(String(format: "bake: done in %.1f s, %d stale removed", Date().timeIntervalSince(t0), sw.pruneCache()))
        return true
    }
    exit(ok ? 0 : 1)
}

// `Rendre --movie <scene> --out <film> …` (rendre-cli movie): the scene's animation rendered with no window.
if let i = CommandLine.arguments.firstIndex(of: "--movie") {
    MainActor.assumeIsolated { MovieCommand.main(Array(CommandLine.arguments.dropFirst(i + 1))) }
}

// A script run neither reopens the windows an earlier run left nor leaves its own to be reopened.
if MainActor.assumeIsolated({ TestScript.path }) != nil {
    UserDefaults.standard.setVolatileDomain(["ApplePersistenceIgnoreState": true], forName: UserDefaults.argumentDomain)
    TestScript.keepBehind()
}
let app = NSApplication.shared
_ = DocController()   // the first NSDocumentController made becomes the shared one
let appDelegate = AppDelegate()
app.delegate = appDelegate
app.setActivationPolicy(.regular)
app.run()
