import DecisionContract
import Foundation
import ModelAdmission

package enum DerivationRecordDecodeError: Error, CustomStringConvertible {
    case validationErrors([DerivationValidationError])
    case malformedJSON(String)

    package var description: String {
        switch self {
        case .validationErrors(let list):
            return list.map(\.description).joined(separator: "\n")
        case .malformedJSON(let detail):
            return "MODEL-04: invalid derivation record JSON: \(detail)"
        }
    }
}

/// Strict JSON codec for `DerivationRecord` rejecting unknown, training, or tolerance keys (`A2`, `B4`).
package enum DerivationRecordCodec {
    private static let allowedTopKeys: Set<String> = [
        "schema", "kind", "stage", "derivation", "parent_model_id", "parent_base_sha256",
        "parent_tuple_sha256", "parent_architecture", "derived_architecture",
        "parent_stock_digests", "recipe", "recipe_sha256", "cutoff_merge_rank",
        "source_tokens", "kept_tokens", "source_merges", "kept_merges",
        "byte_tokens_kept", "control_tokens_kept", "option_codes_kept",
        "polish_diacritic_tokens_kept", "ascii_tokens_kept", "token_embd_bytes_before",
        "token_embd_bytes_after", "artifact_bytes", "artifact_sha256",
        "tokenizer_bytes", "tokenizer_sha256", "calibration_bytes",
        "calibration_sha256", "model_05",
    ]
    private static let allowedRecipeKeys: Set<String> = [
        "script_sha256", "recipe_version", "en_pl_quota_params", "protected_tokens_sha256",
    ]
    private static let allowedQuotaKeys: Set<String> = [
        "target_tokens", "polish_diacritic_quota", "alphabet_policy",
    ]
    private static let allowedModel05Keys: Set<String> = [
        "exact_pieces_max_abs_diff", "exact_pieces_tolerance", "exact_pieces_passed",
        "exact_pieces_prompt_count", "corpus_divergence_max_abs_diff",
        "corpus_divergence_mean_abs_diff", "corpus_divergence_en_max_abs_diff",
        "corpus_divergence_pl_max_abs_diff", "corpus_divergence_prompt_count",
        "corpus_divergence_status",
    ]

    package static func decode(_ data: Data) throws -> DerivationRecord {
        let rawObj: Any
        do {
            rawObj = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw DerivationRecordDecodeError.malformedJSON(error.localizedDescription)
        }
        guard let root = rawObj as? [String: Any] else {
            throw DerivationRecordDecodeError.malformedJSON("root must be a JSON object")
        }
        try checkForbiddenRecursive(root)
        try rejectUnknownKeys(root, allowed: allowedTopKeys, scope: "derivation_record")
        return try buildRecord(from: root)
    }

    private static func buildRecord(from root: [String: Any]) throws -> DerivationRecord {
        let stageRaw = try requireString(root, "stage")
        guard let stage = DerivationStage(rawValue: stageRaw) else {
            throw DerivationRecordDecodeError.malformedJSON("unsupported stage '\(stageRaw)'")
        }
        let derivRaw = try requireString(root, "derivation")
        guard let derivation = ModelDerivationKind(rawValue: derivRaw) else {
            throw DerivationRecordDecodeError.malformedJSON("unsupported derivation '\(derivRaw)'")
        }
        return DerivationRecord(
            schema: try requireInt(root, "schema"),
            kind: try requireString(root, "kind"),
            stage: stage,
            derivation: derivation,
            parentModelID: try requireString(root, "parent_model_id"),
            parentBaseSHA256: try requireDigest(root, "parent_base_sha256"),
            parentTupleSHA256: try optionalNullableDigest(root, "parent_tuple_sha256"),
            parentArchitecture: try requireString(root, "parent_architecture"),
            derivedArchitecture: try requireString(root, "derived_architecture"),
            parentStockDigests: try decodeDigestMap(root["parent_stock_digests"]),
            recipe: try decodeRecipe(root["recipe"]),
            recipeSHA256: try requireDigest(root, "recipe_sha256"),
            cutoffMergeRank: try requireInt(root, "cutoff_merge_rank"),
            sourceTokens: try requireInt(root, "source_tokens"),
            keptTokens: try requireInt(root, "kept_tokens"),
            sourceMerges: try requireInt(root, "source_merges"),
            keptMerges: try requireInt(root, "kept_merges"),
            byteTokensKept: try requireInt(root, "byte_tokens_kept"),
            controlTokensKept: try requireInt(root, "control_tokens_kept"),
            optionCodesKept: try requireInt(root, "option_codes_kept"),
            polishDiacriticTokensKept: try requireInt(root, "polish_diacritic_tokens_kept"),
            asciiTokensKept: try requireInt(root, "ascii_tokens_kept"),
            tokenEmbdBytesBefore: try requireUInt64(root, "token_embd_bytes_before"),
            tokenEmbdBytesAfter: try requireUInt64(root, "token_embd_bytes_after"),
            artifactBytes: try requireUInt64(root, "artifact_bytes"),
            artifactSHA256: try requireDigest(root, "artifact_sha256"),
            tokenizerBytes: try requireUInt64(root, "tokenizer_bytes"),
            tokenizerSHA256: try requireDigest(root, "tokenizer_sha256"),
            calibrationBytes: try requireUInt64(root, "calibration_bytes"),
            calibrationSHA256: try requireDigest(root, "calibration_sha256"),
            model05: try decodeOptionalModel05(root["model_05"])
        )
    }

    package static func checkForbiddenRecursive(_ value: Any) throws {
        var collectedKeys: [String] = []
        var corpusStatusRaw: String?
        collectKeys(from: value, into: &collectedKeys, corpusStatusRaw: &corpusStatusRaw)
        let violations = DerivationRecordValidator.validateRawKeyNames(
            collectedKeys,
            corpusDivergenceStatusRaw: corpusStatusRaw
        )
        if !violations.isEmpty {
            throw DerivationRecordDecodeError.validationErrors(violations)
        }
    }

    private static func collectKeys(
        from value: Any,
        into keys: inout [String],
        corpusStatusRaw: inout String?
    ) {
        if let dict = value as? [String: Any] {
            for (key, child) in dict {
                keys.append(key)
                if key == "corpus_divergence_status", let status = child as? String {
                    corpusStatusRaw = status
                }
                collectKeys(from: child, into: &keys, corpusStatusRaw: &corpusStatusRaw)
            }
        } else if let array = value as? [Any] {
            for item in array {
                collectKeys(from: item, into: &keys, corpusStatusRaw: &corpusStatusRaw)
            }
        }
    }

    private static func decodeRecipe(_ raw: Any?) throws -> DerivationRecipeDescriptor {
        guard let dict = raw as? [String: Any] else {
            throw DerivationRecordDecodeError.malformedJSON("missing recipe object")
        }
        try rejectUnknownKeys(dict, allowed: allowedRecipeKeys, scope: "recipe")
        guard let quotaDict = dict["en_pl_quota_params"] as? [String: Any] else {
            throw DerivationRecordDecodeError.malformedJSON("missing recipe.en_pl_quota_params")
        }
        try rejectUnknownKeys(
            quotaDict, allowed: allowedQuotaKeys, scope: "recipe.en_pl_quota_params")
        let quota = EnPlQuotaParameters(
            targetTokens: try requireInt(quotaDict, "target_tokens"),
            polishDiacriticQuota: try requireInt(quotaDict, "polish_diacritic_quota"),
            alphabetPolicy: try requireString(quotaDict, "alphabet_policy")
        )
        return DerivationRecipeDescriptor(
            scriptSHA256: try requireDigest(dict, "script_sha256"),
            recipeVersion: try requireString(dict, "recipe_version"),
            enPlQuotaParams: quota,
            protectedTokensSHA256: try requireDigest(dict, "protected_tokens_sha256")
        )
    }

    private static func decodeOptionalModel05(_ raw: Any?) throws -> DerivationModel05Report? {
        guard let raw, !(raw is NSNull) else { return nil }
        guard let dict = raw as? [String: Any] else {
            throw DerivationRecordDecodeError.malformedJSON("model_05 must be an object")
        }
        try rejectUnknownKeys(dict, allowed: allowedModel05Keys, scope: "model_05")
        let statusRaw = try requireString(dict, "corpus_divergence_status")
        guard let status = CorpusDivergenceReportStatus(rawValue: statusRaw) else {
            throw DerivationRecordDecodeError.validationErrors([
                .corpusDivergenceLabeledWithinTolerance(detail: "status '\(statusRaw)'")
            ])
        }
        guard let passed = dict["exact_pieces_passed"] as? Bool else {
            throw DerivationRecordDecodeError.malformedJSON(
                "model_05.exact_pieces_passed must be bool")
        }
        return DerivationModel05Report(
            exactPiecesMaxAbsDiff: try requireString(dict, "exact_pieces_max_abs_diff"),
            exactPiecesTolerance: try requireString(dict, "exact_pieces_tolerance"),
            exactPiecesPassed: passed,
            exactPiecesPromptCount: try requireInt(dict, "exact_pieces_prompt_count"),
            corpusDivergenceMaxAbsDiff: try requireString(dict, "corpus_divergence_max_abs_diff"),
            corpusDivergenceMeanAbsDiff: try requireString(dict, "corpus_divergence_mean_abs_diff"),
            corpusDivergenceEnMaxAbsDiff: try requireString(
                dict, "corpus_divergence_en_max_abs_diff"
            ),
            corpusDivergencePlMaxAbsDiff: try requireString(
                dict, "corpus_divergence_pl_max_abs_diff"
            ),
            corpusDivergencePromptCount: try requireInt(dict, "corpus_divergence_prompt_count"),
            corpusDivergenceStatus: status
        )
    }

    private static func decodeDigestMap(_ raw: Any?) throws -> [String: SHA256Digest] {
        guard let dict = raw as? [String: Any] else {
            throw DerivationRecordDecodeError.malformedJSON(
                "parent_stock_digests must be an object")
        }
        var out: [String: SHA256Digest] = [:]
        for (key, value) in dict {
            guard let str = value as? String, let digest = SHA256Digest(rawValue: str) else {
                throw DerivationRecordDecodeError.malformedJSON(
                    "parent_stock_digests.\(key) must be a lowercase 64-hex SHA-256"
                )
            }
            out[key] = digest
        }
        return out
    }

    private static func rejectUnknownKeys(
        _ dict: [String: Any],
        allowed: Set<String>,
        scope: String
    ) throws {
        if let extra = dict.keys.filter({ !allowed.contains($0) }).sorted().first {
            throw DerivationRecordDecodeError.malformedJSON("unexpected key '\(scope).\(extra)'")
        }
    }

    private static func requireString(_ dict: [String: Any], _ key: String) throws -> String {
        guard let value = dict[key] as? String else {
            throw DerivationRecordDecodeError.malformedJSON("missing string '\(key)'")
        }
        return value
    }

    private static func requireInt(_ dict: [String: Any], _ key: String) throws -> Int {
        guard let value = StrictJSON.int(dict[key]) else {
            throw DerivationRecordDecodeError.malformedJSON("missing integer '\(key)'")
        }
        return value
    }

    private static func requireUInt64(_ dict: [String: Any], _ key: String) throws -> UInt64 {
        guard let value = StrictJSON.uint64(dict[key]) else {
            throw DerivationRecordDecodeError.malformedJSON("missing uint64 '\(key)'")
        }
        return value
    }

    private static func requireDigest(_ dict: [String: Any], _ key: String) throws -> SHA256Digest {
        let raw = try requireString(dict, key)
        guard let digest = SHA256Digest(rawValue: raw) else {
            throw DerivationRecordDecodeError.malformedJSON("invalid SHA-256 '\(key)'")
        }
        return digest
    }

    private static func optionalNullableDigest(
        _ dict: [String: Any],
        _ key: String
    ) throws -> SHA256Digest? {
        guard let raw = dict[key], !(raw is NSNull) else { return nil }
        guard let str = raw as? String, let digest = SHA256Digest(rawValue: str) else {
            throw DerivationRecordDecodeError.malformedJSON("invalid SHA-256 '\(key)'")
        }
        return digest
    }
}
