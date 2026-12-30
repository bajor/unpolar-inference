/// Supported R1 execution profiles matching `contract/profiles.yaml` and `secure-delivery.schema.json`.
public enum ModelProfileKind: String, Equatable, Hashable, CaseIterable, Sendable {
    case iosDecision = "ios-decision"
    case macosDecision = "macos-decision"
}

/// Supported inference execution backend declared by a profile envelope (`PERF-08`).
public enum RuntimeBackend: String, Equatable, Hashable, Sendable {
    case cpu
    case metal
}

/// Metal linkage/offload policy for a profile envelope (`PERF-08`).
public enum MetalPolicy: String, Equatable, Hashable, Sendable {
    case forbidden
    case required
}

/// KV/recurrent state-reuse mode across sequential questions (`section 30.5`).
public enum StateReuseMode: String, Equatable, Hashable, Sendable {
    case sequenceCopy = "sequence_copy"
    case savedSequenceState = "saved_sequence_state"
    case none
}

/// macOS GPU offload envelope (`contract/profiles.yaml` `macos-decision.envelope.gpu_offload`).
public struct GPUOffloadEnvelope: Equatable, Hashable, Sendable {
    public let devices: [String]?
    public let nGPULayers: Int
    public let splitMode: String
    public let mainGPU: Int
    public let offloadKQV: Bool
    public let opOffload: Bool

    public init(
        devices: [String]?,
        nGPULayers: Int,
        splitMode: String,
        mainGPU: Int,
        offloadKQV: Bool,
        opOffload: Bool
    ) {
        self.devices = devices
        self.nGPULayers = nGPULayers
        self.splitMode = splitMode
        self.mainGPU = mainGPU
        self.offloadKQV = offloadKQV
        self.opOffload = opOffload
    }

    public func canonicalJSON() -> CanonicalJSONValue {
        let devicesValue: CanonicalJSONValue =
            if let devices {
                .array(devices.map { .string($0) })
            } else {
                .null
            }
        return .object([
            "devices": devicesValue,
            "main_gpu": .int(Int64(mainGPU)),
            "n_gpu_layers": .int(Int64(nGPULayers)),
            "offload_kqv": .bool(offloadKQV),
            "op_offload": .bool(opOffload),
            "split_mode": .string(splitMode),
        ])
    }
}

/// Typed runtime envelope bound by `contract/profiles.yaml` and hashed per section 32.4.
public struct RuntimeEnvelope: Equatable, Hashable, Sendable {
    public let runtime: String
    public let runtimeVersion: String
    public let buildBinarySHA256: [String: SHA256Digest?]
    public let backend: RuntimeBackend
    public let metal: MetalPolicy
    public let gpuOffload: GPUOffloadEnvelope?
    public let loadMode: String
    public let useExtraBufts: Bool
    public let kvUnified: Bool
    public let flashAttnType: String
    public let lazyMode: String
    public let sequencesPerDecode: Int
    public let nRsSeq: Int
    public let nSeqMax: Int?
    public let nCtx: Int?
    public let nBatch: Int?
    public let nUbatch: Int?
    public let nOutputsMax: Int?
    public let nThreads: Int?
    public let stateReuse: StateReuseMode?

    public init(
        runtime: String,
        runtimeVersion: String,
        buildBinarySHA256: [String: SHA256Digest?],
        backend: RuntimeBackend,
        metal: MetalPolicy,
        gpuOffload: GPUOffloadEnvelope?,
        loadMode: String,
        useExtraBufts: Bool,
        kvUnified: Bool,
        flashAttnType: String,
        lazyMode: String,
        sequencesPerDecode: Int,
        nRsSeq: Int,
        nSeqMax: Int?,
        nCtx: Int?,
        nBatch: Int?,
        nUbatch: Int?,
        nOutputsMax: Int?,
        nThreads: Int?,
        stateReuse: StateReuseMode?
    ) {
        self.runtime = runtime
        self.runtimeVersion = runtimeVersion
        self.buildBinarySHA256 = buildBinarySHA256
        self.backend = backend
        self.metal = metal
        self.gpuOffload = gpuOffload
        self.loadMode = loadMode
        self.useExtraBufts = useExtraBufts
        self.kvUnified = kvUnified
        self.flashAttnType = flashAttnType
        self.lazyMode = lazyMode
        self.sequencesPerDecode = sequencesPerDecode
        self.nRsSeq = nRsSeq
        self.nSeqMax = nSeqMax
        self.nCtx = nCtx
        self.nBatch = nBatch
        self.nUbatch = nUbatch
        self.nOutputsMax = nOutputsMax
        self.nThreads = nThreads
        self.stateReuse = stateReuse
    }

    /// Canonical RFC 8785 JSON object matching section 32.4's `runtime_envelope_sha256` fields.
    public func canonicalJSON() -> CanonicalJSONValue {
        var binaryObject: [String: CanonicalJSONValue] = [:]
        for (slice, digest) in buildBinarySHA256 {
            binaryObject[slice] = digest.map { .string($0.rawValue) } ?? .null
        }
        var object: [String: CanonicalJSONValue] = [
            "backend": .string(backend.rawValue),
            "build": .object(["binary_sha256": .object(binaryObject)]),
            "flash_attn_type": .string(flashAttnType),
            "kv_unified": .bool(kvUnified),
            "lazy_mode": .string(lazyMode),
            "load_mode": .string(loadMode),
            "metal": .string(metal.rawValue),
            "n_batch": Self.optionalInt(nBatch),
            "n_ctx": Self.optionalInt(nCtx),
            "n_outputs_max": Self.optionalInt(nOutputsMax),
            "n_rs_seq": .int(Int64(nRsSeq)),
            "n_seq_max": Self.optionalInt(nSeqMax),
            "n_threads": Self.optionalInt(nThreads),
            "n_ubatch": Self.optionalInt(nUbatch),
            "sequences_per_decode": .int(Int64(sequencesPerDecode)),
            "state_reuse": stateReuse.map { .string($0.rawValue) } ?? .null,
            "use_extra_bufts": .bool(useExtraBufts),
        ]
        if let gpuOffload {
            object["gpu_offload"] = gpuOffload.canonicalJSON()
        }
        return .object(object)
    }

    public func canonicalSHA256() -> SHA256Digest {
        canonicalJSON().canonicalSHA256()
    }

    private static func optionalInt(_ value: Int?) -> CanonicalJSONValue {
        value.map { .int(Int64($0)) } ?? .null
    }
}

/// Canonical `input_contract_sha256` descriptor defined in section 32.4.
public struct InputContractDescriptor: Equatable, Hashable, Sendable {
    public let contractVersion: Int
    public let profile: ModelProfileKind
    public let format: String
    public let promptSchemaVersion: Int
    public let minPostTokenAllowance: Int
    public let maxEmptyStatePromptTokens: Int
    public let minAnswerCount: Int
    public let maxAnswerCount: Int

    public init(
        contractVersion: Int,
        profile: ModelProfileKind,
        format: String = "gguf",
        promptSchemaVersion: Int = 2,
        minPostTokenAllowance: Int,
        maxEmptyStatePromptTokens: Int,
        minAnswerCount: Int = 2,
        maxAnswerCount: Int = 5
    ) {
        self.contractVersion = contractVersion
        self.profile = profile
        self.format = format
        self.promptSchemaVersion = promptSchemaVersion
        self.minPostTokenAllowance = minPostTokenAllowance
        self.maxEmptyStatePromptTokens = maxEmptyStatePromptTokens
        self.minAnswerCount = minAnswerCount
        self.maxAnswerCount = maxAnswerCount
    }

    public func canonicalJSON() -> CanonicalJSONValue {
        .object([
            "answer_count_range": .array([
                .int(Int64(minAnswerCount)),
                .int(Int64(maxAnswerCount)),
            ]),
            "contract_version": .int(Int64(contractVersion)),
            "format": .string(format),
            "max_empty_state_prompt_tokens": .int(Int64(maxEmptyStatePromptTokens)),
            "min_post_token_allowance": .int(Int64(minPostTokenAllowance)),
            "profile": .string(profile.rawValue),
            "prompt_schema_version": .int(Int64(promptSchemaVersion)),
        ])
    }

    public func canonicalSHA256() -> SHA256Digest {
        canonicalJSON().canonicalSHA256()
    }
}

/// Profile contract binding caps, `engine_load_increment_bytes`, and runtime envelope (`contract/profiles.yaml`).
public struct ProfileContractSpec: Equatable, Hashable, Sendable {
    public static let bytesPerMiB: UInt64 = MiB.bytesPerMiB
    public static let currentR1ContractVersion = 7
    public static let iosQualifiedLoadIncrementBytes: UInt64 = 110_690_856
    public static let macosQualifiedLoadIncrementBytes: UInt64 = 252_707_776
    public static let iosArtifactCapMiB: UInt64 = ProfileMemoryBudget.iosDecision
        .modelArtifactCapMiB
    public static let macosArtifactCapMiB: UInt64 =
        ProfileMemoryBudget.macosDecision.modelArtifactCapMiB
    public static let supportedR1Runtimes: Set<String> = ["llama.cpp"]
    public static let pinnedIOSArm64BinarySHA256 = SHA256Digest(
        rawValue: "05b1df33d1a5803a510b80b69fd70a79ff8d0a28875d138f4b7147e4ce9411a4"
    )
    public static let pinnedIOSSimulatorBinarySHA256 = SHA256Digest(
        rawValue: "cb3a381cc2da7e8b9daac9b60148c22ac6fcf6934dfa340c8e3b2fb6fbbf5faa"
    )
    public static let pinnedMacOSArm64BinarySHA256 = SHA256Digest(
        rawValue: "882fe2687f5ad4d146ccb81687f11232a88b7a5ed2ff5020a94a511b1680b6c6"
    )

    public let profile: ModelProfileKind
    public let contractVersion: Int
    public let memoryBudget: ProfileMemoryBudget
    public let modelArtifactCapBytes: UInt64
    /// Maps `contract/profiles.yaml`'s `engine_load_increment_bytes` to manifest `ledger_load_increment`.
    public let engineLoadIncrementBytes: UInt64?
    public let inputContract: InputContractDescriptor
    public let supportedRuntimes: Set<String>
    public let envelope: RuntimeEnvelope

    public init(
        profile: ModelProfileKind,
        contractVersion: Int,
        memoryBudget: ProfileMemoryBudget? = nil,
        modelArtifactCapBytes: UInt64? = nil,
        engineLoadIncrementBytes: UInt64?,
        inputContract: InputContractDescriptor,
        supportedRuntimes: Set<String> = ProfileContractSpec.supportedR1Runtimes,
        envelope: RuntimeEnvelope
    ) {
        let resolvedBudget = memoryBudget ?? ProfileMemoryBudget.defaultR1(for: profile)
        self.profile = profile
        self.contractVersion = contractVersion
        self.memoryBudget = resolvedBudget
        self.modelArtifactCapBytes = modelArtifactCapBytes ?? resolvedBudget.modelArtifactCapBytes
        self.engineLoadIncrementBytes = engineLoadIncrementBytes
        self.inputContract = inputContract
        self.supportedRuntimes = supportedRuntimes
        self.envelope = envelope
    }

    public var expectedInputContractSHA256: SHA256Digest {
        inputContract.canonicalSHA256()
    }

    public var expectedRuntimeEnvelopeSHA256: SHA256Digest {
        envelope.canonicalSHA256()
    }

    /// Default qualified R1 spec matching `contract/profiles.yaml` (`078`).
    public static func defaultR1Spec(
        for profile: ModelProfileKind,
        contractVersion: Int = ProfileContractSpec.currentR1ContractVersion
    ) -> ProfileContractSpec {
        switch profile {
        case .iosDecision:
            return defaultIOSR1Spec(contractVersion: contractVersion)
        case .macosDecision:
            return defaultMacOSR1Spec(contractVersion: contractVersion)
        }
    }

    private static func defaultIOSR1Spec(contractVersion: Int) -> ProfileContractSpec {
        ProfileContractSpec(
            profile: .iosDecision,
            contractVersion: contractVersion,
            engineLoadIncrementBytes: iosQualifiedLoadIncrementBytes,
            inputContract: InputContractDescriptor(
                contractVersion: contractVersion,
                profile: .iosDecision,
                minPostTokenAllowance: 600,
                maxEmptyStatePromptTokens: 424
            ),
            envelope: RuntimeEnvelope(
                runtime: "llama.cpp",
                runtimeVersion: "b12110",
                buildBinarySHA256: [
                    "ios-arm64": pinnedIOSArm64BinarySHA256,
                    "ios-arm64-simulator": pinnedIOSSimulatorBinarySHA256,
                ],
                backend: .cpu,
                metal: .forbidden,
                gpuOffload: nil,
                loadMode: "mmap",
                useExtraBufts: false,
                kvUnified: true,
                flashAttnType: "disabled",
                lazyMode: "off",
                sequencesPerDecode: 1,
                nRsSeq: 0,
                nSeqMax: 2,
                nCtx: 1024,
                nBatch: 512,
                nUbatch: 64,
                nOutputsMax: 2,
                nThreads: 4,
                stateReuse: .sequenceCopy
            )
        )
    }

    private static func defaultMacOSR1Spec(contractVersion: Int) -> ProfileContractSpec {
        ProfileContractSpec(
            profile: .macosDecision,
            contractVersion: contractVersion,
            engineLoadIncrementBytes: macosQualifiedLoadIncrementBytes,
            inputContract: InputContractDescriptor(
                contractVersion: contractVersion,
                profile: .macosDecision,
                minPostTokenAllowance: 600,
                maxEmptyStatePromptTokens: 1448
            ),
            envelope: RuntimeEnvelope(
                runtime: "llama.cpp",
                runtimeVersion: "b12110",
                buildBinarySHA256: ["macos-arm64": pinnedMacOSArm64BinarySHA256],
                backend: .metal,
                metal: .required,
                gpuOffload: GPUOffloadEnvelope(
                    devices: ["metal"],
                    nGPULayers: -1,
                    splitMode: "none",
                    mainGPU: 0,
                    offloadKQV: true,
                    opOffload: true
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
        )
    }
}
