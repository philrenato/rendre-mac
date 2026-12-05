import Foundation
import Metal

/// Every input of the `trace` kernel as bytes, in the web's layouts.
/// Filled from RendreScene's GeometryPack + ShadingPack by the callers. NativeTrace empties the
/// geometry buffers once they are uploaded, so a 4.5M-triangle scene is not held twice.
public final class TraceScene {
    public var width: Int, height: Int
    public var numLights = 0
    public var tris: Data, norms: Data, partMats: Data, paint: Data
    /// The web BVH (binding 3). Read only by the `.bvh` path.
    public var nodes: Data
    public var mats: Data, envAux: Data, decal: Data, volInfo: Data
    /// rgba16float texels, envWidth × envHeight.
    public var envTex: Data
    public var envWidth: Int, envHeight: Int
    /// rgba8unorm 1×1.
    public var decalTex: Data
    /// decalTex's size (rgba8unorm); 1×1 when no decal is on.
    public var decalWidth = 1, decalHeight = 1
    /// r32float, sdfSize[0] × [1] × [2] (1×1×1 holding 1e9 when no field medium is bound).
    public var sdfTex: Data
    public var sdfSize = [1, 1, 1]
    /// rgba8unorm-srgb, `matTexLayers` layers; level l (matTexSize >> l square) holds every layer in layer order.
    public var matTexLevels: [Data]
    public var matTexSize: Int
    public var matTexLayers: Int
    /// Vertex source of the acceleration structure in place of `tris` (16 B per vertex, xyz used) or,
    /// for `.lean`, of `lean.positions` (12 B per vertex, same indices); nil builds from the kernel's
    /// own. Lets a gate build the structure from different geometry than the kernel shades.
    public var accelVertices: Data?
    /// Indexed geometry for `.lean` (layouts in RendreScene/Geometry/LeanPack.swift); `tris`, `norms`
    /// and `nodes` stay empty, `paint` is empty or 48 B per triangle in original order.
    public var lean: LeanGeometry?

    public init(width: Int, height: Int, tris: Data, norms: Data, partMats: Data, paint: Data, nodes: Data,
                mats: Data, envAux: Data, decal: Data, volInfo: Data, envTex: Data, envWidth: Int, envHeight: Int,
                decalTex: Data, sdfTex: Data, sdfSize: [Int] = [1, 1, 1], matTexLevels: [Data], matTexSize: Int, matTexLayers: Int = 1, decalSize: (Int, Int) = (1, 1)) {
        self.width = width; self.height = height
        self.tris = tris; self.norms = norms; self.partMats = partMats; self.paint = paint; self.nodes = nodes
        self.mats = mats; self.envAux = envAux; self.decal = decal; self.volInfo = volInfo
        self.envTex = envTex; self.envWidth = envWidth; self.envHeight = envHeight
        self.decalTex = decalTex; self.sdfTex = sdfTex; self.sdfSize = sdfSize; self.matTexLevels = matTexLevels; self.matTexSize = matTexSize
        self.matTexLayers = matTexLayers
        (decalWidth, decalHeight) = decalSize
    }
}

/// The buffers of trace_lean's indexed geometry, as RendreScene's LeanPack writes them.
public extension NativeTrace {
    /// trace_lean's regionBox (x0, x1, y1, 0) that traces every pixel.
    static let fullRegion = [UInt32(0), .max, .max, 0].withUnsafeBytes { Data($0) }
}

public struct LeanGeometry {
    public var positions: Data, normals: Data, indices: Data, uv: Data, ranges: Data
    public var triangleCount: Int
    public init(positions: Data, normals: Data, indices: Data, uv: Data, ranges: Data, triangleCount: Int) {
        self.positions = positions; self.normals = normals; self.indices = indices; self.uv = uv; self.ranges = ranges
        self.triangleCount = triangleCount
    }
}

public enum TraceIntersect: Sendable {
    /// kernels/msl/trace.metal: the web's own BVH walk over `nodes`.
    case bvh
    /// kernels/native/trace_rt.metal: Metal's intersector on a primitive acceleration structure.
    case rt
    /// kernels/native/trace_lean.metal: the intersector on indexed geometry (TraceScene.lean),
    /// triangles in original order, the paint buffer bound only when some triangle carries paint.
    case lean
}

/// Where the kernels are read from: the source tree this file is in, unless a bundle names its own folder.
public enum KernelPaths {
    nonisolated(unsafe) public static var directory: URL?
    static var root: URL {
        directory ?? URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("kernels")
    }
}
public var traceRTKernelURL: URL { KernelPaths.root.appendingPathComponent("native/trace_rt.metal") }
public var traceLeanKernelURL: URL { KernelPaths.root.appendingPathComponent("native/trace_lean.metal") }

/// The trace kernel on Metal resources built from a TraceScene: one dispatch of ceil(w/8)×ceil(h/8)
/// 8×8 groups per frame, accumulating as the web does (spp 0 overwrites).
public final class NativeTrace {
    public let mode: TraceIntersect
    public let ctx: GPUContext
    public let width: Int, height: Int
    public let triangleCount: Int
    /// Light layers accumLights holds (TraceScene.numLights).
    public let numLights: Int
    /// Byte size of every resource the kernel reads or writes, by binding name; "accel" is the
    /// compacted acceleration structure.
    public private(set) var residentBytes: [String: Int] = [:]
    public private(set) var accelStats = AccelBuildStats()
    /// Primitive structures the triangles were built as (1 unless split by `leanChunkTriangles`);
    /// with more than one, accelStats.sizeBytes / scratchBytes are the largest range's.
    public private(set) var accelRanges = 1
    /// u.backdrop.y as written for trace_rt (see kernels/native/trace_rt.metal).
    public let filterBits: UInt32
    /// trace_lean only: a paint buffer covering every triangle is bound (u.backdrop.y bit 2).
    public private(set) var paintBound = true
    public var forceFilterBits: UInt32? = nil
    /// trace_lean: triangles per primitive structure. A mesh with more is built as contiguous ranges of
    /// this many under one instance structure (kernel built with LEAN_INSTANCED), so the build's
    /// scratch and uncompacted structure cover one range at a time; one at or under it builds one
    /// primitive structure.
    public static let leanChunkTriangles = 1 << 20
    /// Bytes per triangle one primitive build holds at once (scratch + uncompacted structure),
    /// measured on Dolomite: (866.6 + 788.8) MB / 4,481,684 tris.
    public static let singleBuildBytesPerTriangle = 370
    /// Ranges cost 18–30% per frame (two-level traversal), so a mesh splits only when one build
    /// would hold more than a quarter of the device's recommended working set.
    public static func leanChunk(triangles: Int, device: MTLDevice) -> Int {
        let budget = Int(device.recommendedMaxWorkingSetSize / 4)
        return triangles * singleBuildBytesPerTriangle > budget ? leanChunkTriangles : Int.max
    }
    /// The primitive structures under `accel` when it is an instance structure.
    private var subAccels: [MTLAccelerationStructure] = []

    private let pipe: MTLComputePipelineState
    private let slots: TraceSlots
    private var buf: [String: MTLBuffer] = [:]
    private var tex: [String: MTLTexture] = [:]
    private var samp: [String: MTLSamplerState] = [:]
    private var accel: MTLAccelerationStructure?
    private var sphAccel: MTLAccelerationStructure?
    private var sizes: [UInt32] = []

    /// `leanChunk` overrides `leanChunk(triangles:device:)` for `.lean`.
    /// `prebuilt` is a kernel already compiled for `mode` (not instanced): the check times that compile itself and renders with it.
    public init(_ ctx: GPUContext, scene: TraceScene, mode: TraceIntersect, leanChunk: Int? = nil,
                prebuilt: (pipeline: MTLComputePipelineState, slots: TraceSlots)? = nil) throws {
        self.ctx = ctx; self.mode = mode
        width = scene.width; height = scene.height; numLights = scene.numLights
        if mode == .lean && scene.lean == nil { throw GPUError.allocation("trace_lean needs TraceScene.lean") }
        triangleCount = mode == .lean ? scene.lean!.triangleCount : scene.tris.count / 48
        let chunk = max(1, leanChunk ?? Self.leanChunk(triangles: triangleCount, device: ctx.device))
        let instanced = mode == .lean && triangleCount > chunk
        let dev = ctx.device
        if let pb = prebuilt {
            slots = pb.slots; pipe = pb.pipeline
        } else {
            let url = mode == .rt ? traceRTKernelURL : mode == .lean ? traceLeanKernelURL : traceKernelURL
            let msl = try String(contentsOf: url, encoding: .utf8)
            slots = try TraceSlots(msl: msl)
            let lib = try ctx.makeLibrary(source: instanced ? "#define LEAN_INSTANCED 1\n" + msl : msl,
                                          label: url.deletingPathExtension().lastPathComponent + (instanced ? ".instanced" : ""))
            pipe = try ctx.makePipeline(lib, function: "trace")
        }
        var parts = Set<UInt32>()
        if mode == .lean, let l = scene.lean {
            l.ranges.withUnsafeBytes { p in
                let w = p.bindMemory(to: UInt32.self)
                for r in 0 ..< w.count / 4 { parts.insert(w[r * 4 + 1] & 0x3fff_ffff) }
            }
        } else {
            scene.tris.withUnsafeBytes { p in
                let w = p.bindMemory(to: UInt32.self)
                var last = UInt32.max
                var i = 3
                while i < w.count { let m = w[i]; if m != last { parts.insert(m); last = m }; i += 12 }
            }
        }
        filterBits = Self.filterBits(parts: parts, partMats: scene.partMats, mats: scene.mats, volInfo: scene.volInfo)

        var logical: [String: Int] = [:]
        func upload(_ name: String, _ d: Data) throws {
            let b = try d.withUnsafeBytes { try ctx.makeInputBuffer(bytes: $0.baseAddress, length: d.count, label: name) }
            buf[name] = b; logical[name] = max(d.count, 16); residentBytes[name] = max(d.count, 16)
        }
        func target(_ name: String, _ n: Int) throws {
            buf[name] = try ctx.makeTarget(length: n, label: name)
            logical[name] = n; residentBytes[name] = n
        }
        let np = width * height
        // each geometry buffer is released as soon as it is copied, so the next allocation reuses it
        if mode == .lean {
            try upload("leanPos", scene.lean!.positions); scene.lean!.positions = Data()
            try upload("leanIdx", scene.lean!.indices); scene.lean!.indices = Data()
            try upload("leanNrm", scene.lean!.normals); scene.lean!.normals = Data()
            try upload("leanUV", scene.lean!.uv); scene.lean!.uv = Data()
            try upload("leanParts", scene.lean!.ranges)
        } else {
            try upload("tris", scene.tris); scene.tris = Data()
            try upload("norms", scene.norms); scene.norms = Data()
        }
        if mode == .lean && (scene.paint.count < triangleCount * 48 || allZero(scene.paint)) {
            paintBound = false
            try upload("paintBuf", Data())
        } else {
            try upload("paintBuf", scene.paint)
        }
        scene.paint = Data()
        try upload("partMats", scene.partMats); try upload("mats", scene.mats); try upload("envAux", scene.envAux)
        try upload("decal", scene.decal); try upload("volInfo", scene.volInfo)
        try upload("regionBox", NativeTrace.fullRegion)   // trace_lean's region (Mac only): every pixel
        try target("accum", np * 16); try target("idBuf", np * 4)
        try target("accumLights", np * 16 * max(scene.numLights, 1))
        if mode == .bvh { try upload("nodes", scene.nodes) }
        scene.nodes = Data()
        // trace_lean's spheres: none on this path (a 16 B header with count 0, an empty structure)
        if mode == .lean { try upload("sphBuf", Data(count: 16)); sphAccel = try buildSphereAccel(ctx, boxes: Data(), count: 0) }

        // textures and samplers as the web creates them
        func texture(_ name: String, _ fmt: MTLPixelFormat, _ type: MTLTextureType, _ w: Int, _ h: Int, _ d: Int,
                     _ levels: [Data], bpp: Int) throws {
            let td = MTLTextureDescriptor()
            td.pixelFormat = fmt; td.textureType = type; td.width = w; td.height = h
            if type == .type3D { td.depth = d } else if type == .type2DArray { td.arrayLength = d }
            td.mipmapLevelCount = levels.count; td.storageMode = ctx.textureStorage
            td.usage = fmt == .rgba8Unorm_srgb ? [.shaderRead, .pixelFormatView] : .shaderRead
            guard let t = dev.makeTexture(descriptor: td) else { throw GPUError.allocation(name) }
            var bytes = 0
            for (m, data) in levels.enumerated() {
                let lw = max(1, w >> m), lh = max(1, h >> m), ld = type == .type3D ? max(1, d >> m) : 1
                let slices = type == .type2DArray ? d : 1
                guard data.count == lw * lh * ld * bpp * slices else { throw GPUError.allocation("\(name) mip \(m): \(data.count) B for \(lw)x\(lh)x\(ld)x\(slices)") }
                try data.withUnsafeBytes {
                    for sl in 0 ..< slices {
                        let src = $0.baseAddress! + sl * lw * lh * bpp
                        if ctx.privateStorage {
                            try ctx.write(t, region: MTLRegionMake3D(0, 0, 0, lw, lh, ld), level: m, slice: sl, bytes: src,
                                          bytesPerRow: lw * bpp, bytesPerImage: lw * lh * bpp)
                        } else {
                            t.replace(region: MTLRegionMake3D(0, 0, 0, lw, lh, ld), mipmapLevel: m, slice: sl,
                                      withBytes: src, bytesPerRow: lw * bpp, bytesPerImage: lw * lh * bpp)
                        }
                    }
                }
                bytes += data.count
            }
            tex[name] = t; residentBytes[name] = bytes
        }
        try texture("envTex", .rgba16Float, .type2D, scene.envWidth, scene.envHeight, 1, [scene.envTex], bpp: 8)
        try texture("decalTex", .rgba8Unorm, .type2D, scene.decalWidth, scene.decalHeight, 1, [scene.decalTex], bpp: 4)
        try texture("sdfTex", .r32Float, .type3D, scene.sdfSize[0], scene.sdfSize[1], scene.sdfSize[2], [scene.sdfTex], bpp: 4)
        try texture("matTex", .rgba8Unorm_srgb, .type2DArray, scene.matTexSize, scene.matTexSize, scene.matTexLayers, scene.matTexLevels, bpp: 4)
        // matData: the same bytes read without the sRGB decode (roughness and normal maps are data)
        tex["matData"] = tex["matTex"]?.makeTextureView(pixelFormat: .rgba8Unorm)
        func sampler(_ name: String, _ u: MTLSamplerAddressMode, _ v: MTLSamplerAddressMode) throws {
            let d = MTLSamplerDescriptor()
            d.minFilter = .linear; d.magFilter = .linear; d.mipFilter = .nearest
            d.sAddressMode = u; d.tAddressMode = v; d.rAddressMode = .clampToEdge
            d.lodMinClamp = 0; d.lodMaxClamp = 32
            guard let s = dev.makeSamplerState(descriptor: d) else { throw GPUError.allocation(name) }
            samp[name] = s
        }
        try sampler("envSamp", .repeat, .clampToEdge)
        try sampler("decalSamp", .clampToEdge, .clampToEdge)
        try sampler("matSamp", .repeat, .repeat)

        if mode != .bvh {
            let src: MTLBuffer
            if let v = scene.accelVertices {
                guard let b = v.withUnsafeBytes({ dev.makeBuffer(bytes: $0.baseAddress!, length: v.count, options: .storageModeShared) }) else {
                    throw GPUError.allocation("accel vertices")
                }
                src = b
            } else { src = buf[mode == .lean ? "leanPos" : "tris"]! }
            scene.accelVertices = nil
            if instanced {
                let (a, subs, st) = try buildChunkedTriangleAccel(ctx, vertices: src, stride: 12, indices: buf["leanIdx"]!,
                                                                 triangleCount: triangleCount, chunk: chunk)
                accel = a; subAccels = subs; accelStats = st; accelRanges = subs.count
                residentBytes["accel"] = subs.reduce(a.size) { $0 + $1.size }
            } else {
                let (a, st) = try buildTriangleAccel(ctx, vertices: src, stride: mode == .lean ? 12 : 16, triangleCount: triangleCount,
                                                     indices: mode == .lean ? buf["leanIdx"]! : nil)
                accel = a; accelStats = st; residentBytes["accel"] = a.size
            }
        }

        sizes = slots.sizeFields.map { UInt32(clamping: logical[$0.name] ?? 0) }
        for name in slots.buffer.keys where name != "u" && name != "nodes" && name != "sphAS" && buf[name] == nil {
            throw GPUError.allocation("no buffer for kernel parameter \(name)")
        }
    }

    /// Bit 0: a part that owns triangles is hidden. Bit 1: such a part is phantom (mats f40) or a
    /// field medium (kind 6, structure > 0.5, volInfo.dims.w names it).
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
            let kind = mf[o + 14], structure = mf[o + 15], phantom = mf[o + 40]
            if phantom > 0.5 { bits |= 2 }
            if kind > 5.5 && kind < 6.5 && structure > 0.5 && fieldPart >= 0 && UInt32(fieldPart) == p { bits |= 2 }
        }
        return bits
    }

    private func floats(_ b: MTLBuffer, _ n: Int) throws -> [Float] {
        try ctx.readback(b, length: n * 4).withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    }

    public func resetAccum() {
        try? ctx.clear(buf["accum"]!)
        try? ctx.clear(buf["idBuf"]!)
    }

    /// Dispatches frames 0..<frames with `uniform(k)` (768 B), reading accum back after each
    /// count in `snapshots`. At most `perCommandBuffer` frames share one command buffer.
    public func render(frames: Int, snapshots: [Int], perCommandBuffer: Int = 16,
                       uniform: (Int) -> Data) throws -> ReplayResult {
        var out = ReplayResult(width: width, height: height)
        let gx = (width + 7) / 8, gy = (height + 7) / 8
        let bits = (forceFilterBits ?? filterBits) | (mode == .lean && paintBound ? 4 : 0)
        let marks = Set(snapshots.filter { $0 <= frames } + [frames])
        var k = 0
        while k < frames {
            var end = min(frames, k + perCommandBuffer)
            if let m = marks.filter({ $0 > k && $0 < end }).min() { end = m }
            out.gpuSeconds += try ctx.run("trace \(k)..<\(end)") { cb in
                guard let enc = cb.makeComputeCommandEncoder() else { throw GPUError.commandBuffer("encoder") }
                enc.setComputePipelineState(pipe)
                for (name, slot) in slots.buffer where name != "u" {
                    if name == "nodes" && mode != .bvh { enc.setAccelerationStructure(accel!, bufferIndex: slot); continue }
                    if name == "sphAS" { enc.setAccelerationStructure(sphAccel!, bufferIndex: slot); continue }
                    enc.setBuffer(buf[name]!, offset: 0, index: slot)
                }
                if let a = accel { enc.useResource(a, usage: .read) }
                if let a = sphAccel { enc.useResource(a, usage: .read) }
                if !subAccels.isEmpty { enc.useResources(subAccels, usage: .read) }
                for (name, slot) in slots.texture { enc.setTexture(tex[name]!, index: slot) }
                for (name, slot) in slots.sampler { enc.setSamplerState(samp[name]!, index: slot) }
                enc.setBytes(&sizes, length: sizes.count * 4, index: slots.sizesSlot)
                for f in k ..< end {
                    var u = uniform(f)
                    if mode != .bvh { u.withUnsafeMutableBytes { $0.storeBytes(of: Float(bits), toByteOffset: 708, as: Float.self) } }
                    u.withUnsafeBytes { enc.setBytes($0.baseAddress!, length: 1312, index: slots.buffer["u"]!) }
                    enc.dispatchThreadgroups(MTLSize(width: gx, height: gy, depth: 1),
                                             threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
                }
                enc.endEncoding()
            }
            k = end
            if snapshots.contains(k) {
                out.accum[k] = try floats(buf["accum"]!, width * height * 4)
                if numLights > 0 { out.accumLights[k] = try floats(buf["accumLights"]!, width * height * 4 * numLights) }
            }
        }
        out.idBuf = try ctx.readback(buf["idBuf"]!, length: width * height * 4).withUnsafeBytes { Array($0.bindMemory(to: UInt32.self)) }
        out.accum[frames] = try floats(buf["accum"]!, width * height * 4)
        return out
    }
}

/// A compacted, static triangle acceleration structure over vertices `stride` bytes apart (float3 at
/// the start of each). Triangle t = vertices 3t, 3t+1, 3t+2, or with `indices` (uint32) the vertices
/// indices[3t ..< 3t+3]; either way primitive_id is t.
public func buildTriangleAccel(_ ctx: GPUContext, vertices: MTLBuffer, stride: Int, triangleCount: Int,
                               indices: MTLBuffer? = nil) throws -> (MTLAccelerationStructure, AccelBuildStats) {
    let g = MTLAccelerationStructureTriangleGeometryDescriptor()
    g.vertexBuffer = vertices
    g.vertexStride = stride
    if let indices { g.indexBuffer = indices; g.indexType = .uint32 }
    g.vertexFormat = .float3
    g.triangleCount = triangleCount
    g.opaque = true
    let d = MTLPrimitiveAccelerationStructureDescriptor()
    d.geometryDescriptors = [g]
    let dev = ctx.device
    let sz = dev.accelerationStructureSizes(descriptor: d)
    guard let as0 = dev.makeAccelerationStructure(size: sz.accelerationStructureSize),
          let scratch = mallocBuffer(dev, length: max(sz.buildScratchBufferSize, 16)),
          let sizeOut = dev.makeBuffer(length: 8, options: .storageModeShared) else {
        throw GPUError.allocation("acceleration structure \(sz.accelerationStructureSize) B + scratch \(sz.buildScratchBufferSize) B")
    }
    var st = AccelBuildStats()
    st.scratchBytes = sz.buildScratchBufferSize
    st.sizeBytes = as0.size
    let t0 = Date()
    st.buildGPUSeconds = try ctx.run("rt.build") { cb in
        let enc = cb.makeAccelerationStructureCommandEncoder()!
        enc.build(accelerationStructure: as0, descriptor: d, scratchBuffer: scratch, scratchBufferOffset: 0)
        enc.writeCompactedSize(accelerationStructure: as0, buffer: sizeOut, offset: 0, sizeDataType: .ulong)
        enc.endEncoding()
    }
    let csize = Int(sizeOut.contents().load(as: UInt64.self))
    guard let as1 = dev.makeAccelerationStructure(size: csize) else { throw GPUError.allocation("compacted AS \(csize) B") }
    st.buildGPUSeconds += try ctx.run("rt.compact") { cb in
        let enc = cb.makeAccelerationStructureCommandEncoder()!
        enc.copyAndCompact(sourceAccelerationStructure: as0, destinationAccelerationStructure: as1)
        enc.endEncoding()
    }
    st.buildSeconds = Date().timeIntervalSince(t0)
    st.compactedBytes = as1.size
    return (as1, st)
}

/// A bounding-box primitive structure over `count` boxes (min x, y, z, max x, y, z as Float32 in `boxes`): trace_lean's
/// analytic spheres (`sphAS`), primitive_id = the sphere's index. With no boxes, one empty box far below the scene: the
/// kernel reads the structure only while u.backdrop.y bit 3 says a sphere exists.
public func buildSphereAccel(_ ctx: GPUContext, boxes: Data, count: Int) throws -> MTLAccelerationStructure {
    let dev = ctx.device
    let n = max(count, 1)
    let empty = [Float](arrayLiteral: 0, -1e6, 0, 0, -1e6, 0).withUnsafeBytes { Data($0) }
    let src = count > 0 ? boxes : empty
    guard src.count >= n * 24, let bb = src.withUnsafeBytes({ dev.makeBuffer(bytes: $0.baseAddress!, length: n * 24, options: .storageModeShared) }) else {
        throw GPUError.allocation("sphere boxes \(n * 24) B")
    }
    let g = MTLAccelerationStructureBoundingBoxGeometryDescriptor()
    g.boundingBoxBuffer = bb
    g.boundingBoxStride = 24
    g.boundingBoxCount = n
    g.opaque = false
    let d = MTLPrimitiveAccelerationStructureDescriptor()
    d.geometryDescriptors = [g]
    let sz = dev.accelerationStructureSizes(descriptor: d)
    guard let a = dev.makeAccelerationStructure(size: sz.accelerationStructureSize),
          let scratch = mallocBuffer(dev, length: max(sz.buildScratchBufferSize, 16)) else {
        throw GPUError.allocation("sphere structure \(sz.accelerationStructureSize) B")
    }
    _ = try ctx.run("sph.build") { cb in
        let enc = cb.makeAccelerationStructureCommandEncoder()!
        enc.build(accelerationStructure: a, descriptor: d, scratchBuffer: scratch, scratchBufferOffset: 0)
        enc.endEncoding()
    }
    return a
}

/// Triangles [k·chunk, (k+1)·chunk) (indexed, uint32) as one compacted primitive structure each,
/// under a compacted instance structure with identity transforms whose instance k has user id k·chunk,
/// so user id + primitive_id is the triangle's index. Each range is built, compacted, and its
/// uncompacted structure released before the next; one scratch buffer, sized for the largest range,
/// serves every build. Peak build memory is that scratch + one uncompacted range + the compacted
/// ranges so far, where a single structure needs scratch + uncompacted for every triangle at once.
public func buildChunkedTriangleAccel(_ ctx: GPUContext, vertices: MTLBuffer, stride: Int, indices: MTLBuffer,
                                      triangleCount: Int, chunk: Int)
    throws -> (MTLAccelerationStructure, [MTLAccelerationStructure], AccelBuildStats) {
    let dev = ctx.device
    let starts = Array(Swift.stride(from: 0, to: triangleCount, by: chunk))
    let descs: [MTLPrimitiveAccelerationStructureDescriptor] = starts.map { s in
        let g = MTLAccelerationStructureTriangleGeometryDescriptor()
        g.vertexBuffer = vertices
        g.vertexStride = stride
        g.vertexFormat = .float3
        g.indexBuffer = indices; g.indexType = .uint32
        g.indexBufferOffset = s * 12
        g.triangleCount = min(chunk, triangleCount - s)
        g.opaque = true
        let d = MTLPrimitiveAccelerationStructureDescriptor()
        d.geometryDescriptors = [g]
        return d
    }
    let sizes = descs.map { dev.accelerationStructureSizes(descriptor: $0) }
    var st = AccelBuildStats()
    st.scratchBytes = sizes.map(\.buildScratchBufferSize).max()!
    st.sizeBytes = sizes.map(\.accelerationStructureSize).max()!
    guard let scratch = mallocBuffer(dev, length: max(st.scratchBytes, 16)),
          let sizeOut = dev.makeBuffer(length: 8, options: .storageModeShared) else {
        throw GPUError.allocation("acceleration structure scratch \(st.scratchBytes) B")
    }
    let t0 = Date()
    var subs: [MTLAccelerationStructure] = []
    for (k, d) in descs.enumerated() {
        let csize: Int
        do {
            guard let as0 = dev.makeAccelerationStructure(size: sizes[k].accelerationStructureSize) else {
                throw GPUError.allocation("acceleration structure range \(k): \(sizes[k].accelerationStructureSize) B")
            }
            st.buildGPUSeconds += try ctx.run("rt.build \(k)") { cb in
                let enc = cb.makeAccelerationStructureCommandEncoder()!
                enc.build(accelerationStructure: as0, descriptor: d, scratchBuffer: scratch, scratchBufferOffset: 0)
                enc.writeCompactedSize(accelerationStructure: as0, buffer: sizeOut, offset: 0, sizeDataType: .ulong)
                enc.endEncoding()
            }
            csize = Int(sizeOut.contents().load(as: UInt64.self))
            guard let as1 = dev.makeAccelerationStructure(size: csize) else { throw GPUError.allocation("compacted range \(k): \(csize) B") }
            st.buildGPUSeconds += try ctx.run("rt.compact \(k)") { cb in
                let enc = cb.makeAccelerationStructureCommandEncoder()!
                enc.copyAndCompact(sourceAccelerationStructure: as0, destinationAccelerationStructure: as1)
                enc.endEncoding()
            }
            subs.append(as1)
        }
    }

    let n = subs.count
    let iStride = MemoryLayout<MTLAccelerationStructureUserIDInstanceDescriptor>.stride
    guard let inst = dev.makeBuffer(length: n * iStride, options: .storageModeShared) else { throw GPUError.allocation("instances") }
    let ip = inst.contents().bindMemory(to: MTLAccelerationStructureUserIDInstanceDescriptor.self, capacity: n)
    for k in 0 ..< n {
        var e = MTLAccelerationStructureUserIDInstanceDescriptor()
        withUnsafeMutableBytes(of: &e.transformationMatrix) { m in
            let f = m.bindMemory(to: Float.self)
            for i in 0 ..< f.count { f[i] = 0 }
            f[0] = 1; f[4] = 1; f[8] = 1   // column-major 4x3: identity rotation, zero translation
        }
        e.options = []
        e.mask = 0xff
        e.intersectionFunctionTableOffset = 0
        e.accelerationStructureIndex = UInt32(k)
        e.userID = UInt32(starts[k])
        ip[k] = e
    }
    let id = MTLInstanceAccelerationStructureDescriptor()
    id.instancedAccelerationStructures = subs
    id.instanceCount = n
    id.instanceDescriptorBuffer = inst
    id.instanceDescriptorType = .userID
    let isz = dev.accelerationStructureSizes(descriptor: id)
    let iScratch = isz.buildScratchBufferSize <= scratch.length ? scratch : mallocBuffer(dev, length: isz.buildScratchBufferSize)
    guard let iScratch, let top = dev.makeAccelerationStructure(size: isz.accelerationStructureSize) else {
        throw GPUError.allocation("instance structure \(isz.accelerationStructureSize) B")
    }
    st.buildGPUSeconds += try ctx.run("rt.instances") { cb in
        let enc = cb.makeAccelerationStructureCommandEncoder()!
        enc.build(accelerationStructure: top, descriptor: id, scratchBuffer: iScratch, scratchBufferOffset: 0)
        enc.endEncoding()
    }
    st.buildSeconds = Date().timeIntervalSince(t0)
    st.compactedBytes = subs.reduce(top.size) { $0 + $1.size }
    return (top, subs, st)
}

func allZero(_ d: Data) -> Bool {
    d.withUnsafeBytes { p in
        let w = p.count / 8
        guard let b = p.baseAddress else { return true }
        let q = b.assumingMemoryBound(to: UInt8.self)
        var acc: UInt64 = 0
        for i in 0 ..< w { acc |= UnsafeRawPointer(q + i * 8).loadUnaligned(as: UInt64.self) }
        for i in (w * 8) ..< p.count { acc |= UInt64(q[i]) }
        return acc == 0
    }
}

/// A shared buffer over page-aligned malloc memory, freed with the buffer. malloc hands back
/// memory the process released earlier (the packing pass's arrays) where a Metal allocation would
/// add a new region, so a freshly packed scene is not counted twice in the process footprint.
public func mallocBuffer(_ dev: MTLDevice, length: Int) -> MTLBuffer? {
    guard length <= dev.maxBufferLength else { return nil }   // the caller names the buffer; GPUContext.makeInputBuffer says the sizes
    let page = noCopyAlignment
    let n = (length + page - 1) / page * page
    var p: UnsafeMutableRawPointer?
    guard posix_memalign(&p, page, n) == 0, let p else { return nil }
    if let b = dev.makeBuffer(bytesNoCopy: p, length: n, options: .storageModeShared, deallocator: { ptr, _ in free(ptr) }) { return b }
    // a process Rosetta 2 translates cannot always hand Metal its own pages: an ordinary shared buffer, filled by the caller
    free(p)
    return dev.makeBuffer(length: n, options: .storageModeShared)
}
