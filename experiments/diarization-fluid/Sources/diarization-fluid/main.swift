import CoreML
import Foundation
import FluidAudio

@main
struct FluidDiarizationSidecar {
    static func main() async {
        do {
            guard CommandLine.arguments.count == 2 else {
                throw NSError(domain: "FluidDiarizationSidecar", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "expected one WAV file path"])
            }
            let root: URL
            if let configured = ProcessInfo.processInfo.environment["SPEECH_RUNTIME_PYANNOTE_MODEL_DIRECTORY"],
               configured.hasPrefix("/") {
                root = URL(fileURLWithPath: configured, isDirectory: true)
            } else {
                root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
                    .appendingPathComponent("FluidAudio/Models/speaker-diarization-coreml", isDirectory: true)
            }
            let segmentation = root.appendingPathComponent(ModelNames.Diarizer.segmentationFile)
            let embedding = root.appendingPathComponent(ModelNames.Diarizer.embeddingFile)
            func hasCompiledModel(_ url: URL) -> Bool {
                FileManager.default.fileExists(atPath: url.appendingPathComponent("coremldata.bin").path)
                    && FileManager.default.fileExists(atPath: url.appendingPathComponent("weights/weight.bin").path)
            }
            guard hasCompiledModel(segmentation), hasCompiledModel(embedding) else {
                throw NSError(domain: "FluidDiarizationSidecar", code: 2,
                              userInfo: [NSLocalizedDescriptionKey: "legacy model bundles are incomplete under \(root.path)"])
            }

            let configuration = MLModelConfiguration()
            configuration.computeUnits = .cpuAndNeuralEngine
            let models = try DiarizerModels.load(
                localSegmentationModel: segmentation,
                localEmbeddingModel: embedding,
                configuration: configuration
            )
            let diarizer = DiarizerManager()
            diarizer.initialize(models: models)
            let samples = try AudioConverter().resampleAudioFile(
                URL(fileURLWithPath: CommandLine.arguments[1]))
            let result = try diarizer.performCompleteDiarization(samples)

            var speakerNumbers: [String: Int] = [:]
            var rows: [[String: Any]] = []
            for segment in result.segments {
                guard segment.startTimeSeconds >= 0,
                      segment.endTimeSeconds > segment.startTimeSeconds else { continue }
                let speaker: Int
                if let known = speakerNumbers[segment.speakerId] {
                    speaker = known
                } else {
                    speaker = speakerNumbers.count + 1
                    guard speaker <= 8 else {
                        throw NSError(domain: "FluidDiarizationSidecar", code: 3,
                                      userInfo: [NSLocalizedDescriptionKey: "Pyannote returned more than 8 speakers"])
                    }
                    speakerNumbers[segment.speakerId] = speaker
                }
                rows.append([
                    "speaker": speaker,
                    "start_ms": Int((Double(segment.startTimeSeconds) * 1_000).rounded()),
                    "end_ms": Int((Double(segment.endTimeSeconds) * 1_000).rounded()),
                ])
            }
            let data = try JSONSerialization.data(withJSONObject: ["turns": rows])
            FileHandle.standardOutput.write(data)
            FileHandle.standardOutput.write(Data([0x0A]))
        } catch {
            let message = "FluidAudio Pyannote diarization failed: \(error.localizedDescription)\n"
            FileHandle.standardError.write(Data(message.utf8))
            exit(1)
        }
    }
}
