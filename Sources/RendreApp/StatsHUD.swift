import AppKit

/// View › Show Render Stats: a small glass readout in the stage's bottom-right corner (samples of the cap, samples per
/// second, time so far, trace size, backend, the region box). It takes no clicks.
@MainActor
final class StatsHUDView: GlassPanel {
    private let label = NSTextField(labelWithString: "")
    private(set) var text = ""

    init() {
        super.init(frame: .zero, role: .hud, cornerRadius: 8)
        translatesAutoresizingMaskIntoConstraints = false
        label.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        label.textColor = .labelColor
        label.alignment = .right
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            label.topAnchor.constraint(equalTo: topAnchor, constant: 7),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -7),
        ])
        isHidden = true
    }
    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func set(_ lines: [String]) {
        let t = lines.joined(separator: "\n")
        guard t != text else { return }
        text = t
        label.stringValue = t
    }
}

/// What the readout shows, from the viewport's own counters.
struct StatsReadout {
    var spp: Int, cap: Int
    var perSecond: Double, seconds: Double
    var width: Int, height: Int
    var backend: String
    var regionSpp: Int?

    var lines: [String] {
        var l = ["\(spp) / \(cap) spp", String(format: "%.0f spp/s · %.1f s", perSecond, seconds), "\(width) × \(height) · \(backend)"]
        if let r = regionSpp { l.append("box \(r) spp") }
        return l
    }
}
