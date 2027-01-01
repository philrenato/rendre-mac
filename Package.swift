// swift-tools-version:6.0
import PackageDescription

// scripts/build_universal.sh puts the vendored libraries of the architectures in ARCHS into vendor/universal/ (joined with
// lipo when there are two, copied when there is one, so an Intel Mac links an x86_64-only set); with it present everything
// links from there, otherwise the arm64 libraries in vendor/ are used
import Foundation
let universalDir = Context.packageDirectory + "/vendor/universal"
let hasUniversal = FileManager.default.fileExists(atPath: universalDir + "/opennurbs/lib/libopennurbsStatic.a")
let oidnLib = Context.packageDirectory + (hasUniversal ? "/vendor/universal/oidn/lib" : "/vendor/oidn/lib")
let nurbsDir = Context.packageDirectory + "/vendor/opennurbs"
let nurbsLib = hasUniversal ? universalDir + "/opennurbs" : nurbsDir
// Sparkle 2 (in-app updates), fetched by scripts/fetch_sparkle.sh; make_app.sh embeds the framework
let sparkleDir = Context.packageDirectory + "/vendor/sparkle"

let package = Package(
    name: "RendreMac",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "rendre-cli", targets: ["rendre-cli"]),
        .executable(name: "Rendre", targets: ["RendreApp"]),
        .executable(name: "RendreCheck", targets: ["RendreCheck"]),
    ],
    targets: [
        // optimized in debug builds too: a thread scene is millions of triangles built at load
        .target(name: "RendreDoc", swiftSettings: [.unsafeFlags(["-O"])]),
        .target(name: "RendreImport"),
        .target(name: "RendreShared"),
        .target(
            name: "COIDN",
            linkerSettings: [.unsafeFlags(["-L" + oidnLib, "-Xlinker", "-rpath", "-Xlinker", oidnLib])]
        ),
        .target(name: "RendreDenoise", dependencies: ["COIDN"]),
        .target(
            name: "COpenNURBS",
            cxxSettings: [
                .define("ON_COMPILER_CLANG"), .define("ON_RUNTIME_APPLE"),
                .unsafeFlags(["-std=c++17", "-ffp-contract=off", "-I" + nurbsDir + "/src", "-w"]),
            ],
            linkerSettings: [
                .unsafeFlags(["-L" + nurbsLib + "/lib"]),
                .linkedLibrary("opennurbsStatic"), .linkedLibrary("rnmath"), .linkedLibrary("zlib"), .linkedLibrary("c++"),
                .linkedFramework("CoreGraphics"), .linkedFramework("CoreText"), .linkedFramework("Foundation"),
            ]
        ),
        .target(name: "RendreGPU", dependencies: ["RendreImport", "RendreShared"]),
        // the exact .3dm path: COpenNURBS's Brep mirrors cut by centina/centina_exact.js in JavaScriptCore
        .target(name: "RendreExact", dependencies: ["COpenNURBS", "RendreDoc"], linkerSettings: [.linkedFramework("JavaScriptCore")]),
        // optimized in debug builds too: the app packs and solves whole scenes (Explodre's sweep is 100× slower unoptimized)
        .target(name: "RendreScene", dependencies: ["RendreDoc", "RendreImport", "RendreShared"], swiftSettings: [.unsafeFlags(["-O"])]),
        .executableTarget(name: "rendre-cli", dependencies: ["RendreDoc", "RendreImport", "RendreGPU", "RendreShared", "RendreScene", "RendreExact"]),
        // Superimpute's machine-independent parts: frames, messages, the sample pool, raw rows, the computers list, the SSH link
        // zstd 1.5.7's decoder (BSD, licenses/zstd-LICENSE.txt): rows from another computer arrive compressed
        .target(name: "CZstd", cSettings: [.define("ZSTD_DISABLE_ASM"), .define("ZSTD_LEGACY_SUPPORT", to: "0"), .define("ZSTD_MULTITHREAD", to: "0"),
                                            .headerSearchPath("lib"), .unsafeFlags(["-O2"])]),
        .target(name: "RendreSuperimpute", dependencies: ["CZstd"]),
        .executableTarget(name: "RendreApp", dependencies: ["RendreDoc", "RendreImport", "RendreGPU", "RendreShared", "RendreScene", "RendreDenoise", "COpenNURBS", "RendreExact", "RendreSuperimpute"],
                          swiftSettings: [.unsafeFlags(["-F", sparkleDir])],
                          linkerSettings: [.unsafeFlags(["-F", sparkleDir, "-framework", "Sparkle", "-Xlinker", "-rpath", "-Xlinker", sparkleDir])]),
        // the Intel check: one app that times the kernels, renders fixed scenes, denoises and reads CAD, and writes a report
        .executableTarget(name: "RendreCheck", dependencies: ["COIDN", "RendreDoc", "RendreImport", "RendreGPU", "RendreShared", "RendreScene", "RendreDenoise", "COpenNURBS", "RendreExact"]),
    ]
)
