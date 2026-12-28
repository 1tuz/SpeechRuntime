#if os(macOS)
import AppKit
import Combine
import KeyboardShortcuts
import SpeechTextTools
import SwiftUI
import UniformTypeIdentifiers

@main
@MainActor
struct SpeechRuntimeApplication {
    static func main() {
        if CommandLine.arguments.contains("--check-packaged-resources") {
            checkPackagedResourcesAndExit()
        }
        let application = NSApplication.shared
        let delegate = MenuApplicationDelegate()
        application.setActivationPolicy(.accessory)
        application.delegate = delegate
        withExtendedLifetime(delegate) { application.run() }
    }

    private static func checkPackagedResourcesAndExit() -> Never {
        guard Bundle.main.bundleURL.pathExtension == "app",
              let resources = AppResources.bundle(),
              let icon = resources.image(forResource: "MenuBarIcon"), icon.isValid else {
            fputs("Packaged menu icon is unavailable.\n", stderr)
            exit(1)
        }
        for language in ["en", "ru"] {
            guard let table = resources.url(forResource: "Localizable", withExtension: "strings",
                                            subdirectory: nil, localization: language),
                  let bundle = Bundle(url: table.deletingLastPathComponent()),
                  bundle.localizedString(forKey: "menu.openPanel", value: nil, table: nil) != "menu.openPanel" else {
                fputs("Packaged localization is unavailable: \(language).\n", stderr)
                exit(1)
            }
        }
        // pbs matches the Finder service by the UTIs of the selected files (NSSendFileTypes);
        // a pasteboard NSSendTypes entry is registered but never offered. Without NSRequiredContext
        // the system registers the service but does not present it in the Services menu.
        guard let services = Bundle.main.object(forInfoDictionaryKey: "NSServices") as? [[String: Any]],
              let service = services.first,
              let item = (service["NSMenuItem"] as? [String: Any])?["default"] as? String, !item.isEmpty,
              let portName = service["NSPortName"] as? String, portName == "SpeechRuntimeFinderService",
              let message = service["NSMessage"] as? String, message == "transcribeFiles",
              service["NSRequiredContext"] != nil,
              let fileTypes = service["NSSendFileTypes"] as? [String],
              fileTypes.allSatisfy({ UTType($0)?.conforms(to: .audiovisualContent) == true }) else {
            fputs("Packaged Finder service declaration is invalid.\n", stderr)
            exit(1)
        }
        for language in ["en", "ru"] {
            guard let table = Bundle.main.url(forResource: "ServicesMenu", withExtension: "strings",
                                              subdirectory: nil, localization: language),
                  let data = try? Data(contentsOf: table),
                  let strings = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: String],
                  let title = strings[item], !title.isEmpty else {
                fputs("Packaged Finder service title is unavailable: \(language).\n", stderr)
                exit(1)
            }
        }
        _ = NSApplication.shared
        let probe = AppShortcutRecorderField(for: AppKeyboardShortcutName.togglePanel)
        guard KeyboardShortcuts.getShortcut(for: AppKeyboardShortcutName.togglePanel) != nil else {
            fputs("Default keyboard shortcut failed to register.\n", stderr)
            exit(1)
        }
        _ = probe
        guard let bundledDictionary = resources.url(forResource: "BundledDictionary", withExtension: "json"),
              let bundledData = try? Data(contentsOf: bundledDictionary),
              let bundledDocument = try? JSONDecoder().decode(DictionaryDocument.self, from: bundledData),
              (try? bundledDocument.validate()) != nil else {
            fputs("Packaged default dictionary is invalid or missing.\n", stderr)
            exit(1)
        }
        print("Packaged resources OK.")
        exit(0)
    }
}

@MainActor
final class MenuApplicationDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate, NSMenuDelegate,
    AppKeyboardShortcutTarget {
    private let model = AppModel()
    // Created in applicationDidFinishLaunching: the readiness probe closure needs
    // the model, and the Finder service provider needs the finished queue.
    private var finderQueue: FinderTranscriptionQueue!
    private var finderService: FinderServiceProvider?
    private var item: NSStatusItem!
    private var wizardController: SetupWizardController?
    private let settingsWindow = RuntimeSettingsWindowController()
    private let popover = NSPopover()
    private let liveModel = LiveTranscriptionModel()
    private let liveWindow = LiveTranscriptionWindowController()
    private var observation: AnyCancellable?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Launch Services usually enforces this; also guard explicit double execution.
        if let id = Bundle.main.bundleIdentifier,
           let other = NSRunningApplication.runningApplications(withBundleIdentifier: id)
              .first(where: { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }) {
            other.activate()
            NSApp.terminate(nil); return
        }
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        finderQueue = FinderTranscriptionQueue(
            normalizeWithDictionary: UserDefaults.standard.object(forKey: "finderNormalizeWithDictionary") as? Bool ?? true,
            cleanupWhitespace: UserDefaults.standard.object(forKey: "transcriptCleanupEnabled") as? Bool ?? true,
            paragraphPauseMs: UInt64(max(0, UserDefaults.standard.object(forKey: "transcriptParagraphPauseThresholdMs") as? Int ?? 2_000)),
            currentOptions: {
                let defaults = UserDefaults.standard
                let enabled = defaults.object(forKey: "finderNormalizeWithDictionary") as? Bool ?? true
                return FinderNormalizationOptions(enabled: enabled,
                    cleanup: defaults.object(forKey: "transcriptCleanupEnabled") as? Bool ?? true,
                    paragraphPauseMs: UInt64(max(0, defaults.object(forKey: "transcriptParagraphPauseThresholdMs") as? Int ?? 2_000)))
            },
            ensureRuntimeReady: { [weak model] in
                guard let model else { throw AppFailure(L("finder.error.serviceOff")) }
                guard !model.updating, !model.busy else { throw AppFailure(L("update.block.busy")) }
                // Readiness probe only: an implicit Finder request must never
                // start the daemon, so an off service is reported, not started.
                // Each attempt is bounded well below the API client's 8 s request
                // timeout so a hung daemon cannot park the HUD in "checking".
                for attempt in 0..<(model.running ? 1 : 2) {
                    let ready: Bool = await withTaskGroup(of: Bool.self) { group in
                        group.addTask { (try? await model.api.health())?.hasWorker == true }
                        group.addTask {
                            try? await Task.sleep(nanoseconds: 1_500_000_000)
                            return false
                        }
                        let first = await group.next() ?? false
                        group.cancelAll()
                        return first
                    }
                    if ready { return }
                    guard attempt == 0 else { break }
                    try await Task.sleep(nanoseconds: 300_000_000)
                }
                throw AppFailure(L("finder.error.serviceOff"))
            }
        )
        FinderQueueWindowController.shared.openPanel = { [weak self] in self?.showPanel() }
        let provider = FinderServiceProvider(queue: finderQueue) { [weak model] in model?.selectedASRModelID }
        finderService = provider
        NSRegisterServicesProvider(provider, "SpeechRuntimeFinderService")
        NSUpdateDynamicServices()
        item.button?.target = self
        item.button?.action = #selector(statusItemAction(_:))
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        item.button?.toolTip = "Speech Runtime"
        popover.behavior = .transient
        popover.animates = RuntimeMotion.appKitEnabled
        popover.delegate = self
        let hosting = NSHostingController(rootView: RuntimePanel(model: model, openDictionary: { [weak self] in
            self?.openDictionary()
        }, startLiveTranscription: { [weak self] in self?.openLiveTranscription() },
            openSettings: { [weak self] tab in self?.presentSettings(tab) }))
        hosting.sizingOptions = [.intrinsicContentSize, .preferredContentSize]
        popover.contentViewController = hosting
        observation = model.$phase.sink { [weak self] _ in
            DispatchQueue.main.async { self?.updateIcon() }
        }
        let menu = NSMenu()
        let commands = NSMenu()
        let quit = NSMenuItem(title: L("quit.note"), action: #selector(quitOnlyUI), keyEquivalent: "q")
        quit.target = self
        let setup = NSMenuItem(title: L("menu.setup"), action: #selector(runSetup), keyEquivalent: "")
        setup.target = self
        commands.insertItem(setup, at: 0)
        let settings = NSMenuItem(title: L("settings.open"), action: #selector(openSettings), keyEquivalent: ",")
        settings.target = self
        commands.insertItem(settings, at: 1)
        commands.addItem(.separator())
        commands.addItem(quit)
        let appMenuItem = NSMenuItem(title: "Speech Runtime", action: nil, keyEquivalent: "")
        commands.title = "Speech Runtime"
        menu.addItem(appMenuItem)
        appMenuItem.submenu = commands
        NSApp.mainMenu = menu
        // First run: present setup once; later runs keep the plain panel.
        if UserDefaults.standard.object(forKey: "setupCompleted") == nil { runSetup() }
        AppKeyboardShortcutController.install(target: self)
        model.launch()
    }
    @objc private func runSetup() {
        if wizardController == nil { wizardController = SetupWizardController(model: model) }
        wizardController?.show { [weak self] turnOn in
            guard turnOn else { return }
            self?.model.enable()
        }
    }
    /// Left click toggles the panel; right click opens a full context menu with
    /// the most common actions, so the status icon is usable without the popover.
    @objc private func statusItemAction(_ sender: NSStatusBarButton?) {
        if let event = NSApp.currentEvent, event.type == .rightMouseUp {
            statusMenu(for: sender).popUp(positioning: nil, at: .zero, in: sender)
        } else {
            togglePanel()
        }
    }

    private func statusMenu(for button: NSView?) -> NSMenu {
        let menu = NSMenu()
        menu.delegate = self
        let open = NSMenuItem(title: L("menu.openPanel"), action: #selector(togglePanel), keyEquivalent: "")
        open.target = self
        AppKeyboardShortcutController.applyShortcut(to: open, name: AppKeyboardShortcutName.togglePanel)
        menu.addItem(open)
        let live = NSMenuItem(title: L("live.open"), action: #selector(openLiveTranscription), keyEquivalent: "")
        live.target = self
        AppKeyboardShortcutController.applyShortcut(to: live, name: AppKeyboardShortcutName.openLiveTranscription)
        menu.addItem(live)
        let dictionary = NSMenuItem(title: L("dictionary.title"), action: #selector(openDictionary), keyEquivalent: "")
        dictionary.target = self
        AppKeyboardShortcutController.applyShortcut(to: dictionary, name: AppKeyboardShortcutName.openDictionary)
        menu.addItem(dictionary)
        menu.addItem(.separator())
        let onOff = NSMenuItem(
            title: model.running ? L("power.off") : L("power.on"),
            action: #selector(toggleServicePower),
            keyEquivalent: ""
        )
        onOff.target = self
        AppKeyboardShortcutController.applyShortcut(to: onOff, name: AppKeyboardShortcutName.toggleService)
        menu.addItem(onOff)
        let setup = NSMenuItem(title: L("menu.setup"), action: #selector(runSetup), keyEquivalent: "")
        setup.target = self
        menu.addItem(setup)
        let settings = NSMenuItem(title: L("settings.open"), action: #selector(openSettings), keyEquivalent: "")
        settings.target = self
        AppKeyboardShortcutController.applyShortcut(to: settings, name: AppKeyboardShortcutName.openSettings)
        menu.addItem(settings)
        let log = NSMenuItem(title: L("log"), action: #selector(openLog), keyEquivalent: "")
        log.target = self
        menu.addItem(log)
        menu.addItem(.separator())
        let check = NSMenuItem(title: L("update.check"), action: #selector(checkForUpdates), keyEquivalent: "")
        check.target = self
        menu.addItem(check)
        menu.addItem(.separator())
        let quit = NSMenuItem(title: L("quit.title"), action: #selector(quitOnlyUI), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
        return menu
    }
    @objc func toggleServicePower() { model.togglePower() }
    @objc func openLiveTranscription() {
        popover.performClose(nil)
        let start = { [weak self] in
            guard let self else { return }
            guard !self.model.updating, !self.model.busy else {
                self.liveModel.reportStartFailure(L("update.block.busy")); return
            }
            guard self.model.running else {
                self.liveModel.reportStartFailure(L("finder.error.serviceOff")); return
            }
            guard let selected = self.model.selectedASRModelID else {
                self.liveModel.reportStartFailure(L("asr.error.selectFirst")); return
            }
            self.liveModel.start(model: selected,
                                 normalize: UserDefaults.standard.object(forKey: "finderNormalizeWithDictionary") as? Bool ?? true,
                                 cleanup: UserDefaults.standard.object(forKey: "transcriptCleanupEnabled") as? Bool ?? true,
                                 paragraphPauseMs: UInt64(max(0, UserDefaults.standard.object(forKey: "transcriptParagraphPauseThresholdMs") as? Int ?? 2_000)))
        }
        // Let the transient popover finish dismissing before presenting a
        // separate key panel; otherwise its dismissal can hide the new window.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.liveWindow.show(model: self.liveModel, start: start)
            start()
        }
    }
    @objc func openDictionary() {
        popover.performClose(nil)
        DictionaryWindowController.shared.show()
    }
    @objc func openSettings() { presentSettings(nil) }
    private func presentSettings(_ tab: RuntimeSettingsTab?) {
        popover.performClose(nil)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.settingsWindow.show(model: self.model, liveModel: self.liveModel, tab: tab)
        }
    }
    @objc private func openLog() { model.showLog() }
    @objc private func checkForUpdates() { model.checkForUpdates(manual: true) }

    @objc func togglePanel() {
        if popover.isShown { popover.performClose(nil) }
        else if let button = item.button {
            NSApp.activate(ignoringOtherApps: true)
            popover.animates = RuntimeMotion.appKitEnabled
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        }
    }
    /// Opens the panel unconditionally from a non-activating surface (the Finder
    /// HUD). That surface never makes the app key, and a transient popover shown
    /// by an inactive app is dismissed at once, so the app is activated first and
    /// the popover is presented on the next run-loop turn, after activation.
    func showPanel() {
        FinderQueueWindowController.shared.hideFromOutside()
        guard let button = item.button else { return }
        if !popover.isShown { NSApp.activate(ignoringOtherApps: true) }
        DispatchQueue.main.async { [weak self, weak button] in
            guard let self, let button, !self.popover.isShown else { return }
            self.popover.animates = RuntimeMotion.appKitEnabled
            self.popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        }
    }
    @objc private func quitOnlyUI() { model.quitUI() }
    private func updateIcon() {
        // Template PNG glyph recolored by macOS to match menu-bar appearance.
        var image = AppResources.bundle()?.image(forResource: "MenuBarIcon")
        if image == nil { image = NSImage(systemSymbolName: "waveform", accessibilityDescription: nil) }
        image?.isTemplate = true
        if let image {
            image.size = NSSize(width: 18, height: 18)
            image.accessibilityDescription = model.statusText
        }
        item.button?.image = image
        item.button?.toolTip = "Speech Runtime \u{2014} " + model.statusText
    }
    func menuWillOpen(_ menu: NSMenu) {
        AppKeyboardShortcutController.shortcutsPausedWhileMenuOpen()
    }

    func menuDidClose(_ menu: NSMenu) {
        AppKeyboardShortcutController.shortcutsResumedAfterMenuClose()
    }

    func popoverDidShow(_ notification: Notification) { model.visibilityChanged(true) }
    func popoverDidClose(_ notification: Notification) {
        model.visibilityChanged(false)
        // The pill was set aside for the panel; bring it back if work is still
        // in flight (the controller is a no-op when nothing is running).
        FinderQueueWindowController.shared.restoreAfterPanel()
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !popover.isShown { togglePanel() }
        return true
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if model.updateRelaunchArmed { return .terminateNow }
        return DictionaryWindowController.shared.canTerminate() ? .terminateNow : .terminateCancel
    }
    // No termination handler stops the LaunchAgent. UI lifetime is intentionally independent.
}
#else
import Foundation
@main struct UnsupportedPlatform {
    static func main() { print("Speech Runtime UI requires macOS 15 or later on Apple Silicon.") }
}
#endif
