import Foundation

/// What one other computer has done in a movie: the frames that stand (landed in the film), the frames the Mac gave up on while the
/// computer was still rendering them, and how long the computer may stay silent before it is let go.
public struct FarmAccount: Sendable {
    /// Seconds a computer may go without returning a frame, at least, once it has returned one (three times its own mean if longer).
    public static let stallFloor = 60.0
    /// The same before its first frame: that one carries the scene's upload, the shader compile on a cold cache and the pack
    /// (ssh and start-up alone measured about 15 s; a shader compile on a slower GPU stack about 40 s), so four times that.
    public static let firstFrameFloor = 180.0

    public private(set) var delivered = 0
    public private(set) var wall = 0.0
    /// Frames the movie no longer wants from this computer, still being rendered there.
    public private(set) var forgotten = Set<Int>()
    public init() {}

    /// Frames handed to it, and why the last one it was passed over for could not go (a word its Rendre lacks).
    public private(set) var sent = 0
    private var lacked: String?
    public mutating func handed() { sent += 1 }
    public mutating func passedOver(_ why: String) { lacked = why }
    /// Why it was not used: only while no frame at all has gone to it. A frame it took later makes the earlier reason untrue.
    public var unused: String? { sent == 0 ? lacked : nil }

    /// A frame the movie kept: counted once, with the seconds it took.
    public mutating func accept(seconds: Double) { delivered += 1; wall += max(seconds, 0) }
    public var mean: Double? { delivered > 0 ? wall / Double(delivered) : nil }

    /// The Mac stopped wanting frame `f` (its own copy landed first); the computer is still busy on it.
    public mutating func forget(_ f: Int) { forgotten.insert(f) }
    /// A frame came back that was forgotten: true when it was, and it is not wanted.
    public mutating func returned(_ f: Int) -> Bool { forgotten.remove(f) != nil }
    /// Frames occupying this computer: those the movie waits for plus those it gave up on that are still rendering.
    public func held(flights: Int) -> Int { flights + forgotten.count }

    /// How long a computer holding frames may be silent. Before its first frame: the first-frame floor, or three times the Mac's own
    /// frame time if longer. After: the floor, or three times its own mean.
    public func stallLimit(macMeanSeconds: Double) -> Double {
        if let m = mean { return max(Self.stallFloor, 3 * m) }
        return max(Self.firstFrameFloor, 3 * macMeanSeconds)
    }
}
