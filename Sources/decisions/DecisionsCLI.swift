import BasalRuntime
import DecisionContract
import ModelAdmission
import ModelPreparation

@main
struct DecisionsCLI {
    static func main() {
        let modules = [
            DecisionContractModule.moduleName,
            ModelAdmissionModule.moduleName,
            BasalRuntimeModule.moduleName,
            ModelPreparationModule.moduleName,
        ]
        print("decisions (DecisionKit skeleton): \(modules.joined(separator: ", "))")
    }
}
