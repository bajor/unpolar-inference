/// Observed size and SHA-256 digest of one artifact file without loading model weights.
public struct BlobDigestSnapshot: Equatable, Hashable, Sendable {
    public let bytes: UInt64
    public let sha256: SHA256Digest

    public init(bytes: UInt64, sha256: SHA256Digest) {
        self.bytes = bytes
        self.sha256 = sha256
    }
}

/// Pure parsed metadata of a basal model directory (`basal.json`, `CALIBRATION.json`, option codes).
public struct BasalDirectoryDescriptor: Equatable, Hashable, Sendable {
    public static let requiredPromptFormat = 2
    public static let requiredReadoutKind = "code logits"
    public static let requiredOptionCodeCount = 255
    public static let requiredReadoutPrefill = "{\"answer\": \""
    public static let minimumRequiredOptionCodes = ["A", "B", "C", "D", "E"]

    public let promptFormat: Int?
    public let readoutKind: String?
    public let readoutCodeCount: Int?
    public let readoutPrefill: String?
    public let calibrationPromptFormat: Int?
    public let calibrationTemperaturePerPrim: [String: Double]
    public let calibrationTemperaturePerBucket: [String: [String: Double]]
    public let optionCodeTokenCounts: [String: Int]
    public let optionCodeTokenIDs: [String: Int]
    public let declaredCategoryHead: String?
    public let bakedQuestions: [String]
    public let ownPromptText: String?
    public let modelArchitecture: String?

    public init(
        promptFormat: Int?,
        readoutKind: String?,
        readoutCodeCount: Int?,
        readoutPrefill: String?,
        calibrationPromptFormat: Int?,
        calibrationTemperaturePerPrim: [String: Double],
        calibrationTemperaturePerBucket: [String: [String: Double]] = [:],
        optionCodeTokenCounts: [String: Int],
        optionCodeTokenIDs: [String: Int],
        declaredCategoryHead: String? = nil,
        bakedQuestions: [String] = [],
        ownPromptText: String? = nil,
        modelArchitecture: String? = nil
    ) {
        self.promptFormat = promptFormat
        self.readoutKind = readoutKind
        self.readoutCodeCount = readoutCodeCount
        self.readoutPrefill = readoutPrefill
        self.calibrationPromptFormat = calibrationPromptFormat
        self.calibrationTemperaturePerPrim = calibrationTemperaturePerPrim
        self.calibrationTemperaturePerBucket = calibrationTemperaturePerBucket
        self.optionCodeTokenCounts = optionCodeTokenCounts
        self.optionCodeTokenIDs = optionCodeTokenIDs
        self.declaredCategoryHead = declaredCategoryHead
        self.bakedQuestions = bakedQuestions
        self.ownPromptText = ownPromptText
        self.modelArchitecture = modelArchitecture
    }
}

/// Complete pure input to `ArtifactValidation.validate(_:against:basalRegister:)`.
public struct ArtifactInspectionInput: Equatable, Hashable, Sendable {
    public let manifest: ReleaseArtifactManifest
    public let targetProfile: ModelProfileKind
    public let fileDigests: [String: BlobDigestSnapshot]
    public let basalMetadata: BasalDirectoryDescriptor

    public init(
        manifest: ReleaseArtifactManifest,
        targetProfile: ModelProfileKind,
        fileDigests: [String: BlobDigestSnapshot],
        basalMetadata: BasalDirectoryDescriptor
    ) {
        self.manifest = manifest
        self.targetProfile = targetProfile
        self.fileDigests = fileDigests
        self.basalMetadata = basalMetadata
    }
}
