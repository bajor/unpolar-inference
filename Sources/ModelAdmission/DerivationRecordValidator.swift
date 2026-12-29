import DecisionContract

/// Pure validation errors for a derived `pico-t` record (`MODEL-04`, `MODEL-05`, `071`).
public enum DerivationValidationError: Equatable, Hashable, Sendable, CustomStringConvertible {
    case forbiddenTrainingField(key: String)
    case corpusDivergenceLabeledWithinTolerance(detail: String)
    case invalidField(field: String, detail: String)
    case recipeDigestMismatch(expected: SHA256Digest, actual: SHA256Digest)
    case unregisteredParentBase(digest: SHA256Digest)
    case mismatchedArchitecture(parent: String, derived: String)
    case artifactExceedsCap(bytes: UInt64, capBytes: UInt64)
    case keptTokensExceedTarget(kept: Int, target: Int)
    case missingProtectedTokens(detail: String)
    case exactPiecesOutOfTolerance(diff: String, tolerance: String)

    public var description: String {
        switch self {
        case .forbiddenTrainingField(let key):
            return
                "MODEL-04: forbidden training/dataset field '\(key)' in derivation input or record"
        case .corpusDivergenceLabeledWithinTolerance(let detail):
            return
                "MODEL-05 (B4): corpus divergence must never be labeled within tolerance (\(detail))"
        case .invalidField(let field, let detail):
            return "MODEL-04: invalid derivation field '\(field)': \(detail)"
        case .recipeDigestMismatch(let expected, let actual):
            return "MODEL-04: recipe_sha256 mismatch (expected \(expected), got \(actual))"
        case .unregisteredParentBase(let digest):
            return "MODEL-04: parent_base_sha256 '\(digest)' is absent from basal-register.json"
        case .mismatchedArchitecture(let parent, let derived):
            return "MODEL-04: derived architecture '\(derived)' != parent '\(parent)'"
        case .artifactExceedsCap(let bytes, let capBytes):
            return "MODEL-01: derived artifact \(bytes) B exceeds iOS cap \(capBytes) B"
        case .keptTokensExceedTarget(let kept, let target):
            return "MODEL-04 (B2): kept_tokens \(kept) exceeds target_tokens \(target)"
        case .missingProtectedTokens(let detail):
            return "MODEL-04 (B2): \(detail)"
        case .exactPiecesOutOfTolerance(let diff, let tolerance):
            return "MODEL-05 (B3): exact-pieces diff \(diff) exceeds tolerance \(tolerance)"
        }
    }
}

/// Pure validator for `DerivationRecord` and raw JSON key/status surfaces (`PURE-01`, `071`).
public enum DerivationRecordValidator: Sendable {
    public static let expectedByteTokens = 256
    public static let expectedOptionCodes = 255
    public static let maxExactPiecesDiff = 0.01

    public static let forbiddenTrainingKeys: Set<String> = [
        "dataset",
        "dataset_path",
        "dataset_sha256",
        "training_dataset",
        "training_dataset_path",
        "training_dataset_sha256",
        "training_data",
        "gold_answer",
        "gold_answers",
        "gold_labels",
        "labels",
        "labels_path",
    ]

    public static let forbiddenToleranceKeys: Set<String> = [
        "corpus_divergence_within_tolerance",
        "corpus_divergence_passed",
        "corpus_divergence_pass",
        "within_tolerance",
    ]

    public static let forbiddenToleranceStatusValues: Set<String> = [
        "within_tolerance",
        "within-tolerance",
        "within tolerance",
        "pass",
        "passed",
        "ok",
        "accepted",
        "tolerated",
    ]

    /// Rejects any forbidden dataset/gold-answer keys or tolerance labels in raw JSON objects.
    public static func validateRawKeyNames(
        _ keys: [String],
        corpusDivergenceStatusRaw: String? = nil
    ) -> [DerivationValidationError] {
        var errors: [DerivationValidationError] = []
        for key in keys.sorted() {
            let lowered = key.lowercased()
            if forbiddenTrainingKeys.contains(lowered) {
                errors.append(.forbiddenTrainingField(key: key))
            }
            if forbiddenToleranceKeys.contains(lowered) {
                errors.append(
                    .corpusDivergenceLabeledWithinTolerance(detail: "forbidden key '\(key)'"))
            }
        }
        if let statusRaw = corpusDivergenceStatusRaw {
            let normalized = statusRaw.lowercased()
            let expected = CorpusDivergenceReportStatus.reportedForOwnerDecision.rawValue
            if forbiddenToleranceStatusValues.contains(normalized) || statusRaw != expected {
                errors.append(
                    .corpusDivergenceLabeledWithinTolerance(
                        detail: "corpus_divergence_status='\(statusRaw)' (expected '\(expected)')"
                    )
                )
            }
        }
        return errors
    }

    /// Validates a typed `DerivationRecord` against section 8.10, `MODEL-01`, `MODEL-04`, and `MODEL-05`.
    public static func validate(
        _ record: DerivationRecord,
        basalRegister: BasalBaseRegister? = nil,
        artifactCapBytes: UInt64 = ProfileMemoryBudget.defaultR1(for: .iosDecision)
            .modelArtifactCapBytes
    ) -> [DerivationValidationError] {
        var errors: [DerivationValidationError] = []
        validateHeaderAndLineage(record, basalRegister: basalRegister, into: &errors)
        validateTokenAndSizeBounds(record, artifactCapBytes: artifactCapBytes, into: &errors)
        if let model05 = record.model05 {
            validateModel05(model05, into: &errors)
        }
        return errors
    }

    private static func validateHeaderAndLineage(
        _ record: DerivationRecord,
        basalRegister: BasalBaseRegister?,
        into errors: inout [DerivationValidationError]
    ) {
        if record.schema != 1 {
            errors.append(
                .invalidField(field: "schema", detail: "expected 1, got \(record.schema)"))
        }
        if record.kind != "derivation-record" {
            errors.append(.invalidField(field: "kind", detail: "expected 'derivation-record'"))
        }
        if record.derivation != .trim {
            errors.append(.invalidField(field: "derivation", detail: "R1 071 expects 'trim'"))
        }
        let archMismatch =
            record.parentArchitecture.isEmpty
            || record.parentArchitecture != record.derivedArchitecture
        if archMismatch {
            errors.append(
                .mismatchedArchitecture(
                    parent: record.parentArchitecture,
                    derived: record.derivedArchitecture
                )
            )
        }
        let expectedRecipeSHA = record.recipe.recipeSHA256()
        if record.recipeSHA256 != expectedRecipeSHA {
            errors.append(
                .recipeDigestMismatch(expected: expectedRecipeSHA, actual: record.recipeSHA256))
        }
        if let basalRegister, basalRegister.entry(for: record.parentBaseSHA256) == nil {
            errors.append(.unregisteredParentBase(digest: record.parentBaseSHA256))
        }
    }

    private static func validateTokenAndSizeBounds(
        _ record: DerivationRecord,
        artifactCapBytes: UInt64,
        into errors: inout [DerivationValidationError]
    ) {
        let target = record.recipe.enPlQuotaParams.targetTokens
        if target <= 0 || record.keptTokens <= 0 {
            errors.append(.invalidField(field: "kept_tokens", detail: "must be positive"))
        } else if record.keptTokens > target {
            errors.append(.keptTokensExceedTarget(kept: record.keptTokens, target: target))
        }
        if record.keptTokens > record.sourceTokens || record.keptMerges > record.sourceMerges {
            errors.append(
                .invalidField(field: "kept_tokens", detail: "cannot exceed source vocab or merges")
            )
        }
        if record.byteTokensKept != expectedByteTokens {
            errors.append(
                .missingProtectedTokens(
                    detail:
                        "expected \(expectedByteTokens) byte tokens, got \(record.byteTokensKept)"
                )
            )
        }
        if record.optionCodesKept != expectedOptionCodes {
            errors.append(
                .missingProtectedTokens(
                    detail:
                        "expected \(expectedOptionCodes) option codes, got \(record.optionCodesKept)"
                )
            )
        }
        if record.artifactBytes == 0 || record.artifactBytes > artifactCapBytes {
            errors.append(
                .artifactExceedsCap(bytes: record.artifactBytes, capBytes: artifactCapBytes))
        }
    }

    private static func validateModel05(
        _ model05: DerivationModel05Report,
        into errors: inout [DerivationValidationError]
    ) {
        let diffVal = Double(model05.exactPiecesMaxAbsDiff)
        let tolVal = Double(model05.exactPiecesTolerance)
        guard let diff = diffVal, let tol = tolVal, diff.isFinite, tol.isFinite else {
            errors.append(
                .invalidField(
                    field: "model_05.exact_pieces_max_abs_diff",
                    detail: "non-numeric or non-finite value"
                )
            )
            return
        }
        if !model05.exactPiecesPassed || diff > tol || diff > maxExactPiecesDiff {
            errors.append(
                .exactPiecesOutOfTolerance(
                    diff: model05.exactPiecesMaxAbsDiff,
                    tolerance: model05.exactPiecesTolerance
                )
            )
        }
        if Double(model05.corpusDivergenceMaxAbsDiff)?.isFinite != true {
            errors.append(
                .invalidField(
                    field: "model_05.corpus_divergence_max_abs_diff",
                    detail: "must be finite numeric string"
                )
            )
        }
    }
}
