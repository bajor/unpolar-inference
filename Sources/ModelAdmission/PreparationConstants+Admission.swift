import DecisionContract

extension PreparationConstants {
    /// Builds compiled preparation constants from an admitted artifact and validated `RuntimeSettings`.
    public init(
        admitted: AdmittedArtifact,
        runtimeSettings: RuntimeSettings
    ) throws(PreparationStampValidationError) {
        try self.init(
            artifactDigest: admitted.tupleSHA256,
            artifactValidationVersion: ArtifactValidation.version,
            runtimeBinaryDigest: runtimeSettings.expectedBinarySHA256,
            tokenizerDigest: admitted.tokenizerBinding.sha256,
            nUbatch: runtimeSettings.nUbatch
        )
    }
}
