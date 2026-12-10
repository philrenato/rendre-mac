import AppKit

/// Rendre › About Rendre: the suite's credits panel (AboutCredits.swift) filled in for this app.
extension AppPaths {
    /// OpenSourceLicenses.json: make_app.sh writes it into Resources; a dev run reads RENDRE_LICENSES_JSON or build/.
    static var licensesJSON: URL {
        if let p = env("RENDRE_LICENSES_JSON") { return URL(fileURLWithPath: p) }
        if let b = bundled { return b.appendingPathComponent("OpenSourceLicenses.json") }
        return repo.appendingPathComponent("build/OpenSourceLicenses.json")
    }
}

@MainActor
enum RendreAbout {
    static func credits() -> AboutCredits {
        var c = AboutCredits(name: "Rendre", version: AboutCredits.bundleVersion(),
                             description: "A path tracer for design students, on Metal.",
                             appURL: URL(string: "https://renato.design/rendre"), licensesBundlePath: AppPaths.licensesJSON.path)
        c.dark = true
        // a gate's reds (script runs only): each breaks one thing the About gate checks
        if Document.mutated("aboutWrongLink") { c.authorURL = URL(string: "https://renato.design/phil")! }
        if Document.mutated("aboutNotFloating") { c.floating = false }
        if Document.mutated("aboutDropsComponent") { c.licensesFilter = { !$0.notices.hasPrefix("openNURBS") } }
        return c
    }

    static func show() { AboutCreditsPanel.show(credits()) }
}
