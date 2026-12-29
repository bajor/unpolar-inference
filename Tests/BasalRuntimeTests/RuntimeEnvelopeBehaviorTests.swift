import BasalRuntime
import DecisionContract
import Foundation
import RuntimeExperiments
import Testing

extension Tag {
    @Tag static var task069: Self
    @Tag static var reqEfficiency: Self
}

private final class FakeLlamaBackendBoundary: LlamaBackendBoundary, @unchecked Sendable {
    let backends: [RegisteredBackendInfo]
    private(set) var loadCallCount = 0

    init(backends: [RegisteredBackendInfo]) {
        self.backends = backends
    }

    func registeredBackends() -> [RegisteredBackendInfo] {
        backends
    }

    func loadModel(
        at path: String,
        settings: RuntimeSettings,
        deadline: MonotonicDeadline?
    ) throws -> LoadedModelHandle {
        loadCallCount += 1
        throw RuntimeLoadError.modelLoadFailed(path: path, cancelledByDeadline: false)
    }

    func freeModel(_ handle: LoadedModelHandle) {}
}

private enum RuntimeEnvelopeTestFixtures {
    static let iosArm64Digest = PureSHA256.hashUTF8("fixture-ios-arm64-slice")
    static let iosSimDigest = PureSHA256.hashUTF8("fixture-ios-sim-slice")
    static let macArm64Digest = PureSHA256.hashUTF8("fixture-macos-arm64-slice")

    static func validIOSEnvelope(
        loadMode: String = "mmap",
        useExtraBufts: Bool = false,
        kvUnified: Bool = true,
        flashAttnType: String = "disabled",
        lazyMode: String = "off",
        nRsSeq: Int = 0,
        nSeqMax: Int? = 2,
        nOutputsMax: Int? = 2
    ) -> RuntimeEnvelope {
        RuntimeEnvelope(
            runtime: "llama.cpp",
            runtimeVersion: "b12110",
            buildBinarySHA256: [
                "ios-arm64": iosArm64Digest,
                "ios-arm64-simulator": iosSimDigest,
            ],
            backend: .cpu,
            metal: .forbidden,
            gpuOffload: nil,
            loadMode: loadMode,
            useExtraBufts: useExtraBufts,
            kvUnified: kvUnified,
            flashAttnType: flashAttnType,
            lazyMode: lazyMode,
            sequencesPerDecode: 1,
            nRsSeq: nRsSeq,
            nSeqMax: nSeqMax,
            nCtx: 1024,
            nBatch: 512,
            nUbatch: 64,
            nOutputsMax: nOutputsMax,
            nThreads: 4,
            stateReuse: .sequenceCopy
        )
    }

    static func validMacOSEnvelope(
        devices: [String]? = ["metal"],
        nGPULayers: Int = -1,
        offloadKQV: Bool = true,
        opOffload: Bool = true
    ) -> RuntimeEnvelope {
        RuntimeEnvelope(
            runtime: "llama.cpp",
            runtimeVersion: "b12110",
            buildBinarySHA256: ["macos-arm64": macArm64Digest],
            backend: .metal,
            metal: .required,
            gpuOffload: GPUOffloadEnvelope(
                devices: devices,
                nGPULayers: nGPULayers,
                splitMode: "none",
                mainGPU: 0,
                offloadKQV: offloadKQV,
                opOffload: opOffload
            ),
            loadMode: "mmap",
            useExtraBufts: false,
            kvUnified: true,
            flashAttnType: "disabled",
            lazyMode: "off",
            sequencesPerDecode: 1,
            nRsSeq: 0,
            nSeqMax: 2,
            nCtx: 2048,
            nBatch: 512,
            nUbatch: 128,
            nOutputsMax: 2,
            nThreads: 4,
            stateReuse: .sequenceCopy
        )
    }
}

@Suite("069 Runtime settings validation checks (B2-B6)", .tags(.task069))
struct RuntimeSettingsBehaviorTests {
    @Test(
        "@task-069 @REQ-EFFICIENCY B2 refuses forbidden load_mode, extra_bufts, n_rs_seq, outputs",
        .tags(.reqEfficiency)
    )
    func refusesForbiddenFixedEnvelopeFlags() {
        let cases: [(RuntimeEnvelope, RuntimeSettingsViolation)] = [
            (
                RuntimeEnvelopeTestFixtures.validIOSEnvelope(loadMode: "none"),
                .invalidLoadMode("none")
            ),
            (
                RuntimeEnvelopeTestFixtures.validIOSEnvelope(useExtraBufts: true),
                .extraBuftsForbidden
            ),
            (
                RuntimeEnvelopeTestFixtures.validIOSEnvelope(nRsSeq: 1),
                .invalidRecurrentStateSnapshots(1)
            ),
            (
                RuntimeEnvelopeTestFixtures.validIOSEnvelope(nSeqMax: 2, nOutputsMax: 1),
                .outputsMaxBelowSeqMax(outputsMax: 1, seqMax: 2)
            ),
            (
                RuntimeEnvelopeTestFixtures.validIOSEnvelope(flashAttnType: "auto"),
                .invalidFlashAttnType("auto")
            ),
            (
                RuntimeEnvelopeTestFixtures.validIOSEnvelope(lazyMode: "auto"),
                .invalidLazyMode("auto")
            ),
            (
                RuntimeEnvelopeTestFixtures.validIOSEnvelope(kvUnified: false),
                .kvUnifiedRequired
            ),
        ]
        for (envelope, expected) in cases {
            #expect(throws: expected) {
                try RuntimeSettings.build(for: .iosDecision, slice: .iosArm64, envelope: envelope)
            }
        }
    }

    @Test(
        "@task-069 @REQ-EFFICIENCY B3 refuses multi-sequence decode and out-of-envelope shapes",
        .tags(.reqEfficiency)
    )
    func refusesMultiSequenceDecodeAndOutOfEnvelopeShapeOrThreads() {
        let envelope = RuntimeEnvelopeTestFixtures.validIOSEnvelope()
        let cases: [(RuntimeShapeRequest, RuntimeSettingsViolation)] = [
            (RuntimeShapeRequest(sequencesPerDecode: 2), .invalidSequencesPerDecode(2)),
            (
                RuntimeShapeRequest(nUbatch: 128),
                .shapeOutsideEnvelope(field: "n_ubatch", requested: 128, allowed: 64)
            ),
            (
                RuntimeShapeRequest(nCtx: 2048),
                .shapeOutsideEnvelope(field: "n_ctx", requested: 2048, allowed: 1024)
            ),
            (
                RuntimeShapeRequest(nThreads: 8),
                .threadCountOutsideEnvelope(requested: 8, allowed: 4)
            ),
        ]
        for (request, expected) in cases {
            #expect(throws: expected) {
                try RuntimeSettings.build(
                    for: .iosDecision,
                    slice: .iosArm64,
                    envelope: envelope,
                    requestedShape: request
                )
            }
        }
    }

    @Test(
        "@task-069 @REQ-EFFICIENCY B4 refuses binary whose digest differs from contract",
        .tags(.reqEfficiency)
    )
    func refusesMismatchedBinaryDigest() {
        let envelope = RuntimeEnvelopeTestFixtures.validMacOSEnvelope()
        let tampered = PureSHA256.hashUTF8("tampered-macos-binary")
        #expect(
            throws: RuntimeSettingsViolation.binaryDigestMismatch(
                slice: .macosArm64,
                expected: RuntimeEnvelopeTestFixtures.macArm64Digest,
                actual: tampered
            )
        ) {
            try RuntimeSettings.build(
                for: .macosDecision,
                slice: .macosArm64,
                envelope: envelope,
                actualBinarySHA256: tampered
            )
        }
    }

    @Test("@task-069 B5 valid envelope builds matching RuntimeSettings for each profile")
    func validEnvelopeBuildsExactRuntimeSettingsForBothProfiles() throws {
        let ios = try RuntimeSettings.build(
            for: .iosDecision,
            slice: .iosArm64,
            envelope: RuntimeEnvelopeTestFixtures.validIOSEnvelope(),
            actualBinarySHA256: RuntimeEnvelopeTestFixtures.iosArm64Digest
        )
        #expect(ios.loadMode == .mmap && !ios.useExtraBufts && ios.kvUnified)
        #expect(ios.flashAttnType == .disabled && ios.lazyMode == .off)
        #expect(ios.nCtx == 1024 && ios.nBatch == 512 && ios.nUbatch == 64)
        #expect(ios.nSeqMax == 2 && ios.nOutputsMax == 2 && ios.nRsSeq == 0)
        #expect(ios.nThreads == 4 && ios.sequencesPerDecode == 1 && ios.gpuOffload == nil)

        let mac = try RuntimeSettings.build(
            for: .macosDecision,
            slice: .macosArm64,
            envelope: RuntimeEnvelopeTestFixtures.validMacOSEnvelope(),
            actualBinarySHA256: RuntimeEnvelopeTestFixtures.macArm64Digest
        )
        let offload = try #require(mac.gpuOffload)
        #expect(mac.nCtx == 2048 && mac.nUbatch == 128)
        #expect(offload.devices == ["metal"] && offload.nGPULayers == -1)
        #expect(offload.splitMode == .none && offload.mainGPU == 0)
        #expect(offload.offloadKQV && offload.opOffload)

        let qualifiedIOS = try RuntimeSettings.build(
            for: .iosDecision,
            slice: .iosArm64,
            envelope: ProfileContractSpec.defaultR1Spec(for: .iosDecision).envelope,
            actualBinarySHA256: ProfileContractSpec.pinnedIOSArm64BinarySHA256
        )
        #expect(qualifiedIOS.nCtx == 1024 && qualifiedIOS.nUbatch == 64)
        #expect(qualifiedIOS.nSeqMax == 2 && qualifiedIOS.nOutputsMax == 2)
        #expect(qualifiedIOS.nThreads == 4 && qualifiedIOS.stateReuse == .sequenceCopy)

        let qualifiedMac = try RuntimeSettings.build(
            for: .macosDecision,
            slice: .macosArm64,
            envelope: ProfileContractSpec.defaultR1Spec(for: .macosDecision).envelope,
            actualBinarySHA256: ProfileContractSpec.pinnedMacOSArm64BinarySHA256
        )
        #expect(qualifiedMac.nCtx == 2048 && qualifiedMac.nUbatch == 128)
        #expect(qualifiedMac.nSeqMax == 2 && qualifiedMac.nOutputsMax == 2)
        #expect(qualifiedMac.nThreads == 4 && qualifiedMac.stateReuse == .sequenceCopy)
    }

    private func preQualificationMacOSEnvelope() -> RuntimeEnvelope {
        let baseMac = ProfileContractSpec.defaultR1Spec(for: .macosDecision).envelope
        return RuntimeEnvelope(
            runtime: baseMac.runtime,
            runtimeVersion: baseMac.runtimeVersion,
            buildBinarySHA256: baseMac.buildBinarySHA256,
            backend: baseMac.backend,
            metal: baseMac.metal,
            gpuOffload: baseMac.gpuOffload,
            loadMode: baseMac.loadMode,
            useExtraBufts: baseMac.useExtraBufts,
            kvUnified: baseMac.kvUnified,
            flashAttnType: baseMac.flashAttnType,
            lazyMode: baseMac.lazyMode,
            sequencesPerDecode: baseMac.sequencesPerDecode,
            nRsSeq: baseMac.nRsSeq,
            nSeqMax: nil,
            nCtx: nil,
            nBatch: nil,
            nUbatch: nil,
            nOutputsMax: nil,
            nThreads: nil,
            stateReuse: nil
        )
    }

    @Test("@task-069 B5 ExperimentalEnvelopeOverride honors pre-qualification and experiment flag")
    func experimentalOverrideResolvesPreQualificationAndRejectsUnflaggedExperiment() throws {
        let preQualEnvelope = preQualificationMacOSEnvelope()
        let preQual = ExperimentalEnvelopeOverride.preQualificationDefaults(for: .macosDecision)
        let resolved = try preQual.resolveSettings(
            for: .macosDecision,
            slice: .macosArm64,
            baseEnvelope: preQualEnvelope
        )
        #expect(resolved.nCtx == 2048 && resolved.nUbatch == 128)

        let enabled = ExperimentalEnvelopeOverride(
            mode: .experiment(experimentFlag: true),
            nCtx: 1536,
            nBatch: 256,
            nUbatch: 64,
            nSeqMax: 2,
            nOutputsMax: 2,
            nThreads: 4
        )
        let overridden = try enabled.resolveSettings(
            for: .macosDecision,
            slice: .macosArm64,
            baseEnvelope: RuntimeEnvelopeTestFixtures.validMacOSEnvelope()
        )
        #expect(overridden.nCtx == 1536 && overridden.nBatch == 256 && overridden.nUbatch == 64)

        let disabled = ExperimentalEnvelopeOverride(
            mode: .experiment(experimentFlag: false),
            nCtx: 2048,
            nBatch: 512,
            nUbatch: 128,
            nSeqMax: 2,
            nOutputsMax: 2,
            nThreads: 4
        )
        #expect(throws: ExperimentalEnvelopeOverride.OverrideError.experimentFlagNotEnabled) {
            try disabled.resolveSettings(
                for: .macosDecision,
                slice: .macosArm64,
                baseEnvelope: preQualEnvelope
            )
        }
    }

    @Test(
        "@task-069 @REQ-EFFICIENCY B6 refuses invalid macos-decision gpu_offload blocks",
        .tags(.reqEfficiency)
    )
    func refusesInvalidMacOSGPUOffload() {
        let deviceErr = RuntimeSettingsViolation.invalidGPUOffload(
            field: "devices",
            detail: "must equal [\"metal\"] (069p verified strict Metal list)"
        )
        let cases: [(RuntimeEnvelope, RuntimeSettingsViolation)] = [
            (RuntimeEnvelopeTestFixtures.validMacOSEnvelope(devices: ["cpu"]), deviceErr),
            (RuntimeEnvelopeTestFixtures.validMacOSEnvelope(devices: nil), deviceErr),
            (
                RuntimeEnvelopeTestFixtures.validMacOSEnvelope(nGPULayers: 12),
                .invalidGPUOffload(
                    field: "n_gpu_layers",
                    detail: "must equal -1 (all layers on Metal)"
                )
            ),
            (
                RuntimeEnvelopeTestFixtures.validMacOSEnvelope(offloadKQV: false),
                .invalidGPUOffload(field: "offload_kqv", detail: "must be true")
            ),
            (
                RuntimeEnvelopeTestFixtures.validMacOSEnvelope(opOffload: false),
                .invalidGPUOffload(field: "op_offload", detail: "must be true")
            ),
        ]
        for (envelope, expected) in cases {
            #expect(throws: expected) {
                try RuntimeSettings.build(
                    for: .macosDecision,
                    slice: .macosArm64,
                    envelope: envelope
                )
            }
        }
    }
}

@Suite("069 Runtime backend boundary and probe checks (B1, B7)", .tags(.task069))
struct RuntimeBackendBoundaryBehaviorTests {
    @Test(
        "@task-069 @REQ-EFFICIENCY B1 runtime reports registered start-up backends",
        .tags(.reqEfficiency)
    )
    func startupReportsRegisteredBackendsForActivePlatform() throws {
        #if os(iOS)
            let report = try BasalRuntimeModule.inspectStartupBackends()
            #expect(!report.registeredBackends.isEmpty)
            #expect(report.profile == .iosDecision)
            #expect(report.registeredBackends.contains { $0.deviceType == .cpu })
            #expect(report.registeredBackends.contains { $0.deviceType == .accelerator })
            #expect(report.registeredBackends.allSatisfy { $0.isAllowedOnIOS })
            #expect(report.registeredBackends.allSatisfy { !$0.isMetalBackend })
        #else
            if ProcessInfo.processInfo.environment["CI"] != "true" {
                let report = try BasalRuntimeModule.inspectStartupBackends()
                #expect(!report.registeredBackends.isEmpty)
                #expect(report.profile == .macosDecision)
                #expect(report.registeredBackends.contains { $0.isMetalBackend })
            }
        #endif

        let seededMetalOnIOS = [
            RegisteredBackendInfo(name: "CPU", description: "Apple Silicon CPU", deviceType: .cpu),
            RegisteredBackendInfo(
                name: "BLAS",
                description: "Accelerate BLAS",
                deviceType: .accelerator
            ),
            RegisteredBackendInfo(name: "MTL0", description: "Apple Metal GPU", deviceType: .gpu),
        ]
        #expect(throws: BackendRegistrationViolation.forbiddenIOSBackend(seededMetalOnIOS[2])) {
            try BackendRegistrationValidator.validate(
                backends: seededMetalOnIOS,
                for: .iosDecision
            )
        }
    }

    @Test(
        "@task-069 @REQ-EFFICIENCY B7 Mac load refuses missing Metal device without calling load",
        .tags(.reqEfficiency)
    )
    func macLoadRefusesMissingMetalDeviceWithZeroBoundaryLoadCalls() throws {
        let cpuOnlyBackends = [
            RegisteredBackendInfo(name: "CPU", description: "Apple Silicon CPU", deviceType: .cpu),
            RegisteredBackendInfo(
                name: "BLAS",
                description: "Accelerate BLAS",
                deviceType: .accelerator
            ),
        ]
        let fakeBoundary = FakeLlamaBackendBoundary(backends: cpuOnlyBackends)
        let loader = RuntimeLoader(boundary: fakeBoundary)
        let settings = try RuntimeSettings.build(
            for: .macosDecision,
            slice: .macosArm64,
            envelope: RuntimeEnvelopeTestFixtures.validMacOSEnvelope()
        )

        #expect(throws: RuntimeLoadError.missingMetalDeviceOnMacOS(cpuOnlyBackends)) {
            _ = try loader.loadModel(at: "/nonexistent/tiny-fixture.gguf", settings: settings)
        }
        #expect(fakeBoundary.loadCallCount == 0)
    }

    @Test("@task-069 context params, placement probe, and GPU stats wire cleanly")
    func contextParamsAndPlacementProbeWireCorrectly() throws {
        let settings = try RuntimeSettings.build(
            for: .macosDecision,
            slice: .macosArm64,
            envelope: RuntimeEnvelopeTestFixtures.validMacOSEnvelope()
        )
        let probe = PlacementEvalProbe()
        let ctxParams = LiveLlamaBackendBoundary.makeContextParams(
            from: settings,
            placementProbe: probe
        )
        #expect(ctxParams.n_ctx == 2048 && ctxParams.n_batch == 512 && ctxParams.n_ubatch == 128)
        #expect(ctxParams.n_seq_max == 2 && ctxParams.n_outputs_max == 2 && ctxParams.n_rs_seq == 0)
        #expect(ctxParams.kv_unified == true && ctxParams.offload_kqv && ctxParams.op_offload)
        #expect(ctxParams.cb_eval != nil && ctxParams.cb_eval_user_data != nil)
        #expect(probe.snapshot().totalNodes == 0)

        MetalGPUExecutionStats.reset()
        let idleStats = MetalGPUExecutionStats.read()
        #expect(idleStats.gpuTimeMilliseconds == 0.0 && idleStats.commandBufferCount == 0)

        #expect(MonotonicDeadline(deadlineNanoseconds: 1).isExpired(now: 2))
        #expect(!MonotonicDeadline.after(milliseconds: 5_000, now: 10).isExpired(now: 10))
    }
}
