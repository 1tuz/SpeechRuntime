#if os(macOS)
import AppKit
import Carbon.HIToolbox
import KeyboardShortcuts
import SwiftUI

/// Shortcut field that avoids KeyboardShortcuts' SwiftUI `Recorder` (it traps when
/// `Bundle.module` cannot resolve the SPM resource bundle in a packaged `.app`).
@MainActor
struct AppShortcutRecorderRow: View {
    let name: KeyboardShortcuts.Name
    let label: String

    var body: some View {
        LabeledContent(label) {
            AppShortcutRecorderRepresentable(name: name)
                .frame(minWidth: 130, idealWidth: 180, maxWidth: 220)
        }
    }
}

@MainActor
private struct AppShortcutRecorderRepresentable: NSViewRepresentable {
    let name: KeyboardShortcuts.Name

    func makeNSView(context: Context) -> AppShortcutRecorderField {
        AppShortcutRecorderField(for: name)
    }

    func updateNSView(_ field: AppShortcutRecorderField, context: Context) {
        field.shortcutName = name
    }
}

@MainActor
final class AppShortcutRecorderField: NSSearchField, NSSearchFieldDelegate {
    private let minimumWidth = 130.0
    private var canBecomeKey = false
    private var monitor: Any?
    private var nameObserver: NSObjectProtocol?
    private var resignKeyObserver: NSObjectProtocol?
    private var becomeKeyObserver: NSObjectProtocol?
    private var cancelButton: NSButtonCell?

    private var showsCancelButton: Bool {
        get { (cell as? NSSearchFieldCell)?.cancelButtonCell != nil }
        set { (cell as? NSSearchFieldCell)?.cancelButtonCell = newValue ? cancelButton : nil }
    }

    var shortcutName: KeyboardShortcuts.Name {
        didSet {
            guard shortcutName != oldValue else { return }
            refreshDisplay()
        }
    }

    override var canBecomeKeyView: Bool { canBecomeKey }

    override var intrinsicContentSize: NSSize {
        var size = super.intrinsicContentSize
        size.width = minimumWidth
        return size
    }

    init(for name: KeyboardShortcuts.Name) {
        self.shortcutName = name
        super.init(frame: NSRect(x: 0, y: 0, width: minimumWidth, height: 24))
        delegate = self
        placeholderString = L("settings.shortcuts.record")
        alignment = .center
        (cell as? NSSearchFieldCell)?.searchButtonCell = nil
        wantsLayer = true
        setContentHuggingPriority(.defaultHigh, for: .vertical)
        setContentHuggingPriority(.defaultHigh, for: .horizontal)
        cancelButton = (cell as? NSSearchFieldCell)?.cancelButtonCell
        refreshDisplay()
        nameObserver = NotificationCenter.default.addObserver(
            forName: .shortcutByNameDidChange, object: nil, queue: .main
        ) { [weak self] note in
            guard let self,
                  let changed = note.userInfo?["name"] as? KeyboardShortcuts.Name,
                  changed == shortcutName else { return }
            self.refreshDisplay()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidMoveToWindow() {
        guard let window else {
            resignKeyObserver = nil
            becomeKeyObserver = nil
            stopRecording()
            return
        }
        resignKeyObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification, object: window, queue: .main
        ) { [weak self] _ in
            self?.stopRecording()
            self?.window?.makeFirstResponder(nil)
        }
        becomeKeyObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main
        ) { [weak self] _ in self?.preventAutoFocus() }
        preventAutoFocus()
    }

    func controlTextDidChange(_ object: Notification) {
        if stringValue.isEmpty { KeyboardShortcuts.setShortcut(nil, for: shortcutName) }
        showsCancelButton = !stringValue.isEmpty
        if stringValue.isEmpty { focus() }
    }

    func controlTextDidEndEditing(_ object: Notification) { stopRecording() }

    override func becomeFirstResponder() -> Bool {
        guard window != nil else { return false }
        guard super.becomeFirstResponder() else { return false }
        placeholderString = L("settings.shortcuts.press")
        showsCancelButton = !stringValue.isEmpty
        hideCaret()
        AppKeyboardShortcutController.shortcutsPausedWhileMenuOpen()
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseUp, .rightMouseUp]) {
            [weak self] event in self?.handleRecording(event) ?? event
        }
        return true
    }

    private func handleRecording(_ event: NSEvent) -> NSEvent? {
        let margin = 3.0
        let click = convert(event.locationInWindow, from: nil)
        if (event.type == .leftMouseUp || event.type == .rightMouseUp),
           !bounds.insetBy(dx: -margin, dy: -margin).contains(click) {
            blur()
            return event
        }
        guard event.type == .keyDown || event.type == .keyUp else { return nil }
        let modifiers = recordingModifiers(for: event)
        if modifiers.isEmpty, event.specialKey == .tab { blur(); return event }
        if modifiers.isEmpty, event.keyCode == kVK_Escape { blur(); return nil }
        if modifiers.isEmpty,
           [.delete, .deleteForward, .backspace].contains(event.specialKey) {
            stringValue = ""
            KeyboardShortcuts.setShortcut(nil, for: shortcutName)
            showsCancelButton = false
            return nil
        }
        guard !modifiers.subtracting([.shift, .function]).isEmpty
                || event.specialKey?.isFunctionKeyForRecording == true,
              let shortcut = KeyboardShortcuts.Shortcut(event: event) else {
            NSSound.beep()
            return nil
        }
        if shortcut.isDisallowedForSandboxedHosts {
            blur()
            NSAlert.showModal(for: window, title: L("settings.shortcuts.conflictDisallowed"))
            focus()
            return nil
        }
        stringValue = "\(shortcut)"
        showsCancelButton = true
        KeyboardShortcuts.setShortcut(shortcut, for: shortcutName)
        blur()
        return nil
    }

    private func refreshDisplay() {
        stringValue = KeyboardShortcuts.getShortcut(for: shortcutName).map { "\($0)" } ?? ""
        showsCancelButton = !stringValue.isEmpty
    }

    private func stopRecording() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        placeholderString = L("settings.shortcuts.record")
        showsCancelButton = !stringValue.isEmpty
        restoreCaret()
        AppKeyboardShortcutController.shortcutsResumedAfterMenuClose()
    }

    private func preventAutoFocus() {
        canBecomeKey = false
        DispatchQueue.main.async { [weak self] in self?.canBecomeKey = true }
    }

    private func hideCaret() {
        (currentEditor() as? NSTextView)?.insertionPointColor = .clear
    }

    private func restoreCaret() {
        (currentEditor() as? NSTextView)?.insertionPointColor = .labelColor
    }

    private func focus() { window?.makeFirstResponder(self) }
    private func blur() { window?.makeFirstResponder(nil) }
}

private func recordingModifiers(for event: NSEvent) -> NSEvent.ModifierFlags {
    event.modifierFlags
        .intersection(.deviceIndependentFlagsMask)
        .subtracting([.capsLock, .numericPad])
}

private extension KeyboardShortcuts.Shortcut {
    var isDisallowedForSandboxedHosts: Bool {
        let os = ProcessInfo.processInfo.operatingSystemVersion
        guard os.majorVersion == 15, os.minorVersion <= 1,
              ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil else { return false }
        guard modifiers.contains(.option) else { return false }
        return modifiers.isDisjoint(with: [.command, .control, .function, .capsLock])
    }
}

private extension NSEvent.SpecialKey {
    var isFunctionKeyForRecording: Bool {
        switch self {
        case .f1, .f2, .f3, .f4, .f5, .f6, .f7, .f8, .f9, .f10, .f11, .f12,
             .f13, .f14, .f15, .f16, .f17, .f18, .f19, .f20: true
        default: false
        }
    }
}

extension Notification.Name {
    static let shortcutByNameDidChange = Notification.Name("KeyboardShortcuts_shortcutByNameDidChange")
}

private extension NSAlert {
    @discardableResult
    static func showModal(for window: NSWindow?, title: String, message: String? = nil,
                          buttonTitles: [String] = []) -> NSApplication.ModalResponse {
        let alert = NSAlert()
        alert.messageText = title
        if let message { alert.informativeText = message }
        for title in buttonTitles { alert.addButton(withTitle: title) }
        guard let window else { return alert.runModal() }
        alert.beginSheetModal(for: window) { code in NSApp.stopModal(withCode: code) }
        return NSApp.runModal(for: window)
    }
}

#endif