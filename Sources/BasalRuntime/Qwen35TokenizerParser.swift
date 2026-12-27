import DecisionContract
import Foundation

/// Streaming UTF-8 scanner for Hugging Face `tokenizer.json` avoiding `NSJSONSerialization` RAM spikes.
enum Qwen35TokenizerJSONLoader {
    private struct TopLevelFields {
        var normalizer: Qwen35NormalizerKind = .none
        var addedTokens: [Qwen35AddedToken] = []
        var preTokenizerValid = false
        var parsedModel: ParsedBPEModel?
        var seenKeys: Set<String> = []

        mutating func apply(_ key: String, cursor: inout UTF8JSONCursor) throws(BasalRuntimeError) {
            if !seenKeys.insert(key).inserted {
                throw .invalidTokenizer("tokenizer.json contains duplicate top-level key '\(key)'")
            }
            switch key {
            case "normalizer":
                normalizer = try Qwen35TokenizerJSONLoader.parseNormalizer(&cursor)
            case "added_tokens":
                addedTokens = try Qwen35TokenizerJSONLoader.parseAddedTokens(&cursor)
            case "pre_tokenizer":
                try Qwen35TokenizerJSONLoader.validatePreTokenizer(&cursor)
                preTokenizerValid = true
            case "model":
                parsedModel = try Qwen35TokenizerJSONLoader.parseModel(&cursor)
            case "truncation":
                guard cursor.consumeLiteral("null") else {
                    throw .invalidTokenizer("tokenizer.json non-null 'truncation' is not supported")
                }
            case "padding":
                try Qwen35TokenizerJSONLoader.validatePadding(&cursor)
            default:
                try cursor.skipValue()
            }
        }
    }

    static func parse(
        data: Data,
        sourceSHA256: SHA256Digest,
        sourceBytes: UInt64
    ) throws(BasalRuntimeError) -> Qwen35BPETokenizer {
        let result: Result<Qwen35BPETokenizer, BasalRuntimeError> = data.withUnsafeBytes { rawBuf in
            do throws(BasalRuntimeError) {
                var cursor = UTF8JSONCursor(bytes: rawBuf.bindMemory(to: UInt8.self))
                try cursor.expectByte(0x7B)
                var fields = TopLevelFields()
                cursor.skipWhitespace()
                if cursor.peek() != 0x7D {
                    repeat {
                        let key = try cursor.readString()
                        try cursor.expectByte(0x3A)
                        try fields.apply(key, cursor: &cursor)
                        cursor.skipWhitespace()
                    } while cursor.consumeIf(0x2C)
                }
                try cursor.expectByte(0x7D)
                guard fields.preTokenizerValid else {
                    return .failure(
                        .invalidTokenizer("tokenizer.json missing required Qwen3.5 'pre_tokenizer'")
                    )
                }
                guard let model = fields.parsedModel else {
                    return .failure(.invalidTokenizer("tokenizer.json missing 'model' object"))
                }
                return .success(
                    try Qwen35BPETokenizer(
                        sourceSHA256: sourceSHA256,
                        sourceBytes: sourceBytes,
                        normalizer: fields.normalizer,
                        addedTokens: fields.addedTokens,
                        byteToTokenID: model.byteToTokenID,
                        mergeTable: model.mergeTable
                    )
                )
            } catch {
                return .failure(error)
            }
        }
        return try result.get()
    }

    private struct ParsedBPEModel {
        let byteToTokenID: [Int32]
        let mergeTable: [UInt64: UInt64]
    }

    /// Accepts `null` or HF `BatchLongest` padding without `pad_to_multiple_of` (no-op on single encode).
    private static func validatePadding(_ cursor: inout UTF8JSONCursor) throws(BasalRuntimeError) {
        if cursor.consumeLiteral("null") { return }
        try cursor.expectByte(0x7B)
        var strategy: String?
        cursor.skipWhitespace()
        if cursor.peek() != 0x7D {
            repeat {
                let key = try cursor.readString()
                try cursor.expectByte(0x3A)
                if key == "strategy" {
                    strategy = try cursor.readString()
                } else if key == "pad_to_multiple_of" {
                    guard cursor.consumeLiteral("null") else {
                        throw .invalidTokenizer(
                            "tokenizer.json non-null pad_to_multiple_of is not supported")
                    }
                } else {
                    try cursor.skipValue()
                }
                cursor.skipWhitespace()
            } while cursor.consumeIf(0x2C)
        }
        try cursor.expectByte(0x7D)
        guard strategy == "BatchLongest" else {
            throw .invalidTokenizer(
                "tokenizer.json unsupported padding strategy '\(strategy ?? "<missing>")'")
        }
    }

    private static func parseNormalizer(
        _ cursor: inout UTF8JSONCursor
    ) throws(BasalRuntimeError) -> Qwen35NormalizerKind {
        if cursor.consumeLiteral("null") {
            return .none
        }
        try cursor.expectByte(0x7B)
        var typeName: String?
        cursor.skipWhitespace()
        if cursor.peek() != 0x7D {
            while true {
                let key = try cursor.readString()
                try cursor.expectByte(0x3A)
                if key == "type" {
                    typeName = try cursor.readString()
                } else {
                    try cursor.skipValue()
                }
                cursor.skipWhitespace()
                if cursor.consumeIf(0x2C) { continue }
                break
            }
        }
        try cursor.expectByte(0x7D)
        guard let typeName else {
            throw .invalidTokenizer("tokenizer.json normalizer missing 'type'")
        }
        switch typeName {
        case "NFC":
            return .nfc
        default:
            throw .invalidTokenizer("unsupported normalizer type '\(typeName)'")
        }
    }

    private static func parseAddedTokens(
        _ cursor: inout UTF8JSONCursor
    ) throws(BasalRuntimeError) -> [Qwen35AddedToken] {
        try cursor.expectByte(0x5B)  // '['
        var tokens: [Qwen35AddedToken] = []
        var seenIDs: Set<Int32> = []
        var seenContents: Set<String> = []
        cursor.skipWhitespace()
        if cursor.peek() != 0x5D {
            while true {
                let token = try parseSingleAddedToken(&cursor)
                guard token.id >= 0 else {
                    throw .invalidTokenizer("added_tokens contains negative id \(token.id)")
                }
                guard seenIDs.insert(token.id).inserted else {
                    throw .invalidTokenizer("added_tokens contains duplicate id \(token.id)")
                }
                guard seenContents.insert(token.content).inserted else {
                    throw .invalidTokenizer(
                        "added_tokens contains duplicate content '\(token.content)'")
                }
                tokens.append(token)
                cursor.skipWhitespace()
                if cursor.consumeIf(0x2C) { continue }
                break
            }
        }
        try cursor.expectByte(0x5D)  // ']'
        return tokens
    }

    private static func parseSingleAddedToken(
        _ cursor: inout UTF8JSONCursor
    ) throws(BasalRuntimeError) -> Qwen35AddedToken {
        try cursor.expectByte(0x7B)
        var builder = AddedTokenBuilder()
        cursor.skipWhitespace()
        if cursor.peek() != 0x7D {
            while true {
                let key = try cursor.readString()
                try cursor.expectByte(0x3A)
                try builder.applyField(key, cursor: &cursor)
                cursor.skipWhitespace()
                if cursor.consumeIf(0x2C) { continue }
                break
            }
        }
        try cursor.expectByte(0x7D)
        return try builder.build()
    }

    private struct AddedTokenBuilder {
        var id: Int32?
        var content: String?
        var singleWord = false
        var lstrip = false
        var rstrip = false
        var normalized = false
        var special = false

        mutating func applyField(
            _ key: String,
            cursor: inout UTF8JSONCursor
        ) throws(BasalRuntimeError) {
            switch key {
            case "id": id = try cursor.readInt32()
            case "content": content = try cursor.readString()
            case "single_word": singleWord = try cursor.readBool()
            case "lstrip": lstrip = try cursor.readBool()
            case "rstrip": rstrip = try cursor.readBool()
            case "normalized": normalized = try cursor.readBool()
            case "special": special = try cursor.readBool()
            default: try cursor.skipValue()
            }
        }

        func build() throws(BasalRuntimeError) -> Qwen35AddedToken {
            guard let id, let content else {
                throw .invalidTokenizer("added_tokens entry missing 'id' or 'content'")
            }
            return Qwen35AddedToken(
                id: id,
                content: content,
                singleWord: singleWord,
                lstrip: lstrip,
                rstrip: rstrip,
                normalized: normalized,
                special: special
            )
        }
    }
}

extension Qwen35TokenizerJSONLoader {
    /// Fail-closed validation of the exact Qwen3.5 `pre_tokenizer` pipeline (`Split` + `ByteLevel`).
    private static func validatePreTokenizer(
        _ cursor: inout UTF8JSONCursor
    ) throws(BasalRuntimeError) {
        let start = cursor.offset
        try cursor.skipValue()
        let end = cursor.offset
        let rawBytes = UnsafeBufferPointer(rebasing: cursor.bytes[start..<end])
        guard
            let root = try? JSONSerialization.jsonObject(with: Data(rawBytes)) as? [String: Any],
            root["type"] as? String == "Sequence",
            let stages = root["pretokenizers"] as? [[String: Any]],
            stages.count == 2
        else {
            throw .invalidTokenizer(
                "pre_tokenizer must be a 2-stage Qwen3.5 Sequence([Split, ByteLevel])"
            )
        }
        try validateSplitStage(stages[0])
        try validateByteLevelStage(stages[1])
    }

    private static func validateSplitStage(_ stage: [String: Any]) throws(BasalRuntimeError) {
        let pattern = stage["pattern"] as? [String: Any]
        let regex = pattern?["Regex"] as? String
        let behavior = stage["behavior"] as? String
        let invert = stage["invert"] as? Bool ?? false
        guard stage["type"] as? String == "Split",
            regex == Qwen35BPETokenizer.qwen35PreTokenizerPattern,
            behavior == "Isolated",
            !invert
        else {
            throw .invalidTokenizer("pre_tokenizer stage 0 does not match Qwen3.5 Split regex")
        }
    }

    private static func validateByteLevelStage(_ stage: [String: Any]) throws(BasalRuntimeError) {
        let addPrefix = stage["add_prefix_space"] as? Bool ?? false
        let useRegex = stage["use_regex"] as? Bool ?? false
        guard stage["type"] as? String == "ByteLevel", !addPrefix, !useRegex else {
            throw .invalidTokenizer(
                "pre_tokenizer stage 1 must be ByteLevel(add_prefix_space: false, use_regex: false)"
            )
        }
    }

    private struct RawModelFields {
        var modelType: String?
        var vocab: [String: Int32]?
        var mergesStartOffset: Int?
        var byteFallback = false
        var ignoreMerges = false

        mutating func apply(_ key: String, cursor: inout UTF8JSONCursor) throws(BasalRuntimeError) {
            switch key {
            case "type": modelType = try cursor.readString()
            case "byte_fallback": byteFallback = try cursor.readBool()
            case "ignore_merges": ignoreMerges = try cursor.readBool()
            case "vocab": vocab = try Qwen35TokenizerJSONLoader.parseVocab(&cursor)
            case "merges":
                cursor.skipWhitespace()
                mergesStartOffset = cursor.offset
                try cursor.skipValue()
            default: try cursor.skipValue()
            }
        }
    }

    private static func parseModel(
        _ cursor: inout UTF8JSONCursor
    ) throws(BasalRuntimeError) -> ParsedBPEModel {
        try cursor.expectByte(0x7B)
        var raw = RawModelFields()
        cursor.skipWhitespace()
        if cursor.peek() != 0x7D {
            repeat {
                let key = try cursor.readString()
                try cursor.expectByte(0x3A)
                try raw.apply(key, cursor: &cursor)
                cursor.skipWhitespace()
            } while cursor.consumeIf(0x2C)
        }
        try cursor.expectByte(0x7D)

        guard raw.modelType == "BPE" else {
            throw .invalidTokenizer(
                "unsupported model.type '\(raw.modelType ?? "nil")' (expected BPE)"
            )
        }
        guard !raw.byteFallback, !raw.ignoreMerges else {
            throw .invalidTokenizer("model must have byte_fallback=false and ignore_merges=false")
        }
        guard let vocab = raw.vocab, let mergesOffset = raw.mergesStartOffset else {
            throw .invalidTokenizer("tokenizer.json model missing 'vocab' or 'merges'")
        }
        let byteToTokenID = try buildByteToTokenID(vocab: vocab)
        var mergeCursor = cursor.forked(at: mergesOffset)
        return ParsedBPEModel(
            byteToTokenID: byteToTokenID,
            mergeTable: try parseMerges(&mergeCursor, vocab: vocab)
        )
    }

    private static func parseVocab(
        _ cursor: inout UTF8JSONCursor
    ) throws(BasalRuntimeError) -> [String: Int32] {
        try cursor.expectByte(0x7B)
        var vocab: [String: Int32] = [:]
        var seenIDs: Set<Int32> = []
        cursor.skipWhitespace()
        if cursor.peek() != 0x7D {
            while true {
                let piece = try cursor.readString()
                try cursor.expectByte(0x3A)
                let id = try cursor.readInt32()
                guard id >= 0 else {
                    throw .invalidTokenizer("model.vocab contains negative token ID \(id)")
                }
                guard vocab[piece] == nil else {
                    throw .invalidTokenizer("model.vocab contains duplicate token '\(piece)'")
                }
                guard seenIDs.insert(id).inserted else {
                    throw .invalidTokenizer("model.vocab contains duplicate token ID \(id)")
                }
                vocab[piece] = id
                cursor.skipWhitespace()
                if cursor.consumeIf(0x2C) { continue }
                break
            }
        }
        try cursor.expectByte(0x7D)
        return vocab
    }

    private static func parseMerges(
        _ cursor: inout UTF8JSONCursor,
        vocab: [String: Int32]
    ) throws(BasalRuntimeError) -> [UInt64: UInt64] {
        try cursor.expectByte(0x5B)  // '['
        var table: [UInt64: UInt64] = [:]
        var rank: UInt32 = 0
        cursor.skipWhitespace()
        if cursor.peek() != 0x5D {
            while true {
                let (left, right) = try readMergePair(&cursor)
                guard let leftID = vocab[left],
                    let rightID = vocab[right],
                    let mergedID = vocab[left + right]
                else {
                    throw .invalidTokenizer(
                        "merge rank \(rank) references piece absent from model.vocab"
                    )
                }
                let key = Qwen35BPETokenizer.packPair(left: leftID, right: rightID)
                guard table[key] == nil else {
                    throw .invalidTokenizer("duplicate merge pair at rank \(rank)")
                }
                table[key] = Qwen35BPETokenizer.packMergeValue(rank: rank, mergedID: mergedID)
                rank += 1
                cursor.skipWhitespace()
                if cursor.consumeIf(0x2C) { continue }
                break
            }
        }
        try cursor.expectByte(0x5D)  // ']'
        return table
    }

    private static func readMergePair(
        _ cursor: inout UTF8JSONCursor
    ) throws(BasalRuntimeError) -> (String, String) {
        cursor.skipWhitespace()
        if cursor.peek() == 0x5B {
            try cursor.expectByte(0x5B)
            let left = try cursor.readString()
            try cursor.expectByte(0x2C)
            let right = try cursor.readString()
            try cursor.expectByte(0x5D)
            return (left, right)
        }
        let joined = try cursor.readString()
        guard let sep = joined.firstIndex(of: " ") else {
            throw .invalidTokenizer("invalid string merge entry '\(joined)'")
        }
        let left = String(joined[..<sep])
        let right = String(joined[joined.index(after: sep)...])
        return (left, right)
    }

    private static func buildByteToTokenID(
        vocab: [String: Int32]
    ) throws(BasalRuntimeError) -> [Int32] {
        let unicodeMap = gpt2ByteToUnicode()
        var out = [Int32](repeating: -1, count: 256)
        for byteVal in 0..<256 {
            let symbol = unicodeMap[byteVal]
            guard let id = vocab[symbol] else {
                throw .invalidTokenizer(
                    "model.vocab missing required byte-level base token for byte \(byteVal)"
                )
            }
            out[byteVal] = id
        }
        return out
    }

    /// Standard GPT-2 / Qwen2 / Qwen3.5 `bytes_to_unicode` bijection (256 printable scalars).
    static func gpt2ByteToUnicode() -> [String] {
        let direct = Set(33...126).union(161...172).union(174...255)
        var result = [String](repeating: "", count: 256)
        var extra = 0
        for byteVal in 0..<256 {
            let scalarCode: Int
            if direct.contains(byteVal) {
                scalarCode = byteVal
            } else {
                scalarCode = 256 + extra
                extra += 1
            }
            guard let scalar = UnicodeScalar(scalarCode) else {
                preconditionFailure("invalid scalar \(scalarCode)")
            }
            result[byteVal] = String(scalar)
        }
        return result
    }
}

/// Zero-DOM UTF-8 JSON byte cursor for streaming `tokenizer.json` without Obj-C heap overhead.
private struct UTF8JSONCursor {
    let bytes: UnsafeBufferPointer<UInt8>
    var offset: Int = 0

    func forked(at newOffset: Int) -> UTF8JSONCursor {
        UTF8JSONCursor(bytes: bytes, offset: newOffset)
    }

    mutating func skipWhitespace() {
        while offset < bytes.count {
            let byte = bytes[offset]
            if byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D {
                offset += 1
            } else {
                break
            }
        }
    }

    func peek() -> UInt8? {
        offset < bytes.count ? bytes[offset] : nil
    }

    mutating func consumeIf(_ expected: UInt8) -> Bool {
        skipWhitespace()
        guard offset < bytes.count && bytes[offset] == expected else { return false }
        offset += 1
        return true
    }

    mutating func expectByte(_ expected: UInt8) throws(BasalRuntimeError) {
        skipWhitespace()
        guard offset < bytes.count && bytes[offset] == expected else {
            throw .invalidTokenizer("JSON syntax error at byte offset \(offset)")
        }
        offset += 1
    }

    mutating func consumeLiteral(_ literal: String) -> Bool {
        skipWhitespace()
        let utf8 = Array(literal.utf8)
        guard offset + utf8.count <= bytes.count else { return false }
        for idx in 0..<utf8.count where bytes[offset + idx] != utf8[idx] {
            return false
        }
        offset += utf8.count
        return true
    }

    mutating func readBool() throws(BasalRuntimeError) -> Bool {
        if consumeLiteral("true") { return true }
        if consumeLiteral("false") { return false }
        throw .invalidTokenizer("expected boolean at byte offset \(offset)")
    }

    mutating func readInt32() throws(BasalRuntimeError) -> Int32 {
        skipWhitespace()
        let start = offset
        if offset < bytes.count && bytes[offset] == 0x2D {
            offset += 1
        }
        let digitStart = offset
        while offset < bytes.count && bytes[offset] >= 0x30 && bytes[offset] <= 0x39 {
            offset += 1
        }
        guard offset > digitStart else {
            throw .invalidTokenizer("expected integer at byte offset \(start)")
        }
        let slice = UnsafeBufferPointer(rebasing: bytes[start..<offset])
        guard let str = String(bytes: slice, encoding: .utf8), let val = Int32(str) else {
            throw .invalidTokenizer("invalid Int32 at byte offset \(start)")
        }
        return val
    }

    mutating func readString() throws(BasalRuntimeError) -> String {
        try expectByte(0x22)  // '"'
        let start = offset
        var hasEscape = false
        while offset < bytes.count {
            let byte = bytes[offset]
            if byte == 0x22 {
                let end = offset
                offset += 1
                if !hasEscape {
                    let slice = UnsafeBufferPointer(rebasing: bytes[start..<end])
                    guard let text = String(bytes: slice, encoding: .utf8) else {
                        throw .invalidTokenizer("invalid UTF-8 string at byte offset \(start)")
                    }
                    return text
                }
                return try decodeEscapedString(from: start, to: end)
            }
            if byte == 0x5C {
                hasEscape = true
                offset += 2
            } else {
                offset += 1
            }
        }
        throw .invalidTokenizer("unterminated JSON string at byte offset \(start)")
    }

    private static let simpleEscapeBytes: [UInt8: UInt8] = [
        0x22: 0x22, 0x5C: 0x5C, 0x2F: 0x2F, 0x62: 0x08,
        0x66: 0x0C, 0x6E: 0x0A, 0x72: 0x0D, 0x74: 0x09,
    ]

    private func decodeEscapedString(
        from start: Int,
        to end: Int
    ) throws(BasalRuntimeError) -> String {
        var out: [UInt8] = []
        out.reserveCapacity(end - start)
        var pos = start
        while pos < end {
            let byte = bytes[pos]
            if byte != 0x5C {
                out.append(byte)
                pos += 1
                continue
            }
            pos += 1
            guard pos < end else {
                throw .invalidTokenizer("truncated JSON escape at byte offset \(pos)")
            }
            let esc = bytes[pos]
            pos += 1
            if let mapped = Self.simpleEscapeBytes[esc] {
                out.append(mapped)
            } else if esc == 0x75 {
                let (scalar, nextPos) = try readUnicodeEscape(from: pos, end: end)
                out.append(contentsOf: String(scalar).utf8)
                pos = nextPos
            } else {
                throw .invalidTokenizer("unsupported JSON escape at byte offset \(pos)")
            }
        }
        guard let decoded = String(bytes: out, encoding: .utf8) else {
            throw .invalidTokenizer("invalid UTF-8 after JSON unescape at byte offset \(start)")
        }
        return decoded
    }

    private func readUnicodeEscape(
        from pos: Int,
        end: Int
    ) throws(BasalRuntimeError) -> (UnicodeScalar, Int) {
        let first = try parseHex4(at: pos, end: end)
        var nextPos = pos + 4
        if (0xD800...0xDBFF).contains(first) {
            guard nextPos + 6 <= end,
                bytes[nextPos] == 0x5C,
                bytes[nextPos + 1] == 0x75
            else {
                throw .invalidTokenizer("unpaired UTF-16 high surrogate at byte offset \(pos)")
            }
            let second = try parseHex4(at: nextPos + 2, end: end)
            guard (0xDC00...0xDFFF).contains(second) else {
                throw .invalidTokenizer("invalid UTF-16 low surrogate at byte offset \(nextPos)")
            }
            nextPos += 6
            let codePoint = 0x10000 + ((UInt32(first) - 0xD800) << 10) + (UInt32(second) - 0xDC00)
            guard let scalar = UnicodeScalar(codePoint) else {
                throw .invalidTokenizer("invalid surrogate scalar at byte offset \(pos)")
            }
            return (scalar, nextPos)
        }
        guard let scalar = UnicodeScalar(first) else {
            throw .invalidTokenizer("invalid \\uXXXX scalar at byte offset \(pos)")
        }
        return (scalar, nextPos)
    }

    private func parseHex4(at pos: Int, end: Int) throws(BasalRuntimeError) -> UInt16 {
        guard pos + 4 <= end else {
            throw .invalidTokenizer("truncated \\uXXXX escape at byte offset \(pos)")
        }
        var value: UInt16 = 0
        for idx in 0..<4 {
            let byte = bytes[pos + idx]
            let digit: UInt16
            if byte >= 0x30 && byte <= 0x39 {
                digit = UInt16(byte - 0x30)
            } else if byte >= 0x41 && byte <= 0x46 {
                digit = UInt16(byte - 0x41 + 10)
            } else if byte >= 0x61 && byte <= 0x66 {
                digit = UInt16(byte - 0x61 + 10)
            } else {
                throw .invalidTokenizer("invalid hex digit in \\uXXXX at byte offset \(pos + idx)")
            }
            value = (value << 4) | digit
        }
        return value
    }

    private static let scalarTerminators: Set<UInt8> = [
        0x2C, 0x7D, 0x5D, 0x20, 0x09, 0x0A, 0x0D,
    ]

    mutating func skipValue() throws(BasalRuntimeError) {
        skipWhitespace()
        guard let byte = peek() else {
            throw .invalidTokenizer("unexpected EOF in JSON value")
        }
        switch byte {
        case 0x22:
            _ = try readString()
        case 0x7B:
            try skipComposite(open: 0x7B, close: 0x7D)
        case 0x5B:
            try skipComposite(open: 0x5B, close: 0x5D)
        default:
            while offset < bytes.count && !Self.scalarTerminators.contains(bytes[offset]) {
                offset += 1
            }
        }
    }

    private mutating func skipComposite(
        open: UInt8,
        close: UInt8
    ) throws(BasalRuntimeError) {
        try expectByte(open)
        var depth = 1
        while offset < bytes.count && depth > 0 {
            let byte = bytes[offset]
            if byte == 0x22 {
                _ = try readString()
            } else if byte == open {
                depth += 1
                offset += 1
            } else if byte == close {
                depth -= 1
                offset += 1
            } else {
                offset += 1
            }
        }
        guard depth == 0 else {
            throw .invalidTokenizer("unterminated JSON container")
        }
    }
}
