import Foundation
import Metal
import simd

public struct AccelBuildStats: Sendable {
    public var buildSeconds: Double = 0     // wall, encode → completed
    public var buildGPUSeconds: Double = 0
    public var sizeBytes: Int = 0           // allocated AS size
    public var compactedBytes: Int = 0      // 0 when not compacted
    public var scratchBytes: Int = 0
}

/// A triangle acceleration structure over one MeshBuffers. Built with `.refit` usage when
/// `refittable`; compacted on request (a compacted AS cannot be refit in place, so a
/// refittable one is kept uncompacted).
public final class PrimitiveAccel: @unchecked Sendable {
    public private(set) var structure: MTLAccelerationStructure
    public let descriptor: MTLPrimitiveAccelerationStructureDescriptor
    public let mesh: MeshBuffers
    public let refittable: Bool
    public private(set) var stats = AccelBuildStats()
    private var refitScratchBytes = 0

    public init(_ ctx: GPUContext, mesh: MeshBuffers, refittable: Bool = false, compact: Bool = true) throws {
        let g = MTLAccelerationStructureTriangleGeometryDescriptor()
        g.vertexBuffer = mesh.positions
        g.vertexBufferOffset = 0
        g.vertexStride = 12
        g.vertexFormat = .float3
        g.triangleCount = mesh.triangleCount
        g.opaque = true
        let d = MTLPrimitiveAccelerationStructureDescriptor()
        d.geometryDescriptors = [g]
        if refittable { d.usage = .refit }
        descriptor = d
        self.mesh = mesh
        self.refittable = refittable

        let sizes = ctx.device.accelerationStructureSizes(descriptor: d)
        guard let as0 = ctx.device.makeAccelerationStructure(size: sizes.accelerationStructureSize) else {
            throw GPUError.allocation("acceleration structure \(sizes.accelerationStructureSize) B")
        }
        guard let scratch = ctx.device.makeBuffer(length: max(sizes.buildScratchBufferSize, 16), options: .storageModePrivate) else {
            throw GPUError.allocation("build scratch \(sizes.buildScratchBufferSize) B")
        }
        guard let sizeOut = ctx.device.makeBuffer(length: 8, options: .storageModeShared) else {
            throw GPUError.allocation("compacted size")
        }
        let doCompact = compact && !refittable
        let t0 = Date()
        let gpu = try ctx.run("prim.build") { cb in
            let enc = cb.makeAccelerationStructureCommandEncoder()!
            enc.build(accelerationStructure: as0, descriptor: d, scratchBuffer: scratch, scratchBufferOffset: 0)
            if doCompact {
                enc.writeCompactedSize(accelerationStructure: as0, buffer: sizeOut, offset: 0, sizeDataType: .ulong)
            }
            enc.endEncoding()
        }
        stats.buildSeconds = Date().timeIntervalSince(t0)
        stats.buildGPUSeconds = gpu
        stats.sizeBytes = as0.size
        stats.scratchBytes = sizes.buildScratchBufferSize
        refitScratchBytes = sizes.refitScratchBufferSize
        structure = as0

        if doCompact {
            let csize = Int(sizeOut.contents().load(as: UInt64.self))
            guard let as1 = ctx.device.makeAccelerationStructure(size: csize) else {
                throw GPUError.allocation("compacted AS \(csize) B")
            }
            let tc = Date()
            let gpuC = try ctx.run("prim.compact") { cb in
                let enc = cb.makeAccelerationStructureCommandEncoder()!
                enc.copyAndCompact(sourceAccelerationStructure: as0, destinationAccelerationStructure: as1)
                enc.endEncoding()
            }
            stats.buildSeconds += Date().timeIntervalSince(tc)
            stats.buildGPUSeconds += gpuC
            stats.compactedBytes = as1.size
            structure = as1
        }
    }

    /// Refits in place after the vertex buffer's contents changed (topology unchanged).
    /// Returns wall seconds.
    @discardableResult
    public func refit(_ ctx: GPUContext) throws -> Double {
        precondition(refittable, "refit needs a structure built with refittable: true")
        let scratch = refitScratchBytes > 0
            ? ctx.device.makeBuffer(length: refitScratchBytes, options: .storageModePrivate) : nil
        let t0 = Date()
        try ctx.run("prim.refit") { cb in
            let enc = cb.makeAccelerationStructureCommandEncoder()!
            enc.refit(sourceAccelerationStructure: structure, descriptor: descriptor,
                      destinationAccelerationStructure: nil, scratchBuffer: scratch, scratchBufferOffset: 0)
            enc.endEncoding()
        }
        return Date().timeIntervalSince(t0)
    }
}

/// Row-major 3×4 affine (rotation/scale columns + translation) into Metal's packed
/// column-major 4×3 instance transform.
public func packedTransform(_ m: simd_float4x4) -> MTLPackedFloat4x3 {
    func c(_ v: SIMD4<Float>) -> MTLPackedFloat3 { MTLPackedFloat3Make(v.x, v.y, v.z) }
    return MTLPackedFloat4x3(columns: (c(m.columns.0), c(m.columns.1), c(m.columns.2), c(m.columns.3)))
}

/// Many parts, each a PrimitiveAccel placed by its own transform. A transform change
/// rewrites one instance record and refits this structure; the meshes are not rebuilt.
public final class InstanceAccel: @unchecked Sendable {
    public let structure: MTLAccelerationStructure
    public let descriptor: MTLInstanceAccelerationStructureDescriptor
    public let parts: [PrimitiveAccel]
    public let instanceBuffer: MTLBuffer
    public private(set) var stats = AccelBuildStats()
    private let refitScratch: MTLBuffer?

    /// `instances`: (index into `parts`, object-to-world transform).
    public init(_ ctx: GPUContext, parts: [PrimitiveAccel], instances: [(part: Int, transform: simd_float4x4)]) throws {
        self.parts = parts
        let stride = MemoryLayout<MTLAccelerationStructureInstanceDescriptor>.stride
        guard let ib = ctx.device.makeBuffer(length: max(stride * instances.count, 16), options: .storageModeShared) else {
            throw GPUError.allocation("instance descriptors")
        }
        instanceBuffer = ib
        let p = ib.contents().bindMemory(to: MTLAccelerationStructureInstanceDescriptor.self, capacity: instances.count)
        for (i, inst) in instances.enumerated() {
            var r = MTLAccelerationStructureInstanceDescriptor()
            r.accelerationStructureIndex = UInt32(inst.part)
            r.mask = 0xFF
            r.options = .opaque
            r.intersectionFunctionTableOffset = 0
            r.transformationMatrix = packedTransform(inst.transform)
            p[i] = r
        }
        let d = MTLInstanceAccelerationStructureDescriptor()
        d.instancedAccelerationStructures = parts.map { $0.structure }
        d.instanceCount = instances.count
        d.instanceDescriptorBuffer = ib
        d.instanceDescriptorType = .default
        d.usage = .refit
        descriptor = d

        let sizes = ctx.device.accelerationStructureSizes(descriptor: d)
        guard let s = ctx.device.makeAccelerationStructure(size: sizes.accelerationStructureSize),
              let scratch = ctx.device.makeBuffer(length: max(sizes.buildScratchBufferSize, 16), options: .storageModePrivate) else {
            throw GPUError.allocation("instance AS")
        }
        refitScratch = sizes.refitScratchBufferSize > 0
            ? ctx.device.makeBuffer(length: sizes.refitScratchBufferSize, options: .storageModePrivate) : nil
        let t0 = Date()
        stats.buildGPUSeconds = try ctx.run("inst.build") { cb in
            let enc = cb.makeAccelerationStructureCommandEncoder()!
            enc.build(accelerationStructure: s, descriptor: d, scratchBuffer: scratch, scratchBufferOffset: 0)
            enc.endEncoding()
        }
        stats.buildSeconds = Date().timeIntervalSince(t0)
        stats.sizeBytes = s.size
        stats.scratchBytes = sizes.buildScratchBufferSize
        structure = s
    }

    public func setTransform(_ index: Int, _ m: simd_float4x4) {
        let p = instanceBuffer.contents().bindMemory(to: MTLAccelerationStructureInstanceDescriptor.self, capacity: index + 1)
        p[index].transformationMatrix = packedTransform(m)
    }

    /// Refits after setTransform calls. Returns wall seconds.
    @discardableResult
    public func refit(_ ctx: GPUContext) throws -> Double {
        let t0 = Date()
        try ctx.run("inst.refit") { cb in
            let enc = cb.makeAccelerationStructureCommandEncoder()!
            enc.refit(sourceAccelerationStructure: structure, descriptor: descriptor,
                      destinationAccelerationStructure: nil, scratchBuffer: refitScratch, scratchBufferOffset: 0)
            enc.endEncoding()
        }
        return Date().timeIntervalSince(t0)
    }

    /// Makes every part's primitive structure resident for a compute pass that intersects this one.
    public func useResources(_ enc: MTLComputeCommandEncoder) {
        enc.useResource(structure, usage: .read)
        for p in parts { enc.useResource(p.structure, usage: .read) }
    }
}
