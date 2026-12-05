import Foundation

/// The transparent output's wrapper (_rtAlphaFormat): one state every animation render shares.
struct TurntableSettings: Equatable {
    enum AlphaFormat: String { case mov, frames }
    var alphaFormat = AlphaFormat.mov
    static let sizes: [(px: Int, label: String)] = [(640, "360p"), (1280, "720p"), (1920, "1080p"), (2560, "1440p")]
    /// The file an animation render proposes ('-frames' on a sequence).
    func fileName(base: String, transparent: Bool) -> String {
        !transparent ? base + ".mp4" : alphaFormat == .mov ? base + ".mov" : base + "-frames"
    }
}
