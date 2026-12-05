import Foundation
import Metal
import simd
import RendreGPU
import RendreImport

struct RenderOptions {
    var width = 960
    var height = 600
    var spp = 64
    var seed: UInt32 = 1
    var bounces: UInt32 = 3
    /// Direction toward the key light (upper left of the web's default three-quarter view).
    var sunDir = simd_normalize(SIMD3<Float>(-0.45, 0.85, 0.55))
    var sunIrradiance: Float = 2.2
    var envRadiance = SIMD3<Float>(repeating: 0.5)
}

struct RenderResult {
    var width: Int
    var height: Int
    /// Mean linear RGBA per pixel, row 0 = top.
    var rgba: [Float]
    /// Primary-ray hit per pixel: 0 miss, 1 floor, 2 part.
    var mask: [UInt8]
    var buildSeconds: Double
    var traceSeconds: Double
    var traceGPUSeconds: Double
    var peakFootprint: UInt64
}

/// Byte layout matches `PartRec` in firstlight.metal (32 B).
private struct PartRec {
    var pos: UInt64
    var nrm: UInt64
    var bx: Float, by: Float, bz: Float
    var hasNrm: UInt32
}

/// Byte layout matches `Uniforms` in firstlight.metal.
private struct Uniforms {
    var camPos: SIMD4<Float>
    var camRight: SIMD4<Float>
    var camUp: SIMD4<Float>
    var camFwd: SIMD4<Float>
    var sun: SIMD4<Float>
    var env: SIMD4<Float>
    var ground: SIMD4<Float>
    var dims: SIMD4<UInt32>
    var cfg: SIMD4<UInt32>
}

let kernelPath: URL = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("kernels/native/firstlight.metal")

final class FootprintPeak {
    private(set) var peak: UInt64 = 0
    func sample() { peak = max(peak, processFootprintBytes()) }
}

/// Builds one primitive structure per part and an instance structure over them (identity
/// transforms: parts arrive in world space), then traces `spp` progressive passes.
func renderFirstLight(_ scene: inout LoadedScene, _ o: RenderOptions, footprint: FootprintPeak) throws -> RenderResult {
    let ctx = try GPUContext()
    let source = try String(contentsOf: kernelPath, encoding: .utf8)
    let lib = try ctx.makeLibrary(source: source, label: "firstlight")
    let pipe = try ctx.makePipeline(lib, function: "firstlight")

    let tb = Date()
    var meshes: [MeshBuffers] = []
    var bases: [SIMD3<Float>] = []
    var prims: [PrimitiveAccel] = []
    for k in scene.parts.indices {
        let p = scene.parts[k]
        let n = p.positions.count / 9
        guard n > 0 else { continue }
        let pos = try p.positions.withUnsafeBytes { src in
            try makeNoCopyBuffer(ctx.device, byteCount: n * 36) { $0.copyMemory(from: src.baseAddress!, byteCount: n * 36) }
        }
        var nrm: MTLBuffer? = nil
        if let nv = p.normals, nv.count == p.positions.count {
            nrm = try nv.withUnsafeBytes { src in
                try makeNoCopyBuffer(ctx.device, byteCount: n * 36) { $0.copyMemory(from: src.baseAddress!, byteCount: n * 36) }
            }
        }
        // The Swift arrays are no longer needed once the shared buffers hold the triangles.
        scene.parts[k].positions = []
        scene.parts[k].normals = nil
        let mb = MeshBuffers(positions: pos, normals: nrm, triangleCount: n)
        meshes.append(mb)
        bases.append(p.base)
        footprint.sample()
        prims.append(try PrimitiveAccel(ctx, mesh: mb))
        footprint.sample()
    }
    guard !prims.isEmpty else { throw GPUError.allocation("scene has no triangles") }
    let inst = try InstanceAccel(ctx, parts: prims, instances: prims.indices.map { ($0, matrix_identity_float4x4) })
    let buildSeconds = Date().timeIntervalSince(tb)
    footprint.sample()

    var recs: [PartRec] = []
    for (k, mb) in meshes.enumerated() {
        let b = bases[k]
        recs.append(PartRec(pos: mb.positions.gpuAddress, nrm: mb.normals?.gpuAddress ?? 0,
                            bx: b.x, by: b.y, bz: b.z, hasNrm: mb.normals == nil ? 0 : 1))
    }
    guard let partBuf = ctx.device.makeBuffer(bytes: recs, length: MemoryLayout<PartRec>.stride * recs.count, options: .storageModeShared) else {
        throw GPUError.allocation("part records")
    }

    let W = o.width, H = o.height
    guard let accum = ctx.device.makeBuffer(length: W * H * 16, options: .storageModeShared),
          let mask = ctx.device.makeBuffer(length: max(W * H, 16), options: .storageModeShared) else {
        throw GPUError.allocation("frame buffers \(W)x\(H)")
    }

    let cam = scene.camera
    let fwd = simd_normalize(cam.target - cam.position)
    var right = simd_cross(fwd, SIMD3<Float>(0, 1, 0))
    right = simd_length(right) > 1e-6 ? simd_normalize(right) : SIMD3(1, 0, 0)
    let up = simd_cross(right, fwd)
    let tanH = tanf(cam.fovDegrees * .pi / 360)
    let aspect = Float(W) / Float(H)
    var u = Uniforms(
        camPos: SIMD4(cam.position, 0), camRight: SIMD4(right, tanH * aspect), camUp: SIMD4(up, tanH),
        camFwd: SIMD4(fwd, 0), sun: SIMD4(o.sunDir, o.sunIrradiance), env: SIMD4(o.envRadiance, scene.groundY),
        ground: SIMD4(scene.groundBase ?? .zero, scene.groundBase == nil ? 0 : 1),
        dims: SIMD4(UInt32(W), UInt32(H), 0, o.seed), cfg: SIMD4(o.bounces, UInt32(recs.count), 0, 0))

    let tg = MTLSize(width: 8, height: 8, depth: 1)
    let grid = MTLSize(width: W, height: H, depth: 1)
    let passesPerBuffer = 8
    let tt = Date()
    var gpu = 0.0
    var s = 0
    while s < o.spp {
        let end = min(o.spp, s + passesPerBuffer)
        gpu += try ctx.run("firstlight") { cb in
            for i in s..<end {
                u.dims.z = UInt32(i)
                let enc = cb.makeComputeCommandEncoder()!
                enc.setComputePipelineState(pipe)
                enc.setAccelerationStructure(inst.structure, bufferIndex: 0)
                inst.useResources(enc)
                for mb in meshes {
                    enc.useResource(mb.positions, usage: .read)
                    if let n = mb.normals { enc.useResource(n, usage: .read) }
                }
                enc.setBuffer(partBuf, offset: 0, index: 1)
                enc.setBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 2)
                enc.setBuffer(accum, offset: 0, index: 3)
                enc.setBuffer(mask, offset: 0, index: 4)
                enc.dispatchThreads(grid, threadsPerThreadgroup: tg)
                enc.endEncoding()
            }
        }
        s = end
    }
    let traceSeconds = Date().timeIntervalSince(tt)
    footprint.sample()

    var rgba = [Float](repeating: 0, count: W * H * 4)
    let ap = accum.contents().bindMemory(to: Float.self, capacity: W * H * 4)
    for i in 0..<(W * H) {
        let n = ap[i * 4 + 3]
        let inv: Float = n > 0 ? 1 / n : 0
        rgba[i * 4] = ap[i * 4] * inv
        rgba[i * 4 + 1] = ap[i * 4 + 1] * inv
        rgba[i * 4 + 2] = ap[i * 4 + 2] * inv
        rgba[i * 4 + 3] = 1
    }
    let mp = mask.contents().bindMemory(to: UInt8.self, capacity: W * H)
    let maskOut = Array(UnsafeBufferPointer(start: mp, count: W * H))
    return RenderResult(width: W, height: H, rgba: rgba, mask: maskOut, buildSeconds: buildSeconds,
                        traceSeconds: traceSeconds, traceGPUSeconds: gpu, peakFootprint: footprint.peak)
}
