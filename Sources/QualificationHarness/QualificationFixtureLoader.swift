import Foundation

/// Typed defects surfaced loudly by `QualificationFixtureLoader` (`section 30.10`, `078-bdd` `B1`).
public enum QualificationFixtureError: Error, Equatable, Sendable, CustomStringConvertible {
    case missingFixtureFile(path: String)
    case unreadableFixtureFile(path: String, detail: String)
    case emptyFixtureFile(path: String)
    case shortRow(line: Int, expectedMinFields: Int, actualFields: Int)
    case truncatedFixture(line: Int, detail: String)

    public var description: String {
        switch self {
        case .missingFixtureFile(let path):
            return "missing_fixture_file: fixture file does not exist at '\(path)'"
        case .unreadableFixtureFile(let path, let detail):
            return "unreadable_fixture_file: failed reading '\(path)': \(detail)"
        case .emptyFixtureFile(let path):
            return "empty_fixture_file: fixture file '\(path)' contains zero rows"
        case .shortRow(let line, let expected, let actual):
            return
                "short_row: line \(line) has \(actual) fields (expected at least \(expected))"
        case .truncatedFixture(let line, let detail):
            return "truncated_fixture: line \(line) is truncated or malformed (\(detail))"
        }
    }
}

/// One parsed qualification fixture row (unbounded count; fixes all 4 section 30.10 harness defects).
public struct QualificationFixtureRow: Equatable, Hashable, Sendable, Codable {
    public static let minimumTSVFieldCount = 12

    public let id: String
    public let language: String
    public let stateKind: String
    public let questionKind: String
    public let stateText: String
    public let questionText: String
    public let answers: [String]
    public let expectedTokenCount: Int
    public let expectedOptionCodeCount: Int
    public let referenceProbs: [Double]
    public let temperature: Double
    public let notes: String

    public init(
        id: String,
        language: String,
        stateKind: String,
        questionKind: String,
        stateText: String,
        questionText: String,
        answers: [String],
        expectedTokenCount: Int,
        expectedOptionCodeCount: Int,
        referenceProbs: [Double],
        temperature: Double,
        notes: String
    ) {
        self.id = id
        self.language = language
        self.stateKind = stateKind
        self.questionKind = questionKind
        self.stateText = stateText
        self.questionText = questionText
        self.answers = answers
        self.expectedTokenCount = expectedTokenCount
        self.expectedOptionCodeCount = expectedOptionCodeCount
        self.referenceProbs = referenceProbs
        self.temperature = temperature
        self.notes = notes
    }
}

/// Stateless fixture loader that fixes all four archived `probe.c` defects (`section 30.10`, `B1`):
/// 1. Missing/unreadable `--fixtures` fails loudly (never exits 0 with `no-fixtures`).
/// 2. Rows with `< 12` fields fail loudly naming `short_row` (never silently skipped).
/// 3. No 64-row cap; truncated files / trailing incomplete rows fail loudly naming `truncated_fixture`.
/// 4. Zero unreset `static` globals; every invocation returns a fresh array with no accumulation.
public struct QualificationFixtureLoader: Sendable {
    public init() {}

    public func loadTSVFile(
        atPath path: String
    ) throws(QualificationFixtureError) -> [QualificationFixtureRow] {
        guard FileManager.default.fileExists(atPath: path) else {
            throw .missingFixtureFile(path: path)
        }
        let rawData: Data
        do {
            rawData = try Data(contentsOf: URL(fileURLWithPath: path))
        } catch {
            throw .unreadableFixtureFile(path: path, detail: error.localizedDescription)
        }
        guard let text = String(data: rawData, encoding: .utf8) else {
            throw .truncatedFixture(line: 1, detail: "invalid UTF-8 byte sequence")
        }
        return try parseTSV(text, sourcePath: path)
    }

    public func parseTSV(
        _ text: String,
        sourcePath: String = "<memory>"
    ) throws(QualificationFixtureError) -> [QualificationFixtureRow] {
        guard !text.isEmpty else {
            throw .emptyFixtureFile(path: sourcePath)
        }
        let hasTrailingNewline = text.hasSuffix("\n")
        let rawLines = text.split(separator: "\n", omittingEmptySubsequences: false)
        var rows: [QualificationFixtureRow] = []

        for (index, rawSlice) in rawLines.enumerated() {
            let lineNumber = index + 1
            let isLast = index == rawLines.count - 1
            if isLast && rawSlice.isEmpty && hasTrailingNewline {
                continue
            }
            let line = String(rawSlice).trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
            if line.isEmpty {
                throw .truncatedFixture(line: lineNumber, detail: "unexpected blank line")
            }
            if line.hasPrefix("#") {
                continue
            }
            let row = try parseTSVLine(
                line,
                lineNumber: lineNumber,
                isLastWithoutNewline: isLast && !hasTrailingNewline
            )
            rows.append(row)
        }

        guard !rows.isEmpty else {
            throw .emptyFixtureFile(path: sourcePath)
        }
        return rows
    }

    public func loadJSONLFile(
        atPath path: String
    ) throws(QualificationFixtureError) -> [QualificationFixtureRow] {
        guard FileManager.default.fileExists(atPath: path) else {
            throw .missingFixtureFile(path: path)
        }
        let rawData: Data
        do {
            rawData = try Data(contentsOf: URL(fileURLWithPath: path))
        } catch {
            throw .unreadableFixtureFile(path: path, detail: error.localizedDescription)
        }
        guard let text = String(data: rawData, encoding: .utf8) else {
            throw .truncatedFixture(line: 1, detail: "invalid UTF-8 byte sequence")
        }
        return try parseJSONL(text, sourcePath: path)
    }

    public func parseJSONL(
        _ text: String,
        sourcePath: String = "<memory>"
    ) throws(QualificationFixtureError) -> [QualificationFixtureRow] {
        guard !text.isEmpty else {
            throw .emptyFixtureFile(path: sourcePath)
        }
        let decoder = JSONDecoder()
        var rows: [QualificationFixtureRow] = []
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        let hasTrailingNewline = text.hasSuffix("\n")
        for (idx, rawSlice) in lines.enumerated() {
            let lineNumber = idx + 1
            let isLast = idx == lines.count - 1
            if isLast && rawSlice.isEmpty && hasTrailingNewline {
                continue
            }
            let trimmed = String(rawSlice).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                throw .truncatedFixture(line: lineNumber, detail: "empty JSONL line")
            }
            do {
                let decoded = try decoder.decode(
                    QualificationFixtureRow.self,
                    from: Data(trimmed.utf8)
                )
                try validateDecodedJSONLRow(decoded, lineNumber: lineNumber)
                rows.append(decoded)
            } catch let fixtureErr as QualificationFixtureError {
                throw fixtureErr
            } catch {
                throw .truncatedFixture(line: lineNumber, detail: error.localizedDescription)
            }
        }
        guard !rows.isEmpty else {
            throw .emptyFixtureFile(path: sourcePath)
        }
        return rows
    }

    private struct ParsedNumericFields {
        let tokenCount: Int
        let codeCount: Int
        let probs: [Double]
        let temperature: Double
    }

    private func parseTSVLine(
        _ line: String,
        lineNumber: Int,
        isLastWithoutNewline: Bool
    ) throws(QualificationFixtureError) -> QualificationFixtureRow {
        let fields = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
        if fields.count < QualificationFixtureRow.minimumTSVFieldCount {
            if isLastWithoutNewline {
                throw .truncatedFixture(
                    line: lineNumber,
                    detail: "final row truncated to \(fields.count) fields without newline"
                )
            }
            throw .shortRow(
                line: lineNumber,
                expectedMinFields: QualificationFixtureRow.minimumTSVFieldCount,
                actualFields: fields.count
            )
        }
        guard !fields[0].isEmpty, !fields[1].isEmpty, !fields[4].isEmpty, !fields[5].isEmpty else {
            throw .truncatedFixture(line: lineNumber, detail: "missing required text field")
        }
        let answers = fields[6].split(separator: "|").map(String.init).filter { !$0.isEmpty }
        guard answers.count >= 2 else {
            throw .truncatedFixture(
                line: lineNumber,
                detail: "expected at least 2 answers separated by '|'"
            )
        }
        let numbers = try parseNumericFields(
            fields: fields,
            answerCount: answers.count,
            lineNumber: lineNumber
        )
        return QualificationFixtureRow(
            id: fields[0],
            language: fields[1],
            stateKind: fields[2],
            questionKind: fields[3],
            stateText: fields[4],
            questionText: fields[5],
            answers: answers,
            expectedTokenCount: numbers.tokenCount,
            expectedOptionCodeCount: numbers.codeCount,
            referenceProbs: numbers.probs,
            temperature: numbers.temperature,
            notes: fields[11]
        )
    }

    private func parseNumericFields(
        fields: [String],
        answerCount: Int,
        lineNumber: Int
    ) throws(QualificationFixtureError) -> ParsedNumericFields {
        guard let tokenCount = Int(fields[7]), tokenCount > 0 else {
            throw .truncatedFixture(line: lineNumber, detail: "invalid expected_token_count")
        }
        guard let codeCount = Int(fields[8]), codeCount == answerCount else {
            throw .truncatedFixture(
                line: lineNumber,
                detail: "expected_option_code_count must match answer count"
            )
        }
        let probStrings = fields[9].split(separator: ",").map(String.init)
        guard probStrings.count == answerCount else {
            throw .truncatedFixture(
                line: lineNumber,
                detail: "reference_probs count does not match answers count"
            )
        }
        var probs: [Double] = []
        probs.reserveCapacity(probStrings.count)
        for token in probStrings {
            guard let val = Double(token), val.isFinite else {
                throw .truncatedFixture(line: lineNumber, detail: "non-finite reference prob")
            }
            probs.append(val)
        }
        guard let temp = Double(fields[10]), temp.isFinite, temp > 0 else {
            throw .truncatedFixture(line: lineNumber, detail: "invalid temperature")
        }
        return ParsedNumericFields(
            tokenCount: tokenCount,
            codeCount: codeCount,
            probs: probs,
            temperature: temp
        )
    }

    private func validateDecodedJSONLRow(
        _ row: QualificationFixtureRow,
        lineNumber: Int
    ) throws(QualificationFixtureError) {
        let missingText =
            row.id.isEmpty || row.language.isEmpty || row.stateText.isEmpty
            || row.questionText.isEmpty
        if missingText {
            throw .truncatedFixture(line: lineNumber, detail: "missing required JSONL text field")
        }
        guard row.answers.count >= 2, row.answers.allSatisfy({ !$0.isEmpty }) else {
            throw .truncatedFixture(
                line: lineNumber,
                detail: "JSONL row requires at least 2 non-empty answers"
            )
        }
        guard row.expectedTokenCount > 0, row.expectedOptionCodeCount == row.answers.count else {
            throw .truncatedFixture(
                line: lineNumber,
                detail: "JSONL token/option counts invalid or mismatched"
            )
        }
        guard row.referenceProbs.count == row.answers.count,
            row.referenceProbs.allSatisfy(\.isFinite),
            row.temperature.isFinite, row.temperature > 0
        else {
            throw .truncatedFixture(
                line: lineNumber,
                detail: "JSONL reference_probs or temperature invalid"
            )
        }
    }
}
