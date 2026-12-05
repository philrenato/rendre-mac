import Foundation

/// A scanline OpenEXR 2.0 file of named FLOAT channels, uncompressed, one line per block (ImageIO writes RGBA only).
/// Channels are stored in the sorted order the format requires; each line holds one channel after another.
enum EXRLayers {
    /// `rows`: `height` rows of `width` pixels, each pixel the channels interleaved in `channels` order (Float32).
    static func write(url: URL, width W: Int, height H: Int, channels: [String], rows: Data) throws {
        let C = channels.count
        guard rows.count >= W * H * C * 4 else { throw CocoaError(.fileWriteUnknown) }
        let order = channels.indices.sorted { channels[$0] < channels[$1] }
        var h = Data([0x76, 0x2f, 0x31, 0x01, 2, 0, 0, 0])
        func attr(_ name: String, _ type: String, _ v: Data) {
            h.append(contentsOf: Array(name.utf8) + [0] + Array(type.utf8) + [0]); h.append(le(Int32(v.count))); h.append(v)
        }
        var ch = Data()
        for i in order { ch.append(contentsOf: Array(channels[i].utf8) + [0]); ch.append(le(Int32(2))); ch.append(contentsOf: [0, 0, 0, 0]); ch.append(le(Int32(1))); ch.append(le(Int32(1))) }
        ch.append(0)
        let box = le(Int32(0)) + le(Int32(0)) + le(Int32(W - 1)) + le(Int32(H - 1))
        attr("channels", "chlist", ch)
        attr("compression", "compression", Data([0]))
        attr("dataWindow", "box2i", box)
        attr("displayWindow", "box2i", box)
        attr("lineOrder", "lineOrder", Data([0]))
        attr("pixelAspectRatio", "float", le(Float(1).bitPattern))
        attr("screenWindowCenter", "v2f", Data(count: 8))
        attr("screenWindowWidth", "float", le(Float(1).bitPattern))
        h.append(0)
        let lineBytes = W * C * 4, first = h.count + H * 8
        for y in 0 ..< H { h.append(le(UInt64(first + y * (lineBytes + 8)))) }
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let fh = try FileHandle(forWritingTo: url)
        defer { try? fh.close() }
        try fh.write(contentsOf: h)
        try writeLines(fh, rows: rows, W: W, H: H, C: C, order: order)
    }

    private static func writeLines(_ fh: FileHandle, rows: Data, W: Int, H: Int, C: Int, order: [Int]) throws {
        let lineBytes = W * C * 4
        var line = [UInt32](repeating: 0, count: 2 + W * C)
        try rows.withUnsafeBytes { src in
            let f = src.bindMemory(to: Float32.self)
            for y in 0 ..< H {
                line[0] = UInt32(bitPattern: Int32(y)).littleEndian; line[1] = UInt32(lineBytes).littleEndian
                for (k, c) in order.enumerated() { for x in 0 ..< W { line[2 + k * W + x] = f[(y * W + x) * C + c].bitPattern.littleEndian } }
                try line.withUnsafeBytes { try fh.write(contentsOf: Data($0)) }
            }
        }
    }

    private static func le<T: FixedWidthInteger>(_ v: T) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
}
