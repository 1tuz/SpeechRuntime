#if os(macOS)
import AppKit
import KeyboardShortcuts

/// Global shortcuts for the menu-bar app. Defaults use ⌃⌥⌘ so they stay valid on
/// sandboxed macOS 15+ (Option alone is rejected without Command or Control).
enum AppKeyboardShortcutName {
    private static let baseModifiers: NSEvent.ModifierFlags = [.control, .option, .command]

    static let togglePanel = KeyboardShortcuts.Name(
        "shortcut.togglePanel",
        default: .init(.p, modifiers: baseModifiers))
    static let openLiveTranscription = KeyboardShortcuts.Name(
        "shortcut.openLiveTranscription",
        default: .init(.l, modifiers: baseModifiers))
    static let openDictionary = KeyboardShortcuts.Name(
        "shortcut.openDictionary",
        default: .init(.d, modifiers: baseModifiers))
    static let openSettings = KeyboardShortcuts.Name(
        "shortcut.openSettings",
        default: .init(.comma, modifiers: baseModifiers))
    static let toggleService = KeyboardShortcuts.Name(
        "shortcut.toggleService",
        default: .init(.r, modifiers: baseModifiers))

    static let all: [KeyboardShortcuts.Name] = [
        togglePanel,
        openLiveTranscription,
        openDictionary,
        openSettings,
        toggleService,
    ]

    static func label(for name: KeyboardShortcuts.Name) -> String {
        switch name {
        case togglePanel: L("shortcut.togglePanel")
        case openLiveTranscription: L("shortcut.openLiveTranscription")
        case openDictionary: L("shortcut.openDictionary")
        case openSettings: L("shortcut.openSettings")
        case toggleService: L("shortcut.toggleService")
        default: name.rawValue
        }
    }
}

@MainActor
protocol AppKeyboardShortcutTarget: AnyObject {
    func togglePanel()
    func openLiveTranscription()
    func openDictionary()
    func openSettings()
    func toggleServicePower()
}

@MainActor
enum AppKeyboardShortcutController {
    private static var installed = false

    static func install(target: AppKeyboardShortcutTarget) {
        guard !installed else { return }
        installed = true
        for name in AppKeyboardShortcutName.all {
            KeyboardShortcuts.onKeyUp(for: name) { [weak target] in
                guard let target else { return }
                perform(name, on: target)
            }
        }
    }

    private static func perform(_ name: KeyboardShortcuts.Name, on target: AppKeyboardShortcutTarget) {
        switch name {
        case AppKeyboardShortcutName.togglePanel: target.togglePanel()
        case AppKeyboardShortcutName.openLiveTranscription: target.openLiveTranscription()
        case AppKeyboardShortcutName.openDictionary: target.openDictionary()
        case AppKeyboardShortcutName.openSettings: target.openSettings()
        case AppKeyboardShortcutName.toggleService: target.toggleServicePower()
        default: break
        }
    }

    static func applyShortcut(to item: NSMenuItem, name: KeyboardShortcuts.Name) {
        item.setShortcut(for: name)
    }

    static func shortcutsPausedWhileMenuOpen() {
        KeyboardShortcuts.disable(AppKeyboardShortcutName.all)
    }

    static func shortcutsResumedAfterMenuClose() {
        KeyboardShortcuts.enable(AppKeyboardShortcutName.all)
    }
}

#endif