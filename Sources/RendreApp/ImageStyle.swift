import Foundation
import RendreDoc

/// The image style (the web's rt.style): white balance in kelvin, contrast, saturation, vignette and sharpen, graded on
/// the finished display picture by the present pass (rtGrade, binding 5), so a change re-presents and never re-traces.
/// Saved as look.style, in recipes, Film keys and Batch snapshots as {wb, contrast, saturation, vignette, sharpen}.
struct ImageStyle: Equatable, Sendable {
    var wb = 6500.0, contrast = 1.0, saturation = 1.0, vignette = 0.0, sharpen = 0.0

    static let wbRange = 3000.0 ... 10000.0, contrastRange = 0.5 ... 2.0, saturationRange = 0.0 ... 2.0
    static let vignetteRange = 0.0 ... 1.0, sharpenRange = 0.0 ... 1.0

    var isNeutral: Bool { self == ImageStyle() }

    var clamped: ImageStyle {
        func c(_ v: Double, _ r: ClosedRange<Double>, _ d: Double) -> Double { v.isFinite ? min(max(v, r.lowerBound), r.upperBound) : d }
        return ImageStyle(wb: c(wb, Self.wbRange, 6500), contrast: c(contrast, Self.contrastRange, 1), saturation: c(saturation, Self.saturationRange, 1),
                          vignette: c(vignette, Self.vignetteRange, 0), sharpen: c(sharpen, Self.sharpenRange, 0))
    }

    /// The present pass's 32 B block: wb, contrast, saturation, vignette, sharpen, rowOff, fullH, on. `on` is 0 at the
    /// defaults (the shader then skips the grade, so the picture is byte-equal to an ungraded one). rowOff / fullH
    /// place a band of a taller frame for the vignette (0 = the presented frame is the whole picture).
    func block(rowOff: Int = 0, fullH: Int = 0, vignette v: Double? = nil) -> [Float] {
        var s = self
        if let v { s.vignette = v }
        return [Float(s.wb), Float(s.contrast), Float(s.saturation), Float(s.vignette), Float(s.sharpen),
                Float(rowOff), Float(fullH), s.isNeutral ? 0 : 1]
    }

    /// A file's style object; a missing or non-numeric field keeps its default.
    init(json: JSON?) {
        self.init()
        guard let o = json?.object else { return }
        if let v = o["wb"]?.double { wb = v }
        if let v = o["contrast"]?.double { contrast = v }
        if let v = o["saturation"]?.double { saturation = v }
        if let v = o["vignette"]?.double { vignette = v }
        if let v = o["sharpen"]?.double { sharpen = v }
        self = clamped
    }

    init(wb: Double = 6500, contrast: Double = 1, saturation: Double = 1, vignette: Double = 0, sharpen: Double = 0) {
        self.wb = wb; self.contrast = contrast; self.saturation = saturation; self.vignette = vignette; self.sharpen = sharpen
    }

    /// From a recipe's or AfterImage meta's decoded dictionary.
    init(meta: Any?) {
        self.init()
        guard let o = meta as? [String: Any] else { return }
        func d(_ k: String) -> Double? { (o[k] as? Double) ?? (o[k] as? NSNumber)?.doubleValue }
        if let v = d("wb") { wb = v }
        if let v = d("contrast") { contrast = v }
        if let v = d("saturation") { saturation = v }
        if let v = d("vignette") { vignette = v }
        if let v = d("sharpen") { sharpen = v }
        self = clamped
    }

    var json: JSON {
        var o = JSONObject()
        o["wb"] = .num(wb); o["contrast"] = .num(contrast); o["saturation"] = .num(saturation)
        o["vignette"] = .num(vignette); o["sharpen"] = .num(sharpen)
        return .object(o)
    }

    var dictionary: [String: Double] { ["wb": wb, "contrast": contrast, "saturation": saturation, "vignette": vignette, "sharpen": sharpen] }

    /// Each field on its own, for a Film segment's eased t.
    static func lerp(_ a: ImageStyle, _ b: ImageStyle, _ t: Double) -> ImageStyle {
        func l(_ x: Double, _ y: Double) -> Double { x + (y - x) * t }
        return ImageStyle(wb: l(a.wb, b.wb), contrast: l(a.contrast, b.contrast), saturation: l(a.saturation, b.saturation),
                          vignette: l(a.vignette, b.vignette), sharpen: l(a.sharpen, b.sharpen))
    }
}
