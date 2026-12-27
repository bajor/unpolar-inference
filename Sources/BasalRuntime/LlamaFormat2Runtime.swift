import DecisionContract
import Foundation
import LlamaRuntime

/// Evaluation metrics returned alongside a `Format2Answer`.
public struct Format2EvaluationResult: Equatable, Sendable {
    public let answer: Format2Answer
    public let rawProbabilities: [Float]
    public let calibratedProbabilities: [Float]
    public let inputTokenCount: Int
    public let longestPromptTokens: Int
    public let reusedStatePrefixTokens: Int
    public let stateWasCapped: Bool
}

struct Format2EvaluationMetrics {
    let inputTokens: Int
    let longestPromptTokens: Int
    let reusedPrefixTokens: Int
    let stateWasCapped: Bool
}

/// Scoped single-item state session reusing the tokenized state prefix across questions (`30.2`, `067`, `072`).
public final class BasalStateSession {
    private unowned let runtime: BasalRuntime
    public let cappedState: Format2CappedState
    private var activePrefixLanguage: Format2Language?
    private var activePrefixTokens: [Int32] = []

    init(runtime: BasalRuntime, cappedState: Format2CappedState) {
        self.runtime = runtime
        self.cappedState = cappedState
    }

    /// Evaluates one question over the session's capped state, reusing `seq 0` prefix state when
    /// consecutive questions share a language and `n_seq_max >= 2`.
    public func ask(
        question: Format2Question,
        orders: Int = 1
    ) throws(BasalRuntimeError) -> Format2EvaluationResult {
        let renderedList: [Format2RenderedPrompt]
        do {
            renderedList = try runtime.renderer.renderOrders(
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
            let fullTokens = try runtime.tokenize(rendered.prompt)
            guard fullTokens.count <= runtime.settings.nCtx else {
                throw .promptExceedsContext(
                    tokenCount: fullTokens.count,
                    nCtx: runtime.settings.nCtx
                )
            }
            totalTokens += fullTokens.count
            if fullTokens.count > longestPrompt { longestPrompt = fullTokens.count }

            let (rawProbs, reused) = try evaluatePrompt(rendered: rendered, fullTokens: fullTokens)
            orderProbs.append(rawProbs)
            reusedPrefixCount = max(reusedPrefixCount, reused)
        }

        let metrics = Format2EvaluationMetrics(
            inputTokens: totalTokens,
            longestPromptTokens: longestPrompt,
            reusedPrefixTokens: reusedPrefixCount,
            stateWasCapped: cappedState.wasCapped
        )
        return try runtime.finishAnswer(
            question: question,
            orderProbabilities: orderProbs,
            metrics: metrics
        )
    }

    private func evaluatePrompt(
        rendered: Format2RenderedPrompt,
        fullTokens: [Int32]
    ) throws(BasalRuntimeError) -> (rawProbs: [Float], reusedPrefixTokens: Int) {
        let optionCount = rendered.options.count
        let canReusePrefix =
            runtime.settings.nSeqMax >= 2
            && rendered.statePrefix != nil
            && !cappedState.stateText.isEmpty

        guard canReusePrefix, let statePrefix = rendered.statePrefix else {
            return try runFreshSingleSequence(fullTokens: fullTokens, optionCount: optionCount)
        }
        if activePrefixLanguage != rendered.language {
            try preparePrefix(
                statePrefix: statePrefix,
                language: rendered.language,
                fullTokens: fullTokens
            )
        }
        guard !activePrefixTokens.isEmpty,
            activePrefixTokens.count < fullTokens.count,
            fullTokens.starts(with: activePrefixTokens)
        else {
            return try runFreshSingleSequence(fullTokens: fullTokens, optionCount: optionCount)
        }

        let suffixTokens = Array(fullTokens.dropFirst(activePrefixTokens.count))
        let logits = try runtime.decodeSuffixFromSharedPrefix(
            prefixCount: activePrefixTokens.count,
            suffixTokens: suffixTokens,
            optionCount: optionCount
        )
        return (try runtime.softmaxLogits(logits), activePrefixTokens.count)
    }

    private func preparePrefix(
        statePrefix: String,
        language: Format2Language,
        fullTokens: [Int32]
    ) throws(BasalRuntimeError) {
        var prefixTokens = try runtime.tokenize(statePrefix)
        while !prefixTokens.isEmpty && !fullTokens.starts(with: prefixTokens) {
            prefixTokens.removeLast()
        }
        guard !prefixTokens.isEmpty && prefixTokens.count < fullTokens.count else {
            activePrefixLanguage = nil
            activePrefixTokens = []
            return
        }
        try runtime.prefillSharedPrefix(tokens: prefixTokens)
        activePrefixLanguage = language
        activePrefixTokens = prefixTokens
    }

    private func runFreshSingleSequence(
        fullTokens: [Int32],
        optionCount: Int
    ) throws(BasalRuntimeError) -> (rawProbs: [Float], reusedPrefixTokens: Int) {
        let logits = try runtime.decodeFreshSingleSequence(
            tokens: fullTokens,
            optionCount: optionCount
        )
        return (try runtime.softmaxLogits(logits), 0)
    }
}

/// Live `llama.cpp` format-2 runtime enforcing `PERF-08`, `DEC-01`, `DEC-02`, and `BUDGET-04`.
public final class BasalRuntime: Format2Tokenizer, @unchecked Sendable {
    public let modelDirectory: BasalModelDirectory
    public let settings: RuntimeSettings
    public let renderer: Format2PromptRenderer
    public let optionCodeTokenIDs: [Int32]
    public let calibration: Format2Calibration

    private let loader: RuntimeLoader
    private var modelHandle: LoadedModelHandle?
    private var contextPointer: OpaquePointer?

    private init(
        modelDirectory: BasalModelDirectory,
        settings: RuntimeSettings,
        renderer: Format2PromptRenderer,
        optionCodeTokenIDs: [Int32],
        loader: RuntimeLoader,
        modelHandle: LoadedModelHandle,
        contextPointer: OpaquePointer
    ) {
        self.modelDirectory = modelDirectory
        self.settings = settings
        self.renderer = renderer
        self.optionCodeTokenIDs = optionCodeTokenIDs
        self.calibration = modelDirectory.calibration
        self.loader = loader
        self.modelHandle = modelHandle
        self.contextPointer = contextPointer
    }

    deinit {
        unload()
    }

    /// Loads a validated basal format-2 model directory under `settings` (`PERF-08`), creates its
    /// `llama_context`, and refuses load if any of the 255 option codes is not a single token (`B5`).
    public static func load(
        modelDirectory: BasalModelDirectory,
        settings: RuntimeSettings,
        loader: RuntimeLoader = RuntimeLoader(),
        placementProbe: PlacementEvalProbe? = nil,
        deadline: MonotonicDeadline? = nil
    ) throws(BasalRuntimeError) -> BasalRuntime {
        let modelHandle = try loadNativeHandle(
            modelDirectory: modelDirectory,
            settings: settings,
            loader: loader,
            deadline: deadline
        )
        let ctxParams = LiveLlamaBackendBoundary.makeContextParams(
            from: settings,
            placementProbe: placementProbe
        )
        guard let ctx = llama_init_from_model(modelHandle.rawPointer, ctxParams) else {
            loader.freeModel(modelHandle)
            throw .contextCreationFailed
        }

        let neutralizer = Format2Neutralizer(specialTokenNames: modelDirectory.specialTokenNames)
        let renderer = Format2PromptRenderer(
            chatTemplate: modelDirectory.chatTemplate,
            neutralizer: neutralizer
        )
        let tokenizerAdapter = LoadedLlamaTokenizer(
            modelPointer: modelHandle.rawPointer,
            normalizeNFC: modelDirectory.requiresNFCBeforeTokenize
        )
        let codeIDs: [Int32]
        do {
            codeIDs = try Format2OptionCodeValidator.validate(
                tokenizer: tokenizerAdapter,
                probePrompt: renderer.optionCodeProbePrompt(),
                codeCount: Format2OptionCodes.maxOptions
            )
        } catch {
            llama_free(ctx)
            loader.freeModel(modelHandle)
            throw error
        }

        return BasalRuntime(
            modelDirectory: modelDirectory,
            settings: settings,
            renderer: renderer,
            optionCodeTokenIDs: codeIDs,
            loader: loader,
            modelHandle: modelHandle,
            contextPointer: ctx
        )
    }

    private static func loadNativeHandle(
        modelDirectory: BasalModelDirectory,
        settings: RuntimeSettings,
        loader: RuntimeLoader,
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

    public func unload() {
        if let ctx = contextPointer {
            llama_free(ctx)
            contextPointer = nil
        }
        if let handle = modelHandle {
            loader.freeModel(handle)
            modelHandle = nil
        }
    }

    public func tokenize(_ text: String) throws(BasalRuntimeError) -> [Int32] {
        guard let handle = modelHandle else {
            throw .runtimeUnloaded
        }
        let adapter = LoadedLlamaTokenizer(
            modelPointer: handle.rawPointer,
            normalizeNFC: modelDirectory.requiresNFCBeforeTokenize
        )
        return try adapter.tokenize(text)
    }

    /// Runs a scoped state session that caps `stateText` once to `maxStateTokens` (if provided) and
    /// reuses `seq 0` prefix state across questions of the same language (`BUDGET-04`, `DEC-02`).
    public func withStateSession<T>(
        stateText: String,
        maxStateTokens: Int? = nil,
        _ body: (BasalStateSession) throws -> T
    ) throws -> T {
        guard contextPointer != nil, modelHandle != nil else {
            throw BasalRuntimeError.runtimeUnloaded
        }
        let capped: Format2CappedState
        if let maxStateTokens {
            capped = try Format2StateCapper.capStateOnce(
                stateText: stateText,
                maxStateTokens: maxStateTokens,
                neutralizer: renderer.neutralizer,
                tokenizer: self
            )
        } else {
            let count = try tokenize(renderer.neutralizer.neutralize(stateText)).count
            capped = Format2CappedState(
                stateText: stateText,
                originalTokenCount: count,
                cappedTokenCount: count,
                wasCapped: false
            )
        }
        let session = BasalStateSession(runtime: self, cappedState: capped)
        return try body(session)
    }
}

extension BasalRuntime {
    func prefillSharedPrefix(tokens: [Int32]) throws(BasalRuntimeError) {
        guard let ctx = contextPointer, let mem = llama_get_memory(ctx) else {
            throw .runtimeUnloaded
        }
        llama_memory_clear(mem, true)
        let chunks = try Format2PrefillPlanner.planChunks(
            tokens: tokens,
            startPosition: 0,
            seqID: 0,
            batchLimit: settings.nBatch,
            requestLogitsAtEnd: false
        )
        for chunk in chunks {
            try decodeChunk(ctx: ctx, chunk: chunk)
        }
    }

    func decodeSuffixFromSharedPrefix(
        prefixCount: Int,
        suffixTokens: [Int32],
        optionCount: Int
    ) throws(BasalRuntimeError) -> [Float] {
        guard let ctx = contextPointer, let mem = llama_get_memory(ctx) else {
            throw .runtimeUnloaded
        }
        _ = llama_memory_seq_rm(mem, 1, -1, -1)
        llama_memory_seq_cp(mem, 0, 1, -1, -1)
        let chunks = try Format2PrefillPlanner.planChunks(
            tokens: suffixTokens,
            startPosition: Int32(prefixCount),
            seqID: 1,
            batchLimit: settings.nBatch,
            requestLogitsAtEnd: true
        )
        for chunk in chunks {
            try decodeChunk(ctx: ctx, chunk: chunk)
        }
        return try readCodeLogits(ctx: ctx, optionCount: optionCount)
    }

    func decodeFreshSingleSequence(
        tokens: [Int32],
        optionCount: Int
    ) throws(BasalRuntimeError) -> [Float] {
        guard let ctx = contextPointer, let mem = llama_get_memory(ctx) else {
            throw .runtimeUnloaded
        }
        llama_memory_clear(mem, true)
        let chunks = try Format2PrefillPlanner.planChunks(
            tokens: tokens,
            startPosition: 0,
            seqID: 0,
            batchLimit: settings.nBatch,
            requestLogitsAtEnd: true
        )
        for chunk in chunks {
            try decodeChunk(ctx: ctx, chunk: chunk)
        }
        return try readCodeLogits(ctx: ctx, optionCount: optionCount)
    }

    private func decodeChunk(
        ctx: OpaquePointer,
        chunk: Format2PrefillChunk
    ) throws(BasalRuntimeError) {
        let count = chunk.tokens.count
        var batch = llama_batch_init(Int32(count), 0, 1)
        defer { llama_batch_free(batch) }
        batch.n_tokens = Int32(count)
        for idx in 0..<count {
            batch.token[idx] = chunk.tokens[idx]
            batch.pos[idx] = chunk.startPosition + Int32(idx)
            batch.n_seq_id[idx] = 1
            batch.seq_id[idx]?[0] = chunk.seqID
            batch.logits[idx] = (chunk.requestLogitsOnLastToken && idx == count - 1) ? 1 : 0
        }
        let status = llama_decode(ctx, batch)
        guard status == 0 else {
            throw .decodeFailed(code: status)
        }
    }

    private func readCodeLogits(
        ctx: OpaquePointer,
        optionCount: Int
    ) throws(BasalRuntimeError) -> [Float] {
        guard let logitsPtr = llama_get_logits_ith(ctx, -1) else {
            throw .logitsUnavailable
        }
        guard let handle = modelHandle, let vocab = llama_model_get_vocab(handle.rawPointer) else {
            throw .runtimeUnloaded
        }
        let vocabSize = Int(llama_vocab_n_tokens(vocab))
        var result: [Float] = []
        result.reserveCapacity(optionCount)
        for idx in 0..<optionCount {
            let tokenID = Int(optionCodeTokenIDs[idx])
            guard tokenID >= 0 && tokenID < vocabSize else {
                throw .logitsUnavailable
            }
            result.append(logitsPtr[tokenID])
        }
        return result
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
        orderProbabilities: [[Float]],
        metrics: Format2EvaluationMetrics
    ) throws(BasalRuntimeError) -> Format2EvaluationResult {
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
            let temp = calibration.temperature(
                for: question.kind,
                optionCount: question.options.count
            )
            let calibrated = try Format2Readout.applyTemperature(combined, temperature: temp)
            let answer = try Format2Answer.assemble(
                question: question,
                calibratedProbabilities: calibrated
            )
            return Format2EvaluationResult(
                answer: answer,
                rawProbabilities: combined,
                calibratedProbabilities: calibrated,
                inputTokenCount: metrics.inputTokens,
                longestPromptTokens: metrics.longestPromptTokens,
                reusedStatePrefixTokens: metrics.reusedPrefixTokens,
                stateWasCapped: metrics.stateWasCapped
            )
        } catch {
            throw .calibrationError(error)
        }
    }
}

private struct LoadedLlamaTokenizer: Format2Tokenizer, @unchecked Sendable {
    let modelPointer: OpaquePointer
    let normalizeNFC: Bool

    func tokenize(_ text: String) throws(BasalRuntimeError) -> [Int32] {
        guard let vocab = llama_model_get_vocab(modelPointer) else {
            throw .tokenizationFailed("model missing vocab")
        }
        let prepared = normalizeNFC ? text.precomposedStringWithCanonicalMapping : text
        let utf8 = Array(prepared.utf8)
        if utf8.isEmpty {
            return []
        }
        let byteCount = Int32(utf8.count)
        var tokens = [llama_token](repeating: 0, count: max(64, utf8.count + 16))
        var count = utf8.withUnsafeBufferPointer { buf in
            buf.baseAddress!.withMemoryRebound(to: CChar.self, capacity: utf8.count) { cPtr in
                llama_tokenize(vocab, cPtr, byteCount, &tokens, Int32(tokens.count), false, true)
            }
        }
        if count < 0 {
            tokens = [llama_token](repeating: 0, count: Int(-count))
            count = utf8.withUnsafeBufferPointer { buf in
                buf.baseAddress!.withMemoryRebound(to: CChar.self, capacity: utf8.count) { cPtr in
                    llama_tokenize(
                        vocab,
                        cPtr,
                        byteCount,
                        &tokens,
                        Int32(tokens.count),
                        false,
                        true
                    )
                }
            }
        }
        guard count >= 0 else {
            throw .tokenizationFailed("llama_tokenize returned \(count)")
        }
        return Array(tokens.prefix(Int(count)))
    }
}
