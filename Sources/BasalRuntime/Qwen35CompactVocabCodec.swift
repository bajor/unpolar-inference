import DecisionContract
import Foundation

import struct CryptoKit.SHA256

/// Compact self-checksummed binary vocabulary table (`.utok` v1) bound to `tokenizer.json`'s SHA-256.
enum Qwen35CompactVocabCodec {
    private static let magic: [UInt8] = [0x55, 0x54, 0x4F, 0x4B]  // "UTOK"
    private static let version: UInt32 = 1
    private static let headerBytes = 60
    private static let trailerBytes = 32
    private static let maxAddedTokens = 65_536
    private static let maxMerges = 1_048_576

    static func encode(_ tokenizer: Qwen35BPETokenizer) throws(BasalRuntimeError) -> Data {
        var out = Data()
        out.reserveCapacity(headerBytes + 1024 + tokenizer.mergeTable.count * 16 + trailerBytes)
        out.append(contentsOf: magic)
        appendInteger(version, to: &out)
        out.append(tokenizer.normalizer.rawValue)
        out.append(contentsOf: [0, 0, 0])
        appendInteger(tokenizer.sourceBytes, to: &out)
        out.append(contentsOf: hexToBytes(tokenizer.sourceSHA256.rawValue))
        appendInteger(UInt32(tokenizer.addedTokens.count), to: &out)
        appendInteger(UInt32(tokenizer.mergeTable.count), to: &out)

        for id in tokenizer.byteToTokenID {
            appendInteger(id, to: &out)
        }
        for tok in tokenizer.addedTokens {
            appendInteger(tok.id, to: &out)
            var flags: UInt8 = 0
            if tok.singleWord { flags |= 1 << 0 }
            if tok.lstrip { flags |= 1 << 1 }
            if tok.rstrip { flags |= 1 << 2 }
            if tok.normalized { flags |= 1 << 3 }
            if tok.special { flags |= 1 << 4 }
            out.append(flags)
            let utf8 = Array(tok.content.utf8)
            guard let byteCount = UInt16(exactly: utf8.count) else {
                throw .invalidTokenizer(
                    "added token '\(tok.content)' exceeds 65535-byte compact table limit"
                )
            }
            appendInteger(byteCount, to: &out)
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
            appendInteger(left, to: &out)
            appendInteger(right, to: &out)
            appendInteger(rank, to: &out)
            appendInteger(merged, to: &out)
        }

        let checksum = SHA256.hash(data: out)
        out.append(contentsOf: checksum)
        return out
    }

    static func decode(
        data: Data,
        pathLabel: String,
        expectedSourceTokenizer: TokenizerDigestBinding
    ) throws(BasalRuntimeError) -> Qwen35BPETokenizer {
        let body = try verifyTrailerAndSliceBody(data)
        var reader = BinaryReader(data: body)
        let header = try decodeHeader(&reader)
        try Qwen35BPETokenizer.verifyExpectedBinding(
            pathLabel: pathLabel,
            actualSHA256: header.sourceSHA256,
            actualBytes: header.sourceBytes,
            expectedSHA256: expectedSourceTokenizer.sha256,
            expectedBytes: expectedSourceTokenizer.bytes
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
        guard let sourceSHA = Qwen35BPETokenizer.formatSHA256Hex(shaBytes) else {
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

    private static func decodeByteTable(
        _ reader: inout BinaryReader
    ) throws(BasalRuntimeError) -> [Int32] {
        var byteToTokenID: [Int32] = []
        byteToTokenID.reserveCapacity(256)
        for _ in 0..<256 {
            guard let id = reader.readInt32(), id >= 0 else {
                throw .invalidTokenizer("compact vocab table invalid or truncated byte table")
            }
            byteToTokenID.append(id)
        }
        return byteToTokenID
    }

    private static func decodeAddedTokens(
        _ reader: inout BinaryReader,
        count: Int
    ) throws(BasalRuntimeError) -> [Qwen35AddedToken] {
        guard count >= 0, count <= maxAddedTokens, count <= reader.remaining / 7 else {
            throw .invalidTokenizer("compact vocab table added_tokens count \(count) out of bounds")
        }
        var added: [Qwen35AddedToken] = []
        added.reserveCapacity(count)
        var seenIDs: Set<Int32> = []
        var seenContents: Set<String> = []
        for _ in 0..<count {
            guard let id = reader.readInt32(), id >= 0,
                let flags = reader.readUInt8(),
                let len = reader.readUInt16(),
                let rawUTF8 = reader.readBytes(Int(len)),
                let content = String(bytes: rawUTF8, encoding: .utf8)
            else {
                throw .invalidTokenizer("compact vocab table invalid or truncated added_tokens")
            }
            guard seenIDs.insert(id).inserted, seenContents.insert(content).inserted else {
                throw .invalidTokenizer("compact vocab table contains duplicate added_tokens entry")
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
        guard count >= 0, count <= maxMerges, count <= reader.remaining / 16 else {
            throw .invalidTokenizer("compact vocab table merge count \(count) out of bounds")
        }
        var merges: [UInt64: UInt64] = [:]
        merges.reserveCapacity(count)
        for _ in 0..<count {
            guard let left = reader.readInt32(),
                let right = reader.readInt32(),
                let rank = reader.readUInt32(),
                let merged = reader.readInt32(),
                left >= 0, right >= 0, merged >= 0
            else {
                throw .invalidTokenizer("compact vocab table invalid or truncated merges")
            }
            let pairKey = Qwen35BPETokenizer.packPair(left: left, right: right)
            if merges[pairKey] != nil {
                throw .invalidTokenizer("compact vocab table contains duplicate merge pair")
            }
            merges[pairKey] = Qwen35BPETokenizer.packMergeValue(rank: rank, mergedID: merged)
        }
        return merges
    }
}

extension Qwen35CompactVocabCodec {
    private static func appendInteger<T: FixedWidthInteger>(_ value: T, to out: inout Data) {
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
