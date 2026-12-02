#if os(macOS)
import Foundation

final class LiveAudioReference: @unchecked Sendable {
    private struct Chunk {
        let start: TimeInterval
        let samples: [Float]
        var end: TimeInterval { start + Double(samples.count) / 16_000 }
    }

    private let lock = NSLock()
    private var chunks: [Chunk] = []
    private var retainedSampleCount = 0
    private let maximumChunks = 512
    private let maximumSamples = 48_000

    func reset() {
        lock.withLock {
            chunks.removeAll(keepingCapacity: true)
            retainedSampleCount = 0
        }
    }

    func append(_ samples: [Float], at start: TimeInterval?) {
        guard let start, start.isFinite, !samples.isEmpty else { return }
        lock.withLock {
            chunks.append(Chunk(start: start, samples: samples))
            retainedSampleCount += samples.count
            if let latest = chunks.map(\.end).max() {
                while let first = chunks.first,
                      first.end < latest - 3 || chunks.count > maximumChunks || retainedSampleCount > maximumSamples {
                    retainedSampleCount -= chunks.removeFirst().samples.count
                }
            }
        }
    }

    func samples(start: TimeInterval?, count: Int) -> [Float]? {
        guard let start, start.isFinite, count > 0 else { return nil }
        let available = lock.withLock { chunks }
        var result = [Float](repeating: 0, count: count)
        var overlapCount = 0

        for chunk in available {
            let first = max(0, Int(((chunk.start - start) * 16_000).rounded(.up)))
            let last = min(count, Int(((chunk.end - start) * 16_000).rounded(.up)))
            guard first < last else { continue }
            overlapCount += last - first
            for outputIndex in first..<last {
                let offset = start + Double(outputIndex) / 16_000 - chunk.start
                let sourceIndex = Int((offset * 16_000).rounded())
                if chunk.samples.indices.contains(sourceIndex) {
                    result[outputIndex] = chunk.samples[sourceIndex]
                }
            }
        }

        return overlapCount > 0 ? result : nil
    }
}
#endif
