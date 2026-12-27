import Foundation
import Metal
import simd
import RendreGPU
import RendreScene
import RendreShared

/// The pipelines every window shares, compiled once from MSL source at runtime (Command Line Tools
/// ship no offline `metal` compiler): trace_lean's `trace`, the web's present pass (vsMain/fsMain,
/// AgX tonemap + à-trous preview denoise) into a bgra8Unorm image at trace resolution, and a
/// bilinear blit of that image onto the drawable at any size.
final class Kernels: @unchecked Sendable {
    let ctx: GPUContext
    /// The intersection path: `.lean` (Metal's hardware ray tracing) or `.bvh` (the web's BVH walk, for a GPU without it).
    let backend: TraceIntersect
    /// Why the BVH walk runs where the GPU could ray trace in hardware (its kernel did not compile); nil otherwise.
    let backendNote: String?
    /// Seconds the kernels took to compile this launch (0 until compiled), for the progress line and the report.
    private(set) var compileSeconds = 0.0
    let trace: MTLComputePipelineState
    let slots: TraceSlots
    private let traceSource: String
    private var instancedPipe: MTLComputePipelineState?
    private let traceLib: MTLLibrary
    private var instancedLib: MTLLibrary?
    private var aovInstancedPipe: MTLComputePipelineState?
    let present: MTLRenderPipelineState
    static func makePresentCA(_ ctx: GPUContext, format: MTLPixelFormat) throws -> MTLRenderPipelineState {
        let lib = try ctx.makeLibrary(source: try String(contentsOf: AppPaths.presentCAKernel, encoding: .utf8), label: "present_ca")
        let pd = MTLRenderPipelineDescriptor()
        pd.vertexFunction = lib.makeFunction(name: "vsMain"); pd.fragmentFunction = lib.makeFunction(name: "fsMain")
        pd.colorAttachments[0].pixelFormat = format
        return try ctx.device.makeRenderPipelineState(descriptor: pd)
    }
    /// present with the chromatic-aberration fix, used while CA is above 0 (AppPaths.presentCAKernel).
    /// Compiled on first use (CA above 0), not at launch; falls back to the plain present if it will not compile.
    /// Kernels is shared by every window, so the first compile is under the same lock as the other lazy pipelines.
    var presentCA: MTLRenderPipelineState {
        Self.lock.lock(); defer { Self.lock.unlock() }
        if let p = presentCAPipe { return p }
        let p = (try? Self.makePresentCA(ctx, format: Self.format)) ?? present
        presentCAPipe = p
        return p
    }
    private var presentCAPipe: MTLRenderPipelineState?
    let blit: MTLRenderPipelineState
    private var stillPipes: StillPipelines?
    let blitSampler: MTLSamplerState
    private var filiPipes: [String: MTLRenderPipelineState] = [:]

    /// FiliLines' pipeline for a target format, over a primitive or (instanced) an instance triangle structure.
    func filiPipe(format: MTLPixelFormat, instanced: Bool) throws -> MTLRenderPipelineState {
        Self.lock.lock(); defer { Self.lock.unlock() }
        let key = "\(format.rawValue)-\(instanced)"
        if let p = filiPipes[key] { return p }
        let p = try FiliLines.pipeline(ctx.device, format: format, instanced: instanced)
        filiPipes[key] = p
        return p
    }

    /// Linear and mip-filtered, held at the edge: the photo as both passes sample it.
    let photoSampler: MTLSamplerState
    /// present_photo's own bindings: the picture, its block, and the traced accumulation coverage is read from.
    func bindPhoto(_ enc: MTLRenderCommandEncoder, image: PhotoImage, place: MTLBuffer, raw: MTLBuffer) {
        enc.setFragmentTexture(image.texture, index: 6)
        enc.setFragmentSamplerState(photoSampler, index: 0)
        enc.setFragmentBuffer(place, offset: 0, index: 8)
        enc.setFragmentBuffer(raw, offset: 0, index: 9)
    }

    /// The photo form's pipelines, compiled when a photo first shows.
    final class Photo {
        let trace: MTLComputePipelineState
        let slots: TraceSlots
        let present: MTLRenderPipelineState
        let stillPresent: MTLRenderPipelineState
        private let ctx: GPUContext
        private let source: String
        private var instancedPipe: MTLComputePipelineState?

        init(_ ctx: GPUContext, backend: TraceIntersect) throws {
            self.ctx = ctx
            source = try String(contentsOf: backend == .lean ? AppPaths.photoTraceLeanKernel : AppPaths.photoTraceBVHKernel, encoding: .utf8)
            trace = try ctx.makePipeline(try ctx.makeLibrary(source: source, label: "trace_photo"), function: "trace")
            slots = try TraceSlots(msl: source)
            let lib = try ctx.makeLibrary(source: try String(contentsOf: AppPaths.photoPresentKernel, encoding: .utf8), label: "present_photo")
            let pd = MTLRenderPipelineDescriptor()
            pd.vertexFunction = lib.makeFunction(name: "vsMain"); pd.fragmentFunction = lib.makeFunction(name: "fsMain")
            pd.colorAttachments[0].pixelFormat = Kernels.format
            present = try ctx.device.makeRenderPipelineState(descriptor: pd)
            pd.colorAttachments[0].pixelFormat = StillPipelines.format
            stillPresent = try ctx.device.makeRenderPipelineState(descriptor: pd)
        }

        /// The tracer over an instance structure; under Kernels' lock.
        fileprivate func instanced() throws -> MTLComputePipelineState {
            if let p = instancedPipe { return p }
            let p = try ctx.makePipeline(try ctx.makeLibrary(source: "#define LEAN_INSTANCED 1\n" + source, label: "trace_photo.instanced"), function: "trace")
            instancedPipe = p
            return p
        }
    }
    private var photoPipes: Photo?

    func photo() throws -> Photo {
        Self.lock.lock(); defer { Self.lock.unlock() }
        if let p = photoPipes { return p }
        let p = try Photo(ctx, backend: backend)
        photoPipes = p
        return p
    }

    func photoTraceInstanced(_ p: Photo) throws -> MTLComputePipelineState {
        Self.lock.lock(); defer { Self.lock.unlock() }
        return try p.instanced()
    }

    static let format: MTLPixelFormat = .bgra8Unorm
    private static let lock = NSLock()
    nonisolated(unsafe) private static var cached: Kernels?

    /// trace_lean over an instance structure of triangle ranges, compiled on first use (the hardware ray tracing path only).
    func traceInstanced() throws -> MTLComputePipelineState {
        Self.lock.lock(); defer { Self.lock.unlock() }
        if let p = instancedPipe { return p }
        let p = try ctx.makePipeline(try instancedLibrary(), function: "trace")
        instancedPipe = p
        return p
    }

    /// aovMain over an instance structure (the still's guides for a mesh built in ranges).
    func aovInstanced() throws -> MTLComputePipelineState {
        Self.lock.lock(); defer { Self.lock.unlock() }
        if let p = aovInstancedPipe { return p }
        let p = try ctx.makePipeline(try instancedLibrary(), function: "aovMain")
        aovInstancedPipe = p
        return p
    }

    private func instancedLibrary() throws -> MTLLibrary {
        if let l = instancedLib { return l }
        let l = try ctx.makeLibrary(source: "#define LEAN_INSTANCED 1\n" + traceSource, label: "trace_lean.instanced")
        instancedLib = l
        return l
    }

    /// The offline still's pipelines, compiled on first use: aovMain, the present pass
    /// and its alpha variant into rgba32Float, and the normal-guide range conversion.
    func still() throws -> StillPipelines {
        Self.lock.lock(); defer { Self.lock.unlock() }
        if let p = stillPipes { return p }
        func presentPipe(_ url: URL, _ label: String) throws -> MTLRenderPipelineState {
            let lib = try ctx.makeLibrary(source: try StillPipelines.bandPresent(String(contentsOf: url, encoding: .utf8)), label: label)
            let pd = MTLRenderPipelineDescriptor()
            pd.vertexFunction = lib.makeFunction(name: "vsMain"); pd.fragmentFunction = lib.makeFunction(name: "fsMain")
            pd.colorAttachments[0].pixelFormat = StillPipelines.format
            return try ctx.device.makeRenderPipelineState(descriptor: pd)
        }
        let conv = try ctx.makeLibrary(source: StillPipelines.normalMSL, label: "still.normal")
        let ai = try ctx.makeLibrary(source: StillPipelines.afterImageMSL, label: "still.afterimage")
        let mixLib = try ctx.makeLibrary(source: try String(contentsOf: AppPaths.aovMixKernel, encoding: .utf8), label: "aov_mix")
        let p = StillPipelines(
            aov: try ctx.makePipeline(traceLib, function: "aovMain"),
            aovSlots: try TraceSlots(msl: traceSource, entry: "aovMain"),
            present: try presentPipe(AppPaths.presentKernel, "still.present"),
            presentAlpha: try presentPipe(AppPaths.presentAlphaKernel, "still.present_alpha"),
            presentCA: try presentPipe(AppPaths.presentCAKernel, "still.present_ca"),
            presentAlphaCA: try presentPipe(AppPaths.presentAlphaCAKernel, "still.present_alpha_ca"),
            signedNormals: try ctx.makePipeline(conv, function: "signedNormals"),
            mix: try ctx.makePipeline(mixLib, function: "main_"),
            layerDenoise: try ctx.makePipeline(ai, function: "aiLayerDenoise"))
        stillPipes = p
        return p
    }

    private var lensPipe: MTLRenderPipelineState?

    /// The lens disc drawn over the stage's presented image (Lens.compositeMSL), compiled on first use.
    func lensComposite() throws -> MTLRenderPipelineState {
        Self.lock.lock(); defer { Self.lock.unlock() }
        if let p = lensPipe { return p }
        let lib = try ctx.makeLibrary(source: Lens.compositeMSL, label: "lens")
        let pd = MTLRenderPipelineDescriptor()
        pd.vertexFunction = lib.makeFunction(name: "blitV"); pd.fragmentFunction = lib.makeFunction(name: "lensF")
        pd.colorAttachments[0].pixelFormat = Self.format
        let p = try ctx.device.makeRenderPipelineState(descriptor: pd)
        lensPipe = p
        return p
    }

    static func shared() throws -> Kernels {
        lock.lock(); defer { lock.unlock() }
        if let k = cached { return k }
        let k = try Kernels()
        cached = k
        return k
    }

    /// The backend once the kernels exist in this process, else nil.
    static var knownBackend: TraceIntersect? { lock.lock(); defer { lock.unlock() }; return cached?.backend }

    /// Whether the compile has finished in this process (the progress line only counts seconds before that).
    static var isCompiled: Bool { lock.lock(); defer { lock.unlock() }; return cached != nil }

    private init() throws {
        ctx = try GPUContext(device: nil, requireRaytracing: false)
        let t0 = Date()
        var be: TraceIntersect = .bvh
        var note: String?
        var loaded: (msl: String, lib: MTLLibrary, pipe: MTLComputePipelineState)?
        if ctx.rayTracingAvailable {
            do {
                let msl = try String(contentsOf: AppPaths.traceLeanKernel, encoding: .utf8)
                let lib = try ctx.makeLibrary(source: msl, label: "trace_lean")
                loaded = (msl, lib, try ctx.makePipeline(lib, function: "trace"))
                be = .lean
            } catch { note = "\(error)" }
        }
        if loaded == nil {
            let msl = try String(contentsOf: AppPaths.traceBVHKernel, encoding: .utf8)
            let lib = try ctx.makeLibrary(source: msl, label: "trace")
            loaded = (msl, lib, try ctx.makePipeline(lib, function: "trace"))
        }
        backend = be; backendNote = note
        slots = try TraceSlots(msl: loaded!.msl)
        traceSource = loaded!.msl
        traceLib = loaded!.lib
        trace = loaded!.pipe
        let dev = ctx.device
        let plib = try ctx.makeLibrary(source: try String(contentsOf: AppPaths.presentKernel, encoding: .utf8), label: "present")
        let pd = MTLRenderPipelineDescriptor()
        pd.vertexFunction = plib.makeFunction(name: "vsMain"); pd.fragmentFunction = plib.makeFunction(name: "fsMain")
        pd.colorAttachments[0].pixelFormat = Self.format
        present = try dev.makeRenderPipelineState(descriptor: pd)
        let blib = try ctx.makeLibrary(source: Self.blitMSL, label: "blit")
        let bd = MTLRenderPipelineDescriptor()
        bd.vertexFunction = blib.makeFunction(name: "blitV"); bd.fragmentFunction = blib.makeFunction(name: "blitF")
        bd.colorAttachments[0].pixelFormat = Self.format
        blit = try dev.makeRenderPipelineState(descriptor: bd)
        let sd = MTLSamplerDescriptor()
        sd.minFilter = .linear; sd.magFilter = .linear; sd.sAddressMode = .clampToEdge; sd.tAddressMode = .clampToEdge
        blitSampler = dev.makeSamplerState(descriptor: sd)!
        sd.mipFilter = .linear
        photoSampler = dev.makeSamplerState(descriptor: sd)!
        compileSeconds = Date().timeIntervalSince(t0)
    }

    static let blitMSL = """
    #include <metal_stdlib>
    using namespace metal;
    struct VO { float4 p [[position]]; float2 uv; };
    vertex VO blitV(uint vi [[vertex_id]]) {
        const float2 q[3] = { float2(-1.0, -3.0), float2(-1.0, 1.0), float2(3.0, 1.0) };
        VO o; o.p = float4(q[vi], 0.0, 1.0); o.uv = float2((q[vi].x + 1.0) * 0.5, (1.0 - q[vi].y) * 0.5); return o;
    }
    fragment float4 blitF(VO i [[stage_in]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]]) {
        return t.sample(s, i.uv);
    }
    """
}

/// One scene's trace inputs resident on the GPU, in trace_lean's layouts (see NativeTrace.swift,
/// scripts/make_trace_lean.py). Each geometry Data is released right after its copy so a
/// 4.5M-triangle scene is never held twice.
final class GPUScene: @unchecked Sendable {
    private(set) var triangleCount: Int
    private(set) var filterBits: UInt32
    /// Parts that own triangles (filterBits only looks at these).
    private let ownedParts: Set<UInt32>
    /// rt.parts count: the imports, then the Floor.
    let partCount: Int
    /// Parts the GPU holds: partCount, then the Filigrana cage's (never listed, edited or exported).
    let renderPartCount: Int
    let groundPart: Int
    private(set) var buf: [String: MTLBuffer] = [:]
    /// Acceleration structures built on this scene (a gate counts them across an animation: material changes build none).
    private(set) var accelBuilds = 0
    private(set) var logical: [String: Int] = [:]
    private(set) var tex: [String: MTLTexture] = [:]
    private(set) var samp: [String: MTLSamplerState] = [:]
    private(set) var accel: MTLAccelerationStructure!
    /// The range structures under `accel` when the mesh was split (NativeTrace.leanChunk).
    private(set) var subAccels: [MTLAccelerationStructure] = []
    /// The Filigrana stones' bounding-box structure (an empty stand-in without stones), bound as trace_lean's sphAS.
    private(set) var sphAccel: MTLAccelerationStructure!
    let sphereCount: Int
    /// The stones' and specks' bounding boxes (6 floats each), kept so a moved speck refits the structure.
    private var sphereBoxesCPU: [Float] = []
    /// Triangles the triangle structure holds: all but the stones' placeholders, which come last (LeanPack).
    private(set) var structureTriangles: Int
    /// The cage's line segments (Filigrana.segFloats each), drawn over the presented image; nil without lines.
    let filiLines: FiliLines?
    /// The cage's one alpha (spec 115 §3.2): 1 without a shown cage.
    let filiOpacity: Double
    /// Below opacity 1 a path leaves every cage part out with probability 1 − opacity; those paths accumulate in a second
    /// block of every accumulation buffer (accum, accumLights, a still's environment layer), each block counting its own
    /// samples in w, and idBuf holds each class's own first-sample ids; the present decides background, floor and cutout
    /// alpha per class, resolves the two to display colors and mixes them at the opacity.
    var filiSplit: Bool { filiOpacity < 1 && renderPartCount > partCount }
    /// Blocks per accumulation buffer: the paths that saw the cage, then (under filiSplit) those that left it out.
    var accumBlocks: Int { filiSplit ? 2 : 1 }
    /// u.backdrop.y (bits 0–3 the filter bits) and, under filiSplit, the first cage part above them (bits 4 and up, exact in
    /// a float to 2^20 parts); u.backdrop.z, 1 − opacity under filiSplit, else 0; u.backdrop.w 0 (both blocks accumulated, not
    /// yet resolved; a denoised still's present writes 1, its guide pass 2 for the cage's class and 3 for the other).
    func writeBackdrop(_ u: inout [UInt32], bits: UInt32) {
        u[177] = Float(bits | (filiSplit ? UInt32(partCount) << 4 : 0)).bitPattern
        u[178] = Float(filiSplit ? 1 - filiOpacity : 0).bitPattern
        u[179] = 0
    }
    private(set) var tracePipe: MTLComputePipelineState!
    /// envTex's pixels, which the light of a photo's room is read from, and a count of the times they changed.
    private(set) var studio: PhotoStudio
    private(set) var studioVersion = 0
    var residentBytes = 0
    let kernels: Kernels
    /// The rest geometry and each part's vertices and normals, kept from the first part move (GPUScene+Explodre).
    var moved: MovedGeometry?
    /// ExplodreLean over the current index and range buffers, built once per buffer (paint, labels and the recut read
    /// it per part).
    var leanLayout: (key: ObjectIdentifier, tris: Int, layout: ExplodreLean)?
    /// Runs after the shown positions change (a placement, an explode): the labels ride their parts from here.
    var onMoved: (() -> Void)?
    /// Each part drawn from a view cut: its solve cut at rest (placed, not exploded), soup and per-corner normals: what
    /// Explodre, Settle and the labels read, so a recut never moves a solve or an anchor.
    var solveRest: [Int: (pos: [Float], nrm: [Float])] = [:]

    init(_ k: Kernels, scene: inout PreparedScene) throws {
        kernels = k
        let dev = k.ctx.device
        studio = PhotoStudio(texels: scene.shade.envTex, width: scene.shade.envWidth, height: scene.shade.envHeight)
        triangleCount = scene.lean.triangleCount
        sphereCount = scene.lean.sphereCount
        sphereBoxesCPU = scene.lean.sphereBoxes.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        structureTriangles = scene.lean.structureTriangles
        filiLines = scene.filiLines
        filiOpacity = scene.fili.map { $0.on ? $0.settings.opacity : 1 } ?? 1
        var parts = Set<UInt32>()
        scene.lean.ranges.withUnsafeBytes { p in
            let w = p.bindMemory(to: UInt32.self)
            for r in 0 ..< w.count / 4 { parts.insert(w[r * 4 + 1] & 0x3fff_ffff) }
        }
        filterBits = Self.filterBits(parts: parts, partMats: scene.lean.partMats, mats: scene.shade.matsData, volInfo: scene.shade.volInfoData)
            | (scene.lean.sphereCount > 0 ? 8 : 0)
        ownedParts = parts
        partCount = scene.shade.partMaterialRows.count
        renderPartCount = max(partCount, parts.map { Int($0) + 1 }.max() ?? 0)
        groundPart = scene.lean.groundPart
        var total = 0
        func upload(_ name: String, _ d: Data) throws {
            guard let b = mallocBuffer(dev, length: max(d.count, 16)) else { throw GPUError.allocation("\(name) \(d.count) B") }
            d.withUnsafeBytes { if let a = $0.baseAddress { memcpy(b.contents(), a, d.count) } }
            if d.count < 16 { memset(b.contents() + d.count, 0, 16 - d.count) }
            buf[name] = b; logical[name] = max(d.count, 16); total += b.length
        }
        try upload("leanPos", scene.lean.positions); scene.lean.positions = Data()
        try upload("leanIdx", scene.lean.indices); scene.lean.indices = Data()
        try upload("leanNrm", scene.lean.normals); scene.lean.normals = Data()
        try upload("leanUV", scene.lean.uv); scene.lean.uv = Data()
        try upload("leanParts", scene.lean.ranges)
        // no paint until a brush (or a file) puts some down: a 16 B buffer the kernel never reads (u.backdrop.y bit 2 clear)
        try upload("paintBuf", Data())
        try upload("partMats", scene.shade.anchoredPartMats(scene.lean.partMats))
        try upload("sphBuf", scene.lean.spheres)
        if k.backend == .lean {
            sphAccel = try buildSphereAccel(k.ctx, boxes: scene.lean.sphereBoxes, count: scene.lean.sphereCount)
        } else {
            // the BVH walk reads the web's layouts: triangles in BVH order, their normals and the nodes, in the GPU's own memory
            guard let g = scene.bvh else { throw GPUError.allocation("the BVH pack was not made for this scene") }
            func gpu(_ name: String, _ d: Data) throws {
                let b = try d.withUnsafeBytes { try k.ctx.makeInputBuffer(bytes: $0.baseAddress, length: d.count, label: name) }
                buf[name] = b; logical[name] = max(d.count, 16); total += b.length
            }
            try gpu("tris", g.tris); try gpu("norms", g.norms); try gpu("nodes", g.nodes); try gpu("paintBuf", g.paint)
            triangleCount = g.triangleCount
        }
        scene.lean.sphereBoxes = Data()
        // one spare row per part after the packed rows: where an edited part's own row (its override) goes; then one per
        // part for a print anchored to it (PrintAnchor), which ShadingPack has already filled for the parts that load so
        baseMaterialRows = scene.shade.materialRowCount
        var mats = scene.shade.matsData
        mats.append(Data(count: max(0, (baseMaterialRows + 2 * partCount) * MaterialPack.stride * 4 - mats.count)))
        try upload("mats", mats); try upload("envAux", scene.shade.envAuxData)
        try upload("decal", scene.shade.decalData); try upload("volInfo", scene.shade.volInfoData)
        try upload("regionBox", NativeTrace.fullRegion)
        // a 16 B stand-in for passes that sample no lights (u.numLights 0); LiveRenderer and StillJob own the real layers
        try upload("accumLights", Data())

        func texture(_ name: String, _ fmt: MTLPixelFormat, _ type: MTLTextureType, _ w: Int, _ h: Int,
                     _ levels: [Data], bpp: Int, layers: Int = 1) throws {
            let t = try Self.makeTexture(dev, name, fmt, type, w, h, levels, bpp: bpp, layers: layers)
            total += levels.reduce(0) { $0 + $1.count }
            tex[name] = t
        }
        let s = scene.shade
        try texture("envTex", .rgba16Float, .type2D, s.envWidth, s.envHeight, [s.envTexData], bpp: 8)
        try texture("decalTex", .rgba8Unorm, .type2D, s.decalWidth, s.decalHeight, [s.decalTexData], bpp: 4)
        try texture("sdfTex", .r32Float, .type3D, s.sdfSize[0], s.sdfSize[1], [s.sdfTexData], bpp: 4, layers: s.sdfSize[2])
        fieldPart = s.fieldPart; fieldGrid = s.fieldGrid
        try texture("matTex", .rgba8Unorm_srgb, .type2DArray, ShadingPack.matTexSize, ShadingPack.matTexSize,
                    s.matTexLevels, bpp: 4, layers: s.matTexLayers)
        tex["matData"] = tex["matTex"]?.makeTextureView(pixelFormat: .rgba8Unorm)
        func sampler(_ name: String, _ u: MTLSamplerAddressMode, _ v: MTLSamplerAddressMode) {
            let d = MTLSamplerDescriptor()
            d.minFilter = .linear; d.magFilter = .linear; d.mipFilter = .nearest
            d.sAddressMode = u; d.tAddressMode = v; d.rAddressMode = .clampToEdge
            d.lodMinClamp = 0; d.lodMaxClamp = 32
            samp[name] = dev.makeSamplerState(descriptor: d)!
        }
        sampler("envSamp", .repeat, .clampToEdge)
        sampler("decalSamp", .clampToEdge, .clampToEdge)
        sampler("matSamp", .repeat, .repeat)
        if k.backend == .lean {
            try buildAccel(vertices: buf["leanPos"]!)
            residentBytes = total + accel.size + subAccels.reduce(0) { $0 + $1.size } + sphAccel.size
        } else {
            tracePipe = k.trace
            residentBytes = total
        }
        // a GPU with its own memory holds the scene in it: a scene past the working set is refused in words, not left to thrash
        if !dev.hasUnifiedMemory || GPUOverrides.discrete {
            let have = dev.recommendedMaxWorkingSetSize
            if UInt64(residentBytes) > have {
                throw GPUError.allocation(String(format: "This scene needs %.1f GB on the GPU; this GPU holds %.1f GB.", Double(residentBytes) / 1e9, Double(have) / 1e9))
            }
        }
    }

    /// The acceleration structure over `vertices` with the scene's indices: one structure, or ranges under an instance
    /// structure past NativeTrace.leanChunk.
    func buildAccel(vertices: MTLBuffer) throws {
        accelBuilds += 1
        let k = kernels
        guard k.backend == .lean else { throw GPUError.allocation("moving parts needs hardware ray tracing") }
        let chunk = NativeTrace.leanChunk(triangles: structureTriangles, device: k.ctx.device)
        if structureTriangles > chunk {
            let (a, subs, _) = try buildChunkedTriangleAccel(k.ctx, vertices: vertices, stride: 12, indices: buf["leanIdx"]!,
                                                             triangleCount: structureTriangles, chunk: chunk)
            accel = a; subAccels = subs; tracePipe = try k.traceInstanced()
        } else {
            let (a, _) = try buildTriangleAccel(k.ctx, vertices: vertices, stride: 12, triangleCount: structureTriangles, indices: buf["leanIdx"]!)
            accel = a; subAccels = []; tracePipe = k.trace
        }
    }

    /// Swaps in moved positions and normals with the structure built over them (frames already encoded keep theirs).
    /// Paint (the web's paintBuf, binding 14): per triangle in the lean order, three corners of (r, g, b, coverage),
    /// 48 B a triangle, made at the first dab. While any is down the kernel reads it (u.backdrop.y bit 2).
    private(set) var paintActive = false
    func paintFloats() throws -> UnsafeMutablePointer<Float> {
        let n = max(triangleCount, 1) * 48
        if !paintActive || (logical["paintBuf"] ?? 0) < n {
            guard let b = mallocBuffer(kernels.ctx.device, length: n) else { throw GPUError.allocation("paint \(n) B") }
            memset(b.contents(), 0, n)
            residentBytes += b.length - (buf["paintBuf"]?.length ?? 0)
            buf["paintBuf"] = b; logical["paintBuf"] = n
            paintActive = true
        }
        return buf["paintBuf"]!.contents().bindMemory(to: Float.self, capacity: n / 4)
    }
    /// All paint gone: the buffer back to the 16 B stand-in, the kernel no longer reading it.
    func clearPaint() {
        guard paintActive, let b = mallocBuffer(kernels.ctx.device, length: 16) else { return }
        memset(b.contents(), 0, 16)
        residentBytes += b.length - (buf["paintBuf"]?.length ?? 0)
        buf["paintBuf"] = b; logical["paintBuf"] = 16
        paintActive = false
    }

    /// A view cut's repack (Document+Recut) in place of the geometry: positions, indices, normals, uv, ranges and the
    /// stones' header, the structure rebuilt and the explode put back. partMats stays (material edits live there); the
    /// paint buffer goes back to the stand-in, for the caller to write again in the new triangle order.
    func replaceGeometry(_ lean: inout LeanPack) throws {
        let xfs = moved?.current ?? [:]
        moved = nil
        let dev = kernels.ctx.device
        var bytes = 0
        func upload(_ name: String, _ d: Data) throws {
            guard let b = mallocBuffer(dev, length: max(d.count, 16)) else { throw GPUError.allocation("\(name) \(d.count) B") }
            d.withUnsafeBytes { if let a = $0.baseAddress { memcpy(b.contents(), a, d.count) } }
            if d.count < 16 { memset(b.contents() + d.count, 0, 16 - d.count) }
            bytes += b.length - (buf[name]?.length ?? 0)
            buf[name] = b; logical[name] = max(d.count, 16)
        }
        try upload("leanPos", lean.positions); lean.positions = Data()
        try upload("leanIdx", lean.indices); lean.indices = Data()
        try upload("leanNrm", lean.normals); lean.normals = Data()
        try upload("leanUV", lean.uv); lean.uv = Data()
        try upload("leanParts", lean.ranges)
        try upload("sphBuf", lean.spheres)
        triangleCount = lean.triangleCount
        structureTriangles = lean.structureTriangles
        clearPaint()
        let old = accel.size + subAccels.reduce(0) { $0 + $1.size }
        try buildAccel(vertices: buf["leanPos"]!)
        residentBytes += bytes + accel.size + subAccels.reduce(0) { $0 + $1.size } - old
        if xfs.isEmpty { onMoved?() } else { try setPartTransforms(xfs) }
    }

    /// The specks at their places in a frame of a film (Particles): spheres [first, first + n) take the new centres in sphBuf
    /// and their boxes, and the sphere structure is built again (a few thousand boxes: the 29M triangles stay as they are).
    func moveSpheres(first: Int, centres: [SIMD3<Float>], radii: [Float]) throws {
        guard let b = buf["sphBuf"], first >= 0, first + centres.count <= sphereCount, sphereBoxesCPU.count >= (first + centres.count) * 6 else { return }
        let p = b.contents().bindMemory(to: Float.self, capacity: b.length / 4)
        for (i, c) in centres.enumerated() {
            let o = 4 + (first + i) * 8, r = radii[i], q = (first + i) * 6
            p[o] = c.x; p[o + 1] = c.y; p[o + 2] = c.z
            sphereBoxesCPU[q] = c.x - r; sphereBoxesCPU[q + 1] = c.y - r; sphereBoxesCPU[q + 2] = c.z - r
            sphereBoxesCPU[q + 3] = c.x + r; sphereBoxesCPU[q + 4] = c.y + r; sphereBoxesCPU[q + 5] = c.z + r
        }
        let old = sphAccel?.size ?? 0
        sphAccel = try buildSphereAccel(kernels.ctx, boxes: sphereBoxesCPU.withUnsafeBytes { Data($0) }, count: sphereCount)
        residentBytes += sphAccel.size - old
    }

    func adopt(positions: MTLBuffer, normals: MTLBuffer, accel a: MTLAccelerationStructure?, subAccels s: [MTLAccelerationStructure]) throws {
        buf["leanPos"] = positions; buf["leanNrm"] = normals
        if let a { accel = a; subAccels = s } else { try buildAccel(vertices: positions) }
        onMoved?()
    }

    /// Swaps in another environment's envTex and envAux. Command buffers already encoded keep the
    /// resources they bound (Metal retains them), so a frame in flight finishes on the old dome.
    func replaceEnvironment(_ p: EnvPack.Packed, device dev: MTLDevice) throws {
        let (t, b, n) = try Self.environmentResources(p, device: dev)
        residentBytes += t.allocatedSize + b.length - (tex["envTex"]?.allocatedSize ?? 0) - (buf["envAux"]?.length ?? 0)
        tex["envTex"] = t
        buf["envAux"] = b; logical["envAux"] = n
        studio = PhotoStudio(texels: p.texels, width: p.width, height: p.height)
        studioVersion += 1
    }

    /// One packed environment as envTex and envAux, with envAux's logical size.
    static func environmentResources(_ p: EnvPack.Packed, device dev: MTLDevice) throws -> (MTLTexture, MTLBuffer, Int) {
        let td = MTLTextureDescriptor()
        td.pixelFormat = .rgba16Float; td.textureType = .type2D; td.width = p.width; td.height = p.height
        td.storageMode = GPUStorage.textureMode(dev); td.usage = .shaderRead
        guard let t = dev.makeTexture(descriptor: td) else { throw GPUError.allocation("envTex") }
        try p.texels.withUnsafeBytes {
            try GPUStorage.write(t, region: MTLRegionMake2D(0, 0, p.width, p.height), level: 0, slice: 0, bytes: $0.baseAddress!, bytesPerRow: p.width * 8, bytesPerImage: p.width * p.height * 8)
        }
        let n = p.aux.floats.count * 4
        guard let b = mallocBuffer(dev, length: max(n, 16)) else { throw GPUError.allocation("envAux \(n) B") }
        p.aux.floats.withUnsafeBytes { _ = memcpy(b.contents(), $0.baseAddress!, n) }
        return (t, b, max(n, 16))
    }

    /// rtTexUpload: the texture library as matTex, one layer per picture. Frames already encoded keep the old one.
    func replaceMatTex(_ entries: [TextureEntry], device dev: MTLDevice) throws {
        let (layers, levels) = TextureLibrary.levels(entries)
        let t = try Self.makeTexture(dev, "matTex", .rgba8Unorm_srgb, .type2DArray, ShadingPack.matTexSize, ShadingPack.matTexSize,
                                     levels, bpp: 4, layers: layers)
        residentBytes += t.allocatedSize - (tex["matTex"]?.allocatedSize ?? 0)
        tex["matTex"] = t
        tex["matData"] = t.makeTextureView(pixelFormat: .rgba8Unorm)
    }

    /// The labels (rtLabelPack): the b13 uniform written in place and, when the pictures change, the atlas swapped.
    /// Frames already encoded keep the texture they bound.
    func setDecal(params p: [Float], picture: (px: [UInt8], w: Int, h: Int)?, device dev: MTLDevice) throws {
        if let pic = picture {
            let t = try Self.makeTexture(dev, "decalTex", .rgba8Unorm, .type2D, pic.w, pic.h, [Data(pic.px)], bpp: 4)
            residentBytes += t.allocatedSize - (tex["decalTex"]?.allocatedSize ?? 0)
            tex["decalTex"] = t
        }
        guard let b = buf["decal"], p.count == LabelPack.floatCount, b.length >= p.count * 4 else { return }
        p.withUnsafeBytes { _ = memcpy(b.contents(), $0.baseAddress!, p.count * 4) }
    }

    /// The import whose distance field sdfTex holds (−1: the 1×1×1 placeholder).
    private(set) var fieldPart = -1
    private(set) var fieldGrid: VolumeField.Grid?

    /// rtVolInfoUpload, and on a new bind rtSdfBindToPart's texture: the field uniform rewritten in place, the
    /// texture replaced when `bake` is given (nil bake with part −1 restores the placeholder). The caller restarts.
    func setVolume(_ info: [Float], bake: VolumeField.Bake?, part: Int, device dev: MTLDevice) throws {
        if part != fieldPart || bake != nil {
            let g = bake?.grid
            let data = bake.map { b in b.data.withUnsafeBytes { Data($0) } } ?? Data([Float(1e9)].withUnsafeBytes { Data($0) })
            tex["sdfTex"] = try Self.makeTexture(dev, "sdfTex", .r32Float, .type3D, g?.nx ?? 1, g?.ny ?? 1, [data], bpp: 4, layers: g?.nz ?? 1)
            fieldPart = part; fieldGrid = g
        }
        guard let b = buf["volInfo"], info.count == 64 else { return }
        info.withUnsafeBytes { _ = memcpy(b.contents(), $0.baseAddress!, 256) }
        refreshFilterBits()
    }

    /// One part's triangle soup (x,y,z per corner) from the lean buffers, the positions the web's p.pos holds.
    func soup(part: Int) -> [Float] {
        guard let rb = buf["leanParts"], let pb = buf["leanPos"], let ib = buf["leanIdx"], let n = logical["leanParts"] else { return [] }
        let rg = rb.contents().bindMemory(to: UInt32.self, capacity: n / 4)
        let pos = pb.contents().bindMemory(to: Float.self, capacity: pb.length / 4)
        let idx = ib.contents().bindMemory(to: UInt32.self, capacity: ib.length / 4)
        let nR = n / 16
        var out: [Float] = []
        for r in 0 ..< nR where Int(rg[r * 4 + 1] & 0x3fff_ffff) == part {
            let first = Int(rg[r * 4]), end = r + 1 < nR ? Int(rg[(r + 1) * 4]) : triangleCount
            for t in first ..< end { for c in 0 ..< 3 { let k = Int(idx[t * 3 + c]) * 3; out += [pos[k], pos[k + 1], pos[k + 2]] } }
        }
        return out
    }

    /// The nearest hit of a ray on one part's triangles (rtPickAt's t, read on the CPU from the lean buffers), or nil.
    func hit(part: Int, origin o: SIMD3<Double>, dir d: SIMD3<Double>) -> Double? { surfaceHit(part: part, origin: o, dir: d)?.t }

    /// The nearest hit with its shading normal: the corners' stored normals at the hit's barycentrics (a flat part's
    /// one normal per triangle), as the kernel's LeanGeom.normal reads them, turned to face the ray's origin; and the
    /// mesh UV there when the part carries UVs (LeanGeom.uvBits' half pairs).
    func surfaceHit(part: Int, origin o: SIMD3<Double>, dir d: SIMD3<Double>) -> (t: Double, normal: SIMD3<Double>, uv: SIMD2<Double>?)? {
        guard let rb = buf["leanParts"], let pb = buf["leanPos"], let ib = buf["leanIdx"], let n = logical["leanParts"] else { return nil }
        let rg = rb.contents().bindMemory(to: UInt32.self, capacity: n / 4)
        let pos = pb.contents().bindMemory(to: Float.self, capacity: pb.length / 4)
        let idx = ib.contents().bindMemory(to: UInt32.self, capacity: ib.length / 4)
        let nR = n / 16
        guard let r = (0 ..< nR).first(where: { Int(rg[$0 * 4 + 1] & 0x3fff_ffff) == part }) else { return nil }
        let first = Int(rg[r * 4]), end = r + 1 < nR ? Int(rg[(r + 1) * 4]) : triangleCount
        func v(_ i: UInt32) -> SIMD3<Double> { let k = Int(i) * 3; return SIMD3(Double(pos[k]), Double(pos[k + 1]), Double(pos[k + 2])) }
        var best: (t: Double, tri: Int, u: Double, w: Double, gn: SIMD3<Double>)?
        for t in first ..< end {
            let a = v(idx[t * 3]), e1 = v(idx[t * 3 + 1]) - a, e2 = v(idx[t * 3 + 2]) - a
            let pv = simd_cross(d, e2), det = simd_dot(e1, pv)
            if abs(det) < 1e-12 { continue }
            let inv = 1 / det, tv = o - a, u = simd_dot(tv, pv) * inv
            if u < 0 || u > 1 { continue }
            let q = simd_cross(tv, e1), w = simd_dot(d, q) * inv
            if w < 0 || u + w > 1 { continue }
            let tt = simd_dot(e2, q) * inv
            if tt > 1e-6 && tt < (best?.t ?? .infinity) { best = (tt, t, u, w, simd_cross(e1, e2)) }
        }
        guard let b = best else { return nil }
        var nrm = b.gn
        if let nb = buf["leanNrm"] {
            let nf = nb.contents().bindMemory(to: Float.self, capacity: nb.length / 4), off = Int(rg[r * 4 + 2])
            let flat = rg[r * 4 + 1] & 0x4000_0000 != 0
            func sn(_ c: Int) -> SIMD3<Double> {
                let k = ((flat ? b.tri : Int(idx[b.tri * 3 + c])) + off) * 3
                guard k + 2 < nb.length / 4 else { return .zero }
                return SIMD3(Double(nf[k]), Double(nf[k + 1]), Double(nf[k + 2]))
            }
            let s = sn(0) * (1 - b.u - b.w) + sn(1) * b.u + sn(2) * b.w
            if simd_length(s) > 1e-9 { nrm = s }
        }
        nrm = simd_normalize(nrm)
        if simd_dot(nrm, d) > 0 { nrm = -nrm }
        var uv: SIMD2<Double>?
        if rg[r * 4 + 1] & 0x8000_0000 != 0, let ub = buf["leanUV"] {
            let u32 = ub.contents().bindMemory(to: UInt32.self, capacity: ub.length / 4)
            func t(_ c: Int) -> SIMD2<Double> {
                let k = Int(idx[b.tri * 3 + c]); guard k < ub.length / 4 else { return .zero }
                let w = u32[k]
                return SIMD2(Double(Half.float(UInt16(w & 0xffff))), Double(Half.float(UInt16(w >> 16))))
            }
            uv = t(0) * (1 - b.u - b.w) + t(1) * b.u + t(2) * b.w
        }
        return (b.t, nrm, uv)
    }

    /// A shared-storage texture with every level written; a 2D array's level data holds its layers in order.
    static func makeTexture(_ dev: MTLDevice, _ name: String, _ fmt: MTLPixelFormat, _ type: MTLTextureType, _ w: Int, _ h: Int,
                            _ levels: [Data], bpp: Int, layers: Int = 1) throws -> MTLTexture {
        let td = MTLTextureDescriptor()
        td.pixelFormat = fmt; td.textureType = type; td.width = w; td.height = h
        if type == .type2DArray { td.arrayLength = layers } else if type == .type3D { td.depth = layers }
        td.mipmapLevelCount = levels.count; td.storageMode = GPUStorage.textureMode(dev)
        // an sRGB array also gets a linear view (matData: the maps are data)
        td.usage = fmt == .rgba8Unorm_srgb ? [.shaderRead, .pixelFormatView] : .shaderRead
        guard let t = dev.makeTexture(descriptor: td) else { throw GPUError.allocation(name) }
        let slices = type == .type2DArray ? layers : 1
        for (m, data) in levels.enumerated() {
            let lw = max(1, w >> m), lh = max(1, h >> m), n = lw * lh * bpp, ld = type == .type3D ? layers : 1
            guard data.count >= n * slices * ld else { throw GPUError.allocation("\(name) mip \(m): \(data.count) B") }
            try data.withUnsafeBytes {
                for sl in 0 ..< slices {
                    try GPUStorage.write(t, region: MTLRegionMake3D(0, 0, 0, lw, lh, ld), level: m, slice: sl,
                                         bytes: $0.baseAddress! + sl * n, bytesPerRow: lw * bpp, bytesPerImage: n)
                }
            }
        }
        return t
    }

    /// Rows packed at load; rows baseMaterialRows ..< baseMaterialRows + partCount are spare.
    private(set) var baseMaterialRows = 0
    var materialRowCapacity: Int { baseMaterialRows + partCount }
    /// The row a part's anchored print renders through (PrintAnchor).
    func printAnchorRow(_ part: Int) -> Int { baseMaterialRows + partCount + part }

    /// Rewrites one 52-float material row in place (shared storage) and re-derives the filter bits, which read
    /// phantom and medium fields. As with setPartWord, the caller restarts accumulation.
    func writeMaterialRow(_ row: Int, _ f: [Float]) {
        guard let b = buf["mats"], row >= 0, f.count == MaterialPack.stride, (row + 1) * MaterialPack.stride * 4 <= b.length else { return }
        f.withUnsafeBytes { _ = memcpy(b.contents() + row * MaterialPack.stride * 4, $0.baseAddress!, MaterialPack.stride * 4) }
        refreshFilterBits()
    }

    /// One 52-float material row as the GPU holds it.
    func materialRow(_ row: Int) -> [Float] {
        guard let b = buf["mats"], row >= 0, (row + 1) * MaterialPack.stride * 4 <= b.length else { return [] }
        return Array(UnsafeBufferPointer(start: (b.contents() + row * MaterialPack.stride * 4).assumingMemoryBound(to: Float.self), count: MaterialPack.stride))
    }

    private func refreshFilterBits() {
        guard let b = buf["partMats"] else { return }
        filterBits = filterBits(partMats: Data(bytes: b.contents(), count: logical["partMats"] ?? b.length))
    }

    /// The filter bits this scene's mats and volInfo give with `pm` as its partMats; bit 3: the scene holds spheres.
    func filterBits(partMats pm: Data) -> UInt32 {
        filterBits(partMats: pm, mats: Data(bytes: buf["mats"]!.contents(), count: logical["mats"]!))
    }

    /// The filter bits with `pm` as partMats and `mats` as the material rows.
    func filterBits(partMats pm: Data, mats: Data) -> UInt32 {
        let vol = Data(bytes: buf["volInfo"]!.contents(), count: logical["volInfo"]!)
        return Self.filterBits(parts: ownedParts, partMats: pm, mats: mats, volInfo: vol) | (sphereCount > 0 ? 8 : 0)
    }

    /// Every material row the mats buffer holds (the loaded rows and the spare ones), as the GPU holds them.
    var materialsData: Data {
        guard let b = buf["mats"] else { return Data() }
        return Data(bytes: b.contents(), count: b.length / (MaterialPack.stride * 4) * MaterialPack.stride * 4)
    }

    /// The rows the mats buffer has room for; a lens's added rows start here.
    var materialRowsAllocated: Int { (buf["mats"]?.length ?? 0) / (MaterialPack.stride * 4) }

    /// partMats as the GPU holds it.
    var partMatsData: Data {
        guard let b = buf["partMats"] else { return Data() }
        return Data(bytes: b.contents(), count: logical["partMats"] ?? b.length)
    }

    /// One part's partMats word (material row, bit 31 hidden).
    func partWord(_ part: Int) -> UInt32 {
        guard let b = buf["partMats"], part >= 0, (part + 1) * 4 <= b.length else { return 0 }
        return b.contents().load(fromByteOffset: part * 4, as: UInt32.self)
    }

    /// Writes one part's partMats word in place (the buffer is shared storage) and re-derives the filter
    /// bits, which depend on the row it names. A frame already in flight may read either word; the
    /// caller restarts accumulation, and the next frame (spp 0) overwrites what that one wrote.
    func setPartWord(_ part: Int, _ word: UInt32) {
        guard let b = buf["partMats"], part >= 0, (part + 1) * 4 <= b.length else { return }
        b.contents().storeBytes(of: word, toByteOffset: part * 4, as: UInt32.self)
        refreshFilterBits()
    }

    /// NativeTrace's filter bits for u.backdrop.y. Bit 0: a part that owns triangles is hidden.
    /// Bit 1: such a part is phantom (mats f40) or a field medium (kind 6, structure > 0.5, named by volInfo.dims.w).
    static func filterBits(parts: Set<UInt32>, partMats: Data, mats: Data, volInfo: Data) -> UInt32 {
        let pm = partMats.withUnsafeBytes { Array($0.bindMemory(to: UInt32.self)) }
        let mf = mats.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        let fieldPart = volInfo.withUnsafeBytes { $0.load(fromByteOffset: 28, as: Float.self) }
        var bits: UInt32 = 0
        for p in parts where Int(p) < pm.count {
            let w = pm[Int(p)]
            if w & 0x8000_0000 != 0 { bits |= 1 }
            let o = Int(w & 0x7fff_ffff) * 52
            guard o + 52 <= mf.count else { continue }
            if mf[o + 40] > 0.5 { bits |= 2 }
            if mf[o + 14] > 5.5 && mf[o + 14] < 6.5 && mf[o + 15] > 0.5 && fieldPart >= 0 && UInt32(fieldPart) == p { bits |= 2 }
        }
        return bits
    }
}

/// A viewport's accumulation: accum (Σrgb, Σ1 per pixel; a frame with u.spp 0 overwrites, which is
/// the reset), idBuf, and the presented image, all at the current trace resolution.
final class LiveRenderer: @unchecked Sendable {
    let k: Kernels
    let scene: GPUScene
    private var base: [UInt32]
    /// The words of light `i` as bound: position and radius, normal and pattern (a script reads them).
    func lightWords(_ i: Int) -> [Float] { (0 ..< 8).map { Float(bitPattern: base[48 + i * 16 + $0]) } }
    private(set) var width = 0, height = 0
    private(set) var accum: MTLBuffer?
    private(set) var idBuf: MTLBuffer?
    private(set) var image: MTLTexture?
    var aperture: Double, focusBias: Double, focusAbs: Double?
    /// The photo behind the model; with its picture loaded the photo form traces and presents (photoShown).
    var photo: PhotoRecord? {
        didSet {
            guard photo != oldValue else { return }
            let was = photoImage != nil
            photoImage = photo.flatMap { p in p.on ? PhotoImage.load(p.url, device: k.ctx.device) : nil }
            photoPipes = photoImage == nil ? nil : try? k.photo()
            if was != photoShown { accum = nil }   // the next frame makes the second block, or gives it back
        }
    }
    private var photoImage: PhotoImage?
    private var photoPipes: Kernels.Photo?
    private let photoBlocks = PhotoBlocks()
    /// Where the photo's frame lies in the picture being made; a renderer showing a crop of the stage (the lens) sets it.
    var photoPlace: PhotoPlacement?
    var photoShown: Bool { photoImage != nil && photoPipes != nil }
    /// Blocks of accum: the model's light and, with a photo, its share; else the Filigrana classes.
    var accumBlocks: Int { photoShown ? 2 : scene.accumBlocks }
    /// Blocks of idBuf, accumLights and a layer like them.
    var layerBlocks: Int { photoShown ? 1 : scene.accumBlocks }
    /// The image style the present pass grades with (binding 5); a change re-presents.
    var style = ImageStyle()
    /// The lens presents a crop of the stage: its picture takes no vignette of its own.
    var styleVignettes = true
    /// u.selPart: the present pass outlines this part (the Floor never); -1 is none.
    var selectedPart: Int = -1
    /// The viewport's height in points (Viewport sets it each frame): the cage's line width is in these.
    var viewHeightPoints: Double = 0
    /// The present draws the Filigrana lines (the stage's renderer; not the lens or a swatch).
    var drawsCage = true
    /// The Light Rig as the trace samples it, and the bounds its lights are placed against.
    private(set) var lights: [SceneLight] = []
    /// The glowing parts registered as area lights (EmitterLights), traced after `lights` as one rig.
    private(set) var emitters: [SceneLight] = []
    /// What the kernel samples: the file's lights, then the emitters, at most the kernel's 16.
    var rigLights: [SceneLight] { emitters.isEmpty ? lights : Array((lights + emitters).prefix(LightRig.kernelMax)) }
    private(set) var lightBounds = LightRig.Bounds.fallback
    /// The imports' uids in part order (nil where a part has none): how a light's aim finds its part.
    var partUids: [String?] = []
    /// The centers of the parts the lights aim at, as the scene shows them.
    private(set) var aimPoints: [String: SIMD3<Double>] = [:]
    /// Film seconds the breakup drift and spin are evaluated at (rtUploadLights(t)).
    private(set) var lightTime = 0.0
    /// One w·h layer per sampled light (accumLights), and color × intensity per light (lightMix).
    private(set) var accumLights: MTLBuffer?
    private(set) var lightMix: MTLBuffer
    /// The track loudness the mix was last written with (nil: the lights' own intensities).
    private(set) var mixEnvelope: Double?
    /// Lights the trace samples this frame: every light, up to the kernel's 8, while their layers fit in one buffer.
    private(set) var activeLights = 0

    init(_ k: Kernels, scene: GPUScene, prepared: PreparedScene) {
        self.k = k; self.scene = scene
        base = prepared.shade.uniforms(frame: 0, spp: 0).withUnsafeBytes { Array($0.bindMemory(to: UInt32.self)) }
        aperture = prepared.aperture; focusBias = prepared.focusBias; focusAbs = prepared.focusAbs
        style = prepared.style
        lightMix = k.ctx.device.makeBuffer(length: 16 * LightRig.kernelMax, options: .storageModeShared)!
        emitters = prepared.shade.emitLights
        aimPoints = prepared.shade.aimPoints
        setLights(prepared.shade.lights, bounds: prepared.shade.subjectBounds)
    }

    /// A second accumulation over the same scene (the lens): its own targets, the stage renderer's look.
    init(sharing m: LiveRenderer) {
        k = m.k; scene = m.scene; base = m.base
        drawsCage = false   // the lens's square is an off-axis frustum the overlay's camera does not model
        aperture = m.aperture; focusBias = m.focusBias; focusAbs = m.focusAbs
        styleVignettes = false
        lightMix = k.ctx.device.makeBuffer(length: 16 * LightRig.kernelMax, options: .storageModeShared)!
        adopt(m)
        photo = m.photo
    }

    /// Takes `m`'s uniform words (environment, exposure, background, lights) and light mix.
    func adopt(_ m: LiveRenderer) {
        base = m.base
        aperture = m.aperture; focusBias = m.focusBias; focusAbs = m.focusAbs
        style = m.style
        photo = m.photo
        emitters = m.emitters
        partUids = m.partUids; aimPoints = m.aimPoints
        setLights(m.lights, bounds: m.lightBounds, time: m.lightTime)
    }

    /// Buffers and textures bound in place of the scene's (by kernel binding name), with the logical sizes the
    /// kernel's bounds checks read, and the filter bits that go with them.
    var bufferOverrides: [String: (buffer: MTLBuffer, logical: Int)] = [:]
    var textureOverrides: [String: MTLTexture] = [:]
    var filterBitsOverride: UInt32?

    /// The most layers one buffer may hold: Metal's own buffer limit (the web clamps to one binding's 4 GiB).
    var lightBufferLimit: Int { k.ctx.device.maxBufferLength }

    /// Places the rig: the uniform words (lights, numLights, lightK) and the mix; the layers are reallocated when the
    /// count sampled changes. A placement change needs a restart; the caller decides (Viewport.materialChanged).
    func setLights(_ ls: [SceneLight], bounds b: LightRig.Bounds, time t: Double = 0) {
        lights = ls; lightBounds = b; lightTime = t
        refreshLightWords()
        setMix(ls)
    }

    /// Each aimed-at part's center where it shows now (moved, exploded, posed). Before the uids are known, what the
    /// load computed stands.
    private func shownAims() -> [String: SIMD3<Double>] {
        guard !partUids.isEmpty, !(Document.mutated("aimStays") && !aimPoints.isEmpty) else { return aimPoints }
        var out: [String: SIMD3<Double>] = [:]
        for u in lights.compactMap(\.aim) {
            guard let i = partUids.firstIndex(of: u), i != scene.groundPart, i < scene.partCount, let b = scene.shownBounds(part: i) else { continue }
            out[u] = (SIMD3(Double(b.mn[0]), Double(b.mn[1]), Double(b.mn[2])) + SIMD3(Double(b.mx[0]), Double(b.mx[1]), Double(b.mx[2]))) / 2
        }
        return out
    }

    /// The geometry may have changed: the lights turn to where their parts are now. The caller restarts accumulation.
    func refreshAim() {
        guard lights.contains(where: { $0.aim != nil }), shownAims() != aimPoints else { return }
        refreshLightWords()
    }

    /// The glowing parts' faces (EmitterLights) as the scene shows them now; the caller restarts accumulation.
    func setEmitters(_ e: [SceneLight]) {
        emitters = e
        refreshLightWords()
        setMix(lights, envelope: mixEnvelope)
    }

    /// Color, intensity and on/off: the present pass's mix only (rtLightMixChanged). lightK follows in the uniforms.
    func setMix(_ ls: [SceneLight], envelope: Double? = nil) {
        lights = ls
        mixEnvelope = envelope
        let rig = rigLights
        let f = LightRig.mix(rig, envelope: envelope)
        f.withUnsafeBytes { _ = memcpy(lightMix.contents(), $0.baseAddress!, min($0.count, lightMix.length)) }
        let kk = LightRig.lightK(rig)
        for i in 0 ..< LightRig.kernelMax { base[i < 8 ? 180 + i : 320 + (i - 8)] = kk[i].bitPattern }
    }

    private func refreshLightWords() {
        let rig = rigLights
        let n = min(rig.count, LightRig.kernelMax)
        activeLights = width > 0 ? LightRig.fit(width: width, height: height, count: n, limit: lightBufferLimit / layerBlocks) : n
        aimPoints = shownAims()
        LightRig.write(rig, active: activeLights, bounds: lightBounds, time: lightTime, aims: aimPoints, into: &base)
        let need = max(width * height, 1) * 16 * max(activeLights, 1) * layerBlocks
        if activeLights == 0 { accumLights = nil }
        else if accumLights == nil || accumLights!.length != need {
            accumLights = k.ctx.device.makeBuffer(length: need, options: .storageModePrivate)
        }
    }

    var exposure: Float { Float(bitPattern: base[29]) }

    /// A float uniform word of the look (exposure 29, denoise 36, bloom 38–40, chromatic aberration 41–42, spectral
    /// dispersion 44), as the next frame binds it; the caller restarts or re-presents.
    func lookWord(_ i: Int) -> Float { Float(bitPattern: base[i]) }
    func setLookWord(_ i: Int, _ v: Float) { base[i] = v.bitPattern }
    /// u.maxBounces (an integer word).
    var bounces: Int { Int(base[15]) }
    func setBounces(_ n: Int) { base[15] = UInt32(max(1, n)) }

    /// u.bgColor and the white-floor flag (u[176]); the caller restarts accumulation.
    func setBackground(_ c: [Double], whiteFloor: Bool) {
        for i in 0 ..< 3 { base[24 + i] = Float(i < c.count ? c[i] : 1).bitPattern }
        base[176] = Float(whiteFloor ? 1 : 0).bitPattern
    }

    /// Rewrites the environment's uniform words; the caller restarts accumulation.
    func setEnvironment(_ e: EnvironmentState, cdfWidth cw: Int, cdfHeight ch: Int) { e.write(into: &base, cdfWidth: cw, cdfHeight: ch) }
    /// The environment words as the next frame binds them (u[18…33]).
    var environmentWords: [UInt32] { [18, 19, 20, 21, 22, 30, 31, 33].map { base[$0] } }

    /// Reallocates the targets when the size changes; returns true when it did (the caller restarts at spp 0).
    func ensureTargets(width w: Int, height h: Int) -> Bool {
        if w == width && h == height && accum != nil { return false }
        let dev = k.ctx.device
        accum = dev.makeBuffer(length: w * h * 16 * accumBlocks, options: .storageModePrivate)
        idBuf = dev.makeBuffer(length: w * h * 4 * layerBlocks, options: .storageModeShared)   // read back by picking (block 0: the paths that saw the cage)
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: Kernels.format, width: w, height: h, mipmapped: false)
        td.usage = [.renderTarget, .shaderRead]; td.storageMode = GPUStorage.textureMode(dev)
        image = dev.makeTexture(descriptor: td)
        width = w; height = h
        refreshLightWords()
        return true
    }

    /// The 1312 B uniform block for one frame: the scene's packed look with the live camera, size and counters.
    /// The view frame (ViewFrame): the live view is the frame's projection widened to the view, its axis slid to the
    /// view's center. Nil traces the camera's own field over the whole view.
    var viewFrame: ViewFrame?

    func uniform(camera c: OrbitCamera, frame: UInt32, spp: Float) -> [UInt32] {
        let t = tan(c.fovDegrees * Double.pi / 360)
        if photoShown, let vf = viewFrame {
            let s = Double(width) / Double(vf.view.width)
            photoPlace = PhotoPlacement(camera: c, tanFov: t, cx: Double(vf.rect.midX) * s, cy: Double(vf.view.height - vf.rect.midY) * s,
                                        fh: Double(vf.rect.height) * s, aspect: Double(vf.rect.width / vf.rect.height))
        } else {
            photoPlace = .whole(c, tanFov: t, width: width, height: height)
        }
        guard let vf = viewFrame else {
            return uniform(camera: c, width: width, height: height, tanFov: t, forwardShift: 0, frame: frame, spp: spp, selected: selectedPart)
        }
        let o = vf.axisOffset(t)
        return uniform(camera: c, width: width, height: height, tanFov: vf.viewTan(t), forwardShift: o.y, rightShift: o.x,
                       frame: frame, spp: spp, selected: selectedPart)
    }

    /// The uniform block for a frame of `width` × `height` whose vertical half-extent at unit depth is `tanFov`,
    /// its forward vector moved by `forwardShift` along the camera's up (an off-axis frustum: a band of a taller
    /// frame, with the kernel's focal plane kept square to the unshifted axis).
    /// `rightShift` moves it along the camera's right as well (the lens's square, anywhere on the stage).
    /// The words the camera and frame are written over, as they stand now (a still takes them once, at its start).
    var baseWords: [UInt32] { base }

    func uniform(camera c: OrbitCamera, width w: Int, height h: Int, tanFov: Double, forwardShift: Double, rightShift: Double = 0,
                 frame: UInt32, spp: Float, selected: Int, over words: [UInt32]? = nil, photo: Bool = true) -> [UInt32] {
        var u = words ?? base
        func f(_ i: Int, _ v: Double) { u[i] = Float(v).bitPattern }
        let b = c.basis
        var fwd = b.forward + b.up * forwardShift + b.right * rightShift
        if c.shift != .zero { let s = c.shiftTan; fwd += b.right * s.x + b.up * s.y }
        f(0, c.position.x); f(1, c.position.y); f(2, c.position.z)
        f(3, tanFov)
        f(4, b.right.x); f(5, b.right.y); f(6, b.right.z); f(7, Double(w) / Double(max(h, 1)))
        f(8, b.up.x); f(9, b.up.y); f(10, b.up.z)
        f(12, fwd.x); f(13, fwd.y); f(14, fwd.z)
        u[11] = frame
        u[27] = UInt32(bitPattern: Int32(clamping: selected))
        u[16] = UInt32(w); u[17] = UInt32(h)
        u[28] = spp.bitPattern
        let d = max(0.1, c.distance)
        f(34, aperture * max(1, d / 3.3))
        f(35, aperture > 0 ? (focusAbs ?? d * (1 + focusBias)) : 0)
        writeBackdrop(&u, bits: (filterBitsOverride ?? scene.filterBits) | (scene.paintActive ? 4 : 0), photo: photo)   // u.backdrop.y: filter bits, paint bit 2
        return u
    }

    /// The scene's backdrop words and, over a photo, its floor: flat and white, showing only as the model's shadow. A
    /// photo keeps one block for the model, so a Filigrana cage below opacity 1 is left out path by path in the tracer.
    func writeBackdrop(_ u: inout [UInt32], bits: UInt32, photo: Bool) {
        scene.writeBackdrop(&u, bits: bits)
        guard photo && photoShown else { return }
        u[20] = 1
        u[176] = Float(1).bitPattern
        u[178] = 0
    }

    /// What the photo's blocks are built from, for a frame traced with the words `u`.
    func photoInputs(_ u: [UInt32]) -> PhotoBlocks.Inputs? {
        guard photoShown, let p = photo, let image = photoImage else { return nil }
        func f(_ i: Int) -> Double { Double(Float(bitPattern: u[i])) }
        let mix = lightMix.contents().assumingMemoryBound(to: Float.self)
        return PhotoBlocks.Inputs(record: p, image: image, trueColor: style.trueColor, studio: scene.studio,
                                  studioKey: "\(ObjectIdentifier(scene).hashValue).\(scene.studioVersion)",
                                  envRot: f(18), envIntensity: f(19), envHeight: f(33), lensRadius: f(34), focusDistance: f(35), groundY: f(23),
                                  mix: Array(UnsafeBufferPointer(start: mix, count: min(64, lightMix.length / 4))),
                                  cageOut: scene.filiSplit ? 1 - scene.filiOpacity : 0)
    }

    /// Region render (Mac only): trace pixels x0..<x1, y0..<y1 (row 0 at the top) and nothing else; nil is the frame.
    var region: (x0: Int, y0: Int, x1: Int, y1: Int)? {
        get { Document.mutated("regionIgnored") ? nil : storedRegion }
        set { storedRegion = newValue }
    }
    private var storedRegion: (x0: Int, y0: Int, x1: Int, y1: Int)?

    func encodeTrace(_ cb: MTLCommandBuffer, _ u: [UInt32]) {
        guard let enc = cb.makeComputeCommandEncoder(), let accum, let idBuf else { return }
        var u = u
        var box: [UInt32] = [0, .max, .max, 0]
        if let g = region {
            box = [UInt32(g.x0), UInt32(g.x1), UInt32(g.y1), 0]
            u[37] = Float(g.y0).bitPattern   // u.rowOff: the box's first row
        }
        var pipe: MTLComputePipelineState = scene.tracePipe, s = k.slots
        var photoBind: (light: MTLBuffer, place: MTLBuffer, image: PhotoImage)?
        if let pp = photoPipes, let inputs = photoInputs(u), let at = photoPlace, let image = photoImage,
           let l = photoBlocks.light(inputs, device: k.ctx.device), let p = photoBlocks.place(inputs, at, device: k.ctx.device) {
            pipe = scene.subAccels.isEmpty ? pp.trace : (try? k.photoTraceInstanced(pp)) ?? pp.trace
            s = pp.slots
            photoBind = (l, p, image)
        }
        enc.setComputePipelineState(pipe)
        for (name, slot) in s.buffer {
            switch name {
            case "u": u.withUnsafeBytes { enc.setBytes($0.baseAddress!, length: 1312, index: slot) }
            case "nodes": if let a = scene.accel { enc.setAccelerationStructure(a, bufferIndex: slot) } else if let b = scene.buf[name] { enc.setBuffer(b, offset: 0, index: slot) }
            case "sphAS": if let a = scene.sphAccel { enc.setAccelerationStructure(a, bufferIndex: slot) }
            case "accum": enc.setBuffer(accum, offset: 0, index: slot)
            case "idBuf": enc.setBuffer(idBuf, offset: 0, index: slot)
            case "accumLights": enc.setBuffer(accumLights ?? scene.buf[name]!, offset: 0, index: slot)
            case "regionBox": box.withUnsafeBytes { enc.setBytes($0.baseAddress!, length: 16, index: slot) }
            case "ph": enc.setBuffer(photoBind?.light, offset: 0, index: slot)
            case "pl": enc.setBuffer(photoBind?.place, offset: 0, index: slot)
            default: if let b = bufferOverrides[name]?.buffer ?? scene.buf[name] { enc.setBuffer(b, offset: 0, index: slot) }
            }
        }
        if let a = scene.accel { enc.useResource(a, usage: .read) }
        for a in scene.subAccels { enc.useResource(a, usage: .read) }
        if let a = scene.sphAccel { enc.useResource(a, usage: .read) }
        for (name, slot) in s.texture { if let t = name == "roomTex" ? photoBind?.image.texture : textureOverrides[name] ?? scene.tex[name] { enc.setTexture(t, index: slot) } }
        for (name, slot) in s.sampler { if let x = name == "roomSamp" ? k.photoSampler : scene.samp[name] { enc.setSamplerState(x, index: slot) } }
        var sizes: [UInt32] = s.sizeFields.map { fld in
            switch fld.name {
            case "accum": return UInt32(clamping: accum.length)
            case "idBuf": return UInt32(clamping: idBuf.length)
            case "accumLights": return UInt32(clamping: accumLights?.length ?? 16)
            default: return UInt32(clamping: bufferOverrides[fld.name]?.logical ?? scene.logical[fld.name] ?? 0)
            }
        }
        if s.sizesSlot >= 0 { enc.setBytes(&sizes, length: max(sizes.count, 1) * 4, index: s.sizesSlot) }
        let gw = region.map { $0.x1 - $0.x0 } ?? width, gh = region.map { $0.y1 - $0.y0 } ?? height
        enc.dispatchThreadgroups(MTLSize(width: (max(1, gw) + 7) / 8, height: (max(1, gh) + 7) / 8, depth: 1),
                                 threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
        enc.endEncoding()
    }

    /// The part under trace pixel (x, y), row 0 at the top, from idBuf (part + 1, 0 = nothing), as
    /// written by the last frame traced at spp 0; -1 for none.
    func part(atPixel x: Int, _ y: Int) -> Int {
        guard let idBuf, x >= 0, y >= 0, x < width, y < height else { return -1 }
        let id = idBuf.contents().load(fromByteOffset: (y * width + x) * 4, as: UInt32.self)
        return id == 0 || Int(id) > scene.partCount ? -1 : Int(id) - 1
    }

    /// idBuf as written (part + 1 per pixel, row 0 at the top).
    func idSnapshot() -> [UInt32] {
        guard let idBuf else { return [] }
        return Array(UnsafeBufferPointer(start: idBuf.contents().assumingMemoryBound(to: UInt32.self), count: width * height))
    }

    /// The presented image's bytes (bgra8, display-referred, row 0 at the top).
    func imageBytes() -> [UInt8]? {
        guard let image else { return nil }
        var px = [UInt8](repeating: 0, count: image.width * image.height * 4)
        guard (try? GPUStorage.read(image, region: MTLRegionMake2D(0, 0, image.width, image.height), into: &px, bytesPerRow: image.width * 4)) != nil else { return nil }
        return px
    }

    /// The presented image's mean gray (0…1, (r + g + b) / 3) over pixel rects (row 0 at the top), clipped to the image.
    func meanGray(_ rects: [CGRect]) -> Double? {
        guard let image else { return nil }
        var sum = 0.0, n = 0
        for r in rects {
            let x0 = max(0, Int(r.minX)), y0 = max(0, Int(r.minY)), x1 = min(image.width, Int(r.maxX)), y1 = min(image.height, Int(r.maxY))
            guard x1 > x0, y1 > y0 else { continue }
            var px = [UInt8](repeating: 0, count: (x1 - x0) * (y1 - y0) * 4)
            try? GPUStorage.read(image, region: MTLRegionMake2D(x0, y0, x1 - x0, y1 - y0), into: &px, bytesPerRow: (x1 - x0) * 4)
            for i in stride(from: 0, to: px.count, by: 4) { sum += Double(px[i]) + Double(px[i + 1]) + Double(px[i + 2]) }
            n += (x1 - x0) * (y1 - y0)
        }
        return n > 0 ? sum / (Double(n) * 765) : nil
    }

    /// present.metal bindings: u 0, accum 1, idBuf 2, accumLights 3, lightMix 4, style 5, buffer sizes 30.
    /// The frame outside a region as it was presented when the box was drawn (freezeImage); nil without a region.
    private var frozenImage: MTLTexture?

    /// Presents the whole frame from `u` and keeps that picture: a region's outside shows it unchanged, since the
    /// present's filters (preview denoise, bloom) would otherwise read the box's growing samples across its edge.
    func freezeImage(_ cb: MTLCommandBuffer, _ u: [UInt32]) {
        encodePresent(cb, u, scissor: nil)
        guard let image else { return }
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: image.pixelFormat, width: image.width, height: image.height, mipmapped: false)
        td.usage = [.shaderRead]; td.storageMode = .private
        frozenImage = k.ctx.device.makeTexture(descriptor: td)
        if let f = frozenImage, let b = cb.makeBlitCommandEncoder() { b.copy(from: image, to: f); b.endEncoding() }
    }

    /// With a region: the frozen frame, and the box presented over it at u.spp. Without: the frame.
    func encodePresent(_ cb: MTLCommandBuffer, _ u: [UInt32], outsideSpp: Int? = nil) {
        guard let g = region, outsideSpp != nil, let f = frozenImage, let image, f.width == image.width, f.height == image.height else {
            if region == nil { frozenImage = nil }
            encodePresent(cb, u, scissor: nil); return
        }
        if let b = cb.makeBlitCommandEncoder() { b.copy(from: f, to: image); b.endEncoding() }
        encodePresent(cb, u, scissor: MTLScissorRect(x: g.x0, y: g.y0, width: g.x1 - g.x0, height: g.y1 - g.y0))
    }

    /// The preview's denoise left out of what is presented; the look's own setting stays.
    var presentsRaw = false
    /// Whether the present pass still smooths the picture at `spp` samples: its denoise fades out by 256 (present.metal).
    func smooths(at spp: Int) -> Bool { lookWord(36) > 0 && spp > 0 && spp < 256 }

    private func encodePresent(_ cb: MTLCommandBuffer, _ u: [UInt32], scissor: MTLScissorRect?) {
        guard let image, let accum, let idBuf else { return }
        var u = u
        if presentsRaw { u[36] = Float(0).bitPattern }
        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = image; rp.colorAttachments[0].loadAction = scissor == nil ? .dontCare : .load
        rp.colorAttachments[0].storeAction = .store
        guard let enc = cb.makeRenderCommandEncoder(descriptor: rp) else { return }
        if let scissor { enc.setScissorRect(scissor) }
        var photoSizes: [UInt32] = []
        if let pp = photoPipes, let inputs = photoInputs(u), let at = photoPlace, let image = photoImage,
           let place = photoBlocks.place(inputs, at, device: k.ctx.device) {
            enc.setRenderPipelineState(pp.present)
            k.bindPhoto(enc, image: image, place: place, raw: accum)
            photoSizes = [UInt32(clamping: accum.length)]
        } else {
            enc.setRenderPipelineState(Float(bitPattern: u[41]) > 0 ? k.presentCA : k.present)
        }
        u.withUnsafeBytes { enc.setFragmentBytes($0.baseAddress!, length: 1312, index: 0) }
        enc.setFragmentBuffer(accum, offset: 0, index: 1)
        enc.setFragmentBuffer(idBuf, offset: 0, index: 2)
        let al = accumLights ?? scene.buf["accumLights"]!
        enc.setFragmentBuffer(al, offset: 0, index: 3)
        enc.setFragmentBuffer(lightMix, offset: 0, index: 4)
        var st = style.block(vignette: styleVignettes ? nil : 0)
        enc.setFragmentBytes(&st, length: 32, index: 5)
        var sizes: [UInt32] = [UInt32(clamping: accum.length), UInt32(clamping: idBuf.length), UInt32(clamping: al.length), UInt32(clamping: lightMix.length)] + photoSizes
        enc.setFragmentBytes(&sizes, length: sizes.count * 4, index: 30)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        if drawsCage, let fl = scene.filiLines, let pl = try? k.filiPipe(format: image.pixelFormat, instanced: !scene.subAccels.isEmpty) {
            fl.encode(enc, pipeline: pl, scene: scene, camera: FiliLines.Camera(uniform: u), width: image.width, height: image.height,
                      scale: Float(Double(image.height) / max(1, viewHeightPoints > 0 ? viewHeightPoints : Double(image.height))))
        }
        enc.endEncoding()
    }

    func encodeBlit(_ cb: MTLCommandBuffer, to pass: MTLRenderPassDescriptor) {
        guard let image, let enc = cb.makeRenderCommandEncoder(descriptor: pass) else { return }
        enc.setRenderPipelineState(k.blit)
        enc.setFragmentTexture(image, index: 0)
        enc.setFragmentSamplerState(k.blitSampler, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
    }

    /// The presented image (display-referred sRGB bytes, what the viewport shows) as linear float RGBA,
    /// row 0 at the top, for RendreGPU's PNG writer: its sRGB encode of these values returns the same bytes.
    func imageLinearRGBA() -> [Float]? {
        guard let image else { return nil }
        let w = image.width, h = image.height
        var px = [UInt8](repeating: 0, count: w * h * 4)
        try? GPUStorage.read(image, region: MTLRegionMake2D(0, 0, w, h), into: &px, bytesPerRow: w * 4)
        var lut = [Float](repeating: 0, count: 256)
        for i in 0 ..< 256 { let v = Float(i) / 255; lut[i] = v <= 0.04045 ? v / 12.92 : powf((v + 0.055) / 1.055, 2.4) }
        var out = [Float](repeating: 1, count: w * h * 4)
        for i in 0 ..< w * h {   // bgra → rgba
            out[i * 4] = lut[Int(px[i * 4 + 2])]; out[i * 4 + 1] = lut[Int(px[i * 4 + 1])]; out[i * 4 + 2] = lut[Int(px[i * 4])]
        }
        return out
    }
}
