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

/// A typed number counts when its field is left, as it does on Return: what the field shows is what the picture has. A click
/// anywhere else in the window takes it first, so it lands on the light or part it was typed for before the click changes
/// which that is (`settle`). A field whose light, part or chip is already gone drops it, and one left untouched sends nothing.
final class TypedField: NSTextField {
    private(set) var typed = false
    override func textDidBeginEditing(_ n: Notification) { typed = false; super.textDidBeginEditing(n) }
    override func textDidChange(_ n: Notification) { typed = true; super.textDidChange(n) }
    override func textDidEndEditing(_ n: Notification) {
        let take = typed && n.userInfo?["NSTextMovement"] as? Int != NSTextMovement.return.rawValue && !Document.mutated("typedLostOnLeave")
        typed = false
        super.textDidEndEditing(n)
        if take { sendAction(action, to: target) }
    }
    override func viewWillMove(toWindow w: NSWindow?) {
        if w == nil { drop() }
        super.viewWillMove(toWindow: w)
    }

    /// Ends the editing and forgets what was typed.
    func drop() {
        typed = false
        if currentEditor() != nil { abortEditing() }
    }

    /// The field being typed into in `w`.
    static func editing(in w: NSWindow?) -> TypedField? {
        guard let ed = w?.firstResponder as? NSTextView, ed.isFieldEditor, let f = (ed.delegate as AnyObject?) as? TypedField, f.typed else { return nil }
        return f
    }

    /// Before `view`'s rows are taken away: a number being typed in one of them has lost its light, item or part. AppKit ends the
    /// editing in the middle of the removal, where taking the number would rebuild the rows being removed.
    static func drop(in view: NSView) {
        if let f = editing(in: view.window), f.isDescendant(of: view) { f.drop() }
    }

    /// Before a press reaches what it hit: a number being typed in another place is taken.
    static func settle(_ w: NSWindow, before e: NSEvent) {
        guard e.type == .leftMouseDown || e.type == .rightMouseDown, let f = editing(in: w), !Document.mutated("typedLostOnLeave"),
              !f.bounds.contains(f.convert(e.locationInWindow, from: nil)) else { return }
        w.makeFirstResponder(nil)
    }
}

/// The document's window and the HDRI panel: a press settles a number being typed before it does anything else.
final class FieldWindow: NSWindow {
    override func sendEvent(_ e: NSEvent) { TypedField.settle(self, before: e); super.sendEvent(e) }
}
final class FieldPanel: NSPanel {
    override func sendEvent(_ e: NSEvent) { TypedField.settle(self, before: e); super.sendEvent(e) }
}

/// A fold's head: its title starts on the rows' own left edge (a borderless button draws 2.5 pt in).
final class FoldButton: NSButton {
    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsets(top: 0, left: 2.5, bottom: 0, right: 0) }
}
