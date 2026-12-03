#if os(macOS)
import SwiftUI

@MainActor
struct CommunityDictionaryView: View {
    @ObservedObject var service = CommunityDictionaryService.shared
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L("community.explanation"))
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            // Explicit closure (not a bare method reference): Binding.set is
            // @Sendable, and a partial application of a @MainActor method is a
            // non-Sendable function value. Same pattern as PerformanceViews.
            // Switch style matches the wizard login step and the dictionary
            // window editor — this view renders inside both.
            Toggle(L("community.use"), isOn: Binding(get: { service.enabled }, set: { service.setEnabled($0) }))
                .toggleStyle(.switch).controlSize(.small)
            if let login = service.account {
                HStack {
                    Label(login, systemImage: "person.crop.circle.badge.checkmark")
                    Spacer()
                    Button(L("community.reconnect"), action: service.connect)
                        .disabled(!service.configured || service.connecting || service.syncing)
                    Button(L("community.disconnect"), role: .destructive, action: service.disconnect)
                        .disabled(service.connecting)
                }
                Toggle(L("community.share"), isOn: Binding(get: { service.sharing }, set: { service.setSharing($0) }))
                    .toggleStyle(.switch).controlSize(.small)
                Text(L("community.publicNote"))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                Button(L("community.connect"), action: service.connect)
                    .disabled(!service.configured || service.connecting || service.syncing)
                if !service.configured {
                    Text(L("community.error.configuration")).font(.caption).foregroundStyle(.secondary)
                }
            }
            if let code = service.deviceCode {
                Text(L("community.deviceInstructions")).font(.callout).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Text(code).font(.system(.title2, design: .monospaced)).textSelection(.enabled)
                    Button(L("community.copyCode"), action: service.copyCode)
                    Button(L("community.openBrowser"), action: service.openBrowser)
                }
            }
            if service.connecting {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(L("community.waiting")).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button(L("cancel"), action: service.cancelConnection)
                }
            }
            HStack {
                Text(String(format: L("community.entries"), service.entryCount)).font(.caption).foregroundStyle(.secondary)
                Spacer()
                if service.syncing { ProgressView().controlSize(.small) }
                Button(L("community.sync"), action: service.synchronize)
                    .disabled(service.syncing || service.connecting || (!service.enabled && !service.sharing))
            }
            if let date = service.checkedAt {
                Text(L("community.lastCheck") + " " + date.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if service.pendingCount > 0 {
                Text(String(format: L("community.pending"), service.pendingCount)).font(.caption).foregroundStyle(.secondary)
            }
            if let message = service.message {
                Label(message, systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
#endif
