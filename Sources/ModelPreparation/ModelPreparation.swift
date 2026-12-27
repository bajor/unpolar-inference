import BasalRuntime
import DecisionContract
import Foundation
import ModelAdmission

/// Errors thrown by `ModelPreparation.prepare(...)` when verification, self-check, or stamp write fails.
public enum ModelPreparationError: Error, Equatable, Sendable, CustomStringConvertible {
    case profileMismatch(specProfile: ModelProfileKind, runtimeProfile: ModelProfileKind)
    case invalidReleaseDirectory(String)
    case admissionRefused([ArtifactRefusalReason])
    case selfCheckOptionCodeFailed(code: String, detail: String)
    case selfCheckFailed(detail: String)
    case stampValidationFailed(PreparationStampValidationError)
    case stampWriteFailed(PreparationStampStoreError)

    public var description: String {
        switch self {
        case .profileMismatch(let specProfile, let runtimeProfile):
            return "ModelPreparation: spec profile '\(specProfile.rawValue)' "
                + "does not match runtimeSettings profile '\(runtimeProfile.rawValue)'"
        case .invalidReleaseDirectory(let detail):
            return "ModelPreparation: \(detail)"
        case .admissionRefused(let reasons):
            let joined = reasons.map(\.description).joined(separator: "; ")
            return "ModelPreparation: admission refused: \(joined)"
        case .selfCheckOptionCodeFailed(let code, let detail):
            return "ModelPreparation: self-check option code '\(code)' failed: \(detail)"
        case .selfCheckFailed(let detail):
            return "ModelPreparation: self-check failed: \(detail)"
        case .stampValidationFailed(let err):
            return err.description
        case .stampWriteFailed(let err):
            return err.description
        }
    }
}

/// Successful output of `ModelPreparation.prepare(...)`.
public struct ModelPreparationResult: Equatable, Sendable {
    public let admitted: AdmittedArtifact
    public let stamp: PreparationStamp
    public let selfCheck: PreparationSelfCheckOutcome
    public let stampURL: URL
}

/// Verifies digests, runs the self-check, and atomically writes the 5-field `PreparationStamp` (`070`).
///
/// Maps bundled defaults directly read-only from `releaseDirectory` without duplicating weights
/// into `stampDirectory` (`ADR-0064` decision 11). The extension handler never calls `prepare(...)`;
/// it calls `checkPreparedStamp(in:against:)` or pure `PreparationStamp.evaluate(_:against:)`.
public enum ModelPreparation: Sendable {
    /// Verifies artifact digests and contract admission, executes the self-check (load, 255
    /// option-code validation, one synthetic fixture decision), and writes the 5-field
    /// `PreparationStamp` atomically into `stampDirectory` strictly after self-check succeeds.
    public static func prepare(
        releaseDirectory: URL,
        manifest: ReleaseArtifactManifest,
        spec: ProfileContractSpec,
        runtimeSettings: RuntimeSettings,
        stampDirectory: URL,
        stampFileName: String = PreparationStampStore.defaultFileName,
        selfCheckRunner: any PreparationSelfCheckRunner = LiveBasalSelfCheckRunner(),
        deadline: MonotonicDeadline? = nil
    ) throws(ModelPreparationError) -> ModelPreparationResult {
        guard spec.profile == runtimeSettings.profile else {
            throw .profileMismatch(
                specProfile: spec.profile,
                runtimeProfile: runtimeSettings.profile
            )
        }
        let (admitted, profileManifest) = try admitRelease(
            releaseDirectory: releaseDirectory,
            manifest: manifest,
            spec: spec
        )
        let selfCheck = try selfCheckRunner.runSelfCheck(
            releaseDirectory: releaseDirectory,
            profile: profileManifest,
            blobs: manifest.blobs,
            settings: runtimeSettings,
            deadline: deadline
        )
        let stamp = try buildStamp(admitted: admitted, runtimeSettings: runtimeSettings)
        let stampURL = try persistStamp(stamp, directory: stampDirectory, fileName: stampFileName)
        return ModelPreparationResult(
            admitted: admitted,
            stamp: stamp,
            selfCheck: selfCheck,
            stampURL: stampURL
        )
    }

    /// Reads the tiny stamp from `stampDirectory` lock-free and compares it against `expected`
    /// without reading any model bytes (`MODEL-03`, `A1`).
    public static func checkPreparedStamp(
        in stampDirectory: URL,
        fileName: String = PreparationStampStore.defaultFileName,
        against expected: PreparationConstants
    ) throws(PreparationStampStoreError) -> PreparationReadiness {
        try PreparationStampStore().readAndEvaluate(
            in: stampDirectory,
            fileName: fileName,
            against: expected
        )
    }

    private static func admitRelease(
        releaseDirectory: URL,
        manifest: ReleaseArtifactManifest,
        spec: ProfileContractSpec
    ) throws(ModelPreparationError) -> (AdmittedArtifact, ProfileArtifactManifest) {
        let inspection = try ReleaseArtifactInspector.inspect(
            releaseDirectory: releaseDirectory,
            manifest: manifest,
            targetProfile: spec.profile
        )
        let admitted: AdmittedArtifact
        switch ArtifactValidation.validate(inspection, against: spec) {
        case .admitted(let artifact):
            admitted = artifact
        case .refused(let reasons):
            throw .admissionRefused(reasons)
        }
        guard
            let profileManifest = manifest.profiles.first(where: {
                $0.profile == spec.profile.rawValue
            })
        else {
            throw .admissionRefused([.wrongProfile(expected: spec.profile, actual: "missing")])
        }
        return (admitted, profileManifest)
    }

    private static func buildStamp(
        admitted: AdmittedArtifact,
        runtimeSettings: RuntimeSettings
    ) throws(ModelPreparationError) -> PreparationStamp {
        do {
            return try PreparationConstants(
                admitted: admitted,
                runtimeSettings: runtimeSettings
            ).expectedStamp
        } catch {
            throw .stampValidationFailed(error)
        }
    }

    private static func persistStamp(
        _ stamp: PreparationStamp,
        directory: URL,
        fileName: String
    ) throws(ModelPreparationError) -> URL {
        do {
            return try PreparationStampStore().writeAtomically(
                stamp,
                to: directory,
                fileName: fileName
            )
        } catch {
            throw .stampWriteFailed(error)
        }
    }
}
