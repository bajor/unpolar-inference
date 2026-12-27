import Foundation

/// Error thrown while parsing or validating JSON payloads for format-2 requests.
public enum OrderedJSONError: Error, Equatable, Sendable, CustomStringConvertible {
    case invalidUTF8
    case syntaxError(String)
    case maxDepthExceeded(Int)
    case loneSurrogate
    case nonFiniteNumber

    public var description: String {
        switch self {
        case .invalidUTF8:
            return "invalid UTF-8 input"
        case .syntaxError(let detail):
            return "invalid JSON: \(detail)"
        case .maxDepthExceeded(let limit):
            return "JSON nesting exceeds maximum depth \(limit)"
        case .loneSurrogate:
            return "lone UTF-16 surrogate is not valid Unicode text"
        case .nonFiniteNumber:
            return "non-finite JSON number"
        }
    }
}

/// Order-preserving JSON value so option order and Python `json.dumps` text rendering match basal.
public enum OrderedJSONValue: Equatable, Hashable, Sendable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([OrderedJSONValue])
    case object([(String, OrderedJSONValue)])

    public static func == (lhs: OrderedJSONValue, rhs: OrderedJSONValue) -> Bool {
        switch (lhs, rhs) {
        case (.null, .null):
            return true
        case (.bool(let left), .bool(let right)):
            return left == right
        case (.int(let left), .int(let right)):
            return left == right
        case (.double(let left), .double(let right)):
            return left == right
        case (.string(let left), .string(let right)):
            return left == right
        case (.array(let left), .array(let right)):
            return left == right
        case (.object(let left), .object(let right)):
            guard left.count == right.count else { return false }
            return zip(left, right).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 }
        default:
            return false
        }
    }

    public func hash(into hasher: inout Hasher) {
        switch self {
        case .null:
            hasher.combine(0)
        case .bool(let val):
            hasher.combine(1)
            hasher.combine(val)
        case .int(let val):
            hasher.combine(2)
            hasher.combine(val)
        case .double(let val):
            hasher.combine(3)
            hasher.combine(val)
        case .string(let val):
            hasher.combine(4)
            hasher.combine(val)
        case .array(let val):
            hasher.combine(5)
            hasher.combine(val)
        case .object(let pairs):
            hasher.combine(6)
            for (key, val) in pairs {
                hasher.combine(key)
                hasher.combine(val)
            }
        }
    }

    public var stringValue: String? {
        if case .string(let text) = self { return text }
        return nil
    }

    public var intValue: Int? {
        if case .int(let val) = self { return Int(exactly: val) }
        return nil
    }

    public var doubleValue: Double? {
        switch self {
        case .int(let val):
            return Double(val)
        case .double(let val):
            return val
        default:
            return nil
        }
    }

    public var objectEntries: [(String, OrderedJSONValue)]? {
        if case .object(let entries) = self { return entries }
        return nil
    }

    public var arrayElements: [OrderedJSONValue]? {
        if case .array(let elements) = self { return elements }
        return nil
    }

    public func field(_ key: String) -> OrderedJSONValue? {
        guard case .object(let entries) = self else { return nil }
        return entries.last(where: { $0.0 == key })?.1
    }

    /// Formats a value as basal's `text_of(x)` (`FORMAT2.md` §3.2): strings as-is, other JSON values
    /// as Python `json.dumps(x, ensure_ascii=False)` with `", "` and `": "` separators.
    public func pythonTextValue() -> String {
        if case .string(let text) = self {
            return text
        }
        return serialize(itemSep: ", ", keySep: ": ", escapeNonASCII: false)
    }

    /// Serializes to compact RFC 8259 JSON preserving object key order.
    public func jsonString() -> String {
        serialize(itemSep: ",", keySep: ":", escapeNonASCII: false)
    }

    private func serialize(itemSep: String, keySep: String, escapeNonASCII: Bool) -> String {
        switch self {
        case .null:
            return "null"
        case .bool(let flag):
            return flag ? "true" : "false"
        case .int(let num):
            return String(num)
        case .double(let num):
            return Self.formatDouble(num)
        case .string(let text):
            return Self.escapeJSONString(text, escapeNonASCII: escapeNonASCII)
        case .array(let items):
            let body = items.map {
                $0.serialize(itemSep: itemSep, keySep: keySep, escapeNonASCII: escapeNonASCII)
            }.joined(separator: itemSep)
            return "[\(body)]"
        case .object(let entries):
            let body = entries.map { key, val in
                let keyStr = Self.escapeJSONString(key, escapeNonASCII: escapeNonASCII)
                let valStr = val.serialize(
                    itemSep: itemSep,
                    keySep: keySep,
                    escapeNonASCII: escapeNonASCII
                )
                return "\(keyStr)\(keySep)\(valStr)"
            }.joined(separator: itemSep)
            return "{\(body)}"
        }
    }

    private static func formatDouble(_ value: Double) -> String {
        if value == 0 {
            return value.sign == .minus ? "-0.0" : "0.0"
        }
        let formatted = String(value)
        if !formatted.contains(".") && !formatted.contains("e") && !formatted.contains("E") {
            return formatted + ".0"
        }
        return formatted
    }

    private static let escapeMap: [UInt32: String] = [
        0x22: "\\\"", 0x5C: "\\\\", 0x08: "\\b", 0x0C: "\\f",
        0x0A: "\\n", 0x0D: "\\r", 0x09: "\\t",
    ]

    private static func escapeJSONString(_ text: String, escapeNonASCII: Bool) -> String {
        var out = "\""
        for scalar in text.unicodeScalars {
            if let mapped = escapeMap[scalar.value] {
                out.append(mapped)
            } else if scalar.value < 0x20 || (escapeNonASCII && scalar.value > 0x7F) {
                out.append(String(format: "\\u%04x", scalar.value))
            } else {
                out.unicodeScalars.append(scalar)
            }
        }
        out.append("\"")
        return out
    }

    /// Parses UTF-8 JSON bytes into an `OrderedJSONValue` while preserving object key order.
    public static func parse(
        _ data: Data,
        maxDepth: Int = 256
    ) throws(OrderedJSONError) -> OrderedJSONValue {
        guard let text = String(data: data, encoding: .utf8) else {
            throw .invalidUTF8
        }
        return try parse(text, maxDepth: maxDepth)
    }

    public static func parse(
        _ text: String,
        maxDepth: Int = 256
    ) throws(OrderedJSONError) -> OrderedJSONValue {
        var parser = OrderedJSONParser(bytes: Array(text.utf8), maxDepth: maxDepth)
        let value = try parser.parseValue(depth: 0)
        parser.skipWhitespace()
        guard parser.index == parser.bytes.count else {
            throw .syntaxError("unexpected trailing data at byte \(parser.index)")
        }
        return value
    }
}

private struct OrderedJSONParser {
    let bytes: [UInt8]
    let maxDepth: Int
    var index = 0

    mutating func parseValue(depth: Int) throws(OrderedJSONError) -> OrderedJSONValue {
        skipWhitespace()
        guard index < bytes.count else {
            throw .syntaxError("unexpected end of input")
        }
        switch bytes[index] {
        case UInt8(ascii: "{"):
            return try parseObject(depth: depth + 1)
        case UInt8(ascii: "["):
            return try parseArray(depth: depth + 1)
        case UInt8(ascii: "\""):
            return .string(try parseString())
        case UInt8(ascii: "t"):
            try expectLiteral("true")
            return .bool(true)
        case UInt8(ascii: "f"):
            try expectLiteral("false")
            return .bool(false)
        case UInt8(ascii: "n"):
            try expectLiteral("null")
            return .null
        case UInt8(ascii: "-"), UInt8(ascii: "0")...UInt8(ascii: "9"):
            return try parseNumber()
        default:
            throw .syntaxError("unexpected byte \(bytes[index]) at offset \(index)")
        }
    }

    mutating func skipWhitespace() {
        while index < bytes.count {
            let byte = bytes[index]
            if byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D {
                index += 1
            } else {
                return
            }
        }
    }

    private mutating func parseObject(depth: Int) throws(OrderedJSONError) -> OrderedJSONValue {
        guard depth <= maxDepth else { throw .maxDepthExceeded(maxDepth) }
        index += 1
        skipWhitespace()
        var entries: [(String, OrderedJSONValue)] = []
        if index < bytes.count && bytes[index] == UInt8(ascii: "}") {
            index += 1
            return .object(entries)
        }
        while true {
            skipWhitespace()
            guard index < bytes.count && bytes[index] == UInt8(ascii: "\"") else {
                throw .syntaxError("expected string key at offset \(index)")
            }
            let key = try parseString()
            skipWhitespace()
            guard index < bytes.count && bytes[index] == UInt8(ascii: ":") else {
                throw .syntaxError("expected ':' at offset \(index)")
            }
            index += 1
            let value = try parseValue(depth: depth)
            if let existing = entries.firstIndex(where: { $0.0 == key }) {
                entries[existing] = (key, value)
            } else {
                entries.append((key, value))
            }
            skipWhitespace()
            guard index < bytes.count else { throw .syntaxError("unterminated object") }
            if bytes[index] == UInt8(ascii: "}") {
                index += 1
                return .object(entries)
            }
            guard bytes[index] == UInt8(ascii: ",") else {
                throw .syntaxError("expected ',' or '}' at offset \(index)")
            }
            index += 1
        }
    }

    private mutating func parseArray(depth: Int) throws(OrderedJSONError) -> OrderedJSONValue {
        guard depth <= maxDepth else { throw .maxDepthExceeded(maxDepth) }
        index += 1
        skipWhitespace()
        var items: [OrderedJSONValue] = []
        if index < bytes.count && bytes[index] == UInt8(ascii: "]") {
            index += 1
            return .array(items)
        }
        while true {
            items.append(try parseValue(depth: depth))
            skipWhitespace()
            guard index < bytes.count else { throw .syntaxError("unterminated array") }
            if bytes[index] == UInt8(ascii: "]") {
                index += 1
                return .array(items)
            }
            guard bytes[index] == UInt8(ascii: ",") else {
                throw .syntaxError("expected ',' or ']' at offset \(index)")
            }
            index += 1
        }
    }

    private mutating func parseString() throws(OrderedJSONError) -> String {
        index += 1
        var rawBytes: [UInt8] = []
        while index < bytes.count {
            let byte = bytes[index]
            if byte == UInt8(ascii: "\"") {
                index += 1
                guard let decoded = String(bytes: rawBytes, encoding: .utf8) else {
                    throw .invalidUTF8
                }
                return decoded
            }
            if byte < 0x20 { throw .syntaxError("unescaped control character in string") }
            if byte == UInt8(ascii: "\\") {
                index += 1
                try appendEscapedSequence(into: &rawBytes)
            } else {
                rawBytes.append(byte)
                index += 1
            }
        }
        throw .syntaxError("unterminated string")
    }

    private static let simpleEscapes: [UInt8: UInt8] = [
        UInt8(ascii: "\""): UInt8(ascii: "\""),
        UInt8(ascii: "\\"): UInt8(ascii: "\\"),
        UInt8(ascii: "/"): UInt8(ascii: "/"),
        UInt8(ascii: "b"): 0x08,
        UInt8(ascii: "f"): 0x0C,
        UInt8(ascii: "n"): 0x0A,
        UInt8(ascii: "r"): 0x0D,
        UInt8(ascii: "t"): 0x09,
    ]

    private mutating func appendEscapedSequence(
        into output: inout [UInt8]
    ) throws(OrderedJSONError) {
        guard index < bytes.count else { throw .syntaxError("unterminated escape sequence") }
        let esc = bytes[index]
        index += 1
        if let mapped = Self.simpleEscapes[esc] {
            output.append(mapped)
        } else if esc == UInt8(ascii: "u") {
            let unit = try parseHex4()
            let scalar = try resolveUnicodeScalar(firstUnit: unit)
            output.append(contentsOf: String(scalar).utf8)
        } else {
            throw .syntaxError("invalid escape byte \(esc)")
        }
    }

    private mutating func resolveUnicodeScalar(
        firstUnit: UInt32
    ) throws(OrderedJSONError) -> UnicodeScalar {
        if (0xD800...0xDBFF).contains(firstUnit) {
            guard index + 1 < bytes.count,
                bytes[index] == UInt8(ascii: "\\"),
                bytes[index + 1] == UInt8(ascii: "u")
            else {
                throw .loneSurrogate
            }
            index += 2
            let low = try parseHex4()
            guard (0xDC00...0xDFFF).contains(low) else { throw .loneSurrogate }
            let codePoint = 0x10000 + ((firstUnit - 0xD800) << 10) + (low - 0xDC00)
            guard let scalar = UnicodeScalar(codePoint) else { throw .loneSurrogate }
            return scalar
        }
        guard !(0xDC00...0xDFFF).contains(firstUnit),
            let scalar = UnicodeScalar(firstUnit)
        else {
            throw .loneSurrogate
        }
        return scalar
    }
}

extension OrderedJSONParser {
    private mutating func parseHex4() throws(OrderedJSONError) -> UInt32 {
        guard index + 4 <= bytes.count else { throw .syntaxError("short \\u escape") }
        var value: UInt32 = 0
        for _ in 0..<4 {
            let byte = bytes[index]
            index += 1
            let digit: UInt32
            switch byte {
            case UInt8(ascii: "0")...UInt8(ascii: "9"):
                digit = UInt32(byte - UInt8(ascii: "0"))
            case UInt8(ascii: "a")...UInt8(ascii: "f"):
                digit = UInt32(byte - UInt8(ascii: "a")) + 10
            case UInt8(ascii: "A")...UInt8(ascii: "F"):
                digit = UInt32(byte - UInt8(ascii: "A")) + 10
            default:
                throw .syntaxError("invalid hex digit in \\u escape")
            }
            value = (value << 4) | digit
        }
        return value
    }

    private mutating func parseNumber() throws(OrderedJSONError) -> OrderedJSONValue {
        let start = index
        if bytes[index] == UInt8(ascii: "-") { index += 1 }
        try consumeIntegerPart(start: start)
        let hasFraction = try consumeFractionPart()
        let hasExponent = try consumeExponentPart()
        guard let slice = String(bytes: bytes[start..<index], encoding: .utf8) else {
            throw .invalidUTF8
        }
        if !hasFraction && !hasExponent, let intVal = Int64(slice) {
            return .int(intVal)
        }
        guard let dblVal = Double(slice), dblVal.isFinite else {
            throw .nonFiniteNumber
        }
        return .double(dblVal)
    }

    private mutating func consumeIntegerPart(start: Int) throws(OrderedJSONError) {
        guard index < bytes.count else { throw .syntaxError("invalid number") }
        if bytes[index] == UInt8(ascii: "0") {
            index += 1
        } else if (UInt8(ascii: "1")...UInt8(ascii: "9")).contains(bytes[index]) {
            while index < bytes.count && isDigit(bytes[index]) { index += 1 }
        } else {
            throw .syntaxError("invalid number at offset \(start)")
        }
    }

    private mutating func consumeFractionPart() throws(OrderedJSONError) -> Bool {
        guard index < bytes.count && bytes[index] == UInt8(ascii: ".") else { return false }
        index += 1
        let fracStart = index
        while index < bytes.count && isDigit(bytes[index]) { index += 1 }
        guard index > fracStart else { throw .syntaxError("missing fraction digits") }
        return true
    }

    private mutating func consumeExponentPart() throws(OrderedJSONError) -> Bool {
        let isExp =
            index < bytes.count
            && (bytes[index] == UInt8(ascii: "e") || bytes[index] == UInt8(ascii: "E"))
        guard isExp else { return false }
        index += 1
        let isSign =
            index < bytes.count
            && (bytes[index] == UInt8(ascii: "+") || bytes[index] == UInt8(ascii: "-"))
        if isSign { index += 1 }
        let expStart = index
        while index < bytes.count && isDigit(bytes[index]) { index += 1 }
        guard index > expStart else { throw .syntaxError("missing exponent digits") }
        return true
    }

    private func isDigit(_ byte: UInt8) -> Bool {
        byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9")
    }

    private mutating func expectLiteral(_ literal: String) throws(OrderedJSONError) {
        let utf8 = Array(literal.utf8)
        guard index + utf8.count <= bytes.count else {
            throw .syntaxError("expected '\(literal)'")
        }
        for offset in 0..<utf8.count where bytes[index + offset] != utf8[offset] {
            throw .syntaxError("expected '\(literal)'")
        }
        index += utf8.count
    }
}
