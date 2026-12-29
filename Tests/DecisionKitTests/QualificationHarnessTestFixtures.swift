import DecisionContract
import Foundation
import QualificationHarness

/// Shared fixture builders for `QualificationHarnessBehaviorTests` (`078-bdd`).
enum QualificationTestFixtures {
    struct CompletionSpec {
        let runIndex: Int
        let pid: Int32
        let role: QualificationProcessRole
        let questionCounts: [Int]
        let peakBytes: UInt64?
        let kernelLimitBytes: UInt64
        var latencyScale: Double = 1.0
        var stopCondition: QualificationStopCondition?
        var retryCount: Int = 0
        var mtlDecodeMS: Double?
        var mtlIdlePreMS: Double?
        var mtlIdlePostMS: Double?
        var probs: [[Double]] = [[0.1, 0.85, 0.05]]
    }

    static func makeValidTSVRow(index: Int) -> String {
        let prefix = "row-\(index)\tpl\tmedian\tchoice\tNeutralny wpis \(index)"
        let suffix = "\tPytanie \(index)?\tTak|Nie|Niejasne\t96\t3\t0.10,0.85,0.05\t1.0\tok"
        return prefix + suffix
    }

    static func makePassingBundle() -> QualificationSuiteBundle {
        QualificationSuiteBundle(
            iosRecord: makePassingIOSRecord(),
            macMetalRecord: makePassingMacMetalRecord(),
            macCPUReferenceRecord: makePassingMacCPURecord()
        )
    }

    static func makePassingIOSRecord(
        tokenizerEvidence: DeviceTokenizerEvidence? = nil,
        stateReuseEvidence: DeviceStateReuseEvidence? = nil
    ) -> DeviceQualificationRecord {
        DeviceQualificationRecord(
            profile: "ios-decision",
            buildKind: .iosCPUBLAS,
            deviceClass: "floor-mobile",
            hardwareModel: "iPad15,3",
            osVersion: "27.2.1",
            osBuild: "24B156",
            capMiB: 124.0,
            kernelLimitMiB: 180.0,
            nCtx: 1024,
            nBatch: 512,
            nUbatch: 64,
            nThreads: 4,
            nSeqMax: 2,
            nOutputsMax: 2,
            stateReuse: "sequence_copy",
            completions: (1...3).map { idx in
                makeCompletion(
                    CompletionSpec(
                        runIndex: idx,
                        pid: Int32(3000 + idx),
                        role: .safariWebExtensionHandler,
                        questionCounts: [0, 1, 3],
                        peakBytes: 108 * 1_048_576,
                        kernelLimitBytes: 180 * 1_048_576
                    )
                )
            },
            tokenizerEvidence: tokenizerEvidence ?? defaultTokenizerEvidence(),
            stateReuseEvidence: stateReuseEvidence ?? defaultIOSStateReuseEvidence()
        )
    }

    static func makePassingMacMetalRecord(
        latencyScale: Double = 1.0,
        probOffset: Double = 0.001,
        includePlacement: Bool = true
    ) -> DeviceQualificationRecord {
        let completions = (1...3).map { idx in
            makeCompletion(
                CompletionSpec(
                    runIndex: idx,
                    pid: Int32(4000 + idx),
                    role: .macosPersistentXPCFromAppex,
                    questionCounts: [0, 1, 3, 9],
                    peakBytes: 225 * 1_048_576,
                    kernelLimitBytes: 1000 * 1_048_576,
                    latencyScale: latencyScale,
                    mtlDecodeMS: 215.0,
                    mtlIdlePreMS: 0.0,
                    mtlIdlePostMS: 0.0,
                    probs: [[0.10 + probOffset, 0.85 - probOffset, 0.05]]
                )
            )
        }
        return DeviceQualificationRecord(
            profile: "macos-decision",
            buildKind: .macosMetal,
            deviceClass: "floor-mac",
            hardwareModel: "Mac16,12",
            osVersion: "26.5.2",
            osBuild: "25F84",
            capMiB: 730.0,
            kernelLimitMiB: 1000.0,
            nCtx: 2048,
            nBatch: 512,
            nUbatch: 128,
            nThreads: 4,
            nSeqMax: 2,
            nOutputsMax: 2,
            stateReuse: "sequence_copy",
            completions: completions,
            placementPass: includePlacement ? defaultMetalPlacement() : nil,
            tokenizerEvidence: defaultTokenizerEvidence(),
            stateReuseEvidence: defaultMacStateReuseEvidence(),
            macMemoryPressure: defaultMacPressureEvidence()
        )
    }

    static func makePassingMacCPURecord(latencyScale: Double = 3.0) -> DeviceQualificationRecord {
        let completions = (1...3).map { idx in
            makeCompletion(
                CompletionSpec(
                    runIndex: idx,
                    pid: Int32(5000 + idx),
                    role: .macosPersistentXPCFromAppex,
                    questionCounts: [0, 1, 3, 9],
                    peakBytes: 185 * 1_048_576,
                    kernelLimitBytes: 1000 * 1_048_576,
                    latencyScale: latencyScale,
                    mtlDecodeMS: 0.0,
                    mtlIdlePreMS: 0.0,
                    mtlIdlePostMS: 0.0,
                    probs: [[0.10, 0.85, 0.05]]
                )
            )
        }
        return DeviceQualificationRecord(
            profile: "macos-decision",
            buildKind: .macosCPUReference,
            deviceClass: "floor-mac",
            hardwareModel: "Mac16,12",
            osVersion: "26.5.2",
            osBuild: "25F84",
            capMiB: 730.0,
            kernelLimitMiB: 1000.0,
            nCtx: 2048,
            nBatch: 512,
            nUbatch: 128,
            nThreads: 4,
            nSeqMax: 2,
            nOutputsMax: 2,
            stateReuse: "sequence_copy",
            completions: completions,
            placementPass: DedicatedPlacementPass(
                pid: 5999,
                processRole: .macosPersistentXPCFromAppex,
                placementProbeEnabled: true,
                metalDeviceName: nil,
                totalNodes: 1461,
                metalNodes: 0,
                cpuNodes: 1461,
                mulMatMetal: 0,
                mulMatCPU: 199
            ),
            tokenizerEvidence: defaultTokenizerEvidence(),
            stateReuseEvidence: defaultMacStateReuseEvidence()
        )
    }

    static func makeCompletion(_ spec: CompletionSpec) -> FreshProcessCompletion {
        var rows: [QuestionCountLatencyRow] = []
        for stateKind in ["median_pl", "window_pl"] {
            let stateFactor = stateKind == "window_pl" ? 1.35 : 1.0
            for qCount in spec.questionCounts {
                let base = (120.0 + Double(qCount) * 45.0) * spec.latencyScale * stateFactor
                rows.append(
                    QuestionCountLatencyRow(
                        questionCount: qCount,
                        fixtureProfile: "typical",
                        stateLengthKind: stateKind,
                        p50ItemMS: base,
                        p95ItemMS: base * 1.05,
                        prefillP50MS: 120.0 * spec.latencyScale * stateFactor,
                        prefillP95MS: 125.0 * spec.latencyScale * stateFactor,
                        perQuestionP50MS: 45.0 * spec.latencyScale,
                        perQuestionP95MS: 48.0 * spec.latencyScale,
                        placementProbeEnabled: false
                    )
                )
            }
        }
        return FreshProcessCompletion(
            runIndex: spec.runIndex,
            pid: spec.pid,
            processRole: spec.role,
            placementProbeEnabled: false,
            idleBaselineBytes: 4 * 1_048_576,
            peakFootprintBytes: spec.peakBytes,
            kernelLimitBytes: spec.kernelLimitBytes,
            loadMS: 220.0,
            steps: [
                StepFootprintSample(
                    step: "after_decode_peak",
                    physFootprintBytes: spec.peakBytes ?? 0,
                    physFootprintPeakBytes: spec.peakBytes ?? 0,
                    physFootprintMiB: Double(spec.peakBytes ?? 0) / 1_048_576.0,
                    physFootprintPeakMiB: Double(spec.peakBytes ?? 0) / 1_048_576.0,
                    majorPageFaults: 0,
                    pageins: 0
                )
            ],
            latencyRows: rows,
            stopCondition: spec.stopCondition,
            retryCount: spec.retryCount,
            mtlDecodeGPUTimeMS: spec.mtlDecodeMS,
            mtlIdlePreGPUTimeMS: spec.mtlIdlePreMS,
            mtlIdlePostGPUTimeMS: spec.mtlIdlePostMS,
            optionProbabilities: spec.probs
        )
    }

    static func replaceCompletions(
        _ record: DeviceQualificationRecord,
        _ completions: [FreshProcessCompletion]
    ) -> DeviceQualificationRecord {
        DeviceQualificationRecord(
            profile: record.profile,
            buildKind: record.buildKind,
            deviceClass: record.deviceClass,
            hardwareModel: record.hardwareModel,
            osVersion: record.osVersion,
            osBuild: record.osBuild,
            capMiB: record.capMiB,
            kernelLimitMiB: record.kernelLimitMiB,
            nCtx: record.nCtx,
            nBatch: record.nBatch,
            nUbatch: record.nUbatch,
            nThreads: record.nThreads,
            nSeqMax: record.nSeqMax,
            nOutputsMax: record.nOutputsMax,
            stateReuse: record.stateReuse,
            completions: completions,
            placementPass: record.placementPass,
            tokenizerEvidence: record.tokenizerEvidence,
            stateReuseEvidence: record.stateReuseEvidence,
            macMemoryPressure: record.macMemoryPressure
        )
    }
}

extension QualificationTestFixtures {
    static func defaultTokenizerEvidence() -> DeviceTokenizerEvidence {
        DeviceTokenizerEvidence(
            checkedRowCount: 5,
            allTokenIDsMatchedReference: true,
            digestMismatchRefused: true,
            refusalReason: "tokenizerDigestMismatch"
        )
    }

    static func defaultIOSStateReuseEvidence() -> DeviceStateReuseEvidence {
        DeviceStateReuseEvidence(
            mode: "sequence_copy",
            comparedPromptCount: 6,
            maxAbsProbabilityDiff: 0.0021,
            allFinite: true
        )
    }

    static func defaultMacStateReuseEvidence() -> DeviceStateReuseEvidence {
        DeviceStateReuseEvidence(
            mode: "sequence_copy",
            comparedPromptCount: 6,
            maxAbsProbabilityDiff: 0.0,
            allFinite: true
        )
    }

    static func defaultMetalPlacement() -> DedicatedPlacementPass {
        DedicatedPlacementPass(
            pid: 4999,
            processRole: .macosPersistentXPCFromAppex,
            placementProbeEnabled: true,
            metalDeviceName: "Apple M4",
            totalNodes: 1461,
            metalNodes: 1459,
            cpuNodes: 2,
            mulMatMetal: 199,
            mulMatCPU: 0
        )
    }

    static func defaultMacPressureEvidence() -> MacMemoryPressureEvidence {
        MacMemoryPressureEvidence(
            pressureCommand: "memory_pressure -S -l warn",
            survivedWithoutKill: true,
            peakFootprintMiB: 225.0,
            wiredBeforeLoadMiB: 2530.0,
            wiredAfterFirstItemMiB: 2560.0,
            wiredAfter200sIdleMiB: 2528.0,
            xpcPersistedAcrossAppexRecycle: true,
            warmRestartMaxMS: 279.0,
            metalShaderCompileSucceededInSandbox: true
        )
    }
}
