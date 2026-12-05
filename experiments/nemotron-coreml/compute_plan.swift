import CoreML
import Foundation

@main struct ComputePlanProbe {
    static func main() async throws {
        guard CommandLine.arguments.count == 2 else {
            fputs("usage: compute-plan compiled-model.mlmodelc\n", stderr)
            exit(2)
        }
        let url = URL(fileURLWithPath: CommandLine.arguments[1])
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuAndNeuralEngine
        let plan = try await MLComputePlan.load(contentsOf: url, configuration: configuration)
        guard case let .program(program) = plan.modelStructure,
              let function = program.functions["main"] else {
            throw NSError(domain: "NemotronComputePlan", code: 1)
        }
        var counts: [String: Int] = [:]
        var weights: [String: Double] = [:]
        for operation in function.block.operations {
            let usage = plan.deviceUsage(for: operation)
            let device: String
            if let preferred = usage?.preferred {
                let name = String(reflecting: preferred)
                if name.contains("MLNeuralEngineComputeDevice") { device = "NeuralEngine" }
                else if name.contains("MLGPUComputeDevice") { device = "GPU" }
                else if name.contains("MLCPUComputeDevice") { device = "CPU" }
                else { device = name }
            } else {
                device = "unknown"
            }
            counts[device, default: 0] += 1
            weights[device, default: 0] += plan.estimatedCost(of: operation)?.weight ?? 0
        }
        for device in counts.keys.sorted() {
            print("preferred=\(device) ops=\(counts[device]!) cost_weight=\(weights[device]!)")
        }
        print("These are MLComputePlan placement estimates, not measured hardware activity.")
    }
}
