#if os(macOS)
import Foundation

enum LiveNemotronReply {
    enum Issue: Error, Equatable {
        case noSpeakerTurns
        case invalidTiming
    }

    static func validate(_ reply: [String: Any], expectedSegmentCount: Int) -> Result<[[String: Any]], Issue> {
        guard let turns = reply["turns"] as? [[String: Any]] else { return .failure(.invalidTiming) }
        guard !turns.isEmpty else { return .failure(.noSpeakerTurns) }
        guard let annotated = reply["segments"] as? [[String: Any]],
              annotated.count == expectedSegmentCount,
              annotated.allSatisfy({ $0["source"] as? String == "system" }) else {
            return .failure(.invalidTiming)
        }
        return .success(annotated)
    }
}

struct LiveNemotronNoSpeakerTurns: Error {}

enum LiveNemotronCadence {
    static let firstAnalysisMinimumSamples = 5 * 16_000
    static let subsequentAnalysisIntervalSamples = 15 * 16_000

    static func shouldSchedule(audioSamples: Int, latestSpeechEndSample: Int,
                               lastScheduledSample: Int) -> Bool {
        guard audioSamples >= firstAnalysisMinimumSamples,
              audioSamples >= latestSpeechEndSample,
              lastScheduledSample >= 0,
              audioSamples >= lastScheduledSample else { return false }
        if lastScheduledSample == 0 { return true }
        return audioSamples - lastScheduledSample >= subsequentAnalysisIntervalSamples
    }
}

enum LiveNemotronRetryPolicy {
    enum Phase: Equatable {
        case live
        case final
    }

    static func delay(for error: Error, phase: Phase, retriesUsed: Int) -> TimeInterval? {
        guard error.localizedDescription.localizedCaseInsensitiveContains("diarization is already running") else {
            return nil
        }
        let delays: [TimeInterval] = phase == .live
            ? [0.5, 1]
            : [0.5, 1, 2, 4, 8, 12, 12, 12, 12, 12]
        guard delays.indices.contains(retriesUsed) else { return nil }
        return delays[retriesUsed]
    }

    static func run<Value>(phase: Phase,
                           perform: () async throws -> Value,
                           wait: (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) },
                           onRetry: (Int, TimeInterval) -> Void = { _, _ in }) async throws -> Value {
        var retriesUsed = 0
        while true {
            do {
                return try await perform()
            } catch {
                guard let delay = delay(for: error, phase: phase, retriesUsed: retriesUsed) else {
                    throw error
                }
                onRetry(retriesUsed + 1, delay)
                retriesUsed += 1
                try await wait(UInt64(delay * 1_000_000_000))
            }
        }
    }
}
#endif
