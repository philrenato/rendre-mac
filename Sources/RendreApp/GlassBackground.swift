import AppKit

/// The chrome's backgrounds from one place: Liquid Glass (NSGlassEffectView) on macOS 26 and later, an
/// NSVisualEffectView with the role's material before that. A panel puts the backdrop at the back of its own
/// subviews and lays its content over it.
@MainActor
enum GlassBackground {
    enum Role {
        /// A panel or card floating over the stage (left column, cards, A / B HUD).
        case panel
        /// The drawers beside the stage.
        case sidebar
        /// A progress box over the stage.
        case hud
    }

    /// Glass needs macOS 26; RENDRE_GATE_MUTATION glassPlain (script runs only) returns bare views for `panel`'s red run.
    static var isGlass: Bool {
        if #available(macOS 26, *) { return !plain }
        return false
    }
    private static let plain = TestScript.path != nil
        && (AppPaths.env("RENDRE_GATE_MUTATION") ?? "").split(separator: ",").contains("glassPlain")
    /// RENDRE_GATE_MUTATION panelFollowsLight (script runs only): the stage's panels keep the window's appearance, `panel`'s red run.
    static let followsLight = TestScript.path != nil
        && (AppPaths.env("RENDRE_GATE_MUTATION") ?? "").split(separator: ",").contains("panelFollowsLight")

    /// The backdrop for `role`; `fallback` builds the pre-26 view on any system.
    static func make(_ role: Role, cornerRadius: CGFloat = 0, fallback: Bool = false) -> NSView {
        if plain && !fallback { return NSView() }
        // Over the stage, glass takes the render's light (near white over a white studio), so a panel or HUD is the
        // drawers' own gray, nearly opaque, on every system. A fill inside the glass (its contentView) looked the same
        // but took right-clicks off the PARTS rows.
        if role != .sidebar, #available(macOS 26, *), !fallback { return PanelFill(cornerRadius: cornerRadius) }
        if #available(macOS 26, *), !fallback {
            let g = NSGlassEffectView()
            g.style = .regular
            g.cornerRadius = cornerRadius
            // A tint toward the window background keeps the drawers' labels readable.
            g.tintColor = NSColor.windowBackgroundColor.withAlphaComponent(0.55)
            return g
        }
        let v = NSVisualEffectView()
        switch role {
        case .panel: v.material = .windowBackground; v.blendingMode = .withinWindow; v.state = .active
        case .sidebar: v.material = .sidebar; v.blendingMode = .behindWindow; v.state = .followsWindowActiveState
        case .hud: v.material = .hudWindow; v.blendingMode = .withinWindow; v.state = .active
        }
        if cornerRadius > 0 { v.wantsLayer = true; v.layer?.cornerRadius = cornerRadius; v.layer?.masksToBounds = true }
        if role != .sidebar { install(PanelFill(cornerRadius: cornerRadius), in: v) }
        return v
    }


    /// Adds `backdrop` to `host` behind every other subview, pinned to its edges. A host over the drawers' gray
    /// (PanelFill, or a pre-26 effect view holding one) takes the dark appearance, so its text and icons stay light in
    /// Light mode too.
    static func install(_ backdrop: NSView, in host: NSView) {
        if !followsLight, backdrop is PanelFill || backdrop.subviews.contains(where: { $0 is PanelFill }) { host.appearance = PanelFill.appearance }
        backdrop.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(backdrop, positioned: .below, relativeTo: nil)
        NSLayoutConstraint.activate([
            backdrop.leadingAnchor.constraint(equalTo: host.leadingAnchor), backdrop.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            backdrop.topAnchor.constraint(equalTo: host.topAnchor), backdrop.bottomAnchor.constraint(equalTo: host.bottomAnchor),
        ])
    }

    /// `content` inside an NSGlassEffectContainerView on macOS 26 and later, so its glass children render as one
    /// batch without merging; `content` itself before that. The caller adds the returned view.
    static func group(_ content: NSView) -> NSView {
        guard isGlass, #available(macOS 26, *) else { return content }
        let c = NSGlassEffectContainerView()
        c.translatesAutoresizingMaskIntoConstraints = false
        c.contentView = content
        content.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: c.leadingAnchor), content.trailingAnchor.constraint(equalTo: c.trailingAnchor),
            content.topAnchor.constraint(equalTo: c.topAnchor), content.bottomAnchor.constraint(equalTo: c.bottomAnchor),
        ])
        return c
    }
}

/// The drawers' gray under a floating panel or HUD, so the chrome over the stage reads as the drawers beside it over
/// any render: rgb(68, 69, 73), the Dark drawer measured on screen, in Light mode too (dark everywhere).
/// `alpha` leaves it a little see-through. What sits on it draws in `appearance` (GlassBackground.install).
@MainActor
final class PanelFill: NSView {
    static let alpha: CGFloat = 0.92
    static let color = NSColor(srgbRed: 68 / 255, green: 69 / 255, blue: 73 / 255, alpha: 1)
    /// The appearance of every view over the fill: dark, whatever the system's.
    static let appearance = NSAppearance(named: .darkAqua)

    init(cornerRadius: CGFloat) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = cornerRadius
        layer?.masksToBounds = cornerRadius > 0
    }
    required init?(coder: NSCoder) { fatalError() }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() { layer?.backgroundColor = Self.color.withAlphaComponent(Self.alpha).cgColor }
    // clicks belong to the panel's own controls and to the panel, never to the fill
    override func hitTest(_ point: NSPoint) -> NSView? { let v = super.hitTest(point); return v === self ? nil : v }
}

/// A view whose background is GlassBackground's backdrop for its role.
@MainActor
class GlassPanel: NSView {
    let backdrop: NSView

    init(frame: NSRect, role: GlassBackground.Role, cornerRadius: CGFloat = 0) {
        backdrop = GlassBackground.make(role, cornerRadius: cornerRadius)
        super.init(frame: frame)
        GlassBackground.install(backdrop, in: self)
        // the drawers too stay dark in Light mode ("All dark, everywhere"): their glass tint and every label on them
        // resolve in the dark appearance (Materials turned light gray in aqua)
        if role == .sidebar, !GlassBackground.followsLight { appearance = PanelFill.appearance }
    }
    required init?(coder: NSCoder) { fatalError() }
}
