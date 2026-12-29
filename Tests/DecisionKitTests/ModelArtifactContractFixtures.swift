import DecisionContract
import ModelAdmission

struct BundledFixtureOptions {
    var spec: ProfileContractSpec?
    var profileNameOverride: String?
    var format = "gguf"
    var runtime = "llama.cpp"
    var derivation: ModelDerivationKind?
    var modelBytes: UInt64?
    var modelSHA256: SHA256Digest?
    var basalBaseSHA256 = ModelArtifactFixture.picoBaseSHA256
    var ledgerLoadIncrement: UInt64?
    var inputContractSHA256Override: SHA256Digest?
    var runtimeEnvelopeSHA256Override: SHA256Digest?
    var minAppVersion = "1.0.0"
    var minOSVersions: MinOSVersions?
    var derivedFrom: SHA256Digest??
    var derivationRecipeSHA256: SHA256Digest??
    var derivationRecordSHA256: SHA256Digest??
    var trainingDatasetSHA256: SHA256Digest?
    var measurementRecordSHA256: SHA256Digest?
    var basalMetadata = ModelArtifactFixture.validBasalMetadata()
}

enum ModelArtifactFixture {
    static let picoBaseSHA256 = BasalBaseRegister.defaultR1.entries[0].sha256
    static let picoTrimmedModelSHA256 = digest("pico-t-trimmed-gguf-fixture")
    static let macParentTupleSHA256 = digest("macos-primary-tuple-fixture")
    static let recipeSHA256 = digest("pico-t-derivation-recipe-fixture")
    static let derivationRecordSHA256 = digest("pico-t-derivation-record-fixture")
    static let tokenizerSHA256 = digest("tokenizer-json-fixture")
    static let basalJSONSHA256 = digest("basal-json-fixture")
    static let chatTemplateSHA256 = digest("chat-template-jinja-fixture")
    static let calibrationSHA256 = digest("calibration-json-fixture")
    static let provenanceSHA256 = digest("provenance-json-fixture")

    static func digest(_ seed: String) -> SHA256Digest {
        PureSHA256.hashUTF8(seed)
    }

    static func validBasalMetadata(
        promptFormat: Int? = 2,
        readoutKind: String? = "code logits",
        readoutCodeCount: Int? = 255,
        readoutPrefill: String? = "{\"answer\": \"",
        calibrationPromptFormat: Int? = 2,
        calibrationTemperaturePerPrim: [String: Double] = [
            "choice": 1.1,
            "noul": 1.9,
            "score": 1.4,
        ],
        calibrationTemperaturePerBucket: [String: [String: Double]] = [
            "choice": ["2-10": 1.1, "11-26": 1.0, "27-255": 1.1]
        ],
        optionCodeTokenCounts: [String: Int] = ["A": 1, "B": 1, "C": 1, "D": 1, "E": 1],
        optionCodeTokenIDs: [String: Int] = [
            "A": 31_928, "B": 31_936, "C": 31_935, "D": 31_934, "E": 31_952,
        ],
        declaredCategoryHead: String? = nil,
        bakedQuestions: [String] = [],
        ownPromptText: String? = nil,
        modelArchitecture: String? = "qwen35"
    ) -> BasalDirectoryDescriptor {
        BasalDirectoryDescriptor(
            promptFormat: promptFormat,
            readoutKind: readoutKind,
            readoutCodeCount: readoutCodeCount,
            readoutPrefill: readoutPrefill,
            calibrationPromptFormat: calibrationPromptFormat,
            calibrationTemperaturePerPrim: calibrationTemperaturePerPrim,
            calibrationTemperaturePerBucket: calibrationTemperaturePerBucket,
            optionCodeTokenCounts: optionCodeTokenCounts,
            optionCodeTokenIDs: optionCodeTokenIDs,
            declaredCategoryHead: declaredCategoryHead,
            bakedQuestions: bakedQuestions,
            ownPromptText: ownPromptText,
            modelArchitecture: modelArchitecture
        )
    }

    static func makeBundledInput(
        targetProfile: ModelProfileKind,
        configure: (inout BundledFixtureOptions) -> Void = { _ in }
    ) -> ArtifactInspectionInput {
        var options = BundledFixtureOptions()
        configure(&options)

        let spec = options.spec ?? ProfileContractSpec.defaultR1Spec(for: targetProfile)
        let derivation = options.derivation ?? (targetProfile == .iosDecision ? .trim : .none)
        let modelBytes =
            options.modelBytes ?? (targetProfile == .iosDecision ? 575_619_136 : 811_843_104)
        let modelSHA =
            options.modelSHA256
            ?? (derivation == .none ? options.basalBaseSHA256 : picoTrimmedModelSHA256)
        let blobs = makeProfileBlobs(
            prefix: targetProfile == .iosDecision ? "ios" : "macos",
            modelBytes: modelBytes,
            modelSHA256: modelSHA
        )
        let profile = buildProfile(
            targetProfile: targetProfile,
            spec: spec,
            derivation: derivation,
            blobs: blobs,
            options: options
        )
        let manifest = ReleaseArtifactManifest(
            releaseKind: .bundledDefault,
            releaseID: "r1-bundled-\(targetProfile.rawValue)-1",
            sequence: 1,
            keyID: nil,
            audience: "public",
            streamID: "r1-default",
            trainedFilters: [],
            blobs: blobs,
            profiles: [profile]
        )
        let digests = Dictionary(
            uniqueKeysWithValues: blobs.map {
                ($0.path, BlobDigestSnapshot(bytes: $0.bytes, sha256: $0.sha256))
            }
        )
        return ArtifactInspectionInput(
            manifest: manifest,
            targetProfile: targetProfile,
            fileDigests: digests,
            basalMetadata: options.basalMetadata
        )
    }

    private struct ProfileBuildContext {
        let targetProfile: ModelProfileKind
        let spec: ProfileContractSpec
        let derivation: ModelDerivationKind
        let blobs: [BlobEntry]
        let minOS: MinOSVersions
        let options: BundledFixtureOptions

        var defaultDerivedFrom: SHA256Digest? {
            derivation == .none ? nil : ModelArtifactFixture.macParentTupleSHA256
        }

        var defaultRecipe: SHA256Digest? {
            derivation == .none ? nil : ModelArtifactFixture.recipeSHA256
        }

        var defaultRecord: SHA256Digest? {
            derivation == .none ? nil : ModelArtifactFixture.derivationRecordSHA256
        }
    }

    private static func buildProfile(
        targetProfile: ModelProfileKind,
        spec: ProfileContractSpec,
        derivation: ModelDerivationKind,
        blobs: [BlobEntry],
        options: BundledFixtureOptions
    ) -> ProfileArtifactManifest {
        let minOS =
            options.minOSVersions
            ?? (targetProfile == .iosDecision
                ? MinOSVersions(ios: "26.0", ipados: "26.0")
                : MinOSVersions(macos: "26.0"))
        let context = ProfileBuildContext(
            targetProfile: targetProfile,
            spec: spec,
            derivation: derivation,
            blobs: blobs,
            minOS: minOS,
            options: options
        )
        let draft = makeProfileEntry(tupleSHA256: digest("placeholder"), context: context)
        let computedTuple = draft.computeTupleSHA256(referencedBlobs: blobs)
        return makeProfileEntry(tupleSHA256: computedTuple, context: context)
    }

    private static func makeProfileEntry(
        tupleSHA256: SHA256Digest,
        context: ProfileBuildContext
    ) -> ProfileArtifactManifest {
        let options = context.options
        return ProfileArtifactManifest(
            profile: options.profileNameOverride ?? context.targetProfile.rawValue,
            format: options.format,
            runtime: options.runtime,
            derivation: context.derivation,
            ledgerLoadIncrement: options.ledgerLoadIncrement
                ?? context.spec.engineLoadIncrementBytes
                ?? ProfileContractSpec.iosQualifiedLoadIncrementBytes,
            tupleSHA256: tupleSHA256,
            modelPath: context.blobs[0].path,
            tokenizerPath: context.blobs[1].path,
            basalJSONPath: context.blobs[2].path,
            chatTemplatePath: context.blobs[3].path,
            calibrationPath: context.blobs[4].path,
            provenancePath: context.blobs[5].path,
            basalBaseSHA256: options.basalBaseSHA256,
            inputContractSHA256: options.inputContractSHA256Override
                ?? context.spec.expectedInputContractSHA256,
            runtimeEnvelopeSHA256: options.runtimeEnvelopeSHA256Override
                ?? context.spec.expectedRuntimeEnvelopeSHA256,
            minAppVersion: options.minAppVersion,
            minOSVersions: context.minOS,
            derivedFrom: options.derivedFrom ?? context.defaultDerivedFrom,
            derivationRecipeSHA256: options.derivationRecipeSHA256 ?? context.defaultRecipe,
            derivationRecordSHA256: options.derivationRecordSHA256 ?? context.defaultRecord,
            trainingDatasetSHA256: options.trainingDatasetSHA256,
            measurementRecordSHA256: options.measurementRecordSHA256
        )
    }

    static func makeProfileBlobs(
        prefix: String,
        modelBytes: UInt64,
        modelSHA256: SHA256Digest
    ) -> [BlobEntry] {
        [
            BlobEntry(path: "\(prefix)/model.gguf", bytes: modelBytes, sha256: modelSHA256),
            BlobEntry(path: "\(prefix)/tokenizer.json", bytes: 4_096, sha256: tokenizerSHA256),
            BlobEntry(path: "\(prefix)/basal.json", bytes: 512, sha256: basalJSONSHA256),
            BlobEntry(
                path: "\(prefix)/chat_template.jinja",
                bytes: 256,
                sha256: chatTemplateSHA256
            ),
            BlobEntry(path: "\(prefix)/CALIBRATION.json", bytes: 1_024, sha256: calibrationSHA256),
            BlobEntry(path: "\(prefix)/provenance.json", bytes: 1_024, sha256: provenanceSHA256),
        ]
    }
}
