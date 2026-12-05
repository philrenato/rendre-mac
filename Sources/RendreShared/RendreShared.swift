// RendreShared: the data both editions read — shared/*.json, extracted from the web edition.
// Every record keeps the keys it does not model in `extra`, and writes them back on encode.
import Foundation

// MARK: - JSON value

public enum JSONValue: Codable, Sendable, Equatable {
    case null, bool(Bool), number(Double), string(String), array([JSONValue]), object([String: JSONValue])

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let n = try? c.decode(Double.self) { self = .number(n) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([JSONValue].self) { self = .array(a) }
        else { self = .object(try c.decode([String: JSONValue].self)) }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let b): try c.encode(b)
        case .number(let n): try c.encode(n)
        case .string(let s): try c.encode(s)
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        }
    }

    public var double: Double? { if case .number(let n) = self { return n }; return nil }
    public var string: String? { if case .string(let s) = self { return s }; return nil }
    public var array: [JSONValue]? { if case .array(let a) = self { return a }; return nil }
    public var object: [String: JSONValue]? { if case .object(let o) = self { return o }; return nil }
    public var doubles: [Double]? { array?.compactMap(\.double) }
    public subscript(key: String) -> JSONValue? { object?[key] }
}

struct AnyKey: CodingKey {
    var stringValue: String
    var intValue: Int? { nil }
    init(_ s: String) { stringValue = s }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
}

/// A record decoded as an object: typed fields read from `fields`, the rest kept verbatim.
public protocol OpenRecord: Codable, Sendable {
    static var modeled: Set<String> { get }
    var fields: [String: JSONValue] { get }
    init(fields: [String: JSONValue]) throws
}

extension OpenRecord {
    public init(from decoder: Decoder) throws {
        try self.init(fields: try [String: JSONValue](from: decoder))
    }
    public func encode(to encoder: Encoder) throws { try fields.encode(to: encoder) }
    /// Keys this type does not model, as read.
    public var extra: [String: JSONValue] { fields.filter { !Self.modeled.contains($0.key) } }
}

public struct SharedDataError: Error, CustomStringConvertible {
    public let description: String
    init(_ d: String) { description = d }
}

func req<T>(_ f: [String: JSONValue], _ k: String, _ get: (JSONValue) -> T?) throws -> T {
    guard let v = f[k], let t = get(v) else { throw SharedDataError("missing or mistyped '\(k)'") }
    return t
}

// MARK: - Materials

public struct Material: OpenRecord {
    public static let modeled: Set<String> = ["name", "cat", "group", "base", "metallic", "rough", "ior", "trans",
        "alpha", "coat", "coatRough", "sheen", "emis", "emisStr", "aniso", "sss", "bump"]
    public let fields: [String: JSONValue]
    public let name: String
    public let cat: String
    /// The web declaration this entry came from (RENDRE_MATLIB, RT_EXTRA_MATS, ...).
    public let group: String
    public let base: [Double]
    public init(fields: [String: JSONValue]) throws {
        self.fields = fields
        name = try req(fields, "name", \.string)
        cat = try req(fields, "cat", \.string)
        group = fields["group"]?.string ?? ""
        base = try req(fields, "base", \.doubles)
    }
    public func number(_ k: String, default d: Double = 0) -> Double { fields[k]?.double ?? d }
    public var metallic: Double { number("metallic") }
    public var rough: Double { number("rough", default: 0.5) }
    public var ior: Double { number("ior", default: 1.5) }
    public var trans: Double { number("trans") }
    public var alpha: Double { number("alpha", default: 1) }
    public var coat: Double { number("coat") }
    public var coatRough: Double { number("coatRough") }
    public var sheen: Double { number("sheen") }
    public var emis: [Double] { fields["emis"]?.doubles ?? [0, 0, 0] }
    public var emisStr: Double { number("emisStr") }
}

public struct MaterialLibrary: Codable, Sendable {
    public let count: Int
    public let groups: [String: Int]
    public let fields: [String]
    public let materials: [Material]
    /// The fallback shelf the web uses when RENDRE_MATLIB is absent; not part of `materials`.
    public let starter: [Material]
    public let source: JSONValue?
    /// RT_MAT_ALIASES (old name -> current name), attached by SharedData.materials from aliases.json beside it.
    public var renamed: [String: String] = [:]
    enum CodingKeys: String, CodingKey { case count, groups, fields, materials, starter, source }
}

public struct MaterialAliases: Codable, Sendable {
    public let count: Int
    /// Old name -> current name.
    public let aliases: [String: String]
    public let source: JSONValue?
}

// MARK: - Environments

public struct Environment: OpenRecord {
    public static let modeled: Set<String> = ["slug", "name", "rot", "intensity", "file", "thumb", "recipe"]
    public let fields: [String: JSONValue]
    public let slug: String
    public let name: String
    public var rot: Double { fields["rot"]?.double ?? 0 }
    public var intensity: Double { fields["intensity"]?.double ?? 1 }
    /// Path relative to the web edition root (env/<slug>.hdr); nil for built-in entries.
    public var file: String? { fields["file"]?.string }
    public var thumb: String? { fields["thumb"]?.string }
    /// The parametric studio: ambient bed plus strobes; nil for photographic-only entries.
    public let recipe: StudioRecipe?
    public init(fields: [String: JSONValue]) throws {
        self.fields = fields
        slug = try req(fields, "slug", \.string)
        name = try req(fields, "name", \.string)
        recipe = try fields["recipe"].map { try StudioRecipe(json: $0) }
    }
}

public struct StudioRecipe: Sendable {
    public let ambientKind: String
    public let ambientLevel: Double
    public let strobes: [Strobe]
    public let json: JSONValue
    init(json: JSONValue) throws {
        self.json = json
        guard let o = json.object, let amb = o["ambient"]?.object, let s = o["strobes"]?.array
        else { throw SharedDataError("recipe needs ambient + strobes") }
        ambientKind = try req(amb, "kind", \.string)
        ambientLevel = try req(amb, "lvl", \.double)
        strobes = try s.map { try Strobe(fields: $0.object ?? [:]) }
    }
}

public struct Strobe: OpenRecord {
    public static let modeled: Set<String> = ["kind", "azimuth", "elevation", "sizeU", "sizeV", "intensity", "color",
        "edgeSoftness", "falloff", "name"]
    public let fields: [String: JSONValue]
    /// softbox · disc · ring · wash
    public let kind: String
    public let azimuth: Double, elevation: Double, sizeU: Double, sizeV: Double, intensity: Double
    public let color: [Double]
    public var edgeSoftness: Double { fields["edgeSoftness"]?.double ?? 0.18 }
    public var falloff: Double { fields["falloff"]?.double ?? 1 }
    public var name: String? { fields["name"]?.string }
    public init(fields: [String: JSONValue]) throws {
        self.fields = fields
        kind = try req(fields, "kind", \.string)
        azimuth = try req(fields, "azimuth", \.double)
        elevation = try req(fields, "elevation", \.double)
        sizeU = try req(fields, "sizeU", \.double)
        sizeV = try req(fields, "sizeV", \.double)
        intensity = try req(fields, "intensity", \.double)
        color = try req(fields, "color", \.doubles)
    }
}

public struct EnvironmentLibrary: Codable, Sendable {
    public let count: Int
    public let recipeCount: Int
    public let environments: [Environment]
    public let recipes: [String: JSONValue]
    public let provenance: JSONValue?
    public let source: JSONValue?
}

// MARK: - Light rig presets

public struct LightPreset: OpenRecord {
    public static let modeled: Set<String> = ["id", "name", "envDim", "lights"]
    public let fields: [String: JSONValue]
    public let id: String
    public let name: String
    /// Environment intensity the preset sets on apply.
    public let envDim: Double
    public let lights: [RigLight]
    public init(fields: [String: JSONValue]) throws {
        self.fields = fields
        id = try req(fields, "id", \.string)
        name = try req(fields, "name", \.string)
        envDim = try req(fields, "envDim", \.double)
        lights = try req(fields, "lights", \.array).map { try RigLight(fields: $0.object ?? [:]) }
    }
}

public struct RigLight: OpenRecord {
    public static let modeled: Set<String> = ["az", "el", "dist", "radius", "color", "intensity"]
    public let fields: [String: JSONValue]
    /// Degrees around / above the scene bounds' center; dist in bounds radii.
    public let az: Double, el: Double, dist: Double, radius: Double, intensity: Double
    public let color: [Double]
    public init(fields: [String: JSONValue]) throws {
        self.fields = fields
        az = try req(fields, "az", \.double); el = try req(fields, "el", \.double)
        dist = try req(fields, "dist", \.double); radius = try req(fields, "radius", \.double)
        intensity = try req(fields, "intensity", \.double); color = try req(fields, "color", \.doubles)
    }
}

public struct LightPresetLibrary: Codable, Sendable {
    public let count: Int
    public let presets: [LightPreset]
    public let shotPresets: JSONValue?
    public let stillPresets: JSONValue?
    public let source: JSONValue?
}

// MARK: - Help

public struct HelpItem: OpenRecord {
    public static let modeled: Set<String> = ["kind", "text", "html", "pointsTo", "class"]
    public let fields: [String: JSONValue]
    /// li or p
    public let kind: String
    public let text: String
    public let html: String
    /// Element id of the control the item describes (the web's data-points-to).
    public var pointsTo: String? { fields["pointsTo"]?.string }
    public init(fields: [String: JSONValue]) throws {
        self.fields = fields
        kind = try req(fields, "kind", \.string)
        text = try req(fields, "text", \.string)
        html = try req(fields, "html", \.string)
    }
}

public struct HelpSection: Codable, Sendable {
    public let title: String
    public let items: [HelpItem]
}

public struct HelpLegal: Codable, Sendable {
    public let title: String
    public let text: String
}

public struct HelpSearchAlias: Codable, Sendable {
    public let typed: [String]
    public let text: String
}

public struct HelpBook: Codable, Sendable {
    public let sectionCount: Int
    public let itemCount: Int
    public let sections: [HelpSection]
    public let legal: [HelpLegal]
    public let searchAliases: [HelpSearchAlias]
    public let source: JSONValue?
}

// MARK: - Loading

public enum SharedData {
    /// shared/ at the repo root: $RENDRE_SHARED_DIR when set, else found from this source file's location.
    public static var directory: URL {
        if let d = ProcessInfo.processInfo.environment["RENDRE_SHARED_DIR"], !d.isEmpty {
            return URL(fileURLWithPath: d, isDirectory: true)
        }
        return URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("shared", isDirectory: true)
    }

    public static func load<T: Decodable>(_ type: T.Type, _ file: String, in dir: URL = directory) throws -> T {
        let url = dir.appendingPathComponent(file)
        do { return try JSONDecoder().decode(T.self, from: try Data(contentsOf: url)) }
        catch { throw SharedDataError("\(file): \(error)") }
    }

    public static func materials(in dir: URL = directory) throws -> MaterialLibrary {
        var lib = try load(MaterialLibrary.self, "materials.json", in: dir)
        lib.renamed = (try? aliases(in: dir))?.aliases ?? [:]
        return lib
    }
    public static func aliases(in dir: URL = directory) throws -> MaterialAliases { try load(MaterialAliases.self, "aliases.json", in: dir) }
    public static func environments(in dir: URL = directory) throws -> EnvironmentLibrary { try load(EnvironmentLibrary.self, "environments.json", in: dir) }
    public static func lightPresets(in dir: URL = directory) throws -> LightPresetLibrary { try load(LightPresetLibrary.self, "light_presets.json", in: dir) }
    public static func help(in dir: URL = directory) throws -> HelpBook { try load(HelpBook.self, "help.json", in: dir) }
    /// The counts of the last extraction.
    public static func counts(in dir: URL = directory) throws -> [String: Int] { try load([String: Int].self, "counts.json", in: dir) }
}

extension MaterialLibrary {
    /// Index of a material by name: exact, then one alias hop, then case-insensitive (the web's rtMatIndexByName).
    public func index(named name: String, aliases: MaterialAliases?) -> Int? {
        if name.isEmpty { return nil }
        if let i = materials.firstIndex(where: { $0.name == name }) { return i }
        if let to = aliases?.aliases[name], let i = materials.firstIndex(where: { $0.name == to }) { return i }
        let lc = name.lowercased()
        return materials.firstIndex(where: { $0.name.lowercased() == lc })
    }
}
