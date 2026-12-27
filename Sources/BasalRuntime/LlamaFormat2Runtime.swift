import DecisionContract
import Foundation
import LlamaRuntime

/// Evaluation metrics returned alongside a `Format2Answer`.
public struct Format2EvaluationResult: Equatable, Sendable {
    public let answer: Format2Answer
    public let calibratedProbabilities: [Float]
    public let inputTokenCount: Int
    public let longestPromptTokens: Int
    public let reusedStatePrefixTokens: Int
    public let stateWasCapped: Bool
    public let resolvedLanguage: Format2Language
}

/// Internal lock-guarded snapshot of one loaded model and its context session.
final class LoadedBasalState {
    let modelTuple: ModelTuple
    let modelDirectory: BasalModelDirectory
    let settings: RuntimeSettings
    let renderer: Format2PromptRenderer
    let optionCodeTokenIDs: [Int32]
    let modelHandle: LoadedModelHandle
    let contextSession: any LlamaContextSession
    let mappedModelBytes: UInt64

    init(
        modelTuple: ModelTuple,
        modelDirectory: BasalModelDirectory,
        settings: RuntimeSettings,
        renderer: Format2PromptRenderer,
        optionCodeTokenIDs: [Int32],
        modelHandle: LoadedModelHandle,
        contextSession: any LlamaContextSession,
        mappedModelBytes: UInt64
    ) {
        self.modelTuple = modelTuple
        self.modelDirectory = modelDirectory
        self.settings = settings
        self.renderer = renderer
        self.optionCodeTokenIDs = optionCodeTokenIDs
        self.modelHandle = modelHandle
        self.contextSession = contextSession
        self.mappedModelBytes = mappedModelBytes
    }

    var tokenizer: any Format2Tokenizer {
        SessionTokenizerAdapter(
            session: contextSession,
            normalizeNFC: modelDirectory.requiresNFCBeforeTokenize
        )
    }

    func tokenize(_ text: String) throws(BasalRuntimeError) -> [Int32] {
        try contextSession.tokenize(text, normalizeNFC: modelDirectory.requiresNFCBeforeTokenize)
    }

    func prefillSharedPrefix(tokens: [Int32]) throws(BasalRuntimeError) {
        try decodeSingleSequence(tokens: tokens, requestLogitsAtEnd: false)
    }

    func decodeSuffixFromSharedPrefix(
        prefixCount: Int,
        suffixTokens: [Int32],
        optionCount: Int
    ) throws(BasalRuntimeError) -> [Float]? {
        guard contextSession.copySequence(from: 0, to: 1) else {
            return nil
        }
        let chunks = try Format2PrefillPlanner.planChunks(
            tokens: suffixTokens,
            startPosition: Int32(prefixCount),
            seqID: 1,
            batchLimit: settings.nBatch,
            requestLogitsAtEnd: true
        )
        for chunk in chunks {
            try contextSession.decode(
                LlamaDecodeStep(
                    tokens: chunk.tokens,
                    startPosition: chunk.startPosition,
                    seqID: chunk.seqID,
                    sequenceCountPerToken: 1,
                    requestLogitsOnLastToken: chunk.requestLogitsOnLastToken
                )
            )
        }
        return try readCodeLogits(optionCount: optionCount)
    }

    func decodeFreshSingleSequence(
        tokens: [Int32],
        optionCount: Int
    ) throws(BasalRuntimeError) -> [Float] {
        try decodeSingleSequence(tokens: tokens, requestLogitsAtEnd: true)
        return try readCodeLogits(optionCount: optionCount)
    }

    func softmaxLogits(_ logits: [Float]) throws(BasalRuntimeError) -> [Float] {
        do {
            return try Format2Readout.softmax(codeLogits: logits)
        } catch {
            throw .calibrationError(error)
        }
    }

    func finishAnswer(
        question: Format2Question,
        orderProbabilities: [[Float]]
    ) throws(BasalRuntimeError) -> (answer: Format2Answer, calibrated: [Float]) {
        do {
            let combined: [Float]
            if orderProbabilities.count == 2 {
                combined = try Format2Readout.averageOrders(
                    forward: orderProbabilities[0],
                    reversed: orderProbabilities[1]
                )
            } else {
                combined = orderProbabilities[0]
            }
            let temp = modelDirectory.calibration.temperature(
                for: question.kind,
                optionCount: question.options.count
            )
            let calibrated = try Format2Readout.applyTemperature(combined, temperature: temp)
            let answer = try Format2Answer.assemble(
                question: question,
                calibratedProbabilities: calibrated
            )
            return (answer, calibrated)
        } catch {
            throw .calibrationError(error)
        }
    }

    private func decodeSingleSequence(
        tokens: [Int32],
        requestLogitsAtEnd: Bool
    ) throws(BasalRuntimeError) {
        try contextSession.clearMemory()
        let chunks = try Format2PrefillPlanner.planChunks(
            tokens: tokens,
            batchLimit: settings.nBatch,
            requestLogitsAtEnd: requestLogitsAtEnd
        )
        for chunk in chunks {
            try contextSession.decode(
                LlamaDecodeStep(
                    tokens: chunk.tokens,
                    startPosition: chunk.startPosition,
                    seqID: chunk.seqID,
                    sequenceCountPerToken: 1,
                    requestLogitsOnLastToken: chunk.requestLogitsOnLastToken
                )
            )
        }
    }

    private func readCodeLogits(optionCount: Int) throws(BasalRuntimeError) -> [Float] {
        let requestedIDs = Array(optionCodeTokenIDs.prefix(optionCount))
        guard requestedIDs.count == optionCount else {
            throw .logitsUnavailable
        }
        return try contextSession.readLogits(for: requestedIDs)
    }
}

private struct SessionTokenizerAdapter: Format2Tokenizer, @unchecked Sendable {
    let session: any LlamaContextSession
    let normalizeNFC: Bool

    func tokenize(_ text: String) throws(BasalRuntimeError) -> [Int32] {
        try session.tokenize(text, normalizeNFC: normalizeNFC)
    }
}

/// Scoped single-item state session reusing the tokenized state prefix across questions (`30.2`, `067`, `072`).
public final class BasalStateSession: DecisionStateSession {
    private var state: LoadedBasalState?
    public let cappedState: Format2CappedState
    public let modelTuple: ModelTuple
    private var activePrefixLanguage: Format2Language?
    private var activePrefixTokens: [Int32] = []
    private var sequenceCopyUnsupportedInSession = false

    public var stateWasCapped: Bool {
        cappedState.wasCapped
    }

    init(state: LoadedBasalState, cappedState: Format2CappedState, modelTuple: ModelTuple) {
        self.state = state
        self.cappedState = cappedState
        self.modelTuple = modelTuple
    }

    func invalidate() {
        state = nil
        activePrefixLanguage = nil
        activePrefixTokens = []
    }

    /// Policy-free `DecisionStateSession` entry point resolving EN/PL per `(stateText, question)`
    /// lazily in `seq 0` and returning a calibrated `FilterObservation` (`072`, `B1`–`B3`, `B6`–`B7`).
    public func ask(question: PromptQuestion) -> FilterObservation {
        guard let activeState = state else {
            return .unavailable(.notLoaded)
        }
        let detected = Format2Language.detect(
            state: cappedState.stateText,
            instructions: question.questionText
        )
        let format2Question: Format2Question
        do {
            format2Question = try Format2Question(
                name: question.questionDigest.rawValue,
                kind: .choice,
                instructions: question.questionText,
                language: detected,
                keys: question.answers,
                options: question.answers
            )
        } catch {
            return .unavailable(.invalidPrompt(error.description))
        }

        do {
            let result = try ask(question: format2Question, orders: 1)
            let provenance = ObservationProvenance(
                modelTuple: modelTuple,
                language: result.resolvedLanguage == .polish ? .polish : .english,
                stateReuseUsed: result.reusedStatePrefixTokens > 0,
                stateWasCapped: result.stateWasCapped,
                reusedStatePrefixTokens: result.reusedStatePrefixTokens
            )
            return FilterObservation.makeAnswered(
                probabilities: result.calibratedProbabilities,
                for: question,
                provenance: provenance
            )
        } catch {
            return mapAskError(error, activeState: activeState)
        }
    }

    /// Evaluates one format-2 question over the session's capped state, reusing `seq 0` prefix
    /// state lazily per contiguous language run when `stateReuse == .sequenceCopy`, `n_seq_max >= 2`,
    /// and the model supports sequence copying; falls back to whole-prompt decode otherwise (`B3`).
    public func ask(
        question: Format2Question,
        orders: Int = 1
    ) throws(BasalRuntimeError) -> Format2EvaluationResult {
        guard let activeState = state else {
            throw .runtimeUnloaded
        }
        let renderedList: [Format2RenderedPrompt]
        do {
            renderedList = try activeState.renderer.renderOrders(
                state: cappedState.stateText,
                question: question,
                orders: orders
            )
        } catch {
            throw .promptError(error)
        }

        var orderProbs: [[Float]] = []
        orderProbs.reserveCapacity(renderedList.count)
        var totalTokens = 0
        var longestPrompt = 0
        var reusedPrefixCount = 0

        for rendered in renderedList {
            let fullTokens = try activeState.tokenize(rendered.prompt)
            guard fullTokens.count <= activeState.settings.nCtx else {
                throw .promptExceedsContext(
                    tokenCount: fullTokens.count,
                    nCtx: activeState.settings.nCtx
                )
            }
            totalTokens += fullTokens.count
            longestPrompt = max(longestPrompt, fullTokens.count)

            let (rawProbs, reused) = try evaluatePrompt(
                activeState: activeState,
                rendered: rendered,
                fullTokens: fullTokens
            )
            orderProbs.append(rawProbs)
            reusedPrefixCount = max(reusedPrefixCount, reused)
        }

        let (answer, calibrated) = try activeState.finishAnswer(
            question: question,
            orderProbabilities: orderProbs
        )
        return Format2EvaluationResult(
            answer: answer,
            calibratedProbabilities: calibrated,
            inputTokenCount: totalTokens,
            longestPromptTokens: longestPrompt,
            reusedStatePrefixTokens: reusedPrefixCount,
            stateWasCapped: cappedState.wasCapped,
            resolvedLanguage: question.language
        )
    }

    private func mapAskError(
        _ error: BasalRuntimeError,
        activeState: LoadedBasalState
    ) -> FilterObservation {
        switch error {
        case .promptExceedsContext(let tokenCount, let nCtx):
            return .unavailable(.promptTooLong(tokenCount: tokenCount, nCtx: nCtx))
        case .decodeFailed(let code):
            clearAfterFailure(activeState)
            return .unavailable(.decodeFailed(code: code))
        case .calibrationError(.nonFiniteLogits), .logitsUnavailable, .calibrationError:
            clearAfterFailure(activeState)
            return .unavailable(.nonFiniteReadout)
        case .runtimeUnloaded:
            return .unavailable(.notLoaded)
        case .promptError(let promptErr):
            return .unavailable(.invalidPrompt(promptErr.description))
        default:
            clearAfterFailure(activeState)
            return .unavailable(.invalidPrompt("runtime evaluation error"))
        }
    }

    private func clearAfterFailure(_ activeState: LoadedBasalState) {
        try? activeState.contextSession.clearMemory()
        activePrefixLanguage = nil
        activePrefixTokens = []
    }

    private func evaluatePrompt(
        activeState: LoadedBasalState,
        rendered: Format2RenderedPrompt,
        fullTokens: [Int32]
    ) throws(BasalRuntimeError) -> (rawProbs: [Float], reusedPrefixTokens: Int) {
        let optionCount = rendered.options.count
        let canReuse =
            activeState.settings.stateReuse == .sequenceCopy
            && activeState.settings.nSeqMax >= 2
            && activeState.contextSession.supportsSequenceCopy
            && !sequenceCopyUnsupportedInSession

        guard canReuse, let statePrefix = rendered.statePrefix else {
            return try runFreshSingleSequence(
                activeState: activeState,
                fullTokens: fullTokens,
                optionCount: optionCount
            )
        }
        if activePrefixLanguage != rendered.language {
            try preparePrefix(
                activeState: activeState,
                statePrefix: statePrefix,
                language: rendered.language,
                fullTokens: fullTokens
            )
        }
        guard !activePrefixTokens.isEmpty,
            activePrefixTokens.count < fullTokens.count,
            fullTokens.starts(with: activePrefixTokens)
        else {
            return try runFreshSingleSequence(
                activeState: activeState,
                fullTokens: fullTokens,
                optionCount: optionCount
            )
        }

        let suffixTokens = Array(fullTokens.dropFirst(activePrefixTokens.count))
        guard
            let logits = try activeState.decodeSuffixFromSharedPrefix(
                prefixCount: activePrefixTokens.count,
                suffixTokens: suffixTokens,
                optionCount: optionCount
            )
        else {
            sequenceCopyUnsupportedInSession = true
            return try runFreshSingleSequence(
                activeState: activeState,
                fullTokens: fullTokens,
                optionCount: optionCount
            )
        }
        return (try activeState.softmaxLogits(logits), activePrefixTokens.count)
    }

    private func preparePrefix(
        activeState: LoadedBasalState,
        statePrefix: String,
        language: Format2Language,
        fullTokens: [Int32]
    ) throws(BasalRuntimeError) {
        var prefixTokens = try activeState.tokenize(statePrefix)
        while !prefixTokens.isEmpty && !fullTokens.starts(with: prefixTokens) {
            prefixTokens.removeLast()
        }
        guard !prefixTokens.isEmpty && prefixTokens.count < fullTokens.count else {
            activePrefixLanguage = nil
            activePrefixTokens = []
            return
        }
        try activeState.prefillSharedPrefix(tokens: prefixTokens)
        activePrefixLanguage = language
        activePrefixTokens = prefixTokens
    }

    private func runFreshSingleSequence(
        activeState: LoadedBasalState,
        fullTokens: [Int32],
        optionCount: Int
    ) throws(BasalRuntimeError) -> (rawProbs: [Float], reusedPrefixTokens: Int) {
        activePrefixLanguage = nil
        activePrefixTokens = []
        let logits = try activeState.decodeFreshSingleSequence(
            tokens: fullTokens,
            optionCount: optionCount
        )
        return (try activeState.softmaxLogits(logits), 0)
    }
}

/// Live `llama.cpp` format-2 runtime implementing `DecisionEngine` on one serial session (`067`, `072`).
public final class BasalRuntime: DecisionEngine, Format2Tokenizer, @unchecked Sendable {
    private let executionBoundary: any LlamaExecutionBoundary
    private let loader: RuntimeLoader
    private let sessionLock = NSLock()
    private var loadedState: LoadedBasalState?

    public init(boundary: any LlamaExecutionBoundary = LiveLlamaBackendBoundary()) {
        self.executionBoundary = boundary
        self.loader = RuntimeLoader(boundary: boundary)
    }

    deinit {
        unload()
    }

    public var loadedModelDirectory: BasalModelDirectory? {
        withLock { loadedState?.modelDirectory }
    }

    public var loadedSettings: RuntimeSettings? {
        withLock { loadedState?.settings }
    }

    public var loadedRenderer: Format2PromptRenderer? {
        withLock { loadedState?.renderer }
    }

    public var loadedModelTuple: ModelTuple? {
        withLock { loadedState?.modelTuple }
    }

    public var optionCodeTokenIDs: [Int32] {
        withLock { loadedState?.optionCodeTokenIDs ?? [] }
    }

    public var calibration: Format2Calibration {
        withLock { loadedState?.modelDirectory.calibration ?? .uncalibrated }
    }

    /// Loads a validated basal format-2 model directory under `settings` (`PERF-08`, `067`/`070`).
    public static func load(
        modelDirectory: BasalModelDirectory,
        settings: RuntimeSettings,
        boundary: any LlamaExecutionBoundary = LiveLlamaBackendBoundary(),
        placementProbe: PlacementEvalProbe? = nil,
        deadline: MonotonicDeadline? = nil
    ) throws(BasalRuntimeError) -> BasalRuntime {
        let runtime = BasalRuntime(boundary: boundary)
        let fallbackTuple: ModelTuple
        do {
            fallbackTuple = try ModelTuple(
                profile: settings.profile,
                tupleSHA256: modelDirectory.tokenizerBinding.sha256,
                tokenizerDigest: modelDirectory.tokenizerBinding.sha256,
                runtimeBinaryDigest: settings.expectedBinarySHA256,
                nUbatch: settings.nUbatch
            )
        } catch {
            throw .invalidModelDirectory(error.description)
        }
        try runtime.withLock { () throws(BasalRuntimeError) in
            try runtime.loadLocked(
                modelTuple: fallbackTuple,
                modelDirectory: modelDirectory,
                settings: settings,
                placementProbe: placementProbe,
                deadline: deadline
            )
        }
        return runtime
    }

    /// Loads a prepared model tuple strictly within its validated `RuntimeEnvelope` (`072`, `A1`).
    public func load(_ request: PreparedModelLoadRequest) throws(DecisionEngineError) {
        let settings = try Self.validateLoadRequest(request)
        try withLock { () throws(DecisionEngineError) in
            do {
                try loadLocked(
                    modelTuple: request.modelTuple,
                    modelDirectory: request.modelDirectory,
                    settings: settings,
                    placementProbe: request.placementProbe,
                    deadline: request.deadline
                )
            } catch let error as BasalRuntimeError {
                if case .loadError(let loadErr) = error {
                    throw .loadError(loadErr)
                }
                throw .runtimeError(error)
            } catch {
                throw .runtimeError(.tokenizationFailed(error.localizedDescription))
            }
        }
    }

    /// Executes one serial per-item session enforcing `BUDGET-04`/`DEC-02` once-per-item capping
    /// and lazy per-language `seq 0` prefix reuse under `n_seq_max = 2` (`072`, `B1`–`B4`, `B6`–`B7`).
    public func withStateSession<T>(
        stateText: String,
        maxStateTokens: Int,
        modelTuple: ModelTuple,
        _ body: (any DecisionStateSession) throws -> T
    ) throws -> T {
        guard maxStateTokens >= 0 else {
            throw DecisionEngineError.invalidMaxStateTokens(maxStateTokens)
        }
        return try withLock {
            guard let state = loadedState else {
                throw DecisionEngineError.notLoaded
            }
            guard state.modelTuple == modelTuple else {
                throw DecisionEngineError.modelTupleMismatch(
                    loaded: state.modelTuple.tupleSHA256,
                    requested: modelTuple.tupleSHA256
                )
            }
            let capped: Format2CappedState
            do {
                capped = try Format2StateCapper.capStateOnce(
                    stateText: stateText,
                    maxStateTokens: maxStateTokens,
                    neutralizer: state.renderer.neutralizer,
                    tokenizer: state.tokenizer
                )
            } catch let error as BasalRuntimeError {
                throw DecisionEngineError.runtimeError(error)
            }
            let session = BasalStateSession(
                state: state,
                cappedState: capped,
                modelTuple: modelTuple
            )
            defer { session.invalidate() }
            return try body(session)
        }
    }

    /// Convenience session entry point for format-2 harness callers (`decisions serve`, `ModelPreparation`).
    public func withStateSession<T>(
        stateText: String,
        maxStateTokens: Int? = nil,
        _ body: (BasalStateSession) throws -> T
    ) throws -> T {
        try withLock {
            guard let state = loadedState else {
                throw BasalRuntimeError.runtimeUnloaded
            }
            let capped: Format2CappedState
            if let maxStateTokens {
                capped = try Format2StateCapper.capStateOnce(
                    stateText: stateText,
                    maxStateTokens: maxStateTokens,
                    neutralizer: state.renderer.neutralizer,
                    tokenizer: state.tokenizer
                )
            } else {
                capped = Format2CappedState(
                    stateText: stateText,
                    cappedTokenCount: 0,
                    wasCapped: false
                )
            }
            let session = BasalStateSession(
                state: state,
                cappedState: capped,
                modelTuple: state.modelTuple
            )
            defer { session.invalidate() }
            return try body(session)
        }
    }

    public func footprintReport() -> EngineFootprintReport {
        withLock {
            let (currentBytes, peakBytes) = executionBoundary.reportFootprintBytes()
            return EngineFootprintReport(
                isLoaded: loadedState != nil,
                profile: loadedState?.settings.profile,
                loadedTupleSHA256: loadedState?.modelTuple.tupleSHA256,
                physicalFootprintBytes: currentBytes,
                physicalFootprintPeakBytes: peakBytes,
                mappedModelBytes: loadedState?.mappedModelBytes ?? 0,
                stateReuseMode: loadedState?.settings.stateReuse
            )
        }
    }

    public func unload() {
        withLock {
            unloadLocked()
        }
    }

    public func tokenize(_ text: String) throws(BasalRuntimeError) -> [Int32] {
        try withLock { () throws(BasalRuntimeError) in
            guard let state = loadedState else {
                throw .runtimeUnloaded
            }
            return try state.tokenize(text)
        }
    }

    private func withLock<T, Failure: Error>(_ body: () throws(Failure) -> T) throws(Failure) -> T {
        sessionLock.lock()
        defer { sessionLock.unlock() }
        return try body()
    }
}

extension BasalRuntime {
    private func unloadLocked() {
        if let current = loadedState {
            current.contextSession.close()
            loader.freeModel(current.modelHandle)
            loadedState = nil
        }
    }

    private func loadLocked(
        modelTuple: ModelTuple,
        modelDirectory: BasalModelDirectory,
        settings: RuntimeSettings,
        placementProbe: PlacementEvalProbe?,
        deadline: MonotonicDeadline?
    ) throws(BasalRuntimeError) {
        do {
            _ = try loader.inspectStartupBackends(for: settings.profile, slice: settings.slice)
        } catch {
            throw .loadError(error)
        }
        unloadLocked()
        let (handle, contextSession) = try openNativeResources(
            modelDirectory: modelDirectory,
            settings: settings,
            placementProbe: placementProbe,
            deadline: deadline
        )
        let renderer = Format2PromptRenderer(
            chatTemplate: modelDirectory.chatTemplate,
            neutralizer: Format2Neutralizer(specialTokenNames: modelDirectory.specialTokenNames)
        )
        let codeIDs = try validateOptionCodesOrCleanup(
            contextSession: contextSession,
            handle: handle,
            renderer: renderer,
            normalizeNFC: modelDirectory.requiresNFCBeforeTokenize
        )
        loadedState = LoadedBasalState(
            modelTuple: modelTuple,
            modelDirectory: modelDirectory,
            settings: settings,
            renderer: renderer,
            optionCodeTokenIDs: codeIDs,
            modelHandle: handle,
            contextSession: contextSession,
            mappedModelBytes: Self.fileByteSize(atPath: modelDirectory.ggufPath)
        )
    }

    private func openNativeResources(
        modelDirectory: BasalModelDirectory,
        settings: RuntimeSettings,
        placementProbe: PlacementEvalProbe?,
        deadline: MonotonicDeadline?
    ) throws(BasalRuntimeError) -> (LoadedModelHandle, any LlamaContextSession) {
        let modelHandle = try loadNativeHandle(
            modelDirectory: modelDirectory,
            settings: settings,
            deadline: deadline
        )
        do {
            let ctx = try executionBoundary.createContext(
                model: modelHandle,
                settings: settings,
                placementProbe: placementProbe
            )
            return (modelHandle, ctx)
        } catch {
            loader.freeModel(modelHandle)
            throw error
        }
    }

    private func validateOptionCodesOrCleanup(
        contextSession: any LlamaContextSession,
        handle: LoadedModelHandle,
        renderer: Format2PromptRenderer,
        normalizeNFC: Bool
    ) throws(BasalRuntimeError) -> [Int32] {
        let adapter = SessionTokenizerAdapter(session: contextSession, normalizeNFC: normalizeNFC)
        do {
            return try Format2OptionCodeValidator.validate(
                tokenizer: adapter,
                probePrompt: renderer.optionCodeProbePrompt()
            )
        } catch {
            contextSession.close()
            loader.freeModel(handle)
            throw error
        }
    }

    private func loadNativeHandle(
        modelDirectory: BasalModelDirectory,
        settings: RuntimeSettings,
        deadline: MonotonicDeadline?
    ) throws(BasalRuntimeError) -> LoadedModelHandle {
        do {
            return try loader.loadModel(
                at: modelDirectory.ggufPath,
                settings: settings,
                deadline: deadline
            )
        } catch let err as RuntimeLoadError {
            throw .loadError(err)
        } catch {
            throw .loadError(
                .modelLoadFailed(path: modelDirectory.ggufPath, cancelledByDeadline: false)
            )
        }
    }

    private static func validateLoadRequest(
        _ request: PreparedModelLoadRequest
    ) throws(DecisionEngineError) -> RuntimeSettings {
        let settings: RuntimeSettings
        do {
            settings = try RuntimeSettings.build(
                for: request.modelTuple.profile,
                slice: request.slice,
                envelope: request.envelope,
                requestedShape: request.requestedShape,
                actualBinarySHA256: request.actualBinarySHA256
            )
        } catch {
            throw .envelopeViolation(error)
        }
        try validateTupleMatchesSettings(request: request, settings: settings)
        try validateOptionalStamp(request: request, settings: settings)
        return settings
    }

    private static func validateTupleMatchesSettings(
        request: PreparedModelLoadRequest,
        settings: RuntimeSettings
    ) throws(DecisionEngineError) {
        guard request.modelTuple.runtimeBinaryDigest == settings.expectedBinarySHA256 else {
            throw .tupleSettingsMismatch("runtimeBinaryDigest does not match envelope slice")
        }
        guard request.modelTuple.nUbatch == settings.nUbatch else {
            throw .tupleSettingsMismatch("nUbatch does not match envelope")
        }
        guard request.modelTuple.tokenizerDigest == request.modelDirectory.tokenizerBinding.sha256
        else {
            throw .tupleSettingsMismatch("tokenizerDigest does not match loaded model directory")
        }
    }

    private static func validateOptionalStamp(
        request: PreparedModelLoadRequest,
        settings: RuntimeSettings
    ) throws(DecisionEngineError) {
        guard request.preparationStamp != nil || request.artifactDigest != nil else {
            return
        }
        let expected: PreparationConstants
        do {
            expected = try PreparationConstants(
                artifactDigest: request.artifactDigest ?? request.modelTuple.tupleSHA256,
                artifactValidationVersion: request.artifactValidationVersion,
                runtimeBinaryDigest: settings.expectedBinarySHA256,
                tokenizerDigest: request.modelTuple.tokenizerDigest,
                nUbatch: settings.nUbatch
            )
        } catch {
            throw .tupleSettingsMismatch(error.description)
        }
        if case .needsPreparation(let reason) = PreparationStamp.evaluate(
            request.preparationStamp,
            against: expected
        ) {
            throw .stampNotUsable(reason)
        }
    }

    private static func fileByteSize(atPath path: String) -> UInt64 {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
            let size = attrs[.size] as? NSNumber
        else {
            return 0
        }
        return size.uint64Value
    }
}
