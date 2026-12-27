import DecisionContract

/// Distinct typed refusal reasons produced by `ArtifactValidation` (`MODEL-01/03/04`, `DEC-02`, `PERF-08`).
public enum ArtifactRefusalReason: Equatable, Hashable, Sendable {
    case artifactBytesOverCap(profile: ModelProfileKind, actualBytes: UInt64, capBytes: UInt64)
    case wrongProfile(expected: ModelProfileKind, actual: String)
    case duplicateProfile(profile: ModelProfileKind)
    case tokenizerDigestMismatch(
        path: String,
        expectedSHA256: SHA256Digest,
        expectedBytes: UInt64,
        actualSHA256: SHA256Digest,
        actualBytes: UInt64
    )
    case missingOrContradictingContractField(field: String, detail: String)
    case optionCodeNotSingleToken(code: String, detail: String)
    case invalidCalibrationFormat(detail: String)
    case categoryHeadForbidden(name: String)
    case bakedQuestionListForbidden(count: Int)
    case ownPromptTextForbidden
    case unsupportedRuntime(runtime: String)
    case runtimeEnvelopeMismatch(expected: SHA256Digest, actual: SHA256Digest)
    case unregisteredBasalBase(digest: SHA256Digest)
    case invalidDerivationForProfile(profile: ModelProfileKind, derivation: ModelDerivationKind)
    case missingDerivationLineage(field: String)
    case trainingDatasetForbiddenOnDerivedOrIOS(
        profile: ModelProfileKind,
        derivation: ModelDerivationKind
    )
    case mismatchedParentArchitecture(expected: String, actual: String)

    /// Binary-MiB view of the over-cap artifact size when this refusal is `.artifactBytesOverCap`.
    public var overCapMiB: (actual: MiB, cap: MiB)? {
        guard case .artifactBytesOverCap(_, let actualBytes, let capBytes) = self else {
            return nil
        }
        return (MiB(bytes: actualBytes), MiB(bytes: capBytes))
    }
}

extension ArtifactRefusalReason: CustomStringConvertible {
    public var description: String {
        switch self {
        case .artifactBytesOverCap(let profile, let actualBytes, let capBytes):
            return "artifactBytesOverCap(profile: \(profile.rawValue), "
                + "actualBytes: \(actualBytes), capBytes: \(capBytes))"
        case .wrongProfile(let expected, let actual):
            return "wrongProfile(expected: \(expected.rawValue), actual: \(actual))"
        case .duplicateProfile(let profile):
            return "duplicateProfile(profile: \(profile.rawValue))"
        case .tokenizerDigestMismatch(
            let path,
            let expectedSHA256,
            let expectedBytes,
            let actualSHA256,
            let actualBytes
        ):
            return "tokenizerDigestMismatch(path: \(path), "
                + "expectedSHA256: \(expectedSHA256), expectedBytes: \(expectedBytes), "
                + "actualSHA256: \(actualSHA256), actualBytes: \(actualBytes))"
        case .missingOrContradictingContractField(let field, let detail):
            return "missingOrContradictingContractField(field: \(field), detail: \(detail))"
        case .optionCodeNotSingleToken(let code, let detail):
            return "optionCodeNotSingleToken(code: \(code), detail: \(detail))"
        case .invalidCalibrationFormat(let detail):
            return "invalidCalibrationFormat(detail: \(detail))"
        case .categoryHeadForbidden(let name):
            return "categoryHeadForbidden(name: \(name))"
        case .bakedQuestionListForbidden(let count):
            return "bakedQuestionListForbidden(count: \(count))"
        case .ownPromptTextForbidden:
            return "ownPromptTextForbidden"
        case .unsupportedRuntime(let runtime):
            return "unsupportedRuntime(runtime: \(runtime))"
        case .runtimeEnvelopeMismatch(let expected, let actual):
            return "runtimeEnvelopeMismatch(expected: \(expected), actual: \(actual))"
        case .unregisteredBasalBase(let digest):
            return "unregisteredBasalBase(digest: \(digest))"
        case .invalidDerivationForProfile(let profile, let derivation):
            return "invalidDerivationForProfile(profile: \(profile.rawValue), "
                + "derivation: \(derivation.rawValue))"
        case .missingDerivationLineage(let field):
            return "missingDerivationLineage(field: \(field))"
        case .trainingDatasetForbiddenOnDerivedOrIOS(let profile, let derivation):
            return "trainingDatasetForbiddenOnDerivedOrIOS(profile: \(profile.rawValue), "
                + "derivation: \(derivation.rawValue))"
        case .mismatchedParentArchitecture(let expected, let actual):
            return "mismatchedParentArchitecture(expected: \(expected), actual: \(actual))"
        }
    }
}

/// Summary returned when `ArtifactValidation` admits a model manifest without loading weights.
public struct AdmittedArtifact: Equatable, Hashable, Sendable {
    public let releaseID: String
    public let releaseKind: ReleaseKind
    public let profile: ModelProfileKind
    public let tupleSHA256: SHA256Digest
    public let tokenizerBinding: TokenizerDigestBinding
    public let modelBytes: UInt64
    public let ledgerLoadIncrement: UInt64
    public let basalBase: BasalBaseEntry

    public init(
        releaseID: String,
        releaseKind: ReleaseKind,
        profile: ModelProfileKind,
        tupleSHA256: SHA256Digest,
        tokenizerBinding: TokenizerDigestBinding,
        modelBytes: UInt64,
        ledgerLoadIncrement: UInt64,
        basalBase: BasalBaseEntry
    ) {
        self.releaseID = releaseID
        self.releaseKind = releaseKind
        self.profile = profile
        self.tupleSHA256 = tupleSHA256
        self.tokenizerBinding = tokenizerBinding
        self.modelBytes = modelBytes
        self.ledgerLoadIncrement = ledgerLoadIncrement
        self.basalBase = basalBase
    }
}

/// Pure result of validating a model artifact manifest against the contract and basal register.
public enum ArtifactAdmissionResult: Equatable, Hashable, Sendable {
    case admitted(AdmittedArtifact)
    case refused([ArtifactRefusalReason])
}
