#if os(macOS)
import SwiftUI
import RuntimeUIModel

/// Stable model IDs for the ASR manager. GigaAM v4 is intentionally unavailable
/// until a real native decoder and a pinned, verified model bundle are shipped.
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
            "Q8_0 \u{00B7} " + ByteCountFormatter.string(fromByteCount: ModelSpec.expectedBytes, countStyle: .file)
        case .gigaamV4RNNT:
            L("asr.gigaam.detail")
        }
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
                Text(detail(choice)).font(.system(size: 10)).foregroundStyle(.secondary)
                Text(status(choice)).font(.system(size: 10)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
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

    private func detail(_ choice: ASRModelChoice) -> String {
        guard choice == .parakeetUltra else { return choice.detail }
        let device = model.snapshot?.selectedModel?.device
        let label = device.map { $0.lowercased().contains("ane") ? "Apple Neural Engine" : $0 }
        return choice.detail + " · " + (label ?? "Apple Neural Engine")
    }

    private func status(_ choice: ASRModelChoice) -> String {
        if choice == .gigaamV4RNNT { return L("asr.gigaam.unavailable") }
        if model.parakeetInstalled {
            if model.running {
                let state = model.snapshot?.selectedModel?.loading == true ? L("model.loading")
                    : (model.snapshot?.modelLoaded == true ? L("model.loaded") : L("model.idle"))
                return L("asr.defaultInstalled") + " · " + state
            }
            return L("asr.defaultInstalled")
        }
        if model.parakeetArtifactExists { return L("asr.unverified") }
        return L("asr.notInstalled")
    }

    @ViewBuilder
    private func controls(_ choice: ASRModelChoice) -> some View {
        if choice == .gigaamV4RNNT {
            Image(systemName: "lock.circle")
                .foregroundStyle(.secondary)
                .accessibilityLabel(L("asr.gigaam.unavailable"))
        } else {
            if model.parakeetInstalled {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .accessibilityLabel(L("asr.defaultInstalled"))
            } else {
                Button { model.downloadASRModel(choice) } label: {
                    Image(systemName: "arrow.down.circle")
                }
                .buttonStyle(.borderless)
                .disabled(model.busy || model.running)
                .help(model.running ? L("asr.error.stopFirst") : L("asr.download"))
                .accessibilityLabel(L("asr.download"))
            }
            if model.parakeetArtifactExists {
                removalControls(choice)
            }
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
