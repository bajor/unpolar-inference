import DecisionContract

/// Pure validator for `secure-delivery.schema.json` `#/$defs/release` and envelope invariants.
enum ReleaseEnvelopeValidator {
    static func validateSpec(
        _ spec: ProfileContractSpec,
        targetProfile: ModelProfileKind,
        reasons: inout [ArtifactRefusalReason]
    ) {
        if spec.profile != targetProfile {
            reasons.append(.wrongProfile(expected: targetProfile, actual: spec.profile.rawValue))
        }
        validateMemoryBudget(spec, targetProfile: targetProfile, reasons: &reasons)
        let env = spec.envelope
        let validFixedFlags =
            env.loadMode == "mmap" && !env.useExtraBufts && env.kvUnified
            && env.flashAttnType == "disabled" && env.lazyMode == "off"
            && env.sequencesPerDecode == 1 && env.nRsSeq == 0
        if !validFixedFlags {
            appendField("envelope", "envelope violates fixed PERF-08 invariants", to: &reasons)
        }
        if let nSeq = env.nSeqMax, !(1...2).contains(nSeq) {
            appendField("envelope.n_seq_max", "n_seq_max must be 1 or 2", to: &reasons)
        }
        if let nSeq = env.nSeqMax, let nOut = env.nOutputsMax, nOut < nSeq {
            appendField(
                "envelope.n_outputs_max",
                "n_outputs_max must be at least n_seq_max",
                to: &reasons
            )
        }
        validatePlatformMetal(target: targetProfile, envelope: env, reasons: &reasons)
    }

    private static func validateMemoryBudget(
        _ spec: ProfileContractSpec,
        targetProfile: ModelProfileKind,
        reasons: inout [ArtifactRefusalReason]
    ) {
        let standardBudget = ProfileMemoryBudget.defaultR1(for: targetProfile)
        if spec.memoryBudget.profile != targetProfile {
            appendField(
                "memory_budget.profile",
                "memory budget profile must match \(targetProfile.rawValue)",
                to: &reasons
            )
        }
        if spec.memoryBudget.peakFootprintCapBytes > standardBudget.peakFootprintCapBytes {
            appendField(
                standardBudget.peakFootprintCapKey,
                "footprint cap exceeds binary R1 limit \(standardBudget.peakFootprintCapMiB) MiB",
                to: &reasons
            )
        }
        let maxArtifactBytes = standardBudget.modelArtifactCapBytes
        let exceedsArtifactCap =
            spec.modelArtifactCapBytes > maxArtifactBytes
            || spec.memoryBudget.modelArtifactCapBytes > maxArtifactBytes
            || spec.modelArtifactCapBytes != spec.memoryBudget.modelArtifactCapBytes
        if exceedsArtifactCap {
            appendField(
                "model_artifact_mib",
                "artifact cap must match budget and stay within \(standardBudget.modelArtifactCapMiB) MiB",
                to: &reasons
            )
        }
    }

    static func validateRelease(
        _ manifest: ReleaseArtifactManifest,
        reasons: inout [ArtifactRefusalReason]
    ) -> [String: BlobEntry] {
        if manifest.schema != 1 {
            appendField("schema", "must equal 1", to: &reasons)
        }
        if manifest.kind != "release" {
            appendField("kind", "must equal 'release'", to: &reasons)
        }
        validateIdentifier(manifest.releaseID, field: "release_id", reasons: &reasons)
        validateIdentifier(manifest.audience, field: "audience", reasons: &reasons)
        validateIdentifier(manifest.streamID, field: "stream_id", reasons: &reasons)
        if manifest.sequence < 1 || manifest.sequence > ContractFormatRules.maxSafeInteger {
            appendField("sequence", "must be in 1...9007199254740991", to: &reasons)
        }
        validateReleaseKind(manifest, reasons: &reasons)
        return indexAndValidateBlobs(manifest.blobs, reasons: &reasons)
    }

    static func selectProfile(
        from profiles: [ProfileArtifactManifest],
        expected: ModelProfileKind,
        reasons: inout [ArtifactRefusalReason]
    ) -> ProfileArtifactManifest? {
        guard !profiles.isEmpty else {
            return nil
        }
        var seenKinds: Set<ModelProfileKind> = []
        var matched: ProfileArtifactManifest?
        var sawInvalidProfileName = false
        for entry in profiles {
            guard let kind = ModelProfileKind(rawValue: entry.profile) else {
                sawInvalidProfileName = true
                reasons.append(.wrongProfile(expected: expected, actual: entry.profile))
                continue
            }
            if !seenKinds.insert(kind).inserted {
                reasons.append(.duplicateProfile(profile: kind))
                continue
            }
            if kind == expected {
                matched = entry
            }
        }
        if matched == nil && !sawInvalidProfileName {
            reasons.append(.wrongProfile(expected: expected, actual: profiles[0].profile))
        }
        return matched
    }

    private static func validatePlatformMetal(
        target: ModelProfileKind,
        envelope: RuntimeEnvelope,
        reasons: inout [ArtifactRefusalReason]
    ) {
        switch target {
        case .iosDecision:
            let iosInvalid =
                envelope.metal != .forbidden || envelope.backend != .cpu
                || envelope.gpuOffload != nil
            if iosInvalid {
                appendField(
                    "envelope.metal",
                    "ios-decision requires Metal-free CPU envelope",
                    to: &reasons
                )
            }
        case .macosDecision:
            let validGPU = envelope.gpuOffload.map {
                $0.nGPULayers == -1 && $0.splitMode == "none" && $0.offloadKQV && $0.opOffload
            }
            let macInvalid =
                envelope.metal != .required || envelope.backend != .metal || validGPU != true
            if macInvalid {
                appendField(
                    "envelope.metal",
                    "macos-decision requires full Metal GPU offload envelope",
                    to: &reasons
                )
            }
        }
    }

    private static func validateReleaseKind(
        _ manifest: ReleaseArtifactManifest,
        reasons: inout [ArtifactRefusalReason]
    ) {
        if let keyID = manifest.keyID {
            validateIdentifier(keyID, field: "key_id", reasons: &reasons)
        }
        switch manifest.releaseKind {
        case .bundledDefault:
            validateBundledDefault(manifest, reasons: &reasons)
        case .paired:
            if manifest.keyID == nil {
                appendField("key_id", "paired release requires key_id", to: &reasons)
            }
            let kinds = Set(manifest.profiles.compactMap { ModelProfileKind(rawValue: $0.profile) })
            if manifest.profiles.count != 2 || kinds != Set(ModelProfileKind.allCases) {
                appendField(
                    "profiles",
                    "paired release requires both ios-decision and macos-decision",
                    to: &reasons
                )
            }
        case .userImport:
            if manifest.keyID == nil {
                appendField("key_id", "user-import release requires key_id", to: &reasons)
            }
            if !(1...2).contains(manifest.profiles.count) {
                appendField("profiles", "user-import requires 1 or 2 profiles", to: &reasons)
            }
        }
    }

    private static func validateBundledDefault(
        _ manifest: ReleaseArtifactManifest,
        reasons: inout [ArtifactRefusalReason]
    ) {
        if manifest.audience != "public" {
            appendField("audience", "bundled-default requires audience 'public'", to: &reasons)
        }
        if !manifest.trainedFilters.isEmpty {
            appendField(
                "trained_filters",
                "bundled-default requires empty trained_filters",
                to: &reasons
            )
        }
        if manifest.profiles.count != 1 {
            appendField("profiles", "bundled-default requires exactly 1 profile", to: &reasons)
        }
    }

    private static func indexAndValidateBlobs(
        _ blobs: [BlobEntry],
        reasons: inout [ArtifactRefusalReason]
    ) -> [String: BlobEntry] {
        guard !blobs.isEmpty && blobs.count <= 1024 else {
            appendField("blobs", "release must list between 1 and 1024 blobs", to: &reasons)
            return [:]
        }
        var byPath: [String: BlobEntry] = [:]
        for blob in blobs {
            if !ContractFormatRules.isValidRelativePath(blob.path) {
                appendField("blobs.path", "invalid blob path '\(blob.path)'", to: &reasons)
                continue
            }
            if blob.bytes < 1 || blob.bytes > ContractFormatRules.maxSafeInteger {
                appendField(
                    "blobs.bytes",
                    "blob '\(blob.path)' bytes must be in 1...9007199254740991",
                    to: &reasons
                )
            }
            if byPath[blob.path] != nil {
                appendField("blobs.path", "duplicate blob path '\(blob.path)'", to: &reasons)
                continue
            }
            byPath[blob.path] = blob
        }
        return byPath
    }

    private static func validateIdentifier(
        _ value: String,
        field: String,
        reasons: inout [ArtifactRefusalReason]
    ) {
        if !ContractFormatRules.isValidIdentifier(value) {
            appendField(field, "must match [a-zA-Z0-9_-]{1,128}", to: &reasons)
        }
    }

    private static func appendField(
        _ field: String,
        _ detail: String,
        to reasons: inout [ArtifactRefusalReason]
    ) {
        reasons.append(.missingOrContradictingContractField(field: field, detail: detail))
    }
}
