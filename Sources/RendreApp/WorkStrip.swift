import AppKit
import QuartzCore

/// The working strip (the family's grammar, MASQ's `.busy`): a line of accent light, half the strip wide, sweeping left
/// to right every 1.1 s under the title of the panel whose job runs (2 pt) and under the control that started it
/// (1 pt; the on-accent color over a lit control). Under Reduce Motion it holds still, centered, at 50% opacity. Core
/// Animation runs a committed sweep in the render server, so it keeps moving while the main thread works.
@MainActor
final class WorkStrip: NSView {
    static let sweepKey = "sweep"
    private let band = CAGradientLayer()
    private let lit: Bool

    init(thickness: CGFloat, lit: Bool = false) {
        self.lit = lit
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = true
        band.startPoint = CGPoint(x: 0, y: 0.5); band.endPoint = CGPoint(x: 1, y: 0.5)
        band.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        layer?.addSublayer(band)
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: thickness).isActive = true
        isHidden = true
    }
    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func isAccessibilityElement() -> Bool { false }

    /// Whether the sweep is running (the gates read it).
    var sweeping: Bool { !isHidden && band.animation(forKey: Self.sweepKey) != nil }
    var still: Bool { !isHidden && band.animation(forKey: Self.sweepKey) == nil && band.opacity == 0.5 }

    private func color() -> CGColor {
        var c = NSColor.controlAccentColor
        if lit { c = .alternateSelectedControlTextColor }
        var out = c.cgColor
        effectiveAppearance.performAsCurrentDrawingAppearance { out = c.cgColor }
        return out
    }

    override func layout() {
        super.layout()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        band.bounds = CGRect(x: 0, y: 0, width: bounds.width / 2, height: bounds.height)
        band.position = CGPoint(x: bounds.midX, y: bounds.midY)
        CATransaction.commit()
        if !isHidden { restart() }
    }

    func start() {
        isHidden = false
        superview?.layoutSubtreeIfNeeded()
        restart()
    }

    func stop() {
        band.removeAnimation(forKey: Self.sweepKey)
        isHidden = true
    }

    private func restart() {
        let c = color(), clear = (NSColor(cgColor: c) ?? .controlAccentColor).withAlphaComponent(0).cgColor
        band.colors = [clear, c, clear]
        band.removeAnimation(forKey: Self.sweepKey)
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion || Document.mutated("stripReduceMotion") {
            band.opacity = 0.5
            return
        }
        band.opacity = 1
        let w = bounds.width
        let a = CABasicAnimation(keyPath: "position.x")
        // background-position −50% → 150% of a band half the strip wide: its center from −w/4 to 5w/4
        a.fromValue = -w / 4; a.toValue = w * 5 / 4
        a.duration = 1.1; a.repeatCount = .infinity
        a.timingFunction = CAMediaTimingFunction(name: .linear)
        a.isRemovedOnCompletion = false
        band.add(a, forKey: Self.sweepKey)
    }
}

/// One job's marks: the panel strip (shared by every job on that panel, held while any runs) and the control's line.
@MainActor
final class Working {
    /// Jobs running per panel strip.
    private static var counts: [ObjectIdentifier: Int] = [:]
    /// Every start and end, for the gates: the job, its event, whether the panel strip sweeps (or holds still) then, when.
    static var log: [(job: String, event: String, sweeping: Bool, still: Bool, line: Bool, at: Date)] = []
    private static var lines: [ObjectIdentifier: (strip: WorkStrip, n: Int)] = [:]

    /// Marks `panel`'s strip and `control`'s line, flushes them to the screen, runs `job`, and clears both when it ends
    /// or throws.
    static func run<T>(_ panel: WorkStrip?, _ control: NSView?, name: String, _ job: () async throws -> T) async rethrows -> T {
        mark(panel, control, name: name)
        // one turn of the run loop so the marks are drawn before the work starts
        await Task.yield()
        try? await Task.sleep(nanoseconds: 16_000_000)
        defer { unmark(panel, control, name: name) }
        return try await job()
    }

    /// The same around synchronous work on the main thread: the marks are committed first, so the sweep runs while it
    /// works.
    static func runNow<T>(_ panel: WorkStrip?, _ control: NSView?, name: String, _ job: () throws -> T) rethrows -> T {
        mark(panel, control, name: name)
        CATransaction.flush()
        defer { unmark(panel, control, name: name) }
        return try job()
    }

    static func mark(_ panel: WorkStrip?, _ control: NSView?, name: String) {
        if let p = panel {
            let k = ObjectIdentifier(p), n = counts[k, default: 0]
            counts[k] = n + 1
            if n == 0 { p.start() }
        }
        if let c = control {
            let k = ObjectIdentifier(c)
            if var e = lines[k] { e.n += 1; lines[k] = e } else {
                let lit = (c as? NSButton).map { $0.state == .on && $0.bezelColor != nil } ?? false
                let s = WorkStrip(thickness: 1, lit: lit)
                c.addSubview(s)
                NSLayoutConstraint.activate([s.leadingAnchor.constraint(equalTo: c.leadingAnchor, constant: 6),
                                             s.trailingAnchor.constraint(equalTo: c.trailingAnchor, constant: -6),
                                             s.bottomAnchor.constraint(equalTo: c.bottomAnchor)])
                s.start()
                lines[k] = (s, 1)
            }
        }
        log.append((name, "start", panel?.sweeping ?? false, panel?.still ?? false, control.flatMap { line(on: $0) }.map { $0.sweeping || $0.still } ?? false, Date()))
    }

    static func unmark(_ panel: WorkStrip?, _ control: NSView?, name: String) {
        if Document.mutated("stripNeverClears") { return }
        if let p = panel {
            let k = ObjectIdentifier(p), n = counts[k, default: 1] - 1
            counts[k] = n > 0 ? n : nil
            if n <= 0 { p.stop() }
        }
        if let c = control, var e = lines[ObjectIdentifier(c)] {
            e.n -= 1
            if e.n <= 0 { e.strip.stop(); e.strip.removeFromSuperview(); lines[ObjectIdentifier(c)] = nil } else { lines[ObjectIdentifier(c)] = e }
        }
        log.append((name, "end", panel?.sweeping ?? false, panel?.still ?? false, control.flatMap { line(on: $0) } != nil, Date()))
    }

    /// A control's line while it runs (the gates read it).
    static func line(on c: NSView) -> WorkStrip? { lines[ObjectIdentifier(c)]?.strip }
}
