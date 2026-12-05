// The material drawer's data, as rendre.html's rtBuildMatDrawer builds it: grouped by kind (RT_MAT_KINDS order),
// then by category in first-appearance order, the RT_XREF cross-reference, color and finish words derived from
// each record, word-boundary AND search, short labels (rtShortLabel) and section headers.
import Foundation

public struct MaterialCatalog: Sendable {
    public struct Section: Sendable {
        /// The kind this section sits under; `firstOfKind` marks where the kind's header goes.
        public let kind: String
        public let firstOfKind: Bool
        public let category: String
        /// The web's header: the category's last two segments uppercased, on one line.
        public let title: String
        /// The category in full with its first xref word (the header's tooltip), or nil when the header already says it all.
        public let fullTitle: String?
        public let items: [Int]
    }

    public let library: MaterialLibrary
    public let aliases: MaterialAliases?
    public let kinds: MaterialKinds?
    /// Per material: its kind (rtMatKindOf), the fallback kind when no table is loaded.
    public let kindOf: [String]
    /// Per material: the search haystack (lowercased) and the drawer label.
    public let haystacks: [String]
    public let labels: [String]

    public init(library: MaterialLibrary, aliases: MaterialAliases?, kinds: MaterialKinds? = nil) {
        self.library = library
        self.aliases = aliases
        self.kinds = kinds
        let mats = library.materials
        let kindOf = mats.map { kinds?.kind(of: $0.fields) ?? "Other" }
        self.kindOf = kindOf
        haystacks = zip(mats, kindOf).map { m, k in
            let nc = m.name + " " + m.cat
            return (nc + " " + k + Self.xref(nc) + " " + Self.colorWords(m.base) + " " + Self.finishWords(m)).lowercased()
        }
        labels = Self.shortLabels(mats)
    }

    /// Sections holding every material whose haystack matches all typed words (rtMatTermHit per word).
    /// With a query, a name that IS the query ranks first, then one that starts with it, then one with a word that does, then one
    /// that contains it, then the rest (matched by category, color words, xref): 0...4 (rtMatNameScore).
    public static func nameScore(_ name: String, _ terms: [String]) -> Int {
        let n = name.lowercased(), q = terms.joined(separator: " ")
        if n == q { return 0 }
        if n.hasPrefix(q) { return 1 }
        let words = n.split(whereSeparator: { !($0.isASCII && ($0.isLetter || $0.isNumber)) }).map(String.init)
        if terms.allSatisfy({ t in words.contains { $0.hasPrefix(t) } }) { return 2 }
        if terms.allSatisfy({ n.contains($0) }) { return 3 }
        return 4
    }

    public func sections(filter: String, ranked: Bool = true) -> [Section] {
        let terms = filter.trimmingCharacters(in: .whitespaces).lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        let res = terms.map { try? NSRegularExpression(pattern: "\\b" + NSRegularExpression.escapedPattern(for: $0)) }
        let kindOrder = kinds?.order ?? ["Other"]
        var order: [String: [String]] = [:], by: [String: [Int]] = [:]
        for (i, m) in library.materials.enumerated() {
            if !terms.isEmpty {
                let h = haystacks[i], r = NSRange(h.startIndex..., in: h)
                guard res.allSatisfy({ $0?.firstMatch(in: h, range: r) != nil }) else { continue }
            }
            let k = kindOf[i], c = m.cat.isEmpty ? "Other" : m.cat, key = k + "\u{0}" + c
            if by[key] == nil { by[key] = []; order[k, default: []].append(c) }
            by[key]!.append(i)
        }
        // items are ranked inside a category and the categories by their best item, ties in library order
        var best: [String: Int] = [:]
        if ranked && !terms.isEmpty {
            for (key, items) in by {
                let sc = items.map { Self.nameScore(library.materials[$0].name, terms) }
                by[key] = items.enumerated().sorted { sc[$0.offset] != sc[$1.offset] ? sc[$0.offset] < sc[$1.offset] : $0.offset < $1.offset }.map(\.element)
                best[key] = sc.min() ?? 9
            }
            for (k, cats) in order {
                order[k] = cats.enumerated().sorted {
                    let a = best[k + "\u{0}" + $0.element] ?? 9, b = best[k + "\u{0}" + $1.element] ?? 9
                    return a != b ? a < b : $0.offset < $1.offset
                }.map(\.element)
            }
        }
        return kindOrder.flatMap { k in
            (order[k] ?? []).enumerated().map { j, c in
                Section(kind: k, firstOfKind: j == 0, category: c, title: Self.header(c), fullTitle: Self.fullHeader(c), items: by[k + "\u{0}" + c]!)
            }
        }
    }

    public func index(named name: String) -> Int? { library.index(named: name, aliases: aliases) }

    static func header(_ c: String) -> String {
        c.uppercased().components(separatedBy: " · ").suffix(2).joined(separator: " · ")
    }

    static func fullHeader(_ c: String) -> String? {
        let xr = xref(c).trimmingCharacters(in: .whitespaces).split(separator: " ").first.map(String.init)
        let full = c + (xr.map { " · " + $0 } ?? "")
        return full.uppercased() == header(c) ? nil : full
    }

    // MARK: RT_XREF

    nonisolated(unsafe) static let xrefTable: [(NSRegularExpression, String)] = {
        let t: [(String, Bool, String)] = [   // pattern, case-insensitive, words
            ("marmo", true, "marble"),
            ("^Print,", false, "3d print printed printing fdm fff fused deposition modeling sla resin additive layers"),
            ("lucida(?!.*window)", true, "glass gem crystal"),
            ("lucida", true, "glass"),
            ("aurum", true, "gold"),
            ("argentan", true, "nickel silver"),
            ("argent", true, "silver"),
            ("latten", true, "brass"),
            ("heartwood|parquet", true, "wood"),
            ("lithic", true, "stone marble granite"),
            ("solution", true, "liquid"),
            ("resin", true, "plastic"),
            ("carbon lattice", true, "carbon fiber"),
            ("conduit", true, "pipes"),
            ("disruptive|dazzle", true, "camouflage camo"),
            ("sateen", true, "satin silk lustrous lining dress"),
            ("twill", true, "denim jean chino workwear jacket"),
            ("hopsack", true, "basket tweed jacket coarse upholstery"),
            ("oxford", true, "shirt shirting button-down cotton"),
            ("grosgrain", true, "ribbon trim binding millinery"),
            ("faille", true, "rib upholstery curtain drape"),
            ("corduroy", true, "cord wale trouser jacket"),
            ("slub linen", true, "linen flax rustic hand-loom natural"),
            ("shantung", true, "silk shantung dupioni viscose lustrous"),
            ("galvanized", true, "zinc steel outdoor industrial ductwork"),
            ("austenitic", true, "stainless steel inox surgical food"),
            ("wrought iron", true, "forged blacksmith gate railing"),
            ("niobium", true, "anodized blue refractory"),
            ("titan", true, "titanium aerospace medical implant"),
            ("bell-bronze", true, "bronze cast statue bearing"),
            ("tempered", true, "anodized aluminium aluminum heat color colour bicycle"),
            ("bolt|plush|welt|twill|yarn|dreamwave|fabric", true, "fabric cloth velvet"),
            ("austenitic|tempered", true, "steel stainless"),
            ("titan(?!ium)", true, "titanium"),
            ("periclase", true, "ceramic"),
            ("lacquer", true, "paint automotive"),
            ("halation", true, "glow emissive neon"),
            ("vulcanate", true, "rubber"),
            ("coated fabric", true, "leatherette vinyl polyurethane pu faux upholstery"),
            ("\\bmedia\\b", true, "volume volumetric smoke fog haze mist cloud participating subsurface"),
        ]
        return t.map { (try! NSRegularExpression(pattern: $0.0, options: $0.1 ? [.caseInsensitive] : []), $0.2) }
    }()

    /// rtXref: " word…" for every table row whose pattern matches.
    public static func xref(_ s: String) -> String {
        let r = NSRange(s.startIndex..., in: s)
        var out = ""
        for (re, words) in xrefTable where re.firstMatch(in: s, range: r) != nil { out += " " + words }
        return out
    }

    // MARK: derived words

    /// rtMatColorWords.
    public static func colorWords(_ base: [Double]) -> String {
        guard base.count >= 3 else { return "" }
        func g(_ v: Double) -> Double { let v = max(0, min(1, v)); return v <= 0.0031308 ? v * 12.92 : 1.055 * pow(v, 1 / 2.4) - 0.055 }
        let r = g(base[0]), gg = g(base[1]), b = g(base[2])
        let mx = max(r, gg, b), mn = min(r, gg, b), d = mx - mn, l = (mx + mn) / 2
        let sat = d == 0 ? 0 : d / (1 - abs(2 * l - 1))
        if sat < 0.10 {
            if l < 0.10 { return "black dark" }
            if l > 0.90 { return "white light ivory cream" }
            return l < 0.35 ? "gray gray dark charcoal" : (l > 0.65 ? "gray gray light silver" : "gray gray")
        }
        var h: Double
        if mx == r { h = 60 * ((gg - b) / d).truncatingRemainder(dividingBy: 6) }
        else if mx == gg { h = 60 * ((b - r) / d + 2) }
        else { h = 60 * ((r - gg) / d + 4) }
        if h < 0 { h += 360 }
        var w: [String] = []
        if h < 15 || h >= 345 { w.append("red"); if l < 0.32 { w.append("maroon") } }
        else if h < 40 {
            if l < 0.42 { w.append("brown"); if sat > 0.40 { w.append("rust") } }
            else { w.append("orange"); if sat < 0.35 { w.append("beige tan khaki") } }
        }
        else if h < 65 { w.append("yellow"); if sat < 0.35 && l > 0.55 { w.append("beige tan khaki") } }
        else if h < 170 { w.append("green"); if h < 95 && l < 0.50 { w.append("olive") } }
        else if h < 195 { w.append("teal cyan turquoise aqua") }
        else if h < 255 { w.append("blue"); if l < 0.30 { w.append("navy") } }
        else if h < 290 { w.append("purple violet"); if l > 0.65 { w.append("lavender lilac") }; if sat < 0.35 { w.append("mauve") } }
        else { w.append("pink magenta"); if sat < 0.35 { w.append("mauve") } }
        if l < 0.28 { w.append("dark") } else if l > 0.75 { w.append("light") }
        return w.joined(separator: " ")
    }

    /// rtMatFinishWords.
    public static func finishWords(_ m: Material) -> String {
        let f = m.fields
        func num(_ k: String) -> Double { f[k]?.double ?? 0 }
        func truthy(_ k: String) -> Bool {
            switch f[k] { case nil, .null?: return false; case .bool(let b)?: return b; case .number(let n)?: return n != 0; default: return true }
        }
        var w: [String] = []
        let r = f["rough"]?.double ?? 0.5
        if r <= 0.08 { w.append("mirror polished glossy shiny reflective") }
        else if r <= 0.25 { w.append("glossy polished shiny") }
        else if r <= 0.55 { w.append("satin semi-gloss") }
        else { w.append("matte flat") }
        if num("metallic") > 0.5 { w.append("metallic metal") }
        if num("trans") > 0.3 { w.append("glass transparent translucent clear") }
        if num("coat") > 0.3 { w.append("clearcoat lacquered") }
        if num("sheen") > 0.3 { w.append("sheen fabric") }
        if truthy("woven") {
            w.append("woven weave cloth fabric textile")
            switch f["woven"]?["structure"]?.string ?? "plain" {
            case "plain": w.append("plain weave poplin canvas calico")
            case "twill": w.append("twill diagonal wale denim gabardine chino")
            case "satin": w.append("satin sateen lustrous floats silky")
            case "basket": w.append("basket hopsack oxford panama open")
            case "rib": w.append("rib ribbed corded cord grosgrain faille wale corduroy")
            default: break
            }
        }
        if truthy("grain") { w.append("wood grain timber lumber") }
        if truthy("marble") { w.append("marble stone veined") }
        if truthy("grid") { w.append("mesh grid lattice perforated screen") }
        if truthy("mottle") { w.append("camouflage camo mottled dappled") }
        if truthy("print") {
            w.append("print printed printing 3d-printed additive prototype layers layered")
            if f["print"]?["process"]?.string == "sla" { w.append("sla resin stereolithography msla dlp cured") }
            else { w.append("fdm fff fused deposition modeling filament extruded pla petg abs") }
        }
        if truthy("medium") { w.append("volume volumetric smoke fog haze participating medium translucent interior") }
        return w.joined(separator: " ")
    }

    // MARK: labels

    static func strip(_ m: Material) -> String {
        var n = m.name
        let head = m.cat.components(separatedBy: " · ")[0].trimmingCharacters(in: .whitespaces)
        if !head.isEmpty, n.hasPrefix(head + ", ") { n = String(n.dropFirst(head.count + 2)) }
        return n.trimmingCharacters(in: .whitespaces)
    }
    static func candidate(_ m: Material) -> String {
        let full = strip(m)
        let w = full.split(whereSeparator: \.isWhitespace)
        return w.count > 2 ? w.suffix(2).joined(separator: " ") : full
    }

    /// rtShortLabel over the whole library.
    static func shortLabels(_ mats: [Material]) -> [String] {
        let cands = mats.map(candidate), fulls = mats.map(strip)
        var nameCount: [String: Int] = [:]
        for m in mats { nameCount[m.name, default: 0] += 1 }
        var byCatCand: [String: [Int]] = [:]
        for (i, m) in mats.enumerated() { byCatCand[m.cat + "\u{0}" + cands[i], default: []].append(i) }
        return mats.indices.map { i in
            let m = mats[i]
            if cands[i] == fulls[i] { return (nameCount[m.name] ?? 0) > 1 ? fulls[i] + " · " + m.cat : fulls[i] }
            let collides = (byCatCand[m.cat + "\u{0}" + cands[i]] ?? []).contains { $0 != i && mats[$0].name != m.name }
            return collides ? fulls[i] : cands[i]
        }
    }
}
