import Foundation

/// Presentation and preflight share this policy. Unknown health never means idle.
public enum UpdateAvailability: Equatable, Sendable {
    case ready, busy, activeSession, modelResident, unknownHealth

    public static func evaluate(busy: Bool, running: Bool, snapshot: RuntimeSnapshot?, prewarming: Bool) -> Self {
        if busy { return .busy }
        guard running else { return .ready }
        guard let snapshot, snapshot.ok, let streams = snapshot.streams,
              let models = snapshot.worker?.models, snapshot.hasWorker else { return .unknownHealth }
        if streams > 0 || models.contains(where: { ($0.inflight ?? 0) > 0 || ($0.interactive ?? 0) > 0 || ($0.batch ?? 0) > 0 }) {
            return .activeSession
        }
        if prewarming || models.contains(where: { $0.loaded == true || $0.loading == true }) || snapshot.tts?.loaded == true {
            return .modelResident
        }
        return .ready
    }
}
