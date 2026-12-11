import DecisionContract
import Foundation

/// Effectful runtime target skeleton for BasalRuntime (engine arrives in tasks 067 and 069).
public enum BasalRuntimeModule: Sendable {
    public static let moduleName = "BasalRuntime"
    public static let contractModuleName = DecisionContractModule.moduleName

    /// URL of DecisionKit's bundled Required Reason API privacy manifest.
    public static var privacyManifestURL: URL? {
        Bundle.module.url(forResource: "PrivacyInfo", withExtension: "xcprivacy")
    }
}
