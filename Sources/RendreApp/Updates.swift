import AppKit
import Sparkle

/// In-app updates (Sparkle 2): the build pill or Rendre › Check for Updates… asks the feed named by SUFeedURL; a newer
/// build (CFBundleVersion, the Mac's build stamp) downloads, its EdDSA signature is checked against SUPublicEDKey, and
/// one click installs it and relaunches. The updater also checks on its own once a day (SUEnableAutomaticChecks).
/// Off under a test script and in a bundle without a feed (`swift run`), where the pill falls back to About.
@MainActor
enum Updates {
    private static var controller: SPUStandardUpdaterController?

    static var available: Bool { controller != nil }

    static func start() {
        guard TestScript.path == nil, Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") != nil else { return }
        controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
    }

    static func check() {
        guard let c = controller else { (NSApp.delegate as? AppDelegate)?.showAbout(nil); return }
        c.checkForUpdates(nil)
    }

    static var canCheck: Bool { controller?.updater.canCheckForUpdates ?? true }
}
