import DecisionContract
import Foundation

extension QualificationEvaluator {
    static func evaluateMac(
        metal: DeviceQualificationRecord?,
        cpuRef: DeviceQualificationRecord?
    ) -> ProfileEvalResult {
        guard let metal else {
            return ProfileEvalResult(
                passed: false,
                stoppedForOwnerChoice: true,
                errors: ["macos-decision: missing floor-mac Metal qualification record"],
                maxPeakMiB: nil,
                maxLoadIncrementBytes: nil,
                maxAbsDiffVsCPU: nil
            )
        }
        var errors: [String] = []
        var stopForOwner = false
        let stats = validateCommonRecord(
            metal,
            profile: .macosDecision,
            requiredQuestionCounts: [0, 1, 3, 9],
            capMiB: 730.0,
            errors: &errors
        )
        if metal.buildKind != .macosMetal {
            errors.append("PERF-08: macos-decision shipped build must remain macos_metal")
            stopForOwner = true
        }
        enforcePerf10TypicalLatency(metal, label: "macos-decision", errors: &errors)
        validateMacPressureAndLifecycle(metal, errors: &errors)
        if !validateMacMetalSignals(metal, timedPIDs: stats.seenPIDs, errors: &errors) {
            stopForOwner = true
        }
        return finishMacWithCPUReference(
            metal: metal,
            cpuRef: cpuRef,
            stats: stats,
            stopForOwner: stopForOwner,
            errors: &errors
        )
    }

    private static func finishMacWithCPUReference(
        metal: DeviceQualificationRecord,
        cpuRef: DeviceQualificationRecord?,
        stats: CommonStats,
        stopForOwner: Bool,
        errors: inout [String]
    ) -> ProfileEvalResult {
        var shouldStop = stopForOwner
        guard let cpuRef else {
            errors.append("B2/B9: missing floor-mac CPU reference qualification record")
            return ProfileEvalResult(
                passed: false,
                stoppedForOwnerChoice: true,
                errors: errors,
                maxPeakMiB: stats.maxPeakMiB,
                maxLoadIncrementBytes: stats.maxLoadIncrementBytes,
                maxAbsDiffVsCPU: nil
            )
        }
        var cpuErrors: [String] = []
        let cpuStats = validateCommonRecord(
            cpuRef,
            profile: .macosDecision,
            requiredQuestionCounts: [0, 1, 3, 9],
            capMiB: 730.0,
            errors: &cpuErrors
        )
        errors.append(contentsOf: cpuErrors.map { "cpu_reference: \($0)" })
        if !validateMacCPUReferenceSignals(cpuRef, timedPIDs: cpuStats.seenPIDs, errors: &errors) {
            shouldStop = true
        }
        let (comparisonOK, maxDiff) = compareMacMetalAgainstCPU(
            metal: metal,
            cpuRef: cpuRef,
            errors: &errors
        )
        if !comparisonOK {
            shouldStop = true
        }
        return ProfileEvalResult(
            passed: errors.isEmpty && !shouldStop,
            stoppedForOwnerChoice: shouldStop,
            errors: errors,
            maxPeakMiB: stats.maxPeakMiB,
            maxLoadIncrementBytes: stats.maxLoadIncrementBytes,
            maxAbsDiffVsCPU: maxDiff
        )
    }

    private static func validateMacPressureAndLifecycle(
        _ metal: DeviceQualificationRecord,
        errors: inout [String]
    ) {
        guard let pressure = metal.macMemoryPressure else {
            errors.append(
                "B3: macos-decision missing section 33.13 memory-pressure and wired-memory evidence"
            )
            return
        }
        if pressure.pressureCommand.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            errors.append("B3/33.13: floor-mac pressure_command must be non-empty")
        }
        if !pressure.survivedWithoutKill {
            errors.append("B3/33.13: floor-mac XPC service did not survive memory-pressure probe")
        }
        let invalidPeak =
            !pressure.peakFootprintMiB.isFinite
            || pressure.peakFootprintMiB <= 0.0
            || pressure.peakFootprintMiB > 730.0
        if invalidPeak {
            errors.append(
                "B3/33.13: floor-mac pressure peak \(pressure.peakFootprintMiB) MiB outside (0, 730]"
            )
        }
        validateMacWiredMemory(pressure, errors: &errors)
        if !pressure.metalShaderCompileSucceededInSandbox {
            errors.append("078: Metal shader compilation failed in sandboxed macOS XPC service")
        }
        if !pressure.xpcPersistedAcrossAppexRecycle {
            errors.append(
                "078: macOS persistent XPC service failed to persist across .appex requests"
            )
        }
        if !pressure.warmRestartMaxMS.isFinite || pressure.warmRestartMaxMS >= warmRestartBudgetMS {
            let formatted = String(format: "%.2f", pressure.warmRestartMaxMS)
            errors.append(
                "078: macOS warm shader-cache restart \(formatted) ms >= \(warmRestartBudgetMS) ms"
            )
        }
    }

    private static func validateMacWiredMemory(
        _ pressure: MacMemoryPressureEvidence,
        errors: inout [String]
    ) {
        let wiredValues = [
            pressure.wiredBeforeLoadMiB,
            pressure.wiredAfterFirstItemMiB,
            pressure.wiredAfter200sIdleMiB,
        ]
        if wiredValues.contains(where: { !$0.isFinite || $0 < 0.0 }) {
            errors.append("B3/33.13: floor-mac wired-memory samples must be finite non-negative")
            return
        }
        let steadyWiredDelta = pressure.wiredAfter200sIdleMiB - pressure.wiredBeforeLoadMiB
        if steadyWiredDelta > macSteadyWiredBudgetMiB {
            let formatted = String(format: "%.2f", steadyWiredDelta)
            errors.append(
                "B3/33.13: floor-mac 200s idle wired delta \(formatted) MiB "
                    + "> steady budget \(macSteadyWiredBudgetMiB) MiB"
            )
        }
    }

    private static func validateMacMetalSignals(
        _ metal: DeviceQualificationRecord,
        timedPIDs: Set<Int32>,
        errors: inout [String]
    ) -> Bool {
        var isValid = true
        guard let placement = metal.placementPass else {
            errors.append(
                "B8/B9: missing_gpu_signal: macOS Metal dedicated cb_eval placement pass absent"
            )
            return false
        }
        if !placement.placementProbeEnabled {
            errors.append("B8: macOS Metal placement pass must have placementProbeEnabled=true")
            isValid = false
        }
        if placement.pid <= 0 || timedPIDs.contains(placement.pid) {
            errors.append(
                "B8: probe_case_isolation_violated: Metal placement PID \(placement.pid) "
                    + "must be distinct from timed completions"
            )
            isValid = false
        }
        if !placement.processRole.isQualifying(for: .macosDecision) {
            errors.append("B5/B8: macOS placement pass did not run in sandboxed XPC from .appex")
            isValid = false
        }
        if placement.mulMatMetal == 0 || placement.mulMatCPU > 0 {
            errors.append(
                "B8/B9: missing_gpu_signal: Metal placement had mulMatMetal=\(placement.mulMatMetal), "
                    + "mulMatCPU=\(placement.mulMatCPU) (expected all mul_mat on MTL0)"
            )
            isValid = false
        }
        if (placement.metalDeviceName ?? "").isEmpty {
            errors.append(
                "B8/B9: missing_gpu_signal: Metal device name absent from placement pass"
            )
            isValid = false
        }
        return validateMetalGPUTimeSamples(metal.completions, errors: &errors) && isValid
    }

    private static func validateMetalGPUTimeSamples(
        _ completions: [FreshProcessCompletion],
        errors: inout [String]
    ) -> Bool {
        var isValid = true
        for run in completions {
            guard let decodeMS = run.mtlDecodeGPUTimeMS,
                let idlePre = run.mtlIdlePreGPUTimeMS,
                let idlePost = run.mtlIdlePostGPUTimeMS
            else {
                errors.append(
                    "B8/B9: missing_gpu_signal: run \(run.runIndex) missing MTLCommandBuffer GPU time"
                )
                isValid = false
                continue
            }
            if !(decodeMS > 0.0) || idlePre != 0.0 || idlePost != 0.0 {
                errors.append(
                    "B8/B9: invalid_gpu_signal: run \(run.runIndex) decode=\(decodeMS) ms, "
                        + "idlePre=\(idlePre) ms, idlePost=\(idlePost) ms"
                )
                isValid = false
            }
        }
        return isValid
    }

    private static func validateMacCPUReferenceSignals(
        _ cpuRef: DeviceQualificationRecord,
        timedPIDs: Set<Int32>,
        errors: inout [String]
    ) -> Bool {
        var isValid = true
        if cpuRef.buildKind != .macosCPUReference {
            errors.append("B8: CPU reference buildKind must be macos_cpu_reference")
            isValid = false
        }
        guard let placement = cpuRef.placementPass else {
            errors.append("B8: CPU reference dedicated placement pass absent")
            return false
        }
        if !placement.placementProbeEnabled {
            errors.append("B8: CPU reference placement pass must have placementProbeEnabled=true")
            isValid = false
        }
        if !placement.processRole.isQualifying(for: .macosDecision) {
            errors.append("B5/B8: CPU reference placement pass did not run in sandboxed XPC")
            isValid = false
        }
        if placement.pid <= 0 || timedPIDs.contains(placement.pid) {
            errors.append(
                "B8: probe_case_isolation_violated: CPU reference placement PID \(placement.pid) "
                    + "must be distinct from timed completions"
            )
            isValid = false
        }
        let unexpectedMetal =
            !(placement.metalDeviceName ?? "").isEmpty
            || placement.metalNodes > 0
            || placement.mulMatMetal > 0
            || placement.mulMatCPU == 0
        if unexpectedMetal {
            errors.append(
                "B8: CPU reference placement reported unexpected Metal execution "
                    + "(metalNodes=\(placement.metalNodes), mulMatMetal=\(placement.mulMatMetal), "
                    + "mulMatCPU=\(placement.mulMatCPU))"
            )
            isValid = false
        }
        for run in cpuRef.completions {
            let decodeMS = run.mtlDecodeGPUTimeMS ?? 0.0
            let idlePre = run.mtlIdlePreGPUTimeMS ?? 0.0
            let idlePost = run.mtlIdlePostGPUTimeMS ?? 0.0
            if decodeMS != 0.0 || idlePre != 0.0 || idlePost != 0.0 {
                errors.append(
                    "B8: CPU reference run \(run.runIndex) reported non-zero GPU time "
                        + "(decode=\(decodeMS), pre=\(idlePre), post=\(idlePost))"
                )
                isValid = false
            }
        }
        return isValid
    }

    private static func compareMacMetalAgainstCPU(
        metal: DeviceQualificationRecord,
        cpuRef: DeviceQualificationRecord,
        errors: inout [String]
    ) -> (passed: Bool, maxAbsDiff: Double?) {
        var isValid = true
        let stateKinds = Set(
            metal.completions.flatMap(\.latencyRows)
                .filter { $0.fixtureProfile == "typical" && $0.questionCount > 0 }
                .map(\.stateLengthKind)
        )
        let hasMedian = stateKinds.contains { $0.hasPrefix("median") }
        let hasWindow = stateKinds.contains { $0.hasPrefix("window") }
        if !hasMedian || !hasWindow {
            errors.append(
                "B9: section 30.4 requires both median and window state lengths "
                    + "(got \(stateKinds.sorted()))"
            )
            isValid = false
        }
        for stateKind in stateKinds.sorted() {
            for qCount in [1, 3, 9] {
                let metalP95 = worstTypicalP95(
                    for: metal,
                    stateLengthKind: stateKind,
                    questionCount: qCount
                )
                let cpuP95 = worstTypicalP95(
                    for: cpuRef,
                    stateLengthKind: stateKind,
                    questionCount: qCount
                )
                guard let mVal = metalP95, let cVal = cpuP95 else {
                    errors.append(
                        "B9: missing Metal or CPU reference p95 row for \(stateKind) q=\(qCount)"
                    )
                    isValid = false
                    continue
                }
                if !(mVal < cVal) {
                    errors.append(
                        "B9: metal_not_faster_than_cpu: \(stateKind) q=\(qCount) Metal p95 "
                            + "\(String(format: "%.2f", mVal)) ms >= CPU ref p95 "
                            + "\(String(format: "%.2f", cVal)) ms (stop Mac release; keep Metal)"
                    )
                    isValid = false
                }
            }
        }
        let (probsOK, maxDiff) = compareOptionProbabilities(
            metal: metal,
            cpuRef: cpuRef,
            errors: &errors
        )
        return (isValid && probsOK, maxDiff)
    }

    private static func worstTypicalP95(
        for record: DeviceQualificationRecord,
        stateLengthKind: String,
        questionCount: Int
    ) -> Double? {
        let rows = record.completions.flatMap(\.latencyRows).filter {
            $0.fixtureProfile == "typical"
                && $0.stateLengthKind == stateLengthKind
                && $0.questionCount == questionCount
        }
        return rows.map(\.p95ItemMS).max()
    }

    private static func compareOptionProbabilities(
        metal: DeviceQualificationRecord,
        cpuRef: DeviceQualificationRecord,
        errors: inout [String]
    ) -> (Bool, Double?) {
        guard !metal.completions.isEmpty, metal.completions.count == cpuRef.completions.count else {
            errors.append("B9/MODEL-05: completion count mismatch between Metal and CPU reference")
            return (false, nil)
        }
        var maxDiff = 0.0
        for (runIdx, (mComp, cComp)) in zip(metal.completions, cpuRef.completions).enumerated() {
            let mProbs = mComp.optionProbabilities
            let cProbs = cComp.optionProbabilities
            guard !mProbs.isEmpty, mProbs.count == cProbs.count else {
                errors.append(
                    "B9/MODEL-05: run \(runIdx + 1) missing or mismatched Metal vs CPU probabilities"
                )
                return (false, nil)
            }
            for (promptIdx, (mRow, cRow)) in zip(mProbs, cProbs).enumerated() {
                guard mRow.count == cRow.count, !mRow.isEmpty else {
                    errors.append(
                        "B9/MODEL-05: run \(runIdx + 1) option count mismatch at prompt \(promptIdx)"
                    )
                    return (false, nil)
                }
                for (mProb, cProb) in zip(mRow, cRow) {
                    guard mProb.isFinite && cProb.isFinite else {
                        errors.append(
                            "B9/MODEL-05: run \(runIdx + 1) non-finite probability at \(promptIdx)"
                        )
                        return (false, nil)
                    }
                    maxDiff = max(maxDiff, abs(mProb - cProb))
                }
            }
        }
        if maxDiff > model05Tolerance {
            errors.append(
                "B9/MODEL-05: Metal vs CPU probability diff \(String(format: "%.6f", maxDiff)) "
                    + "exceeds \(model05Tolerance) (stop Mac release for owner choice)"
            )
            return (false, maxDiff)
        }
        return (true, maxDiff)
    }
}
