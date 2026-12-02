#if os(macOS)
import AppKit
import SwiftUI

// MARK: - Metrics

/// Spacing scale shared by the runtime windows (dictionary, settings, dictation
/// panel), extracted from the dictionary window's visual language. Component
/// gaps that fall between steps (for example the panel's tight caption strip)
/// stay local to the component on purpose.
enum RuntimeSpacing {
    /// Gaps inside a component: search fields, list rows, chip internals.
    static let xs: CGFloat = 8
    /// Related controls and notice internals.
    static let s: CGFloat = 12
    /// Window-level horizontal padding for scroll content.
    static let m: CGFloat = 16
    /// Page headers, editor and card content padding.
    static let l: CGFloat = 20
}

/// Corner radii shared by the runtime windows: fields and insets are 8; cards,
/// chips and notices are 12. The dictation panel keeps its own 22 pt shell
/// because it is the window edge, not an inset surface.
enum RuntimeRadius {
    static let field: CGFloat = 8
    static let card: CGFloat = 12
}

// MARK: - Typography

/// Type scale for the runtime windows. Titles use the rounded design; body
/// copy stays on the standard text styles so system text settings keep working.
enum RuntimeTypography {
    /// Window header title (dictionary header, settings page title).
    static let windowTitle = Font.system(size: 18, weight: .semibold, design: .rounded)
    /// Card and section headers.
    static let sectionHeader: Font = .headline
    /// Labels directly above inputs.
    static let fieldLabel: Font = .callout.weight(.medium)
    /// Sidebar list rows.
    static let sidebarItem: Font = .system(size: 13, weight: .medium)
    /// Helper text and captions under inputs.
    static let help: Font = .caption
    /// Large decorative symbols in empty states.
    static let emptyStateSymbol: Font = .title2
}

// MARK: - SF Symbols

/// Fixed metric anchors for standalone symbols. Symbols that ride on text
/// (`Label`, `Button`) keep the surrounding text style instead.
enum RuntimeSymbolMetrics {
    /// Header chip symbol point size.
    static let header: CGFloat = 22
    /// Header chip square side.
    static let headerChip: CGFloat = 40
}

/// Accent-tinted header chip at the top of utility windows (the dictionary
/// header icon).
struct RuntimeHeaderIcon: View {
    let systemName: String

    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: RuntimeSymbolMetrics.header, weight: .medium))
            .foregroundStyle(Color.accentColor)
            .frame(width: RuntimeSymbolMetrics.headerChip, height: RuntimeSymbolMetrics.headerChip)
            .background(RuntimeFill.accentChip, in: RoundedRectangle(cornerRadius: RuntimeRadius.card))
            .accessibilityHidden(true)
    }
}

// MARK: - Fills

/// Translucent fill vocabulary drawn on glass surfaces, extracted from the
/// dictionary window. Each overlay has an opaque system equivalent that
/// replaces it when glass is unavailable; the surface modifiers below own that
/// swap so call sites stay declarative.
enum RuntimeFill {
    /// Editable text surfaces over glass (alias editor, preview input).
    static let inputOverlay = Color.primary.opacity(0.06)
    /// Compact search fields.
    static let searchOverlay = Color.primary.opacity(0.05)
    /// Read-only readouts and card containers.
    static let readoutOverlay = Color.primary.opacity(0.04)
    /// Accent-tinted icon chips.
    static let accentChip = Color.accentColor.opacity(0.10)
    /// Accent-tinted notice backgrounds.
    static let accentNotice = Color.accentColor.opacity(0.08)
    /// Hairline border on input surfaces.
    static let inputBorder = Color.primary.opacity(0.12)
    /// Hairline border on cards.
    static let cardBorder = Color.primary.opacity(0.06)
}

// MARK: - Surfaces

/// Shared predicate: the global glass preference and the accessibility
/// reduce-transparency setting must both permit translucency.
enum RuntimeTransparency {
    static func isAllowed(liquidGlassEnabled: Bool, reduceTransparency: Bool) -> Bool {
        liquidGlassEnabled && !reduceTransparency
    }
}

/// Editable text surface: translucent fill on glass, opaque text background
/// otherwise, plus a hairline border. Apply to TextEditor/TextField content
/// that already carries its own padding.
private struct RuntimeInputSurfaceModifier: ViewModifier {
    @AppStorage("liquidGlassEnabled") private var liquidGlassEnabled = true
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: RuntimeRadius.field)
        let opaque = !RuntimeTransparency.isAllowed(liquidGlassEnabled: liquidGlassEnabled, reduceTransparency: reduceTransparency)
        return content
            .background(opaque ? Color(nsColor: .textBackgroundColor) : RuntimeFill.inputOverlay, in: shape)
            .overlay(shape.strokeBorder(RuntimeFill.inputBorder))
    }
}

/// Read-only inset surface (readouts). Deliberately translucent with no opaque
/// fallback, matching the dictionary preview output; content that must stay
/// fully legible without glass belongs on a card instead.
private struct RuntimeReadoutSurfaceModifier: ViewModifier {
    func body(content: Content) -> some View {
        content.background(RuntimeFill.readoutOverlay, in: RoundedRectangle(cornerRadius: RuntimeRadius.field))
    }
}

/// Card container: translucent fill on glass, control background otherwise,
/// plus a hairline border.
private struct RuntimeCardSurfaceModifier: ViewModifier {
    @AppStorage("liquidGlassEnabled") private var liquidGlassEnabled = true
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: RuntimeRadius.card)
        let opaque = !RuntimeTransparency.isAllowed(liquidGlassEnabled: liquidGlassEnabled, reduceTransparency: reduceTransparency)
        return content
            .background(opaque ? Color(nsColor: .controlBackgroundColor) : RuntimeFill.readoutOverlay, in: shape)
            .overlay(shape.strokeBorder(RuntimeFill.cardBorder))
    }
}

extension View {
    /// Editable text surface with the liquid-glass / reduce-transparency
    /// fallback to `textBackgroundColor`.
    func runtimeInputSurface() -> some View {
        modifier(RuntimeInputSurfaceModifier())
    }

    /// Read-only inset surface (preview output rows).
    func runtimeReadoutSurface() -> some View {
        modifier(RuntimeReadoutSurfaceModifier())
    }

    /// Card container with the fallback to `controlBackgroundColor`.
    func runtimeCardSurface() -> some View {
        modifier(RuntimeCardSurfaceModifier())
    }
}

// MARK: - Button conventions

/// Button conventions (system styles; deliberately no custom wrapper):
/// - Primary window action: `.buttonStyle(.borderedProminent)` with a keyboard
///   shortcut (see the dictionary save button).
/// - Icon-only actions: `.buttonStyle(.borderless)` plus `.help` and an
///   explicit accessibility label; destructive icons get `role: .destructive`.
/// - Compact secondary actions in rows: `.controlSize(.small)`.
/// - Status text never masquerades as a button.
#endif
