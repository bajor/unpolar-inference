import BasalRuntime
import DecisionContract
import ModelAdmission

/// Effectful preparation target providing digest-bound tokenizer loading (`068`) and atomic
/// artifact preparation / `PreparationStamp` verification (`070`).
public enum ModelPreparationModule: Sendable {
    public static let moduleName = "ModelPreparation"
    public static let dependencies = [
        DecisionContractModule.moduleName,
        ModelAdmissionModule.moduleName,
        BasalRuntimeModule.moduleName,
    ]
}
