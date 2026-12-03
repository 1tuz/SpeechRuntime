#if os(macOS)
import Foundation

/// Maps per-stream 16 kHz sample offsets to the shared host-clock timeline.
/// Missing timestamps remain gaps; a later source restart begins a new span.
struct AudioTimelineMap {
    private struct Span {
        var start: Int
        var end: Int
        let hostTime: TimeInterval
    }
    private var spans: [Span] = []

    mutating func append(startSample: Int, count: Int, captureTime: TimeInterval?) {
        guard startSample >= 0, count > 0, let captureTime, captureTime.isFinite,
              startSample <= Int.max - count else { return }
        let end = startSample + count
        if let last = spans.last, last.end == startSample,
           abs(captureTime - (last.hostTime + Double(startSample - last.start) / 16_000)) < 0.001 {
            spans[spans.count - 1].end = end
        } else {
            spans.append(Span(start: startSample, end: end, hostTime: captureTime))
        }
    }

    func time(atMilliseconds milliseconds: UInt64) -> TimeInterval? {
        guard milliseconds <= UInt64(Int.max / 16) else { return nil }
        let sample = Int(milliseconds) * 16
        var low = 0, high = spans.count
        while low < high {
            let middle = low + (high - low) / 2
            if spans[middle].start <= sample { low = middle + 1 } else { high = middle }
        }
        guard low > 0 else { return nil }
        let span = spans[low - 1]
        guard sample < span.end else { return nil }
        return span.hostTime + Double(sample - span.start) / 16_000
    }
}
#endif
