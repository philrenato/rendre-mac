import CoreGraphics
import Foundation
import ImageIO
import Metal
import UniformTypeIdentifiers
import RendreDenoise
import RendreGPU
import RendreScene
import RendreShared
import RendreSuperimpute

enum StillFormat: String, CaseIterable, Sendable {
    case png8, png16, jpeg, hdr, tiff16, exr, passes
    var ext: String { isEXR ? "exr" : self == .jpeg ? "jpg" : self == .hdr ? "heic" : self == .tiff16 ? "tif" : "png" }
    var title: String { ["PNG · 8-bit", "PNG · 16-bit", "JPEG", "HDR photo", "TIFF · 16-bit", "EXR · float", "EXR · layered passes"][Self.allCases.firstIndex(of: self)!] }
    var type: UTType { isEXR ? UTType("com.ilm.openexr-image") ?? .data : self == .jpeg ? .jpeg : self == .hdr ? .heic : self == .tiff16 ? .tiff : .png }
    var isEXR: Bool { self == .exr || self == .passes }
    /// Display-encoded pixels (the present pass), as the PNGs: what the catcher, AfterImage and the recipe read.
    var isDisplay: Bool { !isEXR }
    /// Carries an alpha channel: a JPEG and an HDR photo take the background color behind the model instead.
    var hasAlpha: Bool { self != .jpeg && self != .hdr }
    /// This Mac can write it.
    var available: Bool { self != .hdr || HDRPhoto.available }
    var bits: Int { self == .png16 || self == .tiff16 ? 16 : 8 }
    static let jpegQuality = 0.92
}

/// Units a print size is typed in.
enum SizeUnit: String, CaseIterable, Sendable {
    case px, inch = "in", cm
    /// Pixels for `v` of this unit at `dpi`.
    func pixels(_ v: Double, dpi: Double) -> Int {
        switch self { case .px: Int(v.rounded()); case .inch: Int((v * dpi).rounded()); case .cm: Int((v / 2.54 * dpi).rounded()) }
    }
    /// This unit's value for `px` pixels at `dpi`.
    func value(_ px: Int, dpi: Double) -> Double {
        switch self { case .px: Double(px); case .inch: Double(px) / dpi; case .cm: Double(px) / dpi * 2.54 }
    }
    /// A typed value as the field shows it: whole pixels, inches and centimeters to two places.
    func text(_ v: Double) -> String {
        if self == .px { return String(Int(v.rounded())) }
        var t = String(format: "%.2f", v)
        while t.hasSuffix("0") { t.removeLast() }
        if t.hasSuffix(".") { t.removeLast() }
        return t
    }
}

/// What the Render Still sheet sets: the web's Render dialog (size as the long edge, aspect, samples, denoise,
/// transparent background) and the file format.
struct StillSettings: Equatable, Sendable {
    var longEdge = 1920
    var aspect = 1.7778
    var samples = 256
    var denoise = true
    var transparent = false
    var format = StillFormat.png8
    /// The shadow-catcher floor: the floor is traced (lit, flat, no cove) and turned into a grounding shadow over
    /// whatever the picture shows behind it; with Transparent background the PNG is a cutout carrying that shadow in
    /// its alpha. Accurate traces the floor a second time alone and takes the ratio (a gradient floor stays clean and
    /// a reflection survives); Strength scales the shadow.
    var shadowCatcher = false, shadowAccurate = false, shadowStrength = 1.6
    /// Per-part mattes: a folder beside the still holding the beauty and one cutout per part.
    var mattes = false
    /// A backplate (rt.backplate): the still renders as a cutout and lands on this picture, filling the frame.
    var backplate: URL?
    /// An exact pixel size in place of longEdge × aspect (typed W × H, a Batch row's W and H).
    var width: Int?
    var height: Int?
    /// How W × H is typed and shown: the unit, the print resolution (written into the file with in or cm), and whether
    /// typing one edge keeps the aspect.
    var unit = SizeUnit.px
    var dpi = 300.0
    var lockAspect = true

    /// rtDims: the long edge on the longer side, the other side rounded, both even.
    static func dims(_ longEdge: Int, _ aspect: Double) -> (w: Int, h: Int) {
        func ev(_ n: Int) -> Int { n - (n & 1) }
        return aspect >= 1 ? (ev(longEdge), ev(Int((Double(longEdge) / aspect).rounded())))
                           : (ev(Int((Double(longEdge) * aspect).rounded())), ev(longEdge))
    }
    var size: (w: Int, h: Int) {
        if let w = width, let h = height { return (w, h) }
        return Self.dims(longEdge, aspect)
    }

    /// Typed W (axis 0) or H (axis 1) in pixels: with the aspect locked the other edge follows it, else it stays and
    /// the aspect becomes W / H. The size is then exact.
    mutating func typeEdge(_ axis: Int, _ px: Int) {
        let v = min(max(px, 16), Self.maxLongEdge)
        if Document.mutated("imageLongEdgeOnly") { setLongEdge(v); return }
        var (w, h) = size
        let a = abs(aspect - 1.7778) < 1e-3 ? 16.0 / 9 : aspect   // the 16:9 preset is stored to four places
        if axis == 0 { w = v; if lockAspect { h = Int((Double(v) / a).rounded()) } }
        else { h = v; if lockAspect { w = Int((Double(v) * a).rounded()) } }
        w = min(max(w, 16), Self.maxLongEdge); h = min(max(h, 16), Self.maxLongEdge)
        width = w; height = h
        longEdge = max(w, h)
        if !lockAspect { aspect = Double(w) / Double(h) }
    }

    /// An aspect preset or a typed ratio: the long edge stays (the exact size's longer side) and the size follows.
    mutating func setAspect(_ a: Double) {
        guard a > 0.05, a < 20 else { return }
        if let w = width, let h = height { longEdge = max(w, h) }
        width = nil; height = nil
        aspect = a
    }

    /// A long-edge preset (or a typed long edge): the exact size goes.
    mutating func setLongEdge(_ px: Int) {
        longEdge = min(max(px, 16), Self.maxLongEdge)
        width = nil; height = nil
    }

    /// A typed long edge with an exact size set: both edges scale, its shape kept.
    mutating func scaleLongEdge(_ px: Int) {
        let (w, h) = size, k = Double(min(max(px, 16), Self.maxLongEdge)) / Double(max(w, h))
        width = max(16, Int((Double(w) * k).rounded())); height = max(16, Int((Double(h) * k).rounded()))
        longEdge = max(width!, height!)
    }

    /// The print resolution: with in or cm the printed size stays and the pixels follow.
    mutating func setDpi(_ d: Double) {
        guard d >= 1, d <= 2400 else { return }
        let (w, h) = size, was = dpi
        dpi = d
        guard unit != .px else { return }
        let nw = unit.pixels(unit.value(w, dpi: was), dpi: d), nh = unit.pixels(unit.value(h, dpi: was), dpi: d)
        width = min(max(nw, 16), Self.maxLongEdge); height = min(max(nh, 16), Self.maxLongEdge)
        longEdge = max(width!, height!)
    }

    /// The aspect preset this is, or nil (a custom ratio).
    var aspectPreset: Int? { Self.aspects.firstIndex { abs($0.value - aspect) < 1e-3 } }
    /// The long-edge preset this is, or nil (an exact size or a typed long edge).
    var sizePreset: Int? { width == nil ? Self.longEdges.firstIndex { $0.px == longEdge } : nil }

    /// What the image file carries beyond its pixels: JPEG quality, and the print resolution once a size is typed in in or cm.
    var fileProperties: [CFString: Any] {
        var p: [CFString: Any] = [:]
        if format == .jpeg { p[kCGImageDestinationLossyCompressionQuality] = StillFormat.jpegQuality }
        if unit != .px { p[kCGImagePropertyDPIWidth] = dpi; p[kCGImagePropertyDPIHeight] = dpi }
        return p
    }

    /// The Floor shadow (look.floorShadow, 0…1) the still was started with: it scales the catcher's shadow.
    var floorShadow = 1.0
    var catcherStrength: Double { shadowStrength * floorShadow }

    /// "4050 × 6000 px", and with in or cm " · 27 × 40 in at 150 dpi".
    var sizeLine: String {
        let (w, h) = size
        var line = "\(w) × \(h) px"
        if unit != .px {
            line += " · \(unit.text(unit.value(w, dpi: dpi))) × \(unit.text(unit.value(h, dpi: dpi))) \(unit.rawValue) at \(Int(dpi.rounded())) dpi"
        }
        return line
    }

    /// The ratio as W : H for the custom fields: the exact size reduced, else the aspect over 1.
    var ratioText: (String, String) {
        if let w = width, let h = height {
            func g(_ a: Int, _ b: Int) -> Int { b == 0 ? a : g(b, a % b) }
            let k = g(w, h)
            if w / k <= 9999 && h / k <= 9999 { return (String(w / k), String(h / k)) }
        }
        let t = SizeUnit.cm.text
        return aspect >= 1 ? (t(aspect), "1") : ("1", t(1 / aspect))
    }

    /// The web's four sizes, then print sizes (inches at 300 dpi).
    static let longEdges: [(px: Int, label: String, tip: String)] = [
        (1280, "720", "screen"), (1920, "1080", "screen · HD"), (2560, "1440", "screen · QHD"), (3840, "4K", "screen · UHD"),
        (6000, "6K", "print · 20 in at 300 dpi"), (8000, "8K", "print · 27 in at 300 dpi"), (12000, "12K", "poster · 40 in at 300 dpi"),
    ]
    static let aspects: [(value: Double, label: String, tip: String)] = [
        (1.7778, "16:9", "landscape · video"), (0.5625, "9:16", "vertical · stories"), (1, "1:1", "square · in-feed"),
        (0.8, "4:5", "portrait · product page"),
    ]
    static let sampleCounts = [256, 512, 1024, 2048, 4096]
    static let maxLongEdge = 16384   // Metal's 2D texture limit on Apple GPUs; the band's present target is W wide

    /// The render aspect the safe box shows, kept across launches (the web's glisten.rendre.defaspect).
    static let aspectKey = "renderAspect"
    static var savedAspect: Double {
        let a = TestScript.path == nil ? UserDefaults.standard.double(forKey: aspectKey) : 0
        return a > 0.1 && a < 5 ? a : 1.7778
    }
}

/// Camera = frame: the still frames exactly what the safe box shows. The box is the view frame (ViewFrame), whose
/// vertical field of view is the camera's own, so a still takes the camera's field at its own aspect and nothing about
/// the window. `viewAspect` stays in the signature for the records that carry it (a Batch snapshot, a film job) and for
/// the gate's red run, which puts back the r458 rule (a render wider than the view narrowed to the view's width).
enum StillFraming {
    static func tanFov(viewTanFov t: Double, viewAspect A: Double, renderAspect a: Double) -> Double {
        Document.mutated("stillUsesWindowAspect") && A > 0 && a >= A ? t * A / a : t
    }
}

/// The view frame (r00000-459, the web's rtApplyCamShift): the render aspect as large as fits the stage's clear area
/// (the view less the panels and the nav column, then `margin`), centered in that area. The camera is the frame: its
/// field of view is the frame's height and its axis the frame's center; the view around shows more of the same
/// projection, so the live trace widens its field to the view's height and slides its axis to the view's center.
/// View points, AppKit's y-up.
struct ViewFrame: Equatable {
    static let margin = 16.0
    var rect: CGRect
    var view: CGSize
    /// The clear area the frame is centered in.
    var clear: CGRect

    /// The view's vertical half-extent at unit depth for a camera whose own is `t`.
    func viewTan(_ t: Double) -> Double { t * Double(view.height) / Double(rect.height) }
    /// The slide, in tan space along the camera's right and up, from its axis to the ray through the view's center.
    func axisOffset(_ t: Double) -> SIMD2<Double> {
        let k = 2 * t / Double(rect.height)
        return SIMD2(Double(view.width / 2 - rect.midX) * k, Double(view.height / 2 - rect.midY) * k)
    }
    /// Tan space per view point.
    func tanPerPoint(_ t: Double) -> Double { 2 * t / Double(rect.height) }

    /// The frame as a camera with a centered frame sees it: the whole view.
    static func whole(_ size: CGSize) -> ViewFrame { ViewFrame(rect: CGRect(origin: .zero, size: size), view: size, clear: CGRect(origin: .zero, size: size)) }

    /// The area a frame of aspect a takes inside `u` less the margin.
    static func frameArea(_ u: CGRect, _ a: Double) -> Double {
        let w = Double(u.width) - 2 * margin, h = Double(u.height) - 2 * margin
        guard w > 0, h > 0 else { return 0 }
        return a >= w / h ? w * w / a : h * h * a
    }

    /// The clear area: each piece of chrome (largest first) cuts the view from the side that leaves the largest frame;
    /// a piece whose cut would take more than 40% of the view is an overlay, not chrome (rtStageClearOf).
    static func clear(in size: CGSize, chrome: [CGRect], aspect a: Double) -> CGRect {
        let W = size.width, H = size.height
        let stage = CGRect(origin: .zero, size: size)
        let cut: [CGRect] = chrome.map { (r: CGRect) -> CGRect in r.intersection(stage) }.filter { (r: CGRect) -> Bool in !r.isNull && r.width > 0 && r.height > 0 }
        let rs = cut.sorted { (p: CGRect, q: CGRect) -> Bool in p.width * p.height > q.width * q.height }
        var u = CGRect(origin: .zero, size: size)
        for r in rs where r.intersects(u) {
            var c: [CGRect] = []
            if r.maxX <= 0.4 * W { let x0 = max(u.minX, r.maxX); c.append(CGRect(x: x0, y: u.minY, width: u.maxX - x0, height: u.height)) }
            if W - r.minX <= 0.4 * W { let x1 = min(u.maxX, r.minX); c.append(CGRect(x: u.minX, y: u.minY, width: x1 - u.minX, height: u.height)) }
            // y-up: a piece at the bottom has a small maxY, one at the top a large minY
            if r.maxY <= 0.4 * H { let y0 = max(u.minY, r.maxY); c.append(CGRect(x: u.minX, y: y0, width: u.width, height: u.maxY - y0)) }
            if H - r.minY <= 0.4 * H { let y1 = min(u.maxY, r.minY); c.append(CGRect(x: u.minX, y: u.minY, width: u.width, height: y1 - u.minY)) }
            var best: CGRect?, bA = -1.0, bU = -1.0
            for v in c where v.width > 0 && v.height > 0 {
                let fa = frameArea(v, a), ua = Double(v.width * v.height)
                if fa > bA + 1e-6 || (abs(fa - bA) <= 1e-6 && ua > bU) { best = v; bA = fa; bU = ua }
            }
            if let b = best { u = b }
        }
        return u
    }

    /// The frame of aspect a in a view of `size` with `chrome` pinned over it.
    static func make(in size: CGSize, chrome: [CGRect], aspect a: Double) -> ViewFrame {
        guard size.width > 0, size.height > 0, a > 0 else { return .whole(size) }
        let u = Document.mutated("frameIgnoresPanels") ? CGRect(origin: .zero, size: size) : clear(in: size, chrome: chrome, aspect: a)
        let m = Document.mutated("frameNoMargin") ? 0 : margin
        let uw = max(8, Double(u.width) - 2 * m), uh = max(8, Double(u.height) - 2 * m)
        let (w, h) = a >= uw / uh ? (uw, uw / a) : (uh * a, uh)
        let c = Document.mutated("frameOnStageCenter") ? CGPoint(x: size.width / 2, y: size.height / 2) : CGPoint(x: u.midX, y: u.midY)
        return ViewFrame(rect: CGRect(x: Double(c.x) - w / 2, y: Double(c.y) - h / 2, width: w, height: h), view: size, clear: u)
    }
}

struct StillProgress: Sendable {
    enum Phase: String, Sendable { case tracing = "Rendering", environment = "AfterImage environment", denoising = "Denoising", saving = "Saving", afterImage = "AfterImage" }
    var phase: Phase
    var fraction: Double
    var samples: Int, of: Int
    var band: Int, bands: Int
    var etaSeconds: Double?
}

struct StillResult: Sendable {
    var url: URL
    var width = 0, height = 0, bands = 0, bandRows = 0, apron = 0
    var samples = 0, requested = 0
    var stopped = false, saved = false
    /// What a person is told in place of "Saved": the picture is in another file than the one asked for.
    var note: String?
    var traceSeconds = 0.0, denoiseSeconds = 0.0, writeSeconds = 0.0, totalSeconds = 0.0
    var startFootprint: UInt64 = 0, peakFootprint: UInt64 = 0, lifetimeMaxFootprint: UInt64 = 0
    var oidnAlignment = 0, oidnOverlap = 0
    /// Lights traced (each into its own layer), and the AfterImage the PNG carries: its bytes (base64 chunks
    /// included) and seconds to build.
    var lights = 0
    var afterImageBytes = 0, afterImageSeconds = 0.0
    /// The trace's command buffers: how many, the longest one's GPU time, and the bands traced again after macOS
    /// stopped one (TraceSlicer).
    var commandBuffers = 0, longestCommandBufferMs = 0.0, bandRetries = 0
    /// A split still: the sample indices this machine traced over all bands, and the samples other machines' rows added.
    var ownSamples = 0, externalSamples = 0
    /// FNV-1a over what every sample of this still reads besides the scene's buffers: the uniform words, the light mix, the image
    /// style. Two machines of one split still must agree on it (the plan's handshake, gate G4).
    var wordsHash: UInt64 = 0
}

/// How much trace one command buffer holds: `samples` samples of `rows` band rows, sized from the GPU time measured
/// so far to take about `targetMs`, which leaves the GPU to the window server between buffers. One sample of a
/// 1920 × 1088 band of a 5-million-triangle glass scene is 0.7 s of GPU time on an M1 Max (1.3 s with the stage
/// tracing beside it), so a band is cut into slabs of rows. The
/// first buffer of a still is a strip of `firstRows`; a row's cost varies down the frame (the floor is cheap, the glass
/// dear), so the estimate follows the dearest rows seen and forgets them by half each buffer. A band whose buffer macOS
/// stops anyway (Metal's "Impacting Interactivity", kIOGPUCommandBufferCallbackErrorImpactingInteractivity, or a
/// timeout) is traced again from its first sample (sample 0 overwrites every traced pixel) at an eighth of the work
/// per buffer.
struct TraceSlicer {
    /// GPU milliseconds one buffer is sized to. The cost of a slab is not its rows' share of the sample: a slab of a few dozen
    /// rows leaves most of the GPU idle (the threads wait on their own long paths), so at 40 ms a still of the tea scene ran at
    /// 0.42 M samples/s where whole-frame buffers give 0.75 (a batch of 1920² stills took 43 minutes). 250 ms reaches
    /// 97% of that, and its longest buffer stays near half a second, far from the second after which macOS stops one.
    /// RENDRE_TRACE_TARGET_MS is a test run's own target; the gate's red run is the old 40.
    static var targetMs: Double {
        if Document.mutated("sliceTarget40") { return 40 }
        return AppPaths.env("RENDRE_TRACE_TARGET_MS").flatMap(Double.init) ?? 40   // r489: 40 as r487 (250 measured no faster on ordinary scenes, 12-07)
    }
    static let firstRows = 32
    static let maxSamples = 64
    /// GPU milliseconds per row per sample, nil before the first buffer.
    private(set) var msPerRowSample: Double?
    /// Slabs are whole multiples of 8 rows (the trace's threadgroup height): a slab's last threadgroup would otherwise
    /// trace the next slab's first rows too.
    mutating func plan(rows rh: Int, cursor: Int, samplesLeft: Int, wholeBand: Bool = false) -> (rows: Int, samples: Int) {
        let left = rh - cursor
        guard left > 0 else { return (0, 1) }
        if wholeBand { return cursor == 0 ? (rh, min(samplesLeft, 1)) : (left, 1) }
        guard let m = msPerRowSample, m > 0 else { return (min(left, Self.firstRows), 1) }
        let fit = min(Self.targetMs / m, 1e9)
        if cursor == 0 && fit >= Double(rh) { return (rh, max(1, min(Self.maxSamples, samplesLeft, Int(fit / Double(rh))))) }
        let slab = max(8, Int(fit) / 8 * 8)
        return (min(left, slab), 1)
    }
    mutating func measured(ms: Double, rows: Int, samples: Int) {
        let m = ms / Double(max(1, rows * samples))
        msPerRowSample = max(m, (msPerRowSample ?? 0) * 0.5)
    }
    /// After a stopped buffer: an eighth of the work it held.
    mutating func shrink() {
        msPerRowSample = 8 * (msPerRowSample ?? Self.targetMs / Double(Self.firstRows))
    }
}

/// A command buffer macOS or the GPU stopped: Metal's error, and where in the still it happened.
struct GPUStop: Error, CustomStringConvertible {
    let error: NSError
    var description: String { error.localizedDescription }
}

/// AfterImage in a still: per-light layers (and, with `env`, a second pass with the environment off) embedded in the PNG.
struct AfterImageOptions: Sendable { var env = false }

/// Gate-only outputs and faults. Each path receives the full frame, rows in order: ids (uint32, part + 1),
/// traced (the undenoised present as an 8-bit PNG), aov (`.alb` and `.nrm`, float4 per pixel, the guides OIDN read).
struct StillDebug: Sendable {
    var idsPath: String?
    var tracedPath: String?
    var aovPath: String?
    /// An HDR photo's finished base (the PNG it is encoded from) kept here.
    var basePath: String?
    /// room: the highlights' file is never made. write: the photo's writer refuses.
    enum HDRFault: String, Sendable { case room, write }
    var hdrFault: HDRFault?
    /// Bands of at most this many pixels in place of StillJob.maxBandPixels (a small frame cut into bands).
    var bandPixels: Int?
    /// unsigned: the normal guide as aovMain writes it (n*0.5+0.5), unconverted. network: converted twice, so OIDN's
    /// own n*0.5+0.5 would hand the network [-1,1], the input r413 gave oidn-web's network (the native API clamps
    /// its guides first). crush: r413's picture written over the denoised color, black wherever a guide normal has a
    /// component below -0.3.
    enum GuideFault: String, Sendable { case unsigned, network, crush }
    var guideFault: GuideFault?
    /// AfterImage's layers embedded as traced, without _rtAiDenoiseLayer: what is left between the retouch and the still is
    /// quantization alone.
    var afterImageRawLayers = false
    /// Every light layer's rows in the payload taken this many rows further down the band (a layout fault for a red run).
    var afterImageLayerShift = 0
}

/// The resident memory of this process now, and the highest it has been.
func lifetimeMaxFootprint() -> UInt64 {
    var r = rusage_info_v4()
    let rc = withUnsafeMutablePointer(to: &r) {
        $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
    }
    return rc == 0 ? r.ri_lifetime_max_phys_footprint : 0
}

/// aovMain, the band-aware present passes and the normal-guide conversion (Kernels.still()).
struct StillPipelines {
    let aov: MTLComputePipelineState
    let aovSlots: TraceSlots
    let present: MTLRenderPipelineState
    let presentAlpha: MTLRenderPipelineState
    /// present / presentAlpha with the chromatic-aberration fix: chosen only while CA is above 0 (AppPaths.presentCAKernel).
    let presentCA: MTLRenderPipelineState
    let presentAlphaCA: MTLRenderPipelineState
    /// The present pass for these uniforms: u[41] is the CA amount.
    func presentFor(_ u: [UInt32], alpha: Bool = false) -> MTLRenderPipelineState {
        let ca = Float(bitPattern: u[41]) > 0
        return alpha ? (ca ? presentAlphaCA : presentAlpha) : (ca ? presentCA : present)
    }
    let signedNormals: MTLComputePipelineState
    /// aov_mix (rtDenoiseFinal's mix pass): accum + Σ layer × mix, the color the denoiser reads when lights are on.
    let mix: MTLComputePipelineState
    /// _rtAiDenoiseLayer on a band (AfterImage's layers).
    let layerDenoise: MTLComputePipelineState

    static let format: MTLPixelFormat = .rgba32Float

    /// The present pass reads pixel rows in the band it is given; chromatic aberration's radius is the only term
    /// that reads the frame's height and a row's place in it. For a band, u.rowOff holds the band's first frame
    /// row and u.cutPos (a trace-only field) the frame height; the present block passes both.
    static func bandPresent(_ msl: String) throws -> String {
        var s = msl
        let ndc = try NSRegularExpression(pattern: #"float ndcY = \(\(\(static_cast<float>\((y\w*)\) \+ 0\.5\) / static_cast<float>\(_e\d+\)\) \* 2\.0\) - 1\.0;"#)
        let off = try NSRegularExpression(pattern: #"(metal::float2 off = .*metal::float2\(static_cast<float>\(_e\d+\), )static_cast<float>\(_e\d+\)\);"#)
        let r = NSRange(s.startIndex..., in: s)
        let lines = (ndc.numberOfMatches(in: s, range: r), off.numberOfMatches(in: s, range: r))
        if lines == (0, 0) { return msl }   // made without chromatic aberration: nothing places the band
        guard lines == (1, 1) else {
            throw GPUError.compile("present: the chromatic aberration lines moved")
        }
        s = ndc.stringByReplacingMatches(in: s, range: r, withTemplate: "float ndcY = ((((static_cast<float>($1) + u.rowOff) + 0.5) / u.cutPos) * 2.0) - 1.0;")
        s = off.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "$1u.cutPos);")
        return s
    }

    /// _rtAiDenoiseLayer, each channel on its own: a 5×5 bilateral (same part ×1 else ×0.15, exp(−7|Δ|), exp(−0.22 r²)),
    /// neighbors clamped to the band (whose aprons cover the frame's interior edges). The source is (a − b) / spp, zero on a
    /// white-backdrop floor pixel (its shadows stay in the base); b is optional (the environment layer: the pass with
    /// the environment minus the pass without).
    static let afterImageMSL = """
    #include <metal_stdlib>
    using namespace metal;
    struct AIP { uint w; uint h; uint y0; uint rows; float inv; uint floorId; uint white; uint hasB; uint raw; };
    static float3 src(device const float4* a, device const float4* b, device const uint* ids, constant AIP& p, uint i) {
        if (p.white != 0u && ids[i] == p.floorId) { return float3(0.0); }
        float3 v = a[i].xyz; if (p.hasB != 0u) { v -= b[i].xyz; }
        return v * p.inv;
    }
    kernel void aiLayerDenoise(device const float4* a [[buffer(0)]], device const float4* b [[buffer(1)]], device const uint* ids [[buffer(2)]],
                               device float4* outv [[buffer(3)]], constant AIP& p [[buffer(4)]], uint2 g [[thread_position_in_grid]]) {
        if (g.x >= p.w || g.y >= p.rows) { return; }
        int x = int(g.x), y = int(p.y0 + g.y);
        uint idx = uint(y) * p.w + g.x;
        uint me = ids[idx];
        float3 cl = src(a, b, ids, p, idx), sum = cl, wsum = float3(1.0);
        if (p.raw != 0u) { outv[idx] = float4(cl, 1.0); return; }
        for (int dy = -2; dy <= 2; dy++) {
            for (int dx = -2; dx <= 2; dx++) {
                if (dx == 0 && dy == 0) { continue; }
                int nx = clamp(x + dx, 0, int(p.w) - 1), ny = clamp(y + dy, 0, int(p.h) - 1);
                uint n = uint(ny) * p.w + uint(nx);
                float3 nc = src(a, b, ids, p, n);
                float wid = ids[n] == me ? 1.0 : 0.15;
                float ws = precise::exp(-float(dx * dx + dy * dy) * 0.22);
                float3 w = wid * precise::exp(-abs(nc - cl) * 7.0) * ws;
                sum += nc * w; wsum += w;
            }
        }
        outv[idx] = float4(sum / wsum, 1.0);
    }
    """

    static let normalMSL = """
    #include <metal_stdlib>
    using namespace metal;
    // aovMain writes n*0.5+0.5 (oidn-web's GPU path reads it as is); the native API takes [-1,1].
    kernel void signedNormals(device float4* n [[buffer(0)]], constant uint& count [[buffer(1)]], uint i [[thread_position_in_grid]]) {
        if (i >= count) { return; }
        float4 v = n[i];
        n[i] = float4(v.xyz * 2.0 - 1.0, v.w);
    }
    """
}

/// Appends rows to a file, then hands them to ImageIO memory-mapped, so the frame is never held in the heap.
final class RowFile {
    let url: URL
    private let fh: FileHandle
    let bytesPerRow: Int
    private(set) var rows = 0

    init(bytesPerRow: Int) throws {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("rendre-still-\(UUID().uuidString).rows")
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else { throw GPUError.allocation("temp file \(url.path)") }
        fh = try FileHandle(forWritingTo: url)
        self.bytesPerRow = bytesPerRow
    }
    deinit { try? fh.close(); try? FileManager.default.removeItem(at: url) }

    func append(_ p: UnsafeRawBufferPointer) throws {
        try fh.write(contentsOf: p)
        rows += p.count / bytesPerRow
    }

    func mapped() throws -> Data {
        try fh.synchronize()
        return try Data(contentsOf: url, options: .alwaysMapped)
    }

    /// Writes the rows as an image of `width` columns, through a sibling temp file moved over `dest`.
    /// A gate's crash point: the still bound for this file stops the process before its temp file is renamed.
    nonisolated(unsafe) static var crashBeforeRename: URL?

    func writeImage(width: Int, bitsPerComponent bpc: Int, float: Bool, alpha: CGImageAlphaInfo, space: CGColorSpace,
                    type: UTType, properties: [CFString: Any] = [:], to dest: URL) throws {
        let data = try mapped()
        var info = alpha.rawValue
        if bpc == 16 { info |= CGBitmapInfo.byteOrder16Little.rawValue }
        if float { info |= CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder32Little.rawValue }
        guard let provider = CGDataProvider(data: data as CFData),
              let img = CGImage(width: width, height: rows, bitsPerComponent: bpc, bitsPerPixel: bpc * 4, bytesPerRow: bytesPerRow,
                                space: space, bitmapInfo: CGBitmapInfo(rawValue: info), provider: provider, decode: nil,
                                shouldInterpolate: false, intent: .defaultIntent) else { throw GPUError.allocation("CGImage \(width)×\(rows)") }
        let tmp = dest.deletingLastPathComponent().appendingPathComponent(".\(dest.lastPathComponent).\(getpid()).part")
        guard let d = CGImageDestinationCreateWithURL(tmp as CFURL, type.identifier as CFString, 1, nil) else {
            throw GPUError.allocation("no \(type.identifier) writer")
        }
        CGImageDestinationAddImage(d, img, properties.isEmpty ? nil : properties as CFDictionary)
        guard CGImageDestinationFinalize(d) else { try? FileManager.default.removeItem(at: tmp); throw GPUError.allocation("writing \(dest.path)") }
        // the batch gate's `midwrite` point: the temp file half written, never renamed
        if let c = Self.crashBeforeRename, c.standardizedFileURL == dest.standardizedFileURL {
            if let h = try? FileHandle(forUpdating: tmp) { let n = (try? h.seekToEnd()) ?? 0; try? h.truncate(atOffset: n / 2); try? h.synchronize(); try? h.close() }
            BatchTest.crash("midwrite")
        }
        if FileManager.default.fileExists(atPath: dest.path) { _ = try FileManager.default.replaceItemAt(dest, withItemAt: tmp) }
        else { try FileManager.default.moveItem(at: tmp, to: dest) }
    }
}

/// One offline still: traced in full-width bands of at most `maxBandPixels`, each with an apron of rows the
/// denoiser and the present pass read past its edges (OIDN's tile overlap, bloom's radius, chromatic
/// aberration's offset), denoised by OIDN on the still's own queue from the band's color, albedo and normal,
/// presented through the web's present pass and appended to the output a band at a time. Rows are traced as an
/// off-axis frustum: the same camera, its forward vector moved along up so the rows land where they sit in the
/// whole frame. Each frame row is traced once; the rows two bands share move from one to the next. One band when
/// the frame fits.
final class StillJob: @unchecked Sendable {
    /// Band size: ~84 B per pixel resident (accum, ids, two guides, the denoised color, the float present target);
    /// OIDN's own scratch is capped by MetalDenoiser's maxMemoryMB.
    static let maxBandPixels = 4_194_304
    /// OIDN's scratch cap. Measured on an 8000 × 4500 still (18 bands): 128 MB peak 1.14 GB / denoise 14.9 s,
    /// 256 MB 1.49 GB / 13.7 s, 512 MB 2.07 GB / 10.3 s, 4096 MB 4.37 GB / 10.9 s.
    static let denoiseMemoryMB = 256
    static let queue: MTLCommandQueue = (try! Kernels.shared()).ctx.device.makeCommandQueue()!
    nonisolated(unsafe) private static var denoiserCache: MetalDenoiser?
    private static let denoiserLock = NSLock()
    static func denoiser() throws -> MetalDenoiser {
        denoiserLock.lock(); defer { denoiserLock.unlock() }
        if let d = denoiserCache { return d }
        let d = try MetalDenoiser(queue: queue)
        denoiserCache = d
        return d
    }

    let settings: StillSettings
    let url: URL
    let debug: StillDebug
    private let k: Kernels
    private let renderer: LiveRenderer
    private let camera: OrbitCamera
    private let tanFov: Double
    /// The scene buffers editing writes into (LiveRender's setMaterialRow, setPartWord, setDecal, setVolumes).
    static let editedInPlace = ["mats", "partMats", "decal", "volInfo"]
    /// The scene's filter bits (u.backdrop.y: a part hidden, a phantom or field part) when the still began.
    private let filterBits: UInt32
    /// The renderer's uniform words when the still began (environment, background, lights, lens): the main thread
    /// rewrites the live ones while the still runs, and the still's environment tables are the ones it took.
    private let words: [UInt32]?
    /// The image style when the still began (present binding 5); the EXR and passes stay ungraded.
    private let style: ImageStyle
    private let bufs: [String: MTLBuffer], logical: [String: Int], tex: [String: MTLTexture], samp: [String: MTLSamplerState]
    private let accel: MTLAccelerationStructure?, subAccels: [MTLAccelerationStructure], tracePipe: MTLComputePipelineState
    private let sphAccel: MTLAccelerationStructure?
    /// The viewport's height in points when the still began: the cage's line width scales by H over it.
    private let viewPoints: Double
    /// The present draws the Filigrana lines (not a catcher's floor-alone follower).
    var drawsCage = true
    private let lock = NSLock()
    private var cancelled = false
    /// The rig as the render started: layers traced (at most the kernel's 8) and the mix the present pass applies.
    private let lights: [SceneLight]
    private let nL: Int
    private let mixFloats: [Float]
    let afterImage: AfterImageOptions?
    /// The photo behind the model as this still draws it; nil for a cutout or an EXR, which leave it out.
    private let photo: (pipes: Kernels.Photo, inputs: PhotoBlocks.Inputs)?
    private let photoBlocks = PhotoBlocks()
    /// Each part's material row (partMats), for the passes' materialId.
    private let partRows: [UInt32]
    /// Gate faults, read on the main thread: light 1's layer written as zeros, objectId one higher.
    private let passFaults: (lightZero: Bool, idShift: Bool)

    /// The layered EXR's channels, in the order each pixel is assembled (EXRLayers sorts them for the file):
    /// beauty RGBA (undenoised, exposure applied), base (no light layers) and one RGB per light (layer × mix) when the
    /// rig traces lights, so beauty = base + Σ light; then albedo, N (world normal), Z (planar depth of the first hit,
    /// 0 for none), objectId (part + 1, 0 none), materialId (material row + 1, 0 none), and the denoised beauty when
    /// denoising.
    static func passChannels(lights nL: Int, denoised: Bool) -> [String] {
        var c = ["R", "G", "B", "A"]
        if nL > 0 { c += ["base.R", "base.G", "base.B"]; for l in 1 ... nL { c += ["light\(l).R", "light\(l).G", "light\(l).B"] } }
        c += ["albedo.R", "albedo.G", "albedo.B", "N.X", "N.Y", "N.Z", "Z", "objectId", "materialId"]
        if denoised { c += ["denoised.R", "denoised.G", "denoised.B"] }
        return c
    }

    /// Reads everything the render binds now (on the main thread): an environment swapped mid-render leaves the
    /// still on the dome it started with. The buffers an edit writes in place (material rows, part words, the labels, the
    /// volumes) are copied, so an edit while the still runs reaches the viewport and not the still; everything else an
    /// edit replaces (geometry, accel, pictures, the environment) is a new object, and the still keeps the one it took.
    @MainActor
    init(renderer r: LiveRenderer, camera: OrbitCamera, viewAspect: Double, settings: StillSettings, url: URL, debug: StillDebug = StillDebug(),
         afterImage: AfterImageOptions? = nil) {
        // the photo is part of the picture a flat file holds: no cutout, no scene-linear layers
        let shows = r.photoShown && !settings.transparent && !settings.format.isEXR && !Document.mutated("stillNoPhoto")
        var settings = settings
        if shows { settings.shadowCatcher = false }   // the photo's floor already takes the shadow
        self.settings = settings; self.url = url; self.debug = debug
        lights = r.rigLights; nL = min(r.rigLights.count, LightRig.kernelMax)
        // the mix the stage shows now (a film frame's audio-reactive intensities included)
        mixFloats = Array(UnsafeBufferPointer(start: r.lightMix.contents().assumingMemoryBound(to: Float.self), count: max(nL, 1) * 4))
        self.afterImage = !shows && (settings.format == .png8 || settings.format == .png16) ? afterImage : nil
        partRows = (0 ..< r.scene.partCount).map { r.scene.partWord($0) & 0x7fff_ffff }
        passFaults = (Document.mutated("passLightZero"), Document.mutated("passIdShift"))
        k = r.k; renderer = r
        var cam = camera
        if Document.mutated("shiftIgnoredInStill") { cam.shift = .zero }
        self.camera = cam
        tanFov = StillFraming.tanFov(viewTanFov: tan(camera.fovDegrees * Double.pi / 360), viewAspect: viewAspect,
                                     renderAspect: settings.width != nil ? Double(settings.size.w) / Double(max(1, settings.size.h)) : settings.aspect)
        var own = r.scene.buf
        if !Document.mutated("stillSharesBuffers") {
            for k in Self.editedInPlace { if let b = own[k], let c = r.k.ctx.device.makeBuffer(bytes: b.contents(), length: b.length, options: .storageModeShared) { own[k] = c } }
        }
        bufs = own; logical = r.scene.logical; tex = r.scene.tex; samp = r.scene.samp
        // the kernel reads the paint buffer only with u.backdrop.y bit 2, as the live frame's uniform sets it
        filterBits = (r.filterBitsOverride ?? r.scene.filterBits) | (r.scene.paintActive && !Document.mutated("stillIgnoresPaint") ? 4 : 0)
        words = Document.mutated("stillLiveWords") ? nil : r.baseWords
        style = r.style
        let lens = r.uniform(camera: cam, width: 8, height: 8, tanFov: tanFov, forwardShift: 0, frame: 0, spp: 0, selected: -1, over: words, photo: false)
        if shows, let pipes = try? r.k.photo(), let inputs = r.photoInputs(lens) { photo = (pipes, inputs) } else { photo = nil }
        accel = r.scene.accel; subAccels = r.scene.subAccels; tracePipe = r.scene.tracePipe
        sphAccel = r.scene.sphAccel; viewPoints = r.viewFrame.map { Double($0.rect.height) } ?? r.viewHeightPoints   // the frame the still is
    }

    /// The cage's lines over a presented band: rows [y0, y0 + bh) of the W × H still, through the full frame's camera.
    private func drawCage(_ enc: MTLRenderCommandEncoder, frame u0: [UInt32], width W: Int, height H: Int, y0: Int, rows bh: Int) {
        guard drawsCage, let fl = renderer.scene.filiLines, let pl = try? k.filiPipe(format: StillPipelines.format, instanced: !subAccels.isEmpty) else { return }
        fl.encode(enc, pipeline: pl, scene: renderer.scene, camera: FiliLines.Camera(uniform: u0), width: W, height: H, bandY0: y0, bandHeight: bh,
                  scale: Float(Double(H) / (viewPoints > 0 ? viewPoints : Double(H))), accel: accel, subAccels: subAccels, partMats: bufs["partMats"])
    }

    /// Gates only: every sample's seed moved by this much (a second, independent render of the same picture).
    nonisolated(unsafe) static var seedOffset = 0

    func cancel() { lock.lock(); cancelled = true; let f = follower; let src = split?.samples; lock.unlock(); f?.cancel(); src?.cancel() }
    /// The live preview: called (off the main thread) with the picture so far, at most every 350 ms and once a band is done.
    var preview: (@Sendable (CGImage) -> Void)?
    /// The preview's pixels (RGBA8, ≤ 860 × 620, the still's shape) and when it last went out.
    private var previewPx: [UInt8] = [], previewW = 0, previewH = 0, previewAt = 0.0
    /// A job that runs after this one for the same still (the shadow catcher's floor pass); Stop stops both.
    var follower: StillJob?
    /// An HDR photo's highlights: a Float32 a pixel, what the finished picture is multiplied by there (HDRPhoto.gain). Set before run;
    /// the picture itself is the same with or without it.
    var gain: RowFile?
    /// Superimpute: this machine's part of a still traced by several (StillSplit). The follower is traced whole.
    var split: StillSplit?

    /// The shadow catcher reads its shadow off the lit floor as a plane: envVis 1 (no cove), the white floor off.
    private func catcherWords(_ w: inout [UInt32]) {
        // the filter bits as they were at init: a part hidden then is hidden for the whole still
        if !Document.mutated("stillSharesBuffers") { backdrop(&w) }
        guard settings.shadowCatcher else { return }
        w[20] = 1; w[176] = Float(0).bitPattern
    }
    /// The scene's backdrop words with the still's own filter bits; over a photo the cage's class is not split off.
    private func backdrop(_ u: inout [UInt32]) {
        renderer.scene.writeBackdrop(&u, bits: Document.mutated("stillSharesBuffers") ? renderer.scene.filterBits : filterBits)
        if photo != nil { u[178] = 0 }
    }

    /// The photo's block for the rows from `top` of the W × H still.
    private func photoPlace(top: Int, width W: Int, height H: Int) -> MTLBuffer? {
        guard let photo else { return nil }
        let at = PhotoPlacement(camera: camera, tanFov: tanFov, cx: Double(W) / 2, cy: Double(H) / 2 - Double(top), fh: Double(H),
                                aspect: Double(W) / Double(H))
        return photoBlocks.place(photo.inputs, at, device: k.ctx.device)
    }

    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }

    struct Failure: Error, CustomStringConvertible { let description: String }

    /// A still's message when macOS stopped its GPU work for good: what happened, where, and what to do.
    static func stopped(_ e: GPUStop, band: Int, of bands: Int, retried: Bool) -> String {
        let at = bands > 1 ? " in band \(band) of \(bands)" : ""
        let again = retried ? ", and again after three retries with less work at a time" : ""
        return "macOS stopped the render's GPU work\(at)\(again) (\(e.description)). Try again with fewer samples or a smaller size, "
            + "and close other apps using the GPU."
    }

    func run(progress: @escaping @Sendable (StillProgress) -> Void) throws -> StillResult {
        let t0 = Date()
        var res = StillResult(url: url)
        res.startFootprint = processFootprintBytes()
        var peak = res.startFootprint
        func sample() { peak = max(peak, processFootprintBytes()) }
        let (W, H) = settings.size
        let spp = max(1, settings.samples)
        res.width = W; res.height = H; res.requested = spp
        guard W >= 2, H >= 2, max(W, H) <= StillSettings.maxLongEdge else { throw Failure(description: "a still is 2 to \(StillSettings.maxLongEdge) px on a side") }
        let sp = try k.still()
        let dev = k.ctx.device, q = Self.queue
        let si = self.split, worker = si?.isWorker == true
        let dn = settings.denoise && !worker ? try Self.denoiser() : nil
        if let dn { let t = try dn.tiling(); res.oidnAlignment = t.alignment; res.oidnOverlap = t.overlap }

        // bands
        var u0 = renderer.uniform(camera: camera, width: W, height: H, tanFov: tanFov, forwardShift: 0, frame: 0, spp: 0, selected: -1, over: words,
                                  photo: photo != nil)
        catcherWords(&u0)
        do {
            var h: UInt64 = 0xcbf2_9ce4_8422_2325
            func eat(_ x: UInt32) { for k in 0 ..< 4 { h = (h ^ UInt64((x >> (8 * UInt32(k))) & 0xff)) &* 0x100_0000_01b3 } }
            var hu = u0
            backdrop(&hu)
            hu.forEach(eat); mixFloats.forEach { eat($0.bitPattern) }; style.block().forEach { eat($0.bitPattern) }
            res.wordsHash = h
        }
        func uf(_ i: Int) -> Double { Double(Float(bitPattern: u0[i])) }
        let nL = self.nL, ai = afterImage
        res.lights = nL
        // accumBlocks: accum's (with a photo the model's light and the photo's share); blocks: every other layer's
        let blocks = photo != nil ? 1 : renderer.scene.accumBlocks, split = blocks == 2, accumBlocks = photo != nil ? 2 : blocks
        if photo != nil && si != nil { throw Failure(description: "a still with a photo behind the model is traced on this Mac alone") }
        let splitPresent = split && !settings.format.isEXR
        // red filiOpacityRadiance: a PNG presents the linear fold (the two kinds of path mixed as radiance, one accumulation)
        let radianceRed = split && Document.mutated("filiOpacityRadiance")
        let fold = split && (settings.format.isEXR || ai != nil || radianceRed)
        let own = ownLayout(u0, overlap: res.oidnOverlap, alignment: res.oidnAlignment)
        var apron = own.apron, bandRows = own.rows
        let budget = own.budget
        if let d = si?.layout {
            // a coordinator's denoiser and present read `apron` rows past a band's edge: a dictated layout may not give it fewer
            if !worker && W * H > budget && d.apron < apron {
                throw Failure(description: "the dictated band layout has \(d.apron) apron rows; this still needs \(apron)")
            }
            guard d.rows > 0, d.rows <= H, d.apron >= 0 else { throw Failure(description: "a dictated band of \(d.rows) rows doesn't fit a still \(H) rows tall") }
            bandRows = d.rows; apron = d.apron
        }
        let bands = (H + bandRows - 1) / bandRows
        let fit = min(860 / Double(W), 620 / Double(H), 1)
        previewW = max(1, Int(Double(W) * fit)); previewH = max(1, Int(Double(H) * fit))
        if preview != nil { previewPx = [UInt8](repeating: 0, count: previewW * previewH * 4) }
        res.bands = bands; res.bandRows = bandRows; res.apron = bands > 1 ? apron : 0
        if let si {
            let h = RawRowsHeader(width: W, height: H, samples: spp, rows: bandRows, apron: res.apron, bands: bands, lights: nL,
                                  blocks: renderer.scene.accumBlocks, ranges: (si.samples as? StillRanges)?.ranges ?? [])
            try si.sink?.begin(h)
            try si.external?.begin(h)
        }
        let maxBH = min(H, bandRows + (bands > 1 ? 2 * apron : 0))

        func shared(_ n: Int, _ label: String) throws -> MTLBuffer {
            guard let b = dev.makeBuffer(length: max(16, n), options: .storageModeShared) else { throw GPUError.allocation("\(label) \(n) B") }
            return b
        }
        let px = W * maxBH
        let accum = try shared(px * 16 * accumBlocks, "accum"), ids = try shared(px * 4 * blocks, "idBuf")
        let passes = settings.format == .passes
        let alb = dn != nil || passes ? try shared(px * 16, "aovAlb") : nil
        let nrm = dn != nil || passes ? try shared(px * 16, "aovNrm") : nil
        let out = dn != nil ? try shared(px * 16, "denoised") : nil
        let lightsBuf = nL > 0 ? try shared(nL * px * 16 * blocks, "accumLights") : nil
        let mixBuf = try shared(max(nL, 1) * 16, "lightMix")
        mixFloats.withUnsafeBytes { memcpy(mixBuf.contents(), $0.baseAddress!, min($0.count, mixBuf.length)) }
        let envAcc = ai?.env == true ? try shared(px * 16 * blocks, "accumEnv") : nil
        let aiOut = ai != nil ? try shared(px * 16, "afterimage") : nil
        let mixed = (nL > 0 && (dn != nil || settings.format.isEXR)) || ((splitPresent || photo != nil) && dn != nil) ? try shared(px * 16, "mixed") : nil
        // splitPresent: both denoised blocks, laid out as the present reads them (block k at k·W·bh)
        let out2 = (splitPresent || photo != nil) && dn != nil ? try shared(px * 16 * 2, "denoised2") : nil
        let foldAcc = fold ? try shared(px * 16, "foldAccum") : nil
        let foldLights = fold && nL > 0 ? try shared(nL * px * 16, "foldLights") : nil
        let foldEnv = fold && envAcc != nil ? try shared(px * 16, "foldEnv") : nil
        let rec = worker ? nil : try ai.map { try AfterImageRecorder(width: W, height: H, lights: nL, env: $0.env) }
        let u0f = u0.map { Float(bitPattern: $0) }
        let white = u0f[176] > 0.5, floorId = u0[32] &+ 1
        let needPresent = (!settings.format.isEXR || debug.tracedPath != nil) && !worker
        var target: MTLTexture?
        if needPresent {
            let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: StillPipelines.format, width: W, height: maxBH, mipmapped: false)
            td.usage = [.renderTarget]; td.storageMode = GPUStorage.textureMode(dev)
            guard let t = dev.makeTexture(descriptor: td) else { throw GPUError.allocation("present target \(W)×\(maxBH)") }
            target = t
        }
        sample()

        // outputs
        let fmt = settings.format
        let channels = Self.passChannels(lights: nL, denoised: dn != nil)
        let file = try RowFile(bytesPerRow: W * (fmt.isDisplay ? fmt.bits / 2 : fmt == .exr ? 16 : channels.count * 4))
        let idsFile = try debug.idsPath.map { _ in try RowFile(bytesPerRow: W * 4) }
        let tracedFile = try debug.tracedPath.map { _ in try RowFile(bytesPerRow: W * 4) }
        let albFile = try debug.aovPath.map { _ in try RowFile(bytesPerRow: W * 16) }
        let nrmFile = try debug.aovPath.map { _ in try RowFile(bytesPerRow: W * 16) }

        let exposure = Float(uf(29))
        func uf0(_ r: Range<Int>) -> [Double] { r.map { uf($0) } }
        var traced = 0.0, denoised = 0.0, written = 0.0
        let tTrace0 = Date()
        var slicer = TraceSlicer()
        let wholeBand = Document.mutated("stillWholeBandBuffers")   // red: one buffer per sample over the whole band, no retry
        var finalSpp = spp

        var prevP0 = 0, prevP1 = 0, rowsDone = 0
        for b in 0 ..< bands {
            let y0 = b * bandRows, y1 = min(H, y0 + bandRows)
            let p0 = bands > 1 ? max(0, y0 - apron) : 0, p1 = bands > 1 ? min(H, y1 + apron) : H
            let bh = p1 - p0
            // The rows this band shares with the last one were traced there (with every sample): they move to the
            // top of the buffers and only rows [r0, p1) are traced, so each frame row is traced once.
            let carried = b > 0 ? max(0, prevP1 - p0) : 0
            if carried > 0 {
                let from = p0 - prevP0, prevBH = prevP1 - prevP0
                // each layer's carried rows to the top of its new place: layer l starts at l·W·bh, as the trace and present index
                // it (idBuf, accum and the environment layer hold one layer per block, the lights nL per block, the guides one).
                // A band taller than the last puts every layer later than it was, so the layers move last to first (walked first
                // to last, a layer's rows would land on the next layer's before those moved); otherwise first to last.
                let layered: [(MTLBuffer, Int, Int)] = [(ids, blocks, 4), (accum, accumBlocks, 16)] + (alb.map { [($0, 1, 16)] } ?? []) + (nrm.map { [($0, 1, 16)] } ?? [])
                    + (envAcc.map { [($0, blocks, 16)] } ?? []) + (lightsBuf.map { [($0, nL * blocks, 16)] } ?? [])
                for (buf, layers, bpp) in layered {
                    for l in bh > prevBH && !Document.mutated("bandCarryAscending") ? Array((0 ..< layers).reversed()) : Array(0 ..< layers) {
                        memmove(buf.contents() + l * W * bh * bpp, buf.contents() + (l * W * prevBH + from * W) * bpp, carried * W * bpp)
                    }
                }
            }
            let r0 = p0 + carried, rh = p1 - r0
            // the sample indices this band traces, in order: 0..<spp, or a split's, drawn a chunk at a time as the trace reaches them
            var order: [Int] = si?.samples == nil ? Array(0 ..< spp) : []
            var drained = si?.samples == nil
            func have(_ s: Int) -> Bool {
                while s >= order.count && !drained {
                    if let r = si?.samples?.next(band: b) { order += Array(r) } else { drained = true }
                }
                return s < order.count
            }
            /// A worker's band starts from zero in every layer a pass writes: no sample 0 of its own overwrites them.
            func zeroTraced(_ acc: MTLBuffer) {
                guard worker, rh > 0 else { return }
                let zero: [(MTLBuffer, Int, Int)] = [(acc, blocks, 16), (ids, blocks, 4)] + (lightsBuf.map { [($0, nL * blocks, 16)] } ?? [])
                for (buf, layers, bpp) in zero {
                    for l in 0 ..< layers { memset(buf.contents() + (l * W * bh + carried * W) * bpp, 0, rh * W * bpp) }
                }
            }
            // frame rows [top, top + h): vertical half-extent scaled to them, forward moved to their center row
            func u(_ s: Int, top: Int, h: Int) -> [UInt32] {
                var w = renderer.uniform(camera: camera, width: W, height: h, tanFov: tanFov * Double(h) / Double(H),
                                         forwardShift: tanFov * (1 - Double(2 * top + h) / Double(H)),
                                         frame: UInt32(s + 77777 + Self.seedOffset), spp: Float(s), selected: -1, over: words, photo: photo != nil)
                w[36] = Float(0).bitPattern   // the present pass's preview denoise: never on a still
                catcherWords(&w)
                return w
            }
            // the band's rows [p0, p1) as one frame of bh rows, traced from row `carried` on (u.rowOff): every buffer —
            // accum, ids and each light's layer (li·W·bh + idx) — keeps the band's layout
            func ut(_ s: Int) -> [UInt32] {
                var w = u(s, top: p0, h: bh)
                w[37] = Float(carried).bitPattern
                w[43] = Float(nL).bitPattern
                return w
            }

            let place = photoPlace(top: p0, width: W, height: H)
            if photo != nil && place == nil { throw GPUError.allocation("the photo's block") }
            /// Samples [s, s + n) of band rows [cursor, cursor + rows) (from the band's first untraced row) into `acc`, in one
            /// command buffer; its GPU milliseconds.
            func traceBuffer(_ s: Int, _ n: Int, cursor: Int, rows: Int, acc: MTLBuffer, environment: Bool = true) throws -> Double {
                guard let cb = q.makeCommandBuffer() else { throw GPUError.allocation("command buffer") }
                for i in 0 ..< n {
                    var w = ut(order[s + i])
                    w[37] = Float(carried + cursor).bitPattern
                    if !environment { w[19] = Float(0).bitPattern }
                    encodeTrace(cb, w, accum: acc, ids: ids, lights: lightsBuf, width: W, rows: rows, place: place)
                }
                cb.commit(); cb.waitUntilCompleted()
                if let e = cb.error { throw GPUStop(error: e as NSError) }
                let ms = max(0.01, (cb.gpuEndTime - cb.gpuStartTime) * 1000)
                res.commandBuffers += 1; res.longestCommandBufferMs = max(res.longestCommandBufferMs, ms)
                slicer.measured(ms: ms, rows: rows, samples: n)
                return ms
            }
            /// Runs a pass of `total` samples over the band, a buffer at a time; `step` reports after each buffer the samples
            /// every row has and the rows that have one more. A buffer macOS stops sends the band back to its first sample at
            /// an eighth of the work per buffer, three times at most. Returns the samples finished, fewer when `stop` says so:
            /// between samples on a single band (Stop & Save keeps it), at any buffer on a banded frame (nothing is kept).
            func tracePass(total: Int, acc: MTLBuffer, environment: Bool, stop: () -> Bool, step: (_ samples: Int, _ rows: Int) throws -> Void) throws -> Int {
                // a band whose rows all came from the last one has nothing to trace
                guard rh > 0 else { if total > 0 && si == nil { try step(total, 0) }; return si == nil ? total : 0 }
                zeroTraced(acc)
                var s = 0, cursor = 0, tries = 0
                while s < total && (cursor > 0 || have(s)) {
                    if (cursor == 0 || bands > 1) && stop() { break }
                    if si != nil && !worker && s == 0 && order[0] != 0 {
                        throw Failure(description: "the machine that presents a split still traces sample 0 first (it writes the part ids); band \(b + 1) began at \(order[0])")
                    }
                    if si != nil, let bad = order.first(where: { $0 >= spp }) { throw Failure(description: "sample \(bad) is past this still's \(spp) samples") }
                    let (rows, n) = slicer.plan(rows: rh, cursor: cursor, samplesLeft: min(total, order.count) - s, wholeBand: wholeBand)
                    do {
                        _ = try traceBuffer(s, n, cursor: cursor, rows: rows, acc: acc, environment: environment)
                    } catch is GPUStop where !wholeBand && tries < 3 {
                        tries += 1; res.bandRetries += 1
                        slicer.shrink()
                        s = 0; cursor = 0
                        zeroTraced(acc)
                        continue
                    }
                    cursor += rows
                    if cursor >= rh { cursor = 0; s += n; try step(s, 0) } else { try step(s, cursor) }
                }
                return s
            }

            // the live preview: this band presented as it stands (present.metal, the band's own rows), into the preview
            let coreRows = (y0 - p0) ..< (y1 - p0)
            func paintPreview(_ f: [Float], firstRow: Int) {
                guard preview != nil else { return }
                for py in 0 ..< previewH {
                    let sy = min(H - 1, Int(Double(py) * Double(H) / Double(previewH))) - firstRow
                    guard sy >= 0, sy < coreRows.count else { continue }
                    for px in 0 ..< previewW {
                        let sx = min(W - 1, Int(Double(px) * Double(W) / Double(previewW)))
                        let i = (sy * W + sx) * 4, o = (py * previewW + px) * 4
                        for c in 0 ..< 3 { previewPx[o + c] = UInt8(min(max(f[i + c], 0), 1) * 255 + 0.5) }
                        previewPx[o + 3] = 255
                    }
                }
                previewAt = ProcessInfo.processInfo.systemUptime
                let data = Data(previewPx) as CFData
                if let prov = CGDataProvider(data: data), let img = CGImage(width: previewW, height: previewH, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: previewW * 4,
                                                                           space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                                                           provider: prov, decode: nil, shouldInterpolate: true, intent: .defaultIntent) { preview?(img) }   // rows not traced yet stay clear
            }
            func previewNow(_ done: Int) throws {
                guard preview != nil, let target, done > 0, let cb = q.makeCommandBuffer() else { return }
                var pu = u(done - 1, top: p0, h: bh)
                pu[37] = Float(p0).bitPattern; pu[46] = Float(H).bitPattern
                pu[43] = Float(lightsBuf != nil ? nL : 0).bitPattern
                let rp = MTLRenderPassDescriptor()
                rp.colorAttachments[0].texture = target; rp.colorAttachments[0].loadAction = .dontCare; rp.colorAttachments[0].storeAction = .store
                guard let enc = cb.makeRenderCommandEncoder(descriptor: rp) else { return }
                enc.setViewport(MTLViewport(originX: 0, originY: 0, width: Double(W), height: Double(bh), znear: 0, zfar: 1))
                var photoSizes: [UInt32] = []
                if let photo, let place {
                    enc.setRenderPipelineState(photo.pipes.stillPresent)
                    k.bindPhoto(enc, image: photo.inputs.image, place: place, raw: accum)
                    photoSizes = [UInt32(clamping: W * bh * 16 * accumBlocks)]
                } else { enc.setRenderPipelineState(sp.presentFor(pu)) }
                pu.withUnsafeBytes { enc.setFragmentBytes($0.baseAddress!, length: 1312, index: 0) }
                enc.setFragmentBuffer(accum, offset: 0, index: 1); enc.setFragmentBuffer(ids, offset: 0, index: 2)
                let al = lightsBuf ?? bufs["accumLights"]!
                enc.setFragmentBuffer(al, offset: 0, index: 3); enc.setFragmentBuffer(mixBuf, offset: 0, index: 4)
                var st = style.block(rowOff: p0, fullH: H)
                enc.setFragmentBytes(&st, length: 32, index: 5)
                var sizes: [UInt32] = [UInt32(clamping: W * bh * 16 * accumBlocks), UInt32(clamping: W * bh * 4 * blocks), UInt32(clamping: lightsBuf != nil ? nL * W * bh * 16 * blocks : al.length), UInt32(clamping: mixBuf.length)] + photoSizes
                enc.setFragmentBytes(&sizes, length: sizes.count * 4, index: 30)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                drawCage(enc, frame: u0, width: W, height: H, y0: p0, rows: bh)
                enc.endEncoding()
                cb.commit(); cb.waitUntilCompleted()
                var f = [Float](repeating: 0, count: W * coreRows.count * 4)
                try? f.withUnsafeMutableBytes { try GPUStorage.read(target, region: MTLRegionMake2D(0, coreRows.lowerBound, W, coreRows.count), into: $0.baseAddress!, bytesPerRow: W * 16) }
                paintPreview(f, firstRow: y0)
            }

            // trace
            let tb = Date()
            let s: Int
            do {
                s = try tracePass(total: si == nil ? spp : Int.max, acc: accum, environment: true, stop: { self.isCancelled }) { s, extra in
                    sample()
                    if extra == 0, preview != nil, ProcessInfo.processInfo.systemUptime - previewAt > 0.35 || s >= spp { try previewNow(s) }
                    let done = Double(rowsDone * spp + rh * s + extra) / Double(H * spp)
                    let el = Date().timeIntervalSince(tTrace0)
                    progress(StillProgress(phase: .tracing, fraction: done * (dn != nil ? 0.95 : 0.98), samples: s, of: spp, band: b + 1, bands: bands,
                                           etaSeconds: done > 0.02 ? el / done * (1 - done) : nil))
                }
            } catch let e as GPUStop { throw Failure(description: Self.stopped(e, band: b + 1, of: bands, retried: !wholeBand)) }
            traced += Date().timeIntervalSince(tb)
            if si != nil {
                // a split still stopped part way has no union to present: nothing is kept
                if isCancelled { res.stopped = true; res.samples = s; res.traceSeconds = traced; res.totalSeconds = Date().timeIntervalSince(t0); return res }
                res.ownSamples += s
            } else if s < spp {   // stopped: one band keeps what it reached (the web's Stop & save); a banded frame has rows still untraced
                if bands > 1 || s == 0 { res.stopped = true; res.samples = s; res.traceSeconds = traced; res.totalSeconds = Date().timeIntervalSince(t0); return res }
                res.stopped = true
            }
            finalSpp = s
            // a Stop & Save keeps what it has: no second pass for the environment layer, which the payload then leaves out
            let envLayer = envAcc != nil && (!res.stopped || Document.mutated("stopRunsEnvPass"))
            if res.stopped && !envLayer { rec?.dropEnvironment() }
            // AfterImage's environment layer: the same samples (same seeds) with the environment off (u.envInt 0)
            var envKept = envLayer
            if envLayer, let envAcc {
                // a Stop here keeps the still the trace finished; the environment layer is left out
                let canceled = { self.isCancelled && !Document.mutated("stopRunsEnvPass") }
                let s2: Int
                do {
                    s2 = try tracePass(total: finalSpp, acc: envAcc, environment: false, stop: canceled) { s2, extra in
                        if self.isCancelled && Document.mutated("stopRunsEnvPass") { throw Failure(description: "render canceled") }
                        progress(StillProgress(phase: .environment, fraction: Double(rowsDone * spp + rh * s2 + extra) / Double(H * spp) * 0.95, samples: s2, of: finalSpp,
                                               band: b + 1, bands: bands, etaSeconds: nil))
                    }
                } catch let e as GPUStop { throw Failure(description: Self.stopped(e, band: b + 1, of: bands, retried: !wholeBand)) }
                if s2 < finalSpp { res.stopped = true; envKept = false; rec?.dropEnvironment() }
            }
            if si != nil && isCancelled { res.stopped = true; res.samples = s; res.traceSeconds = traced; res.totalSeconds = Date().timeIntervalSince(t0); return res }
            rowsDone += rh; prevP0 = p0; prevP1 = p1
            if let si {
                // every layer a pass wrote, rows [carried, bh) of each
                var kinds: [(RawLayer.Kind, MTLBuffer, Int, Int)] = [(.accum, accum, blocks, 16)]
                if blocks == 2 { kinds.append((.ids, ids, blocks, 4)) }
                if let lightsBuf { kinds.append((.lights, lightsBuf, nL * blocks, 16)) }
                if let envAcc, envKept { kinds.append((.env, envAcc, blocks, 16)) }
                if let sink = si.sink {
                    var layers: [RawLayer] = []
                    for (kind, buf, n, bpp) in kinds {
                        var d = Data(capacity: n * rh * W * bpp)
                        for l in 0 ..< n where rh > 0 { d.append(Data(bytes: buf.contents() + (l * W * bh + carried * W) * bpp, count: rh * W * bpp)) }
                        layers.append(RawLayer(kind: kind, layers: n, bpp: bpp, data: d))
                    }
                    try sink.band(RawBand(band: b, r0: r0, p1: p1, samples: s, layers: layers))
                    continue
                }
                let ext = try si.external?.take(band: b) ?? []
                if rh > 0 {
                    let n = rh * W
                    let acc = accum.contents().assumingMemoryBound(to: Float.self), idp = ids.contents().assumingMemoryBound(to: UInt32.self)
                    // a block's id is its first sample's: where this machine traced none of a block's samples, a worker's first id stands
                    // (one that traced the block's earliest sample after this machine's first is not told apart)
                    var ownW = [Float](repeating: 0, count: blocks * n)
                    for k in 0 ..< blocks { for i in 0 ..< n { ownW[k * n + i] = acc[((k * W * bh) + carried * W + i) * 4 + 3] } }
                    for e in ext {
                        guard e.r0 == r0, e.p1 == p1 else {
                            throw Failure(description: "another machine's band \(b + 1) holds rows \(e.r0)..<\(e.p1) where this still's holds \(r0)..<\(p1): it did not use the dictated band layout")
                        }
                        res.externalSamples += e.samples
                        // every layer this still holds must come back: a layer left out would hold this machine's samples alone
                        if let missing = kinds.first(where: { k in !e.layers.contains { $0.kind == k.0 } }) {
                            throw Failure(description: "another machine's band \(b + 1) has no \(missing.0) layer, which this still holds (AfterImage's environment layer is traced on Macs only)")
                        }
                        for l in e.layers {
                            guard let mine = kinds.first(where: { $0.0 == l.kind }), l.layers == mine.2, l.bpp == mine.3 else {
                                throw Failure(description: "another machine sent \(l.layers) \(l.kind) layers this still doesn't hold")
                            }
                            let (buf, layers) = (mine.1, mine.2)
                            l.data.withUnsafeBytes { raw in
                                if l.kind == .ids {
                                    let src = raw.bindMemory(to: UInt32.self), ew = e.layer(.accum)
                                    for k in 0 ..< layers {
                                        for i in 0 ..< n where ownW[k * n + i] == 0 {
                                            let w = ew.map { $0.data.withUnsafeBytes { $0.load(fromByteOffset: ((k * n + i) * 4 + 3) * 4, as: Float.self) } } ?? 0
                                            if w > 0 { idp[k * W * bh + carried * W + i] = src[k * n + i] }
                                        }
                                    }
                                    return
                                }
                                let src = raw.bindMemory(to: Float.self), dst = buf.contents().assumingMemoryBound(to: Float.self)
                                for k in 0 ..< layers {
                                    let o = (k * W * bh + carried * W) * 4
                                    for i in 0 ..< n * 4 { dst[o + i] += src[k * n * 4 + i] }
                                }
                            }
                        }
                        if let ea = e.layer(.accum) {
                            ea.data.withUnsafeBytes { raw in
                                let f = raw.bindMemory(to: Float.self)
                                for j in 0 ..< min(ownW.count, f.count / 4) { ownW[j] += f[j * 4 + 3] }
                            }
                        }
                    }
                    // every pixel's samples, over its blocks, must be the union's
                    var bad = 0, first = -1, firstW: Float = 0
                    for i in 0 ..< n {
                        var w: Float = 0
                        for k in 0 ..< blocks { w += acc[((k * W * bh) + carried * W + i) * 4 + 3] }
                        if w != Float(spp) { bad += 1; if first < 0 { first = i; firstW = w } }
                    }
                    if bad > 0 {
                        throw Failure(description: "band \(b + 1) of \(bands): \(bad) pixels hold other than \(spp) samples (the first, row \(r0 + first / W), holds \(Int(firstW))): a machine's samples are missing or doubled")
                    }
                }
                finalSpp = spp
            }
            let uf = u(finalSpp - 1, top: p0, h: bh)
            // the linear consumers' buffers: the band's own, or under `fold` the two blocks folded into one at the opacity
            if let foldAcc {
                let a = Float(renderer.scene.filiOpacity)
                Self.foldSplit(accum, into: foldAcc, layers: 1, pixels: W * bh, opacity: a, spp: finalSpp)
                if let lightsBuf, let foldLights { Self.foldSplit(lightsBuf, into: foldLights, layers: nL, pixels: W * bh, opacity: a, spp: finalSpp) }
                if let envAcc, let foldEnv { Self.foldSplit(envAcc, into: foldEnv, layers: 1, pixels: W * bh, opacity: a, spp: finalSpp) }
            }
            let accA = foldAcc ?? accum, lightsA = foldLights ?? lightsBuf, envA = foldEnv ?? envAcc

            // guides + denoise
            if let dn, let alb, let nrm, let out {
                progress(StillProgress(phase: .denoising, fraction: Double(b + 1) / Double(bands) * 0.95, samples: finalSpp, of: spp, band: b + 1, bands: bands, etaSeconds: nil))
                let td = Date()
                // the guides for rows [top, top + rows), from buffer row `offset` on
                func guides(_ cb: MTLCommandBuffer, top: Int, rows: Int, offset: Int, cls: Int?) {
                    encodeAOV(cb, sp, u(finalSpp - 1, top: top, h: rows), alb: alb, nrm: nrm, rowOffset: offset, width: W, height: rows, cls: cls)
                    for _ in 0 ..< (debug.guideFault == .unsigned ? 0 : debug.guideFault == .network ? 2 : 1) {
                        guard let enc = cb.makeComputeCommandEncoder() else { break }
                        var count = UInt32(W * rows)
                        enc.setComputePipelineState(sp.signedNormals)
                        enc.setBuffer(nrm, offset: offset * W * 16, index: 0)
                        enc.setBytes(&count, length: 4, index: 1)
                        enc.dispatchThreads(MTLSize(width: W * rows, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
                        enc.endEncoding()
                    }
                }
                if !splitPresent {
                    guard let cb = q.makeCommandBuffer() else { throw GPUError.allocation("command buffer") }
                    guides(cb, top: r0, rows: rh, offset: carried, cls: nil)
                    if let mixed, let lightsA { encodeMix(cb, sp, accum: accA, lights: lightsA, mix: mixBuf, out: mixed, width: W, height: bh) }
                    cb.commit(); cb.waitUntilCompleted()
                    if let e = cb.error { throw Failure(description: "the guide pass failed: \(e.localizedDescription)") }
                }
                func crush() {
                    guard debug.guideFault == .crush else { return }
                    let o = out.contents().assumingMemoryBound(to: Float.self), n = nrm.contents().assumingMemoryBound(to: Float.self)
                    for i in 0 ..< W * bh where n[i * 4] < -0.3 || n[i * 4 + 1] < -0.3 || n[i * 4 + 2] < -0.3 { o[i * 4] = 0; o[i * 4 + 1] = 0; o[i * 4 + 2] = 0 }
                }
                if splitPresent, let mixed, let out2 {
                    // each block on its own: its guides traced for its class alone over the whole band (the class's first hits;
                    // carried rows hold the other class's), aov_mix resolves it to one averaged sample per pixel (its own count),
                    // OIDN denoises that, and the result goes to the block's place in out2 (w stays 0: the present divides by 1)
                    for k in 0 ..< 2 {
                        guard let cbk = q.makeCommandBuffer() else { throw GPUError.allocation("command buffer") }
                        guides(cbk, top: p0, rows: bh, offset: 0, cls: k)
                        encodeMix(cbk, sp, accum: accum, lights: lightsBuf ?? bufs["accumLights"]!, mix: mixBuf, out: mixed, width: W, height: bh,
                                  layers: lightsBuf != nil ? nL : 0, cls: k)
                        cbk.commit(); cbk.waitUntilCompleted()
                        if let e = cbk.error { throw Failure(description: "the guide pass failed: \(e.localizedDescription)") }
                        if Document.mutated("denoiseInputUlp") { Self.nudgeOneUlp(mixed, pixels: W * bh) }
                        try dn.denoise(color: mixed, albedo: alb, normal: nrm, output: out, width: W, height: bh, pixelStride: 16, inputScale: 1, maxMemoryMB: Self.denoiseMemoryMB)
                        crush()
                        memcpy(out2.contents() + k * W * bh * 16, out.contents(), W * bh * 16)
                    }
                } else if photo != nil, let mixed, let out2 {
                    // the model's light with its layers, then the photo's share on its own, both still in sums
                    if nL == 0 { memcpy(mixed.contents(), accum.contents(), W * bh * 16) }
                    for k in 0 ..< 2 {
                        if k == 1 { memcpy(mixed.contents(), accum.contents() + W * bh * 16, W * bh * 16) }
                        if Document.mutated("denoiseInputUlp") { Self.nudgeOneUlp(mixed, pixels: W * bh) }
                        try dn.denoise(color: mixed, albedo: alb, normal: nrm, output: out, width: W, height: bh, pixelStride: 16, inputScale: 1 / Float(finalSpp), maxMemoryMB: Self.denoiseMemoryMB)
                        memcpy(out2.contents() + k * W * bh * 16, out.contents(), W * bh * 16)
                    }
                } else {
                    if Document.mutated("denoiseInputUlp") { Self.nudgeOneUlp(mixed ?? accA, pixels: W * bh) }
                    try dn.denoise(color: mixed ?? accA, albedo: alb, normal: nrm, output: out, width: W, height: bh, pixelStride: 16, inputScale: 1 / Float(finalSpp), maxMemoryMB: Self.denoiseMemoryMB)
                    crush()
                }
                denoised += Date().timeIntervalSince(td)
                sample()
            }

            // the passes' guides when no denoise traced them (n·0.5+0.5, converted on the way out)
            if passes && dn == nil, let alb, let nrm {
                guard let cb = q.makeCommandBuffer() else { throw GPUError.allocation("command buffer") }
                encodeAOV(cb, sp, u(finalSpp - 1, top: r0, h: rh), alb: alb, nrm: nrm, rowOffset: carried, width: W, height: rh)
                cb.commit(); cb.waitUntilCompleted()
                if let e = cb.error { throw Failure(description: "the guide pass failed: \(e.localizedDescription)") }
            }

            // present + rows out
            let tw = Date()
            let core = (y0 - p0) ..< (y1 - p0)
            let rows = core.count
            if dn == nil, let mixed, let lightsA {
                guard let cb = q.makeCommandBuffer() else { throw GPUError.allocation("command buffer") }
                encodeMix(cb, sp, accum: accA, lights: lightsA, mix: mixBuf, out: mixed, width: W, height: bh)
                cb.commit(); cb.waitUntilCompleted()
            }
            if let rec, let aiOut {
                let ta = Date()
                let inv = 1 / Float(finalSpp)
                try rec.addBase(accum: accA.contents().assumingMemoryBound(to: Float.self) + core.lowerBound * W * 4,
                                ids: ids.contents().assumingMemoryBound(to: UInt32.self) + core.lowerBound * W, rows: rows, inv: inv, floorId: floorId, white: white)
                for l in -1 ..< nL {
                    if l < 0 && (envA == nil || !envKept) { continue }
                    guard let cb = q.makeCommandBuffer() else { throw GPUError.allocation("command buffer") }
                    if l < 0 { encodeLayerDenoise(cb, sp, a: accA, aOffset: 0, b: envA, ids: ids, out: aiOut, width: W, height: bh, y0: core.lowerBound, rows: rows, inv: inv, floorId: floorId, white: white) }
                    else { encodeLayerDenoise(cb, sp, a: lightsA!, aOffset: l * W * bh * 16, b: nil, ids: ids, out: aiOut, width: W, height: bh, y0: core.lowerBound, rows: rows, inv: inv, floorId: floorId, white: white) }
                    cb.commit(); cb.waitUntilCompleted()
                    if let e = cb.error { throw Failure(description: "the AfterImage pass failed: \(e.localizedDescription)") }
                    let src = aiOut.contents().assumingMemoryBound(to: Float.self) + core.lowerBound * W * 4
                    if l >= 0 && debug.afterImageLayerShift > 0 {
                        var t = [Float](repeating: 0, count: W * rows * 4)
                        for r in 0 ..< rows { let sr = min(rows - 1, r + debug.afterImageLayerShift); for k in 0 ..< W * 4 { t[r * W * 4 + k] = src[sr * W * 4 + k] } }
                        try t.withUnsafeBufferPointer { try rec.addLayer(l, $0.baseAddress!, rows: rows) }
                    } else { try rec.addLayer(l, src, rows: rows) }
                }
                res.afterImageSeconds += Date().timeIntervalSince(ta)
            }
            let color = out2 ?? out ?? mixed ?? (splitPresent && !radianceRed ? accum : accA)
            let idBlocks = blocks
            /// Straight alpha at core pixel p: the primary hit's coverage, under the split each class's own mixed at the opacity
            /// (rtCover; a class with no sample gives way to the other).
            let idA = ids.contents().assumingMemoryBound(to: UInt32.self), accW = accum.contents().assumingMemoryBound(to: Float.self)
            let opacity = Float(renderer.scene.filiOpacity)
            func cover(_ p: Int) -> Float {
                let i = core.lowerBound * W + p
                let a: Float = idA[i] != 0 ? 1 : 0
                guard split else { return a }
                let b: Float = idA[W * bh + i] != 0 ? 1 : 0
                let op: Float = accW[i * 4 + 3] < 0.5 ? 0 : accW[(W * bh + i) * 4 + 3] < 0.5 ? 1 : opacity
                return b + (a - b) * op
            }
            /// `lights`: the layers composited by the present pass (an undenoised band); a denoised band's color holds them already.
            /// Under splitPresent `src` holds both blocks; `resolved` (u.backdrop.w): they are already one averaged sample each.
            /// `linear`: `src` (and the layers) are the one-block fold.
            func present(_ src: MTLBuffer, alpha: Bool, lights withLights: Bool = false, resolved: Bool = false, linear: Bool = false) throws -> [Float] {
                guard let target, let cb = q.makeCommandBuffer() else { throw GPUError.allocation("present") }
                var pu = uf
                pu[37] = Float(p0).bitPattern; pu[46] = Float(H).bitPattern   // u.rowOff, u.cutPos: StillPipelines.bandPresent
                if resolved { pu[179] = Float(1).bitPattern }
                if linear { pu[178] = 0 }
                let blocks = linear ? 1 : blocks, lightsBuf = linear ? lightsA : lightsBuf
                let lit = withLights && lightsBuf != nil
                pu[43] = Float(lit ? nL : 0).bitPattern
                let rp = MTLRenderPassDescriptor()
                rp.colorAttachments[0].texture = target; rp.colorAttachments[0].loadAction = .dontCare; rp.colorAttachments[0].storeAction = .store
                guard let enc = cb.makeRenderCommandEncoder(descriptor: rp) else { throw GPUError.allocation("present encoder") }
                enc.setViewport(MTLViewport(originX: 0, originY: 0, width: Double(W), height: Double(bh), znear: 0, zfar: 1))
                var photoSizes: [UInt32] = []
                if let photo, let place {
                    enc.setRenderPipelineState(photo.pipes.stillPresent)
                    k.bindPhoto(enc, image: photo.inputs.image, place: place, raw: accum)
                    photoSizes = [UInt32(clamping: W * bh * 16 * accumBlocks)]
                } else { enc.setRenderPipelineState(sp.presentFor(pu, alpha: alpha)) }
                pu.withUnsafeBytes { enc.setFragmentBytes($0.baseAddress!, length: 1312, index: 0) }
                enc.setFragmentBuffer(src, offset: 0, index: 1)
                enc.setFragmentBuffer(ids, offset: 0, index: 2)
                let al = lit ? lightsBuf! : bufs["accumLights"]!
                enc.setFragmentBuffer(al, offset: 0, index: 3)
                enc.setFragmentBuffer(mixBuf, offset: 0, index: 4)
                var st = style.block(rowOff: p0, fullH: H)
                enc.setFragmentBytes(&st, length: 32, index: 5)
                var sizes: [UInt32] = [UInt32(clamping: W * bh * 16 * (photo != nil ? 2 : blocks)), UInt32(clamping: W * bh * 4 * idBlocks),
                                       UInt32(clamping: lit ? nL * W * bh * 16 * blocks : al.length), UInt32(clamping: mixBuf.length)] + photoSizes
                enc.setFragmentBytes(&sizes, length: sizes.count * 4, index: 30)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                drawCage(enc, frame: u0, width: W, height: H, y0: p0, rows: bh)
                enc.endEncoding()
                cb.commit(); cb.waitUntilCompleted()
                if let e = cb.error { throw Failure(description: "the present pass failed: \(e.localizedDescription)") }
                var f = [Float](repeating: 0, count: W * rows * 4)
                try? f.withUnsafeMutableBytes { try GPUStorage.read(target, region: MTLRegionMake2D(0, core.lowerBound, W, rows), into: $0.baseAddress!, bytesPerRow: W * 16) }
                return f
            }
            switch fmt {
            case .png8, .png16, .jpeg, .hdr, .tiff16:
                let cut = settings.transparent && fmt.hasAlpha
                let f = try present(color, alpha: cut, lights: out == nil && mixed == nil, resolved: out2 != nil && photo == nil, linear: foldAcc != nil && color === foldAcc)
                sample()
                if preview != nil && !settings.transparent { paintPreview(f, firstRow: y0) }   // the band as saved (denoised)
                if fmt.bits == 8 {
                    var o = [UInt8](repeating: 0, count: f.count)
                    for i in stride(from: 0, to: f.count, by: 4) {
                        for c in 0 ..< 3 { o[i + c] = UInt8(min(max(f[i + c], 0), 1) * 255 + 0.5) }
                        o[i + 3] = cut ? UInt8(min(max(f[i + 3], 0), 1) * 255 + 0.5) : 255
                    }
                    try o.withUnsafeBytes { try file.append($0) }
                } else {
                    var o = [UInt16](repeating: 0, count: f.count)
                    for i in stride(from: 0, to: f.count, by: 4) {
                        for c in 0 ..< 3 { o[i + c] = UInt16(min(max(f[i + c], 0), 1) * 65535 + 0.5).littleEndian }
                        o[i + 3] = (cut ? UInt16(min(max(f[i + 3], 0), 1) * 65535 + 0.5) : 65535).littleEndian
                    }
                    try o.withUnsafeBytes { try file.append($0) }
                }
            case .exr:
                // scene-linear radiance after exposure (before the display transform), alpha from the primary hit; under
                // Transparent a miss is 0 in every channel (an EXR reads premultiplied: the dome left there would add light)
                let c = color.contents().assumingMemoryBound(to: Float.self) + core.lowerBound * W * 4
                let k = exposure / Float(finalSpp)
                let clear = settings.transparent && !Document.mutated("exrKeepsDome")
                var o = [Float](repeating: 0, count: W * rows * 4)
                for p in 0 ..< W * rows {
                    let a: Float = settings.transparent ? cover(p) : 1, m: Float = clear ? a : 1
                    o[p * 4] = c[p * 4] * k * m; o[p * 4 + 1] = c[p * 4 + 1] * k * m; o[p * 4 + 2] = c[p * 4 + 2] * k * m
                    o[p * 4 + 3] = a
                }
                try o.withUnsafeBytes { try file.append($0) }
            case .passes:
                let C = channels.count, k = exposure / Float(finalSpp)
                let a = accA.contents().assumingMemoryBound(to: Float.self) + core.lowerBound * W * 4
                let bt = (mixed ?? accA).contents().assumingMemoryBound(to: Float.self) + core.lowerBound * W * 4
                let id = ids.contents().assumingMemoryBound(to: UInt32.self) + core.lowerBound * W
                let al = alb!.contents().assumingMemoryBound(to: Float.self) + core.lowerBound * W * 4
                let nr = nrm!.contents().assumingMemoryBound(to: Float.self) + core.lowerBound * W * 4
                let signed = dn != nil && debug.guideFault != .unsigned   // the denoiser's pass already turned N to [-1,1]
                let lb = lightsA?.contents().assumingMemoryBound(to: Float.self)
                let dno = out?.contents().assumingMemoryBound(to: Float.self).advanced(by: core.lowerBound * W * 4)
                var o = [Float](repeating: 0, count: W * rows * C)
                let lightZero = passFaults.lightZero, idShift: Float = passFaults.idShift ? 1 : 0
                let clear = settings.transparent && !Document.mutated("exrKeepsDome")
                for p in 0 ..< W * rows {
                    var v = o.withUnsafeMutableBufferPointer { $0.baseAddress! + p * C }
                    func put(_ x: Float) { v.pointee = x; v += 1 }
                    // beauty and base 0 at a miss under Transparent, as the plain EXR (the layers sum to the beauty)
                    let alpha: Float = settings.transparent ? cover(p) : 1, m: Float = clear ? alpha : 1
                    put(bt[p * 4] * k * m); put(bt[p * 4 + 1] * k * m); put(bt[p * 4 + 2] * k * m)
                    put(alpha)
                    if nL > 0, let lb {
                        put(a[p * 4] * k * m); put(a[p * 4 + 1] * k * m); put(a[p * 4 + 2] * k * m)
                        for l in 0 ..< nL {
                            let q = lb + l * W * bh * 4 + (core.lowerBound * W + p) * 4
                            for c in 0 ..< 3 { put(lightZero && l == 0 ? 0 : q[c] * mixFloats[l * 4 + c] * k) }
                        }
                    }
                    put(al[p * 4]); put(al[p * 4 + 1]); put(al[p * 4 + 2])
                    for c in 0 ..< 3 { put(signed ? nr[p * 4 + c] : nr[p * 4 + c] * 2 - 1) }
                    put(al[p * 4 + 3])
                    let pid = Int(id[p])
                    put(Float(pid) + idShift); put(pid > 0 && pid <= partRows.count ? Float(partRows[pid - 1] + 1) : 0)
                    if let dno { put(dno[p * 4] * k * m); put(dno[p * 4 + 1] * k * m); put(dno[p * 4 + 2] * k * m) }
                }
                try o.withUnsafeBytes { try file.append($0) }
            }
            if let gain {
                // the light the present pass read, before its display transform (bloom and the image style left out)
                let c = color.contents().assumingMemoryBound(to: Float.self), id = ids.contents().assumingMemoryBound(to: UInt32.self)
                let two = splitPresent && !radianceRed, n = W * bh, resolved = out2 != nil && photo == nil
                let unmixed = out == nil && mixed == nil ? (two ? lightsBuf : lightsA) : nil
                let ln = unmixed?.contents().assumingMemoryBound(to: Float.self)
                let trueColor = style.trueColor, flatGain = Document.mutated("hdrFlatGain"), flatFloor = white || settings.shadowCatcher, inv = 1 / Float(finalSpp)
                /// Block k's gain at band pixel i; nothing traced there, or a floor the picture replaces, is left at 1.
                func gainAt(_ k: Int, _ i: Int) -> Float {
                    let pid = id[k * n + i]
                    if pid == 0 || flatGain || (flatFloor && pid == floorId) { return 1 }
                    let o = (k * n + i) * 4, w = two ? (resolved ? 1 : 1 / max(c[o + 3], 1)) : inv
                    var v = SIMD3(c[o], c[o + 1], c[o + 2]) * w
                    if let ln { for l in 0 ..< nL {
                        let q = ((k * nL + l) * n + i) * 4, lw = two ? 1 / max(ln[q + 3], 1) : inv
                        v += SIMD3(ln[q] * mixFloats[l * 4], ln[q + 1] * mixFloats[l * 4 + 1], ln[q + 2] * mixFloats[l * 4 + 2]) * lw
                    } }
                    v *= exposure
                    return HDRPhoto.gain(HDRPhoto.luminance(v.x, v.y, v.z), trueColor: trueColor)
                }
                var g = [Float](repeating: 1, count: W * rows)
                for p in 0 ..< W * rows {
                    let i = core.lowerBound * W + p
                    if two {
                        let a = accW[i * 4 + 3] < 0.5 ? 0 : accW[(n + i) * 4 + 3] < 0.5 ? 1 : opacity
                        g[p] = a * gainAt(0, i) + (1 - a) * gainAt(1, i)
                    } else { g[p] = gainAt(0, i) }
                }
                // no room for the highlights: the picture goes on without them
                do { try g.withUnsafeBytes { try gain.append($0) } } catch { self.gain = nil }
            }
            if let tracedFile {
                let f = try present(accum, alpha: false, lights: true)
                var o = [UInt8](repeating: 255, count: f.count)
                for i in stride(from: 0, to: f.count, by: 4) { for c in 0 ..< 3 { o[i + c] = UInt8(min(max(f[i + c], 0), 1) * 255 + 0.5) } }
                try o.withUnsafeBytes { try tracedFile.append($0) }
            }
            if let idsFile { try idsFile.append(UnsafeRawBufferPointer(start: ids.contents() + core.lowerBound * W * 4, count: rows * W * 4)) }
            if let albFile, let nrmFile, let alb, let nrm {
                try albFile.append(UnsafeRawBufferPointer(start: alb.contents() + core.lowerBound * W * 16, count: rows * W * 16))
                try nrmFile.append(UnsafeRawBufferPointer(start: nrm.contents() + core.lowerBound * W * 16, count: rows * W * 16))
            }
            written += Date().timeIntervalSince(tw)
        }

        if worker {
            res.samples = finalSpp; res.traceSeconds = traced; res.totalSeconds = Date().timeIntervalSince(t0)
            res.peakFootprint = peak; res.lifetimeMaxFootprint = lifetimeMaxFootprint()
            return res
        }
        progress(StillProgress(phase: .saving, fraction: 0.99, samples: finalSpp, of: spp, band: bands, bands: bands, etaSeconds: nil))
        let tw = Date()
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        switch fmt {
        case .png8, .png16, .jpeg, .hdr, .tiff16:
            try file.writeImage(width: W, bitsPerComponent: fmt.bits, float: false, alpha: settings.transparent && fmt.hasAlpha ? .last : .noneSkipLast,
                                space: srgb, type: fmt.type, properties: settings.fileProperties, to: url)
        case .exr: try file.writeImage(width: W, bitsPerComponent: 32, float: true, alpha: settings.transparent ? .last : .noneSkipLast,
                                       space: CGColorSpace(name: CGColorSpace.linearSRGB)!, type: fmt.type, to: url)
        case .passes:
            // written beside under a hidden name and swapped in whole, as the image writes are
            let stage = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent)-\(UUID().uuidString.prefix(8)).partial")
            do { try EXRLayers.write(url: stage, width: W, height: H, channels: channels, rows: try file.mapped()); try Document.swapIn(stage, at: url) }
            catch { try? FileManager.default.removeItem(at: stage); throw error }
        }
        sample()
        if let rec {
            let ta = Date()
            let lf = uf0(38 ..< 43)
            let payload = try rec.finish(lights: lights, spp: finalSpp, exposure: Double(exposure),
                                         bloom: ["intensity": lf[0], "spread": lf[1], "threshold": lf[2]], ca: ["amount": lf[3], "falloff": lf[4]],
                                         bg: [24, 25, 26].map { Double(Float(bitPattern: u0[$0])) }, whiteFloor: white, style: style) { f in
                progress(StillProgress(phase: .afterImage, fraction: 0.99, samples: Int(f * 100), of: 100, band: bands, bands: bands, etaSeconds: nil))
            }
            let chunks = try AfterImage.chunks(payload)
            try PNGText.add(file: url, chunks)
            res.afterImageBytes = chunks.reduce(0) { $0 + $1.key.utf8.count + $1.text.utf8.count + 13 }
            res.afterImageSeconds += Date().timeIntervalSince(ta)
        }
        if let p = debug.tracedPath, let tracedFile { try tracedFile.writeImage(width: W, bitsPerComponent: 8, float: false, alpha: .noneSkipLast, space: srgb, type: .png, to: URL(fileURLWithPath: p)) }
        if let p = debug.idsPath, let idsFile { try idsFile.mapped().write(to: URL(fileURLWithPath: p)) }
        if let p = debug.aovPath, let albFile, let nrmFile {
            try albFile.mapped().write(to: URL(fileURLWithPath: p + ".alb")); try nrmFile.mapped().write(to: URL(fileURLWithPath: p + ".nrm"))
        }
        written += Date().timeIntervalSince(tw)
        res.saved = true
        res.samples = finalSpp
        res.traceSeconds = traced; res.denoiseSeconds = denoised; res.writeSeconds = written
        res.totalSeconds = Date().timeIntervalSince(t0)
        res.peakFootprint = peak
        res.lifetimeMaxFootprint = lifetimeMaxFootprint()
        return res
    }

    /// The band layout this machine gives the still on its own: rows per band, the apron and the pixel budget. `u0`: the frame's words.
    private func ownLayout(_ u0: [UInt32], overlap: Int, alignment: Int) -> (rows: Int, apron: Int, budget: Int) {
        let (W, H) = settings.size
        func uf(_ i: Int) -> Double { Double(Float(bitPattern: u0[i])) }
        let nL = self.nL, ai = afterImage
        var apron = settings.denoise ? overlap : 0
        if ai != nil { apron = max(apron, 2) }   // the layer denoise's 5×5 reach
        if uf(38) > 0 { apron = max(apron, Int((46.0 * Double(W) / 1200).rounded(.up)) + 1) }        // bloom's widest radius
        if uf(41) > 0 { apron = max(apron, Int((uf(41) * 0.015 * Double(H)).rounded(.up)) + 1) }    // chromatic aberration's offset
        if !style.isNeutral && style.sharpen > 0 { apron += 1 }                                       // sharpen's neighbor row
        let align = max(1, alignment)
        // a band starts at y0 − apron: on the denoiser's alignment only while the apron is a multiple of it
        apron = (apron + align - 1) / align * align
        var bandRows = H
        // each light adds its layer (16 B/px); the environment layer a second accumulation; AfterImage a denoise target;
        // lights under the denoiser the mixed color — the band shrinks to hold the same bytes
        // Filigrana opacity (GPUScene.filiSplit): a second block in accum, the layers and the environment layer; a PNG
        // denoises each block (the mixed color and both results); EXR and AfterImage read a linear fold of the two
        let blocks = photo != nil ? 1 : renderer.scene.accumBlocks, split = blocks == 2
        let splitPresent = split && !settings.format.isEXR
        let radianceRed = split && Document.mutated("filiOpacityRadiance")
        let fold = split && (settings.format.isEXR || ai != nil || radianceRed)
        let envPx = ai?.env == true ? 16 : 0
        let perPx = 84 + 16 * nL + envPx + (ai != nil ? 16 : 0) + (nL > 0 ? 16 : 0)
            + (photo != nil ? 16 + (settings.denoise ? 48 : 0) : 0)
            + (split ? 16 + 16 * nL + envPx + (settings.denoise && splitPresent ? 48 : 0) + (fold ? 16 * (1 + nL) + envPx : 0) : 0)
        let budget = debug.bandPixels ?? Self.maxBandPixels * 84 / perPx
        if W * H > budget {
            bandRows = max(align, (budget / W - 2 * apron) / align * align)
        }
        return (bandRows, W * H > budget ? apron : 0, budget)
    }

    /// What Superimpute sends another machine before either traces: this still's own band layout and its sample-0 uniform words
    /// (the frame's, with the scene's filter bits), the words the other machine must match.
    func handshake() throws -> (layout: StillLayout, words: [UInt32], lights: Int, blocks: Int) {
        let (W, H) = settings.size
        var overlap = 0, alignment = 1
        if settings.denoise { let t = try Self.denoiser().tiling(); overlap = t.overlap; alignment = t.alignment }
        var u0 = renderer.uniform(camera: camera, width: W, height: H, tanFov: tanFov, forwardShift: 0, frame: 0, spp: 0, selected: -1, over: words)
        catcherWords(&u0)
        u0[36] = Float(0).bitPattern   // as every sample's words: the present pass's preview denoise is never on in a still
        let own = ownLayout(u0, overlap: overlap, alignment: alignment)
        backdrop(&u0)
        return (StillLayout(rows: own.rows, apron: own.apron), u0, nL, renderer.scene.accumBlocks)
    }

    /// `own` buffers are bound at a byte offset (a band's first untraced row); their size fields are what follows it.
    private func bind(_ enc: MTLComputeCommandEncoder, _ slots: TraceSlots, _ u: [UInt32], own: [String: (MTLBuffer, Int)], room: MTLTexture? = nil) {
        for (name, slot) in slots.buffer {
            if name == "u" { u.withUnsafeBytes { enc.setBytes($0.baseAddress!, length: 1312, index: slot) } }
            else if name == "nodes", let accel { enc.setAccelerationStructure(accel, bufferIndex: slot) }
            else if name == "sphAS", let sphAccel { enc.setAccelerationStructure(sphAccel, bufferIndex: slot) }
            else if let (b, o) = own[name] { enc.setBuffer(b, offset: o, index: slot) }
            else if let b = bufs[name] { enc.setBuffer(b, offset: 0, index: slot) }
        }
        if let accel { enc.useResource(accel, usage: .read) }
        for a in subAccels { enc.useResource(a, usage: .read) }
        if let sphAccel { enc.useResource(sphAccel, usage: .read) }
        for (name, slot) in slots.texture { if let t = name == "roomTex" ? room : tex[name] { enc.setTexture(t, index: slot) } }
        for (name, slot) in slots.sampler { if let x = name == "roomSamp" ? k.photoSampler : samp[name] { enc.setSamplerState(x, index: slot) } }
        var sizes: [UInt32] = slots.sizeFields.map { fld in UInt32(clamping: own[fld.name].map { $0.0.length - $0.1 } ?? logical[fld.name] ?? 0) }
        if slots.sizesSlot >= 0 { enc.setBytes(&sizes, length: max(sizes.count, 1) * 4, index: slots.sizesSlot) }
    }

    /// `rows` rows from u.rowOff on; the buffers are bound whole (the kernel offsets the row itself).
    private func encodeTrace(_ cb: MTLCommandBuffer, _ u: [UInt32], accum: MTLBuffer, ids: MTLBuffer, lights: MTLBuffer?, width w: Int, rows h: Int,
                             place: MTLBuffer?) {
        guard let enc = cb.makeComputeCommandEncoder() else { return }
        var w32 = u
        backdrop(&w32)
        var own: [String: (MTLBuffer, Int)] = ["accum": (accum, 0), "idBuf": (ids, 0)]
        if let lights { own["accumLights"] = (lights, 0) }
        if let photo, let place, let light = photoBlocks.light(photo.inputs, device: k.ctx.device) {
            enc.setComputePipelineState(subAccels.isEmpty ? photo.pipes.trace : (try? k.photoTraceInstanced(photo.pipes)) ?? photo.pipes.trace)
            own["ph"] = (light, 0); own["pl"] = (place, 0)
            bind(enc, photo.pipes.slots, w32, own: own, room: photo.inputs.image.texture)
        } else {
            enc.setComputePipelineState(tracePipe)
            bind(enc, k.slots, w32, own: own)
        }
        enc.dispatchThreadgroups(MTLSize(width: (w + 7) / 8, height: (h + 7) / 8, depth: 1), threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
        enc.endEncoding()
    }

    /// aov_mix with inv 1: accum + Σ layer × mix in accumulation units (the denoiser's input scale divides by spp). With
    /// `cls`, block cls of a Filigrana-opacity accumulation, each pixel over its own sample count (one averaged sample).
    private func encodeMix(_ cb: MTLCommandBuffer, _ sp: StillPipelines, accum: MTLBuffer, lights: MTLBuffer, mix: MTLBuffer, out: MTLBuffer,
                           width w: Int, height h: Int, layers: Int? = nil, cls: Int? = nil) {
        guard let enc = cb.makeComputeCommandEncoder() else { return }
        enc.setComputePipelineState(sp.mix)
        let nl = layers ?? nL, blocks = cls == nil ? 1 : 2
        var p: [UInt32] = [UInt32(w), UInt32(h), UInt32(nl), UInt32(cls ?? 0), Float(1).bitPattern, Float(cls == nil ? 0 : 1).bitPattern, 0, 0]
        enc.setBytes(&p, length: 32, index: 0)
        enc.setBuffer(accum, offset: 0, index: 1); enc.setBuffer(lights, offset: 0, index: 2)
        enc.setBuffer(mix, offset: 0, index: 3); enc.setBuffer(out, offset: 0, index: 4)
        var sizes: [UInt32] = [UInt32(clamping: w * h * 16 * blocks), UInt32(clamping: nl > 0 ? nl * w * h * 16 * blocks : lights.length),
                               UInt32(clamping: mix.length), UInt32(clamping: w * h * 16)]
        enc.setBytes(&sizes, length: 16, index: 30)
        enc.dispatchThreads(MTLSize(width: w * h, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1))
        enc.endEncoding()
    }

    /// Gate control (mutation denoiseInputUlp): every color channel the denoiser reads moved up one float step, the size of the
    /// difference a different order of float additions makes. What the denoiser then does is its own sensitivity, the bar a split
    /// still's denoised picture is held to.
    static func nudgeOneUlp(_ b: MTLBuffer, pixels n: Int) {
        let f = b.contents().assumingMemoryBound(to: Float.self)
        for i in 0 ..< n { for c in 0 ..< 3 { f[i * 4 + c] = f[i * 4 + c].nextUp } }
    }

    /// rendre.html _rtFoldSplit: `layers` layers of `pixels` in each of the two blocks of `src` (the paths that saw the cage,
    /// then those that left it out) folded in linear light at `opacity`, each pixel scaled back to `spp` samples (w = spp);
    /// a block with no sample gives way to the other.
    static func foldSplit(_ src: MTLBuffer, into dst: MTLBuffer, layers: Int, pixels n: Int, opacity a: Float, spp: Int) {
        let s = src.contents().assumingMemoryBound(to: Float.self), d = dst.contents().assumingMemoryBound(to: Float.self)
        let S = Float(spp)
        for l in 0 ..< layers {
            for i in 0 ..< n {
                let oA = (l * n + i) * 4, oB = ((layers + l) * n + i) * 4
                let nA = s[oA + 3], nB = s[oB + 3]
                let wA = nA > 0 ? (nB > 0 ? a : 1) / nA : 0, wB = nB > 0 ? (nA > 0 ? 1 - a : 1) / nB : 0
                for k in 0 ..< 3 { d[oA + k] = (s[oA + k] * wA + s[oB + k] * wB) * S }
                d[oA + 3] = S
            }
        }
    }

    private func encodeLayerDenoise(_ cb: MTLCommandBuffer, _ sp: StillPipelines, a: MTLBuffer, aOffset: Int, b: MTLBuffer?, ids: MTLBuffer, out: MTLBuffer,
                                    width w: Int, height h: Int, y0: Int, rows: Int, inv: Float, floorId: UInt32, white: Bool) {
        guard let enc = cb.makeComputeCommandEncoder() else { return }
        enc.setComputePipelineState(sp.layerDenoise)
        enc.setBuffer(a, offset: aOffset, index: 0); enc.setBuffer(b ?? a, offset: b == nil ? aOffset : 0, index: 1)
        enc.setBuffer(ids, offset: 0, index: 2); enc.setBuffer(out, offset: 0, index: 3)
        var p: [UInt32] = [UInt32(w), UInt32(h), UInt32(y0), UInt32(rows), inv.bitPattern, floorId, white ? 1 : 0, b == nil ? 0 : 1,
                           debug.afterImageRawLayers ? 1 : 0]
        enc.setBytes(&p, length: 36, index: 4)
        enc.dispatchThreads(MTLSize(width: w, height: rows, depth: 1), threadsPerThreadgroup: MTLSize(width: 16, height: 8, depth: 1))
        enc.endEncoding()
    }

    /// `cls` (a split still's denoise): every guide path with the cage (0, u.backdrop.w 2) or without it (1, 3).
    private func encodeAOV(_ cb: MTLCommandBuffer, _ sp: StillPipelines, _ u: [UInt32], alb: MTLBuffer, nrm: MTLBuffer, rowOffset r: Int, width w: Int, height h: Int,
                           cls: Int? = nil) {
        guard let enc = cb.makeComputeCommandEncoder() else { return }
        let pipe = subAccels.isEmpty ? sp.aov : ((try? k.aovInstanced()) ?? sp.aov)
        enc.setComputePipelineState(pipe)
        var w32 = u
        backdrop(&w32)
        if let cls { w32[179] = Float(2 + cls).bitPattern }
        bind(enc, sp.aovSlots, w32, own: ["aovAlb": (alb, r * w * 16), "aovNrm": (nrm, r * w * 16)])
        enc.dispatchThreadgroups(MTLSize(width: (w + 7) / 8, height: (h + 7) / 8, depth: 1), threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
        enc.endEncoding()
    }
}
