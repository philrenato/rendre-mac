// Material kinds: the web's RT_MAT_KINDS (shared/kinds.json) and its rtMatKindOf / rtKindRowShown. A kind is a
// view over a record: it picks the editor rows and seeds starting values when chosen; the fields are unchanged.
import Foundation

public struct MaterialKinds: Codable, Sendable {
    /// The drawer's top level and the editor's Kind menu, in order.
    public let order: [String]
    /// [prefix, kind, field?]: the prefix is a whole leading run of " · " segments of the category; the field, when
    /// given, must be set. First match wins.
    public let cats: [[String]]
    /// [field, kind]: the same test over a record no category rule names.
    public let fields: [[String]]
    public let fallback: String
    /// The editor rows a kind shows; "*" shows every row.
    public let rows: [String: [String]]
    /// [row, field, threshold]: the row shows under any kind while record[field] > threshold.
    public let active: [[JSONValue]]
    /// The values written when a kind is chosen.
    public let seed: [String: [String: Double]]
    /// The web's rtMatKindOf over each library row, in materials.json order.
    public let byMaterial: [String]?

    /// The record key holding a kind chosen in the editor, written only when it differs from the derived kind.
    public static let chosenKey = "matKind"

    /// _rtKindHas: an object or array, or a number of 0.5 or more.
    static func has(_ v: JSONValue?) -> Bool {
        switch v { case .object?, .array?: return true; case .number(let n)?: return n >= 0.5; default: return false }
    }
    /// _rtKindOver: an object or array, or a number above t.
    static func over(_ v: JSONValue?, _ t: Double) -> Bool {
        switch v { case .object?, .array?: return true; case .number(let n)?: return n > t; default: return false }
    }

    /// rtMatKindOf: the chosen kind when the record carries a valid one, else its category's, else its fields'.
    public func kind(of f: [String: JSONValue]) -> String {
        if let k = f[Self.chosenKey]?.string, order.contains(k) { return k }
        return derivedKind(of: f)
    }

    /// The kind the record would be given with no choice made.
    public func derivedKind(of f: [String: JSONValue]) -> String {
        let c = f["cat"]?.string ?? ""
        if !c.isEmpty {
            for r in cats where r.count >= 2 {
                let p = r[0]
                guard c == p || c.hasPrefix(p + " · ") else { continue }
                if r.count < 3 || Self.has(f[r[2]]) { return r[1] }
            }
        }
        for r in fields where r.count >= 2 && Self.has(f[r[0]]) { return r[1] }
        return fallback
    }

    /// rtKindRowShown: the kind's own rows, and every row whose value is in use.
    public func rowShown(_ kind: String, _ f: [String: JSONValue], _ row: String) -> Bool {
        let rs = rows[kind] ?? ["*"]
        if rs.contains("*") || rs.contains(row) { return true }
        return active.contains { a in
            a.count >= 3 && a[0].string == row && Self.over(a[1].string.flatMap { f[$0] }, a[2].double ?? 0)
        }
    }
}

extension SharedData {
    public static func kinds(in dir: URL = directory) throws -> MaterialKinds { try load(MaterialKinds.self, "kinds.json", in: dir) }
}
