import Foundation
import simd
import RendreDoc
import RendreImport

/// How big an import really is (the web's _rtRecordImportScale, RT_SRC_MM, rtMMPerUnit). Import scales every model so
/// its longest span is the stage span, so a scene unit carries no physical size of its own: millimeters per unit are
/// the model's source span over the stage span, times what one source unit is worth in millimeters. The scene keeps
/// the factor as `mm: { perUnit, source }`; Measure, the print layers, the manifest and the GLB hand-off read it.
/// The stage's own constant (16 mm per unit) holds only for geometry authored in it and for a scene with no `mm`.
public enum ImportScale {
    /// MM_PER_UNIT: the stage's authored space.
    public static let stageMMPerUnit = 16.0
    /// rt.maxDim.
    public static let stageSpan = 1.6

    /// The unit a file states: millimeters per file unit and its name; nil when the format states none.
    public struct Unit: Equatable, Sendable {
        public var mm: Double
        public var name: String
        public init(mm: Double, name: String) { self.mm = mm; self.name = name }
        public static let stage = Unit(mm: stageMMPerUnit, name: "stage units")
    }

    /// Rhino's ON::LengthUnitSystem values as millimeters (parse3DMParts' MAP): microns, mm, cm, m, inches, feet.
    static let named: [(mm: Double, name: String)] = [(0.001, "microns"), (0.0254, "mils"), (1, "millimeters"), (10, "centimeters"),
                                                      (1000, "meters"), (25.4, "inches"), (304.8, "feet")]

    /// A unit from millimeters per file unit (0 or less: none stated).
    public static func unit(mm: Double) -> Unit? {
        guard mm > 0, mm.isFinite else { return nil }
        if let n = named.first(where: { abs($0.mm - mm) <= 1e-9 * max(1, mm) }) { return Unit(mm: n.mm, name: n.name) }
        return Unit(mm: mm, name: String(format: "%g mm per file unit", mm))
    }

    /// The unit a mesh file states (glTF meters, 3MF's model unit, an ASCII USD layer's metersPerUnit). OBJ and STL
    /// state none.
    public static func unit(of mesh: Mesh) -> Unit? { mesh.metersPerUnit.flatMap { unit(mm: $0 * 1000) } }

    /// default_object.(obj|glb) was exported from the stage: its coordinates are stage units whatever its format says.
    public static func isDefaultObject(_ fileName: String) -> Bool {
        fileName.range(of: #"^default[ _]object"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// The unit a file opens in: the default object's stage units, else what the file states.
    public static func unit(fileName: String, stated: Unit?) -> Unit? { isDefaultObject(fileName) ? .stage : stated }

    /// _rtRecordImportScale: the `mm` record for a model whose longest source span is `span` file units.
    /// `ext`: the imported file's extension, so the scale's source can name the format after a save and a reopen.
    public static func record(span: Double, unit: Unit?, ext: String? = nil) -> JSON {
        var o = JSONObject()
        if let ext, !ext.isEmpty { o["ext"] = .string(ext.lowercased()) }
        o["perUnit"] = .num(span / max(stageSpan, 1e-9) * (unit?.mm ?? 1))
        o["source"] = .string(unit.map { "\($0.name), stated by the file" } ?? "assumed millimeters (this format states no unit)")
        return .object(o)
    }

    /// The longest axis span of the parts' points (normalize's span, before it scales).
    public static func span(_ parts: [[Float]]) -> Double {
        var mn = SIMD3<Float>(repeating: .infinity), mx = SIMD3<Float>(repeating: -.infinity)
        for p in parts {
            p.withUnsafeBufferPointer { a in
                var i = 0
                while i + 2 < a.count { let v = SIMD3(a[i], a[i + 1], a[i + 2]); mn = simd_min(mn, v); mx = simd_max(mx, v); i += 3 }
            }
        }
        let e = mx - mn
        return Double(max(e.x, e.y, e.z, 1e-9))
    }

    /// rtMMPerUnit: a scene's factor, the stage constant when it has none.
    public static func mmPerUnit(_ doc: RendreDocument) -> Double {
        if let m = doc.mmPerUnit, m > 0 { return m }
        return stageMMPerUnit
    }

    /// The imported file's extension the record names (mm.ext), if any.
    public static func ext(_ doc: RendreDocument) -> String? { doc.scene["mm"]?.object?["ext"]?.string }

    /// rtMMSource.
    public static func source(_ doc: RendreDocument) -> String { doc.scene["mm"]?.object?["source"]?.string ?? "stage units" }
}
