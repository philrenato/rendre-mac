import Foundation

/// Where the app's data lives: inside Rendre.app/Contents/Resources when bundled (scripts/make_app.sh
/// copies kernels/, shared/ and env/ there), else the repository this source file sits in (assets/ holds the
/// boot object, the font and the environments).
enum AppPaths {
    static let repo: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    static var bundled: URL? {
        guard let r = Bundle.main.resourceURL else { return nil }
        let k = r.appendingPathComponent("kernels/native/trace_lean.metal")
        return FileManager.default.fileExists(atPath: k.path) ? r : nil
    }

    static var root: URL { bundled ?? repo }

    /// A dev build (make_app.sh marks its Info.plist RendreDevBuild) or the bare
    /// executable: only these read the test script, the gate mutations and the RENDRE_* folder overrides.
    nonisolated static let devBuild: Bool = Bundle.main.bundleIdentifier == nil
        || Bundle.main.object(forInfoDictionaryKey: "RendreDevBuild") as? Bool == true
    /// A RENDRE_* override, empty taken as unset; nil in a release build.
    nonisolated static func env(_ key: String) -> String? {
        guard devBuild, let v = ProcessInfo.processInfo.environment[key], !v.isEmpty else { return nil }
        return v
    }
    static var traceLeanKernel: URL { root.appendingPathComponent("kernels/native/trace_lean.metal") }
    /// The web's BVH walk, the path tracer for a GPU without hardware ray tracing.
    static var traceBVHKernel: URL { root.appendingPathComponent("kernels/msl/trace.metal") }
    static var presentKernel: URL { root.appendingPathComponent("kernels/msl/present.metal") }
    static var presentAlphaKernel: URL { root.appendingPathComponent("kernels/msl/present_alpha.metal") }
    /// The present passes with the r489 chromatic-aberration fix (a fringe, never a cast). Used only while CA is above 0: at CA 0 the
    /// fixed kernel measured ~8% slower on a denoised preview (12-07), so a picture with CA off runs r487's kernel (same pixels).
    static var presentCAKernel: URL { root.appendingPathComponent("kernels/msl/present_ca.metal") }
    static var presentAlphaCAKernel: URL { root.appendingPathComponent("kernels/msl/present_alpha_ca.metal") }
    /// The photo form of the tracer and of the present pass (scripts/make_photo.py), used while a photo shows.
    static var photoTraceLeanKernel: URL { root.appendingPathComponent("kernels/native/trace_photo_lean.metal") }
    static var photoTraceBVHKernel: URL { root.appendingPathComponent("kernels/msl/trace_photo.metal") }
    static var photoPresentKernel: URL { root.appendingPathComponent("kernels/msl/present_photo.metal") }
    static var aovMixKernel: URL { root.appendingPathComponent("kernels/msl/aov_mix.metal") }
    static var shared: URL { root.appendingPathComponent("shared", isDirectory: true) }
    /// The exact .3dm cutter (centina/build.sh), the bundle the web edition runs too.
    static var centinaBundle: URL { root.appendingPathComponent("centina/centina_exact.js") }
    /// The STEP/IGES reader (vendor/occt/build.sh): Contents/Helpers when bundled.
    static var occtHelper: URL {
        if let b = bundled { return b.deletingLastPathComponent().appendingPathComponent("Helpers/rendre-occt") }
        return repo.appendingPathComponent("vendor/occt/bin/rendre-occt")
    }
    /// The web edition's boot object: a new document opens it, so a window never starts empty.
    static var defaultObject: URL {
        if let b = bundled { return b.appendingPathComponent("default_object.glb") }
        return repo.appendingPathComponent("assets/default_object.glb")
    }
    /// The wordmark's face, Syne Bold, as the web edition uses it.
    static var wordmarkFont: URL {
        if let b = bundled { return b.appendingPathComponent("fonts/syne-700.woff2") }
        return repo.appendingPathComponent("assets/fonts/syne-700.woff2")
    }
    /// The Wriggler app (vendor/wriggler/web; make_app.sh bundles it as Resources/wriggler).
    static var wriggler: URL {
        if let b = bundled { return b.appendingPathComponent("wriggler", isDirectory: true) }
        return repo.appendingPathComponent("vendor/wriggler/web", isDirectory: true)
    }
    /// RENDRE_ENV_DIR replaces the environment folder (test runs supply one holding a damaged dome).
    static var environments: URL {
        if let d = env("RENDRE_ENV_DIR") { return URL(fileURLWithPath: d, isDirectory: true) }
        if let b = bundled { return b.appendingPathComponent("env", isDirectory: true) }
        return repo.appendingPathComponent("assets/env", isDirectory: true)
    }
}
