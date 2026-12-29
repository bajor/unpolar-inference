/// Stage of a derived iOS model record (`071` pre-qualification vs `078` qualified).
public enum DerivationStage: String, Equatable, Hashable, Sendable {
    case preQualification = "pre-qualification"
    case qualified
}

/// Corpus divergence reporting status (`B4`, `MODEL-05`).
///
/// Corpus divergence is strictly a report for the owner's acceptance decision and can never
/// be represented as "within tolerance" in `DecisionContract` (`make invalid states unconstructable`).
public enum CorpusDivergenceReportStatus: String, Equatable, Hashable, Sendable {
    case reportedForOwnerDecision = "reported_for_owner_decision"
}

/// Deterministic EN/PL vocabulary trim quota parameters (`ADR-0053`, `ADR-0064`, section 8.10).
public struct EnPlQuotaParameters: Equatable, Hashable, Sendable {
    public static let defaultAlphabetPolicy = "en-pl-latin-strict-adr-0053"
    public static let defaultTargetTokens = 40_000
    public static let defaultQuotaSweep = [4_000, 6_000, 8_000, 10_000]

    public let targetTokens: Int
    public let polishDiacriticQuota: Int
    public let alphabetPolicy: String

    public init(
        targetTokens: Int,
        polishDiacriticQuota: Int,
        alphabetPolicy: String = EnPlQuotaParameters.defaultAlphabetPolicy
    ) {
        self.targetTokens = targetTokens
        self.polishDiacriticQuota = polishDiacriticQuota
        self.alphabetPolicy = alphabetPolicy
    }

    public func canonicalJSON() -> CanonicalJSONValue {
        .object([
            "alphabet_policy": .string(alphabetPolicy),
            "polish_diacritic_quota": .int(Int64(polishDiacriticQuota)),
            "target_tokens": .int(Int64(targetTokens)),
        ])
    }
}

/// Recipe descriptor matching `contract/allowed-derivations.json` `derivation_recipe_digest_spec`.
public struct DerivationRecipeDescriptor: Equatable, Hashable, Sendable {
    public static let currentRecipeVersion = "en-pl-balanced-merge-closed-v1"

    public let scriptSHA256: SHA256Digest
    public let recipeVersion: String
    public let enPlQuotaParams: EnPlQuotaParameters
    public let protectedTokensSHA256: SHA256Digest

    public init(
        scriptSHA256: SHA256Digest,
        recipeVersion: String = DerivationRecipeDescriptor.currentRecipeVersion,
        enPlQuotaParams: EnPlQuotaParameters,
        protectedTokensSHA256: SHA256Digest
    ) {
        self.scriptSHA256 = scriptSHA256
        self.recipeVersion = recipeVersion
        self.enPlQuotaParams = enPlQuotaParams
        self.protectedTokensSHA256 = protectedTokensSHA256
    }

    public func canonicalJSON() -> CanonicalJSONValue {
        .object([
            "en_pl_quota_params": enPlQuotaParams.canonicalJSON(),
            "protected_tokens_sha256": .string(protectedTokensSHA256.rawValue),
            "recipe_version": .string(recipeVersion),
            "script_sha256": .string(scriptSHA256.rawValue),
        ])
    }

    /// Computes RFC 8785 SHA-256 over the four recipe fields defined in `allowed-derivations.json`.
    public func recipeSHA256() -> SHA256Digest {
        canonicalJSON().canonicalSHA256()
    }
}

/// Pure input specification for corpus-free `decisions derive` (`MODEL-04`, `TYPE-01`, `A2`).
///
/// Intentionally carries no training dataset, label, or gold-answer fields so `TYPE-01` rejects
/// any attempt to pass training data into R1 derivation at compile time.
public struct DerivationInput: Equatable, Hashable, Sendable {
    public let parentModelID: String
    public let sourceGGUFPath: String
    public let referenceDirPath: String
    public let outputDirPath: String
    public let targetTokens: Int
    public let polishQuotaSweep: [Int]

    public init(
        parentModelID: String,
        sourceGGUFPath: String,
        referenceDirPath: String,
        outputDirPath: String,
        targetTokens: Int = EnPlQuotaParameters.defaultTargetTokens,
        polishQuotaSweep: [Int] = EnPlQuotaParameters.defaultQuotaSweep
    ) {
        self.parentModelID = parentModelID
        self.sourceGGUFPath = sourceGGUFPath
        self.referenceDirPath = referenceDirPath
        self.outputDirPath = outputDirPath
        self.targetTokens = targetTokens
        self.polishQuotaSweep = polishQuotaSweep
    }
}

/// Both `MODEL-05` numbers shipped with a derived `pico-t` artifact (`071` Deliver 3, `B3`, `B4`).
public struct DerivationModel05Report: Equatable, Hashable, Sendable {
    public static let defaultExactPiecesTolerance = "0.01"

    public let exactPiecesMaxAbsDiff: String
    public let exactPiecesTolerance: String
    public let exactPiecesPassed: Bool
    public let exactPiecesPromptCount: Int
    public let corpusDivergenceMaxAbsDiff: String
    public let corpusDivergenceMeanAbsDiff: String
    public let corpusDivergenceEnMaxAbsDiff: String
    public let corpusDivergencePlMaxAbsDiff: String
    public let corpusDivergencePromptCount: Int
    public let corpusDivergenceStatus: CorpusDivergenceReportStatus

    public init(
        exactPiecesMaxAbsDiff: String,
        exactPiecesTolerance: String = DerivationModel05Report.defaultExactPiecesTolerance,
        exactPiecesPassed: Bool,
        exactPiecesPromptCount: Int,
        corpusDivergenceMaxAbsDiff: String,
        corpusDivergenceMeanAbsDiff: String,
        corpusDivergenceEnMaxAbsDiff: String = "0.0000000",
        corpusDivergencePlMaxAbsDiff: String = "0.0000000",
        corpusDivergencePromptCount: Int,
        corpusDivergenceStatus: CorpusDivergenceReportStatus = .reportedForOwnerDecision
    ) {
        self.exactPiecesMaxAbsDiff = exactPiecesMaxAbsDiff
        self.exactPiecesTolerance = exactPiecesTolerance
        self.exactPiecesPassed = exactPiecesPassed
        self.exactPiecesPromptCount = exactPiecesPromptCount
        self.corpusDivergenceMaxAbsDiff = corpusDivergenceMaxAbsDiff
        self.corpusDivergenceMeanAbsDiff = corpusDivergenceMeanAbsDiff
        self.corpusDivergenceEnMaxAbsDiff = corpusDivergenceEnMaxAbsDiff
        self.corpusDivergencePlMaxAbsDiff = corpusDivergencePlMaxAbsDiff
        self.corpusDivergencePromptCount = corpusDivergencePromptCount
        self.corpusDivergenceStatus = corpusDivergenceStatus
    }

    public func canonicalJSON() -> CanonicalJSONValue {
        .object([
            "corpus_divergence_en_max_abs_diff": .string(corpusDivergenceEnMaxAbsDiff),
            "corpus_divergence_max_abs_diff": .string(corpusDivergenceMaxAbsDiff),
            "corpus_divergence_mean_abs_diff": .string(corpusDivergenceMeanAbsDiff),
            "corpus_divergence_pl_max_abs_diff": .string(corpusDivergencePlMaxAbsDiff),
            "corpus_divergence_prompt_count": .int(Int64(corpusDivergencePromptCount)),
            "corpus_divergence_status": .string(corpusDivergenceStatus.rawValue),
            "exact_pieces_max_abs_diff": .string(exactPiecesMaxAbsDiff),
            "exact_pieces_passed": .bool(exactPiecesPassed),
            "exact_pieces_prompt_count": .int(Int64(exactPiecesPromptCount)),
            "exact_pieces_tolerance": .string(exactPiecesTolerance),
        ])
    }
}

/// Typed lineage and artifact record for a derived iOS model (`071`, `MODEL-04`, `TYPE-01`, `A1`).
///
/// Carries zero training-dataset or gold-answer fields (`MODEL-04`, `A2`).
public struct DerivationRecord: Equatable, Hashable, Sendable {
    public let schema: Int
    public let kind: String
    public let stage: DerivationStage
    public let derivation: ModelDerivationKind
    public let parentModelID: String
    public let parentBaseSHA256: SHA256Digest
    public let parentTupleSHA256: SHA256Digest?
    public let parentArchitecture: String
    public let derivedArchitecture: String
    public let parentStockDigests: [String: SHA256Digest]
    public let recipe: DerivationRecipeDescriptor
    public let recipeSHA256: SHA256Digest
    public let cutoffMergeRank: Int
    public let sourceTokens: Int
    public let keptTokens: Int
    public let sourceMerges: Int
    public let keptMerges: Int
    public let byteTokensKept: Int
    public let controlTokensKept: Int
    public let optionCodesKept: Int
    public let polishDiacriticTokensKept: Int
    public let asciiTokensKept: Int
    public let tokenEmbdBytesBefore: UInt64
    public let tokenEmbdBytesAfter: UInt64
    public let artifactBytes: UInt64
    public let artifactSHA256: SHA256Digest
    public let tokenizerBytes: UInt64
    public let tokenizerSHA256: SHA256Digest
    public let calibrationBytes: UInt64
    public let calibrationSHA256: SHA256Digest
    public let model05: DerivationModel05Report?

    public init(
        schema: Int = 1,
        kind: String = "derivation-record",
        stage: DerivationStage = .preQualification,
        derivation: ModelDerivationKind = .trim,
        parentModelID: String,
        parentBaseSHA256: SHA256Digest,
        parentTupleSHA256: SHA256Digest? = nil,
        parentArchitecture: String,
        derivedArchitecture: String,
        parentStockDigests: [String: SHA256Digest],
        recipe: DerivationRecipeDescriptor,
        recipeSHA256: SHA256Digest,
        cutoffMergeRank: Int,
        sourceTokens: Int,
        keptTokens: Int,
        sourceMerges: Int,
        keptMerges: Int,
        byteTokensKept: Int,
        controlTokensKept: Int,
        optionCodesKept: Int,
        polishDiacriticTokensKept: Int,
        asciiTokensKept: Int,
        tokenEmbdBytesBefore: UInt64,
        tokenEmbdBytesAfter: UInt64,
        artifactBytes: UInt64,
        artifactSHA256: SHA256Digest,
        tokenizerBytes: UInt64,
        tokenizerSHA256: SHA256Digest,
        calibrationBytes: UInt64,
        calibrationSHA256: SHA256Digest,
        model05: DerivationModel05Report? = nil
    ) {
        self.schema = schema
        self.kind = kind
        self.stage = stage
        self.derivation = derivation
        self.parentModelID = parentModelID
        self.parentBaseSHA256 = parentBaseSHA256
        self.parentTupleSHA256 = parentTupleSHA256
        self.parentArchitecture = parentArchitecture
        self.derivedArchitecture = derivedArchitecture
        self.parentStockDigests = parentStockDigests
        self.recipe = recipe
        self.recipeSHA256 = recipeSHA256
        self.cutoffMergeRank = cutoffMergeRank
        self.sourceTokens = sourceTokens
        self.keptTokens = keptTokens
        self.sourceMerges = sourceMerges
        self.keptMerges = keptMerges
        self.byteTokensKept = byteTokensKept
        self.controlTokensKept = controlTokensKept
        self.optionCodesKept = optionCodesKept
        self.polishDiacriticTokensKept = polishDiacriticTokensKept
        self.asciiTokensKept = asciiTokensKept
        self.tokenEmbdBytesBefore = tokenEmbdBytesBefore
        self.tokenEmbdBytesAfter = tokenEmbdBytesAfter
        self.artifactBytes = artifactBytes
        self.artifactSHA256 = artifactSHA256
        self.tokenizerBytes = tokenizerBytes
        self.tokenizerSHA256 = tokenizerSHA256
        self.calibrationBytes = calibrationBytes
        self.calibrationSHA256 = calibrationSHA256
        self.model05 = model05
    }

    public func canonicalJSON() -> CanonicalJSONValue {
        let stockMap = Dictionary(
            uniqueKeysWithValues: parentStockDigests.map {
                ($0.key, CanonicalJSONValue.string($0.value.rawValue))
            }
        )
        var entries: [String: CanonicalJSONValue] = [
            "artifact_bytes": .uint(artifactBytes),
            "artifact_sha256": .string(artifactSHA256.rawValue),
            "ascii_tokens_kept": .int(Int64(asciiTokensKept)),
            "byte_tokens_kept": .int(Int64(byteTokensKept)),
            "calibration_bytes": .uint(calibrationBytes),
            "calibration_sha256": .string(calibrationSHA256.rawValue),
            "control_tokens_kept": .int(Int64(controlTokensKept)),
            "cutoff_merge_rank": .int(Int64(cutoffMergeRank)),
            "derivation": .string(derivation.rawValue),
            "derived_architecture": .string(derivedArchitecture),
            "kept_merges": .int(Int64(keptMerges)),
            "kept_tokens": .int(Int64(keptTokens)),
            "kind": .string(kind),
            "option_codes_kept": .int(Int64(optionCodesKept)),
            "parent_architecture": .string(parentArchitecture),
            "parent_base_sha256": .string(parentBaseSHA256.rawValue),
            "parent_model_id": .string(parentModelID),
            "parent_stock_digests": .object(stockMap),
            "polish_diacritic_tokens_kept": .int(Int64(polishDiacriticTokensKept)),
            "recipe": recipe.canonicalJSON(),
            "recipe_sha256": .string(recipeSHA256.rawValue),
            "schema": .int(Int64(schema)),
            "source_merges": .int(Int64(sourceMerges)),
            "source_tokens": .int(Int64(sourceTokens)),
            "stage": .string(stage.rawValue),
            "token_embd_bytes_after": .uint(tokenEmbdBytesAfter),
            "token_embd_bytes_before": .uint(tokenEmbdBytesBefore),
            "tokenizer_bytes": .uint(tokenizerBytes),
            "tokenizer_sha256": .string(tokenizerSHA256.rawValue),
        ]
        entries["parent_tuple_sha256"] = parentTupleSHA256.map { .string($0.rawValue) } ?? .null
        if let model05 {
            entries["model_05"] = model05.canonicalJSON()
        }
        return .object(entries)
    }

    public func recordSHA256() -> SHA256Digest {
        canonicalJSON().canonicalSHA256()
    }
}
