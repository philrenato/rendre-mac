import AppKit
import RendreScene

/// Explodre's rows in the controls panel (#rtExCtl), shown under the Explodre button while it is on: Spread (one slider,
/// one field: 0 assembled, 1 the solved explode, the field past 2), Pattern, Order, Feel, then for a selected part Turn
/// and Opens, and the note that says what the solve found.
@MainActor
final class ExplodrePanel: NSView {
    let spread = SliderRow(title: "Spread", unit: "", lo: 0, hi: 2, k: 100, digits: 2, tip: "0 assembled · 1 the solved explode · past that, further apart")
    let pattern = NSPopUpButton(), order = NSPopUpButton(), feel = NSPopUpButton()
    let turn = SliderRow(title: "Turn", unit: "", lo: -8, hi: 8, k: 100, digits: 2, tip: "Turns as the selected part travels; 0 is a straight pull")
    let opens = NSSegmentedControl(labels: ["Auto", "Swing", "Slide"], trackingMode: .selectOne, target: nil, action: nil)
    let note = NSTextField(wrappingLabelWithString: "")
    private var opensRow: NSView!

    var onSpread: ((Double, Bool) -> Void)?
    var onPattern: ((Explodre.Pattern) -> Void)?, onOrder: ((Explodre.Order) -> Void)?, onFeel: ((Explodre.Feel) -> Void)?
    var onTurn: ((Double, Bool) -> Void)?
    var onOpens: ((String?) -> Void)?

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        spread.fieldHi = 10
        spread.onChange = { [weak self] v, f in self?.onSpread?(v, f) }
        turn.onChange = { [weak self] v, f in self?.onTurn?(v, f) }
        func popup(_ p: NSPopUpButton, _ items: [String], _ t: String, _ a: Selector) -> NSView {
            p.removeAllItems(); p.addItems(withTitles: items)
            p.controlSize = .small; p.font = .systemFont(ofSize: 11)
            p.target = self; p.action = a
            tip(p, t)
            return row(Self.label(p == pattern ? "Pattern" : p == order ? "Order" : "Feel"), p)
        }
        let pr = popup(pattern, Explodre.Pattern.allCases.map(\.label), "How the parts leave", #selector(patternPicked(_:)))
        let orr = popup(order, Explodre.Order.allCases.map(\.label), "When each part leaves; Together moves them all at once", #selector(orderPicked(_:)))
        let fr = popup(feel, Explodre.Feel.allCases.map(\.label), "The motion’s character", #selector(feelPicked(_:)))
        opens.controlSize = .small; opens.font = .systemFont(ofSize: 11)
        opens.segmentDistribution = .fillEqually
        opens.selectedSegment = 0
        opens.target = self; opens.action = #selector(opensPicked(_:))
        tip(opens, "How the part comes away — Auto finds hinges")
        opensRow = row(Self.label("Opens"), opens)
        note.font = .systemFont(ofSize: 11); note.textColor = .secondaryLabelColor
        note.maximumNumberOfLines = 3; note.lineBreakMode = .byWordWrapping
        note.preferredMaxLayoutWidth = ControlsPanel.width - 20
        let col = NSStackView(views: [spread, pr, orr, fr, turn, opensRow, note])
        col.orientation = .vertical; col.alignment = .leading; col.spacing = 7
        col.translatesAutoresizingMaskIntoConstraints = false
        addSubview(col)
        for v in col.arrangedSubviews { v.widthAnchor.constraint(equalTo: col.widthAnchor).isActive = true }
        NSLayoutConstraint.activate([
            col.leadingAnchor.constraint(equalTo: leadingAnchor), col.trailingAnchor.constraint(equalTo: trailingAnchor),
            col.topAnchor.constraint(equalTo: topAnchor), col.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    static func label(_ s: String) -> NSTextField {
        let l = NSTextField(labelWithString: s)
        l.font = .systemFont(ofSize: 11); l.textColor = .secondaryLabelColor
        return l
    }

    private func row(_ l: NSTextField, _ c: NSView) -> NSView {
        let v = NSView()
        v.translatesAutoresizingMaskIntoConstraints = false
        l.translatesAutoresizingMaskIntoConstraints = false; c.translatesAutoresizingMaskIntoConstraints = false
        v.addSubview(l); v.addSubview(c)
        NSLayoutConstraint.activate([
            l.leadingAnchor.constraint(equalTo: v.leadingAnchor), l.centerYAnchor.constraint(equalTo: c.centerYAnchor),
            l.widthAnchor.constraint(equalToConstant: 50),
            c.leadingAnchor.constraint(equalTo: l.trailingAnchor, constant: 4), c.trailingAnchor.constraint(equalTo: v.trailingAnchor),
            c.topAnchor.constraint(equalTo: v.topAnchor), c.bottomAnchor.constraint(equalTo: v.bottomAnchor),
        ])
        return v
    }

    /// The panel as the state reads (rtExSyncUI): the selects, Spread's value, the per-part rows for a selected part.
    func show(motion m: Explodre.Motion, pattern p: Explodre.Pattern, part: (turns: Double?, opens: String?, hingeable: Bool)?, note text: String) {
        spread.show(m.spread)
        pattern.selectItem(at: Explodre.Pattern.allCases.firstIndex(of: p)!)
        order.selectItem(at: Explodre.Order.allCases.firstIndex(of: m.order)!)
        feel.selectItem(at: Explodre.Feel.allCases.firstIndex(of: m.feel)!)
        turn.isHidden = part == nil
        opensRow.isHidden = part == nil
        if let part {
            turn.show(part.turns ?? 0)
            turn.slider.isEnabled = part.turns != nil; turn.textField.isEnabled = part.turns != nil
            turn.alphaValue = part.turns != nil ? 1 : 0.45
            opens.selectedSegment = part.opens == "on" ? 1 : part.opens == "off" ? 2 : 0
            opens.isEnabled = part.hingeable
            opensRow.alphaValue = part.hingeable ? 1 : 0.45
        }
        note.stringValue = text
    }

    @objc private func patternPicked(_ s: NSPopUpButton) { onPattern?(Explodre.Pattern.allCases[max(0, s.indexOfSelectedItem)]) }
    @objc private func orderPicked(_ s: NSPopUpButton) { onOrder?(Explodre.Order.allCases[max(0, s.indexOfSelectedItem)]) }
    @objc private func feelPicked(_ s: NSPopUpButton) { onFeel?(Explodre.Feel.allCases[max(0, s.indexOfSelectedItem)]) }
    @objc private func opensPicked(_ s: NSSegmentedControl) { onOpens?([nil, "on", "off"][max(0, s.selectedSegment)]) }
}
