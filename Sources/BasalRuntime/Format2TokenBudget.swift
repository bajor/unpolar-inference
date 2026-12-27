import DecisionContract
import Foundation

/// Errors thrown during option-code validation, state capping, prefill chunking, or decode.
public enum BasalRuntimeError: Error, Equatable, Sendable, CustomStringConvertible {
    case invalidModelDirectory(String)
    case loadError(RuntimeLoadError)
    case contextCreationFailed
    case tokenizationFailed(String)
    case optionCodeNotSingleToken(code: String, detail: String)
    case invalidBatchLimit(Int)
    case promptExceedsContext(tokenCount: Int, nCtx: Int)
    case decodeFailed(code: Int32)
    case logitsUnavailable
    case runtimeUnloaded
    case promptError(Format2PromptError)
    case calibrationError(Format2CalibrationError)

    public var description: String {
        switch self {
        case .invalidModelDirectory(let detail):
            return "BasalRuntime: invalid model directory: \(detail)"
        case .loadError(let err):
            return err.description
        case .contextCreationFailed:
            return "BasalRuntime: llama_init_from_model returned nil"
        case .tokenizationFailed(let detail):
            return "BasalRuntime: tokenization failed: \(detail)"
        case .optionCodeNotSingleToken(let code, let detail):
            return "DEC-01: option code '\(code)' is not a single token at the answer position "
                + "(\(detail))"
        case .invalidBatchLimit(let limit):
            return "BasalRuntime: invalid n_batch limit \(limit) (must be > 0)"
        case .promptExceedsContext(let tokenCount, let nCtx):
            return "the prompt is \(tokenCount) tokens (state, question and options), "
                + "more than the \(nCtx) tokens of the model's context; "
                + "shorten the state, the question or the options"
        case .decodeFailed(let code):
            return "BasalRuntime: llama_decode failed with status \(code)"
        case .logitsUnavailable:
            return "BasalRuntime: llama_get_logits_ith returned nil"
        case .runtimeUnloaded:
            return "BasalRuntime: runtime has been unloaded"
        case .promptError(let err):
            return err.description
        case .calibrationError(let err):
            return err.description
        }
    }
}

/// Pure tokenizer abstraction so option-code checks (`B5`) and state capping (`B6`) are testable.
public protocol Format2Tokenizer: Sendable {
    func tokenize(_ text: String) throws(BasalRuntimeError) -> [Int32]
}

/// Validates that every format-2 option code is a distinct single token at the answer position (`B5`).
public enum Format2OptionCodeValidator: Sendable {
    public static func validate(
        tokenizer: any Format2Tokenizer,
        probePrompt: String,
        codeCount: Int = Format2OptionCodes.maxOptions
    ) throws(BasalRuntimeError) -> [Int32] {
        let clampedCount = min(
            max(codeCount, Format2OptionCodes.minOptions), Format2OptionCodes.maxOptions)
        let baseTokens = try tokenizer.tokenize(probePrompt)
        var resolvedIDs: [Int32] = []
        resolvedIDs.reserveCapacity(clampedCount)
        var seen: Set<Int32> = []
        seen.reserveCapacity(clampedCount)

        for idx in 0..<clampedCount {
            let code = Format2OptionCodes.codes[idx]
            let fullTokens = try tokenizer.tokenize(probePrompt + code)
            guard fullTokens.count == baseTokens.count + 1 else {
                let extra = fullTokens.count - baseTokens.count
                throw .optionCodeNotSingleToken(
                    code: code,
                    detail: "appending '\(code)' produced \(extra) delta tokens instead of 1"
                )
            }
            guard fullTokens.prefix(baseTokens.count).elementsEqual(baseTokens) else {
                throw .optionCodeNotSingleToken(
                    code: code,
                    detail: "appending '\(code)' altered preceding prefill tokens"
                )
            }
            let codeID = fullTokens[fullTokens.count - 1]
            guard seen.insert(codeID).inserted else {
                throw .optionCodeNotSingleToken(
                    code: code,
                    detail: "duplicate token ID \(codeID) shared with an earlier option code"
                )
            }
            resolvedIDs.append(codeID)
        }
        return resolvedIDs
    }
}

/// One canonical prefill chunk with length `<= n_batch` for single-sequence `llama_decode`.
public struct Format2PrefillChunk: Equatable, Hashable, Sendable {
    public let tokens: [Int32]
    public let startPosition: Int32
    public let seqID: Int32
    public let requestLogitsOnLastToken: Bool
}

/// Splits token sequences into canonical `<= n_batch` chunks (`llama_decode` fails above `n_batch`).
public enum Format2PrefillPlanner: Sendable {
    public static func planChunks(
        tokens: [Int32],
        startPosition: Int32 = 0,
        seqID: Int32 = 0,
        batchLimit: Int,
        requestLogitsAtEnd: Bool
    ) throws(BasalRuntimeError) -> [Format2PrefillChunk] {
        guard batchLimit > 0 else {
            throw .invalidBatchLimit(batchLimit)
        }
        guard !tokens.isEmpty else {
            return []
        }
        var chunks: [Format2PrefillChunk] = []
        var offset = 0
        while offset < tokens.count {
            let end = min(offset + batchLimit, tokens.count)
            let isLast = end == tokens.count
            chunks.append(
                Format2PrefillChunk(
                    tokens: Array(tokens[offset..<end]),
                    startPosition: startPosition + Int32(offset),
                    seqID: seqID,
                    requestLogitsOnLastToken: requestLogitsAtEnd && isLast
                )
            )
            offset = end
        }
        return chunks
    }
}

/// Result of deterministic once-per-item state-token capping (`BUDGET-04` / `DEC-02`, `B6`).
public struct Format2CappedState: Equatable, Hashable, Sendable {
    public let stateText: String
    public let originalTokenCount: Int
    public let cappedTokenCount: Int
    public let wasCapped: Bool
}

/// Deterministic once-per-item state-token capper for dense non-EN/PL Unicode (`BUDGET-04` / `DEC-02`).
public enum Format2StateCapper: Sendable {
    /// Standalone `contract/profiles.yaml` default `min_post_token_allowance` (600 tokens).
    public static let defaultMinPostTokenAllowance = 600

    /// Computes default `maxStateTokens` from the profile's `n_ctx` and `max_empty_state_prompt_tokens`
    /// (`424` on `ios-decision` -> `600`; `1448` on `macos-decision` -> `600`).
    public static func defaultMaxStateTokens(
        for profile: ModelProfileKind,
        nCtx: Int
    ) -> Int {
        let spec = ProfileContractSpec.defaultR1Spec(for: profile)
        let reservedEmptyPrompt = spec.inputContract.maxEmptyStatePromptTokens
        return max(0, nCtx - reservedEmptyPrompt)
    }

    /// Caps `stateText` deterministically to at most `maxStateTokens` tokens once per item.
    ///
    /// Normal EN/PL prose whose tokenized length is `<= maxStateTokens` is returned verbatim
    /// (`wasCapped == false`). Dense Unicode exceeding `maxStateTokens` is truncated on
    /// extended-grapheme-cluster (`Character`) boundaries via binary search so valid UTF-8 and
    /// multi-scalar emoji clusters are never split.
    public static func capStateOnce(
        stateText: String,
        maxStateTokens: Int,
        neutralizer: Format2Neutralizer,
        tokenizer: any Format2Tokenizer
    ) throws(BasalRuntimeError) -> Format2CappedState {
        let clampedLimit = max(0, maxStateTokens)
        let neutralizedFull = neutralizer.neutralize(stateText)
        let fullTokens = try tokenizer.tokenize(neutralizedFull)
        if fullTokens.count <= clampedLimit {
            return Format2CappedState(
                stateText: stateText,
                originalTokenCount: fullTokens.count,
                cappedTokenCount: fullTokens.count,
                wasCapped: false
            )
        }
        if clampedLimit == 0 {
            return Format2CappedState(
                stateText: "",
                originalTokenCount: fullTokens.count,
                cappedTokenCount: 0,
                wasCapped: true
            )
        }

        let characters = Array(stateText)
        var low = 0
        var high = characters.count
        var bestPrefix = ""
        var bestCount = 0

        while low <= high {
            let mid = low + (high - low) / 2
            let candidate = String(characters[0..<mid])
            let count = try tokenizer.tokenize(neutralizer.neutralize(candidate)).count
            if count <= clampedLimit {
                bestPrefix = candidate
                bestCount = count
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        return Format2CappedState(
            stateText: bestPrefix,
            originalTokenCount: fullTokens.count,
            cappedTokenCount: bestCount,
            wasCapped: true
        )
    }
}
