#if os(macOS)
import Foundation

/// Speaker intervals use offsets on the system-audio stream, in milliseconds.
/// Labels apply only where a turn overlaps an utterance; silence is not guessed.
struct StreamingSpeakerTimeline {
    private var turns: [Int: [Range<Int>]] = [:]

    /// Replaces the complete Wavo snapshot. Wavo reports one-based IDs, while
    /// stream events use zero-based speaker indices.
    @discardableResult
    mutating func replace(remoteTurns: [(speaker: Int, startMs: Int, endMs: Int)]) -> Bool {
        var replacement = StreamingSpeakerTimeline()
        for turn in remoteTurns {
            guard turn.speaker > 0,
                  replacement.append(speaker: turn.speaker - 1,
                                     startMs: turn.startMs, endMs: turn.endMs) else { return false }
        }
        turns = replacement.turns
        return true
    }

    @discardableResult
    mutating func append(speaker: Int, startMs: Int, endMs: Int) -> Bool {
        guard (0..<8).contains(speaker), startMs >= 0, endMs > startMs, endMs <= 86_400_000 else { return false }
        var ranges = turns[speaker, default: []]
        ranges.append(startMs..<endMs)
        ranges.sort { $0.lowerBound < $1.lowerBound }
        var merged: [Range<Int>] = []
        for range in ranges {
            if let last = merged.last, range.lowerBound <= last.upperBound {
                merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound)
            } else {
                merged.append(range)
            }
        }
        turns[speaker] = merged
        return true
    }

    func speakerID(startMs: Int, endMs: Int) -> String? {
        guard startMs >= 0, endMs > startMs else { return nil }
        let scores = turns.map { speaker, intervals in
            let overlap = intervals.reduce(0) { result, interval in
                result + max(0, min(interval.upperBound, endMs) - max(interval.lowerBound, startMs))
            }
            let distance = overlap > 0 ? 0 : intervals.reduce(Int.max) { nearest, interval in
                let gap = endMs <= interval.lowerBound
                    ? interval.lowerBound - endMs
                    : startMs >= interval.upperBound ? startMs - interval.upperBound : 0
                return min(nearest, gap)
            }
            return (speaker: speaker, overlap: overlap, distance: distance)
        }
        guard let best = scores.sorted(by: {
            if $0.overlap != $1.overlap { return $0.overlap > $1.overlap }
            if $0.distance != $1.distance { return $0.distance < $1.distance }
            return $0.speaker < $1.speaker
        }).first else { return nil }
        return "remote:\(best.speaker + 1)"
    }
}
#endif
