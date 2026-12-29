import DecisionContract

/// Pure RFC 8259 JSONL parser validating `#/$defs/goldenRecord` (`071b-bdd` B5, `PURE-01`).
public enum GoldenDatasetParser: Sendable {
    public enum ParseError: Error, Equatable, Hashable, Sendable, CustomStringConvertible {
        case emptyDataset
        case syntaxError(line: Int, detail: String)
        case unknownField(line: Int, field: String)
        case missingField(line: Int, field: String)
        case invalidFieldType(line: Int, field: String, expected: String)
        case invalidEnumValue(line: Int, field: String, value: String)
        case duplicateRecordID(line: Int, id: String)
        case validationError(line: Int, error: GoldenRecordValidationError)

        public var description: String {
            switch self {
            case .emptyDataset:
                return "GoldenDatasetParser: JSONL input contains zero records"
            case .syntaxError(let line, let detail):
                return "GoldenDatasetParser: line \(line): JSON syntax error (\(detail))"
            case .unknownField(let line, let field):
                return "GoldenDatasetParser: line \(line): unknown field '\(field)'"
            case .missingField(let line, let field):
                return "GoldenDatasetParser: line \(line): missing required field '\(field)'"
            case .invalidFieldType(let line, let field, let expected):
                return "GoldenDatasetParser: line \(line): field '\(field)' must be \(expected)"
            case .invalidEnumValue(let line, let field, let value):
                return "GoldenDatasetParser: line \(line): invalid '\(field)' value '\(value)'"
            case .duplicateRecordID(let line, let id):
                return "GoldenDatasetParser: line \(line): duplicate record id '\(id)'"
            case .validationError(let line, let error):
                return "GoldenDatasetParser: line \(line): \(error.description)"
            }
        }
    }

    private static let allowedFields: Set<String> = [
        "id", "language", "site_id", "state_text", "question",
        "answers", "hiding_answer_indices", "reference_label", "tags",
    ]

    /// Parses UTF-8 JSONL text and enforces `#/$defs/goldenRecord` (`additionalProperties: false`).
    public static func parseJSONL(_ text: String) throws(ParseError) -> [GoldenRecord] {
        var records: [GoldenRecord] = []
        var seenIDs: Set<String> = []
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        for (idx, rawLine) in lines.enumerated() {
            let lineNo = idx + 1
            let trimmed = stripASCIIWhitespace(String(rawLine))
            if trimmed.isEmpty { continue }
            var scanner = PureJSONScanner(trimmed, line: lineNo)
            let obj = try scanner.parseRootObject()
            let record = try decodeRecord(obj, line: lineNo)
            guard seenIDs.insert(record.id).inserted else {
                throw .duplicateRecordID(line: lineNo, id: record.id)
            }
            records.append(record)
        }
        guard !records.isEmpty else { throw .emptyDataset }
        return records
    }

    /// Computes the canonical SHA-256 of raw UTF-8 JSONL text using `PureSHA256`.
    public static func datasetSHA256(_ text: String) -> SHA256Digest {
        PureSHA256.hashUTF8(text)
    }
}

extension GoldenDatasetParser {
    private enum JSONVal {
        case string(String)
        case int(Int)
        case bool(Bool)
        case array([JSONVal])
    }

    private static func decodeRecord(
        _ fields: [String: JSONVal],
        line: Int
    ) throws(ParseError) -> GoldenRecord {
        for key in fields.keys where !allowedFields.contains(key) {
            throw .unknownField(line: line, field: key)
        }
        let id = try requireString(fields, key: "id", line: line)
        let langRaw = try requireString(fields, key: "language", line: line)
        guard let language = GoldenRecordLanguage(rawValue: langRaw) else {
            throw .invalidEnumValue(line: line, field: "language", value: langRaw)
        }
        let siteRaw = try requireString(fields, key: "site_id", line: line)
        guard let siteID = GoldenRecordSiteID(rawValue: siteRaw) else {
            throw .invalidEnumValue(line: line, field: "site_id", value: siteRaw)
        }
        let stateText = try requireString(fields, key: "state_text", line: line)
        let question = try requireString(fields, key: "question", line: line)
        let answers = try requireStringArray(fields, key: "answers", line: line)
        let hiding = try requireIntArray(fields, key: "hiding_answer_indices", line: line)
        let referenceLabel = try optionalBool(fields, key: "reference_label", line: line)
        let tags = try optionalStringArray(fields, key: "tags", line: line)

        do {
            return try GoldenRecord(
                id: id,
                language: language,
                siteID: siteID,
                stateText: stateText,
                question: question,
                answers: answers,
                hidingAnswerIndices: hiding,
                referenceLabel: referenceLabel,
                tags: tags
            )
        } catch {
            throw .validationError(line: line, error: error)
        }
    }

    private static func requireString(
        _ fields: [String: JSONVal],
        key: String,
        line: Int
    ) throws(ParseError) -> String {
        guard let value = fields[key] else { throw .missingField(line: line, field: key) }
        guard case .string(let text) = value else {
            throw .invalidFieldType(line: line, field: key, expected: "string")
        }
        return text
    }

    private static func requireStringArray(
        _ fields: [String: JSONVal],
        key: String,
        line: Int
    ) throws(ParseError) -> [String] {
        guard let value = fields[key] else { throw .missingField(line: line, field: key) }
        return try extractStringArray(value, key: key, line: line)
    }

    private static func optionalStringArray(
        _ fields: [String: JSONVal],
        key: String,
        line: Int
    ) throws(ParseError) -> [String]? {
        guard let value = fields[key] else { return nil }
        return try extractStringArray(value, key: key, line: line)
    }

    private static func extractStringArray(
        _ value: JSONVal,
        key: String,
        line: Int
    ) throws(ParseError) -> [String] {
        guard case .array(let items) = value else {
            throw .invalidFieldType(line: line, field: key, expected: "array of strings")
        }
        var out: [String] = []
        out.reserveCapacity(items.count)
        for item in items {
            guard case .string(let text) = item else {
                throw .invalidFieldType(line: line, field: key, expected: "array of strings")
            }
            out.append(text)
        }
        return out
    }

    private static func requireIntArray(
        _ fields: [String: JSONVal],
        key: String,
        line: Int
    ) throws(ParseError) -> [Int] {
        guard let value = fields[key] else { throw .missingField(line: line, field: key) }
        guard case .array(let items) = value else {
            throw .invalidFieldType(line: line, field: key, expected: "array of integers")
        }
        var out: [Int] = []
        out.reserveCapacity(items.count)
        for item in items {
            guard case .int(let num) = item else {
                throw .invalidFieldType(line: line, field: key, expected: "array of integers")
            }
            out.append(num)
        }
        return out
    }

    private static func optionalBool(
        _ fields: [String: JSONVal],
        key: String,
        line: Int
    ) throws(ParseError) -> Bool? {
        guard let value = fields[key] else { return nil }
        guard case .bool(let flag) = value else {
            throw .invalidFieldType(line: line, field: key, expected: "boolean")
        }
        return flag
    }

    private static func stripASCIIWhitespace(_ text: String) -> String {
        let scalars = text.unicodeScalars
        var start = scalars.startIndex
        var end = scalars.endIndex
        while start < end && isWSScalar(scalars[start]) {
            start = scalars.index(after: start)
        }
        while end > start {
            let prev = scalars.index(before: end)
            if isWSScalar(scalars[prev]) {
                end = prev
            } else {
                break
            }
        }
        return String(scalars[start..<end])
    }

    private static func isWSScalar(_ scalar: UnicodeScalar) -> Bool {
        scalar == " " || scalar == "\t" || scalar == "\n" || scalar == "\r"
    }

    private static func decodeStrictUTF8<S: Sequence>(
        _ utf8Bytes: S,
        line: Int
    ) throws(ParseError) -> String where S.Element == UInt8 {
        var iter = utf8Bytes.makeIterator()
        var codec = UTF8()
        var scalars = String.UnicodeScalarView()
        while true {
            switch codec.decode(&iter) {
            case .scalarValue(let scalar):
                scalars.append(scalar)
            case .emptyInput:
                return String(scalars)
            case .error:
                throw .syntaxError(line: line, detail: "invalid UTF-8 sequence in JSON string")
            }
        }
    }

    private static func isWS(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
    }

    private struct PureJSONScanner {
        let bytes: [UInt8]
        let line: Int
        var pos = 0

        init(_ text: String, line: Int) {
            self.bytes = Array(text.utf8)
            self.line = line
        }

        mutating func parseRootObject() throws(ParseError) -> [String: JSONVal] {
            skipWS()
            try expect(0x7B, message: "expected '{'")
            var map: [String: JSONVal] = [:]
            skipWS()
            if peek() == 0x7D {
                pos += 1
                try expectEOF()
                return map
            }
            while true {
                skipWS()
                let key = try parseString()
                skipWS()
                try expect(0x3A, message: "expected ':'")
                skipWS()
                let val = try parseValue()
                guard map[key] == nil else {
                    throw .syntaxError(line: line, detail: "duplicate key '\(key)'")
                }
                map[key] = val
                skipWS()
                if peek() == 0x2C {
                    pos += 1
                    continue
                }
                try expect(0x7D, message: "expected '}' or ','")
                break
            }
            try expectEOF()
            return map
        }

        private mutating func parseValue() throws(ParseError) -> JSONVal {
            guard let byte = peek() else {
                throw .syntaxError(line: line, detail: "unexpected end of input")
            }
            switch byte {
            case 0x22: return .string(try parseString())
            case 0x5B: return .array(try parseArray())
            case 0x74: return .bool(try parseLiteral("true", result: true))
            case 0x66: return .bool(try parseLiteral("false", result: false))
            case 0x2D, 0x30...0x39: return .int(try parseInteger())
            default:
                throw .syntaxError(line: line, detail: "unsupported JSON value token")
            }
        }

        private mutating func parseArray() throws(ParseError) -> [JSONVal] {
            try expect(0x5B, message: "expected '['")
            var items: [JSONVal] = []
            skipWS()
            if peek() == 0x5D {
                pos += 1
                return items
            }
            while true {
                skipWS()
                items.append(try parseValue())
                skipWS()
                if peek() == 0x2C {
                    pos += 1
                    continue
                }
                try expect(0x5D, message: "expected ']' or ','")
                break
            }
            return items
        }

        private mutating func parseString() throws(ParseError) -> String {
            try expect(0x22, message: "expected '\"'")
            var raw: [UInt8] = []
            while pos < bytes.count {
                let byte = bytes[pos]
                pos += 1
                if byte == 0x22 {
                    return try GoldenDatasetParser.decodeStrictUTF8(raw, line: line)
                }
                if byte == 0x5C {
                    try decodeEscape(into: &raw)
                } else if byte < 0x20 {
                    throw .syntaxError(line: line, detail: "unescaped control character")
                } else {
                    raw.append(byte)
                }
            }
            throw .syntaxError(line: line, detail: "unterminated string literal")
        }

        private static let simpleEscapes: [UInt8: UInt8] = [
            0x22: 0x22, 0x5C: 0x5C, 0x2F: 0x2F, 0x62: 0x08,
            0x66: 0x0C, 0x6E: 0x0A, 0x72: 0x0D, 0x74: 0x09,
        ]

        private mutating func decodeEscape(into raw: inout [UInt8]) throws(ParseError) {
            guard pos < bytes.count else {
                throw .syntaxError(line: line, detail: "truncated escape sequence")
            }
            let esc = bytes[pos]
            pos += 1
            if let mapped = Self.simpleEscapes[esc] {
                raw.append(mapped)
            } else if esc == 0x75 {
                try decodeUnicodeEscape(into: &raw)
            } else {
                throw .syntaxError(line: line, detail: "invalid escape sequence")
            }
        }

        private mutating func decodeUnicodeEscape(into raw: inout [UInt8]) throws(ParseError) {
            let unit = try parseHex4()
            let scalarVal: UInt32
            if (0xD800...0xDBFF).contains(unit) {
                guard pos + 2 <= bytes.count, bytes[pos] == 0x5C, bytes[pos + 1] == 0x75 else {
                    throw .syntaxError(line: line, detail: "lone high surrogate")
                }
                pos += 2
                let low = try parseHex4()
                guard (0xDC00...0xDFFF).contains(low) else {
                    throw .syntaxError(line: line, detail: "invalid low surrogate")
                }
                scalarVal = 0x10000 + ((UInt32(unit) - 0xD800) << 10) + (UInt32(low) - 0xDC00)
            } else if (0xDC00...0xDFFF).contains(unit) {
                throw .syntaxError(line: line, detail: "lone low surrogate")
            } else {
                scalarVal = UInt32(unit)
            }
            guard let scalar = UnicodeScalar(scalarVal) else {
                throw .syntaxError(line: line, detail: "invalid Unicode scalar")
            }
            raw.append(contentsOf: String(scalar).utf8)
        }

        private mutating func parseHex4() throws(ParseError) -> UInt16 {
            guard pos + 4 <= bytes.count else {
                throw .syntaxError(line: line, detail: "truncated \\u escape")
            }
            var result: UInt16 = 0
            for _ in 0..<4 {
                let byte = bytes[pos]
                pos += 1
                let digit: UInt16
                switch byte {
                case 0x30...0x39: digit = UInt16(byte - 0x30)
                case 0x41...0x46: digit = UInt16(byte - 0x41 + 10)
                case 0x61...0x66: digit = UInt16(byte - 0x61 + 10)
                default:
                    throw .syntaxError(line: line, detail: "non-hex digit in \\u escape")
                }
                result = (result << 4) | digit
            }
            return result
        }

        private mutating func parseInteger() throws(ParseError) -> Int {
            let start = pos
            if peek() == 0x2D { pos += 1 }
            guard let first = peek(), (0x30...0x39).contains(first) else {
                throw .syntaxError(line: line, detail: "invalid integer")
            }
            pos += 1
            if first == 0x30, let next = peek(), (0x30...0x39).contains(next) {
                throw .syntaxError(line: line, detail: "leading zero forbidden in JSON integer")
            }
            while let byte = peek(), (0x30...0x39).contains(byte) {
                pos += 1
            }
            if let next = peek(), next == 0x2E || next == 0x65 || next == 0x45 {
                throw .syntaxError(
                    line: line,
                    detail: "expected integer, got floating-point number"
                )
            }
            let text = try GoldenDatasetParser.decodeStrictUTF8(bytes[start..<pos], line: line)
            guard let parsed = Int(text) else {
                throw .syntaxError(line: line, detail: "integer overflow '\(text)'")
            }
            return parsed
        }

        private mutating func parseLiteral(
            _ literal: String,
            result: Bool
        ) throws(ParseError) -> Bool {
            let expected = Array(literal.utf8)
            guard pos + expected.count <= bytes.count,
                Array(bytes[pos..<(pos + expected.count)]) == expected
            else {
                throw .syntaxError(line: line, detail: "expected '\(literal)'")
            }
            pos += expected.count
            return result
        }

        private mutating func skipWS() {
            while let byte = peek(), isWS(byte) {
                pos += 1
            }
        }

        private func peek() -> UInt8? {
            pos < bytes.count ? bytes[pos] : nil
        }

        private mutating func expect(_ expected: UInt8, message: String) throws(ParseError) {
            guard peek() == expected else {
                throw .syntaxError(line: line, detail: message)
            }
            pos += 1
        }

        private mutating func expectEOF() throws(ParseError) {
            skipWS()
            guard pos == bytes.count else {
                throw .syntaxError(line: line, detail: "trailing characters after JSON object")
            }
        }
    }
}
