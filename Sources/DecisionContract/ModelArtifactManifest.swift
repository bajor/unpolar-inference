/// Release envelope kind matching `secure-delivery.schema.json` `#/$defs/release.release_kind`.
public enum ReleaseKind: String, Equatable, Hashable, Sendable {
    case paired
    case userImport = "user-import"
    case bundledDefault = "bundled-default"
}

/// Derivation lineage kind matching `secure-delivery.schema.json` `#/$defs/profile.derivation`.
public enum ModelDerivationKind: String, Equatable, Hashable, Sendable {
    case none
    case trim
    case student
}

/// Immutable digest binding pinning one model tuple to its sole tokenizer file (`TOK-01`, `068`).
public struct TokenizerDigestBinding: Equatable, Hashable, Sendable {
    public let path: String
    public let bytes: UInt64
    public let sha256: SHA256Digest

    public init(path: String, bytes: UInt64, sha256: SHA256Digest) {
        self.path = path
        self.bytes = bytes
        self.sha256 = sha256
    }

    public init(blob: BlobEntry) {
        self.path = blob.path
        self.bytes = blob.bytes
        self.sha256 = blob.sha256
    }
}

/// Single content-addressed file blob listed in `release.blobs[]`.
public struct BlobEntry: Equatable, Hashable, Sendable {
    public let path: String
    public let bytes: UInt64
    public let sha256: SHA256Digest

    public init(path: String, bytes: UInt64, sha256: SHA256Digest) {
        self.path = path
        self.bytes = bytes
        self.sha256 = sha256
    }

    public func canonicalJSON() -> CanonicalJSONValue {
        .object([
            "bytes": .uint(bytes),
            "path": .string(path),
            "sha256": .string(sha256.rawValue),
        ])
    }
}

/// Minimum target OS versions matching `secure-delivery.schema.json` `#/$defs/osVersions`.
public struct MinOSVersions: Equatable, Hashable, Sendable {
    public let ios: String?
    public let ipados: String?
    public let macos: String?

    public init(ios: String? = nil, ipados: String? = nil, macos: String? = nil) {
        self.ios = ios
        self.ipados = ipados
        self.macos = macos
    }

    public func canonicalJSON() -> CanonicalJSONValue {
        var entries: [String: CanonicalJSONValue] = [:]
        if let ios {
            entries["ios"] = .string(ios)
        }
        if let ipados {
            entries["ipados"] = .string(ipados)
        }
        if let macos {
            entries["macos"] = .string(macos)
        }
        return .object(entries)
    }
}

/// Filter specification listed inside `trained_filters` / `suggested_filters`.
public struct FilterSpecEntry: Equatable, Hashable, Sendable {
    public let id: String
    public let question: String
    public let answers: [String]

    public init(id: String, question: String, answers: [String]) {
        self.id = id
        self.question = question
        self.answers = answers
    }
}

/// Trained filter entry matching `secure-delivery.schema.json` `#/$defs/trainedFilter`.
public struct TrainedFilterEntry: Equatable, Hashable, Sendable {
    public let filter: FilterSpecEntry
    public let pairs: UInt64

    public init(filter: FilterSpecEntry, pairs: UInt64) {
        self.filter = filter
        self.pairs = pairs
    }
}

/// Suggested filter entry matching `secure-delivery.schema.json` `#/$defs/suggestedFilter`.
public struct SuggestedFilterEntry: Equatable, Hashable, Sendable {
    public let filter: FilterSpecEntry
    public let hidingAnswers: [String]
    public let clusterSize: UInt64

    public init(filter: FilterSpecEntry, hidingAnswers: [String], clusterSize: UInt64) {
        self.filter = filter
        self.hidingAnswers = hidingAnswers
        self.clusterSize = clusterSize
    }
}

/// Typed profile entry matching `secure-delivery.schema.json` `#/$defs/profile`.
public struct ProfileArtifactManifest: Equatable, Hashable, Sendable {
    public let profile: String
    public let format: String
    public let runtime: String
    public let derivation: ModelDerivationKind
    public let ledgerLoadIncrement: UInt64
    public let tupleSHA256: SHA256Digest
    public let modelPath: String
    public let tokenizerPath: String
    public let basalJSONPath: String
    public let chatTemplatePath: String
    public let calibrationPath: String
    public let provenancePath: String
    public let basalBaseSHA256: SHA256Digest
    public let fusedAdapterSHA256: SHA256Digest?
    public let inputContractSHA256: SHA256Digest
    public let runtimeEnvelopeSHA256: SHA256Digest
    public let minAppVersion: String
    public let minOSVersions: MinOSVersions
    public let derivedFrom: SHA256Digest?
    public let derivationRecipeSHA256: SHA256Digest?
    public let derivationRecordSHA256: SHA256Digest?
    public let trainingDatasetSHA256: SHA256Digest?
    public let measurementRecordSHA256: SHA256Digest?

    public init(
        profile: String,
        format: String,
        runtime: String,
        derivation: ModelDerivationKind,
        ledgerLoadIncrement: UInt64,
        tupleSHA256: SHA256Digest,
        modelPath: String,
        tokenizerPath: String,
        basalJSONPath: String,
        chatTemplatePath: String,
        calibrationPath: String,
        provenancePath: String,
        basalBaseSHA256: SHA256Digest,
        fusedAdapterSHA256: SHA256Digest? = nil,
        inputContractSHA256: SHA256Digest,
        runtimeEnvelopeSHA256: SHA256Digest,
        minAppVersion: String,
        minOSVersions: MinOSVersions,
        derivedFrom: SHA256Digest? = nil,
        derivationRecipeSHA256: SHA256Digest? = nil,
        derivationRecordSHA256: SHA256Digest? = nil,
        trainingDatasetSHA256: SHA256Digest? = nil,
        measurementRecordSHA256: SHA256Digest? = nil
    ) {
        self.profile = profile
        self.format = format
        self.runtime = runtime
        self.derivation = derivation
        self.ledgerLoadIncrement = ledgerLoadIncrement
        self.tupleSHA256 = tupleSHA256
        self.modelPath = modelPath
        self.tokenizerPath = tokenizerPath
        self.basalJSONPath = basalJSONPath
        self.chatTemplatePath = chatTemplatePath
        self.calibrationPath = calibrationPath
        self.provenancePath = provenancePath
        self.basalBaseSHA256 = basalBaseSHA256
        self.fusedAdapterSHA256 = fusedAdapterSHA256
        self.inputContractSHA256 = inputContractSHA256
        self.runtimeEnvelopeSHA256 = runtimeEnvelopeSHA256
        self.minAppVersion = minAppVersion
        self.minOSVersions = minOSVersions
        self.derivedFrom = derivedFrom
        self.derivationRecipeSHA256 = derivationRecipeSHA256
        self.derivationRecordSHA256 = derivationRecordSHA256
        self.trainingDatasetSHA256 = trainingDatasetSHA256
        self.measurementRecordSHA256 = measurementRecordSHA256
    }

    /// All six basal-directory and provenance blob paths referenced by this profile.
    public var referencedPaths: [(field: String, path: String)] {
        [
            ("model_path", modelPath),
            ("tokenizer_path", tokenizerPath),
            ("basal_json_path", basalJSONPath),
            ("chat_template_path", chatTemplatePath),
            ("calibration_path", calibrationPath),
            ("provenance_path", provenancePath),
        ]
    }

    /// Resolves the sole digest-bound tokenizer entry for this profile from `blobs`.
    public func tokenizerBinding(from blobs: [BlobEntry]) -> TokenizerDigestBinding? {
        blobs.first { $0.path == tokenizerPath }.map(TokenizerDigestBinding.init(blob:))
    }

    /// Computes section 32.4's RFC 8785 `tuple_sha256` over `[profileWithoutTupleHash, sortedBlobs]`.
    public func computeTupleSHA256(referencedBlobs: [BlobEntry]) -> SHA256Digest {
        let sortedBlobs = referencedBlobs.sorted { $0.path < $1.path }.map { $0.canonicalJSON() }
        let payload = CanonicalJSONValue.array([
            canonicalJSONWithoutTupleSHA256(),
            .array(sortedBlobs),
        ])
        return payload.canonicalSHA256()
    }

    private func canonicalJSONWithoutTupleSHA256() -> CanonicalJSONValue {
        var entries: [String: CanonicalJSONValue] = [
            "basal_base_sha256": .string(basalBaseSHA256.rawValue),
            "basal_json_path": .string(basalJSONPath),
            "calibration_path": .string(calibrationPath),
            "chat_template_path": .string(chatTemplatePath),
            "derivation": .string(derivation.rawValue),
            "format": .string(format),
            "input_contract_sha256": .string(inputContractSHA256.rawValue),
            "ledger_load_increment": .uint(ledgerLoadIncrement),
            "min_app_version": .string(minAppVersion),
            "min_os_versions": minOSVersions.canonicalJSON(),
            "model_path": .string(modelPath),
            "profile": .string(profile),
            "provenance_path": .string(provenancePath),
            "runtime": .string(runtime),
            "runtime_envelope_sha256": .string(runtimeEnvelopeSHA256.rawValue),
            "tokenizer_path": .string(tokenizerPath),
        ]
        addOptionalDigest("fused_adapter_sha256", fusedAdapterSHA256, to: &entries)
        addOptionalDigest("derived_from", derivedFrom, to: &entries)
        addOptionalDigest("derivation_recipe_sha256", derivationRecipeSHA256, to: &entries)
        addOptionalDigest("derivation_record_sha256", derivationRecordSHA256, to: &entries)
        addOptionalDigest("training_dataset_sha256", trainingDatasetSHA256, to: &entries)
        addOptionalDigest("measurement_record_sha256", measurementRecordSHA256, to: &entries)
        return .object(entries)
    }

    private func addOptionalDigest(
        _ key: String,
        _ digest: SHA256Digest?,
        to entries: inout [String: CanonicalJSONValue]
    ) {
        if let digest {
            entries[key] = .string(digest.rawValue)
        }
    }
}

/// Typed release envelope matching `secure-delivery.schema.json` `#/$defs/release`.
public struct ReleaseArtifactManifest: Equatable, Hashable, Sendable {
    public let schema: Int
    public let kind: String
    public let releaseKind: ReleaseKind
    public let releaseID: String
    public let sequence: UInt64
    public let createdAt: String?
    public let keyID: String?
    public let audience: String
    public let streamID: String
    public let trainedFilters: [TrainedFilterEntry]
    public let suggestedFilters: [SuggestedFilterEntry]
    public let blobs: [BlobEntry]
    public let profiles: [ProfileArtifactManifest]

    public init(
        schema: Int = 1,
        kind: String = "release",
        releaseKind: ReleaseKind,
        releaseID: String,
        sequence: UInt64,
        createdAt: String? = nil,
        keyID: String? = nil,
        audience: String,
        streamID: String,
        trainedFilters: [TrainedFilterEntry] = [],
        suggestedFilters: [SuggestedFilterEntry] = [],
        blobs: [BlobEntry],
        profiles: [ProfileArtifactManifest]
    ) {
        self.schema = schema
        self.kind = kind
        self.releaseKind = releaseKind
        self.releaseID = releaseID
        self.sequence = sequence
        self.createdAt = createdAt
        self.keyID = keyID
        self.audience = audience
        self.streamID = streamID
        self.trainedFilters = trainedFilters
        self.suggestedFilters = suggestedFilters
        self.blobs = blobs
        self.profiles = profiles
    }
}
