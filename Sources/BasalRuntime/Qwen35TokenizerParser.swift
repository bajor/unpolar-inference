import DecisionContract
import Foundation

import struct CryptoKit.SHA256

/// Streaming UTF-8 scanner for Hugging Face `tokenizer.json` avoiding `NSJSONSerialization` RAM spikes.
enum Qwen35TokenizerJSONLoader {
    static func parse(
        data: Data,
        sourceSHA256: SHA256Digest,
        sourceBytes: UInt64
    ) throws(BasalRuntimeError) -> Qwen35BPETokenizer {
        let result: Result<Qwen35BPETokenizer, BasalRuntimeError> = data.withUnsafeBytes { rawBuf in
            do throws(BasalRuntimeError) {
                let bytes = rawBuf.bindMemory(to: UInt8.self)
                var cursor = UTF8JSONCursor(bytes: bytes)
                try cursor.expectByte(0x7B)  // '{'
                var normalizer: Qwen35NormalizerKind = .none
                var addedTokens: [Qwen35AddedToken] = []
                var parsedModel: ParsedBPEModel?

                cursor.skipWhitespace()
                if cursor.peek() != 0x7D {
                    while true {
                        let key = try cursor.readString()
                        try cursor.expectByte(0x3A)  // ':'
                        switch key {
                        case "normalizer":
                            normalizer = try parseNormalizer(&cursor)
                        case "added_tokens":
                            addedTokens = try parseAddedTokens(&cursor)
                        case "model":
                            parsedModel = try parseModel(&cursor)
                        default:
                            try cursor.skipValue()
                        }
                        cursor.skipWhitespace()
                        if cursor.consumeIf(0x2C) { continue }
                        break
                    }
                }
                try cursor.expectByte(0x7D)  // '}'
                guard let model = parsedModel else {
                    return .failure(.invalidTokenizer("tokenizer.json missing 'model' object"))
                }
                let tokenizer = try Qwen35BPETokenizer(
                    sourceSHA256: sourceSHA256,
                    sourceBytes: sourceBytes,
                    normalizer: normalizer,
                    addedTokens: addedTokens,
                    byteToTokenID: model.byteToTokenID,
                    mergeTable: model.mergeTable
                )
                return .success(tokenizer)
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

    private static func parseNormalizer(
        _ cursor: inout UTF8JSONCursor
    ) throws(BasalRuntimeError) -> Qwen35NormalizerKind {
        cursor.skipWhitespace()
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
        cursor.skipWhitespace()
        if cursor.peek() != 0x5D {
            while true {
                tokens.append(try parseSingleAddedToken(&cursor))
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
    private static func parseModel(
        _ cursor: inout UTF8JSONCursor
    ) throws(BasalRuntimeError) -> ParsedBPEModel {
        try cursor.expectByte(0x7B)
        var modelType: String?
        var vocab: [String: Int32]?
        var mergesStartOffset: Int?

        cursor.skipWhitespace()
        if cursor.peek() != 0x7D {
            while true {
                let key = try cursor.readString()
                try cursor.expectByte(0x3A)
                switch key {
                case "type":
                    modelType = try cursor.readString()
                case "vocab":
                    vocab = try parseVocab(&cursor)
                case "merges":
                    cursor.skipWhitespace()
                    mergesStartOffset = cursor.offset
                    try cursor.skipValue()
                default:
                    try cursor.skipValue()
                }
                cursor.skipWhitespace()
                if cursor.consumeIf(0x2C) { continue }
                break
            }
        }
        try cursor.expectByte(0x7D)

        guard modelType == "BPE" else {
            throw .invalidTokenizer("unsupported model.type '\(modelType ?? "nil")' (expected BPE)")
        }
        guard let vocab else {
            throw .invalidTokenizer("tokenizer.json model missing 'vocab'")
        }
        guard let mergesOffset = mergesStartOffset else {
            throw .invalidTokenizer("tokenizer.json model missing 'merges'")
        }

        let byteToTokenID = try buildByteToTokenID(vocab: vocab)
        var mergeCursor = cursor.forked(at: mergesOffset)
        let mergeTable = try parseMerges(&mergeCursor, vocab: vocab)
        return ParsedBPEModel(byteToTokenID: byteToTokenID, mergeTable: mergeTable)
    }

    private static func parseVocab(
        _ cursor: inout UTF8JSONCursor
    ) throws(BasalRuntimeError) -> [String: Int32] {
        try cursor.expectByte(0x7B)
        var vocab: [String: Int32] = [:]
        cursor.skipWhitespace()
        if cursor.peek() != 0x7D {
            while true {
                let piece = try cursor.readString()
                try cursor.expectByte(0x3A)
                let id = try cursor.readInt32()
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
                if table[key] == nil {
                    table[key] = Qwen35BPETokenizer.packMergeValue(rank: rank, mergedID: mergedID)
                }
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
        var direct = Set<Int>()
        for code in 33...126 { direct.insert(code) }
        for code in 161...172 { direct.insert(code) }
        for code in 174...255 { direct.insert(code) }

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

/// Compact self-checksummed binary vocabulary table (`.utok` v1) bound to `tokenizer.json`'s SHA-256.
enum Qwen35CompactVocabCodec {
    private static let magic: [UInt8] = [0x55, 0x54, 0x4F, 0x4B]  // "UTOK"
    private static let version: UInt32 = 1
    private static let headerBytes = 60
    private static let trailerBytes = 32

    static func encode(_ tokenizer: Qwen35BPETokenizer) -> Data {
        var out = Data()
        out.reserveCapacity(headerBytes + 1024 + tokenizer.mergeTable.count * 16 + trailerBytes)
        out.append(contentsOf: magic)
        appendUInt32(version, to: &out)
        out.append(tokenizer.normalizer.rawValue)
        out.append(contentsOf: [0, 0, 0])
        appendUInt64(tokenizer.sourceBytes, to: &out)
        out.append(contentsOf: hexToBytes(tokenizer.sourceSHA256.rawValue))
        appendUInt32(UInt32(tokenizer.addedTokens.count), to: &out)
        appendUInt32(UInt32(tokenizer.mergeTable.count), to: &out)

        for id in tokenizer.byteToTokenID {
            appendInt32(id, to: &out)
        }
        for tok in tokenizer.addedTokens {
            appendInt32(tok.id, to: &out)
            var flags: UInt8 = 0
            if tok.singleWord { flags |= 1 << 0 }
            if tok.lstrip { flags |= 1 << 1 }
            if tok.rstrip { flags |= 1 << 2 }
            if tok.normalized { flags |= 1 << 3 }
            if tok.special { flags |= 1 << 4 }
            out.append(flags)
            let utf8 = Array(tok.content.utf8)
            appendUInt16(UInt16(utf8.count), to: &out)
            out.append(contentsOf: utf8)
        }

        let sortedMerges = tokenizer.mergeTable.sorted { lhs, rhs in
            UInt32(lhs.value >> 32) < UInt32(rhs.value >> 32)
        }
        for (pairKey, val) in sortedMerges {
            let left = Int32(bitPattern: UInt32(pairKey >> 32))
            let right = Int32(bitPattern: UInt32(truncatingIfNeeded: pairKey))
            let rank = UInt32(val >> 32)
            let merged = Int32(bitPattern: UInt32(truncatingIfNeeded: val))
            appendInt32(left, to: &out)
            appendInt32(right, to: &out)
            appendUInt32(rank, to: &out)
            appendInt32(merged, to: &out)
        }

        let checksum = SHA256.hash(data: out)
        out.append(contentsOf: checksum)
        return out
    }

    static func decode(
        data: Data,
        pathLabel: String,
        expectedTokenizerSHA256: SHA256Digest?,
        expectedTokenizerBytes: UInt64?
    ) throws(BasalRuntimeError) -> Qwen35BPETokenizer {
        let body = try verifyTrailerAndSliceBody(data)
        var reader = BinaryReader(data: body)
        let header = try decodeHeader(&reader)
        try verifyHeaderBinding(
            header,
            pathLabel: pathLabel,
            expectedSHA256: expectedTokenizerSHA256,
            expectedBytes: expectedTokenizerBytes
        )
        let byteToTokenID = try decodeByteTable(&reader)
        let added = try decodeAddedTokens(&reader, count: header.addedCount)
        let merges = try decodeMerges(&reader, count: header.mergeCount)
        guard reader.remaining == 0 else {
            throw .invalidTokenizer("compact vocab table has \(reader.remaining) trailing bytes")
        }
        return try Qwen35BPETokenizer(
            sourceSHA256: header.sourceSHA256,
            sourceBytes: header.sourceBytes,
            normalizer: header.normalizer,
            addedTokens: added,
            byteToTokenID: byteToTokenID,
            mergeTable: merges
        )
    }

    private struct CompactHeader {
        let normalizer: Qwen35NormalizerKind
        let sourceBytes: UInt64
        let sourceSHA256: SHA256Digest
        let addedCount: Int
        let mergeCount: Int
    }

    private static func verifyTrailerAndSliceBody(_ data: Data) throws(BasalRuntimeError) -> Data {
        guard data.count >= headerBytes + 1024 + trailerBytes else {
            throw .invalidTokenizer("compact vocab table truncated (\(data.count) bytes)")
        }
        let body = data.prefix(data.count - trailerBytes)
        let storedDigest = data.suffix(trailerBytes)
        guard storedDigest == Data(SHA256.hash(data: body)) else {
            throw .invalidTokenizer("compact vocab table checksum mismatch")
        }
        return body
    }

    private static func decodeHeader(
        _ reader: inout BinaryReader
    ) throws(BasalRuntimeError) -> CompactHeader {
        guard let readMagic = reader.readBytes(4), readMagic == magic else {
            throw .invalidTokenizer("compact vocab table invalid magic")
        }
        guard let readVer = reader.readUInt32(), readVer == version else {
            throw .invalidTokenizer("compact vocab table unsupported version")
        }
        guard let normByte = reader.readUInt8(),
            let normalizer = Qwen35NormalizerKind(rawValue: normByte),
            reader.readBytes(3) != nil,
            let sourceBytes = reader.readUInt64(),
            let shaBytes = reader.readBytes(32),
            let addedCount = reader.readUInt32(),
            let mergeCount = reader.readUInt32()
        else {
            throw .invalidTokenizer("compact vocab table malformed header")
        }
        let shaHex = shaBytes.map { byte in
            let text = String(byte, radix: 16)
            return text.count == 1 ? "0" + text : text
        }.joined()
        guard let sourceSHA = SHA256Digest(rawValue: shaHex) else {
            throw .invalidTokenizer("compact vocab table invalid source SHA-256")
        }
        return CompactHeader(
            normalizer: normalizer,
            sourceBytes: sourceBytes,
            sourceSHA256: sourceSHA,
            addedCount: Int(addedCount),
            mergeCount: Int(mergeCount)
        )
    }

    private static func verifyHeaderBinding(
        _ header: CompactHeader,
        pathLabel: String,
        expectedSHA256: SHA256Digest?,
        expectedBytes: UInt64?
    ) throws(BasalRuntimeError) {
        guard let expectedSHA256 else { return }
        let expBytes = expectedBytes ?? header.sourceBytes
        if header.sourceSHA256 != expectedSHA256 || header.sourceBytes != expBytes {
            throw .tokenizerDigestMismatch(
                path: pathLabel,
                expectedSHA256: expectedSHA256,
                expectedBytes: expBytes,
                actualSHA256: header.sourceSHA256,
                actualBytes: header.sourceBytes
            )
        }
    }

    private static func decodeByteTable(
        _ reader: inout BinaryReader
    ) throws(BasalRuntimeError) -> [Int32] {
        var byteToTokenID: [Int32] = []
        byteToTokenID.reserveCapacity(256)
        for _ in 0..<256 {
            guard let id = reader.readInt32() else {
                throw .invalidTokenizer("compact vocab table truncated byte table")
            }
            byteToTokenID.append(id)
        }
        return byteToTokenID
    }

    private static func decodeAddedTokens(
        _ reader: inout BinaryReader,
        count: Int
    ) throws(BasalRuntimeError) -> [Qwen35AddedToken] {
        var added: [Qwen35AddedToken] = []
        added.reserveCapacity(count)
        for _ in 0..<count {
            guard let id = reader.readInt32(),
                let flags = reader.readUInt8(),
                let len = reader.readUInt16(),
                let rawUTF8 = reader.readBytes(Int(len)),
                let content = String(bytes: rawUTF8, encoding: .utf8)
            else {
                throw .invalidTokenizer("compact vocab table truncated added_tokens")
            }
            added.append(
                Qwen35AddedToken(
                    id: id,
                    content: content,
                    singleWord: (flags & (1 << 0)) != 0,
                    lstrip: (flags & (1 << 1)) != 0,
                    rstrip: (flags & (1 << 2)) != 0,
                    normalized: (flags & (1 << 3)) != 0,
                    special: (flags & (1 << 4)) != 0
                )
            )
        }
        return added
    }

    private static func decodeMerges(
        _ reader: inout BinaryReader,
        count: Int
    ) throws(BasalRuntimeError) -> [UInt64: UInt64] {
        var merges: [UInt64: UInt64] = [:]
        merges.reserveCapacity(count)
        for _ in 0..<count {
            guard let left = reader.readInt32(),
                let right = reader.readInt32(),
                let rank = reader.readUInt32(),
                let merged = reader.readInt32()
            else {
                throw .invalidTokenizer("compact vocab table truncated merges")
            }
            merges[Qwen35BPETokenizer.packPair(left: left, right: right)] =
                Qwen35BPETokenizer.packMergeValue(rank: rank, mergedID: merged)
        }
        return merges
    }
}

extension Qwen35CompactVocabCodec {
    private static func appendUInt16(_ value: UInt16, to out: inout Data) {
        var littleEndianValue = value.littleEndian
        withUnsafeBytes(of: &littleEndianValue) { out.append(contentsOf: $0) }
    }

    private static func appendUInt32(_ value: UInt32, to out: inout Data) {
        var littleEndianValue = value.littleEndian
        withUnsafeBytes(of: &littleEndianValue) { out.append(contentsOf: $0) }
    }

    private static func appendInt32(_ value: Int32, to out: inout Data) {
        appendUInt32(UInt32(bitPattern: value), to: &out)
    }

    private static func appendUInt64(_ value: UInt64, to out: inout Data) {
        var littleEndianValue = value.littleEndian
        withUnsafeBytes(of: &littleEndianValue) { out.append(contentsOf: $0) }
    }

    private static func hexToBytes(_ hex: String) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(32)
        var idx = hex.startIndex
        while idx < hex.endIndex {
            let next = hex.index(idx, offsetBy: 2)
            out.append(UInt8(hex[idx..<next], radix: 16) ?? 0)
            idx = next
        }
        return out
    }

    private struct BinaryReader {
        let data: Data
        var index: Data.Index

        init(data: Data) {
            self.data = data
            self.index = data.startIndex
        }

        var remaining: Int {
            data.distance(from: index, to: data.endIndex)
        }

        mutating func readUInt8() -> UInt8? {
            guard remaining >= 1 else { return nil }
            let val = data[index]
            index = data.index(after: index)
            return val
        }

        mutating func readUInt16() -> UInt16? {
            guard let bytes = readBytes(2) else { return nil }
            return UInt16(bytes[0]) | (UInt16(bytes[1]) << 8)
        }

        mutating func readUInt32() -> UInt32? {
            guard let bytes = readBytes(4) else { return nil }
            return UInt32(bytes[0])
                | (UInt32(bytes[1]) << 8)
                | (UInt32(bytes[2]) << 16)
                | (UInt32(bytes[3]) << 24)
        }

        mutating func readInt32() -> Int32? {
            readUInt32().map { Int32(bitPattern: $0) }
        }

        mutating func readUInt64() -> UInt64? {
            guard let bytes = readBytes(8) else { return nil }
            var val: UInt64 = 0
            for shift in 0..<8 {
                val |= UInt64(bytes[shift]) << UInt64(shift * 8)
            }
            return val
        }

        mutating func readBytes(_ count: Int) -> [UInt8]? {
            guard remaining >= count else { return nil }
            let end = data.index(index, offsetBy: count)
            let slice = Array(data[index..<end])
            index = end
            return slice
        }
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
