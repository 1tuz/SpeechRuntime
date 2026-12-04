#if os(macOS)
import AppKit
import SwiftUI

/// Always-on window vibrancy.
///
/// `NSVisualEffectView.state = .followsWindowActiveState` switches vibrancy off
/// as soon as the window stops being key, which made utility windows flip to a
/// flat, dimmed look whenever another app took focus. `.active` keeps the same
/// material rendered in every key state; AppKit still resolves it against the
/// current system appearance, so light/dark stays automatic. The material
/// intentionally stays `.underWindowBackground` + `.behindWindow` — the same
/// behind-window glass the system uses for sidebars and HUD panels.
struct RuntimeWindowMaterial: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .underWindowBackground
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

/// Backing for titled utility windows (dictionary, settings): always-on
/// vibrancy, or an opaque window color when the global glass preference is off
/// or the accessibility reduce-transparency setting is on.
private struct RuntimeWindowBackgroundModifier: ViewModifier {
    @AppStorage("liquidGlassEnabled") private var liquidGlassEnabled = true
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        content.background {
            if RuntimeTransparency.isAllowed(liquidGlassEnabled: liquidGlassEnabled, reduceTransparency: reduceTransparency) {
                windowGlass.ignoresSafeArea()
            } else {
                Color(nsColor: .windowBackgroundColor).ignoresSafeArea()
            }
        }
    }

    @ViewBuilder
    private var windowGlass: some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            GeometryReader { geometry in
                Color.clear
                    .frame(width: geometry.size.width, height: geometry.size.height)
                    .glassEffect(.regular, in: Rectangle())
            }
        } else {
            RuntimeWindowMaterial()
        }
        #else
        RuntimeWindowMaterial()
        #endif
    }
}

/// Backing for borderless floating panels. On macOS 26 the shell is the same
/// `glassEffect` as the Finder pill. Older systems keep vibrancy clipped to
/// the rounded shell, so corners stay translucent without an opaque fill.
private struct RuntimePanelBackgroundModifier: ViewModifier {
    let cornerRadius: CGFloat
    @AppStorage("liquidGlassEnabled") private var liquidGlassEnabled = true
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    @ViewBuilder
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius)
        if RuntimeTransparency.isAllowed(liquidGlassEnabled: liquidGlassEnabled, reduceTransparency: reduceTransparency) {
            panelGlass(content, shape: shape)
        } else {
            content.background {
                shape
                    .fill(Color(nsColor: .windowBackgroundColor))
                    .ignoresSafeArea()
            }
        }
    }

    @ViewBuilder
    private func panelGlass(_ content: Content, shape: RoundedRectangle) -> some View {
        // Borderless panels sit on a clear NSWindow. `glassEffect` on the content
        // leaves rectangular halos in the rounded corners; clipped vibrancy matches
        // the window mask without outlines (dictation panel, pre-26 Finder pill path).
        content.background {
            RuntimeWindowMaterial()
                .ignoresSafeArea()
                .clipShape(shape)
        }
    }
}

extension View {
    /// Window-scale background for titled utility windows.
    func runtimeWindowBackground() -> some View {
        modifier(RuntimeWindowBackgroundModifier())
    }

    /// Rounded shell background for borderless floating panels.
    func runtimePanelBackground(cornerRadius: CGFloat) -> some View {
        modifier(RuntimePanelBackgroundModifier(cornerRadius: cornerRadius))
    }
}
#endif
