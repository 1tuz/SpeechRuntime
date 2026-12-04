#if os(macOS)
import SwiftUI
import AppKit
import RuntimeUIModel

@MainActor
struct RuntimePanel: View {
    @ObservedObject var model: AppModel
    var openDictionary: () -> Void
    var startLiveTranscription: () -> Void
    var openSettings: (RuntimeSettingsTab?) -> Void
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @AppStorage("liquidGlassEnabled") private var liquidGlassEnabled = true
    @State private var languageVersion = 0
    // "Up to date" note is transient: shown for 4 seconds after a check, then
    // faded out. The Task-based timer is cancelled and restarted on every check.
    @State private var upToDateVisible = false
    @State private var upToDateHideTask: Task<Void, Never>?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                header
                power
                configuration
                if let message = model.failure {
                    Label(message, systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.orange)
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
                if model.busy, model.phase == .downloading || model.phase == .preparing {
                    VStack(alignment: .leading, spacing: 6) {
                        if let progress = model.downloadProgress, model.phase == .downloading {
                            ProgressView(value: min(max(progress, 0), 1))
                            Text(String(format: L("download.percent"), progress * 100))
                                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        } else { ProgressView().controlSize(.small) }
                        Button(L("cancel"), action: model.cancelSetup).buttonStyle(.borderless)
                    }
                }
                Divider()
                actionRow(L("live.open"), icon: "mic", action: startLiveTranscription)
                    .disabled(!model.running || model.busy || selectedChoice == nil)
                actionRow(L("dictionary.title"), icon: "character.book.closed", action: openDictionary)
                Divider()
                HStack(spacing: 8) {
                    compactMetric("CPU", value: RuntimeMetricFormat.cpu(model.cpuPercent), help: L("metric.cpuHelp"))
                    compactMetric("RAM", value: RuntimeMetricFormat.bytes(model.footprintBytes), help: L("metric.footprintHelp"))
                    compactMetric("ANE", value: RuntimeMetricFormat.bytes(model.neuralBytes), help: L("metric.aneHelp"))
                }
                PerformancePopover(model: model.performance)
                Divider()
                updateSection
                Divider()
                footerRow
            }
            .padding(16)
        }
        .frame(width: 356)
        .frame(maxHeight: max(300, (NSScreen.main?.visibleFrame.height ?? 800) - 48))
        .background(menuPopoverBackground)
        .runtimeMotionScope()
        .id(languageVersion)
        .onReceive(NotificationCenter.default.publisher(for: .appLanguageChanged)) { _ in languageVersion += 1 }
        .onAppear { syncUpToDateResult() }
        .onChange(of: model.checkingUpdates) { _, checking in
            if checking {
                // A new check invalidates the transient "up to date" note.
                upToDateHideTask?.cancel()
                upToDateVisible = false
            } else {
                syncUpToDateResult()
            }
        }
        .onChange(of: model.updateMessage) { _, message in
            if message == nil {
                upToDateHideTask?.cancel()
                upToDateVisible = false
            } else {
                syncUpToDateResult()
            }
        }
    }

    @ViewBuilder
    private var menuPopoverBackground: some View {
        if reduceTransparency || !liquidGlassEnabled {
            Color(nsColor: .windowBackgroundColor)
        } else {
            #if compiler(>=6.2)
            if #available(macOS 26.0, *) {
                Color.clear
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .glassEffect(.regular, in: Rectangle())
            } else {
                RuntimeWindowMaterial()
            }
            #else
            RuntimeWindowMaterial()
            #endif
        }
    }

    private var installedChoices: [ASRModelChoice] {
        ASRModelChoice.allCases.filter { model.isInstalled($0) }
    }
    private var selectedChoice: ASRModelChoice? {
        installedChoices.first { $0.id == model.selectedASRModelID }
    }
    private var modelBinding: Binding<String> {
        Binding(get: { selectedChoice?.id ?? "" }, set: { id in
            guard model.canChangeASRConfiguration,
                  let choice = installedChoices.first(where: { $0.id == id }),
                  choice.id != model.selectedASRModelID else { return }
            model.selectASRModel(choice)
        })
    }
    private var backendBinding: Binding<String> {
        Binding(get: {
            guard let choice = selectedChoice else { return "" }
            return model.asrBackends[choice.id] ?? ""
        }, set: { backend in
            guard model.canChangeASRConfiguration, let choice = selectedChoice,
                  ["cpu", "gpu", "ane"].contains(backend),
                  backend != model.asrBackends[choice.id] else { return }
            model.setASRBackend(backend, for: choice)
        })
    }
    private var configuration: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(L("asr.quick.model")).frame(width: 105, alignment: .leading)
                Picker(L("asr.quick.model"), selection: modelBinding) {
                    if selectedChoice == nil { Text(L("asr.quick.none")).tag("") }
                    ForEach(installedChoices) { choice in
                        Text(choice.title).tag(choice.id)
                    }
                }
                .labelsHidden().pickerStyle(.menu).controlSize(.regular)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .disabled(!model.canChangeASRConfiguration || installedChoices.isEmpty)
                .accessibilityLabel(L("asr.quick.model"))
                .help(L("asr.quick.stop"))
            }
            HStack(spacing: 8) {
                Text(L("asr.backend")).frame(width: 105, alignment: .leading)
                Picker(L("asr.backend"), selection: backendBinding) {
                    Text("CPU").tag("cpu")
                    if selectedChoice != .tinyASR {
                        Text("GPU").tag("gpu")
                        Text("ANE").tag("ane")
                    }
                }
                .labelsHidden().pickerStyle(.segmented).controlSize(.regular)
                .frame(maxWidth: .infinity)
                .disabled(!model.canChangeASRConfiguration || selectedChoice == nil)
                .accessibilityLabel(L("asr.backend"))
                .help(L("asr.quick.backendHelp"))
            }
            if !model.canChangeASRConfiguration {
                Label(L("asr.quick.stop"), systemImage: "lock")
                    .font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if installedChoices.isEmpty || selectedChoice == nil {
                Button(L("asr.quick.manage")) { openSettings(.models) }.buttonStyle(.link)
            }
        }.font(.system(size: 12))
    }
    private func actionRow(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Label(title, systemImage: icon)
                Spacer(minLength: 4)
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
            }.padding(.vertical, 3).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel(title)
    }
    private func compactMetric(_ label: String, value: String, help: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(.caption2).foregroundStyle(.secondary)
            Text(value).font(.caption.monospacedDigit()).lineLimit(1).minimumScaleFactor(0.85)
        }.frame(maxWidth: .infinity, alignment: .leading).help(help)
            .accessibilityElement(children: .combine)
    }

    private enum UpdateSectionState: Equatable {
        case idle, checking, downloading, upToDate, available, error
    }

    /// Derives the visible update state from the model's published properties.
    /// `installUpdate` keeps `updateAvailableVersion` set until success, so the
    /// downloading state must win over the available row. "Up to date" comes as
    /// a localized message only; it is transient and hides itself after 4s.
    private var updateSectionState: UpdateSectionState {
        if model.checkingUpdates { return .checking }
        if model.updating { return .downloading }
        if model.updateAvailableVersion != nil { return .available }
        if let message = model.updateMessage {
            if message == L("update.latest") {
                return upToDateVisible ? .upToDate : .idle
            }
            return .error
        }
        return .idle
    }

    /// Dedicated update section below the metrics: the header row carries the
    /// section visual language and triggers `checkForUpdates(manual: true)`;
    /// the result area underneath shows the check/install state.
    private var updateSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                model.checkForUpdates(manual: true)
            } label: {
                HStack(spacing: 8) {
                    Label(L("update.section"), systemImage: "arrow.clockwise")
                        .font(.subheadline.weight(.semibold))
                    Spacer(minLength: 4)
                    if model.checkingUpdates {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "chevron.right")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 3)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(model.checkingUpdates || model.updating)
            .accessibilityLabel(L("update.section"))

            updateResult
                .animation(.easeInOut(duration: 0.2), value: updateSectionState)
        }
    }

    /// Transient states (idle, checking, downloading, "up to date") reserve a
    /// fixed 18pt row so the panel never resizes while they change; only the
    /// persistent rows (available update, error) may change the height once.
    @ViewBuilder
    private var updateResult: some View {
        switch updateSectionState {
        case .idle:
            Color.clear.frame(height: 18)
        case .checking:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text(L("update.checking"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            .frame(height: 18)
        case .downloading:
            HStack(spacing: 8) {
                if let progress = model.updateProgress {
                    ProgressView(value: min(max(progress, 0), 1)).controlSize(.small)
                } else {
                    ProgressView().controlSize(.small)
                }
                Text(downloadingText)
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    .lineLimit(1).minimumScaleFactor(0.85)
            }
            .frame(height: 18)
        case .upToDate:
            HStack(spacing: 6) {
                Image(systemName: "checkmark.circle")
                    .font(.caption).foregroundStyle(.green)
                Text(L("update.latest"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            .frame(height: 18)
            .transition(.opacity)
        case .available:
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Label(String(format: L("update.available"), model.updateAvailableVersion ?? ""), systemImage: "arrow.down.circle")
                        .font(.caption).foregroundStyle(.blue)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Button(L("update.install"), action: model.installUpdate)
                        .controlSize(.small)
                        .disabled(!model.canInstallUpdate)
                }
                if let reason = model.updateBlockReason {
                    Text(reason).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if model.updateAvailability == .modelResident {
                        Button(L("update.stopModel"), action: model.stopModelForUpdate)
                            .controlSize(.small)
                    }
                }
                if let message = model.updateMessage, message != L("update.latest"), message != model.updateBlockReason {
                    Label(message, systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
            }
        case .error:
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange)
                Text(model.updateMessage ?? "")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }
    }

    private var downloadingText: String {
        if let tag = model.updateAvailableVersion {
            return String(format: L("update.downloading.version"), tag)
        }
        return L("update.downloading")
    }

    /// The model signals "up to date" only through a localized message string,
    /// so the view compares against the same `L("update.latest")` key to drive
    /// the auto-hide. Errors stay persistent until the next manual check.
    private func syncUpToDateResult() {
        guard model.updateMessage == L("update.latest") else {
            upToDateHideTask?.cancel()
            return
        }
        upToDateVisible = true
        scheduleUpToDateHide()
    }

    /// Fades the "up to date" note out after 4 seconds; the reserved row height
    /// means the fade never moves surrounding content. `[weak model]` keeps the
    /// timer from pinning the model past its lifetime.
    private func scheduleUpToDateHide() {
        upToDateHideTask?.cancel()
        upToDateHideTask = Task { [weak model] in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard !Task.isCancelled else { return }
            guard let model, model.updateMessage == L("update.latest") else { return }
            withAnimation(.easeOut(duration: 0.25)) { upToDateVisible = false }
        }
    }

    /// Single footer row: Settings pinned left, Quit pinned right.
    /// Quit stays enabled while busy on purpose — `quitUI` cancels the running
    /// setup first; both are disabled while an update install is in flight.
    private var footerRow: some View {
        HStack(spacing: 12) {
            Button { openSettings(nil) } label: {
                Label(L("settings.open"), systemImage: "gearshape")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(",", modifiers: .command)
            .disabled(model.updating)

            Button(action: model.quitUI) {
                Label(L("quit.title"), systemImage: "rectangle.portrait.and.arrow.forward")
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help(L("quit.note"))
            .disabled(model.updating)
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
            .padding(.horizontal, 12).padding(.vertical, 10)
            .contentShape(RoundedRectangle(cornerRadius: 18))
            .nativeGlass(active: model.running, reduceTransparency: reduceTransparency || !liquidGlassEnabled)
        }
        .buttonStyle(.plain)
        .disabled(model.busy)
        .accessibilityLabel(model.running ? L("power.off") : L("power.on"))
        .accessibilityValue(model.statusText)
    }
    private var statusColor: Color {
        if model.phase == .error { return .orange }
        return model.running ? .green : .secondary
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
