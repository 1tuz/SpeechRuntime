import Foundation
import SpeechRuntimeCore

enum PerformanceCLI {
    private struct SnapshotFile: Decodable {
        let generation: UUID
        let daemonPID: Int32
        let updatedAt: Date
        let metrics: [PerformanceMetric]
    }

    static func run(_ arguments: [String], now: Date = Date()) throws -> String {
        var args = arguments
        var directory: URL?
        if let index = args.firstIndex(of: "--directory") {
            guard index + 1 < args.count, !args[index + 1].hasPrefix("--") else {
                throw RuntimeError.message("--directory requires a path")
            }
            directory = URL(fileURLWithPath: args[index + 1], isDirectory: true).standardizedFileURL
            args.removeSubrange(index...(index + 1))
        }
        guard !args.contains(where: { $0.hasPrefix("--") }) else {
            throw RuntimeError.message("unknown diagnostics option")
        }
        guard args.count == 1, let command = args.first else {
            throw RuntimeError.message("usage: sr diagnostics <enable|disable|status|clear> [--directory path]")
        }
        let store = PerformanceStore(directory: directory ?? defaultDirectory)
        switch command {
        case "enable":
            let control = try store.setEnabled(true)
            return "performance diagnostics enabled (generation \(control.generation))"
        case "disable":
            let control = try store.setEnabled(false)
            return "performance diagnostics disabled; recorded history retained (generation \(control.generation))"
        case "clear":
            let control = try store.clear()
            return "performance diagnostics history cleared; enabled=\(control.enabled)"
        case "status":
            return status(store: store, now: now)
        default:
            throw RuntimeError.message("unknown diagnostics command \(command); use enable, disable, status, or clear")
        }
    }

    private static var defaultDirectory: URL {
        Paths.support.appendingPathComponent("Diagnostics", isDirectory: true)
    }

    private static func status(store: PerformanceStore, now: Date) -> String {
        let control = store.control()
        var lines = ["performance diagnostics: \(control.enabled ? "enabled" : "disabled")",
                     "history: \(ByteCountFormatter.string(fromByteCount: store.historyBytes, countStyle: .file))"]
        guard control.enabled else {
            lines.append("metrics: unavailable while disabled")
            return lines.joined(separator: "\n")
        }
        let file = store.directory.appendingPathComponent("snapshot.json")
        guard let handle = try? FileHandle(forReadingFrom: file) else {
            lines.append("metrics: waiting for the daemon snapshot")
            return lines.joined(separator: "\n")
        }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 65_537), data.count <= 65_536,
              let snapshot = try? JSONDecoder().decode(SnapshotFile.self, from: data),
              snapshot.generation == control.generation else {
            lines.append("metrics: waiting for the daemon snapshot")
            return lines.joined(separator: "\n")
        }
        let age = max(0, Int(now.timeIntervalSince(snapshot.updatedAt)))
        lines.append("snapshot: daemon pid \(snapshot.daemonPID), updated \(age)s ago")
        if snapshot.metrics.isEmpty {
            lines.append("metrics: no samples yet")
        } else {
            lines.append("stage                    count   avg ms   last ms   min ms   max ms   failures")
            for metric in snapshot.metrics.sorted(by: { $0.stage.rawValue < $1.stage.rawValue }) {
                let stage = metric.stage.rawValue.padding(toLength: 24, withPad: " ", startingAt: 0)
                let values = String(format: "%5d %8.1f %9.1f %8.1f %8.1f %9d",
                                    metric.count, metric.averageMs, metric.lastMs,
                                    metric.minimumMs, metric.maximumMs, metric.failures)
                lines.append("\(stage) \(values)")
            }
        }
        return lines.joined(separator: "\n")
    }
}
