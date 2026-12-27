import DecisionContract

/// Pure validator for profile blob references, observed digests, tuple hash, and byte caps.
enum BlobDigestValidator {
    struct ValidationOutput {
        let modelBytes: UInt64?
        let tokenizerBinding: TokenizerDigestBinding?
    }

    static func validate(
        profile: ProfileArtifactManifest,
        input: ArtifactInspectionInput,
        blobsByPath: [String: BlobEntry],
        spec: ProfileContractSpec,
        reasons: inout [ArtifactRefusalReason]
    ) -> ValidationOutput {
        let referencedBlobs = collectReferencedBlobs(
            profile: profile,
            blobsByPath: blobsByPath,
            fileDigests: input.fileDigests,
            reasons: &reasons
        )
        validateUnexpectedOrExtraFiles(
            fileDigests: input.fileDigests,
            blobsByPath: blobsByPath,
            referencedPaths: Set(referencedBlobs.map(\.path)),
            reasons: &reasons
        )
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
        let modelBytes = validateModelByteCap(
            profile: profile,
            input: input,
            blobsByPath: blobsByPath,
            spec: spec,
            reasons: &reasons
        )
        let tokenizerBinding = blobsByPath[profile.tokenizerPath].map(
            TokenizerDigestBinding.init(blob:)
        )
        return ValidationOutput(modelBytes: modelBytes, tokenizerBinding: tokenizerBinding)
    }

    private static func validateModelByteCap(
        profile: ProfileArtifactManifest,
        input: ArtifactInspectionInput,
        blobsByPath: [String: BlobEntry],
        spec: ProfileContractSpec,
        reasons: inout [ArtifactRefusalReason]
    ) -> UInt64? {
        guard let modelBlob = blobsByPath[profile.modelPath] else {
            return nil
        }
        let observedBytes = input.fileDigests[profile.modelPath]?.bytes ?? modelBlob.bytes
        let effectiveBytes = max(modelBlob.bytes, observedBytes)
        if effectiveBytes > spec.modelArtifactCapBytes {
            reasons.append(
                .artifactBytesOverCap(
                    profile: input.targetProfile,
                    actualBytes: effectiveBytes,
                    capBytes: spec.modelArtifactCapBytes
                )
            )
        }
        return modelBlob.bytes
    }

    private static func collectReferencedBlobs(
        profile: ProfileArtifactManifest,
        blobsByPath: [String: BlobEntry],
        fileDigests: [String: BlobDigestSnapshot],
        reasons: inout [ArtifactRefusalReason]
    ) -> [BlobEntry] {
        var seenPaths: Set<String> = []
        var referencedBlobs: [BlobEntry] = []
        for (field, path) in profile.referencedPaths {
            guard seenPaths.insert(path).inserted else {
                appendField(field, "aliases already referenced path '\(path)'", to: &reasons)
                continue
            }
            guard let blob = blobsByPath[path] else {
                appendField(field, "path '\(path)' is not listed in blobs", to: &reasons)
                continue
            }
            referencedBlobs.append(blob)
            guard let observed = fileDigests[path] else {
                appendField(field, "missing observed digest for '\(path)'", to: &reasons)
                continue
            }
            if observed.bytes != blob.bytes || observed.sha256 != blob.sha256 {
                if field == "tokenizer_path" {
                    reasons.append(
                        .tokenizerDigestMismatch(
                            path: path,
                            expectedSHA256: blob.sha256,
                            expectedBytes: blob.bytes,
                            actualSHA256: observed.sha256,
                            actualBytes: observed.bytes
                        )
                    )
                } else {
                    appendField(field, "observed digest or size mismatches manifest", to: &reasons)
                }
            }
        }
        return referencedBlobs
    }

    private static func validateUnexpectedOrExtraFiles(
        fileDigests: [String: BlobDigestSnapshot],
        blobsByPath: [String: BlobEntry],
        referencedPaths: Set<String>,
        reasons: inout [ArtifactRefusalReason]
    ) {
        for path in fileDigests.keys.sorted() where !referencedPaths.contains(path) {
            guard let listedBlob = blobsByPath[path] else {
                appendField(
                    "blobs",
                    "unexpected file '\(path)' not listed in manifest",
                    to: &reasons
                )
                continue
            }
            let observed = fileDigests[path]
            let mismatch =
                observed.map { $0.bytes != listedBlob.bytes || $0.sha256 != listedBlob.sha256 }
                ?? false
            if mismatch {
                appendField(
                    "blobs",
                    "observed digest or size mismatches manifest for '\(path)'",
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
