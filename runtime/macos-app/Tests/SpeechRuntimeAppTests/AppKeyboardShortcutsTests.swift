#if os(macOS)
import KeyboardShortcuts
import XCTest
@testable import SpeechRuntimeApp

final class AppKeyboardShortcutsTests: XCTestCase {
    func testDefaultShortcutsAreDistinct() {
        let shortcuts = AppKeyboardShortcutName.all.compactMap(\.defaultShortcut)
        XCTAssertEqual(shortcuts.count, AppKeyboardShortcutName.all.count)
        XCTAssertEqual(Set(shortcuts.map(signature)).count, shortcuts.count)
    }

    func testShortcutLabelsAreLocalizedKeys() {
        for name in AppKeyboardShortcutName.all {
            let label = AppKeyboardShortcutName.label(for: name)
            XCTAssertFalse(label.isEmpty)
            XCTAssertFalse(label.hasPrefix("shortcut."))
        }
    }

    @MainActor
    func testShortcutRecorderFieldInitializesWithoutKeyboardShortcutsBundleModule() {
        _ = AppShortcutRecorderField(for: AppKeyboardShortcutName.togglePanel)
    }

    private func signature(_ shortcut: KeyboardShortcuts.Shortcut) -> String {
        "\(shortcut.carbonKeyCode)-\(shortcut.carbonModifiers)"
    }
}
#endif