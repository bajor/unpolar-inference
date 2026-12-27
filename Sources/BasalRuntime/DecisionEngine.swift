import Darwin
import DecisionContract
import Foundation
import LlamaRuntime

/// Typed single-sequence decode step passed across `LlamaContextSession` (`PERF-08`, `072`).
public struct LlamaDecodeStep: Equatable, Hashable, Sendable {
    public let tokens: [Int32]
    public let startPosition: Int32
    public let seqID: Int32
    public let sequenceCountPerToken: Int
    public let requestLogitsOnLastToken: Bool

    public init(
        tokens: [Int32],
        startPosition: Int32,
        seqID: Int32,
        sequenceCountPerToken: Int = 1,
        requestLogitsOnLastToken: Bool
    ) {
        self.tokens = tokens
        self.startPosition = startPosition
        self.seqID = seqID
        self.sequenceCountPerToken = sequenceCountPerToken
        self.requestLogitsOnLastToken = requestLogitsOnLastToken
    }
}

/// Injectable execution context wrapping one `llama_context` (`072`, `B1`/`B3`/`B4`/`B6`/`B7`/`A3`).
///
/// Intentionally exposes no sequence-state save/restore API so iOS can never allocate the
/// `24.0 MiB` saved-state buffer (`ADR-0072`).
public protocol LlamaContextSession: AnyObject, Sendable {
    var supportsSequenceCopy: Bool { get }
    func tokenize(_ text: String, normalizeNFC: Bool) throws(BasalRuntimeError) -> [Int32]
    func clearMemory() throws(BasalRuntimeError)
    func removeSequence(_ seqID: Int32) throws(BasalRuntimeError)
    func copySequence(from sourceSeqID: Int32, to destSeqID: Int32) -> Bool
    func decode(_ step: LlamaDecodeStep) throws(BasalRuntimeError)
    func readLogits(for tokenIDs: [Int32]) throws(BasalRuntimeError) -> [Float]
    func close()
}

/// Full injectable `llama.cpp` boundary extending `LlamaBackendBoundary` with context and footprint.
public protocol LlamaExecutionBoundary: LlamaBackendBoundary {
    func createContext(
        model: LoadedModelHandle,
        settings: RuntimeSettings,
        placementProbe: PlacementEvalProbe?
    ) throws(BasalRuntimeError) -> any LlamaContextSession
    func reportFootprintBytes() -> (currentBytes: UInt64, peakBytes: UInt64)
}

/// Request to load a prepared model tuple inside its validated runtime envelope (`072`, `A1`).
public struct PreparedModelLoadRequest: Sendable {
    public let modelTuple: ModelTuple
    public let modelDirectory: BasalModelDirectory
    public let envelope: RuntimeEnvelope
    public let slice: RuntimeSlice
    public let requestedShape: RuntimeShapeRequest?
    public let actualBinarySHA256: SHA256Digest?
    public let preparationStamp: PreparationStamp?
    public let artifactDigest: SHA256Digest?
    public let artifactValidationVersion: Int
    public let placementProbe: PlacementEvalProbe?
    public let deadline: MonotonicDeadline?

    public init(
        modelTuple: ModelTuple,
        modelDirectory: BasalModelDirectory,
        envelope: RuntimeEnvelope,
        slice: RuntimeSlice = BasalRuntimeModule.activeSlice,
        requestedShape: RuntimeShapeRequest? = nil,
        actualBinarySHA256: SHA256Digest? = nil,
        preparationStamp: PreparationStamp? = nil,
        artifactDigest: SHA256Digest? = nil,
        artifactValidationVersion: Int = ProfileContractSpec.currentR1ContractVersion,
        placementProbe: PlacementEvalProbe? = nil,
        deadline: MonotonicDeadline? = nil
    ) {
        self.modelTuple = modelTuple
        self.modelDirectory = modelDirectory
        self.envelope = envelope
        self.slice = slice
        self.requestedShape = requestedShape
        self.actualBinarySHA256 = actualBinarySHA256
        self.preparationStamp = preparationStamp
        self.artifactDigest = artifactDigest
        self.artifactValidationVersion = artifactValidationVersion
        self.placementProbe = placementProbe
        self.deadline = deadline
    }
}

/// Typed errors thrown by `DecisionEngine` lifecycle and session boundaries (`072`, `PERF-08`).
public enum DecisionEngineError: Error, Equatable, Sendable, CustomStringConvertible {
    case envelopeViolation(RuntimeSettingsViolation)
    case tupleSettingsMismatch(String)
    case stampNotUsable(NeedsPreparationReason)
    case loadError(RuntimeLoadError)
    case runtimeError(BasalRuntimeError)
    case notLoaded
    case modelTupleMismatch(loaded: SHA256Digest, requested: SHA256Digest)
    case invalidMaxStateTokens(Int)

    public var description: String {
        switch self {
        case .envelopeViolation(let violation):
            return violation.description
        case .tupleSettingsMismatch(let detail):
            return "PERF-08: prepared tuple contradicts envelope settings (\(detail))"
        case .stampNotUsable(let reason):
            return "MODEL-03: preparation stamp is not usable (\(reason))"
        case .loadError(let error):
            return error.description
        case .runtimeError(let error):
            return error.description
        case .notLoaded:
            return "DecisionEngine: no model is currently loaded"
        case .modelTupleMismatch(let loaded, let requested):
            return "DecisionEngine: requested model tuple \(requested.rawValue) "
                + "does not match loaded tuple \(loaded.rawValue)"
        case .invalidMaxStateTokens(let value):
            return "DEC-02: maxStateTokens must be >= 0 (got \(value))"
        }
    }
}

/// Scoped per-item state session exposed by `DecisionEngine.withStateSession(...)` (`072`).
public protocol DecisionStateSession: AnyObject {
    var modelTuple: ModelTuple { get }
    var stateWasCapped: Bool { get }
    func ask(question: PromptQuestion) -> FilterObservation
}

/// Single engine interface implemented by `BasalRuntime` and future engines (`ADR-0037`, `072`).
public protocol DecisionEngine: AnyObject, Sendable {
    func load(_ request: PreparedModelLoadRequest) throws(DecisionEngineError)
    func withStateSession<T>(
        stateText: String,
        maxStateTokens: Int,
        modelTuple: ModelTuple,
        _ body: (any DecisionStateSession) throws -> T
    ) throws -> T
    func footprintReport() -> EngineFootprintReport
    func unload()
}

/// Kernel `phys_footprint` reader via Darwin `task_info(TASK_VM_INFO)` (`ADR-0072`).
public enum DarwinFootprintReader: Sendable {
    public static func readFootprintBytes() -> (currentBytes: UInt64, peakBytes: UInt64) {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size
        )
        let status = withUnsafeMutablePointer(to: &info) { infoPtr in
            infoPtr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rawPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), rawPtr, &count)
            }
        }
        guard status == KERN_SUCCESS else {
            return (0, 0)
        }
        let current = UInt64(info.phys_footprint)
        let peak = max(current, UInt64(info.ledger_phys_footprint_peak))
        return (current, peak)
    }
}

/// Production `LlamaContextSession` backed by the pinned `LlamaRuntime` XCFramework.
final class LiveLlamaContextSession: LlamaContextSession, @unchecked Sendable {
    private let modelPointer: OpaquePointer
    private var contextPointer: OpaquePointer?
    let supportsSequenceCopy: Bool

    init(
        modelPointer: OpaquePointer,
        contextPointer: OpaquePointer,
        stateReuse: StateReuseMode,
        nSeqMax: Int
    ) {
        self.modelPointer = modelPointer
        self.contextPointer = contextPointer
        self.supportsSequenceCopy =
            stateReuse == .sequenceCopy
            && nSeqMax >= 2
            && llama_get_memory(contextPointer) != nil
    }

    deinit {
        close()
    }

    func tokenize(_ text: String, normalizeNFC: Bool) throws(BasalRuntimeError) -> [Int32] {
        guard let vocab = llama_model_get_vocab(modelPointer) else {
            throw .tokenizationFailed("model missing vocab")
        }
        let prepared = normalizeNFC ? text.precomposedStringWithCanonicalMapping : text
        let utf8 = Array(prepared.utf8)
        if utf8.isEmpty {
            return []
        }
        let byteCount = Int32(utf8.count)
        func runTokenize(capacity: Int) -> (Int32, [llama_token]) {
            var buffer = [llama_token](repeating: 0, count: capacity)
            let produced = utf8.withUnsafeBufferPointer { ptr in
                ptr.baseAddress!.withMemoryRebound(to: CChar.self, capacity: utf8.count) { cPtr in
                    llama_tokenize(
                        vocab,
                        cPtr,
                        byteCount,
                        &buffer,
                        Int32(buffer.count),
                        false,
                        true
                    )
                }
            }
            return (produced, buffer)
        }
        var (count, tokens) = runTokenize(capacity: max(64, utf8.count + 16))
        if count < 0 {
            (count, tokens) = runTokenize(capacity: Int(-count))
        }
        guard count >= 0 else {
            throw .tokenizationFailed("llama_tokenize returned \(count)")
        }
        return Array(tokens.prefix(Int(count)))
    }

    func clearMemory() throws(BasalRuntimeError) {
        guard let ctx = contextPointer, let mem = llama_get_memory(ctx) else {
            throw .runtimeUnloaded
        }
        llama_memory_clear(mem, true)
    }

    func removeSequence(_ seqID: Int32) throws(BasalRuntimeError) {
        guard let ctx = contextPointer, let mem = llama_get_memory(ctx) else {
            throw .runtimeUnloaded
        }
        _ = llama_memory_seq_rm(mem, seqID, -1, -1)
    }

    func copySequence(from sourceSeqID: Int32, to destSeqID: Int32) -> Bool {
        guard supportsSequenceCopy,
            let ctx = contextPointer,
            let mem = llama_get_memory(ctx)
        else {
            return false
        }
        _ = llama_memory_seq_rm(mem, destSeqID, -1, -1)
        llama_memory_seq_cp(mem, sourceSeqID, destSeqID, -1, -1)
        return true
    }

    func decode(_ step: LlamaDecodeStep) throws(BasalRuntimeError) {
        guard let ctx = contextPointer else {
            throw .runtimeUnloaded
        }
        guard step.sequenceCountPerToken == 1 else {
            throw .decodeFailed(code: -1)
        }
        let count = step.tokens.count
        var batch = llama_batch_init(Int32(count), 0, 1)
        defer { llama_batch_free(batch) }
        batch.n_tokens = Int32(count)
        for idx in 0..<count {
            batch.token[idx] = step.tokens[idx]
            batch.pos[idx] = step.startPosition + Int32(idx)
            batch.n_seq_id[idx] = 1
            batch.seq_id[idx]?[0] = step.seqID
            batch.logits[idx] = (step.requestLogitsOnLastToken && idx == count - 1) ? 1 : 0
        }
        let status = llama_decode(ctx, batch)
        guard status == 0 else {
            throw .decodeFailed(code: status)
        }
    }

    func readLogits(for tokenIDs: [Int32]) throws(BasalRuntimeError) -> [Float] {
        guard let ctx = contextPointer else {
            throw .runtimeUnloaded
        }
        guard let logitsPtr = llama_get_logits_ith(ctx, -1) else {
            throw .logitsUnavailable
        }
        guard let vocab = llama_model_get_vocab(modelPointer) else {
            throw .runtimeUnloaded
        }
        let vocabSize = Int(llama_vocab_n_tokens(vocab))
        var result: [Float] = []
        result.reserveCapacity(tokenIDs.count)
        for rawID in tokenIDs {
            let tokenID = Int(rawID)
            guard tokenID >= 0 && tokenID < vocabSize else {
                throw .logitsUnavailable
            }
            result.append(logitsPtr[tokenID])
        }
        return result
    }

    func close() {
        if let ctx = contextPointer {
            llama_free(ctx)
            contextPointer = nil
        }
    }
}
