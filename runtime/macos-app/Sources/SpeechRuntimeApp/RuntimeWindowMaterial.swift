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
                RuntimeWindowMaterial().ignoresSafeArea()
            } else {
                Color(nsColor: .windowBackgroundColor).ignoresSafeArea()
            }
        }
    }
}

/// Backing for borderless floating panels: the same always-on vibrancy clipped
/// to the panel's rounded shell, so corners stay translucent without a
/// rectangular AppKit shadow or opaque fill.
private struct RuntimePanelBackgroundModifier: ViewModifier {
    let cornerRadius: CGFloat
    @AppStorage("liquidGlassEnabled") private var liquidGlassEnabled = true
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius)
        let glass = RuntimeTransparency.isAllowed(liquidGlassEnabled: liquidGlassEnabled, reduceTransparency: reduceTransparency)
        return content.background {
            if glass {
                RuntimeWindowMaterial()
                    .ignoresSafeArea()
                    .clipShape(shape)
            } else {
                shape
                    .fill(Color(nsColor: .windowBackgroundColor))
                    .ignoresSafeArea()
            }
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
