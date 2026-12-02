#if os(macOS)
import Foundation

/// These are process-accounting estimates, not system-wide memory usage.
enum RuntimeProcessRole: String, Sendable {
    case ui, daemon, worker, tts, enhancement
    var localizationKey: String { "metric.process." + rawValue }
}

struct RuntimeProcessRow: Identifiable, Sendable {
    let role: RuntimeProcessRole
    let pid: Int32
    let cpuPercent: Double?
    let rssBytes: UInt64?
    let footprintBytes: UInt64?
    var id: Int32 { pid }
}

struct RuntimeProcessUsage: Sendable {
    let rows: [RuntimeProcessRow]
    /// Required UI, daemon and worker PIDs are present. Optional sidecar
    /// information from old daemons may be missing; the UI names this scope.
    let corePIDsKnown: Bool

    var cpuPercent: Double? {
        guard corePIDsKnown, !rows.isEmpty,
              rows.allSatisfy({ $0.cpuPercent != nil }) else { return nil }
        return rows.compactMap(\.cpuPercent).reduce(0, +)
    }
    var rssBytes: UInt64? { sum(\.rssBytes) }
    var footprintBytes: UInt64? { sum(\.footprintBytes) }

    private func sum(_ keyPath: KeyPath<RuntimeProcessRow, UInt64?>) -> UInt64? {
        guard corePIDsKnown, !rows.isEmpty else { return nil }
        var total: UInt64 = 0
        for row in rows {
            guard let value = row[keyPath: keyPath] else { return nil }
            let (next, overflow) = total.addingReportingOverflow(value)
            guard !overflow else { return nil }
            total = next
        }
        return total
    }
}
#endif
