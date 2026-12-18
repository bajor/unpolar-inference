/// Single approved basal base model entry mirrored by `contract/basal-register.json`.
public struct BasalBaseEntry: Equatable, Hashable, Sendable {
    public let id: String
    public let source: String
    public let revision: String
    public let filename: String
    public let sha256: SHA256Digest
    public let bytes: UInt64
    public let architecture: String
    public let promptFormat: Int
    public let optionCodes: Int
    public let license: String
    public let allowedProfiles: Set<ModelProfileKind>

    public init(
        id: String,
        source: String,
        revision: String,
        filename: String,
        sha256: SHA256Digest,
        bytes: UInt64,
        architecture: String,
        promptFormat: Int,
        optionCodes: Int,
        license: String,
        allowedProfiles: Set<ModelProfileKind>
    ) {
        self.id = id
        self.source = source
        self.revision = revision
        self.filename = filename
        self.sha256 = sha256
        self.bytes = bytes
        self.architecture = architecture
        self.promptFormat = promptFormat
        self.optionCodes = optionCodes
        self.license = license
        self.allowedProfiles = allowedProfiles
    }
}

/// Register of approved basal base models checked by `ModelAdmission` (`REQ-BASAL-MODELS`).
public struct BasalBaseRegister: Equatable, Hashable, Sendable {
    public let schema: Int
    public let entries: [BasalBaseEntry]

    public init(schema: Int = 1, entries: [BasalBaseEntry]) {
        self.schema = schema
        self.entries = entries
    }

    public func entry(for digest: SHA256Digest) -> BasalBaseEntry? {
        entries.first { $0.sha256 == digest }
    }

    /// Authoritative R1 basal base register matching `contract/basal-register.json` 1:1.
    public static let defaultR1: BasalBaseRegister = {
        guard
            let picoSHA256 = SHA256Digest(
                rawValue: "f8ef7349c730fca055c01255cdaa5c7b94848285d634b61996bbde5835437354"
            )
        else {
            preconditionFailure("Invalid built-in basal-omni-pico SHA-256 digest")
        }
        return BasalBaseRegister(
            schema: 1,
            entries: [
                BasalBaseEntry(
                    id: "basal-omni-pico-q8_0",
                    source: "https://huggingface.co/Remek/basal-omni-pico-GGUF",
                    revision: "f13a8cd528e446dc705131373371e0755e3ad1cf",
                    filename: "basal-omni-pico-Q8_0.gguf",
                    sha256: picoSHA256,
                    bytes: 811_843_104,
                    architecture: "qwen35",
                    promptFormat: 2,
                    optionCodes: 255,
                    license: "Apache-2.0",
                    allowedProfiles: [.macosDecision, .iosDecision]
                )
            ]
        )
    }()
}
