import DecisionContract
import Foundation

/// Typed verdict emitted by `QualificationEvaluator` (`078`, `B2`–`B9`, `A2`).
public struct QualificationVerdict: Codable, Equatable, Hashable, Sendable {
    public let iosQualified: Bool
    public let macQualified: Bool
    public let macReleaseStoppedForOwnerChoice: Bool
    public let shouldSwitchShippedMacBuild: Bool
    public let iosErrors: [String]
    public let macErrors: [String]
    public let iosMaxPeakMiB: Double?
    public let iosEngineLoadIncrementBytes: UInt64?
    public let macMaxPeakMiB: Double?
    public let macEngineLoadIncrementBytes: UInt64?
    public let macMetalVsCPUMaxAbsDiff: Double?

    public var allQualified: Bool {
        iosQualified && macQualified && !macReleaseStoppedForOwnerChoice
    }
}

/// Pure qualification gate evaluator enforcing `078`, `section 30.4`, `29.8`, and `ADR-0072`.
public enum QualificationEvaluator: Sendable {
    public static let model05Tolerance: Double = 0.01
    public static let requiredConsecutiveFreshPIDs = 3
    public static let perf10LatencyBudgetMS: Double = 5000.0
    public static let warmRestartBudgetMS: Double = 500.0
    public static let macSteadyWiredBudgetMiB: Double = 272.29

    struct ProfileEvalResult {
        let passed: Bool
        let stoppedForOwnerChoice: Bool
        let errors: [String]
        let maxPeakMiB: Double?
        let maxLoadIncrementBytes: UInt64?
        let maxAbsDiffVsCPU: Double?
    }

    struct CommonStats {
        let maxPeakMiB: Double?
        let maxLoadIncrementBytes: UInt64?
        let seenPIDs: Set<Int32>
    }

    struct RunAccumulator {
        let profile: ModelProfileKind
        let requiredQuestionCounts: [Int]
        let capMiB: Double
        var seenPIDs: Set<Int32> = []
        var maxPeakBytes: UInt64 = 0
        var maxLoadInc: UInt64 = 0
        var hasValidPeak = false
        var errors: [String] = []
    }

    public static func evaluate(_ bundle: QualificationSuiteBundle) -> QualificationVerdict {
        let iosOutcome = evaluateIOS(bundle.iosRecord)
        let macOutcome = evaluateMac(
            metal: bundle.macMetalRecord,
            cpuRef: bundle.macCPUReferenceRecord
        )
        return QualificationVerdict(
            iosQualified: iosOutcome.passed,
            macQualified: macOutcome.passed,
            macReleaseStoppedForOwnerChoice: macOutcome.stoppedForOwnerChoice,
            shouldSwitchShippedMacBuild: false,
            iosErrors: iosOutcome.errors,
            macErrors: macOutcome.errors,
            iosMaxPeakMiB: iosOutcome.maxPeakMiB,
            iosEngineLoadIncrementBytes: iosOutcome.maxLoadIncrementBytes,
            macMaxPeakMiB: macOutcome.maxPeakMiB,
            macEngineLoadIncrementBytes: macOutcome.maxLoadIncrementBytes,
            macMetalVsCPUMaxAbsDiff: macOutcome.maxAbsDiffVsCPU
        )
    }

    /// `A2`: verifies no artifact cap or peak handler cap was raised in `contract/profiles.yaml`.
    public static func verifyCapsNotRaised(
        beforeIOSArtifactMiB: UInt64,
        afterIOSArtifactMiB: UInt64,
        beforeMacArtifactMiB: UInt64,
        afterMacArtifactMiB: UInt64,
        beforeIOSPeakCapMiB: Double = 124.0,
        afterIOSPeakCapMiB: Double = 124.0,
        beforeMacPeakCapMiB: Double = 730.0,
        afterMacPeakCapMiB: Double = 730.0
    ) -> [String] {
        var errors: [String] = []
        if afterIOSArtifactMiB > beforeIOSArtifactMiB {
            errors.append(
                "A2: ios-decision model_artifact_mib raised "
                    + "(\(beforeIOSArtifactMiB) -> \(afterIOSArtifactMiB))"
            )
        }
        if afterMacArtifactMiB > beforeMacArtifactMiB {
            errors.append(
                "A2: macos-decision model_artifact_mib raised "
                    + "(\(beforeMacArtifactMiB) -> \(afterMacArtifactMiB))"
            )
        }
        if afterIOSPeakCapMiB > beforeIOSPeakCapMiB {
            errors.append(
                "A2: ios-decision peak cap raised (\(beforeIOSPeakCapMiB) -> \(afterIOSPeakCapMiB))"
            )
        }
        if afterMacPeakCapMiB > beforeMacPeakCapMiB {
            errors.append(
                "A2: macos-decision peak cap raised "
                    + "(\(beforeMacPeakCapMiB) -> \(afterMacPeakCapMiB))"
            )
        }
        return errors
    }

    static func evaluateIOS(_ record: DeviceQualificationRecord?) -> ProfileEvalResult {
        guard let record else {
            return ProfileEvalResult(
                passed: false,
                stoppedForOwnerChoice: false,
                errors: [
                    "ios-decision: missing floor-mobile qualification record (device unavailable)"
                ],
                maxPeakMiB: nil,
                maxLoadIncrementBytes: nil,
                maxAbsDiffVsCPU: nil
            )
        }
        var errors: [String] = []
        let stats = validateCommonRecord(
            record,
            profile: .iosDecision,
            requiredQuestionCounts: [0, 1, 3],
            capMiB: 124.0,
            errors: &errors
        )
        if record.buildKind != .iosCPUBLAS {
            errors.append("PERF-08: ios-decision must use ios_cpu_blas build")
        }
        enforcePerf10TypicalLatency(record, label: "ios-decision", errors: &errors)
        return ProfileEvalResult(
            passed: errors.isEmpty,
            stoppedForOwnerChoice: false,
            errors: errors,
            maxPeakMiB: stats.maxPeakMiB,
            maxLoadIncrementBytes: stats.maxLoadIncrementBytes,
            maxAbsDiffVsCPU: nil
        )
    }

    static func validateCommonRecord(
        _ record: DeviceQualificationRecord,
        profile: ModelProfileKind,
        requiredQuestionCounts: [Int],
        capMiB: Double,
        errors: inout [String]
    ) -> CommonStats {
        if record.profile != profile.rawValue {
            errors.append(
                "B2: record profile '\(record.profile)' does not match expected '\(profile.rawValue)'"
            )
        }
        if record.memoryUnit != "MiB" {
            errors.append("ADR-0072: record memory_unit must be 'MiB' (got '\(record.memoryUnit)')")
        }
        if !record.capMiB.isFinite || record.capMiB > capMiB {
            errors.append("A2: record cap_mib \(record.capMiB) exceeds hard cap \(capMiB)")
        }
        if record.completions.count < requiredConsecutiveFreshPIDs {
            errors.append(
                "B2: expected at least \(requiredConsecutiveFreshPIDs) consecutive fresh-PID "
                    + "completions (got \(record.completions.count))"
            )
        }

        var acc = RunAccumulator(
            profile: profile,
            requiredQuestionCounts: requiredQuestionCounts,
            capMiB: capMiB
        )
        for run in record.completions {
            validateSingleCompletion(run, accumulator: &acc)
        }
        errors.append(contentsOf: acc.errors)
        validateTokenizerAndReuse(record, errors: &errors)
        return CommonStats(
            maxPeakMiB: acc.hasValidPeak ? MiB(bytes: acc.maxPeakBytes).rawValue : nil,
            maxLoadIncrementBytes: acc.hasValidPeak ? acc.maxLoadInc : nil,
            seenPIDs: acc.seenPIDs
        )
    }

    private static func validateSingleCompletion(
        _ run: FreshProcessCompletion,
        accumulator: inout RunAccumulator
    ) {
        if !run.processRole.isQualifying(for: accumulator.profile) {
            accumulator.errors.append(
                "B5: non_extension_process_rejected: run \(run.runIndex) ran in "
                    + "'\(run.processRole.rawValue)' instead of extension handler for "
                    + accumulator.profile.rawValue
            )
        }
        if run.placementProbeEnabled {
            accumulator.errors.append(
                "B8: probe_case_isolation_violated: run \(run.runIndex) carries "
                    + "placement_probe_enabled=true inside timed/footprint/agreement completions"
            )
        }
        if let stop = run.stopCondition {
            accumulator.errors.append(
                "B4: stop_condition_failed: run \(run.runIndex) hit '\(stop.rawValue)'"
            )
        }
        if run.retryCount > 0 {
            accumulator.errors.append(
                "B4: forbidden_retry: run \(run.runIndex) recorded retry_count=\(run.retryCount)"
            )
        }
        if run.pid <= 0 {
            accumulator.errors.append(
                "B2: invalid non-positive PID \(run.pid) in run \(run.runIndex)"
            )
        } else if !accumulator.seenPIDs.insert(run.pid).inserted {
            accumulator.errors.append("B2: duplicate PID \(run.pid) across fresh-process runs")
        }
        validateCompletionPeakAndRows(run, accumulator: &accumulator)
    }

    private static func validateCompletionPeakAndRows(
        _ run: FreshProcessCompletion,
        accumulator: inout RunAccumulator
    ) {
        guard let peakBytes = run.peakFootprintBytes, peakBytes > 0 else {
            accumulator.errors.append(
                "B4: missing_kernel_record: run \(run.runIndex) has nil/zero kernel peak"
            )
            return
        }
        let peakMiB = MiB(bytes: peakBytes).rawValue
        if peakMiB > accumulator.capMiB {
            accumulator.errors.append(
                "B4: cap_breach: run \(run.runIndex) peak \(String(format: "%.2f", peakMiB)) MiB "
                    + "> cap \(accumulator.capMiB) MiB"
            )
        }
        accumulator.hasValidPeak = true
        accumulator.maxPeakBytes = max(accumulator.maxPeakBytes, peakBytes)
        if peakBytes > run.idleBaselineBytes {
            accumulator.maxLoadInc = max(accumulator.maxLoadInc, peakBytes - run.idleBaselineBytes)
        }
        validateCompletionLatencyRows(
            run,
            requiredQuestionCounts: accumulator.requiredQuestionCounts,
            errors: &accumulator.errors
        )
    }
}

extension QualificationEvaluator {
    static func validateCompletionLatencyRows(
        _ run: FreshProcessCompletion,
        requiredQuestionCounts: [Int],
        errors: inout [String]
    ) {
        if run.steps.isEmpty {
            errors.append("B3: run \(run.runIndex) missing step-by-step footprint samples")
        }
        for row in run.latencyRows {
            if row.placementProbeEnabled {
                errors.append(
                    "B8: probe_case_isolation_violated: latency row q=\(row.questionCount) "
                        + "came from a probe case"
                )
            }
            let values = [
                row.p50ItemMS, row.p95ItemMS, row.prefillP50MS,
                row.prefillP95MS, row.perQuestionP50MS, row.perQuestionP95MS,
            ]
            if values.contains(where: { !$0.isFinite || $0 < 0.0 }) {
                errors.append(
                    "B3: non-finite or negative latency in run \(run.runIndex) "
                        + "(\(row.fixtureProfile) \(row.stateLengthKind) q=\(row.questionCount))"
                )
            }
        }
        let typicalCounts = Set(
            run.latencyRows
                .filter { $0.fixtureProfile == "typical" }
                .map(\.questionCount)
        )
        for qCount in requiredQuestionCounts where !typicalCounts.contains(qCount) {
            errors.append(
                "B3: run \(run.runIndex) missing typical latency row for \(qCount) question(s)"
            )
        }
    }

    static func enforcePerf10TypicalLatency(
        _ record: DeviceQualificationRecord,
        label: String,
        errors: inout [String]
    ) {
        for run in record.completions {
            for row in run.latencyRows where row.fixtureProfile == "typical" {
                if !row.p95ItemMS.isFinite || row.p95ItemMS > perf10LatencyBudgetMS {
                    let formatted = String(format: "%.2f", row.p95ItemMS)
                    errors.append(
                        "PERF-10: \(label) run \(run.runIndex) \(row.stateLengthKind) "
                            + "q=\(row.questionCount) typical p95 \(formatted) ms "
                            + "> \(perf10LatencyBudgetMS) ms"
                    )
                }
            }
        }
    }

    static func validateTokenizerAndReuse(
        _ record: DeviceQualificationRecord,
        errors: inout [String]
    ) {
        let tok = record.tokenizerEvidence
        if tok.checkedRowCount <= 0 || !tok.allTokenIDsMatchedReference {
            errors.append("B3/TOK-01: device tokenizer rows missing or mismatched reference")
        }
        if !tok.digestMismatchRefused {
            errors.append(
                "B6: device extension handler did not prove tokenizer digest mismatch refusal"
            )
        }
        let reuse = record.stateReuseEvidence
        let reuseBad =
            reuse.comparedPromptCount <= 0
            || !reuse.allFinite
            || !reuse.maxAbsProbabilityDiff.isFinite
            || reuse.maxAbsProbabilityDiff > model05Tolerance
        if reuseBad {
            let diff = String(format: "%.6f", reuse.maxAbsProbabilityDiff)
            errors.append(
                "B7/MODEL-05: state-reuse agreement failed "
                    + "(max_abs_diff=\(diff), limit=\(model05Tolerance))"
            )
        }
    }
}
