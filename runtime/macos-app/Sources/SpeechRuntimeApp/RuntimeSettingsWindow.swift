#if os(macOS)
import AppKit
import SwiftUI
import RuntimeUIModel

enum RuntimeSettingsTab: String, CaseIterable {
    case general, recognition, models, diagnostics
    static let preferenceKey = "runtimeSettingsTab"
    var title: String { L("settings.tab." + rawValue) }
    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .recognition: "waveform"
        case .models: "cpu"
        case .diagnostics: "chart.bar.xaxis"
        }
    }
}

@MainActor
final class RuntimeSettingsWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private weak var model: AppModel?

    func show(model: AppModel, liveModel: LiveTranscriptionModel, tab: RuntimeSettingsTab? = nil) {
        self.model = model
        if let tab { UserDefaults.standard.set(tab.rawValue, forKey: RuntimeSettingsTab.preferenceKey) }
        if let window {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            model.diagnosticsVisibilityChanged(UserDefaults.standard.string(forKey: RuntimeSettingsTab.preferenceKey) == RuntimeSettingsTab.diagnostics.rawValue)
            return
        }
        let hosting = NSHostingController(rootView: RuntimeSettingsView(model: model, liveModel: liveModel) { [weak self] selected in
            guard let self, self.window?.isVisible == true, self.window?.isMiniaturized == false else { return }
            self.model?.diagnosticsVisibilityChanged(selected == .diagnostics)
        })
        let window = NSWindow(contentViewController: hosting)
        window.title = L("settings")
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.setContentSize(NSSize(width: 620, height: 480))
        window.contentMinSize = NSSize(width: 540, height: 380)
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        self.window = window
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        model.diagnosticsVisibilityChanged(UserDefaults.standard.string(forKey: RuntimeSettingsTab.preferenceKey) == RuntimeSettingsTab.diagnostics.rawValue)
    }

    func windowWillClose(_ notification: Notification) {
        guard notification.object as? NSWindow === window else { return }
        model?.diagnosticsVisibilityChanged(false)
        window?.delegate = nil
        window = nil
    }
    func windowDidMiniaturize(_ notification: Notification) { model?.diagnosticsVisibilityChanged(false) }
    func windowDidDeminiaturize(_ notification: Notification) {
        model?.diagnosticsVisibilityChanged(UserDefaults.standard.string(forKey: RuntimeSettingsTab.preferenceKey) == RuntimeSettingsTab.diagnostics.rawValue)
    }
}

@MainActor
private struct RuntimeSettingsView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var liveModel: LiveTranscriptionModel
    let onTabChanged: (RuntimeSettingsTab) -> Void
    @AppStorage(RuntimeSettingsTab.preferenceKey) private var selectedTab = RuntimeSettingsTab.general.rawValue
    @AppStorage("animationsEnabled") private var animationsEnabled = false
    @AppStorage("liquidGlassEnabled") private var liquidGlassEnabled = true
    @AppStorage("finderNormalizeWithDictionary") private var finderNormalize = false
    @State private var languageSelection: AppLanguage = .storedValue()
    @State private var languageVersion = 0

    var body: some View {
        TabView(selection: $selectedTab) {
            general.tabItem { Label(RuntimeSettingsTab.general.title, systemImage: RuntimeSettingsTab.general.symbol) }.tag(RuntimeSettingsTab.general.rawValue)
            recognition.tabItem { Label(RuntimeSettingsTab.recognition.title, systemImage: RuntimeSettingsTab.recognition.symbol) }.tag(RuntimeSettingsTab.recognition.rawValue)
            models.tabItem { Label(RuntimeSettingsTab.models.title, systemImage: RuntimeSettingsTab.models.symbol) }.tag(RuntimeSettingsTab.models.rawValue)
            diagnostics.tabItem { Label(RuntimeSettingsTab.diagnostics.title, systemImage: RuntimeSettingsTab.diagnostics.symbol) }.tag(RuntimeSettingsTab.diagnostics.rawValue)
        }
        .padding(12)
        .runtimeMotionScope()
        .id(languageVersion)
        .onReceive(NotificationCenter.default.publisher(for: .appLanguageChanged)) { _ in languageVersion += 1 }
        .onChange(of: selectedTab, initial: true) { _, value in
            let tab = RuntimeSettingsTab(rawValue: value) ?? .general
            if value != tab.rawValue { selectedTab = tab.rawValue }
            onTabChanged(tab)
        }
    }

    private var general: some View {
        Form {
            Section(L("settings.group.appearance")) {
                Picker(L("language.title"), selection: $languageSelection) {
                    Text(L("language.system")).tag(AppLanguage.system)
                    Text(L("language.english")).tag(AppLanguage.en)
                    Text(L("language.russian")).tag(AppLanguage.ru)
                }.onChange(of: languageSelection) { _, value in
                    value.store()
                    NotificationCenter.default.post(name: .appLanguageChanged, object: nil)
                }
                Toggle(L("appearance.glass"), isOn: $liquidGlassEnabled)
                    .help(L("appearance.glass.note"))
                Toggle(L("appearance.animations"), isOn: $animationsEnabled)
                    .help(L("appearance.animations.note"))
            }
            Section(L("settings.group.launch")) {
                // Closure, not a bare `model.setLogin` reference: a direct method
                // reference loses its MainActor isolation and trips the SDK's
                // "@isolated(any) @Sendable" conversion warning on the CI toolchain.
                Toggle(L("permissions.login.title"), isOn: Binding(get: { model.loginEnabled }, set: { model.setLogin($0) }))
                    .help(L("permissions.login.note"))
                if model.loginNeedsApproval { Button(L("permissions.openSettings"), action: model.openLoginSettings) }
                Toggle(L("update.auto"), isOn: Binding(get: { model.autoUpdate }, set: { model.autoUpdate = $0 }))
                HStack {
                    Button(L("update.check"), action: { model.checkForUpdates(manual: true) }).disabled(model.checkingUpdates)
                    if model.checkingUpdates { ProgressView().controlSize(.small) }
                }
                if let message = model.updateMessage {
                    HStack(alignment: .top) {
                        Text(message).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        Button(action: model.dismissUpdateMessage) { Image(systemName: "xmark") }
                            .buttonStyle(.borderless).help(L("dismiss")).accessibilityLabel(L("dismiss"))
                    }
                }
            }
        }.formStyle(.grouped)
    }

    private var recognition: some View {
        Form {
            Section(L("settings.group.audio")) {
                Picker(L("live.mic-processing.title"), selection: $liveModel.micProcessing) {
                    Text(L("live.mic-processing.none")).tag(MicrophoneProcessingMode.none)
                    Text(L("live.mic-processing.apple")).tag(MicrophoneProcessingMode.appleVoice)
                    Text(L("live.local-vqe.toggle")).tag(MicrophoneProcessingMode.localVQE)
                }
                .help(L("live.mic-processing.note"))
                Toggle(L("live.smart-turn.toggle"), isOn: $liveModel.smartTurnEnabled)
                    .help(L("live.smart-turn.help"))
            }.disabled(liveModel.isRecording || liveModel.isStarting || liveModel.isStopping)
            Section(L("settings.group.text")) {
                Toggle(L("finder.normalize.title"), isOn: $finderNormalize)
                Text(L("finder.normalize.note")).font(.caption).foregroundStyle(.secondary)
            }
        }.formStyle(.grouped)
    }

    private var models: some View {
        Form {
            Section {
                ASRModelsSection(model: model, allowsSelectionControls: false)
                if !model.canChangeASRConfiguration {
                    Label(L("asr.quick.stop"), systemImage: "lock").font(.caption).foregroundStyle(.secondary)
                }
            }
            Section(L("settings.group.retention")) {
                Toggle(L("warm.title"), isOn: $model.keepModelWarm)
                    .help(L("warm.note"))
                Picker(L("idle.title"), selection: $model.idleMinutes) {
                    ForEach([5, 15, 30, 60], id: \.self) { value in
                        Text(String(format: L("idle.minutes"), value)).tag(value)
                    }
                }.disabled(model.keepModelWarm)
                    .onChange(of: model.idleMinutes) { _, _ in model.saveIdlePreference() }
                Text(L("idle.note")).font(.caption).foregroundStyle(.secondary)
                if model.prewarming { Label(L("warm.loading"), systemImage: "clock") }
            }
            Section { OptionalComponentsSection(store: model.optionalModels) }
        }.formStyle(.grouped)
    }

    /// Real installed artifact size for the selected model; a dash when nothing is
    /// on disk. Download state and the Neural Engine ledger are reported separately.
    private var selectedModelDiskSize: String {
        guard let id = model.selectedASRModelID else { return "—" }
        let path = id == GigaamModelSpec.id ? AppPaths.gigaamModel.path : AppPaths.model.path
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              let size = (attributes[.size] as? NSNumber)?.int64Value else { return "—" }
        return ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
    }

    private var diagnostics: some View {
        Form {
            Section(L("settings.group.resources")) {
                LabeledContent(L("metric.cpuProcesses"), value: RuntimeMetricFormat.cpu(model.cpuPercent)).help(L("metric.cpuHelp"))
                LabeledContent(L("metric.footprint"), value: RuntimeMetricFormat.bytes(model.footprintBytes)).help(L("metric.footprintHelp"))
                LabeledContent(L("metric.rss"), value: RuntimeMetricFormat.bytes(model.rssBytes))
                LabeledContent(L("metric.ane"), value: RuntimeMetricFormat.bytes(model.neuralBytes)).help(L("metric.aneHelp"))
                LabeledContent(L("metric.modelDisk"), value: selectedModelDiskSize)
                LabeledContent(L("metric.sessions"), value: model.running ? String(model.sessions) : "—")
                LabeledContent(L("metric.queue"), value: model.queue.map(String.init) ?? "—")
                ForEach(model.processUsage?.rows ?? []) { row in
                    LabeledContent(L(row.role.localizationKey)) {
                        VStack(alignment: .trailing, spacing: 3) {
                            Text(RuntimeMetricFormat.bytes(row.footprintBytes)).monospacedDigit()
                            Text("CPU: \(RuntimeMetricFormat.cpu(row.cpuPercent)) · RSS: \(RuntimeMetricFormat.bytes(row.rssBytes))")
                                .font(.caption2).foregroundStyle(.secondary).monospacedDigit()
                        }
                    }
                }
                Text(L("metric.scopeNote")).font(.caption).foregroundStyle(.secondary)
            }
            Section(L("settings.group.service")) {
                LabeledContent("API", value: "127.0.0.1:8477 · v1").textSelection(.enabled)
                LabeledContent(L("capability.timestamps"), value: RuntimeCapabilities.timestamps ? L("capability.value.true") : L("capability.value.false"))
                Button(action: model.revealFiles) { Label(L("files.open"), systemImage: "folder") }
                Button(action: model.showLog) { Label(L("log"), systemImage: "doc.text.magnifyingglass") }
            }
        }.formStyle(.grouped)
    }
}

enum RuntimeMetricFormat {
    static func cpu(_ value: Double?) -> String {
        value.map { String(format: "%.1f %%", $0) } ?? "—"
    }
    static func bytes(_ value: UInt64?) -> String {
        value.map { String(format: "%.0f MiB", Double($0) / 1_048_576) } ?? "—"
    }
}
#endif
