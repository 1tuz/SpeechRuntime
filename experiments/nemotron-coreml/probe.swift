import CoreML
import Foundation

guard CommandLine.arguments.count == 2 else {
    fatalError("usage: swift probe.swift /path/to/model.mlmodelc")
}
let modelURL = URL(fileURLWithPath: CommandLine.arguments[1])
let configuration = MLModelConfiguration()
configuration.computeUnits = .cpuAndNeuralEngine

let loadStart = Date()
let model = try MLModel(contentsOf: modelURL, configuration: configuration)
let loadSeconds = Date().timeIntervalSince(loadStart)
print("load_seconds=\(loadSeconds)")
for (name, description) in model.modelDescription.inputDescriptionsByName.sorted(by: { $0.key < $1.key }) {
    print("input \(name) shape=\(description.multiArrayConstraint?.shape ?? [])")
}
for (name, description) in model.modelDescription.outputDescriptionsByName.sorted(by: { $0.key < $1.key }) {
    print("output \(name) shape=\(description.multiArrayConstraint?.shape ?? [])")
}

// ComputePlan predicts preferred placement for each MIL operation. This is not a
// runtime trace and must not be reported as proof of actual ANE execution.
do {
    let plan = try await MLComputePlan.load(contentsOf: modelURL, configuration: configuration)
    if case let .program(program) = plan.modelStructure,
       let function = program.functions["main"] {
        var counts: [String: Int] = [:]
        var weighted: [String: Double] = [:]
        for operation in function.block.operations {
            let usage = plan.deviceUsage(for: operation)
            let device: String
            if let preferred = usage?.preferred {
                let reflected = String(reflecting: preferred)
                if reflected.contains("MLNeuralEngineComputeDevice") { device = "NeuralEngine" }
                else if reflected.contains("MLGPUComputeDevice") { device = "GPU" }
                else if reflected.contains("MLCPUComputeDevice") { device = "CPU" }
                else { device = reflected }
            } else {
                device = "unknown"
            }
            counts[device, default: 0] += 1
            weighted[device, default: 0] += plan.estimatedCost(of: operation)?.weight ?? 0
        }
        for device in counts.keys.sorted() {
            print("compute_plan preferred=\(device) ops=\(counts[device]!) cost_weight=\(weighted[device]!)")
        }
    }
} catch {
    print("compute_plan_error=\(error)")
}

func zeros(_ shape: [Int]) throws -> MLMultiArray {
    let array = try MLMultiArray(shape: shape.map(NSNumber.init(value:)), dataType: .float32)
    for i in 0..<array.count { array[i] = 0 }
    return array
}
let input = try MLDictionaryFeatureProvider(dictionary: [
    "attn_bias": MLFeatureValue(multiArray: zeros([1, 1, 1, 436])),
    "output_mask": MLFeatureValue(multiArray: zeros([1, 436, 1])),
    "packed": MLFeatureValue(multiArray: zeros([1, 436, 512]))
])
var elapsed: [Double] = []
var firstOutput: MLMultiArray?
for _ in 0..<10 {
    let start = Date()
    let prediction = try model.prediction(from: input)
    elapsed.append(Date().timeIntervalSince(start))
    firstOutput = prediction.featureValue(for: "speaker_preds_10ms")?.multiArrayValue
}
elapsed.sort()
print("predict_seconds median=\(elapsed[elapsed.count / 2]) min=\(elapsed.first!) max=\(elapsed.last!) calls=\(elapsed.count)")
if let output = firstOutput {
    print("speaker_preds_10ms shape=\(output.shape) first_value=\(output[0])")
}
