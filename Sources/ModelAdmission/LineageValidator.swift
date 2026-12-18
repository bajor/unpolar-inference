import DecisionContract

/// Pure lineage and `MODEL-04` validator (`REQ-BASAL-MODELS`, `REQ-ONE-TRAINING`, `PURE-01`).
enum LineageValidator {
    static func validate(
        profile: ProfileArtifactManifest,
        input: ArtifactInspectionInput,
        modelBlob: BlobEntry?,
        basalRegister: BasalBaseRegister,
        reasons: inout [ArtifactRefusalReason]
    ) -> BasalBaseEntry? {
        let target = input.targetProfile
        let baseEntry = basalRegister.entry(for: profile.basalBaseSHA256)
        if let baseEntry, baseEntry.allowedProfiles.contains(target) {
            validateParentArchitecture(
                profile: profile,
                baseEntry: baseEntry,
                basalMetadata: input.basalMetadata,
                reasons: &reasons
            )
        } else {
            reasons.append(.unregisteredBasalBase(digest: profile.basalBaseSHA256))
        }
        validateDerivationRules(
            profile: profile,
            target: target,
            modelBlob: modelBlob,
            reasons: &reasons
        )
        return baseEntry
    }

    private static func validateParentArchitecture(
        profile: ProfileArtifactManifest,
        baseEntry: BasalBaseEntry,
        basalMetadata: BasalDirectoryDescriptor,
        reasons: inout [ArtifactRefusalReason]
    ) {
        if profile.architecture != baseEntry.architecture {
            reasons.append(
                .mismatchedParentArchitecture(
                    expected: baseEntry.architecture,
                    actual: profile.architecture
                )
            )
            return
        }
        let declaredMismatch =
            basalMetadata.modelArchitecture.map { $0 != baseEntry.architecture } ?? false
        if declaredMismatch, let declaredArch = basalMetadata.modelArchitecture {
            reasons.append(
                .mismatchedParentArchitecture(
                    expected: baseEntry.architecture,
                    actual: declaredArch
                )
            )
        }
    }

    private static func validateDerivationRules(
        profile: ProfileArtifactManifest,
        target: ModelProfileKind,
        modelBlob: BlobEntry?,
        reasons: inout [ArtifactRefusalReason]
    ) {
        let forbidTraining = target == .iosDecision || profile.derivation != .none
        if forbidTraining && profile.trainingDatasetSHA256 != nil {
            reasons.append(
                .trainingDatasetForbiddenOnDerivedOrIOS(
                    profile: target,
                    derivation: profile.derivation
                )
            )
        }
        switch (target, profile.derivation) {
        case (.macosDecision, .trim), (.macosDecision, .student):
            reasons.append(
                .invalidDerivationForProfile(profile: target, derivation: profile.derivation)
            )
        case (.iosDecision, .trim), (.iosDecision, .student):
            validateDerivedIOSLineage(profile, reasons: &reasons)
        case (.iosDecision, .none), (.macosDecision, .none):
            validateNoneDerivation(
                profile: profile,
                target: target,
                modelBlob: modelBlob,
                reasons: &reasons
            )
        }
    }

    private static func validateDerivedIOSLineage(
        _ profile: ProfileArtifactManifest,
        reasons: inout [ArtifactRefusalReason]
    ) {
        if profile.derivedFrom == nil {
            reasons.append(.missingDerivationLineage(field: "derived_from"))
        }
        if profile.derivationRecipeSHA256 == nil {
            reasons.append(.missingDerivationLineage(field: "derivation_recipe_sha256"))
        }
        if profile.derivationRecordSHA256 == nil {
            reasons.append(.missingDerivationLineage(field: "derivation_record_sha256"))
        }
    }

    private static func validateNoneDerivation(
        profile: ProfileArtifactManifest,
        target: ModelProfileKind,
        modelBlob: BlobEntry?,
        reasons: inout [ArtifactRefusalReason]
    ) {
        let hasUnexpectedDerivation =
            profile.derivedFrom != nil || profile.derivationRecipeSHA256 != nil
            || profile.derivationRecordSHA256 != nil
        if hasUnexpectedDerivation {
            reasons.append(
                .missingOrContradictingContractField(
                    field: "derivation",
                    detail: "derivation 'none' must omit derived_from and derivation digests"
                )
            )
        }
        if target == .iosDecision && profile.fusedAdapterSHA256 != nil {
            reasons.append(
                .missingOrContradictingContractField(
                    field: "fused_adapter_sha256",
                    detail: "ios-decision with derivation 'none' cannot carry a fused adapter"
                )
            )
        }
        let baseMismatch =
            profile.fusedAdapterSHA256 == nil
            && modelBlob.map { $0.sha256 != profile.basalBaseSHA256 } == true
        if baseMismatch, let modelBlob {
            reasons.append(.unregisteredBasalBase(digest: modelBlob.sha256))
        }
    }
}
