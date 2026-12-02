#if os(macOS)
import SwiftUI
import RuntimeUIModel

/// Stable model IDs for the ASR manager.
enum ASRModelChoice: String, CaseIterable, Identifiable, Hashable {
    case gigaam = "gigaam-v4-rnnt"
    case parakeetUltra = "parakeet-ultra"

    var id: String { rawValue }
    var title: String {
        switch self {
        case .parakeetUltra: "NVIDIA Parakeet Ultra"
        case .gigaam: "GigaAM v4 E2E RNN-T"
        }
    }
    var detail: String {
        switch self {
        case .parakeetUltra:
            return ByteCountFormatter.string(fromByteCount: ModelSpec.expectedBytes, countStyle: .file)
        case .gigaam:
            return Self.gigaamDetail()
        }
    }

    /// Cached GigaAM summary; re-read only when the file's (size, modification)
    /// changes, so SwiftUI body calls stay cheap.
    private static var gigaamDetailCache: (size: Int64, modified: Double, text: String)?

    /// Actual installed GigaAM file size; the pinned size when nothing is installed.
    static func gigaamDetail() -> String {
        let attributes = try? FileManager.default.attributesOfItem(atPath: AppPaths.gigaamModel.path)
        guard let size = (attributes?[.size] as? NSNumber)?.int64Value else {
            return ByteCountFormatter.string(fromByteCount: GigaamModelSpec.expectedBytes, countStyle: .file)
        }
        let modified = (attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        if let cached = gigaamDetailCache, cached.size == size, cached.modified == modified { return cached.text }
        let sizeText = ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
        gigaamDetailCache = (size, modified, sizeText)
        return sizeText
    }
}

@MainActor
struct ASRModelsSection: View {
    @ObservedObject var model: AppModel
    var allowsSelectionControls = true
    @State private var pendingRemoval: ASRModelChoice?

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(L("asr.title")).font(.system(size: 12, weight: .semibold))
            ForEach(ASRModelChoice.allCases) { choice in row(choice) }
        }
        .confirmationDialog(L("asr.confirmRemove"), isPresented: Binding(
            get: { pendingRemoval != nil },
            set: { if !$0 { pendingRemoval = nil } }
        ), titleVisibility: .visible) {
            Button(L("asr.confirmRemove"), role: .destructive) {
                guard let choice = pendingRemoval else { return }
                pendingRemoval = nil
                model.removeASRModel(choice)
            }
            Button(L("cancel"), role: .cancel) { pendingRemoval = nil }
        }
    }

    private func row(_ choice: ASRModelChoice) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                Text(choice.title).font(.system(size: 12, weight: .medium))
                Text(choice.detail).font(.system(size: 10)).foregroundStyle(.secondary)
                Text(status(choice)).font(.system(size: 10)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if allowsSelectionControls, model.isInstalled(choice) {
                    Picker(L("asr.backend"), selection: Binding(
                        get: { model.asrBackends[choice.id] ?? (choice == .parakeetUltra ? "ane" : "gpu") },
                        set: { model.setASRBackend($0, for: choice) }
                    )) {
                        Text("CPU").tag("cpu")
                        Text("Metal GPU").tag("gpu")
                        Text("Apple Neural Engine").tag("ane")
                    }
                    .pickerStyle(.menu).font(.system(size: 10))
                    .disabled(!model.canChangeASRConfiguration)
                    .help(L("asr.backendHelp"))
                }
            }
            Spacer(minLength: 3)
            controls(choice)
        }
        .padding(9)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))
        .contextMenu {
            if model.hasArtifact(choice) {
                Button(L("asr.remove"), role: .destructive) { pendingRemoval = choice }
                    .disabled(model.busy || model.running)
            }
        }
    }

    private func status(_ choice: ASRModelChoice) -> String {
        if model.isInstalled(choice) {
            let label = L("asr.installed") + (model.selectedASRModelID == choice.id ? " · " + L("asr.default") : "")
            if model.running {
                let current = model.snapshot?.worker?.models?.first(where: { $0.model == choice.id })
                let state = current?.loading == true ? L("model.loading")
                    : (current?.loaded == true ? L("model.loaded") : L("model.idle"))
                return label + " · " + state
            }
            return label
        }
        if model.hasArtifact(choice) { return L("asr.unverified") }
        return L("asr.notInstalled")
    }

    @ViewBuilder
    private func controls(_ choice: ASRModelChoice) -> some View {
        if model.isInstalled(choice) {
            let selected = model.selectedASRModelID == choice.id
            if allowsSelectionControls {
                Button { model.selectASRModel(choice) } label: {
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(selected ? Color.green : Color.secondary)
                }
                .buttonStyle(.borderless)
                .disabled(!model.canChangeASRConfiguration || selected)
                .help(L("asr.select"))
                .accessibilityLabel(L(selected ? "asr.default" : "asr.select"))
            } else {
                Button(role: .destructive) { pendingRemoval = choice } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
                .disabled(!model.canChangeASRConfiguration)
                .help(L("asr.remove"))
                .accessibilityLabel(L("asr.remove"))
            }
        } else if choice == .gigaam {
            Button { model.downloadASRModel(choice) } label: {
                Image(systemName: "arrow.down.circle")
            }
            .buttonStyle(.borderless)
            .disabled(model.busy || model.running || model.gigaamArtifactExists)
            .help(model.running ? L("asr.error.stopFirst") : L("asr.download"))
            .accessibilityLabel(L("asr.download"))
            Button { model.importGigaamModel() } label: {
                Image(systemName: "square.and.arrow.down")
            }
            .buttonStyle(.borderless)
            .disabled(model.busy || model.running || model.gigaamArtifactExists)
            .help(model.running ? L("asr.error.stopFirst") : L("asr.import"))
            .accessibilityLabel(L("asr.import"))
        } else {
            Button { model.downloadASRModel(choice) } label: {
                Image(systemName: "arrow.down.circle")
            }
            .buttonStyle(.borderless)
            .disabled(model.busy || model.running)
            .help(model.running ? L("asr.error.stopFirst") : L("asr.download"))
            .accessibilityLabel(L("asr.download"))
        }
    }
}
#endif
