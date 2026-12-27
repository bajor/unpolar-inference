/// Validation errors thrown when constructing a `PreparationStamp` or `PreparationConstants`.
public enum PreparationStampValidationError: Error, Equatable, Hashable, Sendable {
    case invalidArtifactValidationVersion(Int)
    case invalidNUbatch(Int)
}

extension PreparationStampValidationError: CustomStringConvertible {
    public var description: String {
        switch self {
        case .invalidArtifactValidationVersion(let version):
            return "MODEL-03: artifactValidationVersion must be > 0 (got \(version))"
        case .invalidNUbatch(let value):
            return "MODEL-03: nUbatch must be > 0 (got \(value))"
        }
    }
}

/// Identifies one of the five bound fields in `PreparationStamp` (`MODEL-03`, `ADR-0064`).
public enum PreparationStampField: String, Equatable, Hashable, CaseIterable, Sendable {
    case artifactDigest = "artifact_digest"
    case artifactValidationVersion = "artifact_validation_version"
    case runtimeBinaryDigest = "runtime_binary_digest"
    case tokenizerDigest = "tokenizer_digest"
    case nUbatch = "n_ubatch"
}

/// Pure reason why an artifact cannot be mapped without running `ModelPreparation` (`MODEL-03`).
public enum NeedsPreparationReason: Equatable, Hashable, Sendable {
    case missingStamp
    case corruptedStamp(String)
    case mismatchedFields([PreparationStampField])
}

/// Pure result of comparing a persisted `PreparationStamp` against compiled engine constants.
public enum PreparationReadiness: Equatable, Hashable, Sendable {
    case usable(PreparationStamp)
    case needsPreparation(NeedsPreparationReason)

    public var isUsable: Bool {
        if case .usable = self {
            return true
        }
        return false
    }

    public var isNeedsPreparation: Bool {
        if case .needsPreparation = self {
            return true
        }
        return false
    }
}

/// Compiled constants supplied by the caller to verify a persisted `PreparationStamp` (`MODEL-03`).
///
/// Intentionally omits OS build and app build number so routine OS patches and selector updates do
/// not silently pause filtering (`ADR-0064` decision 11).
public struct PreparationConstants: Equatable, Hashable, Sendable {
    public let artifactDigest: SHA256Digest
    public let artifactValidationVersion: Int
    public let runtimeBinaryDigest: SHA256Digest
    public let tokenizerDigest: SHA256Digest
    public let nUbatch: Int

    public init(
        artifactDigest: SHA256Digest,
        artifactValidationVersion: Int,
        runtimeBinaryDigest: SHA256Digest,
        tokenizerDigest: SHA256Digest,
        nUbatch: Int
    ) throws(PreparationStampValidationError) {
        guard artifactValidationVersion > 0 else {
            throw .invalidArtifactValidationVersion(artifactValidationVersion)
        }
        guard nUbatch > 0 else {
            throw .invalidNUbatch(nUbatch)
        }
        self.artifactDigest = artifactDigest
        self.artifactValidationVersion = artifactValidationVersion
        self.runtimeBinaryDigest = runtimeBinaryDigest
        self.tokenizerDigest = tokenizerDigest
        self.nUbatch = nUbatch
    }

    public var expectedStamp: PreparationStamp {
        do {
            return try PreparationStamp(
                artifactDigest: artifactDigest,
                artifactValidationVersion: artifactValidationVersion,
                runtimeBinaryDigest: runtimeBinaryDigest,
                tokenizerDigest: tokenizerDigest,
                nUbatch: nUbatch
            )
        } catch {
            preconditionFailure("PreparationConstants invariant violated: \(error)")
        }
    }
}

/// Tiny 5-field stamp written atomically after `ModelPreparation` self-check succeeds (`070`).
///
/// Intentionally omits OS build and app build number (`ADR-0064` decision 11) and does not conform
/// to `CustomStringConvertible` (`PRIV-03`).
public struct PreparationStamp: Equatable, Hashable, Sendable {
    public let artifactDigest: SHA256Digest
    public let artifactValidationVersion: Int
    public let runtimeBinaryDigest: SHA256Digest
    public let tokenizerDigest: SHA256Digest
    public let nUbatch: Int

    public init(
        artifactDigest: SHA256Digest,
        artifactValidationVersion: Int,
        runtimeBinaryDigest: SHA256Digest,
        tokenizerDigest: SHA256Digest,
        nUbatch: Int
    ) throws(PreparationStampValidationError) {
        guard artifactValidationVersion > 0 else {
            throw .invalidArtifactValidationVersion(artifactValidationVersion)
        }
        guard nUbatch > 0 else {
            throw .invalidNUbatch(nUbatch)
        }
        self.artifactDigest = artifactDigest
        self.artifactValidationVersion = artifactValidationVersion
        self.runtimeBinaryDigest = runtimeBinaryDigest
        self.tokenizerDigest = tokenizerDigest
        self.nUbatch = nUbatch
    }
}

extension PreparationStamp {
    /// Deterministic RFC 8785 JSON object for atomic App Group persistence.
    public func canonicalJSON() -> CanonicalJSONValue {
        .object([
            PreparationStampField.artifactDigest.rawValue: .string(artifactDigest.rawValue),
            PreparationStampField.artifactValidationVersion.rawValue: .int(
                Int64(artifactValidationVersion)
            ),
            PreparationStampField.nUbatch.rawValue: .int(Int64(nUbatch)),
            PreparationStampField.runtimeBinaryDigest.rawValue: .string(
                runtimeBinaryDigest.rawValue
            ),
            PreparationStampField.tokenizerDigest.rawValue: .string(tokenizerDigest.rawValue),
        ])
    }

    /// Pure comparison against compiled constants requiring zero model bytes (`MODEL-03`, `A1`).
    public static func evaluate(
        _ stamp: PreparationStamp?,
        against expected: PreparationConstants
    ) -> PreparationReadiness {
        guard let stamp else {
            return .needsPreparation(.missingStamp)
        }
        var mismatches: [PreparationStampField] = []
        if stamp.artifactDigest != expected.artifactDigest {
            mismatches.append(.artifactDigest)
        }
        if stamp.artifactValidationVersion != expected.artifactValidationVersion {
            mismatches.append(.artifactValidationVersion)
        }
        if stamp.runtimeBinaryDigest != expected.runtimeBinaryDigest {
            mismatches.append(.runtimeBinaryDigest)
        }
        if stamp.tokenizerDigest != expected.tokenizerDigest {
            mismatches.append(.tokenizerDigest)
        }
        if stamp.nUbatch != expected.nUbatch {
            mismatches.append(.nUbatch)
        }
        if !mismatches.isEmpty {
            return .needsPreparation(.mismatchedFields(mismatches))
        }
        return .usable(stamp)
    }

    /// Instance convenience for `PreparationStamp.evaluate(self, against: expected)`.
    public func evaluate(against expected: PreparationConstants) -> PreparationReadiness {
        Self.evaluate(self, against: expected)
    }
}
