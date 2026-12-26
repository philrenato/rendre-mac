import Foundation
import simd

/// What a glTF material says beyond color, metal and roughness, linear as the file stores it (rtGltfLook). A value of the
/// wrong kind reads as absent and one out of range is held to it, so an unknown or damaged extension costs only itself.
public struct GLTFLook: Sendable, Equatable {
    public var ior = 1.5, trans = 0.0
    /// KHR_materials_volume: the attenuation color and its distance in meters.
    public var volume: Volume?
    public var coat = 0.0, coatRough = 0.0, sheen = 0.0, aniso = 0.0, sss = 0.0
    public var emis = [1.0, 1.0, 1.0], emisStr = 0.0
    /// Opacity as a shell that passes light straight through: [facing, edge, falloff].
    public var ghost: [Double]?
    /// The color under COLOR_0's paint, in a file whose vertex alpha is how much of the surface is paint.
    public var paintBase: [Double]?
    /// normalTexture.scale: how much of the map's tilt shows.
    public var normalScale = 1.0
    /// KHR_materials_iridescence: a film's thickness in nanometers (0: none) and its index. KHR_materials_dispersion as an
    /// Abbe number (0: none).
    public var film = 0.0, filmIor = 1.3, abbe = 0.0
    /// The material states a finish of its own: a metal or roughness factor, a picture, an opacity, a glow or an extension
    /// (without any it gives a name and a color); it wears a picture; the file is Rendre's; it keeps every field.
    public var says = false, pictured = false, own = false, marked = false
    /// The base-color picture's image index.
    public var picture: Int?

    public struct Volume: Sendable, Equatable { public var color: [Double], distance: Double }

    public init() {}

    /// A transmission or glow that a picture masks is left out: the whole part would turn to glass or light up.
    public init(_ m: [String: Any], own: Bool = false, marked: Bool = false) {
        let pb = GX.obj(m["pbrMetallicRoughness"]), X = GX.obj(m["extensions"]), extras = GX.obj(m["extras"])
        func x(_ n: String) -> [String: Any] { GX.obj(X["KHR_materials_" + n]) }
        let T = x("transmission"), V = x("volume"), C = x("clearcoat"), base = GX.rgb(pb["baseColorFactor"]) ?? [1, 1, 1]
        self.own = own; self.marked = marked
        func has(_ o: [String: Any], _ k: String) -> Bool { o[k] != nil && !(o[k] is NSNull) }
        pictured = has(pb, "metallicRoughnessTexture") || has(pb, "baseColorTexture") || has(m, "normalTexture")
        says = X.keys.contains { $0.hasPrefix("KHR_materials_") } || has(pb, "metallicFactor") || has(pb, "roughnessFactor") || pictured || has(m, "emissiveTexture")
            || (GX.rgb(m["emissiveFactor"])?.max() ?? 0) > 0 || ["BLEND", "MASK"].contains(m["alphaMode"] as? String ?? "")
        // the film is all there or not at all, so a faint or a masked one is left out; a picture of its thickness stands at its middle
        let I = x("iridescence")
        if !has(I, "iridescenceTexture"), GX.num(I["iridescenceFactor"], 0, 0, 1) >= 0.5 {
            let hi = GX.num(I["iridescenceThicknessMaximum"], 400, 0, 1e5), lo = GX.num(I["iridescenceThicknessMinimum"], 100, 0, 1e5)
            film = min(1000, has(I, "iridescenceThicknessTexture") ? (lo + hi) / 2 : hi); filmIor = GX.num(I["iridescenceIor"], 1.3, 1, 4)
        }
        let fire = GX.num(x("dispersion")["dispersion"], 0, 0, 1e6)
        if fire > 0 { abbe = 20 / fire }   // the extension stores 20 / Abbe
        normalScale = GX.num(GX.obj(m["normalTexture"])["scale"], 1, -100, 100)
        trans = T["transmissionTexture"] != nil ? 0 : GX.num(T["transmissionFactor"], 0, 0, 1)
        coat = GX.num(C["clearcoatFactor"], 0, 0, 1); coatRough = GX.num(C["clearcoatRoughnessFactor"], 0, 0, 1)
        aniso = GX.num(x("anisotropy")["anisotropyStrength"], 0, 0, 1); sss = GX.num(extras["rendre_sss"], 0, 0, 1)
        paintBase = GX.rgb(extras["rendre_paint_base"])
        if let v = GX.number(x("ior")["ior"]), v >= 1 { ior = min(4, v) }
        if let s = GX.rgb(x("sheen")["sheenColorFactor"]) { sheen = 0.2126 * s[0] + 0.7152 * s[1] + 0.0722 * s[2] }
        if m["emissiveTexture"] == nil || m["emissiveTexture"] is NSNull, let e = GX.rgb(m["emissiveFactor"]), e.max()! > 0 {
            emis = e; emisStr = GX.num(x("emissive_strength")["emissiveStrength"], 1, 0, 80)
        }
        if trans > 0, let t = GX.number(V["thicknessFactor"]), t > 0, let d = GX.number(V["attenuationDistance"]), d > 0 {
            let c = GX.rgb(V["attenuationColor"]) ?? [1, 1, 1]
            // the base color tints light at the surface, the volume tints it on the way: here one color does both, the two
            // together at the glass's own thickness. Rendre's own files say it all in the volume.
            volume = own || base.min()! >= 0.999 ? Volume(color: c, distance: d) : Volume(color: (0 ..< 3).map { base[$0] * pow(c[$0], t / d) }, distance: t)
        }
        let f = pb["baseColorFactor"] as? [Any] ?? [], a = GX.num(f.count > 3 ? f[3] : nil, 1, 0, 1), mode = m["alphaMode"] as? String
        let opacity = mode == "BLEND" ? a : mode == "MASK" && a < GX.num(m["alphaCutoff"], 0.5, 0, 1e9) ? 0 : 1
        if let p = extras["rendre_phantom"] as? [Any], p.count == 3, p.allSatisfy({ GX.number($0) != nil }) {
            ghost = [GX.num(p[0], 0, 0, 1), GX.num(p[1], 0, 0, 1), GX.num(p[2], 3, 0, 16)]
        } else if opacity < 1, !(trans > 0) { ghost = [opacity, opacity, 1] }
    }
}

extension MeshMaterial {
    /// A glTF material object's factors and extensions (no pictures).
    public init(gltf m: [String: Any], own: Bool = false, marked: Bool = false) {
        let pb = GX.obj(m["pbrMetallicRoughness"]), f = GX.rgb(pb["baseColorFactor"]) ?? [1, 1, 1], all = GX.arr(pb["baseColorFactor"])
        self.init(name: m["name"] as? String, baseColor: SIMD4(Float(f[0]), Float(f[1]), Float(f[2]), Float(GX.num(all.count > 3 ? all[3] : nil, 1, 0, 1))),
                  metallic: Float(GX.num(pb["metallicFactor"], 1, 0, 1)), roughness: Float(GX.num(pb["roughnessFactor"], 1, 0, 1)))
        look = GLTFLook(m, own: own, marked: marked)
    }
}

/// Lenient reads of a glTF's JSON.
enum GX {
    static func obj(_ v: Any?) -> [String: Any] { v as? [String: Any] ?? [:] }
    static func arr(_ v: Any?) -> [Any] { v as? [Any] ?? [] }
    /// A list of objects; an entry of another kind reads as an empty one, so the others keep their places.
    static func objs(_ v: Any?) -> [[String: Any]] { arr(v).map(obj) }
    /// A finite JSON number; a boolean is not one.
    static func number(_ v: Any?) -> Double? {
        guard let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue.isFinite else { return nil }
        return n.doubleValue
    }
    static func num(_ v: Any?, _ d: Double, _ lo: Double, _ hi: Double) -> Double { number(v).map { min(hi, max(lo, $0)) } ?? d }
    static func index(_ v: Any?) -> Int? { number(v).flatMap { $0 >= 0 && $0 < 1e9 && $0 == $0.rounded() ? Int($0) : nil } }
    static func rgb(_ v: Any?) -> [Double]? { vec(v, atLeast: 3).map { $0.prefix(3).map { min(1, max(0, $0)) } } }
    static func vec(_ v: Any?, atLeast n: Int) -> [Double]? {
        guard let a = v as? [Any], a.count >= n else { return nil }
        let d = a.prefix(n).compactMap(number)
        return d.count == n ? d : nil
    }
    static func name(_ v: Any?) -> String? { (v as? String).flatMap { let t = $0.trimmingCharacters(in: .whitespacesAndNewlines); return t.isEmpty ? nil : t } }
}

/// What a glTF holds besides parts, in the file's own space: variant names, perspective cameras, punctual lights.
public struct GLTFExtras: Sendable {
    public struct Camera: Sendable { public var name: String, pos: SIMD3<Double>, dir: SIMD3<Double>, fovDegrees: Double, distance: Double }
    public struct Light: Sendable {
        public var sun: Bool, pos: SIMD3<Double>, dir: SIMD3<Double>, color: [Double]
        /// Candela, or lux for a sun; an off light's is what it gives when on.
        public var power: Double
        /// The disk's radius in meters in Rendre's own files, else 0.
        public var radius: Double
        public var off: Bool
    }
    public var variants: [String] = [], cameras: [Camera] = [], lights: [Light] = []
    /// The studio's strength, in a file of Rendre's own.
    public var environment: Double?

    static func pose(_ w: simd_float4x4) -> (SIMD3<Double>, SIMD3<Double>)? {
        let f = SIMD3<Double>(-Double(w.columns.2.x), -Double(w.columns.2.y), -Double(w.columns.2.z)), l = simd_length(f)
        let p = SIMD3<Double>(Double(w.columns.3.x), Double(w.columns.3.y), Double(w.columns.3.z))
        guard l > 0, l.isFinite, p.x.isFinite, p.y.isFinite, p.z.isFinite else { return nil }
        return (p, f / l)
    }

    /// A parallel camera has no View to become.
    mutating func addCamera(_ node: [String: Any], _ json: [String: Any], _ world: simd_float4x4) {
        let all = GX.arr(json["cameras"])
        guard cameras.count < 64, let i = GX.index(node["camera"]), i < all.count, let (p, d) = Self.pose(world) else { return }
        let cam = GX.obj(all[i])
        guard let fov = GX.number(GX.obj(cam["perspective"])["yfov"]), fov > 0.01, fov < 3.1 else { return }
        let look = GX.vec(GX.obj(node["extras"])["look_at_m"], atLeast: 3).map { simd_length(SIMD3($0[0], $0[1], $0[2]) - p) } ?? 0
        cameras.append(Camera(name: GX.name(node["name"]) ?? GX.name(cam["name"]) ?? "Camera \(cameras.count + 1)", pos: p, dir: d,
                              fovDegrees: fov * 180 / .pi, distance: look))
    }

    mutating func addLight(_ node: [String: Any], _ json: [String: Any], _ world: simd_float4x4) {
        let all = GX.arr(GX.obj(GX.obj(json["extensions"])["KHR_lights_punctual"])["lights"])
        guard lights.count < 256, let i = GX.index(GX.obj(GX.obj(node["extensions"])["KHR_lights_punctual"])["light"]), i < all.count,
              let L = all[i] as? [String: Any], ["point", "spot", "directional"].contains(L["type"] as? String ?? ""), let (p, d) = Self.pose(world) else { return }
        let x = GX.obj(L["extras"]), off = GX.num(x["rendre_off_cd"], 0, 0, 1e30)
        lights.append(Light(sun: L["type"] as? String == "directional", pos: p, dir: d, color: GX.rgb(L["color"]) ?? [1, 1, 1],
                            power: off > 0 ? off : GX.num(L["intensity"], 1, 0, 1e30), radius: GX.num(x["rendre_radius_m"], 0, 0, 1e30), off: off > 0))
    }
}
