#if os(macOS)
import AppKit
import SwiftUI

/// Shared preference. No animations are installed on an idle render loop.
/// AppKit transitions consult the same preference as SwiftUI views.
@MainActor
enum RuntimeMotion {
    static let preferenceKey = "animationsEnabled"
    static let quick: Double = 0.14
    static let standard: Double = 0.20

    static var appKitEnabled: Bool {
        UserDefaults.standard.bool(forKey: preferenceKey)
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }
}

private struct RuntimeMotionScope: ViewModifier {
    @AppStorage("animationsEnabled") private var enabled = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.transaction { transaction in
            if !enabled || reduceMotion {
                transaction.animation = nil
                transaction.disablesAnimations = true
            }
        }
    }
}

extension View {
    /// Apply at the hosting root. Explicit AppKit animations still need their own guard.
    func runtimeMotionScope() -> some View {
        modifier(RuntimeMotionScope())
    }
}
#endif
