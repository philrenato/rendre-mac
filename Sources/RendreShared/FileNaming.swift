import Foundation

/// shared/wordbank.json, extracted from the web edition.
public struct WordBank: Codable, Sendable {
    public let adjectives: [String]
    public let nouns: [String]
    public init(adjectives: [String], nouns: [String]) { self.adjectives = adjectives; self.nouns = nouns }
}

extension SharedData {
    public static func wordBank(in dir: URL = directory) throws -> WordBank { try load(WordBank.self, "wordbank.json", in: dir) }
}

/// The web's one naming scheme for every file Rendre writes (rtCoherentBase):
/// `{imported-name-}{adjective_noun}-{YYYYMMDD}.{ext}`, the imported name sanitized and stripped of
/// its mesh extension, a fresh word per call.
public enum FileNaming {
    /// rtSanitizeName: lowercase, runs of anything outside [a-z0-9] become one `_`, trimmed of `_`, 40 chars.
    public static func sanitize(_ s: String) -> String {
        var out = "", gap = false
        for c in s.lowercased().unicodeScalars {
            if (c >= "a" && c <= "z") || (c >= "0" && c <= "9") {
                if gap && !out.isEmpty { out.append("_") }
                gap = false
                out.unicodeScalars.append(c)
            } else { gap = true }
        }
        return String(out.prefix(40))
    }

    /// The web's rt._importedName: the file name with an .obj/.stl/.glb/.gltf/.3dm extension removed.
    public static func importedName(fromFile name: String) -> String {
        let ext = (name as NSString).pathExtension.lowercased()
        return ["obj", "stl", "glb", "gltf", "3dm"].contains(ext) ? (name as NSString).deletingPathExtension : name
    }

    public static func dateStamp(_ d: Date = Date()) -> String {
        let c = Calendar(identifier: .gregorian).dateComponents(in: .current, from: d)
        return String(format: "%04d%02d%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    public static func word(_ bank: WordBank) -> String {
        (bank.adjectives.randomElement() ?? "drifting") + "_" + (bank.nouns.randomElement() ?? "nebula")
    }

    /// `tag` (a Look's name), sanitized, goes between the imported name and the word.
    public static func base(importedName: String?, tag: String? = nil, bank: WordBank, date: Date = Date()) -> String {
        var parts: [String] = []
        if let n = importedName, !n.isEmpty { parts.append(sanitize(n)) }
        if let t = tag.map(sanitize), !t.isEmpty { parts.append(t) }
        return (parts + [word(bank), dateStamp(date)]).joined(separator: "-")
    }

    public static func name(importedName: String?, ext: String, bank: WordBank, date: Date = Date()) -> String {
        base(importedName: importedName, bank: bank, date: date) + "." + ext
    }
}
