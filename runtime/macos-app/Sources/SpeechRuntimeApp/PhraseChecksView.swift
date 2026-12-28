import AppKit
import SwiftUI
import SpeechTextTools

struct PhraseCheck: Equatable, Sendable {
    let source: String
    let expected: String

    static func parse(_ input: String) throws -> [Self] {
        let lines = input.split(whereSeparator: \.isNewline)
        guard (1...100).contains(lines.count) else { throw Failure.invalidTSV }
        return try lines.map { line in
            let pair = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard pair.count == 2, pair.allSatisfy({ (1...500).contains($0.count) }) else { throw Failure.invalidTSV }
            return Self(source: String(pair[0]), expected: String(pair[1]))
        }
    }

    enum Failure: Error { case invalidTSV }

    func compare(_ saved: DictionaryDocument, _ draft: DictionaryDocument) throws -> String {
        let old = try TranscriptNormalizer.normalize(source, document: saved).text
        let new = try TranscriptNormalizer.normalize(source, document: draft).text
        let marker = new == expected ? "✓" : (old == expected ? "⚠" : "✗")
        return "\(marker) \(source) → \(new)\n\(L("review59.expected")) \(expected)\n\(L("review59.saved")) \(old)"
    }
}

struct PhraseChecksView: View {
    @ObservedObject var model: DictionaryWindowModel
    @State private var results: [String] = []
    @State private var busy = false
    @State private var error: String?
    @State private var task: Task<Void, Never>?

    var body: some View {
        DisclosureGroup(L("review59.phrases")) {
            VStack(alignment: .leading, spacing: 6) {
                Text(L("review59.tsv")).font(.caption)
                Button(L("review59.run")) { run() }.disabled(busy || !model.loaded)
                if busy { ProgressView().controlSize(.small) }
                if let error { Text(error).foregroundStyle(.red) }
                ForEach(results.indices, id: \.self) { i in
                    Text(results[i]).font(.caption).textSelection(.enabled)
                }
            }
        }
        .onChange(of: model.draft) { reset() }
        .onChange(of: model.baseline) { reset() }
        .onDisappear { reset() }
    }

    private func reset() {
        task?.cancel()
        results = []
        busy = false
        error = nil
    }

    private func run() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        reset()
        busy = true
        let saved = model.baseline, draft = model.draft
        task = Task { @MainActor in
            let work = Task.detached(priority: .userInitiated) {
                let handle = try FileHandle(forReadingFrom: url)
                defer { try? handle.close() }
                guard let data = try handle.read(upToCount: 524289), data.count <= 524288,
                      let input = String(data: data, encoding: .utf8) else { throw PhraseCheck.Failure.invalidTSV }
                return try PhraseCheck.parse(input).map { check in
                    try Task.checkCancellation()
                    return try check.compare(saved, draft)
                }
            }
            let result = await withTaskCancellationHandler { await work.result } onCancel: { work.cancel() }
            guard !Task.isCancelled else { return }
            busy = false
            switch result {
            case .success(let rows): results = rows
            case .failure(let failure): error = failure is PhraseCheck.Failure ? L("review59.tsv") : failure.localizedDescription
            }
        }
    }
}
