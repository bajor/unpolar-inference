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
/// Stores only 256 base byte IDs, `added_tokens`, and packed integer merge pairs without
/// constructing a Foundation JSON DOM tree.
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

    private let preTokenizerRegex: LockedRegex
    private let unnormalizedIndex: [UnicodeScalar: [IndexedAddedToken]]
    private let normalizedIndex: [UnicodeScalar: [IndexedAddedToken]]

    struct IndexedAddedToken: Sendable {
        let token: Qwen35AddedToken
        let scalars: [UnicodeScalar]
    }

    public var specialTokenNames: [String] {
        addedTokens.filter(\.special).map(\.content).sorted()
    }

    init(
        sourceSHA256: SHA256Digest,
        sourceBytes: UInt64,
        normalizer: Qwen35NormalizerKind,
        addedTokens: [Qwen35AddedToken],
        byteToTokenID: [Int32],
        mergeTable: [UInt64: UInt64]
    ) throws(BasalRuntimeError) {
        self.sourceSHA256 = sourceSHA256
        self.sourceBytes = sourceBytes
        self.normalizer = normalizer
        self.addedTokens = addedTokens
        self.byteToTokenID = byteToTokenID
        self.mergeTable = mergeTable
        self.preTokenizerRegex = try Self.makePreTokenizerRegex()
        self.unnormalizedIndex = Self.buildAddedIndex(addedTokens.filter { !$0.normalized })
        self.normalizedIndex = Self.buildAddedIndex(addedTokens.filter(\.normalized))
    }

    /// Loads `tokenizer.json` via zero-DOM UTF-8 byte scanning (no `NSJSONSerialization` spike),
    /// verifying optional expected digest and byte length before parsing (`TOK-01`).
    public static func load(
        fromTokenizerJSON url: URL,
        pathLabel: String? = nil,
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
            pathLabel: pathLabel ?? url.path,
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
        try Self.verifyExpectedBinding(
            pathLabel: pathLabel,
            actualSHA256: actualSHA,
            actualBytes: actualBytes,
            expectedSHA256: expectedSHA256,
            expectedBytes: expectedBytes
        )
        return try Qwen35TokenizerJSONLoader.parse(
            data: data,
            sourceSHA256: actualSHA,
            sourceBytes: actualBytes
        )
    }

    /// Loads a compact prebuilt `.utok` binary table bound by BOTH its own file digest
    /// (`expectedTableBinding`) and the originating `tokenizer.json` digest (`expectedSourceTokenizer`).
    public static func loadCompactTable(
        from url: URL,
        expectedTableBinding: TokenizerDigestBinding,
        expectedSourceTokenizer: TokenizerDigestBinding
    ) throws(BasalRuntimeError) -> Qwen35BPETokenizer {
        let data: Data
        do {
            data = try Data(contentsOf: url, options: .mappedIfSafe)
        } catch {
            throw .invalidTokenizer(
                "failed reading compact table '\(url.lastPathComponent)': \(error.localizedDescription)"
            )
        }
        let actualTableSHA = Self.sha256(of: data)
        let actualTableBytes = UInt64(data.count)
        try Self.verifyExpectedBinding(
            pathLabel: expectedTableBinding.path,
            actualSHA256: actualTableSHA,
            actualBytes: actualTableBytes,
            expectedSHA256: expectedTableBinding.sha256,
            expectedBytes: expectedTableBinding.bytes
        )
        return try Qwen35CompactVocabCodec.decode(
            data: data,
            pathLabel: expectedSourceTokenizer.path,
            expectedSourceTokenizer: expectedSourceTokenizer
        )
    }

    /// Serializes this tokenizer to a compact self-checksummed `.utok` binary table.
    public func serializeCompactTable() throws(BasalRuntimeError) -> Data {
        try Qwen35CompactVocabCodec.encode(self)
    }

    /// Tokenizes `text` into exact Qwen3.5 token IDs matching Hugging Face `tokenizers` (`add_special_tokens=False`).
    public func tokenize(_ text: String) throws(BasalRuntimeError) -> [Int32] {
        guard !text.isEmpty else { return [] }
        var output: [Int32] = []
        output.reserveCapacity(max(16, text.utf8.count / 3))

        for segment in splitAddedTokens(in: text, index: unnormalizedIndex) {
            switch segment {
            case .added(let id):
                output.append(id)
            case .text(let raw):
                let normalized = normalizeText(raw)
                guard !normalized.isEmpty else { continue }
                for sub in splitAddedTokens(in: normalized, index: normalizedIndex) {
                    switch sub {
                    case .added(let id):
                        output.append(id)
                    case .text(let slice):
                        encodePreTokenized(slice, into: &output)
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
        index: [UnicodeScalar: [IndexedAddedToken]]
    ) -> [SplitSegment] {
        guard !index.isEmpty, !text.isEmpty else {
            return text.isEmpty ? [] : [.text(text)]
        }
        let scalars = Array(text.unicodeScalars)
        var segments: [SplitSegment] = []
        var textStart = 0
        var idx = 0
        while idx < scalars.count {
            let matched = index[scalars[idx]].flatMap {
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
        candidates: [IndexedAddedToken]
    ) -> IndexedAddedToken? {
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

    private func encodePreTokenized(_ text: String, into output: inout [Int32]) {
        var cursor = text.startIndex
        for range in preTokenizerRegex.matchRanges(in: text) {
            if range.lowerBound > cursor {
                encodeBPEPiece(text[cursor..<range.lowerBound], into: &output)
            }
            encodeBPEPiece(text[range], into: &output)
            cursor = range.upperBound
        }
        if cursor < text.endIndex {
            encodeBPEPiece(text[cursor..<text.endIndex], into: &output)
        }
    }

    /// O(n log n) rank-ordered BPE merge using a doubly-linked index list and binary min-heap.
    ///
    /// Ordering heap entries by `(rank, leftIndex)` guarantees leftmost-first tie-breaking identical
    /// to Hugging Face BPE even on adversarial multi-kilobyte repeated-character runs.
    private func encodeBPEPiece(_ piece: Substring, into output: inout [Int32]) {
        let utf8 = piece.utf8
        let count = utf8.count
        guard count > 0 else { return }
        if count == 1 {
            output.append(byteToTokenID[Int(utf8[utf8.startIndex])])
            return
        }

        var tokens = [Int32]()
        tokens.reserveCapacity(count)
        for byte in utf8 {
            tokens.append(byteToTokenID[Int(byte)])
        }

        var state = BPELinkedState(count: count, tokens: tokens)
        for idx in 0..<(count - 1) {
            pushCandidateIfPresent(
                leftIdx: idx, rightIdx: idx + 1, tokens: state.tokens, into: &state.heap)
        }
        while let entry = state.heap.popMin() {
            applyMergeCandidate(entry, state: &state)
        }

        var idx = 0
        while idx != -1 {
            output.append(state.tokens[idx])
            idx = state.next[idx]
        }
    }

    private func applyMergeCandidate(
        _ entry: BPEMergeCandidate,
        state: inout BPELinkedState
    ) {
        let leftIdx = entry.leftIdx
        let rightIdx = entry.rightIdx
        guard state.alive[leftIdx], state.alive[rightIdx],
            state.next[leftIdx] == rightIdx,
            state.tokens[leftIdx] == entry.leftToken,
            state.tokens[rightIdx] == entry.rightToken
        else { return }

        state.tokens[leftIdx] = entry.mergedToken
        state.alive[rightIdx] = false
        let afterRight = state.next[rightIdx]
        state.next[leftIdx] = afterRight
        if afterRight != -1 {
            state.prev[afterRight] = leftIdx
            pushCandidateIfPresent(
                leftIdx: leftIdx,
                rightIdx: afterRight,
                tokens: state.tokens,
                into: &state.heap
            )
        }
        let beforeLeft = state.prev[leftIdx]
        if beforeLeft != -1 {
            pushCandidateIfPresent(
                leftIdx: beforeLeft,
                rightIdx: leftIdx,
                tokens: state.tokens,
                into: &state.heap
            )
        }
    }

    private func pushCandidateIfPresent(
        leftIdx: Int,
        rightIdx: Int,
        tokens: [Int32],
        into heap: inout BPEMergeMinHeap
    ) {
        let leftTok = tokens[leftIdx]
        let rightTok = tokens[rightIdx]
        guard let packed = mergeTable[Self.packPair(left: leftTok, right: rightTok)] else { return }
        let rank = UInt32(packed >> 32)
        let merged = Int32(bitPattern: UInt32(truncatingIfNeeded: packed))
        heap.push(
            BPEMergeCandidate(
                rank: rank,
                leftIdx: leftIdx,
                rightIdx: rightIdx,
                leftToken: leftTok,
                rightToken: rightTok,
                mergedToken: merged
            )
        )
    }

    static func packPair(left: Int32, right: Int32) -> UInt64 {
        (UInt64(UInt32(bitPattern: left)) << 32) | UInt64(UInt32(bitPattern: right))
    }

    static func packMergeValue(rank: UInt32, mergedID: Int32) -> UInt64 {
        (UInt64(rank) << 32) | UInt64(UInt32(bitPattern: mergedID))
    }

    static func verifyExpectedBinding(
        pathLabel: String,
        actualSHA256: SHA256Digest,
        actualBytes: UInt64,
        expectedSHA256: SHA256Digest?,
        expectedBytes: UInt64?
    ) throws(BasalRuntimeError) {
        let targetSHA = expectedSHA256 ?? actualSHA256
        let targetBytes = expectedBytes ?? actualBytes
        if actualSHA256 != targetSHA || actualBytes != targetBytes {
            throw .tokenizerDigestMismatch(
                path: pathLabel,
                expectedSHA256: targetSHA,
                expectedBytes: targetBytes,
                actualSHA256: actualSHA256,
                actualBytes: actualBytes
            )
        }
    }

    static func formatSHA256Hex<S: Sequence>(_ bytes: S) -> SHA256Digest?
    where S.Element == UInt8 {
        let hex = bytes.map { byte in
            let text = String(byte, radix: 16)
            return text.count == 1 ? "0" + text : text
        }.joined()
        return SHA256Digest(rawValue: hex)
    }

    static func sha256(of data: Data) -> SHA256Digest {
        guard let typed = formatSHA256Hex(SHA256.hash(data: data)) else {
            preconditionFailure("CryptoKit SHA256 produced invalid hex")
        }
        return typed
    }

    private static func buildAddedIndex(
        _ tokens: [Qwen35AddedToken]
    ) -> [UnicodeScalar: [IndexedAddedToken]] {
        let sorted = tokens.sorted { lhs, rhs in
            let leftCount = lhs.content.unicodeScalars.count
            let rightCount = rhs.content.unicodeScalars.count
            if leftCount != rightCount { return leftCount > rightCount }
            return lhs.content < rhs.content
        }
        var byFirst: [UnicodeScalar: [IndexedAddedToken]] = [:]
        for tok in sorted where !tok.content.isEmpty {
            let scalars = Array(tok.content.unicodeScalars)
            byFirst[scalars[0], default: []].append(IndexedAddedToken(token: tok, scalars: scalars))
        }
        return byFirst
    }

    private static func makePreTokenizerRegex() throws(BasalRuntimeError) -> LockedRegex {
        do {
            let compiled = try Regex(qwen35PreTokenizerPattern).matchingSemantics(.unicodeScalar)
            return LockedRegex(compiled)
        } catch {
            throw .tokenizationFailed("failed compiling Qwen3.5 regex: \(error)")
        }
    }
}

/// Thread-safe holder around compiled `_StringProcessing.Regex` (which is not marked `Sendable`
/// in Swift 6). Serializes matching behind `NSLock` so concurrent `tokenize(_:)` calls cannot race.
private final class LockedRegex: @unchecked Sendable {
    private let lock = NSLock()
    private let regex: Regex<AnyRegexOutput>

    init(_ regex: Regex<AnyRegexOutput>) {
        self.regex = regex
    }

    func matchRanges(in text: String) -> [Range<String.Index>] {
        lock.withLock {
            text.matches(of: regex).map(\.range)
        }
    }
}

private struct BPELinkedState {
    var tokens: [Int32]
    var prev: [Int]
    var next: [Int]
    var alive: [Bool]
    var heap: BPEMergeMinHeap

    init(count: Int, tokens: [Int32]) {
        self.tokens = tokens
        self.prev = Array(-1..<(count - 1))
        var nextIndices = Array(1...count)
        nextIndices[count - 1] = -1
        self.next = nextIndices
        self.alive = [Bool](repeating: true, count: count)
        self.heap = BPEMergeMinHeap()
    }
}

private struct BPEMergeCandidate {
    let rank: UInt32
    let leftIdx: Int
    let rightIdx: Int
    let leftToken: Int32
    let rightToken: Int32
    let mergedToken: Int32

    static func isHigherPriority(_ lhs: Self, than rhs: Self) -> Bool {
        if lhs.rank != rhs.rank { return lhs.rank < rhs.rank }
        return lhs.leftIdx < rhs.leftIdx
    }
}

private struct BPEMergeMinHeap {
    private var storage: [BPEMergeCandidate] = []

    mutating func push(_ item: BPEMergeCandidate) {
        storage.append(item)
        siftUp(from: storage.count - 1)
    }

    mutating func popMin() -> BPEMergeCandidate? {
        guard !storage.isEmpty else { return nil }
        if storage.count == 1 { return storage.removeLast() }
        let top = storage[0]
        storage[0] = storage.removeLast()
        siftDown(from: 0)
        return top
    }

    private mutating func siftUp(from startIndex: Int) {
        var child = startIndex
        while child > 0 {
            let parent = (child - 1) / 2
            guard BPEMergeCandidate.isHigherPriority(storage[child], than: storage[parent]) else {
                break
            }
            storage.swapAt(child, parent)
            child = parent
        }
    }

    private func isHigherPriority(_ lhsIndex: Int, than rhsIndex: Int) -> Bool {
        BPEMergeCandidate.isHigherPriority(storage[lhsIndex], than: storage[rhsIndex])
    }

    private mutating func siftDown(from startIndex: Int) {
        var parent = startIndex
        let count = storage.count
        while true {
            let left = 2 * parent + 1
            let right = left + 1
            var best = parent
            if left < count, isHigherPriority(left, than: best) {
                best = left
            }
            if right < count, isHigherPriority(right, than: best) {
                best = right
            }
            if best == parent { break }
            storage.swapAt(parent, best)
            parent = best
        }
    }
}
