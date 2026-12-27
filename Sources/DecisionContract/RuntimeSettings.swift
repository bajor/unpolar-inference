/// Compiled native XCFramework slice identifiers recorded in `contract/profiles.yaml` (`PERF-08`).
public enum RuntimeSlice: String, Equatable, Hashable, CaseIterable, Sendable {
    case iosArm64 = "ios-arm64"
    case iosArm64Simulator = "ios-arm64-simulator"
    case macosArm64 = "macos-arm64"

    public var profile: ModelProfileKind {
        switch self {
        case .iosArm64, .iosArm64Simulator:
            return .iosDecision
        case .macosArm64:
            return .macosDecision
        }
    }
}

/// Permitted model weight loading mode under `PERF-08` (weights are always memory-mapped).
public enum RuntimeLoadMode: String, Equatable, Hashable, Sendable {
    case mmap
}

/// Permitted flash-attention mode under `PERF-08` (`M-2026-11-24` / `M-2026-12-09`).
public enum RuntimeFlashAttentionType: String, Equatable, Hashable, Sendable {
    case disabled
}

/// Permitted lazy tensor loading mode under `PERF-08`.
public enum RuntimeLazyMode: String, Equatable, Hashable, Sendable {
    case off
}

/// Permitted multi-GPU split mode on Apple Silicon (`LLAMA_SPLIT_MODE_NONE`).
public enum RuntimeSplitMode: String, Equatable, Hashable, Sendable {
    case none
}

/// Validated macOS Metal offload configuration (`contract/profiles.yaml` `gpu_offload`).
public struct ValidatedGPUOffload: Equatable, Hashable, Sendable {
    public let devices: [String]
    public let nGPULayers: Int
    public let splitMode: RuntimeSplitMode
    public let mainGPU: Int
    public let offloadKQV: Bool
    public let opOffload: Bool
}

/// Optional caller shape/decode request validated strictly against the profile envelope (`PERF-08`).
public struct RuntimeShapeRequest: Equatable, Hashable, Sendable {
    public let nCtx: Int?
    public let nBatch: Int?
    public let nUbatch: Int?
    public let nSeqMax: Int?
    public let nOutputsMax: Int?
    public let nThreads: Int?
    public let sequencesPerDecode: Int?

    public init(
        nCtx: Int? = nil,
        nBatch: Int? = nil,
        nUbatch: Int? = nil,
        nSeqMax: Int? = nil,
        nOutputsMax: Int? = nil,
        nThreads: Int? = nil,
        sequencesPerDecode: Int? = nil
    ) {
        self.nCtx = nCtx
        self.nBatch = nBatch
        self.nUbatch = nUbatch
        self.nSeqMax = nSeqMax
        self.nOutputsMax = nOutputsMax
        self.nThreads = nThreads
        self.sequencesPerDecode = sequencesPerDecode
    }
}

/// Typed `PERF-08` refusal reason when building `RuntimeSettings` from a `RuntimeEnvelope`.
public enum RuntimeSettingsViolation: Error, Equatable, Hashable, Sendable {
    case sliceProfileMismatch(slice: RuntimeSlice, profile: ModelProfileKind)
    case unsupportedRuntime(String)
    case missingRuntimeVersion
    case invalidLoadMode(String)
    case extraBuftsForbidden
    case kvUnifiedRequired
    case invalidFlashAttnType(String)
    case invalidLazyMode(String)
    case invalidRecurrentStateSnapshots(Int)
    case invalidSequencesPerDecode(Int)
    case unqualifiedEnvelopeField(String)
    case invalidSeqMax(Int)
    case outputsMaxBelowSeqMax(outputsMax: Int, seqMax: Int)
    case invalidShape(field: String, value: Int)
    case shapeOutsideEnvelope(field: String, requested: Int, allowed: Int)
    case threadCountOutsideEnvelope(requested: Int, allowed: Int)
    case iosMetalForbidden
    case macOSMetalRequired
    case invalidGPUOffload(field: String, detail: String)
    case missingBinaryDigest(slice: RuntimeSlice)
    case binaryDigestMismatch(slice: RuntimeSlice, expected: SHA256Digest, actual: SHA256Digest)
}

extension RuntimeSettingsViolation: CustomStringConvertible {
    public var description: String {
        switch self {
        case .sliceProfileMismatch(let slice, let profile):
            return "PERF-08: slice '\(slice.rawValue)' does not match profile '\(profile.rawValue)'"
        case .unsupportedRuntime(let runtime):
            return "PERF-08: unsupported runtime '\(runtime)'"
        case .missingRuntimeVersion:
            return "PERF-08: runtime_version must be non-empty"
        case .invalidLoadMode(let mode):
            return "PERF-08: load_mode '\(mode)' is forbidden (must be 'mmap')"
        case .extraBuftsForbidden:
            return "PERF-08: use_extra_bufts must be false"
        case .kvUnifiedRequired:
            return "PERF-08: kv_unified must be true"
        case .invalidFlashAttnType(let value):
            return "PERF-08: flash_attn_type '\(value)' is forbidden (must be 'disabled')"
        case .invalidLazyMode(let value):
            return "PERF-08: lazy_mode '\(value)' is forbidden (must be 'off')"
        case .invalidRecurrentStateSnapshots(let value):
            return "PERF-08: n_rs_seq must be 0 (got \(value))"
        case .invalidSequencesPerDecode(let value):
            return "PERF-08: sequences_per_decode must be 1 (got \(value))"
        case .unqualifiedEnvelopeField(let field):
            return "PERF-08: envelope field '\(field)' is unqualified (null)"
        case .invalidSeqMax(let value):
            return "PERF-08: n_seq_max must be 1 or 2 (got \(value))"
        case .outputsMaxBelowSeqMax(let outputsMax, let seqMax):
            return "PERF-08: n_outputs_max (\(outputsMax)) must be >= n_seq_max (\(seqMax))"
        case .invalidShape(let field, let value):
            return "PERF-08: invalid shape value \(value) for '\(field)'"
        case .shapeOutsideEnvelope(let field, let requested, let allowed):
            return "PERF-08: requested \(field)=\(requested) outside envelope (\(allowed))"
        case .threadCountOutsideEnvelope(let requested, let allowed):
            return "PERF-08: requested n_threads=\(requested) outside envelope (\(allowed))"
        case .iosMetalForbidden:
            return "PERF-08: ios-decision forbids Metal backend and gpu_offload"
        case .macOSMetalRequired:
            return "PERF-08: macos-decision requires Metal backend and gpu_offload"
        case .invalidGPUOffload(let field, let detail):
            return "PERF-08: invalid gpu_offload.\(field): \(detail)"
        case .missingBinaryDigest(let slice):
            return "PERF-08: envelope missing binary_sha256 for slice '\(slice.rawValue)'"
        case .binaryDigestMismatch(let slice, let expected, let actual):
            return "PERF-08: binary digest mismatch for '\(slice.rawValue)': "
                + "expected \(expected.rawValue), got \(actual.rawValue)"
        }
    }
}

/// Validated, immutable runtime configuration built strictly from `RuntimeEnvelope` (`PERF-08`).
public struct RuntimeSettings: Equatable, Hashable, Sendable {
    public let profile: ModelProfileKind
    public let slice: RuntimeSlice
    public let runtimeVersion: String
    public let expectedBinarySHA256: SHA256Digest
    public let loadMode: RuntimeLoadMode
    public let useExtraBufts: Bool
    public let kvUnified: Bool
    public let flashAttnType: RuntimeFlashAttentionType
    public let lazyMode: RuntimeLazyMode
    public let nCtx: Int
    public let nBatch: Int
    public let nUbatch: Int
    public let nSeqMax: Int
    public let nOutputsMax: Int
    public let nRsSeq: Int
    public let nThreads: Int
    public let sequencesPerDecode: Int
    public let gpuOffload: ValidatedGPUOffload?

    public static func build(
        for profile: ModelProfileKind,
        slice: RuntimeSlice,
        envelope: RuntimeEnvelope,
        requestedShape: RuntimeShapeRequest? = nil,
        actualBinarySHA256: SHA256Digest? = nil
    ) throws(RuntimeSettingsViolation) -> RuntimeSettings {
        guard slice.profile == profile else {
            throw .sliceProfileMismatch(slice: slice, profile: profile)
        }
        let fixed = try RuntimeSettingsValidator.validateFixedFlags(
            envelope: envelope,
            slice: slice,
            actualBinarySHA256: actualBinarySHA256
        )
        let shapes = try RuntimeSettingsValidator.validateShapes(
            envelope: envelope,
            requested: requestedShape
        )
        let gpuOffload = try RuntimeSettingsValidator.validateGPUOffload(
            profile: profile,
            envelope: envelope
        )
        return RuntimeSettings(
            profile: profile,
            slice: slice,
            runtimeVersion: envelope.runtimeVersion,
            expectedBinarySHA256: fixed.digest,
            loadMode: fixed.loadMode,
            useExtraBufts: false,
            kvUnified: true,
            flashAttnType: fixed.flashAttnType,
            lazyMode: fixed.lazyMode,
            nCtx: shapes.nCtx,
            nBatch: shapes.nBatch,
            nUbatch: shapes.nUbatch,
            nSeqMax: shapes.nSeqMax,
            nOutputsMax: shapes.nOutputsMax,
            nRsSeq: 0,
            nThreads: shapes.nThreads,
            sequencesPerDecode: 1,
            gpuOffload: gpuOffload
        )
    }
}

private enum RuntimeSettingsValidator {
    struct ValidatedFixedFlags {
        let loadMode: RuntimeLoadMode
        let flashAttnType: RuntimeFlashAttentionType
        let lazyMode: RuntimeLazyMode
        let digest: SHA256Digest
    }

    struct ValidatedShapes {
        let nCtx: Int
        let nBatch: Int
        let nUbatch: Int
        let nSeqMax: Int
        let nOutputsMax: Int
        let nThreads: Int
    }

    static func validateFixedFlags(
        envelope: RuntimeEnvelope,
        slice: RuntimeSlice,
        actualBinarySHA256: SHA256Digest?
    ) throws(RuntimeSettingsViolation) -> ValidatedFixedFlags {
        try validateCoreRuntimeModes(envelope: envelope)
        let loadMode = try requireLoadMode(envelope.loadMode)
        let flashAttn = try requireFlashAttn(envelope.flashAttnType)
        let lazyMode = try requireLazyMode(envelope.lazyMode)
        let digest = try validateSliceDigest(
            envelope: envelope,
            slice: slice,
            actualBinarySHA256: actualBinarySHA256
        )
        return ValidatedFixedFlags(
            loadMode: loadMode,
            flashAttnType: flashAttn,
            lazyMode: lazyMode,
            digest: digest
        )
    }

    private static func validateCoreRuntimeModes(
        envelope: RuntimeEnvelope
    ) throws(RuntimeSettingsViolation) {
        guard ProfileContractSpec.supportedR1Runtimes.contains(envelope.runtime) else {
            throw .unsupportedRuntime(envelope.runtime)
        }
        guard !envelope.runtimeVersion.isEmpty else { throw .missingRuntimeVersion }
        guard !envelope.useExtraBufts else { throw .extraBuftsForbidden }
        guard envelope.kvUnified else { throw .kvUnifiedRequired }
        guard envelope.nRsSeq == 0 else {
            throw .invalidRecurrentStateSnapshots(envelope.nRsSeq)
        }
        guard envelope.sequencesPerDecode == 1 else {
            throw .invalidSequencesPerDecode(envelope.sequencesPerDecode)
        }
    }

    private static func requireLoadMode(
        _ raw: String
    ) throws(RuntimeSettingsViolation) -> RuntimeLoadMode {
        guard let mode = RuntimeLoadMode(rawValue: raw) else { throw .invalidLoadMode(raw) }
        return mode
    }

    private static func requireFlashAttn(
        _ raw: String
    ) throws(RuntimeSettingsViolation) -> RuntimeFlashAttentionType {
        guard let value = RuntimeFlashAttentionType(rawValue: raw) else {
            throw .invalidFlashAttnType(raw)
        }
        return value
    }

    private static func requireLazyMode(
        _ raw: String
    ) throws(RuntimeSettingsViolation) -> RuntimeLazyMode {
        guard let value = RuntimeLazyMode(rawValue: raw) else { throw .invalidLazyMode(raw) }
        return value
    }

    private static func validateSliceDigest(
        envelope: RuntimeEnvelope,
        slice: RuntimeSlice,
        actualBinarySHA256: SHA256Digest?
    ) throws(RuntimeSettingsViolation) -> SHA256Digest {
        guard let expectedDigest = envelope.buildBinarySHA256[slice.rawValue] ?? nil else {
            throw .missingBinaryDigest(slice: slice)
        }
        if let actualBinarySHA256, actualBinarySHA256 != expectedDigest {
            throw .binaryDigestMismatch(
                slice: slice,
                expected: expectedDigest,
                actual: actualBinarySHA256
            )
        }
        return expectedDigest
    }

    static func validateShapes(
        envelope: RuntimeEnvelope,
        requested: RuntimeShapeRequest?
    ) throws(RuntimeSettingsViolation) -> ValidatedShapes {
        if let requestedSeqs = requested?.sequencesPerDecode, requestedSeqs != 1 {
            throw .invalidSequencesPerDecode(requestedSeqs)
        }
        let nSeqMax = try requireQualified(envelope.nSeqMax, field: "n_seq_max")
        guard (1...2).contains(nSeqMax) else { throw .invalidSeqMax(nSeqMax) }
        let nOutputsMax = try requireQualified(envelope.nOutputsMax, field: "n_outputs_max")
        guard nOutputsMax >= nSeqMax else {
            throw .outputsMaxBelowSeqMax(outputsMax: nOutputsMax, seqMax: nSeqMax)
        }
        let nCtx = try requirePositive(envelope.nCtx, field: "n_ctx")
        let nBatch = try requireBounded(envelope.nBatch, max: nCtx, field: "n_batch")
        let nUbatch = try requireBounded(envelope.nUbatch, max: nBatch, field: "n_ubatch")
        let nThreads = try requirePositive(envelope.nThreads, field: "n_threads")
        let validated = ValidatedShapes(
            nCtx: nCtx,
            nBatch: nBatch,
            nUbatch: nUbatch,
            nSeqMax: nSeqMax,
            nOutputsMax: nOutputsMax,
            nThreads: nThreads
        )
        if let requested {
            try validateRequestedMatchesEnvelope(requested: requested, allowed: validated)
        }
        return validated
    }

    private static func requireQualified(
        _ value: Int?,
        field: String
    ) throws(RuntimeSettingsViolation) -> Int {
        guard let value else { throw .unqualifiedEnvelopeField(field) }
        return value
    }

    private static func requirePositive(
        _ value: Int?,
        field: String
    ) throws(RuntimeSettingsViolation) -> Int {
        let resolved = try requireQualified(value, field: field)
        guard resolved > 0 else { throw .invalidShape(field: field, value: resolved) }
        return resolved
    }

    private static func requireBounded(
        _ value: Int?,
        max upperBound: Int,
        field: String
    ) throws(RuntimeSettingsViolation) -> Int {
        let resolved = try requirePositive(value, field: field)
        guard resolved <= upperBound else { throw .invalidShape(field: field, value: resolved) }
        return resolved
    }

    private struct ShapeFieldCheck {
        let field: String
        let requested: Int?
        let allowed: Int
    }

    private static func validateRequestedMatchesEnvelope(
        requested: RuntimeShapeRequest,
        allowed: ValidatedShapes
    ) throws(RuntimeSettingsViolation) {
        let checks: [ShapeFieldCheck] = [
            ShapeFieldCheck(field: "n_ctx", requested: requested.nCtx, allowed: allowed.nCtx),
            ShapeFieldCheck(
                field: "n_batch",
                requested: requested.nBatch,
                allowed: allowed.nBatch
            ),
            ShapeFieldCheck(
                field: "n_ubatch",
                requested: requested.nUbatch,
                allowed: allowed.nUbatch
            ),
            ShapeFieldCheck(
                field: "n_seq_max",
                requested: requested.nSeqMax,
                allowed: allowed.nSeqMax
            ),
        ]
        for check in checks {
            if let reqVal = check.requested, reqVal != check.allowed {
                throw .shapeOutsideEnvelope(
                    field: check.field,
                    requested: reqVal,
                    allowed: check.allowed
                )
            }
        }
        if let val = requested.nOutputsMax {
            if val < allowed.nSeqMax {
                throw .outputsMaxBelowSeqMax(outputsMax: val, seqMax: allowed.nSeqMax)
            }
            if val != allowed.nOutputsMax {
                throw .shapeOutsideEnvelope(
                    field: "n_outputs_max",
                    requested: val,
                    allowed: allowed.nOutputsMax
                )
            }
        }
        if let val = requested.nThreads, val != allowed.nThreads {
            throw .threadCountOutsideEnvelope(requested: val, allowed: allowed.nThreads)
        }
    }
}

extension RuntimeSettingsValidator {
    static func validateGPUOffload(
        profile: ModelProfileKind,
        envelope: RuntimeEnvelope
    ) throws(RuntimeSettingsViolation) -> ValidatedGPUOffload? {
        switch profile {
        case .iosDecision:
            guard envelope.backend == .cpu,
                envelope.metal == .forbidden,
                envelope.gpuOffload == nil
            else {
                throw .iosMetalForbidden
            }
            return nil
        case .macosDecision:
            guard envelope.backend == .metal,
                envelope.metal == .required,
                let offload = envelope.gpuOffload
            else {
                throw .macOSMetalRequired
            }
            return try validateMacOSOffloadFields(offload)
        }
    }

    private static func validateMacOSOffloadFields(
        _ offload: GPUOffloadEnvelope
    ) throws(RuntimeSettingsViolation) -> ValidatedGPUOffload {
        guard let devices = offload.devices, devices == ["metal"] else {
            throw .invalidGPUOffload(
                field: "devices",
                detail: "must equal [\"metal\"] (069p verified strict Metal list)"
            )
        }
        guard offload.nGPULayers == -1 else {
            throw .invalidGPUOffload(
                field: "n_gpu_layers",
                detail: "must equal -1 (all layers on Metal)"
            )
        }
        guard let splitMode = RuntimeSplitMode(rawValue: offload.splitMode) else {
            throw .invalidGPUOffload(field: "split_mode", detail: "must equal 'none'")
        }
        guard offload.mainGPU == 0 else {
            throw .invalidGPUOffload(field: "main_gpu", detail: "must equal 0")
        }
        guard offload.offloadKQV else {
            throw .invalidGPUOffload(field: "offload_kqv", detail: "must be true")
        }
        guard offload.opOffload else {
            throw .invalidGPUOffload(field: "op_offload", detail: "must be true")
        }
        return ValidatedGPUOffload(
            devices: devices,
            nGPULayers: offload.nGPULayers,
            splitMode: splitMode,
            mainGPU: offload.mainGPU,
            offloadKQV: offload.offloadKQV,
            opOffload: offload.opOffload
        )
    }
}

/// Device category reported by a registered `ggml` backend at runtime start-up (`PERF-08`).
public enum RegisteredBackendDeviceType: String, Equatable, Hashable, Sendable {
    case cpu
    case gpu
    case integratedGPU = "igpu"
    case accelerator = "accel"
    case unknown
}

/// One backend device reported by `ggml_backend_dev_*` at start-up (`PERF-08`).
public struct RegisteredBackendInfo: Equatable, Hashable, Sendable {
    public let name: String
    public let description: String
    public let deviceType: RegisteredBackendDeviceType

    public init(name: String, description: String, deviceType: RegisteredBackendDeviceType) {
        self.name = name
        self.description = description
        self.deviceType = deviceType
    }

    public var isMetalBackend: Bool {
        let lowerName = name.lowercased()
        let lowerDesc = description.lowercased()
        return lowerName.hasPrefix("mtl") || lowerName.contains("metal")
            || lowerDesc.contains("metal")
    }

    public var isAllowedOnIOS: Bool {
        guard !isMetalBackend else {
            return false
        }
        switch deviceType {
        case .cpu:
            return true
        case .accelerator:
            let lowerName = name.lowercased()
            let lowerDesc = description.lowercased()
            return lowerName.contains("blas") || lowerDesc.contains("blas")
                || lowerDesc.contains("accelerate")
        case .gpu, .integratedGPU, .unknown:
            return false
        }
    }
}

/// Violation when inspecting registered start-up backends against a profile (`PERF-08`).
public enum BackendRegistrationViolation: Error, Equatable, Hashable, Sendable {
    case noBackendsRegistered
    case missingCPUBackend
    case forbiddenIOSBackend(RegisteredBackendInfo)
    case missingMacOSMetalBackend([RegisteredBackendInfo])
}

extension BackendRegistrationViolation: CustomStringConvertible {
    public var description: String {
        switch self {
        case .noBackendsRegistered:
            return "PERF-08: zero ggml backends registered at start-up"
        case .missingCPUBackend:
            return "PERF-08: required CPU backend is missing at start-up"
        case .forbiddenIOSBackend(let backend):
            return "PERF-08: forbidden iOS backend registered: '\(backend.name)' "
                + "(\(backend.deviceType.rawValue))"
        case .missingMacOSMetalBackend(let backends):
            let names = backends.map(\.name).joined(separator: ", ")
            return "PERF-08: macos-decision requires Metal GPU backend; registered: [\(names)]"
        }
    }
}

/// Pure `PERF-08` validator for start-up registered `ggml` backends.
public enum BackendRegistrationValidator {
    public static func validate(
        backends: [RegisteredBackendInfo],
        for profile: ModelProfileKind
    ) throws(BackendRegistrationViolation) {
        guard !backends.isEmpty else {
            throw .noBackendsRegistered
        }
        switch profile {
        case .iosDecision:
            let hasCPU = backends.contains { $0.deviceType == .cpu }
            guard hasCPU else {
                throw .missingCPUBackend
            }
            for backend in backends where !backend.isAllowedOnIOS {
                throw .forbiddenIOSBackend(backend)
            }
        case .macosDecision:
            let hasMetal = backends.contains {
                ($0.deviceType == .gpu || $0.deviceType == .integratedGPU) && $0.isMetalBackend
            }
            guard hasMetal else {
                throw .missingMacOSMetalBackend(backends)
            }
        }
    }
}
