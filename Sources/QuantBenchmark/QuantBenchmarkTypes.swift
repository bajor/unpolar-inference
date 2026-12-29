import DecisionContract

/// Pure, non-training benchmark module for `071b` (`ADR-0072`, `ADR-0055`, `PURE-01`).
public enum QuantBenchmarkModule {
    public static let moduleName = "QuantBenchmark"
}

/// Dataset kind matching `picot-benchmark-golden.schema.json`.
public enum GoldenDatasetKind: String, Equatable, Hashable, CaseIterable, Sendable {
    case syntheticScaffold = "synthetic-scaffold"
    case authorApache2 = "author-apache2-200-300"
}

/// Language of one golden record (`pl` or `en`).
public enum GoldenRecordLanguage: String, Equatable, Hashable, CaseIterable, Sendable {
    case polish = "pl"
    case english = "en"
}

/// Source site identifier of one golden record (`x`, `instagram`, or `synthetic`).
public enum GoldenRecordSiteID: String, Equatable, Hashable, CaseIterable, Sendable {
    case siteX = "x"
    case instagram = "instagram"
    case synthetic = "synthetic"
}

/// Quantization variant evaluated against `pico-t Q8_0` (`071b`).
public enum QuantizationKind: String, Equatable, Hashable, CaseIterable, Sendable {
    case q5KM = "Q5_K_M"
    case q4KM = "Q4_K_M"
}

/// Validation errors thrown when constructing a `GoldenRecord` (`071b-bdd` B5).
public enum GoldenRecordValidationError: Error, Equatable, Hashable, Sendable {
    case emptyID
    case invalidStateTextLength(chars: Int, utf8Bytes: Int)
    case invalidQuestionLength(chars: Int)
    case invalidAnswerCount(Int)
    case invalidAnswerLength(index: Int, chars: Int)
    case invalidHidingIndicesCount(Int)
    case duplicateHidingIndex(Int)
    case hidingIndexOutOfBounds(index: Int, answerCount: Int)
}

extension GoldenRecordValidationError: CustomStringConvertible {
    public var description: String {
        switch self {
        case .emptyID:
            return "goldenRecord.id must be non-empty"
        case .invalidStateTextLength(let chars, let bytes):
            return "goldenRecord.state_text out of bounds (chars=\(chars), utf8_bytes=\(bytes))"
        case .invalidQuestionLength(let chars):
            return "goldenRecord.question must be 1...300 chars (got \(chars))"
        case .invalidAnswerCount(let count):
            return "goldenRecord.answers must have 2...5 items (got \(count))"
        case .invalidAnswerLength(let index, let chars):
            return "goldenRecord.answers[\(index)] must be 1...60 chars (got \(chars))"
        case .invalidHidingIndicesCount(let count):
            return "goldenRecord.hiding_answer_indices must have 1...4 items (got \(count))"
        case .duplicateHidingIndex(let idx):
            return "goldenRecord.hiding_answer_indices contains duplicate index \(idx)"
        case .hidingIndexOutOfBounds(let idx, let count):
            return "goldenRecord.hiding_answer_indices value \(idx) out of bounds for \(count)"
        }
    }
}

/// One validated PL/EN golden evaluation record matching `#/$defs/goldenRecord`.
public struct GoldenRecord: Equatable, Hashable, Sendable {
    public static let maxStateChars = 1_200
    public static let maxStateUTF8Bytes = 2_400
    public static let maxQuestionChars = 300
    public static let minAnswers = 2
    public static let maxAnswers = 5
    public static let maxAnswerChars = 60
    public static let maxHidingIndices = 4

    public let id: String
    public let language: GoldenRecordLanguage
    public let siteID: GoldenRecordSiteID
    public let stateText: String
    public let question: String
    public let answers: [String]
    public let hidingAnswerIndices: [Int]
    public let referenceLabel: Bool?
    public let tags: [String]?

    public init(
        id: String,
        language: GoldenRecordLanguage,
        siteID: GoldenRecordSiteID,
        stateText: String,
        question: String,
        answers: [String],
        hidingAnswerIndices: [Int],
        referenceLabel: Bool? = nil,
        tags: [String]? = nil
    ) throws(GoldenRecordValidationError) {
        guard !id.isEmpty else { throw .emptyID }
        let stateChars = stateText.count
        let stateBytes = stateText.utf8.count
        guard (1...Self.maxStateChars).contains(stateChars),
            stateBytes <= Self.maxStateUTF8Bytes
        else {
            throw .invalidStateTextLength(chars: stateChars, utf8Bytes: stateBytes)
        }
        guard (1...Self.maxQuestionChars).contains(question.count) else {
            throw .invalidQuestionLength(chars: question.count)
        }
        guard (Self.minAnswers...Self.maxAnswers).contains(answers.count) else {
            throw .invalidAnswerCount(answers.count)
        }
        for (idx, answer) in answers.enumerated()
        where !(1...Self.maxAnswerChars).contains(answer.count) {
            throw .invalidAnswerLength(index: idx, chars: answer.count)
        }
        guard (1...Self.maxHidingIndices).contains(hidingAnswerIndices.count) else {
            throw .invalidHidingIndicesCount(hidingAnswerIndices.count)
        }
        var seen: Set<Int> = []
        for idx in hidingAnswerIndices {
            guard (0..<answers.count).contains(idx) else {
                throw .hidingIndexOutOfBounds(index: idx, answerCount: answers.count)
            }
            guard seen.insert(idx).inserted else {
                throw .duplicateHidingIndex(idx)
            }
        }
        self.id = id
        self.language = language
        self.siteID = siteID
        self.stateText = stateText
        self.question = question
        self.answers = answers
        self.hidingAnswerIndices = hidingAnswerIndices
        self.referenceLabel = referenceLabel
        self.tags = tags
    }
}

/// Hard split-reference gate thresholds matching `#/$defs/gateThresholds` (`071b`, `ADR-0072`).
public struct QuantBenchmarkGateThresholds: Equatable, Hashable, Sendable {
    public static let defaultR1 = QuantBenchmarkGateThresholds(
        maxQuantFlipRateAt070: 0.02,
        maxQuantDeltaECE: 0.02,
        maxPLTokenInflationRatio: 1.25,
        maxPLByteFallbackRate: 0.01
    )

    public let maxQuantFlipRateAt070: Double
    public let maxQuantDeltaECE: Double
    public let maxPLTokenInflationRatio: Double
    public let maxPLByteFallbackRate: Double

    public init(
        maxQuantFlipRateAt070: Double,
        maxQuantDeltaECE: Double,
        maxPLTokenInflationRatio: Double,
        maxPLByteFallbackRate: Double
    ) {
        self.maxQuantFlipRateAt070 = maxQuantFlipRateAt070
        self.maxQuantDeltaECE = maxQuantDeltaECE
        self.maxPLTokenInflationRatio = maxPLTokenInflationRatio
        self.maxPLByteFallbackRate = maxPLByteFallbackRate
    }
}

/// Calibration and `FilterGate.covers` flip drift metrics matching `#/$defs/driftMetrics`.
public struct DriftMetrics: Equatable, Hashable, Sendable {
    public let deltaECE: Double
    public let flipRateAt050: Double
    public let flipRateAt070: Double
    public let flipRateAt085: Double
    public let p95AbsProbDrift: Double

    public init(
        deltaECE: Double,
        flipRateAt050: Double,
        flipRateAt070: Double,
        flipRateAt085: Double,
        p95AbsProbDrift: Double
    ) {
        self.deltaECE = deltaECE
        self.flipRateAt050 = flipRateAt050
        self.flipRateAt070 = flipRateAt070
        self.flipRateAt085 = flipRateAt085
        self.p95AbsProbDrift = p95AbsProbDrift
    }
}

/// Reference macOS `basal-omni-pico Q8_0` (248k) summary matching `reference_model`.
public struct ReferenceModelSummary: Equatable, Hashable, Sendable {
    public static let canonicalName = "basal-omni-pico"
    public static let canonicalQuantization = "Q8_0"

    public let name: String
    public let quantization: String
    public let sha256: SHA256Digest
    public let ece10Bin: Double
    public let brierScore: Double

    public init(
        sha256: SHA256Digest,
        ece10Bin: Double,
        brierScore: Double
    ) {
        self.name = Self.canonicalName
        self.quantization = Self.canonicalQuantization
        self.sha256 = sha256
        self.ece10Bin = ece10Bin
        self.brierScore = brierScore
    }
}

/// Reference 1 report: `pico-t Q8_0` (40k) vs `basal-omni-pico Q8_0` (248k).
public struct VocabTrimReport: Equatable, Hashable, Sendable {
    public static let canonicalQuantization = "Q8_0"

    public let variant: String
    public let quantization: String
    public let sha256: SHA256Digest
    public let artifactMiB: Double
    public let sampleCount: Int
    public let plSampleCount: Int
    public let enSampleCount: Int
    public let ece10Bin: Double
    public let brierScore: Double
    public let plTokenInflationRatio: Double
    public let plByteFallbackRate: Double
    public let driftVsPico248k: DriftMetrics
    public let tokenizerGatesPassed: Bool

    public init(
        variant: String,
        sha256: SHA256Digest,
        artifactMiB: Double,
        sampleCount: Int,
        plSampleCount: Int,
        enSampleCount: Int,
        ece10Bin: Double,
        brierScore: Double,
        plTokenInflationRatio: Double,
        plByteFallbackRate: Double,
        driftVsPico248k: DriftMetrics,
        tokenizerGatesPassed: Bool
    ) {
        self.variant = variant
        self.quantization = Self.canonicalQuantization
        self.sha256 = sha256
        self.artifactMiB = artifactMiB
        self.sampleCount = sampleCount
        self.plSampleCount = plSampleCount
        self.enSampleCount = enSampleCount
        self.ece10Bin = ece10Bin
        self.brierScore = brierScore
        self.plTokenInflationRatio = plTokenInflationRatio
        self.plByteFallbackRate = plByteFallbackRate
        self.driftVsPico248k = driftVsPico248k
        self.tokenizerGatesPassed = tokenizerGatesPassed
    }
}

/// Reference 2 report: `pico-t Q5_K_M` / `Q4_K_M` vs `pico-t Q8_0` on the identical 40k tokenizer.
public struct QuantizationVariantReport: Equatable, Hashable, Sendable {
    public let variant: String
    public let quantization: QuantizationKind
    public let sha256: SHA256Digest
    public let artifactMiB: Double
    public let sampleCount: Int
    public let plSampleCount: Int
    public let enSampleCount: Int
    public let ece10Bin: Double
    public let brierScore: Double
    public let driftVsPicotQ8: DriftMetrics
    public let driftVsPico248k: DriftMetrics?
    public let quantizationGatesPassed: Bool

    public init(
        variant: String,
        quantization: QuantizationKind,
        sha256: SHA256Digest,
        artifactMiB: Double,
        sampleCount: Int,
        plSampleCount: Int,
        enSampleCount: Int,
        ece10Bin: Double,
        brierScore: Double,
        driftVsPicotQ8: DriftMetrics,
        driftVsPico248k: DriftMetrics?,
        quantizationGatesPassed: Bool
    ) {
        self.variant = variant
        self.quantization = quantization
        self.sha256 = sha256
        self.artifactMiB = artifactMiB
        self.sampleCount = sampleCount
        self.plSampleCount = plSampleCount
        self.enSampleCount = enSampleCount
        self.ece10Bin = ece10Bin
        self.brierScore = brierScore
        self.driftVsPicotQ8 = driftVsPicotQ8
        self.driftVsPico248k = driftVsPico248k
        self.quantizationGatesPassed = quantizationGatesPassed
    }
}

/// Specific breached gate reported on non-zero CLI exit (`071b-bdd` B2).
public enum QuantBenchmarkGateFailure: Equatable, Hashable, Sendable, CustomStringConvertible {
    case vocabTrimPLTokenInflation(observed: Double, limit: Double)
    case vocabTrimPLByteFallback(observed: Double, limit: Double)
    case quantizationFlipRateAt070(variant: String, observed: Double, limit: Double)
    case quantizationDeltaECE(variant: String, observed: Double, limit: Double)

    public var description: String {
        switch self {
        case .vocabTrimPLTokenInflation(let observed, let limit):
            return "vocab_trim_report.pl_token_inflation_ratio "
                + "(\(QuantBenchmarkFormatter.formatFixed(observed, places: 6)) > \(limit))"
        case .vocabTrimPLByteFallback(let observed, let limit):
            return "vocab_trim_report.pl_byte_fallback_rate "
                + "(\(QuantBenchmarkFormatter.formatFixed(observed, places: 6)) > \(limit))"
        case .quantizationFlipRateAt070(let variant, let observed, let limit):
            return "quantization_variants[\(variant)].drift_vs_picot_q8.flip_rate_0_7 "
                + "(\(QuantBenchmarkFormatter.formatFixed(observed, places: 6)) > \(limit))"
        case .quantizationDeltaECE(let variant, let observed, let limit):
            return "quantization_variants[\(variant)].drift_vs_picot_q8.delta_ece "
                + "(\(QuantBenchmarkFormatter.formatFixed(observed, places: 6)) > \(limit))"
        }
    }
}

/// Complete split-reference benchmark report matching `picot-benchmark-golden.schema.json`.
public struct QuantBenchmarkReport: Equatable, Hashable, Sendable {
    public static let currentSchemaVersion = 1

    public let schemaVersion: Int
    public let datasetKind: GoldenDatasetKind
    public let datasetSHA256: SHA256Digest
    public let referenceModel: ReferenceModelSummary
    public let thresholds: QuantBenchmarkGateThresholds
    public let vocabTrimReport: VocabTrimReport
    public let quantizationVariants: [QuantizationVariantReport]

    public init(
        datasetKind: GoldenDatasetKind,
        datasetSHA256: SHA256Digest,
        referenceModel: ReferenceModelSummary,
        thresholds: QuantBenchmarkGateThresholds = .defaultR1,
        vocabTrimReport: VocabTrimReport,
        quantizationVariants: [QuantizationVariantReport]
    ) {
        self.schemaVersion = Self.currentSchemaVersion
        self.datasetKind = datasetKind
        self.datasetSHA256 = datasetSHA256
        self.referenceModel = referenceModel
        self.thresholds = thresholds
        self.vocabTrimReport = vocabTrimReport
        self.quantizationVariants = quantizationVariants
    }

    public var breachedGates: [QuantBenchmarkGateFailure] {
        var failures: [QuantBenchmarkGateFailure] = []
        if vocabTrimReport.plTokenInflationRatio > thresholds.maxPLTokenInflationRatio {
            failures.append(
                .vocabTrimPLTokenInflation(
                    observed: vocabTrimReport.plTokenInflationRatio,
                    limit: thresholds.maxPLTokenInflationRatio
                )
            )
        }
        if vocabTrimReport.plByteFallbackRate > thresholds.maxPLByteFallbackRate {
            failures.append(
                .vocabTrimPLByteFallback(
                    observed: vocabTrimReport.plByteFallbackRate,
                    limit: thresholds.maxPLByteFallbackRate
                )
            )
        }
        for variant in quantizationVariants {
            if variant.driftVsPicotQ8.flipRateAt070 > thresholds.maxQuantFlipRateAt070 {
                failures.append(
                    .quantizationFlipRateAt070(
                        variant: variant.variant,
                        observed: variant.driftVsPicotQ8.flipRateAt070,
                        limit: thresholds.maxQuantFlipRateAt070
                    )
                )
            }
            if variant.driftVsPicotQ8.deltaECE > thresholds.maxQuantDeltaECE {
                failures.append(
                    .quantizationDeltaECE(
                        variant: variant.variant,
                        observed: variant.driftVsPicotQ8.deltaECE,
                        limit: thresholds.maxQuantDeltaECE
                    )
                )
            }
        }
        return failures
    }

    public var allGatesPassed: Bool {
        vocabTrimReport.tokenizerGatesPassed
            && quantizationVariants.allSatisfy(\.quantizationGatesPassed)
            && breachedGates.isEmpty
    }
}
