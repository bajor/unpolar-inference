import DecisionContract
import Foundation

/// Exact format-2 prompt token overhead and remaining post allowance (`BUDGET-04`, `ADR-0064` #6).
public struct Format2PromptFitReport: Equatable, Hashable, Sendable {
    public let emptyStatePromptTokens: Int
    public let nCtx: Int
    public let minPostTokenAllowance: Int
    public let remainingPostTokenAllowance: Int
    public let fits: Bool

    public init(
        emptyStatePromptTokens: Int,
        nCtx: Int,
        minPostTokenAllowance: Int
    ) {
        self.emptyStatePromptTokens = emptyStatePromptTokens
        self.nCtx = nCtx
        self.minPostTokenAllowance = minPostTokenAllowance
        self.remainingPostTokenAllowance = max(0, nCtx - emptyStatePromptTokens)
        self.fits = (nCtx - emptyStatePromptTokens) >= minPostTokenAllowance
    }
}

/// Pure-Swift format-2 prompt-token counter for live editor counters and filter-save validation (`068`).
///
/// Operates solely over `Qwen35BPETokenizer` and `Format2PromptRenderer` with zero GGUF weights and
/// zero Metal shader initialization.
public struct Format2PromptTokenCounter: Sendable {
    public let tokenizer: Qwen35BPETokenizer
    public let renderer: Format2PromptRenderer

    public init(
        tokenizer: Qwen35BPETokenizer,
        chatTemplate: Format2ChatTemplate = .qwen35NoThinking,
        extraSpecialTokenNames: [String] = []
    ) {
        self.tokenizer = tokenizer
        let specials = Array(Set(tokenizer.specialTokenNames).union(extraSpecialTokenNames))
            .sorted()
        self.renderer = Format2PromptRenderer(
            chatTemplate: chatTemplate,
            neutralizer: Format2Neutralizer(specialTokenNames: specials)
        )
    }

    /// Tokenizes arbitrary text using the bound pure-Swift Qwen3.5 BPE tokenizer.
    public func tokenize(_ text: String) throws(BasalRuntimeError) -> [Int32] {
        try tokenizer.tokenize(text)
    }

    /// Counts tokens in arbitrary text using the bound pure-Swift Qwen3.5 BPE tokenizer.
    public func tokenCount(of text: String) throws(BasalRuntimeError) -> Int {
        try tokenizer.tokenCount(of: text)
    }

    /// Computes exact rendered format-2 token counts for `state` and `question` across option orders.
    public func renderedPromptTokenCounts(
        state: String,
        question: Format2Question,
        orders: Int = 1
    ) throws(BasalRuntimeError) -> [Int] {
        let rendered: [Format2RenderedPrompt]
        do {
            rendered = try renderer.renderOrders(state: state, question: question, orders: orders)
        } catch {
            throw .promptError(error)
        }
        var counts: [Int] = []
        counts.reserveCapacity(rendered.count)
        for prompt in rendered {
            counts.append(try tokenizer.tokenCount(of: prompt.prompt))
        }
        return counts
    }

    /// Evaluates empty-state rendered format-2 prompt overhead and remaining post-token allowance.
    public func evaluatePromptFit(
        question: Format2Question,
        nCtx: Int,
        minPostTokenAllowance: Int,
        orders: Int = 1
    ) throws(BasalRuntimeError) -> Format2PromptFitReport {
        let counts = try renderedPromptTokenCounts(state: "", question: question, orders: orders)
        let worstEmptyOverhead = counts.max() ?? 0
        return Format2PromptFitReport(
            emptyStatePromptTokens: worstEmptyOverhead,
            nCtx: nCtx,
            minPostTokenAllowance: minPostTokenAllowance
        )
    }

    /// Evaluates prompt fit against a `ProfileContractSpec` and active `nCtx` (`ADR-0064` #6).
    public func evaluatePromptFit(
        question: Format2Question,
        spec: ProfileContractSpec,
        nCtx: Int,
        orders: Int = 1
    ) throws(BasalRuntimeError) -> Format2PromptFitReport {
        try evaluatePromptFit(
            question: question,
            nCtx: nCtx,
            minPostTokenAllowance: spec.inputContract.minPostTokenAllowance,
            orders: orders
        )
    }

    /// Verifies all 255 format-2 option codes are distinct single tokens at the answer position (`B4`).
    public func validateOptionCodes() throws(BasalRuntimeError) -> [Int32] {
        try Format2OptionCodeValidator.validate(
            tokenizer: tokenizer,
            probePrompt: renderer.optionCodeProbePrompt()
        )
    }
}
