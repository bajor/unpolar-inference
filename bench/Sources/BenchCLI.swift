import BasalRuntime
import DecisionContract
import ModelPreparation

@main
struct BenchCLI {
    static func main() {
        let modules = [
            DecisionContractModule.moduleName,
            BasalRuntimeModule.moduleName,
            ModelPreparationModule.moduleName,
        ]
        print("bench (DecisionKit harness skeleton): \(modules.joined(separator: ", "))")
    }
}
