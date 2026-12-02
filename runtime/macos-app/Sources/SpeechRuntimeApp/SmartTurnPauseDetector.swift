#if os(macOS)
import Foundation

/// A small energy VAD used only to decide when to ask the optional Smart Turn model.
/// Audio is canonical 16 kHz mono. The model still makes the turn-complete decision.
struct SmartTurnPauseDetector {
    private let maxWindowSamples = 8 * 16_000
    private let pauseSamples = 12_800 // 800 ms
    private let minimumSpeechSamples = 12_800
    private let energyThreshold: Float = 0.012

    private var tail: [Float] = []
    private var silenceCount = 0
    private var speechCount = 0
    private var heardSpeech = false

    mutating func append(_ samples: [Float]) -> SmartTurnPauseEvent? {
        guard !samples.isEmpty else { return nil }
        tail.append(contentsOf: samples)
        if tail.count > maxWindowSamples { tail.removeFirst(tail.count - maxWindowSamples) }

        let rms = sqrt(samples.reduce(Float.zero) { $0 + $1 * $1 } / Float(samples.count))
        if rms >= energyThreshold {
            heardSpeech = true
            speechCount += samples.count
            silenceCount = 0
            return .speech
        }

        guard heardSpeech else { return nil }
        silenceCount += samples.count
        guard silenceCount >= pauseSamples else { return nil }
        heardSpeech = false
        silenceCount = 0
        guard speechCount >= minimumSpeechSamples, !tail.isEmpty else {
            speechCount = 0
            return nil
        }
        speechCount = 0
        return .pause(tail)
    }

    mutating func reset() {
        tail.removeAll(keepingCapacity: true)
        silenceCount = 0
        speechCount = 0
        heardSpeech = false
    }
}

enum SmartTurnPauseEvent {
    case speech
    case pause([Float])
}
#endif
