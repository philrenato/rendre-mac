import AppKit

/// View › Show Render Stats: a small glass readout in the stage's bottom-right corner (samples of the cap, samples per
/// second, time so far, trace size, backend, bounces, the region box). While the preview is still denoised, holding it down
/// shows the picture before that; after, a press goes through to the stage.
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

    /// Pressed (true) and let go (false).
    var onHold: ((Bool) -> Void)?
    /// Whether a press has anything to show.
    var holds = false {
        didSet { if holds != oldValue { Tooltips.set(self, holds ? "Hold to see the picture before denoise" : nil) } }
    }
    private var held = false { didSet { if held != oldValue { onHold?(held) } } }

    override func hitTest(_ point: NSPoint) -> NSView? { !isHidden && (holds || held || Document.mutated("statsHoldAlways")) && frame.contains(point) ? self : nil }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { held = !Document.mutated("statsHoldIgnored") }
    override func mouseUp(with event: NSEvent) { held = false }
    override func viewDidHide() { super.viewDidHide(); held = false }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); if window == nil { held = false } }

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
    var bounces: Int
    var regionSpp: Int?

    var lines: [String] {
        var l = ["\(spp) / \(cap) spp" + (spp >= cap && !Document.mutated("statsNoTick") ? " ✓" : ""), String(format: "%.0f spp/s · %.1f s", perSecond, seconds), "\(width) × \(height) · \(backend) · \(bounces) bounce\(bounces == 1 ? "" : "s")"]
        if let r = regionSpp { l.append("box \(r) spp") }
        return l
    }
}
