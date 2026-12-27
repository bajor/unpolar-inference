import BasalRuntime
import DecisionContract
import ModelAdmission

/// Effectful preparation target providing digest-bound tokenizer loading and prompt-fit validation (`068`).
public enum ModelPreparationModule: Sendable {
    public static let moduleName = "ModelPreparation"
    public static let dependencies = [
        DecisionContractModule.moduleName,
        ModelAdmissionModule.moduleName,
        BasalRuntimeModule.moduleName,
    ]
}
