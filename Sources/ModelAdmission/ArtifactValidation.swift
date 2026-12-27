import DecisionContract

/// Pure manifest, lineage, and DEC-02 validator (`MODEL-01/03/04`, `DEC-02`, `PERF-08`, `PURE-01`).
public enum ArtifactValidation: Sendable {
    /// Compiled `ArtifactValidation` version bound into `PreparationStamp` (`MODEL-03`, `070`).
    public static let version: Int = ProfileContractSpec.currentR1ContractVersion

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

        validateProfileFields(profile, target: input.targetProfile, spec: spec, reasons: &reasons)
        let blobResult = BlobDigestValidator.validate(
            profile: profile,
            input: input,
            blobsByPath: blobsByPath,
            spec: spec,
            reasons: &reasons
        )
        let baseEntry = LineageValidator.validate(
            profile: profile,
            input: input,
            modelBlob: blobsByPath[profile.modelPath],
            basalRegister: basalRegister,
            reasons: &reasons
        )
        BasalMetadataValidator.validate(input.basalMetadata, reasons: &reasons)

        return finalizeAdmission(
            input: input,
            profile: profile,
            blobResult: blobResult,
            baseEntry: baseEntry,
            reasons: reasons
        )
    }

    private static func finalizeAdmission(
        input: ArtifactInspectionInput,
        profile: ProfileArtifactManifest,
        blobResult: BlobDigestValidator.ValidationOutput,
        baseEntry: BasalBaseEntry?,
        reasons: [ArtifactRefusalReason]
    ) -> ArtifactAdmissionResult {
        guard reasons.isEmpty else {
            return .refused(reasons)
        }
        guard let admittedBase = baseEntry,
            let bytes = blobResult.modelBytes,
            let tokenizerBinding = blobResult.tokenizerBinding
        else {
            return .refused([
                .missingOrContradictingContractField(
                    field: "profile",
                    detail: "missing validated base, tokenizer binding, or model blob"
                )
            ])
        }
        return .admitted(
            AdmittedArtifact(
                releaseID: input.manifest.releaseID,
                releaseKind: input.manifest.releaseKind,
                profile: input.targetProfile,
                tupleSHA256: profile.tupleSHA256,
                tokenizerBinding: tokenizerBinding,
                modelBytes: bytes,
                ledgerLoadIncrement: profile.ledgerLoadIncrement,
                basalBase: admittedBase
            )
        )
    }

    private static func validateProfileFields(
        _ profile: ProfileArtifactManifest,
        target: ModelProfileKind,
        spec: ProfileContractSpec,
        reasons: inout [ArtifactRefusalReason]
    ) {
        if profile.format != "gguf" {
            appendField("format", "expected 'gguf', got '\(profile.format)'", to: &reasons)
        }
        if !spec.supportedRuntimes.contains(profile.runtime) {
            reasons.append(.unsupportedRuntime(runtime: profile.runtime))
        }
        if !ContractFormatRules.isValidSemver(profile.minAppVersion) {
            appendField(
                "min_app_version",
                "invalid semantic version '\(profile.minAppVersion)'",
                to: &reasons
            )
        }
        validateMinOSVersions(profile.minOSVersions, target: target, reasons: &reasons)
        validateContractDigests(profile, spec: spec, reasons: &reasons)
    }

    private static func validateContractDigests(
        _ profile: ProfileArtifactManifest,
        spec: ProfileContractSpec,
        reasons: inout [ArtifactRefusalReason]
    ) {
        if profile.ledgerLoadIncrement > ContractFormatRules.maxSafeInteger {
            appendField(
                "ledger_load_increment",
                "exceeds schema maximum 9007199254740991",
                to: &reasons
            )
        }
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

    private static func appendField(
        _ field: String,
        _ detail: String,
        to reasons: inout [ArtifactRefusalReason]
    ) {
        reasons.append(.missingOrContradictingContractField(field: field, detail: detail))
    }
}
