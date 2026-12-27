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
    /// Maps `tokenizerJSONURL` read-only, verifies its SHA-256 and byte length against `binding`,
    /// and byte-scans the JSON directly without constructing a Foundation DOM tree.
    public func loadTokenizer(
        for binding: TokenizerDigestBinding,
        tokenizerJSONURL: URL
    ) throws(BasalRuntimeError) -> Qwen35BPETokenizer {
        if let cached = cache[binding] {
            return cached
        }
        let loaded = try Qwen35BPETokenizer.load(
            fromTokenizerJSON: tokenizerJSONURL,
            pathLabel: binding.path,
            expectedSHA256: binding.sha256,
            expectedBytes: binding.bytes
        )
        cache[binding] = loaded
        return loaded
    }

    /// Loads a `Format2PromptTokenCounter` bound to `admitted.tokenizerBinding` under `releaseDirectory`.
    public func loadPromptTokenCounter(
        for admitted: AdmittedArtifact,
        releaseDirectory: URL,
        chatTemplate: Format2ChatTemplate = .qwen35NoThinking
    ) throws(BasalRuntimeError) -> Format2PromptTokenCounter {
        let tokenizerURL = releaseDirectory.appendingPathComponent(admitted.tokenizerBinding.path)
        let tokenizer = try loadTokenizer(
            for: admitted.tokenizerBinding,
            tokenizerJSONURL: tokenizerURL
        )
        return Format2PromptTokenCounter(tokenizer: tokenizer, chatTemplate: chatTemplate)
    }

    /// Clears cached tokenizers (for example on app backgrounding or model switch).
    public func clearCache() {
        cache.removeAll()
    }
}
