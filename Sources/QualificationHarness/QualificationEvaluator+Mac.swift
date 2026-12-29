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
        validateMacPressureAndLifecycle(metal, errors: &errors)
        if !validateMacMetalSignals(metal, errors: &errors) {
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
        _ = validateCommonRecord(
            cpuRef,
            profile: .macosDecision,
            requiredQuestionCounts: [0, 1, 3, 9],
            capMiB: 730.0,
            errors: &cpuErrors
        )
        errors.append(contentsOf: cpuErrors.map { "cpu_reference: \($0)" })
        if !validateMacCPUReferenceSignals(cpuRef, errors: &errors) {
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
        if !pressure.survivedWithoutKill {
            errors.append("B3/33.13: floor-mac XPC service did not survive memory-pressure probe")
        }
        if !pressure.metalShaderCompileSucceededInSandbox {
            errors.append("078: Metal shader compilation failed in sandboxed macOS XPC service")
        }
        if !pressure.xpcPersistedAcrossAppexRecycle {
            errors.append(
                "078: macOS persistent XPC service failed to persist across .appex recycle"
            )
        }
        if pressure.warmRestartMaxMS >= warmRestartBudgetMS {
            let formatted = String(format: "%.2f", pressure.warmRestartMaxMS)
            errors.append(
                "078: macOS warm shader-cache restart \(formatted) ms >= \(warmRestartBudgetMS) ms"
            )
        }
    }

    private static func validateMacMetalSignals(
        _ metal: DeviceQualificationRecord,
        errors: inout [String]
    ) -> Bool {
        var isValid = true
        guard let placement = metal.placementPass else {
            errors.append(
                "B8/B9: missing_gpu_signal: macOS Metal dedicated cb_eval placement pass absent"
            )
            return false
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
        for run in metal.completions {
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
        errors: inout [String]
    ) -> Bool {
        var isValid = true
        guard let placement = cpuRef.placementPass else {
            errors.append("B8: CPU reference dedicated placement pass absent")
            return false
        }
        if placement.metalNodes > 0 || placement.mulMatMetal > 0 || placement.mulMatCPU == 0 {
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
        for qCount in [1, 3, 9] {
            let metalP95 = worstTypicalP95(for: metal, questionCount: qCount)
            let cpuP95 = worstTypicalP95(for: cpuRef, questionCount: qCount)
            guard let mVal = metalP95, let cVal = cpuP95 else {
                errors.append("B9: missing Metal or CPU reference p95 row for q=\(qCount)")
                isValid = false
                continue
            }
            if !(mVal < cVal) {
                errors.append(
                    "B9: metal_not_faster_than_cpu: q=\(qCount) Metal p95 "
                        + "\(String(format: "%.2f", mVal)) ms >= CPU ref p95 "
                        + "\(String(format: "%.2f", cVal)) ms (stop Mac release; keep Metal)"
                )
                isValid = false
            }
            if mVal > perf10LatencyBudgetMS {
                errors.append(
                    "PERF-10: Metal q=\(qCount) typical p95 \(String(format: "%.2f", mVal)) ms "
                        + "> \(perf10LatencyBudgetMS) ms"
                )
                isValid = false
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
        questionCount: Int
    ) -> Double? {
        let rows = record.completions.flatMap(\.latencyRows).filter {
            $0.fixtureProfile == "typical" && $0.questionCount == questionCount
        }
        return rows.map(\.p95ItemMS).max()
    }

    private static func compareOptionProbabilities(
        metal: DeviceQualificationRecord,
        cpuRef: DeviceQualificationRecord,
        errors: inout [String]
    ) -> (Bool, Double?) {
        guard let metalFirst = metal.completions.first?.optionProbabilities,
            let cpuFirst = cpuRef.completions.first?.optionProbabilities,
            !metalFirst.isEmpty,
            metalFirst.count == cpuFirst.count
        else {
            errors.append(
                "B9/MODEL-05: missing or mismatched Mac Metal vs CPU option probabilities"
            )
            return (false, nil)
        }
        var maxDiff = 0.0
        for (idx, (mRow, cRow)) in zip(metalFirst, cpuFirst).enumerated() {
            guard mRow.count == cRow.count, !mRow.isEmpty else {
                errors.append("B9/MODEL-05: option count mismatch at prompt \(idx)")
                return (false, nil)
            }
            for (mProb, cProb) in zip(mRow, cRow) {
                guard mProb.isFinite && cProb.isFinite else {
                    errors.append("B9/MODEL-05: non-finite option probability at prompt \(idx)")
                    return (false, nil)
                }
                maxDiff = max(maxDiff, abs(mProb - cProb))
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
