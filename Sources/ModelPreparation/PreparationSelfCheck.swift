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

/// Injectable boundary for the `ModelPreparation` self-check step (`070`).
///
/// Production callers use `LiveBasalSelfCheckRunner`, which loads the artifact read-only via
/// `BasalRuntime.load` (verifying all 255 option codes), runs one synthetic fixture decision,
/// and unloads immediately before the caller writes the `PreparationStamp`.
public protocol PreparationSelfCheckRunner: Sendable {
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

    private let loader: RuntimeLoader

    public init(loader: RuntimeLoader = RuntimeLoader()) {
        self.loader = loader
    }

    public func runSelfCheck(
        releaseDirectory: URL,
        profile: ProfileArtifactManifest,
        blobs: [BlobEntry],
        settings: RuntimeSettings,
        deadline: MonotonicDeadline?
    ) throws(ModelPreparationError) -> PreparationSelfCheckOutcome {
        let modelDir: BasalModelDirectory
        let runtime: BasalRuntime
        do {
            modelDir = try BasalModelDirectory.loadBound(
                releaseDirectory: releaseDirectory,
                profile: profile,
                blobs: blobs,
                calibrationMode: .directoryDefault
            )
            runtime = try BasalRuntime.load(
                modelDirectory: modelDir,
                settings: settings,
                loader: loader,
                deadline: deadline
            )
        } catch let err {
            throw Self.mapRuntimeError(err)
        }
        defer { runtime.unload() }

        guard runtime.optionCodeTokenIDs.count == Format2OptionCodes.maxOptions else {
            throw .selfCheckFailed(
                detail: "expected \(Format2OptionCodes.maxOptions) validated option codes, "
                    + "got \(runtime.optionCodeTokenIDs.count)"
            )
        }
        let evaluation = try evaluateFixtureQuestion(on: runtime, settings: settings)
        try validateProbabilities(evaluation.calibratedProbabilities)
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
            throw .selfCheckFailed(detail: String(describing: error))
        }
    }

    private func validateProbabilities(
        _ probabilities: [Float]
    ) throws(ModelPreparationError) {
        guard probabilities.count == Self.fixtureOptions.count else {
            throw .selfCheckFailed(
                detail: "fixture decision returned \(probabilities.count) probabilities, "
                    + "expected \(Self.fixtureOptions.count)"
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

    private static func mapRuntimeError(_ error: BasalRuntimeError) -> ModelPreparationError {
        if case .optionCodeNotSingleToken(let code, let detail) = error {
            return .selfCheckOptionCodeFailed(code: code, detail: detail)
        }
        return .selfCheckFailed(detail: error.description)
    }
}
