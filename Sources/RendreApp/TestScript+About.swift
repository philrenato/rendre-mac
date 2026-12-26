import AppKit

/// The script's hold on About Rendre and its Open-source licenses window.
///   about {do: "open"} — Rendre › About Rendre through the app delegate (the menu item's action); records `about`
///   about {do: "state"} — records `about` (open, floating, modal, resizable, appearance, each credit line's text and link)
///   about {do: "licenses"} — presses "Open-source licenses"; records `licenses` (the window, its components, texts shown)
///   about {do: "text", id: "license"|"disclaimer", path?} — presses the copyright line's button; records `pressed` and the window's `text`
///   about {do: "prefs"} — opens Preferences beside it; records `prefsVisible` and `about`
///   about {do: "shot", path} — the open About panel and licenses window drawn side by side into one PNG
///   about {do: "close"} — closes the About panel and the licenses window
extension TestScript {
    func aboutStep(_ a: [String: Any], _ rec: inout [String: Any]) async throws {
        switch a["do"] as? String ?? "" {
        case "open":
            (NSApp.delegate as? AppDelegate)?.showAbout(nil)
            try await Task.sleep(nanoseconds: 400_000_000)
            rec["about"] = AboutCreditsPanel.state()
        case "state":
            rec["about"] = AboutCreditsPanel.state()
            rec["licenses"] = LicensesPanel.state()
        case "licenses":
            rec["pressed"] = AboutCreditsPanel.press("about.licenses")
            try await Task.sleep(nanoseconds: 500_000_000)
            rec["licenses"] = LicensesPanel.state()
            rec["about"] = AboutCreditsPanel.state()
        case "text":
            rec["pressed"] = AboutCreditsPanel.press("about.own." + (a["id"] as? String ?? "license"))
            try await Task.sleep(nanoseconds: 300_000_000)
            let title = "rendre: " + (a["id"] as? String ?? "license")
            let win = NSApp.windows.first { $0.isVisible && $0.title.lowercased() == title }
            rec["text"] = ((win?.contentView as? NSScrollView)?.documentView as? NSTextView)?.string
            if let win, let path = a["path"] as? String { rec["shot"] = try screenshot(win, path) }
        case "prefs":
            (NSApp.delegate as? AppDelegate)?.showPreferences(nil)
            try await Task.sleep(nanoseconds: 400_000_000)
            rec["prefsVisible"] = (NSApp.delegate as? AppDelegate)?.preferencesIfBuilt != nil
            rec["about"] = AboutCreditsPanel.state()
        case "shot":
            // About and the licenses window drawn side by side into one PNG (the windows' contents, offscreen)
            let wins = [AboutCreditsPanel.window, LicensesPanel.window].compactMap { $0 }.filter { $0.isVisible }
            let reps: [NSBitmapImageRep] = wins.compactMap { w in
                guard let v = w.contentView, let r = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return nil }
                v.cacheDisplay(in: v.bounds, to: r)
                return r
            }
            guard !reps.isEmpty, let path = a["path"] as? String else { throw TestError("about shot: nothing open") }
            let gap = 24, pad = 24
            let w = reps.map(\.pixelsWide).reduce(0, +) + gap * (reps.count - 1) + pad * 2, h = (reps.map(\.pixelsHigh).max() ?? 0) + pad * 2
            guard let out = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                             isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
                  let ctx = NSGraphicsContext(bitmapImageRep: out) else { throw TestError("about shot: no canvas") }
            NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = ctx
            NSColor(white: 0.12, alpha: 1).setFill(); NSRect(x: 0, y: 0, width: w, height: h).fill()
            var x = pad
            for r in reps {
                let img = NSImage(size: NSSize(width: r.pixelsWide, height: r.pixelsHigh)); img.addRepresentation(r)
                img.draw(in: NSRect(x: x, y: h - pad - r.pixelsHigh, width: r.pixelsWide, height: r.pixelsHigh))
                x += r.pixelsWide + gap
            }
            NSGraphicsContext.restoreGraphicsState()
            guard let png = out.representation(using: .png, properties: [:]) else { throw TestError("about shot: no png") }
            try png.write(to: URL(fileURLWithPath: path))
            rec["path"] = path; rec["size"] = [w, h]
        case "close":
            AboutCreditsPanel.close(); LicensesPanel.close()
            try await Task.sleep(nanoseconds: 200_000_000)
            rec["about"] = AboutCreditsPanel.state()
        default: throw TestError("about: unknown do \(a["do"] ?? "?")")
        }
    }
}
