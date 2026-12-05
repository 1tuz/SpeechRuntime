import CoreML
import Foundation

guard CommandLine.arguments.count >= 3 else {
    fatalError("usage: swift probe_projection.swift /path/to/projection.mlmodelc /path/to/probe-directory [cpu|cpuane|all]")
}
let modelURL = URL(fileURLWithPath: CommandLine.arguments[1])
let dataDir = URL(fileURLWithPath: CommandLine.arguments[2])
let mode = CommandLine.arguments.count > 3 ? CommandLine.arguments[3] : "cpuane"
let frames = 132
let inFeatures = 1024
let outFeatures = 512

func readFloats(_ name: String) throws -> [Float] {
    let data = try Data(contentsOf: dataDir.appendingPathComponent(name))
    guard data.count % MemoryLayout<Float>.size == 0 else { fatalError("bad float file: \(name)") }
    return data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
}
let inputValues = try readFloats("probe-input.f32")
let reference = try readFloats("probe-reference.f32")
guard inputValues.count == frames * inFeatures, reference.count == frames * outFeatures else {
    fatalError("unexpected input/reference tensor size")
}

let configuration = MLModelConfiguration()
switch mode {
case "cpu": configuration.computeUnits = .cpuOnly
case "cpuane": configuration.computeUnits = .cpuAndNeuralEngine
case "all": configuration.computeUnits = .all
default: fatalError("invalid compute unit mode: \(mode)")
}
let loadStart = Date()
let model = try MLModel(contentsOf: modelURL, configuration: configuration)
let loadSeconds = Date().timeIntervalSince(loadStart)
let inputArray = try MLMultiArray(shape: [1, frames, inFeatures].map(NSNumber.init(value:)), dataType: .float32)
for frame in 0..<frames {
    for channel in 0..<inFeatures {
        inputArray[[0, frame, channel].map(NSNumber.init(value:))] = NSNumber(value: inputValues[frame * inFeatures + channel])
    }
}
let provider = try MLDictionaryFeatureProvider(dictionary: [
    "stacked_features": MLFeatureValue(multiArray: inputArray)
])
let outputName = model.modelDescription.outputDescriptionsByName.keys.sorted().first!
var elapsed: [Double] = []
var values: [Float] = []
for _ in 0..<3 {
    let start = Date()
    let result = try model.prediction(from: provider)
    elapsed.append(Date().timeIntervalSince(start))
    guard let output = result.featureValue(for: outputName)?.multiArrayValue else {
        fatalError("missing output \(outputName)")
    }
    values.removeAll(keepingCapacity: true)
    for frame in 0..<frames {
        for channel in 0..<outFeatures {
            values.append(output[[0, frame, channel].map(NSNumber.init(value:) )].floatValue)
        }
    }
}
let errors = zip(values, reference).map { abs($0 - $1) }
let mae = errors.reduce(0, +) / Float(errors.count)
let maxAbs = errors.max() ?? 0
elapsed.sort()
let outputData = values.withUnsafeBufferPointer {
    Data(bytes: $0.baseAddress!, count: $0.count * MemoryLayout<Float>.size)
}
try outputData.write(to: dataDir.appendingPathComponent("probe-output-\(mode).f32"))
print("load_seconds=\(loadSeconds)")
print("predict_seconds median=\(elapsed[elapsed.count / 2]) min=\(elapsed.first!) max=\(elapsed.last!) calls=\(elapsed.count)")
print("output=\(outputName) count=\(values.count) mae_vs_torch=\(mae) max_abs=\(maxAbs)")
