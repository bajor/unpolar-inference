/// Typed violations detected when checking contract YAML or bench/ reports for MiB compliance.
public enum MemoryContractViolation: Equatable, Hashable, Sendable {
    case missingBinaryMemoryUnitDeclaration
    case nonBinaryMemoryUnit(actual: String, line: Int)
    case ambiguousDecimalMBKey(key: String, line: Int)
    case capExceedsStandardR1Limit(
        profile: ModelProfileKind,
        key: String,
        actualMiB: Double,
        maxAllowedMiB: Double
    )
    case decimalByteConversionDetected(peakBytes: UInt64, expectedMiB: String, reportedMiB: String)
    case mixedUnitHeadroomArithmetic(field: String, expectedMiB: String, actualMiB: String)
    case decimalMBUnitInMarkdown(line: Int, excerpt: String)
    case missingRequiredField(field: String)
}

/// Pure validator enforcing ADR-0072 binary MiB keys and headroom formulas (`PURE-01`).
public enum MemoryContractValidator: Sendable {
    private static let peakRoundingToleranceMiB = 0.015
    private static let headroomRoundingToleranceMiB = 0.02

    /// Returns true when a YAML/JSON key name uses ambiguous decimal `_mb` units.
    public static func isAmbiguousDecimalMBKey(_ key: String) -> Bool {
        let lowered = key.lowercased()
        return lowered == "mb" || lowered.hasSuffix("_mb") || lowered.contains("_mb_")
    }

    /// Validates `contract/profiles.yaml` text for binary MiB keys, unit declaration, and R1 caps.
    public static func validateProfilesYAML(_ yaml: String) -> [MemoryContractViolation] {
        var state = YAMLScanState()
        for (index, rawLine) in yaml.split(
            separator: "\n",
            omittingEmptySubsequences: false
        ).enumerated() {
            state.process(rawLine: rawLine, lineNumber: index + 1)
        }
        if !state.sawMemoryUnit {
            state.violations.append(.missingBinaryMemoryUnitDeclaration)
        }
        return state.violations
    }

    /// Validates a `bench/` JSON report for MiB-only keys, binary conversion, and headroom math.
    public static func validateBenchJSONReport(_ json: String) -> [MemoryContractViolation] {
        var violations: [MemoryContractViolation] = []
        var fields: [String: (value: String, line: Int)] = [:]
        for (index, rawLine) in json.split(
            separator: "\n",
            omittingEmptySubsequences: false
        ).enumerated() {
            let lineNumber = index + 1
            for (key, value) in MemoryContractLexer.extractJSONKeyValuePairs(from: rawLine) {
                if isAmbiguousDecimalMBKey(key) {
                    violations.append(.ambiguousDecimalMBKey(key: key, line: lineNumber))
                }
                fields[key] = (value: value, line: lineNumber)
            }
        }
        validateBenchJSONUnit(fields: fields, violations: &violations)
        validateBenchJSONMath(fields: fields, violations: &violations)
        return violations
    }

    /// Validates a `bench/` Markdown report uses binary MiB headers and zero decimal `MB`.
    public static func validateBenchMarkdownReport(
        _ markdown: String
    ) -> [MemoryContractViolation] {
        var violations: [MemoryContractViolation] = []
        let requiredHeaders = ["Cap Headroom (MiB)", "Jetsam Headroom (MiB)"]
        for header in requiredHeaders where !markdown.contains(header) {
            violations.append(.missingRequiredField(field: header))
        }
        for (index, rawLine) in markdown.split(
            separator: "\n",
            omittingEmptySubsequences: false
        ).enumerated() where MemoryContractLexer.containsStandaloneDecimalMBToken(rawLine) {
            violations.append(
                .decimalMBUnitInMarkdown(
                    line: index + 1,
                    excerpt: MemoryContractLexer.trimASCIIWhitespace(rawLine)
                )
            )
        }
        return violations
    }

    private static func validateBenchJSONUnit(
        fields: [String: (value: String, line: Int)],
        violations: inout [MemoryContractViolation]
    ) {
        guard let unit = fields["memory_unit"] else {
            violations.append(.missingBinaryMemoryUnitDeclaration)
            return
        }
        if unit.value != ProfileMemoryBudget.binaryMemoryUnit {
            violations.append(.nonBinaryMemoryUnit(actual: unit.value, line: unit.line))
        }
    }

    private static func validateBenchJSONMath(
        fields: [String: (value: String, line: Int)],
        violations: inout [MemoryContractViolation]
    ) {
        guard let metrics = parseRequiredBenchMetrics(fields: fields, violations: &violations)
        else {
            return
        }
        let expectedPeak = MiB(bytes: metrics.peakBytes)
        if abs(metrics.peakMiB - expectedPeak.rawValue) > peakRoundingToleranceMiB {
            violations.append(
                .decimalByteConversionDetected(
                    peakBytes: metrics.peakBytes,
                    expectedMiB: expectedPeak.formatted(),
                    reportedMiB: MiB(metrics.peakMiB).formatted()
                )
            )
        }
        checkHeadroomFormula(
            field: "cap_headroom_mib",
            expected: metrics.capMiB - metrics.peakMiB,
            actual: metrics.capHeadroom,
            violations: &violations
        )
        checkHeadroomFormula(
            field: "jetsam_headroom_mib",
            expected: metrics.kernelLimitMiB - metrics.peakMiB,
            actual: metrics.jetsamHeadroom,
            violations: &violations
        )
    }

    private static func parseRequiredBenchMetrics(
        fields: [String: (value: String, line: Int)],
        violations: inout [MemoryContractViolation]
    ) -> BenchNumericMetrics? {
        let required = [
            "peak_bytes", "peak_mib", "cap_mib", "kernel_limit_mib",
            "cap_headroom_mib", "jetsam_headroom_mib",
        ]
        var missing = false
        for field in required where fields[field] == nil {
            violations.append(.missingRequiredField(field: field))
            missing = true
        }
        guard !missing else { return nil }
        guard
            let peakBytes = parseUInt64Field("peak_bytes", fields: fields, violations: &violations),
            let peakMiB = parseDoubleField("peak_mib", fields: fields, violations: &violations),
            let capMiB = parseDoubleField("cap_mib", fields: fields, violations: &violations),
            let kernelLimit = parseDoubleField(
                "kernel_limit_mib", fields: fields, violations: &violations),
            let capHeadroom = parseDoubleField(
                "cap_headroom_mib", fields: fields, violations: &violations),
            let jetsamHeadroom = parseDoubleField(
                "jetsam_headroom_mib",
                fields: fields,
                violations: &violations
            )
        else {
            return nil
        }
        return BenchNumericMetrics(
            peakBytes: peakBytes,
            peakMiB: peakMiB,
            capMiB: capMiB,
            kernelLimitMiB: kernelLimit,
            capHeadroom: capHeadroom,
            jetsamHeadroom: jetsamHeadroom
        )
    }

    private static func parseUInt64Field(
        _ name: String,
        fields: [String: (value: String, line: Int)],
        violations: inout [MemoryContractViolation]
    ) -> UInt64? {
        guard let raw = fields[name]?.value, let parsed = UInt64(raw) else {
            violations.append(.missingRequiredField(field: name))
            return nil
        }
        return parsed
    }

    private static func parseDoubleField(
        _ name: String,
        fields: [String: (value: String, line: Int)],
        violations: inout [MemoryContractViolation]
    ) -> Double? {
        guard let raw = fields[name]?.value, let parsed = Double(raw), parsed.isFinite else {
            violations.append(.missingRequiredField(field: name))
            return nil
        }
        return parsed
    }

    private static func checkHeadroomFormula(
        field: String,
        expected: Double,
        actual: Double,
        violations: inout [MemoryContractViolation]
    ) {
        if abs(actual - expected) > headroomRoundingToleranceMiB {
            violations.append(
                .mixedUnitHeadroomArithmetic(
                    field: field,
                    expectedMiB: MiB(expected).formatted(),
                    actualMiB: MiB(actual).formatted()
                )
            )
        }
    }
}

private struct BenchNumericMetrics {
    let peakBytes: UInt64
    let peakMiB: Double
    let capMiB: Double
    let kernelLimitMiB: Double
    let capHeadroom: Double
    let jetsamHeadroom: Double
}

private struct YAMLScanState {
    var sawMemoryUnit = false
    var activeProfile: ModelProfileKind?
    var profileIndent: Int?
    var violations: [MemoryContractViolation] = []

    mutating func process(rawLine: Substring, lineNumber: Int) {
        let content = MemoryContractLexer.stripYAMLComment(rawLine)
        let trimmed = MemoryContractLexer.trimASCIIWhitespace(content)
        guard !trimmed.isEmpty else { return }

        let indent = content.prefix { $0 == " " }.count
        if let currentIndent = profileIndent, indent <= currentIndent {
            activeProfile = nil
            profileIndent = nil
        }
        for (key, value) in MemoryContractLexer.extractYAMLKeyValuePairs(from: trimmed) {
            inspectPair(key: key, value: value, indent: indent, lineNumber: lineNumber)
        }
    }

    private mutating func inspectPair(key: String, value: String, indent: Int, lineNumber: Int) {
        if MemoryContractValidator.isAmbiguousDecimalMBKey(key) {
            violations.append(.ambiguousDecimalMBKey(key: key, line: lineNumber))
        }
        if key == "memory_unit" {
            sawMemoryUnit = true
            if value != ProfileMemoryBudget.binaryMemoryUnit {
                violations.append(.nonBinaryMemoryUnit(actual: value, line: lineNumber))
            }
        }
        if let matchedProfile = ModelProfileKind(rawValue: key), value.isEmpty {
            activeProfile = matchedProfile
            profileIndent = indent
        }
        if let profile = activeProfile, let numeric = Double(value) {
            checkCapLimit(profile: profile, key: key, value: numeric)
        }
    }

    private mutating func checkCapLimit(profile: ModelProfileKind, key: String, value: Double) {
        let budget = ProfileMemoryBudget.defaultR1(for: profile)
        let maxAllowed: Double? =
            switch key {
            case "model_artifact_mib":
                Double(budget.modelArtifactCapMiB)
            case budget.peakFootprintCapKey, "peak_cap_mib":
                Double(budget.peakFootprintCapMiB)
            case "real_load_qualification_peak_max_mib":
                budget.realLoadQualificationPeakMaxMiB.map { Double($0) }
            default:
                nil
            }
        if let limit = maxAllowed, value > limit {
            violations.append(
                .capExceedsStandardR1Limit(
                    profile: profile,
                    key: key,
                    actualMiB: value,
                    maxAllowedMiB: limit
                )
            )
        }
    }
}

private enum MemoryContractLexer {
    static func extractYAMLKeyValuePairs(from trimmed: String) -> [(String, String)] {
        let candidate = trimmed.hasPrefix("- ") ? String(trimmed.dropFirst(2)) : trimmed
        guard let colonIndex = candidate.firstIndex(of: ":") else {
            return []
        }
        let key = unquote(trimASCIIWhitespace(candidate[..<colonIndex]))
        guard isValidYAMLKeyToken(key) else {
            return []
        }
        let rawVal = trimASCIIWhitespace(candidate[candidate.index(after: colonIndex)...])
        var pairs = [(key, unquote(rawVal))]
        if rawVal.hasPrefix("{") && rawVal.hasSuffix("}") {
            let inner = rawVal.dropFirst().dropLast()
            for segment in inner.split(separator: ",") {
                for nested in extractYAMLKeyValuePairs(from: trimASCIIWhitespace(segment)) {
                    pairs.append(nested)
                }
            }
        }
        return pairs
    }

    static func extractJSONKeyValuePairs(from line: Substring) -> [(String, String)] {
        var pairs: [(String, String)] = []
        var cursor = line.startIndex
        while cursor < line.endIndex {
            guard let (key, afterKey) = scanJSONString(in: line, from: cursor) else { break }
            let afterSpace = skipWhitespace(in: line, from: afterKey)
            guard afterSpace < line.endIndex, line[afterSpace] == ":" else {
                cursor = afterKey
                continue
            }
            let valStart = skipWhitespace(in: line, from: line.index(after: afterSpace))
            let (value, afterVal) = scanJSONValue(in: line, from: valStart)
            pairs.append((key, value))
            cursor = afterVal
        }
        return pairs
    }

    static func containsStandaloneDecimalMBToken(_ line: Substring) -> Bool {
        let chars = Array(line)
        guard chars.count >= 2 else { return false }
        for idx in 0..<(chars.count - 1) {
            guard chars[idx] == "M" && chars[idx + 1] == "B" else { continue }
            let prevIsIdent = idx > 0 && isASCIIIdentChar(chars[idx - 1])
            let nextIsIdent = (idx + 2) < chars.count && isASCIIIdentChar(chars[idx + 2])
            if !prevIsIdent && !nextIsIdent {
                return true
            }
        }
        return false
    }

    static func stripYAMLComment(_ line: Substring) -> Substring {
        var inSingle = false
        var inDouble = false
        var idx = line.startIndex
        while idx < line.endIndex {
            let character = line[idx]
            if character == "'" && !inDouble {
                inSingle.toggle()
            } else if character == "\"" && !inSingle {
                inDouble.toggle()
            } else if character == "#" && !inSingle && !inDouble {
                return line[..<idx]
            }
            idx = line.index(after: idx)
        }
        return line
    }

    static func trimASCIIWhitespace<S: StringProtocol>(_ text: S) -> String {
        var start = text.startIndex
        var end = text.endIndex
        while start < end && isWhitespace(text[start]) {
            start = text.index(after: start)
        }
        while end > start && isWhitespace(text[text.index(before: end)]) {
            end = text.index(before: end)
        }
        return String(text[start..<end])
    }

    private static func scanJSONString(
        in line: Substring,
        from start: String.Index
    ) -> (String, String.Index)? {
        guard let openQuote = line[start...].firstIndex(of: "\"") else { return nil }
        var idx = line.index(after: openQuote)
        var escaped = false
        while idx < line.endIndex {
            let character = line[idx]
            if escaped {
                escaped = false
            } else if character == "\\" {
                escaped = true
            } else if character == "\"" {
                let text = String(line[line.index(after: openQuote)..<idx])
                return (text, line.index(after: idx))
            }
            idx = line.index(after: idx)
        }
        return nil
    }

    private static func scanJSONValue(
        in line: Substring,
        from start: String.Index
    ) -> (String, String.Index) {
        guard start < line.endIndex else { return ("", start) }
        if line[start] == "\"", let (text, afterText) = scanJSONString(in: line, from: start) {
            return (text, afterText)
        }
        var idx = start
        while idx < line.endIndex && line[idx] != "," && line[idx] != "}" && line[idx] != "]" {
            idx = line.index(after: idx)
        }
        return (trimASCIIWhitespace(line[start..<idx]), idx)
    }

    private static func skipWhitespace(
        in line: Substring,
        from start: String.Index
    ) -> String.Index {
        var idx = start
        while idx < line.endIndex && isWhitespace(line[idx]) {
            idx = line.index(after: idx)
        }
        return idx
    }

    private static func isValidYAMLKeyToken(_ key: String) -> Bool {
        !key.isEmpty && key.allSatisfy { isASCIIIdentChar($0) || $0 == "-" || $0 == "." }
    }

    private static func isASCIIIdentChar(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || character == "_"
    }

    private static func isWhitespace(_ character: Character) -> Bool {
        character == " " || character == "\t" || character == "\r" || character == "\n"
    }

    private static func unquote(_ value: String) -> String {
        guard value.count >= 2 else { return value }
        let isDoubleQuoted = value.hasPrefix("\"") && value.hasSuffix("\"")
        let isSingleQuoted = value.hasPrefix("'") && value.hasSuffix("'")
        if isDoubleQuoted || isSingleQuoted {
            return String(value.dropFirst().dropLast())
        }
        return value
    }
}
