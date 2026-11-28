import AVFoundation
import FluidAudio
import Foundation

@main
struct LocalVQESpike {
    static func main() async throws {
        guard CommandLine.arguments.count == 3 else {
            fputs("usage: localvqe-spike <mic-audio-file> <model-directory>\n", stderr)
            exit(64)
        }

        let inputURL = URL(fileURLWithPath: CommandLine.arguments[1])
        let modelDirectory = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
        let inputFile = try AVAudioFile(forReading: inputURL)
        let inputFrames = Int(inputFile.length)
        let inputRate = inputFile.fileFormat.sampleRate
        guard inputFrames > 0, inputRate == 16_000, inputFile.fileFormat.channelCount == 1 else {
            throw SpikeError.inputFormat(rate: inputRate, channels: inputFile.fileFormat.channelCount)
        }

        let config = LocalVqeConfig(
            variant: .v13,
            chunk: .realtime16ms,
            computeUnits: .cpuOnly
        )
        let manager = try LocalVqeManager(config: config, modelDirectory: modelDirectory)
        let started = ContinuousClock.now

        // No far-end recording is available, so this intentionally exercises only
        // the documented silent-reference noise-suppression/dereverberation path.
        let output = try await manager.process(micURL: inputURL, referenceURL: nil)
        let elapsed = started.duration(to: .now)

        guard output.count == inputFrames else {
            throw SpikeError.outputLength(expected: inputFrames, actual: output.count)
        }
        guard output.allSatisfy(\.isFinite) else { throw SpikeError.nonFiniteOutput }

        let peak = output.reduce(Float.zero) { max($0, abs($1)) }
        guard peak <= 8 else { throw SpikeError.unboundedOutput(peak) }
        let rms = sqrt(output.reduce(Double.zero) { $0 + Double($1) * Double($1) } / Double(output.count))
        guard rms > 0 else { throw SpikeError.silentOutput }
        let elapsedParts = elapsed.components
        let processingMilliseconds = Double(elapsedParts.seconds) * 1000
            + Double(elapsedParts.attoseconds) / 1e15

        print("model=LocalVQE-v1.3-4.8M-16ms-CoreML")
        print("compute=cpuOnly")
        print("reference=none; mode=noise-suppression+dereverberation; AEC=not-tested")
        print("input_sample_rate_hz=\(Int(inputRate)) input_frames=\(inputFrames)")
        print("output_sample_rate_hz=16000 output_frames=\(output.count)")
        print("output_peak_abs=\(peak) output_rms=\(rms)")
        print("processing_ms=\(processingMilliseconds)")
        print("audio_output_file=none")
    }
}

enum SpikeError: Error, CustomStringConvertible {
    case emptyInput
    case inputFormat(rate: Double, channels: UInt32)
    case outputLength(expected: Int, actual: Int)
    case nonFiniteOutput
    case unboundedOutput(Float)
    case silentOutput

    var description: String {
        switch self {
        case .emptyInput:
            "input has no audio frames"
        case let .inputFormat(rate, channels):
            "expected 16 kHz mono input, got \(rate) Hz and \(channels) channels"
        case let .outputLength(expected, actual):
            "output length mismatch: expected \(expected), got \(actual)"
        case .nonFiniteOutput:
            "output contains a non-finite sample"
        case let .unboundedOutput(peak):
            "output peak exceeds conservative bound: \(peak)"
        case .silentOutput:
            "output is unexpectedly silent"
        }
    }
}
