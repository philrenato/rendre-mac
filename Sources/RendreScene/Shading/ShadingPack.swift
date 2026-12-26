// The trace kernel's shading inputs built from a document and the shared library, byte for byte as the
// web edition binds them: uniforms (b0), mats (b6), envAux (b7), envTex (t8), labels (b13), volInfo (b17)
// and the textures decalTex (t11, the label atlas), sdfTex (t16), matTex (t20).
import Foundation
import simd
import RendreDoc
import RendreShared

public struct ShadingPack: Sendable {
    public static let uniformBytes = 1312

    public let width: Int, height: Int
    /// rtMats + override rows, 52 Float32 per row.
    public let mats: [Float]
    public let materialRowCount: Int
    /// The records `mats` was packed from, and the two inputs a row's packing reads beyond its record.
    public let materialTable: MaterialTable
    public let mmPerUnit: Double
    /// How mmPerUnit was arrived at (rtMMSource), for what tells the user a size.
    public let mmSource: String
    public let mmExt: String?
    public let textureIds: [String]
    /// Row per part (imports in file order, then the Floor) and hidden flags — rtUploadPartMats' inputs.
    public let partMaterialRows: [Int]
    public let partHidden: [Bool]
    /// Parts wearing a print anchored to them (PrintAnchor): part index → the row its partMats word names
    /// (materialRowCount + partCount + part; `mats` then holds one spare row per part and those rows).
    public let printAnchorRows: [Int: Int]
    public let envWidth: Int, envHeight: Int
    /// rgba16float bit patterns, envWidth × envHeight × 4.
    public let envTex: [UInt16]
    public let envAux: [Float]
    public let envCDFWidth: Int, envCDFHeight: Int
    /// The environment the file names, as loaded (the studio when its slug did not load).
    public let environment: EnvironmentState
    /// The labels' uniform (LabelPack.floatCount Float32: the count, then six vec4 a label).
    public let decal: [Float]
    /// 64 Float32 (256 B).
    public let volInfo: [Float]
    /// The file's Light Rig (rt.lights) and the bounds its lights are placed against.
    public let lights: [SceneLight]
    /// The glowing parts registered as area lights (EmitterLights), after the file's lights in the rig the kernel samples.
    public let emitLights: [SceneLight]
    public let subjectBounds: LightRig.Bounds
    /// The centers of the parts the rig's lights aim at, by uid.
    public let aimPoints: [String: SIMD3<Double>]
    /// The camera position the scene opens with (CameraBasis.settled), in Double: the uniforms hold it as Float.
    public let cameraPosition: SIMD3<Double>
    /// rgba8unorm, straight alpha (getImageData): the label atlas, or 1×1 transparent when no label is drawn.
    public let decalTex: [UInt8]
    public let decalWidth: Int, decalHeight: Int
    /// The scene's labels as read (a legacy `decal` among them), for the app's label state.
    public let labels: [[Label]]
    public let worldLabels: [Label]
    public let labelImages: LabelImages
    /// The clips the video labels play (frames at scene time 0 are what `labelPacked` holds).
    public let labelVideos: LabelVideos
    public let labelPacked: LabelPack.Packed
    /// r32float field texture: 1×1×1 holding 1e9 before any medium bakes one, else the bound part's bake.
    public let sdfTex: [Float]
    /// sdfTex's nx, ny, nz.
    public let sdfSize: [Int]
    /// The import whose field is bound (rtBindSceneFields' first field medium), −1 for none, and its grid.
    public let fieldPart: Int
    public let fieldGrid: VolumeField.Grid?
    /// matTex: 1024² rgba8unorm-srgb, one layer per texture-library entry (one never written when it is empty), 11 mips.
    public static let matTexSize = TextureLibrary.size
    public static var matTexMipCount: Int { TextureLibrary.mipCount }
    /// The file's pictures as rtTexRestore rebuilds them; `textureIds` names their layers.
    public let textures: [TextureEntry]
    public let matTexLayers: Int
    /// Per mip level, every layer's bytes in layer order.
    public let matTexLevels: [Data]
    /// One layer of one level, as a capture's t20_matTex_L<layer>_M<mip>.bin holds it.
    public func matTexLevel(layer: Int, mip: Int) -> Data {
        let s = max(1, Self.matTexSize >> mip), n = s * s * 4
        return matTexLevels[mip].subdata(in: layer * n ..< (layer + 1) * n)
    }

    /// Uniform block minus the per-frame fields; `uniforms(frame:spp:rowOff:)` fills those.
    let uniformBase: [UInt32]

    public struct Options: Sendable {
        /// env/<slug>.hdr for every slug but the embedded 'studio'.
        /// The app sets its bundle's; the default (tools) is RENDRE_WEB_DIR's env/, else assets/env in this repository.
        public var envDirectory: URL = {
            let web = ProcessInfo.processInfo.environment["RENDRE_WEB_DIR"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }
                ?? URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                    .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("assets", isDirectory: true)
            return web.appendingPathComponent("env", isDirectory: true)
        }()
        /// The catalogued studio recipes: the raster when a studio's file is absent, and the ambient bed under a saved HDRI Edit recipe.
        public var recipes: [String: StudioRaster.Recipe] = ShadingPack.defaultRecipes
        /// prefs.dispersionAdvanced, used when the file does not say.
        public var dispersionAdvancedDefault = false
        /// rt.volTime, the field media's scene clock (0 on load).
        public var volTime = 0.0
        public init() {}
    }

    public static let defaultRecipes: [String: StudioRaster.Recipe] = (try? SharedData.environments()).map(StudioRaster.recipes) ?? [:]

    public static func build(document doc: RendreDocument, library: MaterialLibrary, width: Int, height: Int,
                             options: Options = Options()) throws -> ShadingPack {
        try ShadingPack(doc: doc, library: library, width: width, height: height, options: options)
    }

    public static func build(document doc: RendreDocument, sharedDirectory: URL = SharedData.directory, width: Int, height: Int,
                             options: Options = Options()) throws -> ShadingPack {
        try ShadingPack(doc: doc, library: SharedData.materials(in: sharedDirectory), width: width, height: height, options: options)
    }

    init(doc: RendreDocument, library: MaterialLibrary, width w: Int, height h: Int, options: Options) throws {
        width = w; height = h
        let scene = doc.scene
        let look = doc.look ?? JSONObject()

        // Materials.
        let table = MaterialTable(document: doc, library: library)
        let mmPerUnit = ImportScale.mmPerUnit(doc)
        textures = TextureLibrary.restore(scene["textures"], mapIds: TextureLibrary.mapIds(in: scene))
        (matTexLayers, matTexLevels) = TextureLibrary.levels(textures)
        let texIds = textures.map(\.id)
        var packed = table.pack(mmPerUnit: mmPerUnit, textures: textures)
        materialRowCount = table.rowCount
        // rtUploadMats' anchored rows: one per part wearing a print anchored to it, after one spare row per part
        var anchorRows: [Int: Int] = [:]
        do {
            let imports = doc.parts.filter { $0.src == "import" }, nP = table.partRows.count
            for (k, p) in imports.enumerated() where k < nP {
                let rec = table.record(table.partRows[k])
                guard PrintAnchor.anchored(rec), let foot = PrintAnchor.foot(p.mesh?.positions.values ?? []) else { continue }
                let row = table.rowCount + nP + k
                if packed.count < (table.rowCount + 2 * nP) * MaterialPack.stride {
                    packed += [Float](repeating: 0, count: (table.rowCount + 2 * nP) * MaterialPack.stride - packed.count)
                }
                let tex: (String) -> Int? = { id in texIds.firstIndex(of: id) }, lib = textures
                MaterialPack.pack(&packed, row * MaterialPack.stride, PrintAnchor.record(rec, foot: foot), mmPerUnit: mmPerUnit,
                                  texLayer: tex, texAspect: { id in lib.first { $0.id == id }?.aspect })
                anchorRows[k] = row
            }
        }
        mats = packed
        printAnchorRows = anchorRows
        materialTable = table; self.mmPerUnit = mmPerUnit; mmSource = ImportScale.source(doc); mmExt = ImportScale.ext(doc); textureIds = texIds
        partMaterialRows = table.partRows
        partHidden = table.partHidden

        // Environment. A slug that does not load leaves the studio, as rtLoadEnv's rejected promise does.
        let env = doc.environment
        var slug = env?.slug ?? "studio", recipe = env?.hdriRecipe
        let packedEnv: EnvPack.Packed
        do { packedEnv = try EnvPack.packed(slug: slug, hdriRecipe: recipe, envDirectory: options.envDirectory, recipes: options.recipes) }
        catch {
            slug = "studio"; recipe = nil
            packedEnv = try EnvPack.packed(slug: slug, hdriRecipe: nil, envDirectory: options.envDirectory, recipes: options.recipes)
        }
        envWidth = packedEnv.width; envHeight = packedEnv.height
        envTex = packedEnv.texels
        let aux = packedEnv.aux
        envAux = aux.floats; envCDFWidth = aux.cw; envCDFHeight = aux.ch
        let envRot = env?.raw["rot"].flatMap { MatRecord.truthy(shadingValue($0)) ? $0.double : nil } ?? 0
        let envInt = env?.intensity ?? 1
        let envVis = MatRecord.truthy(env?.raw["visible"].map(shadingValue))
        let envH = env?.raw["height"].flatMap { MatRecord.truthy(shadingValue($0)) ? $0.double : nil } ?? 0
        environment = EnvironmentState(slug: slug, rot: envRot, intensity: envInt, visible: envVis, height: envH, hdriRecipe: recipe)

        // Floor height: rtBuildScene's min import Y − 1e-4, then the file's look.groundY.
        var minY = 1e30
        for p in doc.parts where p.src == "import" {
            guard let v = p.mesh?.positions.values else { continue }
            var i = 1; while i < v.count { if Double(v[i]) < minY { minY = Double(v[i]) }; i += 3 }
        }
        if minY == 1e30 { minY = 0 }
        var groundY = minY - 1e-4
        if let g = look["groundY"]?.double { groundY = g }
        // rtFiliGround: a shown cage lowers the floor to its lowest stone; the file's look.groundY is kept
        if let f = Filigrana(document: doc) { groundY = f.ground(base: groundY) }

        // Camera: the file's look.cam, else rtFrameScene's pose.
        var pos: SIMD3<Double>, tgt: SIMD3<Double>
        var fov = 42.0
        let cam = doc.camera
        if let p = cam?.position, let t = cam?.target {
            pos = p; tgt = t
            if let f = cam?.fovDegrees, f != 0, !f.isNaN { fov = f }
        } else {
            var mn = [1e30, 1e30, 1e30], mx = [-1e30, -1e30, -1e30], any = false
            for p in doc.parts where p.src == "import" && p.visible {
                guard let v = p.mesh?.positions.values, !v.isEmpty else { continue }
                any = true
                var i = 0
                while i + 2 < v.count {
                    for k in 0..<3 { let x = Double(v[i+k]); if x < mn[k] { mn[k] = x }; if x > mx[k] { mx[k] = x } }
                    i += 3
                }
            }
            if !any { mn = [-1, 0, -1]; mx = [1, 1, 1] }
            let c = SIMD3((mn[0]+mx[0])/2, (mn[1]+mx[1])/2, (mn[2]+mx[2])/2)
            let span = max(mx[0]-mn[0], mx[1]-mn[1], mx[2]-mn[2], 0.4)
            let dist = span * 1.9
            tgt = c; pos = SIMD3(c.x + dist*0.62, c.y + dist*0.45, c.z + dist*0.78)
        }
        let basis = CameraBasis.settled(position: pos, target: tgt, groundY: groundY)
        cameraPosition = basis.position
        let e = basis.e

        var U = [UInt32](repeating: 0, count: Self.uniformBytes / 4)
        func setF(_ i: Int, _ v: Double) { U[i] = Float(v).bitPattern }
        func setFf(_ i: Int, _ v: Float) { U[i] = v.bitPattern }
        setF(0, basis.position.x); setF(1, basis.position.y); setF(2, basis.position.z)
        setF(3, tan(fov * (Double.pi / 180) / 2))
        setF(4, e[0]); setF(5, e[1]); setF(6, e[2]); setF(7, Double(w) / Double(h))
        setF(8, e[4]); setF(9, e[5]); setF(10, e[6])
        setF(12, -e[8]); setF(13, -e[9]); setF(14, -e[10])
        let bounces = scene["bounces"].flatMap { MatRecord.truthy(shadingValue($0)) ? $0.double : nil } ?? 2
        U[15] = UInt32(truncatingIfNeeded: Int(clamping: bounces, in: Int(Int32.min) ... Int(UInt32.max)) ?? 2)
        U[16] = UInt32(w); U[17] = UInt32(h)
        setF(23, groundY)
        let bg = look["bgColor"]?.doubles ?? [1, 1, 1]
        setF(24, bg.count > 0 ? bg[0] : .nan); setF(25, bg.count > 1 ? bg[1] : .nan); setF(26, bg.count > 2 ? bg[2] : .nan)
        U[27] = UInt32(bitPattern: -1)   // selPart: nothing selected on load
        let exposure = look["exposure"]?.double ?? 1
        setF(29, exposure)
        U[32] = UInt32(table.groundPartIndex)
        setFf(176, Self.whiteFloor(bg: bg, table: table, doc: doc) ? 1 : 0)
        setF(189, 1 - min(1, max(0, look["floorShadow"]?.double ?? 1)))   // u.stage.y: the white floor's shadow lifted
        // Light Rig: lights, numLights and lightK, placed against rtShotBounds({mode:'whole'}). numLights is every
        // light the kernel samples (the web's rtLightsFit clamp never bites at a viewport's size).
        let rig = LightRig.lights(doc.lights)
        let rigBounds = LightRig.Bounds.of(doc)
        lights = rig; subjectBounds = rigBounds
        let glow = EmitterLights.lights(document: doc, table: table, limit: LightRig.kernelMax - rig.count)
        emitLights = glow
        aimPoints = LightRig.aimPoints(rig, doc)
        LightRig.write(rig + glow, active: rig.count + glow.count, bounds: rigBounds, aims: aimPoints, into: &U)
        environment.write(into: &U, cdfWidth: aux.cw, cdfHeight: aux.ch)
        let aperture = look["aperture"]?.double ?? 0
        let focusBias = look["focusBias"]?.double ?? 0
        let focusAbs = look["focusAbs"]?.double
        let d = basis.position - basis.target
        let autoD = max(0.1, (d.x*d.x + d.y*d.y + d.z*d.z).squareRoot())
        setF(34, aperture * max(1, autoD / 3.3))
        setF(35, aperture > 0 ? (focusAbs ?? autoD * (1 + focusBias)) : 0)
        setF(36, look["denoise"]?.double ?? 1)
        let bloom = look["bloom"]?.object, ca = look["ca"]?.object
        func orZero(_ o: JSONObject?, _ k: String, _ d: Double) -> Double {
            guard let v = o?[k] else { return d }
            return MatRecord.truthy(shadingValue(v)) ? (v.double ?? .nan) : 0
        }
        func nn(_ o: JSONObject?, _ k: String, _ d: Double) -> Double { o?[k]?.double ?? d }
        setF(38, orZero(bloom, "intensity", 0)); setF(39, orZero(bloom, "spread", 0.5))
        setF(40, nn(bloom, "threshold", 1.0)); setF(41, orZero(ca, "amount", 0)); setF(42, nn(ca, "falloff", 2.0))
        let dispAdv = look["dispersionAdvanced"]?.bool ?? options.dispersionAdvancedDefault
        setF(44, dispAdv ? 1 : 0)
        setF(45, -1); setF(46, 0); setF(47, 1)   // section cut off
        uniformBase = U

        // Labels (rtLabelPack): every part's, those on no part, and a legacy decal as one more.
        let nParts = table.partRows.count, ground = table.groundPartIndex
        let lr = LabelPack.read(document: doc, partCount: nParts, groundPart: ground)
        let soups = doc.parts.filter { $0.src == "import" }.map { $0.mesh?.positions.values ?? [] }
        let shown = LabelPack.moved(lr.parts) { pi, cs in
            guard pi < soups.count else { return nil }
            let v = soups[pi]
            guard cs.allSatisfy({ $0 >= 0 && $0 * 3 + 2 < v.count }) else { return nil }
            return cs.map { SIMD3(Double(v[$0 * 3]), Double(v[$0 * 3 + 1]), Double(v[$0 * 3 + 2])) }
        }
        let lv = LabelVideos()
        lv.restore(doc.scene["labelVideos"])
        let lp = LabelPack.pack(parts: shown, world: lr.world, images: lr.images, groundPart: ground, videos: lv)
        labels = lr.parts; worldLabels = lr.world; labelImages = lr.images; labelPacked = lp; labelVideos = lv
        decal = lp.params
        decalTex = lp.atlas; decalWidth = lp.width; decalHeight = lp.height

        // Field media (rtBindSceneFields): the first import wearing a field medium gets its mesh baked and bound.
        var fp = -1, fg: VolumeField.Grid?, sdf: [Float] = [1e9], size = [1, 1, 1]
        var vi = Self.volInfoInert()
        let imports = doc.parts.filter { $0.src == "import" }
        for (k, p) in imports.enumerated() {
            guard k < table.partRows.count, let fd = VolumeField.fieldRecord(table.record(table.partRows[k])) else { continue }
            if let pos = p.mesh?.positions.values, let b = VolumeField.bake(pos) {
                fp = k; fg = b.grid; sdf = b.data; size = [b.grid.nx, b.grid.ny, b.grid.nz]
                vi = VolumeField.volInfo(grid: b.grid, field: fd, part: k, T: options.volTime)
            }
            break
        }
        fieldPart = fp; fieldGrid = fg; sdfTex = sdf; sdfSize = size
        volInfo = vi
    }

    /// rtVolInfoData(null, null): the record written before any field medium is bound.
    static func volInfoInert() -> [Float] {
        var f = [Float](repeating: 0, count: 64)
        f[3] = 1; f[4] = 1; f[5] = 1; f[6] = 1; f[7] = -1
        f[8] = -0.12; f[9] = 0; f[10] = 0; f[11] = 1
        return f
    }

    /// rtWhiteFloor: a near-white background turns the scene's own uncolored floor white.
    public static func whiteFloor(bg: [Double], table: MaterialTable, doc: RendreDocument) -> Bool {
        guard bg.count >= 3, bg[0] >= 0.98, bg[1] >= 0.98, bg[2] >= 0.98 else { return false }
        let row = table.groundMatIndex
        return floorCanWhite(override: doc.parts.first(where: { $0.isGround })?.matOverride != nil, record: table.record(row),
                             floorRow: row == table.freshGroundRow)
    }

    /// rtWhiteFloor's floor half, on the floor as it stands: no edited copy, its own floor material (the 'scene-ground'
    /// row, or the row the scene booted with), no picture, no color the user set, and gray.
    public static func floorCanWhite(override: Bool, record m: MatRecord?, floorRow: Bool) -> Bool {
        guard !override, let m, floorRow || m.string("cat") == "scene-ground" else { return false }
        if MatRecord.truthy(m["tex"]) || MatRecord.truthy(m["chosen"]) { return false }
        let c = m.vec("base").map { $0.map { MatRecord.number($0) ?? .nan } } ?? [0.5, 0.5, 0.5]
        guard c.count >= 3 else { return false }
        return abs(c[0]-c[1]) < 0.03 && abs(c[1]-c[2]) < 0.03 && abs(c[0]-c[2]) < 0.03
    }

    /// The 1312-byte uniform block for one dispatch.
    public func uniforms(frame: UInt32, spp: Float, rowOff: Float = 0) -> Data {
        var u = uniformBase
        u[11] = frame; u[28] = spp.bitPattern; u[37] = rowOff.bitPattern
        return u.withUnsafeBytes { Data($0) }
    }

    public var matsData: Data { mats.withUnsafeBytes { Data($0) } }

    /// partMats with each anchored print's part pointed at its own row (the hidden bit kept). Unchanged when none is.
    public func anchoredPartMats(_ pm: Data) -> Data {
        guard !printAnchorRows.isEmpty else { return pm }
        var w = pm.withUnsafeBytes { Array($0.bindMemory(to: UInt32.self)) }
        for (k, row) in printAnchorRows where k < w.count && Int(w[k] & 0x7fff_ffff) == partMaterialRows[k] {
            w[k] = UInt32(row) | (w[k] & 0x8000_0000)
        }
        return w.withUnsafeBytes { Data($0) }
    }
    public var envAuxData: Data { envAux.withUnsafeBytes { Data($0) } }
    public var envTexData: Data { envTex.withUnsafeBytes { Data($0) } }
    public var decalData: Data { decal.withUnsafeBytes { Data($0) } }
    public var volInfoData: Data { volInfo.withUnsafeBytes { Data($0) } }
    public var sdfTexData: Data { sdfTex.withUnsafeBytes { Data($0) } }
    public var decalTexData: Data { Data(decalTex) }
}
