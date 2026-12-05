import Foundation
import Metal
import RendreImport

/// The alignment and length multiple makeBuffer(bytesNoCopy:) asks for: 16 KiB. A process translated by Rosetta 2 reports 4 KiB
/// pages from getpagesize() while Apple silicon's Metal still wants 16 KiB; Intel's 4 KiB pages divide it.
public let noCopyAlignment = max(Int(getpagesize()), 16384)

/// Page-aligned memory wrapped by a shared-storage MTLBuffer without a copy
/// (makeBuffer(bytesNoCopy:) requires a page-aligned pointer and a page-multiple length).
/// The deallocator frees the memory when Metal releases the buffer.
public func makeNoCopyBuffer(_ device: MTLDevice, byteCount: Int, fill: (UnsafeMutableRawPointer) -> Void) throws -> MTLBuffer {
    let page = noCopyAlignment
    let length = max(page, (byteCount + page - 1) / page * page)
    var raw: UnsafeMutableRawPointer?
    guard posix_memalign(&raw, page, length) == 0, let p = raw else {
        throw GPUError.allocation("posix_memalign \(length) B")
    }
    if length > byteCount { memset(p + byteCount, 0, length - byteCount) }
    fill(p)
    if let b = device.makeBuffer(bytesNoCopy: p, length: length, options: .storageModeShared, deallocator: { ptr, _ in free(ptr) }) { return b }
    defer { free(p) }
    guard let b = device.makeBuffer(bytes: p, length: length, options: .storageModeShared) else {
        throw GPUError.allocation("makeBuffer \(length) B")
    }
    return b
}

/// A mesh's triangle data in shared storage: 3 packed float3 (36 B) per triangle,
/// the vertex layout the acceleration structure reads directly.
public final class MeshBuffers: @unchecked Sendable {
    public let positions: MTLBuffer
    public let normals: MTLBuffer?
    public let triangleCount: Int

    public init(positions: MTLBuffer, normals: MTLBuffer?, triangleCount: Int) {
        self.positions = positions
        self.normals = normals
        self.triangleCount = triangleCount
    }

    /// One copy from the Mesh's Swift arrays into page-aligned shared buffers.
    public convenience init(_ ctx: GPUContext, mesh: Mesh) throws {
        let n = mesh.triangleCount
        let pos = try mesh.positions.withUnsafeBytes { src in
            try makeNoCopyBuffer(ctx.device, byteCount: n * 36) { $0.copyMemory(from: src.baseAddress!, byteCount: n * 36) }
        }
        pos.label = "\(mesh.name).positions"
        var nrm: MTLBuffer?
        if mesh.normals.count == mesh.positions.count, n > 0 {
            nrm = try mesh.normals.withUnsafeBytes { src in
                try makeNoCopyBuffer(ctx.device, byteCount: n * 36) { $0.copyMemory(from: src.baseAddress!, byteCount: n * 36) }
            }
            nrm?.label = "\(mesh.name).normals"
        }
        self.init(positions: pos, normals: nrm, triangleCount: n)
    }
}
