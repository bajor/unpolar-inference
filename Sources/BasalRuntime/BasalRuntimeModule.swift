import DecisionContract
import Foundation

/// Effectful runtime module wrapping the pinned `LlamaRuntime` XCFramework (`llama.cpp b12110`).
public enum BasalRuntimeModule: Sendable {
    public static let moduleName = "BasalRuntime"
    public static let contractModuleName = DecisionContractModule.moduleName

    /// Active compiled slice identifier for the current platform.
    public static var activeSlice: RuntimeSlice {
        #if os(macOS)
            return .macosArm64
        #elseif targetEnvironment(simulator)
            return .iosArm64Simulator
        #else
            return .iosArm64
        #endif
    }

    /// Active execution profile for the current platform.
    public static var activeProfile: ModelProfileKind {
        activeSlice.profile
    }

    /// URL of DecisionKit's bundled Required Reason API privacy manifest.
    public static var privacyManifestURL: URL? {
        Bundle.module.url(forResource: "PrivacyInfo", withExtension: "xcprivacy")
    }

    /// Report and validate the registered `ggml` backends at start-up (`PERF-08`).
    public static func inspectStartupBackends() throws(RuntimeLoadError) -> RuntimeStartupReport {
        try RuntimeLoader().inspectStartupBackends(for: activeProfile, slice: activeSlice)
    }
}
