#if os(macOS)
import SwiftUI
import AppKit
import RuntimeUIModel

struct RuntimePanel: View {
    @ObservedObject var model: AppModel
    var openDictionary: () -> Void
    var startLiveTranscription: () -> Void
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var languageSelection: AppLanguage = .storedValue()
    @State private var languageVersion = 0
    @AppStorage("finderNormalizeWithDictionary") private var finderNormalize = false
    @AppStorage("liquidGlassEnabled") private var liquidGlassEnabled = true

    var body: some View {
        ScrollView {
        VStack(alignment: .leading, spacing: 16) {
            header
            power
            Button(action: startLiveTranscription) {
                Label(L("live.open"), systemImage: "mic")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 12))
            }
            .buttonStyle(.plain)
            updateBanner
            if let message = model.failure {
                Label(message, systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange)
                    .textSelection(.enabled).lineLimit(6)
                    .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                    .background(.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
            }
            if model.busy {
                VStack(alignment: .leading, spacing: 8) {
                    if let progress = model.downloadProgress, model.phase == .downloading {
                        ProgressView(value: min(max(progress, 0), 1))
                        Text(String(format: L("download.percent"), progress * 100))
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    } else { ProgressView().controlSize(.small) }
                    if model.phase == .downloading || model.phase == .preparing {
                        Button(L("cancel"), action: model.cancelSetup).buttonStyle(.borderless)
                    }
                }
            }
            ASRModelsSection(model: model)
            Button(action: openDictionary) {
                HStack {
                    Label(L("dictionary.title"), systemImage: "character.book.closed")
                    Spacer()
                    Image(systemName: "arrow.up.forward.square").foregroundStyle(.secondary)
                }
                .font(.system(size: 12, weight: .medium))
                .padding(10)
                .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 12))
                .contentShape(RoundedRectangle(cornerRadius: 12))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L("dictionary.title"))
            HStack(spacing: 10) {
                metric(title: "CPU", value: model.cpuPercent.map { String(format: "%.1f %%", $0) } ?? "\u{2014}", icon: "cpu")
                metric(title: "RAM", value: bytes(model.rssBytes), icon: "memorychip")
            }
            VStack(spacing: 9) {
                detail(L("metric.ane"), bytes(model.neuralBytes))
                detail(L("metric.sessions"), model.running ? "\(model.sessions)" : "\u{2014}")
                detail(L("metric.queue"), model.queue.map(String.init) ?? "\u{2014}")
            }
            Divider()
            settingsDisclosure
            if model.settingsVisible {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                    Picker(L("language.title"), selection: languageBinding) {
                        Text(L("language.system")).tag(AppLanguage.system)
                        Text(L("language.english")).tag(AppLanguage.en)
                        Text(L("language.russian")).tag(AppLanguage.ru)
                    }
                    Text(L("language.note")).font(.caption2).foregroundStyle(.secondary)
                    Toggle(L("appearance.glass"), isOn: $liquidGlassEnabled)
                        .toggleStyle(.switch).controlSize(.small)
                    Text(L("appearance.glass.note")).font(.caption2).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Picker(L("idle.title"), selection: $model.idleMinutes) {
                        ForEach([5, 15, 30, 60], id: \.self) { value in
                            Text(String(format: L("idle.minutes"), value)).tag(value)
                        }
                    }
                    .onChange(of: model.idleMinutes) { _, _ in model.saveIdlePreference() }
                    Text(L("idle.note")).font(.caption2).foregroundStyle(.secondary)
                    Divider()
                    // Keep-warm: prewarms at service start; "never unload" is an oversized idle timeout.
                    Toggle(isOn: $model.keepModelWarm) {
                        Text(L("warm.title")).font(.system(size: 12, weight: .medium))
                    }.toggleStyle(.switch).controlSize(.small)
                    Text(L("warm.note")).font(.caption2).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if model.prewarming {
                        HStack(spacing: 6) {
                            Text(L("warm.loading")).font(.caption2).foregroundStyle(.secondary)
                            ProgressView().controlSize(.mini)
                            Spacer(minLength: 0)
                        }
                    }
                    Divider()
                    // Finder service: read when the queue is created for the next service call.
                    Toggle(isOn: $finderNormalize) {
                        Text(L("finder.normalize.title")).font(.system(size: 12, weight: .medium))
                    }.toggleStyle(.switch).controlSize(.small)
                    Text(L("finder.normalize.note"))
                        .font(.caption2).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Divider()
                    // Permissions: the one OS approval the app participates in.
                    Toggle(isOn: Binding(get: { model.loginEnabled }, set: model.setLogin)) {
                        Text(L("permissions.login.title")).font(.system(size: 12, weight: .medium))
                    }.toggleStyle(.switch).controlSize(.small)
                    Text(L("permissions.login.note"))
                        .font(.caption2).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button(L("permissions.openSettings"), action: model.openLoginSettings)
                        .font(.caption2).buttonStyle(.link)
                    Divider()
                    // Updates: silent check at launch when enabled; the manual
                    // check reports right where it is pressed, not in a top banner.
                    Toggle(isOn: Binding(get: { model.autoUpdate }, set: { model.autoUpdate = $0 })) {
                        Text(L("update.auto")).font(.system(size: 12, weight: .medium))
                    }.toggleStyle(.switch).controlSize(.small)
                    HStack(spacing: 8) {
                        Button(L("update.check"), action: { model.checkForUpdates(manual: true) })
                            .controlSize(.small)
                            .disabled(model.checkingUpdates)
                        if model.checkingUpdates { ProgressView().controlSize(.mini) }
                        Spacer(minLength: 0)
                    }
                    if let message = model.updateMessage {
                        HStack(alignment: .top, spacing: 6) {
                            Text(message).font(.caption2).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 4)
                            Button(action: model.dismissUpdateMessage) {
                                Image(systemName: "xmark")
                            }
                            .buttonStyle(.borderless).controlSize(.mini)
                            .help(L("dismiss")).accessibilityLabel(L("dismiss"))
                        }
                    }
                    Text(L("update.note")).font(.caption2).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Text(L("capability.timestamps"))
                        Spacer()
                        Text(RuntimeCapabilities.timestamps ? L("capability.value.true") : L("capability.value.false"))
                            .foregroundStyle(RuntimeCapabilities.timestamps ? .green : .secondary)
                    }.font(.system(size: 11))
                    Divider()
                    OptionalComponentsSection(store: model.optionalModels)
                    Divider()
                    Button(L("files.open"), action: model.revealFiles).buttonStyle(.link)
                    Text("127.0.0.1:8477 \u{00B7} API v1")
                        .font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
                    }
                    .padding(12)
                    .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 12))
                }
                .frame(height: 300)
            }
            footer
        }
        .padding(20)
        }
        .frame(width: 356)
        .frame(maxHeight: max(300, (NSScreen.main?.visibleFrame.height ?? 800) - 48))
        .background(reduceTransparency || !liquidGlassEnabled ? Color(nsColor: .windowBackgroundColor) : .clear)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: model.settingsVisible)
        // Re-render all localized strings when the stored language changes.
        .id(languageVersion)
        .onReceive(NotificationCenter.default.publisher(for: .appLanguageChanged)) { _ in
            languageVersion += 1
        }
    }

    private var languageBinding: Binding<AppLanguage> {
        Binding(
            get: { languageSelection },
            set: { newValue in
                languageSelection = newValue
                newValue.store()
                NotificationCenter.default.post(name: .appLanguageChanged, object: nil)
            }
        )
    }

    /// New-version banner: appears only when a newer GitHub release exists.
    private var updateBanner: some View {
        Group {
            if model.updating {
                VStack(alignment: .leading, spacing: 6) {
                    Text(L("update.downloading")).font(.caption).foregroundStyle(.secondary)
                    if let progress = model.updateProgress {
                        ProgressView(value: min(max(progress, 0), 1))
                    } else {
                        ProgressView().controlSize(.small)
                    }
                }
                .padding(10)
                .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
            } else if let tag = model.updateAvailableVersion {
                HStack {
                    Label(String(format: L("update.available"), tag), systemImage: "arrow.down.circle")
                        .font(.caption).foregroundStyle(.blue)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button(L("update.install"), action: model.installUpdate)
                        .controlSize(.small)
                }
                .padding(10)
                .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
            }
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "waveform").font(.system(size: 19, weight: .medium)).foregroundStyle(Color.accentColor)
            Text("Speech Runtime").font(.system(size: 16, weight: .semibold, design: .rounded))
            Text("v\(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—")")
                .font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
            Spacer()
            Circle().fill(statusColor).frame(width: 7, height: 7)
                .accessibilityLabel(model.statusText)
        }
    }
    private var power: some View {
        Button(action: model.togglePower) {
            HStack(spacing: 13) {
                Image(systemName: "power").font(.system(size: 24, weight: .medium))
                    .frame(width: 34, height: 40)
                VStack(alignment: .leading, spacing: 3) {
                    Text(model.running ? L("power.off") : L("power.on"))
                        .font(.system(size: 17, weight: .semibold, design: .rounded))
                    Text(model.statusText).font(.system(size: 11)).foregroundStyle(.secondary)
                }
                Spacer()
                if model.busy { ProgressView().controlSize(.small) }
                else { Image(systemName: model.running ? "checkmark.circle.fill" : "chevron.right").font(.system(size: 16)) }
            }
            .padding(.horizontal, 16).padding(.vertical, 14)
            .contentShape(RoundedRectangle(cornerRadius: 18))
            .nativeGlass(active: model.running, reduceTransparency: reduceTransparency || !liquidGlassEnabled)
        }
        .buttonStyle(.plain)
        .disabled(model.busy)
        .accessibilityLabel(model.running ? L("power.off") : L("power.on"))
        .accessibilityValue(model.statusText)
    }
    private func metric(title: String, value: String, icon: String) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Label(title, systemImage: icon).font(.system(size: 10, weight: .medium)).foregroundStyle(.secondary)
            Text(value).font(.system(size: 21, weight: .medium, design: .rounded)).monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.7)
        }.frame(maxWidth: .infinity, alignment: .leading).padding(13)
            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 14))
    }
    private func detail(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label).foregroundStyle(.secondary)
            Spacer()
            Text(value).monospacedDigit()
        }.font(.system(size: 11))
    }
    /// Extended settings are one disclosure row, not a separate mode: the panel
    /// stays compact and the list expands in place behind a rotating chevron.
    private var settingsDisclosure: some View {
        Button {
            model.settingsVisible.toggle()
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "gearshape").font(.system(size: 12))
                Text(L("settings")).font(.system(size: 12, weight: .medium))
                Spacer(minLength: 6)
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .rotationEffect(.degrees(model.settingsVisible ? 90 : 0))
            }
            .padding(.horizontal, 10).padding(.vertical, 8)
            .contentShape(RoundedRectangle(cornerRadius: 10))
            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .accessibilityLabel(L("settings"))
        .accessibilityValue(model.settingsVisible ? L("settings.collapse") : L("settings.expand"))
        .help(model.settingsVisible ? L("settings.collapse") : L("settings.expand"))
    }
    private var footer: some View {
        // Two short, single-line actions. Longer labels previously wrapped
        // mid-word in this narrow popover; the update check lives in Settings.
        HStack(spacing: 8) {
            Button(action: model.showLog) {
                Label(L("log.short"), systemImage: "doc.text.magnifyingglass")
            }
            .help(L("log")).accessibilityLabel(L("log"))
            Spacer()
            // The quit affordance must be readable, not a mystery icon: a labeled
            // button stating what it does (UI quits, service stays).
            Button(action: model.quitUI) {
                Label(L("quit.title"), systemImage: "rectangle.portrait.and.arrow.forward")
            }
            .help(L("quit.note")).accessibilityLabel(L("quit.title"))
        }
        .buttonStyle(.borderless)
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
        .lineLimit(1)
    }
    private var statusColor: Color {
        if model.phase == .error { return .orange }
        return model.running ? .green : .secondary
    }
    private func bytes(_ value: UInt64?) -> String {
        guard let value else { return "\u{2014}" }
        return String(format: "%.0f MiB", Double(value) / 1_048_576)
    }
}

private extension View {
    @ViewBuilder
    func nativeGlass(active: Bool, reduceTransparency: Bool) -> some View {
        if reduceTransparency {
            self.background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 18))
        } else {
            #if compiler(>=6.2)
            if #available(macOS 26.0, *) {
                self.glassEffect(.regular.tint(active ? Color.accentColor.opacity(0.16) : .clear).interactive(),
                                 in: RoundedRectangle(cornerRadius: 18))
            } else {
                self.background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
                    .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(Color.primary.opacity(0.08)))
            }
            #else
            self.background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
            #endif
        }
    }
}
#endif
