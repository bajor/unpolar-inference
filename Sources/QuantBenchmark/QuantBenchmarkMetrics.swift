import DecisionContract

/// Errors thrown during pure benchmark metric evaluation (`071b`).
public enum QuantBenchmarkEvaluationError: Error, Equatable, Hashable, Sendable {
    case emptyDataset
    case missingLanguageCoverage(plCount: Int, enCount: Int)
    case emptyQuantizationVariants
    case invalidArtifactBytes(variant: String, bytes: UInt64)
    case probabilityCountMismatch(variant: String, expected: Int, actual: Int)
    case optionCountMismatch(variant: String, recordID: String, expected: Int, actual: Int)
    case nonFiniteOrOutOfRangeProbability(variant: String, recordID: String)
    case invalidPolishTokenInputs(String)
}

extension QuantBenchmarkEvaluationError: CustomStringConvertible {
    public var description: String {
        switch self {
        case .emptyDataset:
            return "QuantBenchmark: golden dataset must contain at least one record"
        case .missingLanguageCoverage(let plCount, let enCount):
            return "QuantBenchmark: dataset requires >= 1 PL and >= 1 EN record "
                + "(got pl=\(plCount), en=\(enCount))"
        case .emptyQuantizationVariants:
            return "QuantBenchmark: at least one quantization variant is required"
        case .invalidArtifactBytes(let variant, let bytes):
            return "QuantBenchmark: variant '\(variant)' has invalid artifact byte size \(bytes)"
        case .probabilityCountMismatch(let variant, let expected, let actual):
            return "QuantBenchmark: variant '\(variant)' probability count \(actual) != \(expected)"
        case .optionCountMismatch(let variant, let recordID, let expected, let actual):
            return "QuantBenchmark: variant '\(variant)' record '\(recordID)' "
                + "option count \(actual) != \(expected)"
        case .nonFiniteOrOutOfRangeProbability(let variant, let recordID):
            return "QuantBenchmark: variant '\(variant)' record '\(recordID)' "
                + "has non-finite or out-of-range probability"
        case .invalidPolishTokenInputs(let detail):
            return "QuantBenchmark: invalid Polish tokenizer inputs: \(detail)"
        }
    }
}

/// Pure `FilterGate.covers` policy used solely inside the benchmark harness (`section 7`, B4).
public enum FilterGatePolicy: Sendable {
    public static let defaultDecisionThreshold: Double = 0.7
    public static let lowReportedThreshold: Double = 0.5
    public static let midReportedThreshold: Double = 0.7
    public static let highReportedThreshold: Double = 0.85

    /// Strict `>` decision semantics matching section 7 (`0.7` does not cover; `0.7001` covers).
    public static func covers(coverProbability: Double, threshold: Double) -> Bool {
        coverProbability > threshold
    }

    /// Computes `sum(hiding)` and evaluates strict `>` against `threshold`.
    public static func covers(
        probabilities: [Double],
        hidingAnswerIndices: [Int],
        threshold: Double
    ) -> Bool {
        let sum = rawCoverProbability(
            probabilities: probabilities,
            hidingAnswerIndices: hidingAnswerIndices
        )
        return covers(coverProbability: sum, threshold: threshold)
    }

    /// Sums probabilities of the hiding answers in `Double` precision, clamped to `[0, 1]`.
    public static func rawCoverProbability(
        probabilities: [Double],
        hidingAnswerIndices: [Int]
    ) -> Double {
        var total = 0.0
        for idx in hidingAnswerIndices where idx >= 0 && idx < probabilities.count {
            total += probabilities[idx]
        }
        return min(1.0, max(0.0, total))
    }
}

/// Pure calibration and drift calculators (`071b` Deliver 3, `B1`, `B2`, `B4`).
public enum CalibrationMetrics: Sendable {
    public static let eceBinCount = 10

    public static func brierScore(probabilities: [Double], labels: [Bool]) -> Double {
        guard !probabilities.isEmpty, probabilities.count == labels.count else { return 0.0 }
        var sumSq = 0.0
        for idx in probabilities.indices {
            let target = labels[idx] ? 1.0 : 0.0
            let diff = probabilities[idx] - target
            sumSq += diff * diff
        }
        return sumSq / Double(probabilities.count)
    }

    /// 10-bin Expected Calibration Error over `[0.0, 1.0]` equal-width probability bins.
    public static func ece10Bin(probabilities: [Double], labels: [Bool]) -> Double {
        guard !probabilities.isEmpty, probabilities.count == labels.count else { return 0.0 }
        var binCounts = [Int](repeating: 0, count: eceBinCount)
        var binProbSum = [Double](repeating: 0.0, count: eceBinCount)
        var binLabelSum = [Double](repeating: 0.0, count: eceBinCount)

        for idx in probabilities.indices {
            let prob = min(1.0, max(0.0, probabilities[idx]))
            let rawBin = Int(prob * Double(eceBinCount))
            let bin = min(eceBinCount - 1, max(0, rawBin))
            binCounts[bin] += 1
            binProbSum[bin] += prob
            binLabelSum[bin] += labels[idx] ? 1.0 : 0.0
        }

        let total = Double(probabilities.count)
        var ece = 0.0
        for bin in 0..<eceBinCount where binCounts[bin] > 0 {
            let count = Double(binCounts[bin])
            let avgProb = binProbSum[bin] / count
            let empRate = binLabelSum[bin] / count
            ece += (count / total) * abs(avgProb - empRate)
        }
        return min(1.0, max(0.0, ece))
    }

    public static func flipRate(
        candidateProbs: [Double],
        referenceProbs: [Double],
        threshold: Double
    ) -> Double {
        guard !candidateProbs.isEmpty, candidateProbs.count == referenceProbs.count else {
            return 0.0
        }
        var flips = 0
        for idx in candidateProbs.indices {
            let candCovers = FilterGatePolicy.covers(
                coverProbability: candidateProbs[idx],
                threshold: threshold
            )
            let refCovers = FilterGatePolicy.covers(
                coverProbability: referenceProbs[idx],
                threshold: threshold
            )
            if candCovers != refCovers {
                flips += 1
            }
        }
        return Double(flips) / Double(candidateProbs.count)
    }

    /// Deterministic linear-interpolation percentile (matches `numpy.percentile(..., quantile)`).
    public static func percentile(_ values: [Double], quantile: Double) -> Double {
        guard !values.isEmpty else { return 0.0 }
        let sorted = values.sorted()
        if sorted.count == 1 { return sorted[0] }
        let clamped = min(1.0, max(0.0, quantile))
        let position = clamped * Double(sorted.count - 1)
        let lower = Int(position)
        let upper = min(sorted.count - 1, lower + 1)
        let fraction = position - Double(lower)
        return sorted[lower] + fraction * (sorted[upper] - sorted[lower])
    }

    public static func driftMetrics(
        candidateProbs: [Double],
        referenceProbs: [Double],
        candidateECE: Double,
        referenceECE: Double
    ) -> DriftMetrics {
        let absDiffs = zip(candidateProbs, referenceProbs).map { abs($0 - $1) }
        return DriftMetrics(
            deltaECE: min(1.0, abs(candidateECE - referenceECE)),
            flipRateAt050: flipRate(
                candidateProbs: candidateProbs,
                referenceProbs: referenceProbs,
                threshold: FilterGatePolicy.lowReportedThreshold
            ),
            flipRateAt070: flipRate(
                candidateProbs: candidateProbs,
                referenceProbs: referenceProbs,
                threshold: FilterGatePolicy.midReportedThreshold
            ),
            flipRateAt085: flipRate(
                candidateProbs: candidateProbs,
                referenceProbs: referenceProbs,
                threshold: FilterGatePolicy.highReportedThreshold
            ),
            p95AbsProbDrift: min(1.0, percentile(absDiffs, quantile: 0.95))
        )
    }
}

/// Pure Polish vocabulary-trim tokenizer metric calculator (`071b-bdd` B3).
public enum PolishTokenizerMetrics: Sendable {
    public struct Result: Equatable, Hashable, Sendable {
        public let referenceTotalTokens: Int
        public let candidateTotalTokens: Int
        public let byteFallbackTokens: Int
        public let inflationRatio: Double
        public let byteFallbackRate: Double
    }

    /// Computes `sum(pico_t_tokens) / sum(pico_tokens)` and UTF-8 byte-fallback token rate.
    public static func compute(
        referencePLTokenCounts: [Int],
        candidatePLTokenIDs: [[Int32]],
        byteFallbackTokenIDs: Set<Int32>
    ) throws(QuantBenchmarkEvaluationError) -> Result {
        guard !referencePLTokenCounts.isEmpty,
            referencePLTokenCounts.count == candidatePLTokenIDs.count
        else {
            throw .invalidPolishTokenInputs("reference and candidate PL sample counts must match")
        }
        guard referencePLTokenCounts.allSatisfy({ $0 >= 0 }) else {
            throw .invalidPolishTokenInputs("reference PL token counts must be non-negative")
        }
        let refTotal = referencePLTokenCounts.reduce(0, +)
        let candTotal = candidatePLTokenIDs.reduce(0) { $0 + $1.count }
        guard refTotal > 0, candTotal > 0 else {
            throw .invalidPolishTokenInputs("total PL token counts must be positive")
        }
        var fallbackCount = 0
        for seq in candidatePLTokenIDs {
            for tokenID in seq where byteFallbackTokenIDs.contains(tokenID) {
                fallbackCount += 1
            }
        }
        return Result(
            referenceTotalTokens: refTotal,
            candidateTotalTokens: candTotal,
            byteFallbackTokens: fallbackCount,
            inflationRatio: Double(candTotal) / Double(refTotal),
            byteFallbackRate: Double(fallbackCount) / Double(candTotal)
        )
    }
}

/// Input payload for `QuantBenchmarkEvaluator.evaluate(...)`.
public struct QuantBenchmarkEvaluationInput: Equatable, Sendable {
    public struct ModelScores: Equatable, Sendable {
        public let variant: String
        public let sha256: SHA256Digest
        public let artifactBytes: UInt64
        public let optionProbabilities: [[Double]]

        public init(
            variant: String,
            sha256: SHA256Digest,
            artifactBytes: UInt64,
            optionProbabilities: [[Double]]
        ) {
            self.variant = variant
            self.sha256 = sha256
            self.artifactBytes = artifactBytes
            self.optionProbabilities = optionProbabilities
        }
    }

    public struct QuantVariantScores: Equatable, Sendable {
        public let variant: String
        public let quantization: QuantizationKind
        public let sha256: SHA256Digest
        public let artifactBytes: UInt64
        public let optionProbabilities: [[Double]]

        public init(
            variant: String,
            quantization: QuantizationKind,
            sha256: SHA256Digest,
            artifactBytes: UInt64,
            optionProbabilities: [[Double]]
        ) {
            self.variant = variant
            self.quantization = quantization
            self.sha256 = sha256
            self.artifactBytes = artifactBytes
            self.optionProbabilities = optionProbabilities
        }
    }

    public let datasetKind: GoldenDatasetKind
    public let datasetSHA256: SHA256Digest
    public let records: [GoldenRecord]
    public let referenceModel: ModelScores
    public let picotQ8: ModelScores
    public let referencePLTokenCounts: [Int]
    public let picotPLTokenIDs: [[Int32]]
    public let picotByteFallbackTokenIDs: Set<Int32>
    public let quantizationVariants: [QuantVariantScores]
    public let thresholds: QuantBenchmarkGateThresholds

    public init(
        datasetKind: GoldenDatasetKind,
        datasetSHA256: SHA256Digest,
        records: [GoldenRecord],
        referenceModel: ModelScores,
        picotQ8: ModelScores,
        referencePLTokenCounts: [Int],
        picotPLTokenIDs: [[Int32]],
        picotByteFallbackTokenIDs: Set<Int32>,
        quantizationVariants: [QuantVariantScores],
        thresholds: QuantBenchmarkGateThresholds = .defaultR1
    ) {
        self.datasetKind = datasetKind
        self.datasetSHA256 = datasetSHA256
        self.records = records
        self.referenceModel = referenceModel
        self.picotQ8 = picotQ8
        self.referencePLTokenCounts = referencePLTokenCounts
        self.picotPLTokenIDs = picotPLTokenIDs
        self.picotByteFallbackTokenIDs = picotByteFallbackTokenIDs
        self.quantizationVariants = quantizationVariants
        self.thresholds = thresholds
    }
}

/// Pure split-reference benchmark evaluator implementing `071b` (`B1`–`B4`, `A1`).
public enum QuantBenchmarkEvaluator: Sendable {
    private static let bytesPerMiB = 1_048_576.0

    private struct SampleCounts {
        let total: Int
        let polish: Int
        let english: Int
    }

    private struct ReferenceContext {
        let probs: [Double]
        let ece: Double
        let labels: [Bool]
    }

    private struct EvaluatedBaselines {
        let counts: SampleCounts
        let labels: [Bool]
        let refCover: [Double]
        let refSummary: ReferenceModelSummary
        let picotCover: [Double]
        let vocabTrimReport: VocabTrimReport
    }

    public static func evaluate(
        _ input: QuantBenchmarkEvaluationInput
    ) throws(QuantBenchmarkEvaluationError) -> QuantBenchmarkReport {
        let counts = try validatePreconditions(input)
        let baselines = try evaluateBaselines(input, counts: counts)
        var quantReports: [QuantizationVariantReport] = []
        quantReports.reserveCapacity(input.quantizationVariants.count)
        for variant in input.quantizationVariants {
            quantReports.append(
                try buildQuantVariantReport(variant: variant, input: input, baselines: baselines)
            )
        }
        return QuantBenchmarkReport(
            datasetKind: input.datasetKind,
            datasetSHA256: input.datasetSHA256,
            referenceModel: baselines.refSummary,
            thresholds: input.thresholds,
            vocabTrimReport: baselines.vocabTrimReport,
            quantizationVariants: quantReports
        )
    }

    private static func validatePreconditions(
        _ input: QuantBenchmarkEvaluationInput
    ) throws(QuantBenchmarkEvaluationError) -> SampleCounts {
        guard !input.records.isEmpty else { throw .emptyDataset }
        let plCount = input.records.filter { $0.language == .polish }.count
        let enCount = input.records.filter { $0.language == .english }.count
        guard plCount >= 1, enCount >= 1 else {
            throw .missingLanguageCoverage(plCount: plCount, enCount: enCount)
        }
        guard !input.quantizationVariants.isEmpty else { throw .emptyQuantizationVariants }
        guard input.picotQ8.artifactBytes > 0 else {
            throw .invalidArtifactBytes(
                variant: input.picotQ8.variant,
                bytes: input.picotQ8.artifactBytes
            )
        }
        return SampleCounts(total: input.records.count, polish: plCount, english: enCount)
    }

    private static func evaluateBaselines(
        _ input: QuantBenchmarkEvaluationInput,
        counts: SampleCounts
    ) throws(QuantBenchmarkEvaluationError) -> EvaluatedBaselines {
        let refCover = try extractCoverProbabilities(
            variant: input.referenceModel.variant,
            optionProbs: input.referenceModel.optionProbabilities,
            records: input.records
        )
        let labels = resolveCalibrationLabels(records: input.records, refCoverProbs: refCover)
        let refECE = CalibrationMetrics.ece10Bin(probabilities: refCover, labels: labels)
        let refBrier = CalibrationMetrics.brierScore(probabilities: refCover, labels: labels)
        let refSummary = ReferenceModelSummary(
            sha256: input.referenceModel.sha256,
            ece10Bin: refECE,
            brierScore: refBrier
        )
        let picotCover = try extractCoverProbabilities(
            variant: input.picotQ8.variant,
            optionProbs: input.picotQ8.optionProbabilities,
            records: input.records
        )
        guard input.referencePLTokenCounts.count == counts.polish else {
            throw .invalidPolishTokenInputs(
                "reference PL token count list (\(input.referencePLTokenCounts.count)) "
                    + "must match PL record count (\(counts.polish))"
            )
        }
        let tokMetrics = try PolishTokenizerMetrics.compute(
            referencePLTokenCounts: input.referencePLTokenCounts,
            candidatePLTokenIDs: input.picotPLTokenIDs,
            byteFallbackTokenIDs: input.picotByteFallbackTokenIDs
        )
        let vocabTrimReport = buildVocabTrimReport(
            input: input,
            counts: counts,
            picotCover: picotCover,
            refContext: ReferenceContext(probs: refCover, ece: refECE, labels: labels),
            tokMetrics: tokMetrics
        )
        return EvaluatedBaselines(
            counts: counts,
            labels: labels,
            refCover: refCover,
            refSummary: refSummary,
            picotCover: picotCover,
            vocabTrimReport: vocabTrimReport
        )
    }

    private static func buildVocabTrimReport(
        input: QuantBenchmarkEvaluationInput,
        counts: SampleCounts,
        picotCover: [Double],
        refContext: ReferenceContext,
        tokMetrics: PolishTokenizerMetrics.Result
    ) -> VocabTrimReport {
        let ece = CalibrationMetrics.ece10Bin(probabilities: picotCover, labels: refContext.labels)
        let brier = CalibrationMetrics.brierScore(
            probabilities: picotCover,
            labels: refContext.labels
        )
        let driftVsPico = CalibrationMetrics.driftMetrics(
            candidateProbs: picotCover,
            referenceProbs: refContext.probs,
            candidateECE: ece,
            referenceECE: refContext.ece
        )
        // Reference 1 hard gates apply strictly to tokenizer inflation and byte-fallback (B2).
        let tokPassed =
            tokMetrics.inflationRatio <= input.thresholds.maxPLTokenInflationRatio
            && tokMetrics.byteFallbackRate <= input.thresholds.maxPLByteFallbackRate
        return VocabTrimReport(
            variant: input.picotQ8.variant,
            sha256: input.picotQ8.sha256,
            artifactMiB: Double(input.picotQ8.artifactBytes) / bytesPerMiB,
            sampleCount: counts.total,
            plSampleCount: counts.polish,
            enSampleCount: counts.english,
            ece10Bin: ece,
            brierScore: brier,
            plTokenInflationRatio: tokMetrics.inflationRatio,
            plByteFallbackRate: tokMetrics.byteFallbackRate,
            driftVsPico248k: driftVsPico,
            tokenizerGatesPassed: tokPassed
        )
    }

    private static func buildQuantVariantReport(
        variant: QuantBenchmarkEvaluationInput.QuantVariantScores,
        input: QuantBenchmarkEvaluationInput,
        baselines: EvaluatedBaselines
    ) throws(QuantBenchmarkEvaluationError) -> QuantizationVariantReport {
        guard variant.artifactBytes > 0 else {
            throw .invalidArtifactBytes(variant: variant.variant, bytes: variant.artifactBytes)
        }
        let candCover = try extractCoverProbabilities(
            variant: variant.variant,
            optionProbs: variant.optionProbabilities,
            records: input.records
        )
        let ece = CalibrationMetrics.ece10Bin(probabilities: candCover, labels: baselines.labels)
        let brier = CalibrationMetrics.brierScore(
            probabilities: candCover,
            labels: baselines.labels
        )
        let driftVsPicot = CalibrationMetrics.driftMetrics(
            candidateProbs: candCover,
            referenceProbs: baselines.picotCover,
            candidateECE: ece,
            referenceECE: baselines.vocabTrimReport.ece10Bin
        )
        let driftVsPico = CalibrationMetrics.driftMetrics(
            candidateProbs: candCover,
            referenceProbs: baselines.refCover,
            candidateECE: ece,
            referenceECE: baselines.refSummary.ece10Bin
        )
        // Reference 2 hard gates depend solely on drift_vs_picot_q8 (never drift_vs_pico_248k).
        let quantPassed =
            driftVsPicot.flipRateAt070 <= input.thresholds.maxQuantFlipRateAt070
            && driftVsPicot.deltaECE <= input.thresholds.maxQuantDeltaECE
        return QuantizationVariantReport(
            variant: variant.variant,
            quantization: variant.quantization,
            sha256: variant.sha256,
            artifactMiB: Double(variant.artifactBytes) / bytesPerMiB,
            sampleCount: baselines.counts.total,
            plSampleCount: baselines.counts.polish,
            enSampleCount: baselines.counts.english,
            ece10Bin: ece,
            brierScore: brier,
            driftVsPicotQ8: driftVsPicot,
            driftVsPico248k: driftVsPico,
            quantizationGatesPassed: quantPassed
        )
    }

    private static func resolveCalibrationLabels(
        records: [GoldenRecord],
        refCoverProbs: [Double]
    ) -> [Bool] {
        records.indices.map { idx in
            if let explicit = records[idx].referenceLabel {
                return explicit
            }
            return FilterGatePolicy.covers(
                coverProbability: refCoverProbs[idx],
                threshold: FilterGatePolicy.defaultDecisionThreshold
            )
        }
    }

    private static func extractCoverProbabilities(
        variant: String,
        optionProbs: [[Double]],
        records: [GoldenRecord]
    ) throws(QuantBenchmarkEvaluationError) -> [Double] {
        guard optionProbs.count == records.count else {
            throw .probabilityCountMismatch(
                variant: variant,
                expected: records.count,
                actual: optionProbs.count
            )
        }
        var covers: [Double] = []
        covers.reserveCapacity(records.count)
        for (idx, record) in records.enumerated() {
            let probs = optionProbs[idx]
            guard probs.count == record.answers.count else {
                throw .optionCountMismatch(
                    variant: variant,
                    recordID: record.id,
                    expected: record.answers.count,
                    actual: probs.count
                )
            }
            guard probs.allSatisfy({ $0.isFinite && $0 >= 0.0 && $0 <= 1.0 }) else {
                throw .nonFiniteOrOutOfRangeProbability(variant: variant, recordID: record.id)
            }
            covers.append(
                FilterGatePolicy.rawCoverProbability(
                    probabilities: probs,
                    hidingAnswerIndices: record.hidingAnswerIndices
                )
            )
        }
        return covers
    }
}
