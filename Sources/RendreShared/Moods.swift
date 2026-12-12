// Moods: the web's RT_MOODS and RT_MOOD_RULES (shared/moods.json) and the roll between MOODS-PURE-BEGIN and
// MOODS-PURE-END in rendre.html, line for line: the same mulberry32, the same role assignment, the same draws in
// the same order, so a mood at a seed dresses the same parts the same way in both editions. Colors come from the
// table as the web computed them (paletteLin, bgRGB, floorLin); nothing here converts a color.
import Foundation

public struct MoodRole: Sendable, Equatable {
    public let m: [String]
    public let c: [Int]?
}

public struct Mood: Sendable {
    public let id: String
    public let name: String
    public let palette: [String]
    public let paletteLin: [[Double]]
    public let roles: [String: MoodRole]
    public let envSlug: String
    public let envRot: Double
    public let envIntensity: Double?
    /// A Light Rig preset id (.string) or the rig's light records (.array).
    public let lights: JSONValue?
    public let envDim: Double?
    public let style: [String: Double]
    public let bgRGB: [Double]
    public let flat: Bool
    public let floorLin: [Double]?
    /// The light set: no roles; a plan leaves every part's material as it is.
    public let light: Bool

    init(_ o: [String: JSONValue]) throws {
        id = try req(o, "id", \.string); name = try req(o, "name", \.string)
        palette = (o["palette"]?.array ?? []).compactMap(\.string)
        paletteLin = (o["paletteLin"]?.array ?? []).map { $0.doubles ?? [] }
        var r: [String: MoodRole] = [:]
        for (k, v) in o["roles"]?.object ?? [:] {
            r[k] = MoodRole(m: (v["m"]?.array ?? []).compactMap(\.string), c: v["c"]?.array?.compactMap { $0.double.map { Int($0) } })
        }
        roles = r
        let e = o["env"]?.object ?? [:]
        envSlug = e["slug"]?.string ?? "studio"; envRot = e["rot"]?.double ?? 0; envIntensity = e["intensity"]?.double
        lights = o["lights"]; envDim = o["envDim"]?.double
        var st: [String: Double] = [:]
        for (k, v) in o["style"]?.object ?? [:] { if let d = v.double { st[k] = d } }
        style = st
        bgRGB = o["bgRGB"]?.doubles ?? [1, 1, 1]
        if case .bool(let b)? = o["flat"] { flat = b } else { flat = false }
        floorLin = o["floorLin"]?.doubles
        if case .bool(let b)? = o["light"] { light = b } else { light = false }
    }

    init(mixOf p: Mood, roles: [String: MoodRole], env: Mood, lights: Mood, style: Mood, ground: Mood) {
        id = "mix"; name = "Mix"; palette = p.palette; paletteLin = p.paletteLin; self.roles = roles
        envSlug = env.envSlug; envRot = env.envRot; envIntensity = env.envIntensity
        self.lights = lights.lights; envDim = lights.envDim; self.style = style.style
        bgRGB = ground.bgRGB; flat = ground.flat; floorLin = ground.floorLin; light = false
    }
}

public struct MoodTable: Sendable {
    public let moods: [Mood]
    public let soft: String, trim: String
    /// LIGHT_PRESETS: id → (envDim, the preset's light records).
    public let presets: [String: (envDim: Double, lights: [[String: JSONValue]])]

    public init(moods: [Mood], soft: String, trim: String, presets: [String: (envDim: Double, lights: [[String: JSONValue]])]) {
        self.moods = moods; self.soft = soft; self.trim = trim; self.presets = presets
    }
}

public struct MoodPlan: Sendable {
    public struct Part: Sendable, Equatable {
        public let role: String
        /// nil: a light mood's part, which keeps its material.
        public let mat: String?
        public let color: [Double]?
        public let color2: [Double]?
    }
    public let id: String
    public let seed: UInt32
    public let name: String
    public let parts: [Part]
    public let envSlug: String, envRot: Double, envIntensity: Double, envVisible: Bool, envHeight: Double
    public let lights: [[String: JSONValue]]
    public let style: [String: Double]
    public let bg: [Double]
    public let floor: [Double]?
    public let from: [String: String]?

    /// The plan as the web's JSON.parse(JSON.stringify(plan)) reads, for comparing the two editions.
    public var json: [String: Any] {
        var o: [String: Any] = [
            "id": id, "seed": Int(seed), "name": name,
            "parts": parts.map { p -> [String: Any] in
                ["role": p.role, "mat": p.mat.map { $0 as Any } ?? NSNull(), "color": p.color.map { $0 as Any } ?? NSNull(), "color2": p.color2.map { $0 as Any } ?? NSNull()]
            },
            "env": ["slug": envSlug, "rot": envRot, "intensity": envIntensity, "visible": envVisible, "height": envHeight] as [String: Any],
            "lights": lights.map { JSONValue.object($0).plain },
            "style": style, "bg": bg, "floor": floor.map { $0 as Any } ?? NSNull(),
        ]
        o["from"] = from.map { $0 as Any } ?? NSNull()
        return o
    }
}

public enum Moods {
    public static let roleOrder = ["hero", "accent", "trim", "soft"]
    static let mixOrder = ["palette", "env", "lights", "style", "ground", "hero", "accent", "trim", "soft"]

    /// mulberry32: each draw an exact multiple of 2^-32.
    public struct Rng {
        var a: UInt32
        public init(_ seed: UInt32) { a = seed }
        public mutating func next() -> Double {
            a = a &+ 0x6D2B_79F5
            var t = a
            t = (t ^ (t >> 15)) &* (t | 1)
            t ^= t &+ ((t ^ (t >> 7)) &* (t | 61))
            return Double(t ^ (t >> 14)) / 4_294_967_296
        }
        mutating func pick(_ n: Int) -> Int { Int((next() * Double(n)).rounded(.down)) }
    }

    /// rtMoodRoles: soft or trim by name, else hero / accent / trim by size.
    public static func roles(_ parts: [(name: String, size: Double)], soft: String, trim: String) -> [String] {
        let sr = try? NSRegularExpression(pattern: soft, options: [.caseInsensitive])
        let tr = try? NSRegularExpression(pattern: trim, options: [.caseInsensitive])
        func hit(_ re: NSRegularExpression?, _ s: String) -> Bool { re?.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil }
        var role: [String?] = parts.map { hit(sr, $0.name) ? "soft" : hit(tr, $0.name) ? "trim" : nil }
        var mx = 0.0
        for p in parts where p.size > mx { mx = p.size }
        let key = parts.map { mx > 0 ? ($0.size / mx * 1000).rounded(.toNearestOrAwayFromZero) : 0 }
        var ranked = parts.indices.filter { role[$0] == nil }
        ranked.sort { key[$0] != key[$1] ? key[$0] > key[$1] : $0 < $1 }
        if ranked.isEmpty {
            if !parts.isEmpty { var b = 0; for i in 1 ..< parts.count where key[i] > key[b] { b = i }; role[b] = "hero" }
            return role.map { $0 ?? "trim" }
        }
        let h = ranked.count > 1 && key[ranked[1]] >= key[ranked[0]] * 0.85 ? 2 : 1
        let acc = Int((Double(ranked.count - h) / 2).rounded(.up))
        for (k, i) in ranked.enumerated() { role[i] = k < h ? "hero" : k < h + acc ? "accent" : "trim" }
        return role.map { $0 ?? "trim" }
    }

    static func mix(_ T0: MoodTable, _ r: inout Rng) -> (Mood, [String: String]) {
        let T = MoodTable(moods: T0.moods.filter { !$0.light }, soft: T0.soft, trim: T0.trim, presets: T0.presets)   // the light set has no roles to lend
        let N = T.moods.count
        var src: [String: Int] = [:]
        for k in mixOrder { src[k] = r.pick(N) }
        if mixOrder.allSatisfy({ src[$0] == src["palette"] }) { src["env"] = (src["env"]! + 1) % N }
        let P = T.moods[src["palette"]!]
        var roles: [String: MoodRole] = [:]
        for k in roleOrder {
            let S = T.moods[src[k]!].roles[k] ?? MoodRole(m: [], c: nil)
            let c = P.roles[k]?.c ?? S.c
            roles[k] = MoodRole(m: S.m, c: c.map { $0.map { $0 % P.palette.count } })
        }
        let m = Mood(mixOf: P, roles: roles, env: T.moods[src["env"]!], lights: T.moods[src["lights"]!], style: T.moods[src["style"]!], ground: T.moods[src["ground"]!])
        var from: [String: String] = [:]
        for k in mixOrder { from[k] = T.moods[src[k]!].id }
        return (m, from)
    }

    /// rtMoodPlan.
    public static func plan(_ id: String, seed s: UInt32, parts: [(name: String, size: Double)], _ T: MoodTable) -> MoodPlan? {
        var r = Rng(s)
        let mood: Mood, from: [String: String]?
        if id == "mix" { guard !T.moods.isEmpty else { return nil }; (mood, from) = { let x = mix(T, &r); return (x.0, x.1) }() }
        else { guard let m = T.moods.first(where: { $0.id == id }) else { return nil }; mood = m; from = nil }
        let lin = mood.paletteLin
        let role = roles(parts, soft: T.soft, trim: T.trim)
        let keep = mood.light   // a light mood draws nothing for the parts
        let swap = !keep && r.next() < 0.35 && role.contains("hero") && role.contains("accent")
        var bind: [String: (m: String, c: [Int]?, ci: Int)] = [:], used: [Int] = []
        for k in (keep ? [] : roleOrder) {
            let R = mood.roles[k] ?? MoodRole(m: [""], c: nil)
            let fi = r.pick(R.m.count)
            var ci = -1
            if let c = R.c, !c.isEmpty {
                ci = r.pick(c.count)
                if c.count > 1 && used.contains(c[ci]) { ci = (ci + 1) % c.count }
                used.append(c[ci])
            }
            bind[k] = (R.m[fi], (R.c?.isEmpty ?? true) ? nil : R.c, ci)
        }
        if swap { let t = bind["hero"]; bind["hero"] = bind["accent"]; bind["accent"] = t }
        let out = parts.indices.map { i -> MoodPlan.Part in
            if keep { return MoodPlan.Part(role: role[i], mat: nil, color: nil, color2: nil) }
            let b = bind[role[i]]!
            var color: [Double]?
            if let c = b.c {
                var ci = b.ci
                if c.count > 1 && r.next() < 0.3 { ci = (ci + 1 + r.pick(c.count - 1)) % c.count }
                color = lin[c[ci] % lin.count]
            }
            return MoodPlan.Part(role: role[i], mat: b.m, color: color,
                                 color2: color.map { $0.map { min(1, ($0 * 1.15 * 1e4).rounded(.toNearestOrAwayFromZero) / 1e4) } })
        }
        var preset: (envDim: Double, lights: [[String: JSONValue]])?
        var L: [[String: JSONValue]] = []
        switch mood.lights {
        case .string(let pid)?: preset = T.presets[pid]; L = preset?.lights ?? []
        case .array(let a)?: L = a.compactMap(\.object)
        default: break
        }
        let lights = L.map { l -> [String: JSONValue] in
            var o = l
            if o["on"] == nil { o["on"] = .bool(true) }
            if var b = o["breakup"]?.object { b["seed"] = .number(Double(r.pick(1000))); o["breakup"] = .object(b) }
            return o
        }
        let envDim = mood.envDim ?? preset?.envDim ?? 1
        var style: [String: Double] = ["wb": 6500, "contrast": 1, "saturation": 1, "vignette": 0, "sharpen": 0]
        for (k, v) in mood.style { style[k] = v }
        return MoodPlan(id: id, seed: s, name: mood.name, parts: out,
                        envSlug: mood.envSlug, envRot: mood.envRot, envIntensity: lights.isEmpty ? (mood.envIntensity ?? 1) : envDim,
                        envVisible: mood.flat, envHeight: 0, lights: lights, style: style, bg: mood.bgRGB, floor: mood.floorLin, from: from)
    }
}

public struct MoodLibrary: Decodable, Sendable {
    public let count: Int
    public let table: MoodTable

    enum K: String, CodingKey { case count, rules, moods }
    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: K.self)
        count = try c.decode(Int.self, forKey: .count)
        let rules = try c.decode([String: String].self, forKey: .rules)
        let ms = try c.decode([JSONValue].self, forKey: .moods).map { try Mood($0.object ?? [:]) }
        table = MoodTable(moods: ms, soft: rules["soft"] ?? "^$", trim: rules["trim"] ?? "^$", presets: [:])
    }
}

extension SharedData {
    /// moods.json with LIGHT_PRESETS attached from light_presets.json beside it.
    public static func moods(in dir: URL = directory) throws -> MoodTable {
        let m = try load(MoodLibrary.self, "moods.json", in: dir).table
        var pr: [String: (envDim: Double, lights: [[String: JSONValue]])] = [:]
        for p in try lightPresets(in: dir).presets { pr[p.id] = (p.envDim, p.lights.map(\.fields)) }
        return MoodTable(moods: m.moods, soft: m.soft, trim: m.trim, presets: pr)
    }
}

extension JSONValue {
    /// As JSONSerialization reads the same text.
    public var plain: Any {
        switch self {
        case .null: return NSNull()
        case .bool(let b): return b
        case .number(let n): return n
        case .string(let s): return s
        case .array(let a): return a.map(\.plain)
        case .object(let o): return o.mapValues(\.plain)
        }
    }
}
