/// Validated lowercase hexadecimal SHA-256 digest (`^[0-9a-f]{64}$`).
public struct SHA256Digest: RawRepresentable, Equatable, Hashable, Comparable, Sendable {
    public static let expectedHexLength = 64

    public let rawValue: String

    public init?(rawValue: String) {
        guard Self.isValidLowercaseHex(rawValue) else {
            return nil
        }
        self.rawValue = rawValue
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public static func fromBytes<S: Sequence>(_ bytes: S) -> SHA256Digest?
    where S.Element == UInt8 {
        let hexDigits: [Character] = Array("0123456789abcdef")
        var chars: [Character] = []
        chars.reserveCapacity(expectedHexLength)
        for byte in bytes {
            chars.append(hexDigits[Int(byte >> 4)])
            chars.append(hexDigits[Int(byte & 0x0f)])
        }
        return SHA256Digest(rawValue: String(chars))
    }

    public static func isValidLowercaseHex(_ value: String) -> Bool {
        let utf8 = value.utf8
        guard utf8.count == expectedHexLength else {
            return false
        }
        for byte in utf8 {
            let isDigit = byte >= 48 && byte <= 57
            let isLowerHex = byte >= 97 && byte <= 102
            if !isDigit && !isLowerHex {
                return false
            }
        }
        return true
    }
}

extension SHA256Digest: CustomStringConvertible {
    public var description: String {
        rawValue
    }
}

/// Pure Swift standard-library FIPS 180-4 SHA-256 implementation (`PURE-01`).
public enum PureSHA256: Sendable {
    private static let initialState: [UInt32] = [
        0x6a09_e667, 0xbb67_ae85, 0x3c6e_f372, 0xa54f_f53a,
        0x510e_527f, 0x9b05_688c, 0x1f83_d9ab, 0x5be0_cd19,
    ]

    private static let roundConstants: [UInt32] = [
        0x428a_2f98, 0x7137_4491, 0xb5c0_fbcf, 0xe9b5_dba5,
        0x3956_c25b, 0x59f1_11f1, 0x923f_82a4, 0xab1c_5ed5,
        0xd807_aa98, 0x1283_5b01, 0x2431_85be, 0x550c_7dc3,
        0x72be_5d74, 0x80de_b1fe, 0x9bdc_06a7, 0xc19b_f174,
        0xe49b_69c1, 0xefbe_4786, 0x0fc1_9dc6, 0x240c_a1cc,
        0x2de9_2c6f, 0x4a74_84aa, 0x5cb0_a9dc, 0x76f9_88da,
        0x983e_5152, 0xa831_c66d, 0xb003_27c8, 0xbf59_7fc7,
        0xc6e0_0bf3, 0xd5a7_9147, 0x06ca_6351, 0x1429_2967,
        0x27b7_0a85, 0x2e1b_2138, 0x4d2c_6dfc, 0x5338_0d13,
        0x650a_7354, 0x766a_0abb, 0x81c2_c92e, 0x9272_2c85,
        0xa2bf_e8a1, 0xa81a_664b, 0xc24b_8b70, 0xc76c_51a3,
        0xd192_e819, 0xd699_0624, 0xf40e_3585, 0x106a_a070,
        0x19a4_c116, 0x1e37_6c08, 0x2748_774c, 0x34b0_bcb5,
        0x391c_0cb3, 0x4ed8_aa4a, 0x5b9c_ca4f, 0x682e_6ff3,
        0x748f_82ee, 0x78a5_636f, 0x84c8_7814, 0x8cc7_0208,
        0x90be_fffa, 0xa450_6ceb, 0xbef9_a3f7, 0xc671_78f2,
    ]

    public static func hashUTF8(_ text: String) -> SHA256Digest {
        hash(Array(text.utf8))
    }

    public static func hash(_ message: [UInt8]) -> SHA256Digest {
        let padded = padMessage(message)
        var state = initialState
        var offset = 0
        while offset < padded.count {
            compressBlock(padded, offset: offset, state: &state)
            offset += 64
        }
        return encodeHex(state)
    }

    private static func padMessage(_ message: [UInt8]) -> [UInt8] {
        let bitLength = UInt64(message.count) * 8
        var padded = message
        padded.append(0x80)
        while (padded.count % 64) != 56 {
            padded.append(0x00)
        }
        for shift in stride(from: 56, through: 0, by: -8) {
            padded.append(UInt8((bitLength >> shift) & 0xff))
        }
        return padded
    }

    private static func buildSchedule(_ bytes: [UInt8], offset: Int) -> [UInt32] {
        var words = [UInt32](repeating: 0, count: 64)
        for index in 0..<16 {
            let base = offset + (index * 4)
            words[index] =
                (UInt32(bytes[base]) << 24)
                | (UInt32(bytes[base + 1]) << 16)
                | (UInt32(bytes[base + 2]) << 8)
                | UInt32(bytes[base + 3])
        }
        for index in 16..<64 {
            let word15 = words[index - 15]
            let sigma0 = rotateRight(word15, by: 7) ^ rotateRight(word15, by: 18) ^ (word15 >> 3)
            let word2 = words[index - 2]
            let sigma1 = rotateRight(word2, by: 17) ^ rotateRight(word2, by: 19) ^ (word2 >> 10)
            words[index] = words[index - 16] &+ sigma0 &+ words[index - 7] &+ sigma1
        }
        return words
    }

    private static func compressBlock(_ bytes: [UInt8], offset: Int, state: inout [UInt32]) {
        let words = buildSchedule(bytes, offset: offset)
        var regA = state[0]
        var regB = state[1]
        var regC = state[2]
        var regD = state[3]
        var regE = state[4]
        var regF = state[5]
        var regG = state[6]
        var regH = state[7]

        for round in 0..<64 {
            let sum1 =
                rotateRight(regE, by: 6) ^ rotateRight(regE, by: 11) ^ rotateRight(regE, by: 25)
            let choice = (regE & regF) ^ (~regE & regG)
            let temp1 = regH &+ sum1 &+ choice &+ roundConstants[round] &+ words[round]
            let sum0 =
                rotateRight(regA, by: 2) ^ rotateRight(regA, by: 13) ^ rotateRight(regA, by: 22)
            let majority = (regA & regB) ^ (regA & regC) ^ (regB & regC)
            let temp2 = sum0 &+ majority

            regH = regG
            regG = regF
            regF = regE
            regE = regD &+ temp1
            regD = regC
            regC = regB
            regB = regA
            regA = temp1 &+ temp2
        }

        let deltas = [regA, regB, regC, regD, regE, regF, regG, regH]
        for index in 0..<8 {
            state[index] = state[index] &+ deltas[index]
        }
    }

    private static func rotateRight(_ value: UInt32, by bits: UInt32) -> UInt32 {
        (value >> bits) | (value << (32 - bits))
    }

    private static func encodeHex(_ state: [UInt32]) -> SHA256Digest {
        let hexDigits: [Character] = Array("0123456789abcdef")
        var chars: [Character] = []
        chars.reserveCapacity(64)
        for word in state {
            for shift in stride(from: 28, through: 0, by: -4) {
                let nibble = Int((word >> shift) & 0x0f)
                chars.append(hexDigits[nibble])
            }
        }
        let hex = String(chars)
        guard let digest = SHA256Digest(rawValue: hex) else {
            preconditionFailure("PureSHA256 produced non-hex output")
        }
        return digest
    }
}

/// RFC 8785 (JCS) canonical JSON representation for deterministic contract digests (`PURE-01`).
public enum CanonicalJSONValue: Equatable, Hashable, Sendable {
    case null
    case bool(Bool)
    case int(Int64)
    case uint(UInt64)
    case string(String)
    case array([CanonicalJSONValue])
    case object([String: CanonicalJSONValue])

    public func canonicalString() -> String {
        switch self {
        case .null:
            return "null"
        case .bool(let flag):
            return flag ? "true" : "false"
        case .int(let number):
            return String(number)
        case .uint(let number):
            return String(number)
        case .string(let text):
            return Self.escapeJSONString(text)
        case .array(let elements):
            return "[" + elements.map { $0.canonicalString() }.joined(separator: ",") + "]"
        case .object(let entries):
            let sorted = entries.sorted { lhs, rhs in
                Self.compareUTF16CodeUnits(lhs.key, rhs.key)
            }
            let pairs = sorted.map { key, value in
                Self.escapeJSONString(key) + ":" + value.canonicalString()
            }
            return "{" + pairs.joined(separator: ",") + "}"
        }
    }

    public func canonicalSHA256() -> SHA256Digest {
        PureSHA256.hashUTF8(canonicalString())
    }

    /// RFC 8785 section 3.2.3 orders object property names by UTF-16 code units.
    private static func compareUTF16CodeUnits(_ lhs: String, _ rhs: String) -> Bool {
        var leftIter = lhs.utf16.makeIterator()
        var rightIter = rhs.utf16.makeIterator()
        while true {
            switch (leftIter.next(), rightIter.next()) {
            case (nil, nil):
                return false
            case (nil, .some):
                return true
            case (.some, nil):
                return false
            case (.some(let lUnit), .some(let rUnit)) where lUnit != rUnit:
                return lUnit < rUnit
            default:
                continue
            }
        }
    }

    private static func escapeJSONString(_ text: String) -> String {
        var out = "\""
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x08:
                out += "\\b"
            case 0x09:
                out += "\\t"
            case 0x0a:
                out += "\\n"
            case 0x0c:
                out += "\\f"
            case 0x0d:
                out += "\\r"
            case 0x22:
                out += "\\\""
            case 0x5c:
                out += "\\\\"
            case 0x00..<0x20:
                out += formatLowControlEscape(scalar.value)
            default:
                out.unicodeScalars.append(scalar)
            }
        }
        out += "\""
        return out
    }

    private static func formatLowControlEscape(_ value: UInt32) -> String {
        let digits: [Character] = Array("0123456789abcdef")
        let high = digits[Int((value >> 4) & 0x0f)]
        let low = digits[Int(value & 0x0f)]
        return "\\u00\(high)\(low)"
    }
}
