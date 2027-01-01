import Foundation

/// The parts of a render the clock prices: a still or a film, its size, samples and the passes past the trace.
struct RenderJob {
    var W: Int, H: Int, spp: Int
    /// A film's frames (each a still of its own, no denoise); 1 for a still.
    var frames = 1
    var film = false
    var denoise = false
    /// The shadow catcher's Accurate pass: the floor traced again with every other part hidden.
    var accurateShadow = false
    /// The shadow catcher or mattes: the frame's part ids read back and the extra files written.
    var extras = false
    /// AfterImage's environment layer: the same samples traced again with the environment off.
    var envLayer = false
    /// Transparent background with no shadow catcher: the Floor is out of the trace, which is then cheaper.
    var cutout = false
    /// The shadow catcher: the Floor traced as a flat lit plane, dearer or cheaper than the scene's own floor.
    var catcher = false
    /// The trace's own kind, priced apart from the scene's plain trace.
    var variant: String? { cutout ? "cutout" : catcher ? "catcher" : nil }
    var MP: Double { Double(W * H) / 1e6 }
}

/// How long a render takes on this Mac, from what this Mac measured: seconds per sample per megapixel of a still's
/// trace on this scene (a scene is its model: import name and triangle count), else the stage's own frames on this
/// scene scaled by how a still's trace compares with the stage's here, then the fixed costs (setup, denoise, writing,
/// the Accurate shadow pass, a film's frames). Each finished render teaches the figures it measured, smoothed, so the
/// estimates still to come follow what the GPU does now, shared or throttled. A figure measured on another scene is
/// never taken as this one's.
@MainActor
final class RenderClock {
    static let shared = RenderClock()

    enum Source: String { case still, saved, running, stage, otherScene, guess }
    struct Estimate {
        var seconds: Double
        var source: Source
        /// No render has been measured on this scene: the number comes from the stage, another scene or a guess.
        var rough: Bool
        static let zero = Estimate(seconds: 0, source: .still, rough: false)
    }

    /// One scene's measured figures (any may be missing until a render measures it).
    struct SceneCost: Codable {
        var k: Double?
        /// The same for a cutout and for the shadow catcher (RenderJob.variant).
        var variantK: [String: Double] = [:]
        var filmK: Double?
        var writePerMP: Double?
        var setup: Double?
        var floorRatio: Double?
        var frameOverhead: Double?
        var thermal = 0
        var lowPower = false
        var at = Date()
        /// Measured in this run of the app (not read back from an earlier one).
        var live = false
        private enum CodingKeys: String, CodingKey { case k, variantK, filmK, writePerMP, setup, floorRatio, frameOverhead, thermal, lowPower, at }
    }

    /// This Mac's figures, any scene: seconds per megapixel to denoise and to write, a still's trace seconds per
    /// sample per megapixel over the stage's on the same scene, and the defaults a scene starts from.
    struct MachineCost: Codable {
        var denoisePerMP = 0.15
        /// The denoiser's seconds whatever the size (its setup), and the last denoise measured (megapixels, seconds),
        /// which with the next one at another size splits the time into the two.
        var denoiseFixed = 0.2
        var lastDenoise: [Double]?
        var writePerMP = 0.05
        var stageRatio = 1.3
        var stageRatioLearned = false
        var setup = 0.1
        var floorRatio = 1.2
        var frameOverhead = 0.05
        var frameOverheadPerMP = 0.1
        var extrasPerMP = 0.15
        /// A cutout's and a catcher's trace rate over the same scene's plain one, until that kind has rendered on the
        /// scene. Not learned: it moves with the scene (the catcher 1.47 on the torch, 0.92 on a heavy scan).
        var variantRatio = ["cutout": 0.5, "catcher": 1.0]
        /// A film frame's trace rate over the same scene's still (a film frame is small and never denoised).
        var filmRatio = 0.5
    }

    private(set) var scenes: [String: SceneCost] = [:]
    private(set) var machine = MachineCost()
    /// The last still's figure on any scene (what a render on a scene with nothing measured falls back to).
    private(set) var lastK: Double?
    /// A scene's rate read off the still tracing now (its own time per sample so far), until a render finishes there.
    private(set) var running: [String: Double] = [:]

    /// Smoothing: each new measurement moves a figure half way.
    static let blend = 0.5
    /// A measurement older than this is not trusted as this scene's.
    static let staleAfter: TimeInterval = 14 * 86400
    /// Stills under this much work (samples × megapixels) teach no rate: the fixed cost per buffer swamps the trace.
    static let minWork = 4.0

    private static let key = "renderClock"
    /// A script run neither reads nor writes the figures earlier runs kept.
    private let persists = TestScript.path == nil && !MovieCommand.running

    init() {
        guard persists, let d = UserDefaults.standard.data(forKey: Self.key),
              let o = try? JSONDecoder().decode(Stored.self, from: d) else { return }
        machine = o.machine
        scenes = o.scenes.filter { Date().timeIntervalSince($0.value.at) < Self.staleAfter }
    }

    private struct Stored: Codable { var machine: MachineCost; var scenes: [String: SceneCost] }

    private func save() {
        guard persists else { return }
        let keep = scenes.sorted { $0.value.at > $1.value.at }.prefix(40)
        if let d = try? JSONEncoder().encode(Stored(machine: machine, scenes: Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) }))) {
            UserDefaults.standard.set(d, forKey: Self.key)
        }
    }

    /// How much slower this Mac runs now than when `c` was measured: its thermal state and Low Power Mode then and now.
    static func conditions(since c: SceneCost?) -> Double {
        func slow(_ thermal: Int, _ low: Bool) -> Double { [1.0, 1.05, 1.35, 2.0][max(0, min(3, thermal))] * (low ? 1.3 : 1) }
        let p = ProcessInfo.processInfo
        let now = slow(p.thermalState.rawValue, p.isLowPowerModeEnabled)
        return c.map { now / slow($0.thermal, $0.lowPower) } ?? now
    }

    /// `job` on `scene`; `stageK` is the stage's seconds per sample per megapixel at rest on this scene now.
    func estimate(_ job: RenderJob, scene: String, stageK: Double?) -> Estimate {
        if Document.mutated("batchEstimateConstantK") {
            let k = lastK ?? stageK ?? 0.05
            return Estimate(seconds: k * Double(max(1, job.spp)) * job.MP * Double(max(1, job.frames)), source: .guess, rough: false)
        }
        let c = scenes[scene]
        let k: Double, source: Source
        let ratio = job.film ? machine.filmRatio : job.variant.map { machine.variantRatio[$0] ?? 1 } ?? 1
        let base = c?.k ?? running[scene]
        let mine = job.film ? c?.filmK : job.variant.flatMap { c?.variantK[$0] ?? running[scene + "|" + $0] }
        if let m = mine ?? base.map({ $0 * (job.film || job.variant != nil ? ratio : 1) }) {
            k = m; source = c?.k != nil || c?.filmK != nil || !(c?.variantK.isEmpty ?? true) ? (c?.live == true ? .still : .saved) : .running
        }
        else if let s = stageK, s > 0 { k = s * machine.stageRatio * ratio; source = .stage }
        else if let l = lastK { k = l; source = .otherScene }
        else { k = 0.05; source = .guess }
        // the stage's rate stands for a still's only roughly: their ratio moves with the scene (0.98 on the torch, 1.6 on
        // a heavy scan, M1 Max)
        let rough = source == .otherScene || source == .guess || source == .stage
        // a figure measured earlier is scaled by how much slower this Mac runs now; the stage's is measured now
        let slow = source == .still || source == .saved ? Self.conditions(since: c) : source == .stage || source == .running ? 1 : Self.conditions(since: nil)
        let spp = Double(max(1, job.spp)), MP = job.MP
        var trace = k * spp * MP * (job.envLayer ? 2 : 1)
        if job.accurateShadow { trace *= 1 + (c?.floorRatio ?? machine.floorRatio) }
        let setup = c?.setup ?? machine.setup
        let s: Double
        if job.film {
            let frame = k * spp * MP + (c?.frameOverhead ?? (machine.frameOverhead + machine.frameOverheadPerMP * MP))
            s = setup + Double(max(1, job.frames)) * frame
        } else {
            s = setup + trace + (job.denoise ? machine.denoiseFixed + machine.denoisePerMP * MP : 0) + (c?.writePerMP ?? machine.writePerMP) * MP + (job.extras ? machine.extrasPerMP * MP : 0)
        }
        return Estimate(seconds: s * slow, source: source, rough: rough)
    }

    /// What is left of `job` with `elapsed` seconds gone: the trace's own ETA while it traces (`traceLeft`), else
    /// the estimate less the time gone, never under a tenth of the post-trace work.
    func remaining(_ job: RenderJob, scene: String, stageK: Double?, elapsed: Double, traceLeft: Double?, inPost: Bool) -> Double {
        let e = estimate(job, scene: scene, stageK: stageK)
        if Document.mutated("batchEstimateConstantK") { return e.seconds }
        var post = job.denoise ? machine.denoiseFixed + machine.denoisePerMP * job.MP : 0
        post += (scenes[scene]?.writePerMP ?? machine.writePerMP) * job.MP + (job.extras ? machine.extrasPerMP * job.MP : 0)
        if job.accurateShadow, let k = scenes[scene]?.k ?? stageK.map({ $0 * machine.stageRatio }) {
            post += k * Double(job.spp) * job.MP * (scenes[scene]?.floorRatio ?? machine.floorRatio)
        }
        if let t = traceLeft, !inPost { return t + post }
        return max(0.1 * post, e.seconds - elapsed)
    }

    /// The still tracing now on `scene` has done `fraction` of its trace, and its own ETA says `left` seconds remain.
    func tracing(_ job: RenderJob, scene: String, fraction: Double, left: Double) {
        guard fraction >= 0.1, fraction < 1, left > 0, !job.film else { return }
        running[scene + (job.variant.map { "|" + $0 } ?? "")] = left / (1 - fraction) / (Double(max(1, job.spp)) * job.MP * (job.envLayer ? 2 : 1))
    }

    /// Batch Start's probe measured `k` on `scene` (for the variant the stage showed).
    func probed(scene: String, variant: String?, k: Double) { running[scene + (variant.map { "|" + $0 } ?? "")] = k }

    private func blend(_ old: Double?, _ new: Double) -> Double { old.map { $0 + (new - $0) * Self.blend } ?? new }

    private func stamp(_ c: inout SceneCost, _ scene: String) {
        let p = ProcessInfo.processInfo
        c.thermal = p.thermalState.rawValue; c.lowPower = p.isLowPowerModeEnabled; c.at = Date(); c.live = true
        scenes[scene] = c
        save()
    }

    /// A still finished: its trace rate on this scene, the stage ratio (when the stage was measured at rest on this
    /// scene), and the denoise and write rates.
    func learnStill(_ job: RenderJob, scene: String, res: StillResult, stageK: Double?) {
        guard res.saved, !res.stopped, res.samples > 0 else { return }
        let MP = Double(res.width * res.height) / 1e6, work = Double(res.samples) * MP
        var c = scenes[scene] ?? SceneCost()
        running = running.filter { !$0.key.hasPrefix(scene) }
        if res.traceSeconds > 0 { lastK = res.traceSeconds / work }
        if work >= Self.minWork, res.traceSeconds > 0 {
            let k = res.traceSeconds / work / (job.envLayer ? 2 : 1)
            if let v = job.variant {
                c.variantK[v] = c.live ? blend(c.variantK[v], k) : k
            } else {
                c.k = c.live ? blend(c.k, k) : k
            }
            if job.variant == nil, let s = stageK, s > 0 {
                machine.stageRatio = machine.stageRatioLearned ? blend(machine.stageRatio, k / s) : k / s
                machine.stageRatioLearned = true
            }
        }
        if job.denoise, res.denoiseSeconds > 0 {
            let t = res.denoiseSeconds
            if let l = machine.lastDenoise, l.count == 2, abs(MP - l[0]) > 0.5 {
                let slope = max(0, (t - l[1]) / (MP - l[0]))
                machine.denoiseFixed = blend(machine.denoiseFixed, max(0, t - slope * MP))
            }
            machine.denoisePerMP = blend(machine.denoisePerMP, max(0, t - machine.denoiseFixed) / MP)
            machine.lastDenoise = [MP, t]
        }
        if res.writeSeconds > 0 {
            c.writePerMP = c.live ? blend(c.writePerMP, res.writeSeconds / MP) : res.writeSeconds / MP
            machine.writePerMP = blend(machine.writePerMP, res.writeSeconds / MP)
        }
        stamp(&c, scene)
    }

    /// A batch item finished in `itemSeconds`, of which `inner` were its render (the still job's own seconds, or the
    /// film's): the rest is its setup, plus the Accurate pass and the extras for a still that has them.
    func learnItem(_ job: RenderJob, scene: String, itemSeconds: Double, inner: Double) {
        var c = scenes[scene] ?? SceneCost()
        let over = max(0, itemSeconds - inner), setup = c.setup ?? machine.setup
        if job.film || (!job.extras && !job.accurateShadow) {
            c.setup = blend(c.setup, over); machine.setup = blend(machine.setup, over)
        } else if !job.accurateShadow {
            machine.extrasPerMP = blend(machine.extrasPerMP, max(0, over - setup) / job.MP)
        } else if let k = c.k {
            let rest = over - setup - (job.extras ? machine.extrasPerMP * job.MP : 0)
            c.floorRatio = blend(c.floorRatio, max(0, rest) / (k * Double(max(1, job.spp)) * job.MP))
        }
        stamp(&c, scene)
    }

    /// A film finished: its frames' trace rate and the seconds per frame past the trace (pose, cut, writing, encoding).
    func learnFilm(_ job: RenderJob, scene: String, frames: Int, traceSeconds: Double, movieSeconds: Double) {
        guard frames > 0, traceSeconds > 0 else { return }
        var c = scenes[scene] ?? SceneCost()
        let k = traceSeconds / (Double(frames * max(1, job.spp)) * job.MP)
        c.filmK = c.live ? blend(c.filmK, k) : k
        if let s = c.k, c.live { machine.filmRatio = blend(machine.filmRatio, k / s) }
        let per = max(0, movieSeconds - traceSeconds) / Double(frames)
        c.frameOverhead = c.live ? blend(c.frameOverhead, per) : per
        machine.frameOverheadPerMP = blend(machine.frameOverheadPerMP, max(0, per - machine.frameOverhead) / max(job.MP, 0.01))
        stamp(&c, scene)
    }

    /// Where `scene`'s figure comes from now (the gate reads it).
    func source(scene: String, stageK: Double?) -> Source { estimate(RenderJob(W: 64, H: 64, spp: 1), scene: scene, stageK: stageK).source }
}
