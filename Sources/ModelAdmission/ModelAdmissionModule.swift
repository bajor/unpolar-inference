import DecisionContract

/// Pure admission module hosting `ArtifactValidation` without runtime or weight dependencies.
public enum ModelAdmissionModule: Sendable {
    public static let moduleName = "ModelAdmission"
    public static let contractModuleName = DecisionContractModule.moduleName
}
