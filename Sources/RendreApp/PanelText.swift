import AppKit

/// The chrome's text colours and heads, in one place. The system's secondary and tertiary grays read 3.7:1 and 1.9:1 on the panels'
/// gray; these hold at least 4.5:1 for words and 3:1 for a control that is off, over any stage.
/// In a light window (About, Preferences) they are the same steps of black.
extension NSColor {
    /// Names, notes, sub-heads, small marks: white at 72 % (4.9:1 over a white studio, 6.3:1 over a black one).
    static let quietText = stepped(dark: Document.mutated("grayTextFaint") ? 0.5 : 0.72, light: 0.66)
    /// A control that cannot be used now: white at 48 %.
    static let offText = stepped(dark: 0.48, light: 0.5)

    /// A failure or a limit passed: the system red reads 2.2:1 on the panels, this 4.6:1 at the least.
    static let alertText = NSColor(name: nil) { $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? NSColor(srgbRed: 1, green: 0.72, blue: 0.69, alpha: 1) : NSColor(srgbRed: 0.75, green: 0.07, blue: 0.05, alpha: 1) }

    private static func stepped(dark: CGFloat, light: CGFloat) -> NSColor {
        NSColor(name: nil) { $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? NSColor(white: 1, alpha: dark) : NSColor(white: 0, alpha: light) }
    }
}

@MainActor
enum PanelText {
    /// A top-level section (SCENE, RENDER, PARTS), and a section inside one (QUALITY, MOVING, every drawer's).
    static let headFont = NSFont.systemFont(ofSize: 11, weight: .semibold), subheadFont = NSFont.systemFont(ofSize: 10, weight: .semibold)

    static func subhead(_ s: String) -> NSTextField {
        let l = NSTextField(labelWithString: s)
        l.font = subheadFont; l.textColor = .quietText
        return l
    }
}

/// A checkbox or radio whose title stays readable while it is off-limits (the system's dimming reads 1.9:1).
final class ChoiceButton: NSButton {
    override class var cellClass: AnyClass? { get { ChoiceCell.self } set {} }
}

final class ChoiceCell: NSButtonCell {
    override func drawTitle(_ title: NSAttributedString, withFrame frame: NSRect, in controlView: NSView) -> NSRect {
        guard !isEnabled else { return super.drawTitle(title, withFrame: frame, in: controlView) }
        let t = NSMutableAttributedString(attributedString: title)
        t.addAttribute(.foregroundColor, value: NSColor.offText, range: NSRange(location: 0, length: t.length))
        t.draw(in: frame)
        return frame
    }
}

/// A number typed into the left column counts when the field is left, as it does on Return (`takesOnLeave`): what the field
/// shows is what the picture has. A field left untouched sends nothing.
final class TypedField: NSTextField {
    var takesOnLeave = false
    private var typed = false
    override func textDidBeginEditing(_ n: Notification) { typed = false; super.textDidBeginEditing(n) }
    override func textDidChange(_ n: Notification) { typed = true; super.textDidChange(n) }
    override func textDidEndEditing(_ n: Notification) {
        let take = typed && takesOnLeave && n.userInfo?["NSTextMovement"] as? Int != NSTextMovement.return.rawValue && !Document.mutated("typedLostOnLeave")
        typed = false
        super.textDidEndEditing(n)
        if take { sendAction(action, to: target) }
    }
}

/// A fold's head: its title starts on the rows' own left edge (a borderless button draws 2.5 pt in).
final class FoldButton: NSButton {
    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsets(top: 0, left: 2.5, bottom: 0, right: 0) }
}
