import AppKit
import RendreShared

/// The menu bar. Every command the stage panel, cards, drawers, parts and the Light Rig offer is an item here, in
/// the menu a Mac app puts it in. Each item Rendre makes carries an identifier ("render.still"): Help topics name
/// commands by it. Items act on the key window's document through the
/// responder chain and validate there (Document+Menus.swift), so they gray out when they cannot act.
@MainActor
enum MainMenu {
    static func item(_ id: String, _ title: String, _ action: Selector?, _ key: String = "",
                     _ mods: NSEvent.ModifierFlags = .command, target: AnyObject? = nil) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
        if !key.isEmpty { i.keyEquivalentModifierMask = mods }
        i.target = target
        i.identifier = NSUserInterfaceItemIdentifier(id)
        return i
    }

    static func build(app: AppDelegate, recent: NSMenu) -> NSMenu {
        let main = NSMenu()
        func top(_ title: String, _ items: [NSMenuItem]) -> NSMenu {
            let m = NSMenu(title: title)
            items.forEach(m.addItem)
            let host = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            host.submenu = m
            main.addItem(host)
            return m
        }
        func head(_ s: String) -> NSMenuItem { .sectionHeader(title: s) }
        typealias D = Document

        let services = NSMenuItem(title: "Services", action: nil, keyEquivalent: "")
        services.submenu = NSMenu(title: "Services")
        NSApp.servicesMenu = services.submenu
        _ = top("Rendre", [
            item("app.about", "About Rendre", #selector(AppDelegate.showAbout(_:)), target: app),
            item("app.updates", "Check for Updates…", #selector(AppDelegate.checkForUpdates(_:)), target: app),
            .separator(),
            item("app.preferences", "Preferences…", #selector(AppDelegate.showPreferences(_:)), ",", target: app),
            .separator(),
            services,
            .separator(),
            item("app.hide", "Hide Rendre", #selector(NSApplication.hide(_:)), "h"),
            item("app.hideOthers", "Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]),
            item("app.showAll", "Show All", #selector(NSApplication.unhideAllApplications(_:))),
            .separator(),
            item("app.quit", "Quit Rendre", #selector(NSApplication.terminate(_:)), "q"),
        ])

        let recentHost = item("file.recent", "Open Recent", nil)
        recentHost.submenu = recent
        _ = top("File", [
            item("file.new", "New", #selector(NSDocumentController.newDocument(_:)), "n"),
            item("file.open", "Open…", #selector(NSDocumentController.openDocument(_:)), "o"),
            recentHost,
            item("file.reopenLast", "Reopen Last Session", #selector(AppDelegate.reopenLastSession(_:)), target: app),
            .separator(),
            item("file.close", "Close", #selector(NSWindow.performClose(_:)), "w"),
            item("file.save", "Save", #selector(NSDocument.save(_:)), "s"),
            item("file.saveAs", "Save As…", #selector(NSDocument.saveAs(_:)), "s", [.command, .shift]),
            item("file.saveVersion", "Save as New Version", #selector(D.saveAsNewVersion(_:)), "s", [.command, .option]),
            item("file.duplicate", "Duplicate", #selector(NSDocument.duplicate(_:))),
            RevertMenuSource.submenu(),
            .separator(),
            item("file.import", "Import Model…", #selector(D.importModel(_:)), "i", [.command, .shift]),
            item("file.loadScene", "Load Scene…", #selector(D.loadScene(_:))),
            item("file.addToScene", "Add to Scene on Import", #selector(D.toggleAddToScene(_:))),
            item("file.clear", "Clear Scene", #selector(D.clearScene(_:)), "\u{8}", [.command, .option]),
            .separator(),
            item("file.export", "Export…", #selector(D.openExport(_:)), "e", [.command, .option]),
            item("file.exportGLB", "Export GLB for Rhino / Blender…", #selector(D.exportGLB(_:))),
            item("file.exportManifest", "Export Manifest…", #selector(D.exportManifest(_:))),
            item("file.shareLink", "Copy Share Link", #selector(D.copyShareLink(_:))),
            item("file.saveImage", "Save Image…", #selector(D.saveImage(_:)), "e", [.command, .shift]),
            .separator(),
            item("file.swapAfterImage", "Swap AfterImage…", #selector(AfterImageRetouch.swapAfterImage(_:))),
        ])

        _ = top("Edit", [
            item("edit.undo", "Undo", Selector(("undo:")), "z"),
            item("edit.redo", "Redo", Selector(("redo:")), "z", [.command, .shift]),
            .separator(),
            item("edit.cut", "Cut", #selector(NSText.cut(_:)), "x"),
            item("edit.copy", "Copy", #selector(NSText.copy(_:)), "c"),
            item("edit.paste", "Paste", #selector(NSText.paste(_:)), "v"),
            item("edit.delete", "Delete", #selector(NSText.delete(_:))),
            item("edit.selectAll", "Select All", #selector(NSText.selectAll(_:)), "a"),
            .separator(),
            item("edit.findMaterial", "Find Material…", #selector(D.findMaterial(_:)), "f"),
            .separator(),
            item("edit.editMaterial", "Edit Material", #selector(D.editMaterialMenu(_:))),
            item("edit.resetMaterial", "Reset Material", #selector(D.resetMaterialMenu(_:))),
            item("edit.chooseImage", "Choose Image…", #selector(D.chooseImage(_:))),
            item("edit.label", "Add Label…", #selector(D.chooseLabel(_:))),
            item("edit.paint", "Paint", #selector(D.togglePaint(_:))),
            item("edit.reliefCarve", "Relief Carve", #selector(D.reliefCarveMenu(_:))),
            item("edit.volumeField", "Volume Field", #selector(D.volumeFieldMenu(_:))),
            item("edit.hidePart", "Hide Part", #selector(D.togglePartVisibleMenu(_:))),
            item("edit.deselect", "Deselect Part", #selector(D.deselectPartMenu(_:))),
            partSubmenu(),
        ])

        _ = top("View", [
            item("view.reset", "Reset View", #selector(D.resetView(_:)), "0"),
            item("view.frameAll", "Frame All", #selector(D.frameAll(_:))),
            item("view.straighten", "Auto-straighten", #selector(D.autoStraighten(_:))),
            guidesSubmenu(),
            .separator(),
            item("view.environment", "Environment", #selector(D.showEnvironmentTab(_:)), "1"),
            item("view.materials", "Materials", #selector(D.showMaterialsTab(_:)), "2"),
            item("view.editor", "Material Editor", #selector(D.showEditorTab(_:)), "3"),
            item("view.batch", "Batch", #selector(D.showBatchTab(_:)), "4"),
            .separator(),
            item("view.lookAnimation", "Show Look / Animation", #selector(D.toggleLookAnimation(_:))),
            item("view.main", "Show Main Panel", #selector(D.toggleMainPanel(_:))),
            item("view.parts", "Show Parts", #selector(D.toggleParts(_:)), "p", [.command, .option]),
            item("view.sidebar", "Show Sidebar", #selector(D.toggleSidebar(_:)), "s", [.command, .control]),
            item("view.gumball", "Show Gumball", #selector(D.toggleGumball(_:))),
            item("view.behind", "Surround Behind the Model", #selector(D.toggleBehindMenu(_:))),
            item("view.background", "Background Color…", #selector(D.showBackgroundColor(_:))),
            item("view.hdri", "Edit HDRI…", #selector(D.editHDRI(_:))),
            item("view.envImage", "Environment from Image…", #selector(D.environmentFromImage(_:))),
            .separator(),
            item("view.region", "Region Render", #selector(D.toggleRegion(_:))),
            item("view.compare", "Compare A / B", #selector(D.compareAB(_:))),
            item("view.cancelCompare", "Cancel Compare", #selector(D.cancelCompareMenu(_:))),
            item("view.lens", "Lens", #selector(D.toggleLens(_:))),
            item("view.explodre", "Explodre", #selector(D.toggleExplodre(_:))),
            item("view.measure", "Measure", #selector(D.toggleMeasure(_:))),
            item("view.markup", "Markup", #selector(D.toggleMarkup(_:))),
            item("view.stats", "Show Render Stats", #selector(D.toggleStatsHUD(_:))),
            .separator(),
            item("view.fullScreen", "Enter Full Screen", #selector(NSWindow.toggleFullScreen(_:)), "f", [.command, .control]),
        ])

        let presetHost = item("light.preset", "Light Preset", nil)
        let presets = NSMenu(title: "Light Preset")
        for p in (try? SharedData.lightPresets(in: AppPaths.shared).presets) ?? [] {
            let i = item("light.preset.\(p.id)", p.name, #selector(D.applyLightPresetMenu(_:)))
            i.representedObject = p.id
            presets.addItem(i)
        }
        presetHost.submenu = presets
        var render: [NSMenuItem] = [
            head("Still"),
            item("render.still", "Render Still…", #selector(D.renderStill(_:)), "r"),
            item("render.passes", "Render Passes…", #selector(D.renderPasses(_:))),
            item("render.contactSheet", "Contact Sheet…", #selector(D.contactSheet(_:))),
            item("render.stop", "Stop Render", #selector(D.stopRenderMenu(_:)), "."),
            item("render.transparent", "Transparent Background", #selector(D.toggleTransparentMenu(_:))),
            item("render.denoise", "Denoise Finished Stills", #selector(D.toggleDenoiseMenu(_:))),
            item("render.recipe", "Recipe in Renders", #selector(D.toggleRecipeInRenders(_:))),
            item("render.useOthers", "Use Other Computers", #selector(D.toggleUseOtherComputers(_:))),
            item("render.computers", "Computers…", #selector(D.showComputers(_:))),
            .separator(),
            head("Shots"),
            item("shots.open", "Shots…", #selector(D.openShotsMenu(_:))),
            item("shots.preview", "Preview Shot", #selector(D.previewShotMenu(_:))),
            item("shots.render", "Render Shot…", #selector(D.renderShotMenu(_:))),
            item("shots.save", "Save as New Shot…", #selector(D.saveShotMenu(_:))),
            .separator(),
            head("Film"),
            item("film.open", "Film…", #selector(D.openFilmMenu(_:))),
            item("film.capture", "Capture Key", #selector(D.captureKeyMenu(_:)), "k", [.command, .option]),
            item("film.prev", "Previous Key", #selector(D.previousKeyMenu(_:)), "["),
            item("film.next", "Next Key", #selector(D.nextKeyMenu(_:)), "]"),
            item("film.delete", "Delete Key", #selector(D.deleteKeyMenu(_:))),
            item("film.clear", "Clear All Keys", #selector(D.clearKeysMenu(_:))),
            item("film.preview", "Play Animation", #selector(D.previewFilmMenu(_:))),
            item("film.render", "Render Animation…", #selector(D.renderFilmMenu(_:))),
            item("film.info", "Save Render Info…", #selector(D.saveFilmInfoMenu(_:))),
            item("film.animateBreakup", "Animate Breakup", #selector(D.animateBreakupMenu(_:))),
            .separator(),
            head("Turntable"),
            item("turntable.open", "Turntable…", #selector(D.openTurntableMenu(_:))),
            item("turntable.preview", "Preview Turntable", #selector(D.previewTurntableMenu(_:))),
            item("turntable.record", "Render Turntable…", #selector(D.recordTurntableMenu(_:))),
        ]
        if Document.mutated("menuDeadItem") { render.append(item("render.dead", "Dead Item", Selector(("rendreNoSuchAction:")))) }
        if Document.mutated("menuDupKey") { render.first { $0.identifier?.rawValue == "film.prev" }?.keyEquivalent = "r" }
        _ = top("Render", render)
        _ = top("Batch", [
            item("batch.addStill", "Add Still to Batch", #selector(D.addToBatchMenu(_:)), "b", [.command, .shift]),
            item("batch.addFilm", "Add Animation to Batch", #selector(D.addFilmToBatchMenu(_:))),
            .separator(),
            item("batch.start", "Start Batch", #selector(D.startBatchMenu(_:))),
            item("batch.pause", "Pause Batch", #selector(D.pauseBatchMenu(_:))),
            item("batch.clearDone", "Clear Finished", #selector(D.clearFinishedMenu(_:))),
            item("batch.budget", "Time Budget", #selector(D.toggleBudgetMenu(_:))),
            .separator(),
            item("batch.reveal", "Show Batch Folder in Finder", #selector(D.revealBatchFolderMenu(_:))),
        ])
        _ = top("Light", [
            item("light.show", "Show Light Rig", #selector(D.toggleLightRigMenu(_:))),
            presetHost,
            item("light.add", "Add Light", #selector(D.addLightMenu(_:))),
            item("light.clear", "Clear Lights", #selector(D.clearLightsMenu(_:))),
        ])

        let win = top("Window", [
            item("window.minimize", "Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"),
            item("window.zoom", "Zoom", #selector(NSWindow.performZoom(_:))),
            .separator(),
            item("window.front", "Bring All to Front", #selector(NSApplication.arrangeInFront(_:))),
        ])
        NSApp.windowsMenu = win
        let help = top("Help", [item("help.rendre", "Rendre Help", #selector(AppDelegate.showHelp(_:)), "?", target: app)])
        NSApp.helpMenu = help
        help.delegate = app as? NSMenuDelegate   // opening Help reads the controls afresh for its search
        return main
    }

    /// Edit › Part: the selected part's own menu (the one a right-click opens), filled each time it opens, so every
    /// action a part has is reachable from the keyboard (⌃F2 into the menu bar).
    /// View › Composition Guides: one choice of four, drawn on the safe box only.
    static func guidesSubmenu() -> NSMenuItem {
        let host = item("view.guides", "Composition Guides", nil)
        let m = NSMenu(title: "Composition Guides")
        for (id, title) in zip(Prefs.safeGuideIds, ["None", "Rule of Thirds", "Center", "Thirds and Center"]) {
            let i = item("view.guides.\(id)", title, #selector(Document.setSafeGuides(_:)))
            i.representedObject = id
            m.addItem(i)
        }
        host.submenu = m
        return host
    }

    static func partSubmenu() -> NSMenuItem {
        let host = item("edit.part", "Part", nil)
        let m = NSMenu(title: "Part")
        m.autoenablesItems = false
        m.delegate = PartMenuSource.shared
        host.submenu = m
        return host
    }

    // MARK: lookup

    /// Every item under the main menu with its title path (["Light", "Light Preset", "Sweep"]), depth first.
    static func all(_ menu: NSMenu? = NSApp.mainMenu, _ path: [String] = []) -> [(item: NSMenuItem, path: [String])] {
        guard let menu else { return [] }
        var out: [(NSMenuItem, [String])] = []
        for it in menu.items {
            let p = path + [it.title]
            if !path.isEmpty { out.append((it, p)) }
            if let sub = it.submenu { out += all(sub, p) }
        }
        return out
    }

    static func item(id: String) -> NSMenuItem? { all().first { $0.item.identifier?.rawValue == id }?.item }

    static func path(of item: NSMenuItem) -> [String] {
        var p = [item.title], m = item.menu
        while let cur = m, let sup = cur.supermenu, let host = sup.items.first(where: { $0.submenu === cur }) {
            p.insert(host.title, at: 0); m = sup
        }
        return p
    }

    /// The key equivalent as the menu draws it: ⌃⌥⇧⌘ then the key.
    static func keyLabel(_ it: NSMenuItem) -> String {
        guard !it.keyEquivalent.isEmpty else { return "" }
        let m = it.keyEquivalentModifierMask
        var s = ""
        if m.contains(.control) { s += "⌃" }
        if m.contains(.option) { s += "⌥" }
        if m.contains(.shift) || it.keyEquivalent == "?" { s += "⇧" }
        if m.contains(.command) { s += "⌘" }
        switch it.keyEquivalent {
        case "\u{8}": s += "⌫"
        case "?": s += "/"
        default: s += it.keyEquivalent.uppercased()
        }
        return s
    }
}

/// Fills Edit › Part from the key window's selected part (Document.partMenu).
@MainActor
final class PartMenuSource: NSObject, NSMenuDelegate {
    static let shared = PartMenuSource()
    /// A script's document (a script run's app is never active, so it has no key window).
    var scriptDocument: Document?
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let doc = scriptDocument ?? (NSApp.keyWindow?.windowController?.document as? Document) ?? (NSDocumentController.shared.currentDocument as? Document)
        guard !Document.mutated("partSubmenuEmpty"), let d = doc, let sel = d.viewport?.selectedPart, sel >= 0, let src = d.partMenu(sel) else {
            menu.addItem(.sectionHeader(title: "Select a part first")); return
        }
        for it in src.items { src.removeItem(it); menu.addItem(it) }
    }
}
