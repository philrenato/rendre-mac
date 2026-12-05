// Order-preserving JSON tree. Numbers keep their source literal so an unchanged value
// is written back byte-for-byte; new numbers print as the shortest round-trip double.
import Foundation

public enum JSON: Sendable, Equatable {
    case null
    case bool(Bool)
    case number(Double, literal: String?)
    case string(String)
    case array([JSON])
    case object(JSONObject)

    public static func num(_ d: Double) -> JSON { .number(d, literal: nil) }

    public var string: String? { if case .string(let s) = self { return s }; return nil }
    public var double: Double? { if case .number(let d, _) = self { return d }; return nil }
    public var bool: Bool? { if case .bool(let b) = self { return b }; return nil }
    public var array: [JSON]? { if case .array(let a) = self { return a }; return nil }
    public var object: JSONObject? { if case .object(let o) = self { return o }; return nil }
    public var isNull: Bool { if case .null = self { return true }; return false }
    public var doubles: [Double]? { array?.compactMap { $0.double } }
    /// A number toward zero, clamped into `r` (a file's 1e300 cannot trap `Int(_:)`).
    public func int(in r: ClosedRange<Int>) -> Int? { double.flatMap { Int(clamping: $0, in: r) } }

    /// Semantic equality: object key order ignored, numbers compared by value.
    public static func == (a: JSON, b: JSON) -> Bool {
        switch (a, b) {
        case (.null, .null): return true
        case (.bool(let x), .bool(let y)): return x == y
        case (.number(let x, _), .number(let y, _)): return x == y || (x.isNaN && y.isNaN)
        case (.string(let x), .string(let y)): return x == y
        case (.array(let x), .array(let y)): return x == y
        case (.object(let x), .object(let y)): return x == y
        default: return false
        }
    }
}

extension Int {
    /// `d` toward zero, clamped into `r`; nil for NaN.
    public init?(clamping d: Double, in r: ClosedRange<Int>) {
        guard !d.isNaN else { return nil }
        self = d <= Double(r.lowerBound) ? r.lowerBound : d >= Double(r.upperBound) ? r.upperBound : Int(d)
    }
}

public struct JSONObject: Sendable, Equatable {
    public private(set) var keys: [String] = []
    private var values: [String: JSON] = [:]

    public init() {}

    public subscript(key: String) -> JSON? {
        get { values[key] }
        set {
            if let v = newValue {
                if values.updateValue(v, forKey: key) == nil { keys.append(key) }
            } else if values.removeValue(forKey: key) != nil {
                keys.removeAll { $0 == key }
            }
        }
    }

    public var count: Int { keys.count }
    public var entries: [(String, JSON)] { keys.map { ($0, values[$0]!) } }

    public static func == (a: JSONObject, b: JSONObject) -> Bool { a.values == b.values }
}

// MARK: parse

public struct JSONParseError: Error, CustomStringConvertible {
    public let offset: Int
    public let message: String
    public var description: String { "JSON parse error at byte \(offset): \(message)" }
}

public enum JSONCodec {
    public static func parse(_ data: Data) throws -> JSON {
        try data.withUnsafeBytes { raw -> JSON in
            var p = Parser(buf: raw.bindMemory(to: UInt8.self))
            p.skipWS()
            let v = try p.value()
            p.skipWS()
            if p.i != p.buf.count { throw p.err("trailing data") }
            return v
        }
    }

    public static func serialize(_ v: JSON) -> Data {
        var w = Writer()
        w.out.reserveCapacity(1 << 16)
        w.write(v)
        return Data(w.out)
    }
}

private struct Parser {
    let buf: UnsafeBufferPointer<UInt8>
    var i = 0
    /// Nesting so far; a file nested deeper than maxDepth throws instead of exhausting the stack.
    var depth = 0
    static let maxDepth = 512

    func err(_ m: String) -> JSONParseError { JSONParseError(offset: i, message: m) }

    mutating func skipWS() {
        while i < buf.count {
            let c = buf[i]
            if c == 0x20 || c == 0x0A || c == 0x0D || c == 0x09 { i += 1 } else { break }
        }
    }

    mutating func value() throws -> JSON {
        guard i < buf.count else { throw err("unexpected end") }
        switch buf[i] {
        case UInt8(ascii: "{"), UInt8(ascii: "["):
            depth += 1; defer { depth -= 1 }
            guard depth <= Self.maxDepth else { throw err("nested deeper than \(Self.maxDepth)") }
            return buf[i] == UInt8(ascii: "{") ? .object(try object()) : .array(try array())
        case UInt8(ascii: "\""): return .string(try string())
        case UInt8(ascii: "t"): try lit("true"); return .bool(true)
        case UInt8(ascii: "f"): try lit("false"); return .bool(false)
        case UInt8(ascii: "n"): try lit("null"); return .null
        default: return try number()
        }
    }

    mutating func lit(_ s: StaticString) throws {
        let n = s.utf8CodeUnitCount
        guard i + n <= buf.count else { throw err("bad literal") }
        let p = s.utf8Start
        for k in 0..<n where buf[i + k] != p[k] { throw err("bad literal") }
        i += n
    }

    mutating func object() throws -> JSONObject {
        i += 1
        var o = JSONObject()
        skipWS()
        if i < buf.count, buf[i] == UInt8(ascii: "}") { i += 1; return o }
        while true {
            skipWS()
            guard i < buf.count, buf[i] == UInt8(ascii: "\"") else { throw err("expected key") }
            let k = try string()
            skipWS()
            guard i < buf.count, buf[i] == UInt8(ascii: ":") else { throw err("expected :") }
            i += 1
            skipWS()
            o[k] = try value()
            skipWS()
            guard i < buf.count else { throw err("unterminated object") }
            if buf[i] == UInt8(ascii: ",") { i += 1; continue }
            if buf[i] == UInt8(ascii: "}") { i += 1; return o }
            throw err("expected , or }")
        }
    }

    mutating func array() throws -> [JSON] {
        i += 1
        var a: [JSON] = []
        skipWS()
        if i < buf.count, buf[i] == UInt8(ascii: "]") { i += 1; return a }
        while true {
            skipWS()
            a.append(try value())
            skipWS()
            guard i < buf.count else { throw err("unterminated array") }
            if buf[i] == UInt8(ascii: ",") { i += 1; continue }
            if buf[i] == UInt8(ascii: "]") { i += 1; return a }
            throw err("expected , or ]")
        }
    }

    mutating func string() throws -> String {
        i += 1
        let start = i
        // Fast path: no escapes (base64 geometry strings are tens of MB).
        while i < buf.count {
            let c = buf[i]
            if c == UInt8(ascii: "\"") {
                let s = String(decoding: UnsafeBufferPointer(rebasing: buf[start..<i]), as: UTF8.self)
                i += 1
                return s
            }
            if c == UInt8(ascii: "\\") { break }
            i += 1
        }
        var bytes = [UInt8](UnsafeBufferPointer(rebasing: buf[start..<i]))
        while i < buf.count {
            let c = buf[i]
            if c == UInt8(ascii: "\"") { i += 1; return String(decoding: bytes, as: UTF8.self) }
            if c != UInt8(ascii: "\\") { bytes.append(c); i += 1; continue }
            i += 1
            guard i < buf.count else { break }
            let e = buf[i]; i += 1
            switch e {
            case UInt8(ascii: "\""): bytes.append(0x22)
            case UInt8(ascii: "\\"): bytes.append(0x5C)
            case UInt8(ascii: "/"): bytes.append(0x2F)
            case UInt8(ascii: "b"): bytes.append(0x08)
            case UInt8(ascii: "f"): bytes.append(0x0C)
            case UInt8(ascii: "n"): bytes.append(0x0A)
            case UInt8(ascii: "r"): bytes.append(0x0D)
            case UInt8(ascii: "t"): bytes.append(0x09)
            case UInt8(ascii: "u"):
                var cp = try hex4()
                if (0xD800..<0xDC00).contains(cp), i + 1 < buf.count,
                   buf[i] == UInt8(ascii: "\\"), buf[i + 1] == UInt8(ascii: "u") {
                    let save = i
                    i += 2
                    let lo = try hex4()
                    if (0xDC00..<0xE000).contains(lo) {
                        cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00)
                    } else { i = save }
                }
                let scalar = Unicode.Scalar(cp) ?? "\u{FFFD}"
                bytes.append(contentsOf: Array(String(Character(scalar)).utf8))
            default: throw err("bad escape")
            }
        }
        throw err("unterminated string")
    }

    mutating func hex4() throws -> UInt32 {
        guard i + 4 <= buf.count else { throw err("bad \\u") }
        var v: UInt32 = 0
        for _ in 0..<4 {
            let c = buf[i]; i += 1
            let d: UInt32
            switch c {
            case 0x30...0x39: d = UInt32(c - 0x30)
            case 0x41...0x46: d = UInt32(c - 0x41 + 10)
            case 0x61...0x66: d = UInt32(c - 0x61 + 10)
            default: throw err("bad hex")
            }
            v = v << 4 | d
        }
        return v
    }

    mutating func number() throws -> JSON {
        let start = i
        while i < buf.count {
            let c = buf[i]
            if (c >= 0x30 && c <= 0x39) || c == UInt8(ascii: "-") || c == UInt8(ascii: "+")
                || c == UInt8(ascii: ".") || c == UInt8(ascii: "e") || c == UInt8(ascii: "E") { i += 1 } else { break }
        }
        guard i > start else { throw err("unexpected character") }
        let lit = String(decoding: UnsafeBufferPointer(rebasing: buf[start..<i]), as: UTF8.self)
        guard let d = Double(lit), d.isFinite else { throw err("bad number \(lit)") }
        return .number(d, literal: lit)
    }
}

// MARK: write

private struct Writer {
    var out: [UInt8] = []
    static let hex: [UInt8] = Array("0123456789abcdef".utf8)

    mutating func write(_ v: JSON) {
        switch v {
        case .null: out.append(contentsOf: [0x6E, 0x75, 0x6C, 0x6C])
        case .bool(let b): out.append(contentsOf: Array((b ? "true" : "false").utf8))
        case .number(let d, let lit):
            if let lit { out.append(contentsOf: Array(lit.utf8)) } else { out.append(contentsOf: Array(Writer.format(d).utf8)) }
        case .string(let s): writeString(s)
        case .array(let a):
            out.append(0x5B)
            for (k, e) in a.enumerated() { if k > 0 { out.append(0x2C) }; write(e) }
            out.append(0x5D)
        case .object(let o):
            out.append(0x7B)
            for (k, (key, e)) in o.entries.enumerated() {
                if k > 0 { out.append(0x2C) }
                writeString(key); out.append(0x3A); write(e)
            }
            out.append(0x7D)
        }
    }

    /// JavaScript's JSON.stringify writes NaN/Infinity as null and integral values without a fraction.
    static func format(_ d: Double) -> String {
        if !d.isFinite { return "null" }
        if d == d.rounded(), abs(d) < 1e21 {
            if d == 0 { return "0" }
            if abs(d) < 9.007199254740992e15 { return String(Int64(d)) }
        }
        return "\(d)"
    }

    mutating func writeString(_ s: String) {
        out.append(0x22)
        let fast = s.utf8.withContiguousStorageIfAvailable { p -> Bool in
            var clean = true
            for c in p where c < 0x20 || c == 0x22 || c == 0x5C { clean = false; break }
            if clean { out.append(contentsOf: p) }
            return clean
        }
        if fast != true {
            for c in s.utf8 {
                switch c {
                case 0x22: out.append(contentsOf: [0x5C, 0x22])
                case 0x5C: out.append(contentsOf: [0x5C, 0x5C])
                case 0x0A: out.append(contentsOf: [0x5C, 0x6E])
                case 0x0D: out.append(contentsOf: [0x5C, 0x72])
                case 0x09: out.append(contentsOf: [0x5C, 0x74])
                case 0x08: out.append(contentsOf: [0x5C, 0x62])
                case 0x0C: out.append(contentsOf: [0x5C, 0x66])
                case 0..<0x20:
                    out.append(contentsOf: [0x5C, 0x75, 0x30, 0x30, Writer.hex[Int(c >> 4)], Writer.hex[Int(c & 15)]])
                default: out.append(c)
                }
            }
        }
        out.append(0x22)
    }
}
