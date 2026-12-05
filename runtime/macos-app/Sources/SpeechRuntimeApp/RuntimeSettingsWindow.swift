#if os(macOS)
import AppKit
import KeyboardShortcuts
import SwiftUI
import RuntimeUIModel
import SpeechRuntimeCore

enum RuntimeSettingsTab: String, CaseIterable {
    case general, shortcuts, recognition, models, connection, diagnostics, advanced
    static let preferenceKey = "runtimeSettingsTab"
    var title: String { L("settings.tab." + rawValue) }
    var showsMetrics: Bool { self == .diagnostics || self == .advanced }
    static var storedShowsMetrics: Bool {
        let value = UserDefaults.standard.string(forKey: preferenceKey) ?? ""
        return Self(rawValue: value)?.showsMetrics ?? false
    }
    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .shortcuts: "keyboard"
        case .recognition: "waveform"
        case .models: "cpu"
        case .connection: "network"
        case .diagnostics: "chart.bar.xaxis"
        case .advanced: "slider.horizontal.3"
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
            model.diagnosticsVisibilityChanged(RuntimeSettingsTab.storedShowsMetrics)
            return
        }
        let hosting = NSHostingController(rootView: RuntimeSettingsView(model: model, liveModel: liveModel) { [weak self] showsMetrics in
            guard let self, self.window?.isVisible == true, self.window?.isMiniaturized == false else { return }
            self.model?.diagnosticsVisibilityChanged(showsMetrics)
        })
        let window = NSWindow(contentViewController: hosting)
        window.title = L("settings")
        // `.fullSizeContentView` lets the content (and its vibrancy) extend under
        // the transparent titlebar; without it the titlebar strip stays clear.
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        // Match the dictionary window: transparent chrome over the shared
        // always-on vibrancy, so both windows read as the same material in
        // every key state instead of dimming on focus loss.
        window.titlebarAppearsTransparent = true
        window.isOpaque = false
        window.backgroundColor = .clear
        window.setContentSize(NSSize(width: 800, height: 560))
        window.contentMinSize = NSSize(width: 680, height: 440)
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        self.window = window
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        model.diagnosticsVisibilityChanged(RuntimeSettingsTab.storedShowsMetrics)
    }

    func windowWillClose(_ notification: Notification) {
        guard notification.object as? NSWindow === window else { return }
        model?.diagnosticsVisibilityChanged(false)
        window?.delegate = nil
        window = nil
    }
    func windowDidMiniaturize(_ notification: Notification) { model?.diagnosticsVisibilityChanged(false) }
    func windowDidDeminiaturize(_ notification: Notification) {
        model?.diagnosticsVisibilityChanged(RuntimeSettingsTab.storedShowsMetrics)
    }
}

@MainActor
private struct RuntimeSettingsView: View {
    @ObservedObject var model: AppModel
    // Observed only inside the recognition tab so live audio meters do not rebuild
    // every settings pane on each capture frame.
    let liveModel: LiveTranscriptionModel
    let onTabChanged: (Bool) -> Void
    @State private var metricsTabActive = RuntimeSettingsTab.storedShowsMetrics
    @AppStorage(RuntimeSettingsTab.preferenceKey) private var selectedTab = RuntimeSettingsTab.general.rawValue
    @AppStorage("animationsEnabled") private var animationsEnabled = false
    @AppStorage("liquidGlassEnabled") private var liquidGlassEnabled = true
    @AppStorage("finderNormalizeWithDictionary") private var finderNormalize = true
    @AppStorage("transcriptCleanupEnabled") private var transcriptCleanupEnabled = true
    @AppStorage("transcriptParagraphPauseThresholdMs") private var transcriptParagraphPauseThresholdMs = 2_000
    @State private var languageSelection: AppLanguage = .storedValue()
    @State private var languageVersion = 0
    @State private var connectionBindAddress = "127.0.0.1"
    @State private var connectionPort = "8477"
    @State private var connectionBasePath = ""
    @State private var connectionCorsOrigins = ""
    @State private var connectionRouteAliases = "{}"
    @State private var connectionProfiles = "{}"
    @State private var connectionMessage: String?
    @State private var connectionError: String?
    @State private var connectionTesting = false
    @State private var connectionPending = false
    @State private var shortcutsRevision = 0

    var body: some View {
        NavigationSplitView {
            List(selection: Binding<String?>(get: { selectedTab }, set: { selectedTab = $0 ?? RuntimeSettingsTab.general.rawValue })) {
                ForEach(RuntimeSettingsTab.allCases, id: \.rawValue) { tab in
                    Label(tab.title, systemImage: tab.symbol)
                        .tag(tab.rawValue as String?)
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            .navigationTitle(L("settings"))
            .frame(minWidth: 180, idealWidth: 205)
        } detail: {
            VStack(alignment: .leading, spacing: 0) {
                Text(currentTab.title)
                    .font(RuntimeTypography.windowTitle)
                    .padding(.horizontal, RuntimeSpacing.l)
                    .padding(.top, RuntimeSpacing.l)
                    .padding(.bottom, RuntimeSpacing.s)
                ScrollView {
                    selectedContent
                        .padding(.horizontal, RuntimeSpacing.m)
                        .padding(.bottom, RuntimeSpacing.l)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .runtimeWindowBackground()
        .runtimeMotionScope()
        .animation(nil, value: selectedTab)
        .id(languageVersion)
        .onAppear(perform: loadConnectionSettings)
        .onReceive(NotificationCenter.default.publisher(for: .appLanguageChanged)) { _ in languageVersion += 1 }
        .onChange(of: selectedTab, initial: true) { _, value in
            let tab = RuntimeSettingsTab(rawValue: value) ?? .general
            if value != tab.rawValue { selectedTab = tab.rawValue }
            let metrics = tab.showsMetrics
            guard metrics != metricsTabActive else { return }
            metricsTabActive = metrics
            onTabChanged(metrics)
        }
    }

    private var currentTab: RuntimeSettingsTab {
        RuntimeSettingsTab(rawValue: selectedTab) ?? .general
    }

    @ViewBuilder
    private var selectedContent: some View {
        switch currentTab {
        case .general: general
        case .shortcuts: shortcuts
        case .recognition: recognition
        case .models: models
        case .connection: connection
        case .diagnostics: diagnostics
        case .advanced: advanced
        }
    }

    private var advanced: some View {
        Form {
            PerformanceSettingsSection(model: model.performance)
                .listRowBackground(Color.clear)
            ModelComparisonView(model: model)
                .listRowBackground(Color.clear)
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
    }

    private var shortcuts: some View {
        Form {
            Section {
                ForEach(AppKeyboardShortcutName.all, id: \.rawValue) { name in
                    AppShortcutRecorderRow(
                        name: name,
                        label: AppKeyboardShortcutName.label(for: name))
                }
            } header: {
                Text(L("settings.group.shortcuts.global"))
            } footer: {
                Text(L("settings.shortcuts.footer"))
            }
            .listRowBackground(Color.clear)
            Section {
                Button(L("settings.shortcuts.restoreDefaults")) {
                    KeyboardShortcuts.reset(AppKeyboardShortcutName.all)
                    shortcutsRevision += 1
                }
            }
            .listRowBackground(Color.clear)
        }
        .id(shortcutsRevision)
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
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
            .listRowBackground(Color.clear)
            Section(L("settings.group.launch")) {
                // Closure, not a bare `model.setLogin` reference: a direct method
                // reference loses its MainActor isolation and trips the SDK's
                // "@isolated(any) @Sendable" conversion warning on the CI toolchain.
                Toggle(L("permissions.login.title"), isOn: Binding(get: { model.loginEnabled }, set: { model.setLogin($0) }))
                    .help(L("permissions.login.note"))
                if model.loginNeedsApproval { Button(L("permissions.openSettings"), action: model.openLoginSettings) }
                Toggle(L("update.auto"), isOn: Binding(get: { model.autoUpdate }, set: { model.autoUpdate = $0 }))
            }
            .listRowBackground(Color.clear)
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
    }

    private var recognition: some View {
        RuntimeRecognitionSettingsView(
            liveModel: liveModel,
            finderNormalize: $finderNormalize,
            transcriptCleanupEnabled: $transcriptCleanupEnabled,
            transcriptParagraphPauseThresholdMs: $transcriptParagraphPauseThresholdMs
        )
    }

    private var models: some View {
        Form {
            Section {
                ASRModelsSection(model: model, allowsSelectionControls: false)
                if !model.canChangeASRConfiguration {
                    Label(L("asr.quick.stop"), systemImage: "lock").font(.caption).foregroundStyle(.secondary)
                }
            }
            .listRowBackground(Color.clear)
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
            .listRowBackground(Color.clear)
            Section { OptionalComponentsSection(store: model.optionalModels) }
                .listRowBackground(Color.clear)
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
    }

    /// Real installed artifact size for the selected model; a dash when nothing is
    /// on disk. Download state and the Neural Engine ledger are reported separately.
    private var selectedModelDiskSize: String {
        guard let id = model.selectedASRModelID else { return "—" }
        if id == TinyASRSpec.id {
            guard let size = AppPaths.tinyASRDiskBytes else { return "—" }
            return ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
        }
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
            .listRowBackground(Color.clear)
            Section(L("settings.group.service")) {
                LabeledContent("API", value: configuredConnectionEndpoint).textSelection(.enabled)
                LabeledContent(L("capability.timestamps"), value: RuntimeCapabilities.timestamps ? L("capability.value.true") : L("capability.value.false"))
                Button(action: model.revealFiles) { Label(L("files.open"), systemImage: "folder") }
                Button(action: model.showLog) { Label(L("log"), systemImage: "doc.text.magnifyingglass") }
            }
            .listRowBackground(Color.clear)
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
    }

    private var connection: some View {
        Form {
            Section(L("settings.group.connection")) {
                TextField(L("connection.bindAddress"), text: $connectionBindAddress)
                    .help(L("connection.bindAddress.help"))
                TextField(L("connection.port"), text: $connectionPort)
                    .help(L("connection.port.help"))
                TextField(L("connection.basePath"), text: $connectionBasePath)
                    .help(L("connection.basePath.help"))
                VStack(alignment: .leading, spacing: 6) {
                    Text(L("connection.corsOrigins"))
                    TextField(L("connection.corsOrigins.placeholder"), text: $connectionCorsOrigins)
                        .help(L("connection.corsOrigins.help"))
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text(L("connection.routeAliases"))
                    TextEditor(text: $connectionRouteAliases)
                        .font(.system(.body, design: .monospaced))
                        .frame(minHeight: 72, maxHeight: 110)
                        .accessibilityLabel(L("connection.routeAliases"))
                    Text(L("connection.routeAliases.help"))
                        .font(.caption).foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text(L("connection.profiles"))
                    TextEditor(text: $connectionProfiles)
                        .font(.system(.body, design: .monospaced))
                        .frame(minHeight: 116, maxHeight: 180)
                        .accessibilityLabel(L("connection.profiles"))
                    Text(L("connection.profiles.help"))
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                LabeledContent(L(connectionPending ? "connection.pendingEndpoint" : "connection.endpoint"), value: connectionEndpoint)
                    .textSelection(.enabled)
                if model.running && connectionPending {
                    LabeledContent(L("connection.effectiveEndpoint"), value: configuredConnectionEndpoint)
                        .textSelection(.enabled)
                    Text(L("connection.pendingNote"))
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                LabeledContent(L("connection.auth"), value: L(tokenIsConfigured ? "connection.bearerConfigured" : "connection.bearerMissing"))
                LabeledContent(L("connection.healthAuth"), value: L(healthRequiresAuthentication ? "connection.healthAuthRequired" : "connection.healthAuthLoopback"))
                if !tokenIsConfigured {
                    Label(L("connection.tokenMissing"), systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text(L("connection.description"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if !isLoopbackBind {
                    Label(L("connection.externalWarning"), systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    Button(L("connection.save"), action: saveConnectionSettings)
                        .disabled(model.busy || !connectionPortIsValid || !tokenIsConfigured)
                    Button(L("connection.test"), action: testConnection)
                        .disabled(connectionTesting || model.busy)
                    Button(L("connection.copy"), action: copyEndpoint)
                    Button(L("connection.reset"), action: resetConnectionFields)
                }
                Text(L("connection.capabilities"))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if let connectionError {
                    Text(connectionError).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                } else if let connectionMessage {
                    Text(connectionMessage).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            .listRowBackground(Color.clear)
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
    }

    private var connectionPortIsValid: Bool {
        guard let port = UInt16(connectionPort) else { return false }
        return port > 0
    }

    private var connectionEndpoint: String {
        Self.endpoint(bindAddress: connectionBindAddress, port: connectionPort, basePath: connectionBasePath, apiVersion: true)
    }

    private var configuredConnectionEndpoint: String {
        if model.running, let endpoint = model.snapshot?.server?.endpoint,
           let apiEndpoint = Self.apiEndpoint(endpoint) {
            return apiEndpoint
        }
        guard let config = try? AppPaths.readConfiguration() else {
            return Self.endpoint(bindAddress: "127.0.0.1", port: "8477", basePath: "", apiVersion: true)
        }
        let server = config["server"] as? [String: Any] ?? [:]
        let bind = server["bindAddress"] as? String ?? "127.0.0.1"
        let port = (server["port"] as? NSNumber)?.stringValue ?? (config["port"] as? NSNumber)?.stringValue ?? "8477"
        return Self.endpoint(bindAddress: bind, port: port, basePath: server["basePath"] as? String ?? "", apiVersion: true)
    }

    private static func apiEndpoint(_ baseEndpoint: String) -> String? {
        guard var components = URLComponents(string: baseEndpoint) else { return nil }
        components.path = components.path.isEmpty ? "/v1" : components.path + "/v1"
        return components.string
    }

    private var isLoopbackBind: Bool {
        RuntimeConfig.isLoopbackAddress(connectionBindAddress)
    }

    private var connectionBaseURL: URL? {
        guard let port = UInt16(connectionPort), port > 0 else { return nil }
        var host = connectionBindAddress
        switch host {
        case "0.0.0.0", "*": host = "127.0.0.1"
        case "::": host = "::1"
        default: break
        }
        var components = URLComponents()
        components.scheme = "http"
        components.host = host
        components.port = Int(port)
        components.path = connectionBasePath
        return components.url
    }

    private static func endpoint(bindAddress: String, port: String, basePath: String, apiVersion: Bool) -> String {
        guard let port = UInt16(port), port > 0 else { return "—" }
        var host = bindAddress
        switch host {
        case "0.0.0.0", "*": host = "127.0.0.1"
        case "::": host = "::1"
        default: break
        }
        var components = URLComponents()
        components.scheme = "http"
        components.host = host
        components.port = Int(port)
        components.path = basePath + (apiVersion ? "/v1" : "")
        return components.string ?? "—"
    }

    private var tokenIsConfigured: Bool {
        guard let token = try? String(contentsOf: AppPaths.token, encoding: .utf8) else { return false }
        return !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var healthRequiresAuthentication: Bool {
        if model.running, let required = model.snapshot?.server?.healthAuthRequired { return required }
        let config = (try? AppPaths.readConfiguration()) ?? [:]
        let server = config["server"] as? [String: Any] ?? [:]
        let activeBind = server["bindAddress"] as? String ?? "127.0.0.1"
        return !RuntimeConfig.isLoopbackAddress(activeBind)
    }

    private func loadConnectionSettings() {
        guard let config = try? AppPaths.readConfiguration() else { return }
        let server = config["server"] as? [String: Any] ?? [:]
        let pending = config["pendingServer"] as? [String: Any]
        connectionPending = pending != nil
        let values = pending ?? server
        connectionBindAddress = values["bindAddress"] as? String ?? "127.0.0.1"
        let port = (values["port"] as? NSNumber)?.intValue ?? (config["port"] as? NSNumber)?.intValue ?? 8477
        connectionPort = String(port)
        connectionBasePath = values["basePath"] as? String ?? ""
        let cors = values["cors"] as? [String: Any]
        connectionCorsOrigins = (cors?["allowedOrigins"] as? [String] ?? []).joined(separator: ", ")
        if let aliases = values["routes"] as? [String: String],
           let data = try? JSONSerialization.data(withJSONObject: aliases, options: [.prettyPrinted, .sortedKeys]),
           let text = String(data: data, encoding: .utf8) {
            connectionRouteAliases = text
        }
        if let profiles = values["profiles"] as? [String: Any],
           let data = try? JSONSerialization.data(withJSONObject: profiles, options: [.prettyPrinted, .sortedKeys]),
           let text = String(data: data, encoding: .utf8) {
            connectionProfiles = text
        } else {
            connectionProfiles = "{}"
        }
    }

    private func saveConnectionSettings() {
        guard let port = UInt16(connectionPort), port > 0 else { return }
        connectionError = nil
        connectionMessage = nil
        do {
            guard let data = connectionRouteAliases.data(using: .utf8),
                  let routeAliases = try JSONSerialization.jsonObject(with: data) as? [String: String] else {
                throw AppFailure(L("connection.error.aliases"))
            }
            guard let profileData = connectionProfiles.data(using: .utf8),
                  let protocolProfiles = try JSONSerialization.jsonObject(with: profileData) as? [String: [String: [String: Any]]] else {
                throw AppFailure(L("connection.error.profiles"))
            }
            let origins = connectionCorsOrigins
                .components(separatedBy: CharacterSet(charactersIn: ",\n"))
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            try model.updateConnectionSettings(bindAddress: connectionBindAddress,
                                               port: port,
                                               basePath: connectionBasePath,
                                               corsAllowedOrigins: origins,
                                               routeAliases: routeAliases,
                                               protocolProfiles: protocolProfiles)
            connectionPending = model.running
            connectionMessage = L(model.running ? "connection.savedPending" : "connection.savedNextStart")
        } catch {
            connectionError = error.localizedDescription
        }
    }

    private func testConnection() {
        guard let endpoint = connectionBaseURL else {
            connectionError = L("connection.error.invalid")
            return
        }
        connectionTesting = true
        connectionError = nil
        Task { @MainActor in
            defer { connectionTesting = false }
            do {
                let testAPI = RuntimeAPI(endpoint: endpoint)
                let status = try await testAPI.health()
                connectionMessage = String(format: L("connection.test.success"), status.version ?? "—")
            } catch {
                connectionError = error.localizedDescription
            }
        }
    }

    private func copyEndpoint() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(connectionEndpoint, forType: .string)
        connectionMessage = L("connection.copied")
    }

    private func resetConnectionFields() {
        connectionBindAddress = "127.0.0.1"
        connectionPort = "8477"
        connectionBasePath = ""
        connectionCorsOrigins = ""
        connectionRouteAliases = "{}"
        connectionProfiles = "{}"
        connectionError = nil
        connectionMessage = L("connection.resetReady")
    }
}

@MainActor
private struct RuntimeRecognitionSettingsView: View {
    @ObservedObject var liveModel: LiveTranscriptionModel
    @Binding var finderNormalize: Bool
    @Binding var transcriptCleanupEnabled: Bool
    @Binding var transcriptParagraphPauseThresholdMs: Int

    var body: some View {
        Form {
            Section(L("settings.group.audio")) {
                Picker(L("live.mic-processing.title"), selection: $liveModel.micProcessing) {
                    Text(L("live.mic-processing.none")).tag(MicrophoneProcessingMode.none)
                    Text(L("live.mic-processing.apple")).tag(MicrophoneProcessingMode.appleVoice)
                }
                .help(L("live.mic-processing.note"))
                Toggle(L("live.smart-turn.toggle"), isOn: $liveModel.smartTurnEnabled)
                    .help(L("live.smart-turn.help"))
            }
            .disabled(liveModel.isRecording || liveModel.isStarting || liveModel.isStopping)
            .listRowBackground(Color.clear)
            Section(L("settings.group.text")) {
                Toggle(L("finder.normalize.title"), isOn: $finderNormalize)
                Text(L("finder.normalize.note")).font(.caption).foregroundStyle(.secondary)
                Toggle(L("transcript.cleanup.title"), isOn: $transcriptCleanupEnabled)
                    .disabled(!finderNormalize)
                    .help(L("transcript.cleanup.help"))
                Picker(L("transcript.paragraphPause.title"), selection: $transcriptParagraphPauseThresholdMs) {
                    ForEach([1_000, 1_500, 2_000, 3_000], id: \.self) { milliseconds in
                        Text(String(format: L("transcript.paragraphPause.seconds"), Double(milliseconds) / 1_000))
                            .tag(milliseconds)
                    }
                }
                Text(L("transcript.paragraphPause.note"))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            .listRowBackground(Color.clear)
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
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
