import DecisionContract

extension PreparationConstants {
    /// Builds compiled preparation constants from an admitted artifact and validated `RuntimeSettings`.
    public init(
        admitted: AdmittedArtifact,
        runtimeSettings: RuntimeSettings,
        artifactValidationVersion: Int = ArtifactValidation.version
    ) throws(PreparationStampValidationError) {
        try self.init(
            artifactDigest: admitted.tupleSHA256,
            artifactValidationVersion: artifactValidationVersion,
            runtimeBinaryDigest: runtimeSettings.expectedBinarySHA256,
            tokenizerDigest: admitted.tokenizerBinding.sha256,
            nUbatch: runtimeSettings.nUbatch
        )
    }
}
