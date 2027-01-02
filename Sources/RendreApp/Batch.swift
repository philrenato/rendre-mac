import AppKit
import simd
import RendreImport
import RendreDoc
import RendreScene

/// The look a queued still renders with, taken when it was added (rtFilmSnap + rtCapturePartsFull): the camera, the
/// viewport's shape (the safe box the still frames), the environment, every part's material and visibility, and the
/// background, the exposure, the depth of field and the image style (a Film key's own, so a focus pull, an exposure
/// ramp or a grade keys).
/// Bounces pass through from the file unchanged.
struct BatchSnapshot {
    var camera: OrbitCamera
    /// The stage's size in points (look.cam's cw × ch): the safe box the still frames.
    var viewSize: CGSize
    var viewAspect: Double { Double(viewSize.width) / Double(max(1, viewSize.height)) }
    var env: EnvironmentState
    var parts: [Document.PartMaterial]
    /// The explode channel (exSpread, exLift, exTurn) and the Floor's visibility, when the look carries them.
    var ex: ExplodreSnap? = nil
    var floorVisible: Bool? = nil
    /// Each part's visibility (the Floor's is floorVisible) and the background color, when the look carries them.
    var visible: [Bool]? = nil
    var bg: [Double]? = nil
    /// The exposure multiplier and the depth of field (aperture, focus bias, absolute focus), when the look carries them.
    var exposure: Double? = nil
    var dof: (aperture: Double, focusBias: Double, focusAbs: Double?)? = nil
    /// The record's style; a record written without one is ungraded.
    var style = ImageStyle()
    /// The rest of the look the preview draws with (bounces, bloom, its spread, aberration, the Floor's shadow, advanced dispersion), when the look carries them.
    var lookRest: LookRest? = nil
    /// The photo behind the model; nil renders without one.
    var photo: PhotoRecord? = nil
    /// The Explodre feel, order and pattern behind `ex`.
    var exMode: ExplodreMode? = nil
    /// Every label (its picture, and a video's mode, offset, rate and keys) and the scene clock the video labels follow.
    var labels: LabelState? = nil
    var labelTime: Double? = nil
    /// The Field media clock.
    var volTime: Double? = nil
    /// The cut-view plane.
    var section: SectionSnap? = nil
    /// Where each moved part stands (Document.placements), and the sample each rigged part shows (a clip's pose).
    var placements: [Int: simd_double4x4]? = nil
    var rigShown: [Int: Double]? = nil
    /// Parts the Tracks have moved at the scrubbed clock (the preview's pose), by part: kept so the item renders where the preview showed them.
    var trackMoves: [Int: Explodre.Xf]? = nil
    /// The paint on the parts, the Filigrana switches, the lights' mix (audio envelope, breakup phase), Explodre's per-part answers and
    /// the Field unfreeze offsets.
    var paint: BatchPaint? = nil
    var fili: FiliSwitches? = nil
    var mix: MixSnap? = nil
    var exFine: ExplodreFine? = nil
    var volResume: [String: Double]? = nil
}

/// Painted triangles by scene triangle index (12 floats each) for a part painted as triangles, and the dab log of a part painted as one.
struct BatchPaint: Equatable { var tris: [UInt32] = [], rgba: [Float] = [], logs: [Int: [PaintOp]] = [:] }
struct FiliSwitches: Equatable { var on: Bool, lines: Bool, creaseDashes: Bool, membrane: Bool, opacity: Double }
struct MixSnap: Equatable {
    var envelope: Double?
    var time: Double
}
struct AimSnap: Equatable { var dir: SIMD3<Double>, own: Double }
struct ExplodreFine: Equatable { var turns: [Int: Double] = [:], aims: [Int: AimSnap] = [:], opens: [Int: String] = [:], holds: [Int: String] = [:] }

struct LookRest: Equatable { var bounces: Int, bloom: Double, spread: Double, aberration: Double, floorShadow: Double, dispersion: Double }
struct ExplodreMode: Equatable { var feel: Explodre.Feel, order: Explodre.Order, pattern: Explodre.Pattern }
struct SectionSnap: Equatable { var on: Bool, axis: Int, slice: Double, sign: Double }

/// One queued render (the web's rtBatch item): a still, or a film (its keys and timeline as they were when added).
/// `raw` is the item's file record: keys this edition does not read (`scene`, `lightsSnap`, …) are written back
/// unchanged.
struct BatchItem {
    enum Status: String { case pending, held, running, done, error }
    enum Kind: String { case still, film }
    static let icon: [Status: String] = [.pending: "○", .held: "◌", .running: "●", .done: "✓", .error: "✕"]

    var id: Int
    var kind = Kind.still
    var label: String
    var status: Status = .pending
    var W: Int, H: Int, SPP: Int
    /// The size and samples asked for, before a time budget scaled them (_origWH / _origSPP).
    var origWH: (Int, Int)?
    var origSPP: Int?
    var alpha = false
    var denoise = true
    /// Mac: the Render Still options past the web's (format, shadow catcher, mattes), as the sheet had them.
    var format = StillFormat.png8
    var catcher: (on: Bool, accurate: Bool, strength: Double) = (false, false, 1.6)
    var mattes = false
    var snapshot: BatchSnapshot?
    /// lightsSnap: the rig as it was when the item was added (none for a record that carries none).
    var lights: [SceneLight]?
    var geomKey: (name: String, tris: Int)
    var thumb: NSImage?
    var thumbDataURL: String?
    var raw = JSONObject()
    var resultURL: URL?
    var error: String?
    /// The durable record (r00000-460): a stable uid, the finished render's file in the batch folder (`out`; while
    /// rendering, the name it is going to), when its status last changed, and whether a run stopped while it was rendering.
    var uid = BatchItem.newUid()
    var out: BatchOut?
    var at: Date?
    /// Read back as "rendering": a run died with this item in flight; it renders again into out.name.
    var interrupted = false
    /// A line beside the status this session ("changed since it rendered; kept").
    var note: String?
    /// Renders started for this item in this session (a gate counts them).
    var renders = 0
    /// A film: its frame count (informational), keys, duration, frame rate and aspect.
    var frames = 1
    var filmKeys: [FilmKey] = []
    /// The ANIMATION drawer's switches as the item was added (`anim`); nil in an older queue's film, which plays its keys and clips.
    var anim: AnimSettings?
    var filmDur = 8.0, filmFps = 24, filmAspect = 1.7778, filmLoop = false
    /// Film's denoise as the item was added with it (a movie's frames are denoised only when this is on).
    var filmDenoise = false
    /// The film's motion blur when it was added.
    var filmBlur = 0.0
    /// A film's rigged parts' clip choices and sequences as they were when it was added, by part index (item.motion in the
    /// file); the run plays these, whatever the Motion card says by then.
    var motion: [MotionState?]?
    /// The run's clock: the estimate when Start was clicked and when the item began, when it began, its seconds, and
    /// where the seconds went (trace, denoise, write, setup; a film's encode).
    var estimateAtStart: Double?, estimateAtItemStart: Double?
    var startedAt: Date?, seconds: Double?
    var times: [String: Double] = [:]

    static func newUid() -> String { "i" + randomHex(6) }

    /// The file's word for the status (running is "rendering", error "failed"); read back, an unknown word is pending.
    var fileStatus: String {
        switch status {
        case .pending: return interrupted ? "rendering" : "pending"
        case .held: return interrupted ? "rendering" : error != nil ? "failed" : "held"
        case .running: return "rendering"
        case .done: return "done"
        case .error: return "failed"
        }
    }

    var requestedWH: (Int, Int) { origWH ?? (W, H) }
    var requestedSPP: Int { origSPP ?? SPP }
}

/// A finished render as the file records it: its name in the batch folder, its size and its SHA-256 (a frames folder:
/// the total size, and the SHA-256 of its files' "<name>\t<sha256>\n" lines sorted by name). `os` is the edition that
/// wrote it ("mac", "win", "web"); a render made elsewhere is trusted as done.
struct BatchOut: Equatable {
    var name: String
    var bytes: Int?
    var sha256: String?
    var os: String?

    var json: JSON {
        var o = JSONObject()
        o["name"] = .string(name)
        if let bytes { o["bytes"] = .num(Double(bytes)) }
        if let sha256 { o["sha256"] = .string(sha256) }
        if let os { o["os"] = .string(os) }
        return .object(o)
    }

    init(name: String, bytes: Int? = nil, sha256: String? = nil, os: String? = nil) {
        self.name = name; self.bytes = bytes; self.sha256 = sha256; self.os = os
    }

    init?(json j: JSON?) {
        guard let o = j?.object, let n = o["name"]?.string, !n.isEmpty, !n.contains("/"), n != ".", n != ".." else { return nil }
        name = n
        bytes = o["bytes"]?.double.flatMap { $0 >= 0 && $0 < 9e15 ? Int($0) : nil }
        sha256 = o["sha256"]?.string
        os = o["os"]?.string
    }
}

/// The output folder of a batch's last run as its file records it: the path as that computer wrote it, the path
/// relative to the scene file's folder ('/' separators, nil on another volume), and which edition wrote it.
struct BatchFolderRecord: Equatable {
    var abs: String?
    var rel: String?
    var os: String

    var json: JSON {
        var o = JSONObject()
        if let abs { o["abs"] = .string(abs) }
        o["rel"] = rel.map { .string($0) } ?? .null
        o["os"] = .string(os)
        return .object(o)
    }

    init(abs: String?, rel: String?, os: String) { self.abs = abs; self.rel = rel; self.os = os }

    init?(json j: JSON?) {
        guard let o = j?.object else { return nil }
        abs = o["abs"]?.string; rel = o["rel"]?.string; os = o["os"]?.string ?? ""
    }
}

/// Random lowercase hex, 2 × `bytes` characters.
func randomHex(_ bytes: Int) -> String {
    var g = SystemRandomNumberGenerator()
    return (0 ..< bytes).map { _ in String(format: "%02x", UInt8.random(in: 0 ... 255, using: &g)) }.joined()
}

enum BatchBudget {
    /// RT_RES_TIERS.
    static let tiers = [(3840, 2160), (2560, 1440), (1920, 1080), (1280, 720)]

    /// rtBatchApplyBudget on the pending items: each starts from its request; samples shrink by r^(1−w) toward a
    /// floor of min(request, 256) (16 for a film), then resolution steps down the tiers (largest items first), then samples go to
    /// their floor. `sec` is the estimate for one item. Returns the total estimate after the shrink.
    @discardableResult
    static func apply(_ items: inout [BatchItem], hours: Double, priority: Double, sec: (BatchItem) -> Double) -> Double {
        let pend = items.indices.filter { items[$0].status == .pending }
        guard !pend.isEmpty else { return 0 }
        let budget = hours * 3600
        for i in pend {
            if items[i].origSPP == nil { items[i].origSPP = items[i].SPP; items[i].origWH = (items[i].W, items[i].H) }
            items[i].SPP = items[i].origSPP!; (items[i].W, items[i].H) = items[i].origWH!
        }
        func total() -> Double { pend.reduce(0) { $0 + sec(items[$1]) } }
        var t = total()
        if t <= budget { return t }
        func floorFor(_ it: BatchItem) -> Int { min(it.origSPP ?? it.SPP, it.kind == .film ? 16 : 256) }
        let w = max(0, min(1, priority / 100))
        let r = max(0.01, min(1, budget / t))
        let sf = pow(r, 1 - w)
        for i in pend { items[i].SPP = max(floorFor(items[i]), Int((Double(items[i].SPP) * sf).rounded())) }
        t = total()
        if t <= budget * 1.05 { return t }
        let byPixels = pend.sorted { items[$0].W * items[$0].H > items[$1].W * items[$1].H }
        outer: for i in byPixels {
            if t <= budget { break }
            for (tw, _) in tiers where tw < items[i].W {
                let before = sec(items[i]), oldW = items[i].W
                items[i].H = Int((Double(tw) * Double(items[i].H) / Double(oldW)).rounded()); items[i].W = tw
                t += sec(items[i]) - before
                if t <= budget { continue outer }
            }
        }
        if t > budget {
            for i in pend { items[i].SPP = floorFor(items[i]) }
            t = total()
        }
        return t
    }
}

/// The web's _fmtSec.
func batchDuration(_ s: Double) -> String {
    !s.isFinite ? "—" : s < 1 ? "<1s" : s < 90 ? "\(Int(s.rounded()))s" : s < 3600 ? "\(Int((s / 60).rounded()))m"
        : "\(Int(s / 3600))h \(Int((s.truncatingRemainder(dividingBy: 3600) / 60).rounded()))m"
}

/// _rtNameTailAt: where a render name's tail starts (its …-word-YYYYMMDD), else the last 22 characters.
func nameTailAt(_ s: String) -> String.Index {
    if let r = s.range(of: #"-[^-]+-\d{8}$"#, options: .regularExpression), r.lowerBound > s.startIndex { return r.lowerBound }
    return s.index(s.endIndex, offsetBy: -min(22, s.count))
}

// MARK: file records

extension BatchItem {
    /// _rtGeomKeyMatches: by import name (the boot object as .obj and .glb is one model), else by triangle count.
    static func geomMatches(_ k: (name: String, tris: Int), name: String?, tris: Int) -> Bool {
        func norm(_ n: String?) -> String {
            let l = (n ?? "").lowercased()
            return l.range(of: #"^default[ _]object(\.(obj|glb))?$"#, options: .regularExpression) != nil ? "default object" : l
        }
        let kn = norm(k.name), cn = norm(name)
        return !kn.isEmpty ? kn == cn : k.tris == tris
    }
}

/// Foundation values ↔ the document's JSON, for records built here.
func docJSON(_ v: Any) -> JSON {
    switch v {
    case let b as Bool: return .bool(b)
    case let i as Int: return .num(Double(i))
    case let d as Double: return .num(d)
    case let s as String: return .string(s)
    case let a as [Any]: return .array(a.map(docJSON))
    case let o as [String: Any]:
        var r = JSONObject()
        for k in o.keys.sorted() { r[k] = docJSON(o[k]!) }
        return .object(r)
    case let o as JSONObject: return .object(o)
    case let j as JSON: return j
    default: return .null
    }
}

func imageDataURL(_ img: NSImage) -> String? {
    guard let t = img.tiffRepresentation, let rep = NSBitmapImageRep(data: t), let png = rep.representation(using: .png, properties: [:]) else { return nil }
    return "data:image/png;base64," + png.base64EncodedString()
}

func imageFromDataURL(_ s: String) -> NSImage? {
    guard let comma = s.firstIndex(of: ","), let d = Data(base64Encoded: String(s[s.index(after: comma)...])) else { return nil }
    return NSImage(data: d)
}
