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
    var raw: String?
    var recognitionSeconds: Double?
    var dictionaryID: String?
    var warmed: Bool?
}

/// The comparison uses the same bounded batch pipeline as Finder and never writes transcripts.
struct ModelComparisonView: View {
    @ObservedObject var model: AppModel
    @State private var selected = Set<ASRModelChoice>()
    @State private var source: URL?
    @State private var reference = ""
    @State private var checks = ""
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
            TextField(L("review59.terms"), text: $checks)
            if Set(results.compactMap(\.dictionaryID)).count > 1 {
                Text(L("review59.changed")).foregroundStyle(.orange)
            }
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
                        if let elapsed = result.recognitionSeconds {
                            Text(String(format: L("review59.time"), elapsed, max(0, seconds - elapsed)))
                            if let warmed = result.warmed { Text(L(warmed ? "review59.warm" : "review59.cold")) }
                        }
                        if let raw = result.raw {
                            ComparisonText(title: L("review59.raw"), text: raw, reference: reference, checks: checks)
                        }
                        if result.error == nil {
                            ComparisonText(title: L("review59.after"), text: result.transcript, reference: reference, checks: checks)
                        }
                    }
                    if let error = result.error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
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
                    let warmed = try? await model.api.health().worker?.models?.first(where: { $0.model == choice.id })?.loaded
                    let start = ContinuousClock.now
                    func elapsed() -> Double {
                        let time = start.duration(to: .now).components
                        return max(0.000001, Double(time.seconds) + Double(time.attoseconds) / 1e18)
                    }
                    do {
                        let job = FinderJob(id: UUID(), source: source, model: choice.id)
                        let raw = try await FinderTranscriptionQueue.process(job: job, api: model.api) { _, _ in }
                        let recognition = elapsed()
                        var response: (value: FinderNormalizationResponse, etag: String)?
                        var issue: String?
                        do { response = try await model.api.normalizeWithIdentity(raw) }
                        catch { issue = L("review59.failed") + " " + error.localizedDescription }
                        results.append(ComparisonResult(model: choice.title, seconds: elapsed(), duration: duration,
                            transcript: response?.value.text ?? "", error: issue, raw: raw, recognitionSeconds: recognition,
                            dictionaryID: response?.etag, warmed: warmed))
                    } catch {
                        results.append(ComparisonResult(model: choice.title, seconds: nil, duration: duration, transcript: "", error: error.localizedDescription))
                    }
                }
            } catch { failure = error.localizedDescription }
        }
    }
}

func missingTerms(_ terms: String, in text: String) -> [String] {
    let boundaries = #"[\p{L}\p{N}_+#./-]"#
    return terms.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { term in
        guard !term.isEmpty else { return false }
        let escaped = NSRegularExpression.escapedPattern(for: term)
        return text.range(of: "(?<!\(boundaries))\(escaped)(?![\\p{L}\\p{N}_+#/-]|\\.[\\p{L}\\p{N}])", options: .regularExpression) == nil
    }
}

private struct ComparisonText: View {
    let title: String
    let text: String
    let reference: String
    let checks: String
    @State private var rate: Double?
    @State private var tooLong = false

    var body: some View {
        VStack(alignment: .leading) {
            Text(title).bold()
            if let rate { Text(String(format: L("comparison.wer"), rate * 100)) }
            if tooLong { Text(L("review59.long")).foregroundStyle(.secondary) }
            if !checks.isEmpty {
                let missing = missingTerms(checks, in: text)
                Text(missing.isEmpty ? L("review59.all") : L("review59.missing") + " " + missing.joined(separator: ", "))
            }
            Text(text).textSelection(.enabled)
        }
        .task(id: reference) {
            rate = nil
            tooLong = false
            guard !reference.isEmpty else { return }
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            let ref = reference, hyp = text
            let job = Task.detached(priority: .utility) { wordErrorRate(reference: ref, hypothesis: hyp) }
            let value = await withTaskCancellationHandler { await job.value } onCancel: { job.cancel() }
            guard !Task.isCancelled else { return }
            rate = value
            tooLong = value == nil && ref.rangeOfCharacter(from: .alphanumerics) != nil
        }
    }
}

/// Standard word edit distance; case and punctuation differences are ignored.
func wordErrorRate(reference: String, hypothesis: String) -> Double? {
    func words(_ text: String) -> [String] {
        text.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
    }
    let expected = words(reference), actual = words(hypothesis)
    guard !expected.isEmpty, expected.count <= 25_000_000 / max(actual.count, 1) else { return nil }
    var previous = Array(0...actual.count)
    for (i, word) in expected.enumerated() {
        if Task.isCancelled { return nil }
        var row = [i + 1] + Array(repeating: 0, count: actual.count)
        for (j, other) in actual.enumerated() {
            row[j + 1] = min(previous[j + 1] + 1, row[j] + 1, previous[j] + (word == other ? 0 : 1))
        }
        previous = row
    }
    return Double(previous[actual.count]) / Double(expected.count)
}
#endif
