import BasalRuntime
import DecisionContract
import DecisionsCheckSupport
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
    /// Verifies artifact digests and contract admission, executes the live self-check (load, 255
    /// option-code validation, one synthetic fixture decision), and writes the 5-field
    /// `PreparationStamp` atomically into `stampDirectory` strictly after self-check succeeds.
    ///
    /// Invalidates any pre-existing stamp at `stampDirectory/stampFileName` before admission so a
    /// failed re-preparation never leaves a stale valid stamp behind. Pass explicit bundle
    /// metadata exclusions (e.g. `["Info.plist", "_CodeSignature"]`) via `ignoredRelativePaths`
    /// only when reading directly from a signed `.framework` bundle.
    ///
    /// Accepted constraint: `ArtifactMetadataReader.scanReleaseFiles` hashes the model file before
    /// `BasalModelDirectory.loadBound` mmaps it; inside a signed bundle the read-only weights are
    /// immutable, while `loadBound` re-hashes the tokenizer from a single file descriptor.
    public static func prepare(
        releaseDirectory: URL,
        manifest: ReleaseArtifactManifest,
        spec: ProfileContractSpec,
        runtimeSettings: RuntimeSettings,
        stampDirectory: URL,
        stampFileName: String = PreparationStampStore.defaultFileName,
        ignoredRelativePaths: Set<String> = [],
        deadline: MonotonicDeadline? = nil
    ) throws(ModelPreparationError) -> ModelPreparationResult {
        try prepare(
            releaseDirectory: releaseDirectory,
            manifest: manifest,
            spec: spec,
            runtimeSettings: runtimeSettings,
            stampDirectory: stampDirectory,
            stampFileName: stampFileName,
            ignoredRelativePaths: ignoredRelativePaths,
            selfCheckRunner: LiveBasalSelfCheckRunner(),
            deadline: deadline
        )
    }

    package static func prepare(
        releaseDirectory: URL,
        manifest: ReleaseArtifactManifest,
        spec: ProfileContractSpec,
        runtimeSettings: RuntimeSettings,
        stampDirectory: URL,
        stampFileName: String = PreparationStampStore.defaultFileName,
        ignoredRelativePaths: Set<String> = [],
        selfCheckRunner: any PreparationSelfCheckRunner = LiveBasalSelfCheckRunner(),
        deadline: MonotonicDeadline? = nil
    ) throws(ModelPreparationError) -> ModelPreparationResult {
        guard spec.profile == runtimeSettings.profile else {
            throw .profileMismatch(
                specProfile: spec.profile,
                runtimeProfile: runtimeSettings.profile
            )
        }
        try invalidateExistingStamp(in: stampDirectory, fileName: stampFileName)
        let (admitted, profileManifest) = try admitRelease(
            releaseDirectory: releaseDirectory,
            manifest: manifest,
            spec: spec,
            ignoredRelativePaths: ignoredRelativePaths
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

    private static func invalidateExistingStamp(
        in stampDirectory: URL,
        fileName: String
    ) throws(ModelPreparationError) {
        do {
            try PreparationStampStore().removeStampIfPresent(
                in: stampDirectory,
                fileName: fileName
            )
        } catch {
            throw .stampWriteFailed(error)
        }
    }

    private static func admitRelease(
        releaseDirectory: URL,
        manifest: ReleaseArtifactManifest,
        spec: ProfileContractSpec,
        ignoredRelativePaths: Set<String>
    ) throws(ModelPreparationError) -> (AdmittedArtifact, ProfileArtifactManifest) {
        let inspection = try inspectReleaseDirectory(
            releaseDirectory: releaseDirectory,
            manifest: manifest,
            targetProfile: spec.profile,
            ignoredRelativePaths: ignoredRelativePaths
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

    private static func inspectReleaseDirectory(
        releaseDirectory: URL,
        manifest: ReleaseArtifactManifest,
        targetProfile: ModelProfileKind,
        ignoredRelativePaths: Set<String>
    ) throws(ModelPreparationError) -> ArtifactInspectionInput {
        let resolvedRoot = releaseDirectory.resolvingSymlinksInPath().standardizedFileURL
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolvedRoot.path, isDirectory: &isDir),
            isDir.boolValue
        else {
            throw .invalidReleaseDirectory("release directory does not exist or is not a directory")
        }
        let scanResult: (digests: [String: BlobDigestSnapshot], refused: [ArtifactRefusalReason])
        do {
            scanResult = try ArtifactMetadataReader.scanReleaseFiles(
                in: resolvedRoot,
                manifestFilename: "release.json",
                ignoredRelativePaths: ignoredRelativePaths
            )
        } catch {
            throw .invalidReleaseDirectory("failed scanning release directory")
        }
        if !scanResult.refused.isEmpty {
            throw .admissionRefused(scanResult.refused)
        }
        let descriptor = buildBasalDescriptor(
            resolvedRoot: resolvedRoot,
            manifest: manifest,
            targetProfile: targetProfile,
            digests: scanResult.digests
        )
        return ArtifactInspectionInput(
            manifest: manifest,
            targetProfile: targetProfile,
            fileDigests: scanResult.digests,
            basalMetadata: descriptor
        )
    }

    private static func buildBasalDescriptor(
        resolvedRoot: URL,
        manifest: ReleaseArtifactManifest,
        targetProfile: ModelProfileKind,
        digests: [String: BlobDigestSnapshot]
    ) -> BasalDirectoryDescriptor {
        guard
            let targetManifest = manifest.profiles.first(where: {
                $0.profile == targetProfile.rawValue
            })
        else {
            return BasalDirectoryDescriptor(
                promptFormat: nil,
                readoutKind: nil,
                readoutCodeCount: nil,
                readoutPrefill: nil,
                calibrationPromptFormat: nil,
                calibrationTemperaturePerPrim: [:],
                optionCodeTokenCounts: [:],
                optionCodeTokenIDs: [:]
            )
        }
        return ArtifactMetadataReader.readBasalDescriptor(
            releaseDir: resolvedRoot,
            profile: targetManifest,
            optionCodeReader: { root, prof in
                readOptionCodesZeroDOM(
                    releaseDir: root,
                    profile: prof,
                    observedDigest: digests[prof.tokenizerPath]
                )
            }
        )
    }

    private static func readOptionCodesZeroDOM(
        releaseDir: URL,
        profile: ProfileArtifactManifest,
        observedDigest: BlobDigestSnapshot?
    ) -> (counts: [String: Int], tokenIDs: [String: Int]) {
        guard
            let tokURL = ArtifactMetadataReader.safeFileURL(
                releaseDir: releaseDir,
                relPath: profile.tokenizerPath
            ),
            let observed = observedDigest,
            let tokenizer = try? Qwen35BPETokenizer.load(
                fromTokenizerJSON: tokURL,
                pathLabel: profile.tokenizerPath,
                expectedSHA256: observed.sha256,
                expectedBytes: observed.bytes
            )
        else {
            return ([:], [:])
        }
        var counts: [String: Int] = [:]
        var tokenIDs: [String: Int] = [:]
        for code in BasalDirectoryDescriptor.minimumRequiredOptionCodes {
            if let tokens = try? tokenizer.tokenize(code) {
                counts[code] = tokens.count
                if let first = tokens.first { tokenIDs[code] = Int(first) }
            }
        }
        return (counts, tokenIDs)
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
