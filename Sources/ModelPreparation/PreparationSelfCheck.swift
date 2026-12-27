import BasalRuntime
import DecisionContract
import Foundation

/// Outcome of the `ModelPreparation` runtime self-check (load, option codes, one fixture decision).
public struct PreparationSelfCheckOutcome: Equatable, Sendable {
    public let validatedOptionCodeCount: Int
    public let fixtureAnswer: Format2Answer
    public let calibratedProbabilities: [Float]

    public init(
        validatedOptionCodeCount: Int,
        fixtureAnswer: Format2Answer,
        calibratedProbabilities: [Float]
    ) {
        self.validatedOptionCodeCount = validatedOptionCodeCount
        self.fixtureAnswer = fixtureAnswer
        self.calibratedProbabilities = calibratedProbabilities
    }
}

/// Package-scoped boundary for the `ModelPreparation` self-check step (`070`).
///
/// External production callers always invoke `ModelPreparation.prepare(...)` backed by
/// `LiveBasalSelfCheckRunner` so the self-check cannot be bypassed with a no-op stub.
package protocol PreparationSelfCheckRunner: Sendable {
    func runSelfCheck(
        releaseDirectory: URL,
        profile: ProfileArtifactManifest,
        blobs: [BlobEntry],
        settings: RuntimeSettings,
        deadline: MonotonicDeadline?
    ) throws(ModelPreparationError) -> PreparationSelfCheckOutcome
}

/// Production self-check runner backed by `BasalRuntime` (`MMAP` read-only load, zero weight copy).
public struct LiveBasalSelfCheckRunner: PreparationSelfCheckRunner, Sendable {
    /// Synthetic non-sensitive English fixture state used exclusively during self-check (`PRIV-03`).
    public static let fixtureState = "The city library opens at nine every morning."
    public static let fixtureQuestionText = "Is this post a promotional advertisement?"
    public static let fixtureOptions = ["Yes", "No"]

    public init() {}

    public func runSelfCheck(
        releaseDirectory: URL,
        profile: ProfileArtifactManifest,
        blobs: [BlobEntry],
        settings: RuntimeSettings,
        deadline: MonotonicDeadline?
    ) throws(ModelPreparationError) -> PreparationSelfCheckOutcome {
        let runtime: BasalRuntime
        do {
            let modelDir = try BasalModelDirectory.loadBound(
                releaseDirectory: releaseDirectory,
                profile: profile,
                blobs: blobs,
                calibrationMode: .directoryDefault
            )
            runtime = try BasalRuntime.load(
                modelDirectory: modelDir,
                settings: settings,
                deadline: deadline
            )
        } catch let err {
            throw Self.mapRuntimeError(err)
        }
        defer { runtime.unload() }

        let evaluation = try evaluateFixtureQuestion(on: runtime, settings: settings)
        try Self.validateProbabilities(evaluation.calibratedProbabilities)
        return PreparationSelfCheckOutcome(
            validatedOptionCodeCount: runtime.optionCodeTokenIDs.count,
            fixtureAnswer: evaluation.answer,
            calibratedProbabilities: evaluation.calibratedProbabilities
        )
    }

    private func evaluateFixtureQuestion(
        on runtime: BasalRuntime,
        settings: RuntimeSettings
    ) throws(ModelPreparationError) -> Format2EvaluationResult {
        let question: Format2Question
        do {
            question = try Format2Question(
                name: "preparation_self_check",
                kind: .choice,
                instructions: Self.fixtureQuestionText,
                language: .english,
                keys: Self.fixtureOptions,
                options: Self.fixtureOptions
            )
        } catch {
            throw .selfCheckFailed(detail: error.description)
        }
        let maxStateTokens = Format2StateCapper.defaultMaxStateTokens(
            for: settings.profile,
            nCtx: settings.nCtx
        )
        do {
            return try runtime.withStateSession(
                stateText: Self.fixtureState,
                maxStateTokens: maxStateTokens
            ) { session in
                try session.ask(question: question, orders: 1)
            }
        } catch let err as BasalRuntimeError {
            throw Self.mapRuntimeError(err)
        } catch {
            throw .selfCheckFailed(detail: "unexpected self-check evaluation error")
        }
    }

    package static func validateProbabilities(
        _ probabilities: [Float]
    ) throws(ModelPreparationError) {
        guard probabilities.count == fixtureOptions.count else {
            throw .selfCheckFailed(
                detail: "fixture decision returned \(probabilities.count) probabilities, "
                    + "expected \(fixtureOptions.count)"
            )
        }
        var sum: Float = 0
        for prob in probabilities {
            guard prob.isFinite && prob >= 0 && prob <= 1 else {
                throw .selfCheckFailed(
                    detail: "fixture decision produced non-finite or out-of-range probability"
                )
            }
            sum += prob
        }
        guard abs(sum - 1.0) <= 1e-3 else {
            throw .selfCheckFailed(
                detail: "fixture decision probabilities summed to \(sum) instead of 1.0"
            )
        }
    }

    package static func mapRuntimeError(_ error: BasalRuntimeError) -> ModelPreparationError {
        switch error {
        case .optionCodeNotSingleToken(let code, let detail):
            return .selfCheckOptionCodeFailed(code: code, detail: detail)
        case .loadError(let loadErr):
            return .selfCheckFailed(detail: sanitizeLoadError(loadErr))
        case .invalidModelDirectory:
            return .selfCheckFailed(detail: "invalid model directory")
        case .tokenizerDigestMismatch(let path, _, _, _, _):
            let name = URL(fileURLWithPath: path).lastPathComponent
            return .selfCheckFailed(detail: "tokenizer digest mismatch for '\(name)'")
        case .tokenizationFailed, .invalidTokenizer:
            return .selfCheckFailed(detail: "tokenizer error during self-check")
        case .contextCreationFailed, .invalidBatchLimit, .promptExceedsContext,
            .decodeFailed, .logitsUnavailable, .runtimeUnloaded,
            .promptError, .calibrationError:
            return .selfCheckFailed(detail: error.description)
        }
    }

    private static func sanitizeLoadError(_ error: RuntimeLoadError) -> String {
        switch error {
        case .modelLoadFailed(_, let cancelled):
            let suffix = cancelled ? " (cancelled by monotonic deadline)" : ""
            return "failed to load model weights\(suffix)"
        case .invalidSettings(let violation):
            return violation.description
        case .backendViolation(let violation):
            return violation.description
        case .missingMetalDeviceOnMacOS:
            return "PERF-08: refusing macos-decision load without a Metal GPU device"
        }
    }
}
