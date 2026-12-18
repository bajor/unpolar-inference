import DecisionContract

/// Pure manifest, lineage, and DEC-02 validator (`MODEL-01/03/04`, `DEC-02`, `PERF-08`, `PURE-01`).
public enum ArtifactValidation: Sendable {
    public static func validate(
        _ input: ArtifactInspectionInput,
        against spec: ProfileContractSpec,
        basalRegister: BasalBaseRegister = .defaultR1
    ) -> ArtifactAdmissionResult {
        var reasons: [ArtifactRefusalReason] = []
        ReleaseEnvelopeValidator.validateSpec(
            spec,
            targetProfile: input.targetProfile,
            reasons: &reasons
        )
        let blobsByPath = ReleaseEnvelopeValidator.validateRelease(
            input.manifest,
            reasons: &reasons
        )

        guard
            let profile = ReleaseEnvelopeValidator.selectProfile(
                from: input.manifest.profiles,
                expected: input.targetProfile,
                reasons: &reasons
            )
        else {
            return .refused(reasons)
        }

        let context = ValidationContext(
            input: input,
            profile: profile,
            spec: spec,
            blobsByPath: blobsByPath
        )
        validateProfileFields(context, reasons: &reasons)
        let modelBytes = validateBlobsAndCap(context, reasons: &reasons)
        let baseEntry = LineageValidator.validate(
            profile: profile,
            input: input,
            modelBlob: blobsByPath[profile.modelPath],
            basalRegister: basalRegister,
            reasons: &reasons
        )
        BasalMetadataValidator.validate(input.basalMetadata, reasons: &reasons)

        return finalizeAdmission(
            context: context,
            modelBytes: modelBytes,
            baseEntry: baseEntry,
            reasons: reasons
        )
    }

    private struct ValidationContext {
        let input: ArtifactInspectionInput
        let profile: ProfileArtifactManifest
        let spec: ProfileContractSpec
        let blobsByPath: [String: BlobEntry]

        var target: ModelProfileKind {
            input.targetProfile
        }
    }

    private static func finalizeAdmission(
        context: ValidationContext,
        modelBytes: UInt64?,
        baseEntry: BasalBaseEntry?,
        reasons: [ArtifactRefusalReason]
    ) -> ArtifactAdmissionResult {
        guard reasons.isEmpty else {
            return .refused(reasons)
        }
        guard let admittedBase = baseEntry, let bytes = modelBytes else {
            return .refused([
                .missingOrContradictingContractField(
                    field: "profile",
                    detail: "missing validated base or model blob"
                )
            ])
        }
        return .admitted(
            AdmittedArtifact(
                releaseID: context.input.manifest.releaseID,
                releaseKind: context.input.manifest.releaseKind,
                profile: context.target,
                tupleSHA256: context.profile.tupleSHA256,
                modelBytes: bytes,
                ledgerLoadIncrement: context.profile.ledgerLoadIncrement,
                basalBase: admittedBase
            )
        )
    }

    private static func validateProfileFields(
        _ context: ValidationContext,
        reasons: inout [ArtifactRefusalReason]
    ) {
        let profile = context.profile
        if profile.format != "gguf" {
            appendField("format", "expected 'gguf', got '\(profile.format)'", to: &reasons)
        }
        if !context.spec.supportedRuntimes.contains(profile.runtime) {
            reasons.append(.unsupportedRuntime(runtime: profile.runtime))
        }
        if !ContractFormatRules.isValidSemver(profile.minAppVersion) {
            appendField(
                "min_app_version",
                "invalid semantic version '\(profile.minAppVersion)'",
                to: &reasons
            )
        }
        validateMinOSVersions(profile.minOSVersions, target: context.target, reasons: &reasons)
        validateContractDigests(profile, spec: context.spec, reasons: &reasons)
    }

    private static func validateContractDigests(
        _ profile: ProfileArtifactManifest,
        spec: ProfileContractSpec,
        reasons: inout [ArtifactRefusalReason]
    ) {
        let incrementMismatch =
            spec.engineLoadIncrementBytes.map { profile.ledgerLoadIncrement != $0 } ?? false
        if incrementMismatch {
            appendField(
                "ledger_load_increment",
                "does not match contract engine_load_increment_bytes",
                to: &reasons
            )
        }
        if profile.inputContractSHA256 != spec.expectedInputContractSHA256 {
            appendField(
                "input_contract_sha256",
                "does not match canonical RFC 8785 input contract digest",
                to: &reasons
            )
        }
        if profile.runtimeEnvelopeSHA256 != spec.expectedRuntimeEnvelopeSHA256 {
            reasons.append(
                .runtimeEnvelopeMismatch(
                    expected: spec.expectedRuntimeEnvelopeSHA256,
                    actual: profile.runtimeEnvelopeSHA256
                )
            )
        }
    }

    private static func validateMinOSVersions(
        _ versions: MinOSVersions,
        target: ModelProfileKind,
        reasons: inout [ArtifactRefusalReason]
    ) {
        let labeled: [(String, String?)] = [
            ("min_os_versions.ios", versions.ios),
            ("min_os_versions.ipados", versions.ipados),
            ("min_os_versions.macos", versions.macos),
        ]
        for (field, version) in labeled {
            if let version, !ContractFormatRules.isValidMajorMinor(version) {
                appendField(field, "invalid version '\(version)'", to: &reasons)
            }
        }
        switch target {
        case .iosDecision:
            if versions.ios == nil || versions.ipados == nil {
                appendField(
                    "min_os_versions",
                    "ios-decision requires both ios and ipados versions",
                    to: &reasons
                )
            }
        case .macosDecision:
            if versions.macos == nil {
                appendField(
                    "min_os_versions",
                    "macos-decision requires macos version",
                    to: &reasons
                )
            }
        }
    }

    private static func validateBlobsAndCap(
        _ context: ValidationContext,
        reasons: inout [ArtifactRefusalReason]
    ) -> UInt64? {
        let profile = context.profile
        let referencedBlobs = collectReferencedBlobs(context, reasons: &reasons)
        if referencedBlobs.count == profile.referencedPaths.count {
            let expectedTuple = profile.computeTupleSHA256(referencedBlobs: referencedBlobs)
            if profile.tupleSHA256 != expectedTuple {
                appendField(
                    "tuple_sha256",
                    "does not match canonical RFC 8785 tuple digest",
                    to: &reasons
                )
            }
        }
        guard let modelBlob = context.blobsByPath[profile.modelPath] else {
            return nil
        }
        let observedBytes = context.input.fileDigests[profile.modelPath]?.bytes ?? modelBlob.bytes
        let effectiveBytes = max(modelBlob.bytes, observedBytes)
        if effectiveBytes > context.spec.modelArtifactCapBytes {
            reasons.append(
                .artifactBytesOverCap(
                    profile: context.target,
                    actualBytes: effectiveBytes,
                    capBytes: context.spec.modelArtifactCapBytes
                )
            )
        }
        return modelBlob.bytes
    }

    private static func collectReferencedBlobs(
        _ context: ValidationContext,
        reasons: inout [ArtifactRefusalReason]
    ) -> [BlobEntry] {
        var seenPaths: Set<String> = []
        var referencedBlobs: [BlobEntry] = []
        for (field, path) in context.profile.referencedPaths {
            guard seenPaths.insert(path).inserted else {
                appendField(field, "aliases already referenced path '\(path)'", to: &reasons)
                continue
            }
            guard let blob = context.blobsByPath[path] else {
                appendField(field, "path '\(path)' is not listed in blobs", to: &reasons)
                continue
            }
            referencedBlobs.append(blob)
            guard let observed = context.input.fileDigests[path] else {
                appendField(field, "missing observed digest for '\(path)'", to: &reasons)
                continue
            }
            if observed.bytes != blob.bytes || observed.sha256 != blob.sha256 {
                appendField(field, "observed digest or size mismatches manifest", to: &reasons)
            }
        }
        return referencedBlobs
    }

    private static func appendField(
        _ field: String,
        _ detail: String,
        to reasons: inout [ArtifactRefusalReason]
    ) {
        reasons.append(.missingOrContradictingContractField(field: field, detail: detail))
    }
}
