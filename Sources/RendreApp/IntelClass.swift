import AppKit
import RendreGPU

/// What this Mac cannot do the way Rendre does it, and says so where the feature would be: a short mark in the menu, a toast when
/// the command is chosen. A feature that fails or is clearly worse on a class of Mac is switched off there, not shipped degraded.
/// The same table is the Help topic "On Intel Macs" (HelpTopics).
enum IntelClass {
    struct Item {
        let id: String        // the menu command's identifier, or a name for what has no menu item
        let name: String
        let why: String
        let when: When
    }
    enum When { case noRayTracing, intelBuild }

    /// Features switched off on a class of Mac because a test showed them failing or clearly worse there. Empty until a test says so.
    static let items: [Item] = [
        Item(id: "view.explodre", name: "Explodre", why: "it moves parts, which the BVH kernel's scene cannot take", when: .noRayTracing),
        Item(id: "view.gumball", name: "Gumball (move, turn, resize)", why: "it moves parts, which the BVH kernel's scene cannot take", when: .noRayTracing),
        Item(id: "view.region", name: "Region Render", why: "the BVH kernel traces whole frames", when: .noRayTracing),
        Item(id: "render.passes", name: "Render Passes", why: "the BVH kernel's object and part ids differ from the ray-traced ones", when: .noRayTracing),
        Item(id: "recut", name: "Exact-surface view cuts", why: "re-cutting replaces the scene's geometry", when: .noRayTracing),
        Item(id: "wriggler", name: "Send to Wriggler", why: "it poses parts, which the BVH kernel's scene cannot take", when: .noRayTracing),
    ]

    static var isIntelBuild: Bool {
        #if arch(x86_64)
        return true
        #else
        return false
        #endif
    }

    /// The Mac's GPU has no hardware ray tracing, or its kernel did not compile, or RENDRE_NO_RT=1 (a test): the BVH walk runs.
    static var noRayTracing: Bool {
        if let b = Kernels.knownBackend { return b == .bvh }
        guard let d = GPUContext.preferredDevice() else { return true }
        return !d.supportsRaytracing || GPUOverrides.noRT
    }

    static func off(_ id: String) -> Bool {
        guard let it = items.first(where: { $0.id == id }) else { return false }
        return it.when == .intelBuild ? isIntelBuild : noRayTracing
    }

    /// True (and a toast says why) when the feature is off on this Mac.
    @MainActor static func blocked(_ id: String, _ vp: Viewport?) -> Bool {
        guard off(id), let it = items.first(where: { $0.id == id }) else { return false }
        vp?.flash("\(it.name) is off on this Mac: \(it.why).", seconds: 3)
        return true
    }

    /// The menu title's mark.
    static let menuMark = " (off on this Mac)"
}
