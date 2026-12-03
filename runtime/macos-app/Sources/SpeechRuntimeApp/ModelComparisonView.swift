#if os(macOS)
import AppKit
import SwiftUI
import SpeechRuntimeCore

private struct ComparisonResult: Identifiable {
    let id = UUID()
    let model: String
    let seconds: Double?
    let duration: Double
    let transcript: String
    let error: String?
}

/// The comparison uses the same bounded batch pipeline as Finder and never writes transcripts.
struct ModelComparisonView: View {
    @ObservedObject var model: AppModel
    @State private var selected = Set<ASRModelChoice>()
    @State private var source: URL?
    @State private var reference = ""
    @State private var results: [ComparisonResult] = []
    @State private var running = false
    @State private var current = ""
    @State private var failure: String?

    var body: some View {
        Section(L("comparison.title")) {
            Button(source?.lastPathComponent ?? L("comparison.choose")) { chooseFile() }
                .disabled(running)
            ForEach(ASRModelChoice.allCases.filter { model.isInstalled($0) }) { choice in
                Toggle(choice.title, isOn: Binding(get: { selected.contains(choice) }, set: { value in
                    if value { selected.insert(choice) } else { selected.remove(choice) }
                })).disabled(running)
            }
            Text(L("comparison.reference")).font(.caption).foregroundStyle(.secondary)
            TextEditor(text: $reference).frame(minHeight: 65).disabled(running)
            Text(L("comparison.note")).font(.caption).foregroundStyle(.secondary)
            Button(L("comparison.run")) { run() }
                .disabled(running || source == nil || selected.isEmpty || !model.running)
            if running { ProgressView(current) }
            if let failure { Text(failure).foregroundStyle(.red).textSelection(.enabled) }
            ForEach(results) { result in
                VStack(alignment: .leading, spacing: 5) {
                    Text(result.model).font(.headline)
                    if let seconds = result.seconds {
                        Text(String(format: L("comparison.metrics"), seconds, seconds / result.duration, result.duration / seconds))
                        if let wer = wordErrorRate(reference: reference, hypothesis: result.transcript) {
                            Text(String(format: L("comparison.wer"), wer * 100))
                        }
                        Text(result.transcript).textSelection(.enabled)
                    } else if let error = result.error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
                }.padding(.vertical, 4)
            }
        }
    }

    private func chooseFile() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK { source = panel.url; results = [] }
    }

    private func run() {
        guard let source else { return }
        let choices = ASRModelChoice.allCases.filter { selected.contains($0) && model.isInstalled($0) }
        guard !choices.isEmpty else { return }
        running = true; failure = nil; results = []
        Task { @MainActor in
            defer { running = false; current = "" }
            let scoped = source.startAccessingSecurityScopedResource()
            defer { if scoped { source.stopAccessingSecurityScopedResource() } }
            do {
                // Count decoded frames to support formats AVFoundation cannot inspect.
                var duration = 0.0
                try await FinderMediaDecoder.decode(source) { buffer in
                    guard buffer.format.sampleRate > 0 else { throw AppFailure(L("finder.error.decode")) }
                    duration += Double(buffer.frameLength) / buffer.format.sampleRate
                }
                guard duration > 0 else { throw AppFailure(L("finder.error.empty")) }
                for choice in choices {
                    current = choice.title
                    let start = ContinuousClock.now
                    do {
                        let job = FinderJob(id: UUID(), source: source, model: choice.id)
                        let raw = try await FinderTranscriptionQueue.process(job: job, api: model.api) { _, _ in }
                        let text = try await model.api.normalizeText(raw).text
                        let elapsed = start.duration(to: .now)
                        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
                        results.append(ComparisonResult(model: choice.title, seconds: max(seconds, 0.000001), duration: duration, transcript: text, error: nil))
                    } catch {
                        results.append(ComparisonResult(model: choice.title, seconds: nil, duration: duration, transcript: "", error: error.localizedDescription))
                    }
                }
            } catch { failure = error.localizedDescription }
        }
    }
}

/// Standard word edit distance; case and punctuation differences are ignored.
func wordErrorRate(reference: String, hypothesis: String) -> Double? {
    func words(_ text: String) -> [String] {
        text.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
    }
    let expected = words(reference), actual = words(hypothesis)
    guard !expected.isEmpty else { return nil }
    var previous = Array(0...actual.count)
    for (i, word) in expected.enumerated() {
        var row = [i + 1] + Array(repeating: 0, count: actual.count)
        for (j, other) in actual.enumerated() {
            row[j + 1] = min(previous[j + 1] + 1, row[j] + 1, previous[j] + (word == other ? 0 : 1))
        }
        previous = row
    }
    return Double(previous[actual.count]) / Double(expected.count)
}
#endif
