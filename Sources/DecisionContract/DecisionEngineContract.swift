/// Resolved prompt language reported in `ObservationProvenance` (`FORMAT2.md` §3.3).
public enum DecisionLanguage: String, Equatable, Hashable, CaseIterable, Sendable {
    case english = "en"
    case polish = "pl"
}

/// Validation errors thrown when constructing a `PromptQuestion` (`DEC-01`, `PRIV-03`).
public enum PromptQuestionValidationError: Error, Equatable, Hashable, Sendable {
    case emptyQuestion
    case invalidAnswerCount(Int)
    case emptyAnswer(index: Int)
}

extension PromptQuestionValidationError: CustomStringConvertible {
    public var description: String {
        switch self {
        case .emptyQuestion:
            return "DEC-01: prompt question text must be non-empty"
        case .invalidAnswerCount(let count):
            return "DEC-01: prompt question must provide 2...255 answers (got \(count))"
        case .emptyAnswer(let index):
            return "DEC-01: prompt question answer at index \(index) must be non-empty"
        }
    }
}

/// Policy-free model tuple identity passed to `DecisionEngine` (`072`, `ADR-0037`).
///
/// Carries no consumer identifiers (`SiteId`, `BoundedItem`) or filesystem paths and omits
/// `CustomStringConvertible` (`PRIV-03`).
public struct ModelTuple: Equatable, Hashable, Sendable {
    public let profile: ModelProfileKind
    public let tupleSHA256: SHA256Digest
    public let tokenizerDigest: SHA256Digest
    public let runtimeBinaryDigest: SHA256Digest
    public let nUbatch: Int

    public init(
        profile: ModelProfileKind,
        tupleSHA256: SHA256Digest,
        tokenizerDigest: SHA256Digest,
        runtimeBinaryDigest: SHA256Digest,
        nUbatch: Int
    ) throws(PreparationStampValidationError) {
        guard nUbatch > 0 else {
            throw .invalidNUbatch(nUbatch)
        }
        self.profile = profile
        self.tupleSHA256 = tupleSHA256
        self.tokenizerDigest = tokenizerDigest
        self.runtimeBinaryDigest = runtimeBinaryDigest
        self.nUbatch = nUbatch
    }
}

/// Policy-free choice question asked inside `DecisionEngine.withStateSession(...)` (`072`).
///
/// Carries no fixed `language:`, hiding-answer set, or threshold (`ADR-0066`) and omits
/// `CustomStringConvertible` so user question text cannot leak into logs (`PRIV-03`).
public struct PromptQuestion: Equatable, Hashable, Sendable {
    public static let minAnswers = 2
    public static let maxAnswers = 255

    public let questionText: String
    public let answers: [String]
    public let questionDigest: SHA256Digest

    public init(
        questionText: String,
        answers: [String],
        questionDigest: SHA256Digest? = nil
    ) throws(PromptQuestionValidationError) {
        guard !questionText.isEmpty else {
            throw .emptyQuestion
        }
        guard (Self.minAnswers...Self.maxAnswers).contains(answers.count) else {
            throw .invalidAnswerCount(answers.count)
        }
        for (index, answer) in answers.enumerated() where answer.isEmpty {
            throw .emptyAnswer(index: index)
        }
        self.questionText = questionText
        self.answers = answers
        self.questionDigest =
            questionDigest ?? Self.canonicalDigest(questionText: questionText, answers: answers)
    }

    public static func canonicalDigest(
        questionText: String,
        answers: [String]
    ) -> SHA256Digest {
        CanonicalJSONValue.object([
            "answers": .array(answers.map { .string($0) }),
            "question": .string(questionText),
        ]).canonicalSHA256()
    }
}

/// Provenance attached to every `FilterObservation.answered` result (`section 7`).
public struct ObservationProvenance: Equatable, Hashable, Sendable {
    public let modelTuple: ModelTuple
    public let language: DecisionLanguage
    public let stateReuseUsed: Bool
    public let stateWasCapped: Bool
    public let reusedStatePrefixTokens: Int

    public init(
        modelTuple: ModelTuple,
        language: DecisionLanguage,
        stateReuseUsed: Bool,
        stateWasCapped: Bool,
        reusedStatePrefixTokens: Int
    ) {
        self.modelTuple = modelTuple
        self.language = language
        self.stateReuseUsed = stateReuseUsed
        self.stateWasCapped = stateWasCapped
        self.reusedStatePrefixTokens = reusedStatePrefixTokens
    }
}

/// Typed, privacy-safe unavailability reason returned in `FilterObservation.unavailable` (`072`).
public enum DecisionUnavailableReason: Equatable, Hashable, Sendable {
    case notLoaded
    case modelTupleMismatch(loaded: SHA256Digest, requested: SHA256Digest)
    case promptTooLong(tokenCount: Int, nCtx: Int)
    case decodeFailed(code: Int32)
    case nonFiniteReadout
    case invalidPrompt(String)
}

extension DecisionUnavailableReason: CustomStringConvertible {
    public var description: String {
        switch self {
        case .notLoaded:
            return "DecisionEngine: no model is currently loaded"
        case .modelTupleMismatch(let loaded, let requested):
            return "DecisionEngine: requested model tuple \(requested.rawValue) "
                + "does not match loaded tuple \(loaded.rawValue)"
        case .promptTooLong(let tokenCount, let nCtx):
            return "DecisionEngine: prompt of \(tokenCount) tokens exceeds n_ctx \(nCtx)"
        case .decodeFailed(let code):
            return "DecisionEngine: llama_decode failed with status \(code)"
        case .nonFiniteReadout:
            return "DecisionEngine: readout produced non-finite or mismatched probabilities"
        case .invalidPrompt(let detail):
            return "DecisionEngine: invalid prompt (\(detail))"
        }
    }
}

/// Policy-free engine readout sum returned by `DecisionStateSession.ask(question:)` (`section 7`).
public enum FilterObservation: Equatable, Sendable {
    case answered(
        probabilities: [Float],
        questionDigest: SHA256Digest,
        provenance: ObservationProvenance
    )
    case unavailable(DecisionUnavailableReason)

    /// Constructs `.answered` only when `probabilities` matches `question.answers.count` with
    /// finite values in `0...1`; otherwise returns `.unavailable(.nonFiniteReadout)`.
    public static func makeAnswered(
        probabilities: [Float],
        for question: PromptQuestion,
        provenance: ObservationProvenance
    ) -> FilterObservation {
        guard probabilities.count == question.answers.count,
            probabilities.allSatisfy({ $0.isFinite && $0 >= 0.0 && $0 <= 1.0 })
        else {
            return .unavailable(.nonFiniteReadout)
        }
        return .answered(
            probabilities: probabilities,
            questionDigest: question.questionDigest,
            provenance: provenance
        )
    }
}

/// Memory footprint snapshot reported by `DecisionEngine.footprintReport()` (`072`, `ADR-0072`).
public struct EngineFootprintReport: Equatable, Hashable, Sendable {
    public let isLoaded: Bool
    public let profile: ModelProfileKind?
    public let loadedTupleSHA256: SHA256Digest?
    public let physicalFootprintBytes: UInt64
    public let physicalFootprintPeakBytes: UInt64
    public let mappedModelBytes: UInt64
    public let stateReuseMode: StateReuseMode?

    public init(
        isLoaded: Bool,
        profile: ModelProfileKind?,
        loadedTupleSHA256: SHA256Digest?,
        physicalFootprintBytes: UInt64,
        physicalFootprintPeakBytes: UInt64,
        mappedModelBytes: UInt64,
        stateReuseMode: StateReuseMode?
    ) {
        self.isLoaded = isLoaded
        self.profile = profile
        self.loadedTupleSHA256 = loadedTupleSHA256
        self.physicalFootprintBytes = physicalFootprintBytes
        self.physicalFootprintPeakBytes = physicalFootprintPeakBytes
        self.mappedModelBytes = mappedModelBytes
        self.stateReuseMode = stateReuseMode
    }

    public var physicalFootprintMiB: MiB {
        MiB(bytes: physicalFootprintBytes)
    }

    public var physicalFootprintPeakMiB: MiB {
        MiB(bytes: physicalFootprintPeakBytes)
    }
}
