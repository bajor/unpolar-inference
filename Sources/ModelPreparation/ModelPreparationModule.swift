import BasalRuntime
import DecisionContract
import ModelAdmission

/// Effectful preparation target skeleton for app-side model preparation (populated in task 068).
public enum ModelPreparationModule: Sendable {
    public static let moduleName = "ModelPreparation"
    public static let dependencies = [
        DecisionContractModule.moduleName,
        ModelAdmissionModule.moduleName,
        BasalRuntimeModule.moduleName,
    ]
}
