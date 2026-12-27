import DecisionContract
import Foundation

import struct CryptoKit.SHA256

/// Normalizer supported by the pure-Swift Qwen3.5 BPE tokenizer (`TOK-01`, `068`).
public enum Qwen35NormalizerKind: UInt8, Equatable, Hashable, Sendable {
    case none = 0
    case nfc = 1
}

/// One `added_tokens` entry parsed from Hugging Face `tokenizer.json`.
public struct Qwen35AddedToken: Equatable, Hashable, Sendable {
    public let id: Int32
    public let content: String
    public let singleWord: Bool
    public let lstrip: Bool
    public let rstrip: Bool
    public let normalized: Bool
    public let special: Bool

    public init(
        id: Int32,
        content: String,
        singleWord: Bool = false,
        lstrip: Bool = false,
        rstrip: Bool = false,
        normalized: Bool = false,
        special: Bool = false
    ) {
        self.id = id
        self.content = content
        self.singleWord = singleWord
        self.lstrip = lstrip
        self.rstrip = rstrip
        self.normalized = normalized
        self.special = special
    }
}

/// Lightweight pure-Swift Qwen3.5 BPE tokenizer verified 1:1 against HF Python and `llama_tokenize`.
///
/// Requires zero GGUF weights and zero Metal initialization (`TOK-01`, `068`).
/// Stores only 256 base byte IDs, `added_tokens`, and packed integer merge pairs so steady-state
/// memory stays small (~6-10 MiB for 248k `pico`, ~1-2 MiB for 40k `pico-t`).
public struct Qwen35BPETokenizer: Format2Tokenizer, Sendable {
    /// Exact Qwen2/3.5 pre-tokenizer regex from `basal-omni-pico/tokenizer.json`.
    public static let qwen35PreTokenizerPattern =
        #"(?i:'s|'t|'re|'ve|'m|'ll|'d)|[^\r\n\p{L}\p{N}]?\p{L}+|\p{N}"#
        + #"| ?[^\s\p{L}\p{N}]+[\r\n]*|\s*[\r\n]+|\s+(?!\S)|\s+"#

    public let sourceSHA256: SHA256Digest
    public let sourceBytes: UInt64
    public let normalizer: Qwen35NormalizerKind
    public let addedTokens: [Qwen35AddedToken]
    public let byteToTokenID: [Int32]
    /// Key: `(leftID << 32) | rightID`; Value: `(rank << 32) | mergedID`.
    let mergeTable: [UInt64: UInt64]

    private let unnormalizedAdded: [Qwen35AddedToken]
    private let normalizedAdded: [Qwen35AddedToken]

    public var specialTokenNames: [String] {
        addedTokens.filter(\.special).map(\.content).sorted()
    }

    public var mergeCount: Int {
        mergeTable.count
    }

    init(
        sourceSHA256: SHA256Digest,
        sourceBytes: UInt64,
        normalizer: Qwen35NormalizerKind,
        addedTokens: [Qwen35AddedToken],
        byteToTokenID: [Int32],
        mergeTable: [UInt64: UInt64]
    ) throws(BasalRuntimeError) {
        guard byteToTokenID.count == 256 else {
            throw .invalidTokenizer("expected 256 base byte token IDs, got \(byteToTokenID.count)")
        }
        self.sourceSHA256 = sourceSHA256
        self.sourceBytes = sourceBytes
        self.normalizer = normalizer
        self.addedTokens = addedTokens
        self.byteToTokenID = byteToTokenID
        self.mergeTable = mergeTable
        self.unnormalizedAdded = Self.sortLongestFirst(addedTokens.filter { !$0.normalized })
        self.normalizedAdded = Self.sortLongestFirst(addedTokens.filter(\.normalized))
    }

    /// Loads `tokenizer.json` with streaming UTF-8 parsing (no `NSJSONSerialization` DOM spike),
    /// verifying optional expected digest and byte length before parsing (`TOK-01`).
    public static func load(
        fromTokenizerJSON url: URL,
        expectedSHA256: SHA256Digest? = nil,
        expectedBytes: UInt64? = nil
    ) throws(BasalRuntimeError) -> Qwen35BPETokenizer {
        let data: Data
        do {
            data = try Data(contentsOf: url, options: .mappedIfSafe)
        } catch {
            throw .invalidTokenizer(
                "failed reading '\(url.lastPathComponent)': \(error.localizedDescription)"
            )
        }
        return try load(
            tokenizerJSONData: data,
            pathLabel: url.path,
            expectedSHA256: expectedSHA256,
            expectedBytes: expectedBytes
        )
    }

    /// Parses `tokenizer.json` bytes, verifying optional expected digest and byte length first.
    public static func load(
        tokenizerJSONData data: Data,
        pathLabel: String = "tokenizer.json",
        expectedSHA256: SHA256Digest? = nil,
        expectedBytes: UInt64? = nil
    ) throws(BasalRuntimeError) -> Qwen35BPETokenizer {
        let actualSHA = Self.sha256(of: data)
        let actualBytes = UInt64(data.count)
        if let expectedSHA256 {
            let expBytes = expectedBytes ?? actualBytes
            if actualSHA != expectedSHA256 || actualBytes != expBytes {
                throw .tokenizerDigestMismatch(
                    path: pathLabel,
                    expectedSHA256: expectedSHA256,
                    expectedBytes: expBytes,
                    actualSHA256: actualSHA,
                    actualBytes: actualBytes
                )
            }
        } else if let expectedBytes, actualBytes != expectedBytes {
            throw .tokenizerDigestMismatch(
                path: pathLabel,
                expectedSHA256: actualSHA,
                expectedBytes: expectedBytes,
                actualSHA256: actualSHA,
                actualBytes: actualBytes
            )
        }
        return try Qwen35TokenizerJSONLoader.parse(
            data: data,
            sourceSHA256: actualSHA,
            sourceBytes: actualBytes
        )
    }

    /// Loads a compact prebuilt `.utok` binary table verified against the bound `tokenizer.json` digest.
    public static func loadCompactTable(
        from url: URL,
        expectedTokenizerSHA256: SHA256Digest? = nil,
        expectedTokenizerBytes: UInt64? = nil
    ) throws(BasalRuntimeError) -> Qwen35BPETokenizer {
        let data: Data
        do {
            data = try Data(contentsOf: url, options: .mappedIfSafe)
        } catch {
            throw .invalidTokenizer(
                "failed reading compact table '\(url.lastPathComponent)': \(error.localizedDescription)"
            )
        }
        return try Qwen35CompactVocabCodec.decode(
            data: data,
            pathLabel: url.path,
            expectedTokenizerSHA256: expectedTokenizerSHA256,
            expectedTokenizerBytes: expectedTokenizerBytes
        )
    }

    /// Serializes this tokenizer to a compact self-checksummed `.utok` binary table.
    public func serializeCompactTable() -> Data {
        Qwen35CompactVocabCodec.encode(self)
    }

    /// Tokenizes `text` into exact Qwen3.5 token IDs matching Hugging Face `tokenizers` (`add_special_tokens=False`).
    public func tokenize(_ text: String) throws(BasalRuntimeError) -> [Int32] {
        guard !text.isEmpty else { return [] }
        let regex = try Self.makePreTokenizerRegex()
        var output: [Int32] = []
        output.reserveCapacity(max(16, text.utf8.count / 3))

        let stage1 = splitAddedTokens(in: text, tokens: unnormalizedAdded)
        for segment in stage1 {
            switch segment {
            case .added(let id):
                output.append(id)
            case .text(let raw):
                let normalized = normalizeText(raw)
                guard !normalized.isEmpty else { continue }
                if normalizedAdded.isEmpty {
                    encodePreTokenized(normalized, regex: regex, into: &output)
                } else {
                    for sub in splitAddedTokens(in: normalized, tokens: normalizedAdded) {
                        switch sub {
                        case .added(let id):
                            output.append(id)
                        case .text(let slice):
                            encodePreTokenized(slice, regex: regex, into: &output)
                        }
                    }
                }
            }
        }
        return output
    }

    public func tokenCount(of text: String) throws(BasalRuntimeError) -> Int {
        try tokenize(text).count
    }
}

extension Qwen35BPETokenizer {
    private func normalizeText(_ text: String) -> String {
        switch normalizer {
        case .none:
            return text
        case .nfc:
            return text.precomposedStringWithCanonicalMapping
        }
    }

    private enum SplitSegment {
        case added(Int32)
        case text(String)
    }

    private func splitAddedTokens(
        in text: String,
        tokens: [Qwen35AddedToken]
    ) -> [SplitSegment] {
        guard !tokens.isEmpty, !text.isEmpty else {
            return text.isEmpty ? [] : [.text(text)]
        }
        let scalars = Array(text.unicodeScalars)
        var byFirst: [UnicodeScalar: [(token: Qwen35AddedToken, scalars: [UnicodeScalar])]] = [:]
        for tok in tokens where !tok.content.isEmpty {
            let tokScalars = Array(tok.content.unicodeScalars)
            byFirst[tokScalars[0], default: []].append((tok, tokScalars))
        }

        var segments: [SplitSegment] = []
        var textStart = 0
        var idx = 0
        while idx < scalars.count {
            let matched = byFirst[scalars[idx]].flatMap {
                findLongestAddedMatch(in: scalars, at: idx, candidates: $0)
            }
            if let match = matched {
                let matchStart = expandLstrip(
                    in: scalars,
                    from: idx,
                    floor: textStart,
                    enabled: match.token.lstrip
                )
                let matchEnd = expandRstrip(
                    in: scalars,
                    from: idx + match.scalars.count,
                    enabled: match.token.rstrip
                )
                if matchStart > textStart {
                    let slice = String(String.UnicodeScalarView(scalars[textStart..<matchStart]))
                    segments.append(.text(slice))
                }
                segments.append(.added(match.token.id))
                idx = matchEnd
                textStart = matchEnd
            } else {
                idx += 1
            }
        }
        if textStart < scalars.count {
            let tail = String(String.UnicodeScalarView(scalars[textStart..<scalars.count]))
            segments.append(.text(tail))
        }
        return segments
    }

    private func findLongestAddedMatch(
        in scalars: [UnicodeScalar],
        at start: Int,
        candidates: [(token: Qwen35AddedToken, scalars: [UnicodeScalar])]
    ) -> (token: Qwen35AddedToken, scalars: [UnicodeScalar])? {
        for candidate in candidates {
            let end = start + candidate.scalars.count
            guard end <= scalars.count, scalars[start..<end].elementsEqual(candidate.scalars) else {
                continue
            }
            if candidate.token.singleWord {
                let leftWord = start > 0 && Self.isWordScalar(scalars[start - 1])
                let rightWord = end < scalars.count && Self.isWordScalar(scalars[end])
                if leftWord || rightWord {
                    continue
                }
            }
            return candidate
        }
        return nil
    }

    private func expandLstrip(
        in scalars: [UnicodeScalar],
        from index: Int,
        floor: Int,
        enabled: Bool
    ) -> Int {
        guard enabled else { return index }
        var pos = index
        while pos > floor && scalars[pos - 1].properties.isWhitespace {
            pos -= 1
        }
        return pos
    }

    private func expandRstrip(
        in scalars: [UnicodeScalar],
        from index: Int,
        enabled: Bool
    ) -> Int {
        guard enabled else { return index }
        var pos = index
        while pos < scalars.count && scalars[pos].properties.isWhitespace {
            pos += 1
        }
        return pos
    }

    private static func isWordScalar(_ scalar: UnicodeScalar) -> Bool {
        scalar == "_" || scalar.properties.isAlphabetic || scalar.properties.numericType != nil
    }

    private func encodePreTokenized(
        _ text: String,
        regex: Regex<AnyRegexOutput>,
        into output: inout [Int32]
    ) {
        var cursor = text.startIndex
        for match in text.matches(of: regex) {
            if match.range.lowerBound > cursor {
                encodeBPEPiece(text[cursor..<match.range.lowerBound], into: &output)
            }
            encodeBPEPiece(text[match.range], into: &output)
            cursor = match.range.upperBound
        }
        if cursor < text.endIndex {
            encodeBPEPiece(text[cursor..<text.endIndex], into: &output)
        }
    }

    private func encodeBPEPiece(_ piece: Substring, into output: inout [Int32]) {
        let utf8 = piece.utf8
        guard !utf8.isEmpty else { return }
        if utf8.count == 1 {
            output.append(byteToTokenID[Int(utf8[utf8.startIndex])])
            return
        }
        var tokens: [Int32] = []
        tokens.reserveCapacity(utf8.count)
        for byte in utf8 {
            tokens.append(byteToTokenID[Int(byte)])
        }
        while tokens.count >= 2, let best = findLowestRankPair(in: tokens) {
            applyPairMerge(best, to: &tokens)
        }
        output.append(contentsOf: tokens)
    }

    private struct BestMergePair {
        let left: Int32
        let right: Int32
        let merged: Int32
    }

    private func findLowestRankPair(in tokens: [Int32]) -> BestMergePair? {
        var bestRank = UInt32.max
        var best: BestMergePair?
        for idx in 0..<(tokens.count - 1) {
            let left = tokens[idx]
            let right = tokens[idx + 1]
            guard let packed = mergeTable[Self.packPair(left: left, right: right)] else { continue }
            let rank = UInt32(packed >> 32)
            if rank < bestRank {
                bestRank = rank
                let merged = Int32(bitPattern: UInt32(truncatingIfNeeded: packed))
                best = BestMergePair(left: left, right: right, merged: merged)
            }
        }
        return best
    }

    private func applyPairMerge(_ pair: BestMergePair, to tokens: inout [Int32]) {
        var writeIdx = 0
        var readIdx = 0
        while readIdx < tokens.count {
            let matchesPair =
                readIdx + 1 < tokens.count
                && tokens[readIdx] == pair.left
                && tokens[readIdx + 1] == pair.right
            if matchesPair {
                tokens[writeIdx] = pair.merged
                readIdx += 2
            } else {
                tokens[writeIdx] = tokens[readIdx]
                readIdx += 1
            }
            writeIdx += 1
        }
        tokens.removeLast(tokens.count - writeIdx)
    }

    static func packPair(left: Int32, right: Int32) -> UInt64 {
        (UInt64(UInt32(bitPattern: left)) << 32) | UInt64(UInt32(bitPattern: right))
    }

    static func packMergeValue(rank: UInt32, mergedID: Int32) -> UInt64 {
        (UInt64(rank) << 32) | UInt64(UInt32(bitPattern: mergedID))
    }

    static func sha256(of data: Data) -> SHA256Digest {
        let digest = SHA256.hash(data: data)
        let hex = digest.map { byte in
            let text = String(byte, radix: 16)
            return text.count == 1 ? "0" + text : text
        }.joined()
        guard let typed = SHA256Digest(rawValue: hex) else {
            preconditionFailure("CryptoKit SHA256 produced invalid hex")
        }
        return typed
    }

    private static func sortLongestFirst(_ tokens: [Qwen35AddedToken]) -> [Qwen35AddedToken] {
        tokens.sorted { lhs, rhs in
            let leftCount = lhs.content.unicodeScalars.count
            let rightCount = rhs.content.unicodeScalars.count
            if leftCount != rightCount { return leftCount > rightCount }
            return lhs.content < rhs.content
        }
    }

    private static func makePreTokenizerRegex() throws(BasalRuntimeError) -> Regex<AnyRegexOutput> {
        do {
            return try Regex(qwen35PreTokenizerPattern).matchingSemantics(.unicodeScalar)
        } catch {
            throw .tokenizationFailed("failed compiling Qwen3.5 regex: \(error)")
        }
    }
}
