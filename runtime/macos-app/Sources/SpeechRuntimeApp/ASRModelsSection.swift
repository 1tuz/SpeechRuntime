#if os(macOS)
import SwiftUI
import RuntimeUIModel

/// Stable model IDs for the ASR manager.
enum ASRModelChoice: String, CaseIterable, Identifiable, Hashable {
    case parakeetUltra = "parakeet-ultra"
    case gigaamV4RNNT = "gigaam-v4-rnnt"

    var id: String { rawValue }
    var title: String {
        switch self {
        case .parakeetUltra: "NVIDIA Parakeet Ultra"
        case .gigaamV4RNNT: "GigaAM-v4 RNN-T"
        }
    }
    var detail: String {
        switch self {
        case .parakeetUltra:
            return "Q8_0 \u{00B7} " + ByteCountFormatter.string(fromByteCount: ModelSpec.expectedBytes, countStyle: .file)
        case .gigaamV4RNNT:
            return Self.gigaamDetail()
        }
    }

    /// Cached GigaAM summary; re-read only when the file's (size, modification)
    /// changes, so SwiftUI body calls stay cheap.
    private static var gigaamDetailCache: (size: Int64, modified: Double, text: String)?

    /// Actual quantization and size of the installed GigaAM file; the expected
    /// published Q8 when nothing is installed, size only when unreadable.
    static func gigaamDetail() -> String {
        let attributes = try? FileManager.default.attributesOfItem(atPath: AppPaths.gigaamModel.path)
        guard let size = (attributes?[.size] as? NSNumber)?.int64Value else {
            return "Q8_0 \u{00B7} " + ByteCountFormatter.string(fromByteCount: GigaamModelSpec.expectedBytes, countStyle: .file)
        }
        let modified = (attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        if let cached = gigaamDetailCache, cached.size == size, cached.modified == modified { return cached.text }
        let sizeText = ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
        let text: String
        switch (try? GGUFHeader.read(at: AppPaths.gigaamModel))?.quantization {
        case .q8_0: text = "Q8_0 \u{00B7} " + sizeText
        case .f16: text = "F16 \u{00B7} " + sizeText
        case .mixed: text = L("asr.gigaam.quantMixed") + " \u{00B7} " + sizeText
        case .unknown: text = "GGUF \u{00B7} " + sizeText
        case nil: text = sizeText
        }
        gigaamDetailCache = (size, modified, text)
        return text
    }
}

@MainActor
struct ASRModelsSection: View {
    @ObservedObject var model: AppModel
    @State private var hovered: ASRModelChoice?
    @State private var pendingRemoval: ASRModelChoice?
    @FocusState private var focusedRemoval: ASRModelChoice?

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(L("asr.title")).font(.system(size: 12, weight: .semibold))
            ForEach(ASRModelChoice.allCases) { choice in row(choice) }
        }
        .onChange(of: model.busy) { _, busy in
            if busy { pendingRemoval = nil }
        }
        .onChange(of: model.running) { _, running in
            if running { pendingRemoval = nil }
        }
    }

    private func row(_ choice: ASRModelChoice) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                Text(choice.title).font(.system(size: 12, weight: .medium))
                Text(choice.detail).font(.system(size: 10)).foregroundStyle(.secondary)
                Text(status(choice)).font(.system(size: 10)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if model.isInstalled(choice) {
                    Picker(L("asr.backend"), selection: Binding(
                        get: { model.asrBackends[choice.id] ?? (choice == .parakeetUltra ? "ane" : "gpu") },
                        set: { model.setASRBackend($0, for: choice) }
                    )) {
                        Text("CPU").tag("cpu")
                        Text("Metal GPU").tag("gpu")
                        Text("Apple Neural Engine").tag("ane")
                    }
                    .pickerStyle(.menu).font(.system(size: 10))
                    .disabled(model.busy || model.running)
                    .help(L("asr.backendHelp"))
                }
            }
            Spacer(minLength: 3)
            controls(choice)
        }
        .padding(9)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))
        .contentShape(Rectangle())
        .onHover { inside in
            if inside { hovered = choice }
            else {
                if hovered == choice { hovered = nil }
                if pendingRemoval == choice && focusedRemoval != choice { pendingRemoval = nil }
            }
        }
    }

    private func status(_ choice: ASRModelChoice) -> String {
        // A legacy non-Q8 install (e.g. the earlier F16 export) advertises the
        // published Q8 asset in both the installed and unverified states.
        let q8Note = choice == .gigaamV4RNNT && model.gigaamNeedsQ8Upgrade ? " · " + L("asr.gigaam.q8available") : ""
        if model.isInstalled(choice) {
            let label = L("asr.installed") + (model.selectedASRModelID == choice.id ? " · " + L("asr.default") : "")
            if model.running {
                let current = model.snapshot?.worker?.models?.first(where: { $0.model == choice.id })
                let state = current?.loading == true ? L("model.loading")
                    : (current?.loaded == true ? L("model.loaded") : L("model.idle"))
                return label + " · " + state + q8Note
            }
            return label + q8Note
        }
        if model.hasArtifact(choice) { return L("asr.unverified") + q8Note }
        return L("asr.notInstalled")
    }

    @ViewBuilder
    private func controls(_ choice: ASRModelChoice) -> some View {
        if model.isInstalled(choice) {
            let selected = model.selectedASRModelID == choice.id
            Button { model.selectASRModel(choice) } label: {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(selected ? Color.green : Color.secondary)
            }
            .buttonStyle(.borderless)
            .disabled(model.busy || selected)
            .help(L("asr.select"))
            .accessibilityLabel(L(selected ? "asr.default" : "asr.select"))
        } else if choice == .gigaamV4RNNT {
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
        // Legacy non-Q8 GigaAM installs get the published Q8 as an in-place
        // upgrade; the swap keeps the current file until the new one verifies.
        if choice == .gigaamV4RNNT && model.gigaamNeedsQ8Upgrade {
            Button { model.upgradeGigaamToQ8() } label: {
                Image(systemName: "arrow.up.circle")
            }
            .buttonStyle(.borderless)
            .disabled(model.busy || model.running)
            .help(model.running ? L("asr.error.stopFirst") : L("asr.gigaam.update.help"))
            .accessibilityLabel(L("asr.gigaam.update.action"))
        }
        if model.hasArtifact(choice) {
            removalControls(choice)
        }
    }

    @ViewBuilder
    private func removalControls(_ choice: ASRModelChoice) -> some View {
        let armed = pendingRemoval == choice
        let visible = hovered == choice || armed || focusedRemoval == choice
        HStack(spacing: 6) {
            // First click: trash -> checkmark. Only the second click removes files.
            Button {
                if armed {
                    pendingRemoval = nil
                    model.removeASRModel(choice)
                } else {
                    pendingRemoval = choice
                }
            } label: {
                Image(systemName: armed ? "checkmark" : "trash")
                    .foregroundStyle(armed ? Color.red : Color.secondary)
                    .frame(width: 18, height: 22)
            }
            .buttonStyle(.borderless)
            .focusable()
            .focused($focusedRemoval, equals: choice)
            .disabled(model.running || model.busy)
            .help(model.running ? L("asr.error.stopFirst") : L(armed ? "asr.confirmRemove" : "asr.remove"))
            .accessibilityLabel(L(armed ? "asr.confirmRemove" : "asr.remove"))
            if armed {
                Button { pendingRemoval = nil } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless)
                    .help(L("cancel"))
                    .accessibilityLabel(L("cancel"))
            }
        }
        .opacity(visible ? 1 : 0)
        .allowsHitTesting(visible)
        .onExitCommand { pendingRemoval = nil }
    }
}
#endif
