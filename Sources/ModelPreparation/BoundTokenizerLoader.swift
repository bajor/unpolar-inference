import BasalRuntime
import DecisionContract
import Foundation
import ModelAdmission

/// Off-MainActor lazy loader binding each model tuple strictly to its manifest tokenizer digest (`068`).
///
/// Serves the containing app's `PromptFitPort` (`072a`, `073`, `074`) without loading GGUF weights,
/// without initializing Metal, and without `NSJSONSerialization` DOM RAM spikes.
public actor BoundTokenizerLoader {
    private var cache: [TokenizerDigestBinding: Qwen35BPETokenizer] = [:]

    public init() {}

    /// Loads and caches the pure-Swift BPE tokenizer verified strictly by `binding` (`bytes` + `sha256`).
    ///
    /// When `compactTableURL` is supplied and present on disk, loads the compact `.utok` table after
    /// verifying its checksum and embedded `tokenizer.json` digest binding; otherwise streams
    /// `tokenizerJSONURL` after verifying its SHA-256 and byte length against `binding`.
    public func loadTokenizer(
        for binding: TokenizerDigestBinding,
        tokenizerJSONURL: URL,
        compactTableURL: URL? = nil
    ) throws(BasalRuntimeError) -> Qwen35BPETokenizer {
        if let cached = cache[binding] {
            return cached
        }
        let loaded: Qwen35BPETokenizer
        if let compactTableURL, FileManager.default.fileExists(atPath: compactTableURL.path) {
            loaded = try Qwen35BPETokenizer.loadCompactTable(
                from: compactTableURL,
                expectedTokenizerSHA256: binding.sha256,
                expectedTokenizerBytes: binding.bytes
            )
        } else {
            loaded = try Qwen35BPETokenizer.load(
                fromTokenizerJSON: tokenizerJSONURL,
                expectedSHA256: binding.sha256,
                expectedBytes: binding.bytes
            )
        }
        cache[binding] = loaded
        return loaded
    }

    /// Loads a `Format2PromptTokenCounter` bound to `admitted.tokenizerBinding` under `releaseDirectory`.
    public func loadPromptTokenCounter(
        for admitted: AdmittedArtifact,
        releaseDirectory: URL,
        chatTemplate: Format2ChatTemplate = .qwen35NoThinking,
        compactTableURL: URL? = nil
    ) throws(BasalRuntimeError) -> Format2PromptTokenCounter {
        let tokenizerURL = releaseDirectory.appendingPathComponent(admitted.tokenizerBinding.path)
        let tokenizer = try loadTokenizer(
            for: admitted.tokenizerBinding,
            tokenizerJSONURL: tokenizerURL,
            compactTableURL: compactTableURL
        )
        return Format2PromptTokenCounter(tokenizer: tokenizer, chatTemplate: chatTemplate)
    }

    /// Evaluates rendered format-2 prompt fit off-MainActor for filter-save validation (`ADR-0064` #6).
    public func evaluatePromptFit(
        question: Format2Question,
        spec: ProfileContractSpec,
        nCtx: Int,
        orders: Int = 1,
        binding: TokenizerDigestBinding,
        tokenizerJSONURL: URL,
        compactTableURL: URL? = nil
    ) throws(BasalRuntimeError) -> Format2PromptFitReport {
        let tokenizer = try loadTokenizer(
            for: binding,
            tokenizerJSONURL: tokenizerJSONURL,
            compactTableURL: compactTableURL
        )
        let counter = Format2PromptTokenCounter(tokenizer: tokenizer)
        return try counter.evaluatePromptFit(
            question: question,
            spec: spec,
            nCtx: nCtx,
            orders: orders
        )
    }

    /// Clears cached tokenizers (for example on app backgrounding or model switch).
    public func clearCache() {
        cache.removeAll()
    }
}
