#if os(macOS)
import AppKit
import Combine
import Foundation
import SpeechRuntimeCore
import SwiftUI

@MainActor
final class PerformanceUIModel: ObservableObject {
    private let store: PerformanceStore
    @Published private(set) var control: PerformanceControl
    @Published private(set) var snapshot: PerformanceSnapshot?
    @Published private(set) var historyBytes: Int64
    @Published private(set) var error: String?

    init() {
        let store = PerformanceStore(directory: AppPaths.support.appendingPathComponent("Diagnostics", isDirectory: true))
        self.store = store
        self.control = store.control()
        self.historyBytes = store.historyBytes
    }

    // Called by AppModel's existing visibility-aware refresh (not a second UI timer).
    func refresh(daemonPID: Int32?) {
        let current = store.control()
        if current != control { control = current }
        let next = daemonPID.flatMap { store.snapshot(for: current, daemonPID: $0) }
        if next != snapshot { snapshot = next }
        let bytes = store.historyBytes
        if bytes != historyBytes { historyBytes = bytes }
    }

    func setEnabled(_ enabled: Bool) {
        do {
            control = try store.setEnabled(enabled)
            snapshot = nil
            error = nil
        } catch { self.error = error.localizedDescription }
    }

    func clear() {
        do {
            control = try store.clear()
            snapshot = nil
            historyBytes = store.historyBytes
            error = nil
        } catch { self.error = error.localizedDescription }
    }

    func revealFolder() {
        do {
            try store.prepareDirectory()
            if NSWorkspace.shared.open(store.directory) { error = nil }
            else { error = L("performance.openFailed") }
        } catch { self.error = error.localizedDescription }
    }
}

@MainActor
struct PerformanceSettingsSection: View {
    @ObservedObject var model: PerformanceUIModel
    @State private var confirmClear = false

    var body: some View {
        Section(L("performance.developer")) {
            Toggle(L("performance.debug"), isOn: Binding(get: { model.control.enabled },
                                                          set: { model.setEnabled($0) }))
            Text(L("performance.debug.note"))
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        if model.control.enabled {
            Section(L("performance.title")) {
                PerformanceBars(snapshot: model.snapshot)
            }
        }
        Section(L("performance.history")) {
            LabeledContent(L("performance.disk"), value: ByteCountFormatter.string(fromByteCount: model.historyBytes, countStyle: .file))
                .monospacedDigit()
            Text(L("performance.retention"))
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button(action: model.revealFolder) {
                Label(L("performance.openFolder"), systemImage: "folder")
            }
            Button(role: .destructive, action: { confirmClear = true }) {
                Label(L("performance.clear"), systemImage: "trash")
            }
            .alert(L("performance.clear.confirm"), isPresented: $confirmClear) {
                Button(L("cancel"), role: .cancel) {}
                Button(L("performance.clear"), role: .destructive) { model.clear() }
            } message: { Text(L("performance.clear.note")) }
            if let error = model.error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange).textSelection(.enabled)
            }
        }
    }
}

@MainActor
struct PerformancePopover: View {
    @ObservedObject var model: PerformanceUIModel
    var body: some View {
        if model.control.enabled {
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label(L("performance.title"), systemImage: "gauge.with.dots.needle.67percent")
                        .font(.subheadline.weight(.semibold))
                    Spacer(minLength: 4)
                    Text(L("performance.debug.short"))
                        .font(.caption2.weight(.medium)).foregroundStyle(.secondary)
                }
                PerformanceBars(snapshot: model.snapshot)
            }
        }
    }
}

/// The same compact view is used in the popover and the Advanced settings.
/// No fake zeroes, no placeholder samples, no live chart animation.
@MainActor
private struct PerformanceBars: View {
    let snapshot: PerformanceSnapshot?

    private var rows: [PerformanceMetric] { snapshot?.metrics ?? [] }
    private var scale: Double { max(1, rows.map(\.averageMs).max() ?? 1) }

    var body: some View {
        if rows.isEmpty {
            Text(L("performance.waiting"))
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            VStack(alignment: .leading, spacing: 7) {
                ForEach(rows) { row in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(L("performance.stage." + row.stage.rawValue))
                                .font(.caption).lineLimit(1)
                            Spacer(minLength: 4)
                            Text(String(format: L("performance.ms"), locale: Locale.current, row.averageMs))
                                .font(.caption.monospacedDigit())
                        }
                        ProgressView(value: min(row.averageMs, scale), total: scale)
                            .progressViewStyle(.linear).controlSize(.small)
                            .accessibilityHidden(true)
                    }
                    .accessibilityElement(children: .combine)
                    .help(String(format: L("performance.samples"), row.count))
                }
                Text(L("performance.average.note"))
                    .font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
#endif
