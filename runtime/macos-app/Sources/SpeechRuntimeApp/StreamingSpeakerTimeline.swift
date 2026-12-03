#if os(macOS)
import Foundation

/// Speaker intervals use offsets on the system-audio stream, in milliseconds.
/// Labels apply only where a turn overlaps an utterance; silence is not guessed.
struct StreamingSpeakerTimeline {
    private var turns: [Int: [Range<Int>]] = [:]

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
            (speaker: speaker, overlap: intervals.reduce(0) { result, interval in
                result + max(0, min(interval.upperBound, endMs) - max(interval.lowerBound, startMs))
            })
        }
        guard let best = scores.filter({ $0.overlap > 0 }).sorted(by: {
            $0.overlap != $1.overlap ? $0.overlap > $1.overlap : $0.speaker < $1.speaker
        }).first else { return nil }
        return "remote:\(best.speaker + 1)"
    }
}
#endif
