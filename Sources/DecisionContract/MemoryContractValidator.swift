/// Typed violations detected when checking contract YAML or bench/ reports for MiB compliance.
public enum MemoryContractViolation: Equatable, Hashable, Sendable {
    case missingBinaryMemoryUnitDeclaration
    case nonBinaryMemoryUnit(actual: String, line: Int)
    case ambiguousDecimalMBKey(key: String, line: Int)
    case invalidMemoryMetricValue(key: String, rawValue: String, line: Int)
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
        if state.seenProfiles.isEmpty {
            state.violations.append(.missingRequiredField(field: "profiles"))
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
            recordJSONLine(
                rawLine,
                lineNumber: index + 1,
                fields: &fields,
                violations: &violations
            )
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
        for header in ["Cap Headroom (MiB)", "Jetsam Headroom (MiB)"]
        where !markdown.contains(header) {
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

    private static func recordJSONLine(
        _ rawLine: Substring,
        lineNumber: Int,
        fields: inout [String: (value: String, line: Int)],
        violations: inout [MemoryContractViolation]
    ) {
        for (key, value) in MemoryContractLexer.extractJSONKeyValuePairs(from: rawLine) {
            if isAmbiguousDecimalMBKey(key) {
                violations.append(.ambiguousDecimalMBKey(key: key, line: lineNumber))
            }
            if let scalarValue = value {
                fields[key] = (value: scalarValue, line: lineNumber)
            }
        }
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
        guard hasAllRequiredNumericFields(fields: fields, violations: &violations),
            let peakBytes = parseUInt64Field("peak_bytes", fields: fields, violations: &violations),
            let doubles = parseBenchDoubleFields(fields: fields, violations: &violations)
        else {
            return nil
        }
        return BenchNumericMetrics(
            peakBytes: peakBytes,
            peakMiB: doubles[0],
            capMiB: doubles[1],
            kernelLimitMiB: doubles[2],
            capHeadroom: doubles[3],
            jetsamHeadroom: doubles[4]
        )
    }

    private static func hasAllRequiredNumericFields(
        fields: [String: (value: String, line: Int)],
        violations: inout [MemoryContractViolation]
    ) -> Bool {
        let required = [
            "peak_bytes", "peak_mib", "cap_mib", "kernel_limit_mib",
            "cap_headroom_mib", "jetsam_headroom_mib",
        ]
        var allPresent = true
        for field in required where fields[field] == nil {
            violations.append(.missingRequiredField(field: field))
            allPresent = false
        }
        return allPresent
    }

    private static func parseBenchDoubleFields(
        fields: [String: (value: String, line: Int)],
        violations: inout [MemoryContractViolation]
    ) -> [Double]? {
        let names = [
            "peak_mib", "cap_mib", "kernel_limit_mib",
            "cap_headroom_mib", "jetsam_headroom_mib",
        ]
        var parsed: [Double] = []
        for name in names {
            guard let raw = fields[name]?.value, let value = Double(raw), value.isFinite else {
                violations.append(.missingRequiredField(field: name))
                return nil
            }
            parsed.append(value)
        }
        return parsed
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
    var seenProfiles: Set<ModelProfileKind> = []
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
        for pair in MemoryContractLexer.extractYAMLKeyValuePairs(from: trimmed) {
            inspectPair(pair, indent: indent, lineNumber: lineNumber)
        }
    }

    private mutating func inspectPair(
        _ pair: YAMLKeyValuePair,
        indent: Int,
        lineNumber: Int
    ) {
        if MemoryContractValidator.isAmbiguousDecimalMBKey(pair.key) {
            violations.append(.ambiguousDecimalMBKey(key: pair.key, line: lineNumber))
        }
        if pair.key == "memory_unit" {
            sawMemoryUnit = true
            if pair.value != ProfileMemoryBudget.binaryMemoryUnit {
                violations.append(.nonBinaryMemoryUnit(actual: pair.value, line: lineNumber))
            }
        }
        if let matchedProfile = ModelProfileKind(rawValue: pair.key), pair.value.isEmpty {
            activeProfile = matchedProfile
            profileIndent = indent
            seenProfiles.insert(matchedProfile)
        }
        if let profile = activeProfile {
            validateProfileCapEntry(pair, profile: profile, lineNumber: lineNumber)
        }
    }

    private mutating func validateProfileCapEntry(
        _ pair: YAMLKeyValuePair,
        profile: ModelProfileKind,
        lineNumber: Int
    ) {
        let effectiveKey = pair.parentCapKey ?? pair.key
        guard let limit = standardCapLimit(for: effectiveKey, profile: profile) else {
            return
        }
        let isPlaceholder =
            pair.value.isEmpty || pair.value.hasPrefix("{") || pair.value == "null"
            || pair.value == "~"
        if isPlaceholder {
            return
        }
        guard let numeric = Double(pair.value), numeric.isFinite, numeric > 0.0 else {
            violations.append(
                .invalidMemoryMetricValue(
                    key: effectiveKey,
                    rawValue: pair.value,
                    line: lineNumber
                )
            )
            return
        }
        if numeric > limit {
            violations.append(
                .capExceedsStandardR1Limit(
                    profile: profile,
                    key: effectiveKey,
                    actualMiB: numeric,
                    maxAllowedMiB: limit
                )
            )
        }
    }

    private func standardCapLimit(for key: String, profile: ModelProfileKind) -> Double? {
        let budget = ProfileMemoryBudget.defaultR1(for: profile)
        switch key {
        case "model_artifact_mib":
            return Double(budget.modelArtifactCapMiB)
        case budget.peakFootprintCapKey, "peak_cap_mib":
            return Double(budget.peakFootprintCapMiB)
        case "real_load_qualification_peak_max_mib":
            return budget.realLoadQualificationPeakMaxMiB.map { Double($0) }
        case "kernel_limit_mib":
            return budget.kernelLimitMiB.rawValue
        default:
            return nil
        }
    }
}

private struct YAMLKeyValuePair {
    let key: String
    let value: String
    let parentCapKey: String?
}

private enum MemoryContractLexer {
    static func extractYAMLKeyValuePairs(from trimmed: String) -> [YAMLKeyValuePair] {
        let candidate = trimmed.hasPrefix("- ") ? String(trimmed.dropFirst(2)) : trimmed
        guard let colonIndex = candidate.firstIndex(of: ":") else {
            return []
        }
        let key = unquote(trimASCIIWhitespace(candidate[..<colonIndex]))
        guard isValidYAMLKeyToken(key) else {
            return []
        }
        let rawVal = trimASCIIWhitespace(candidate[candidate.index(after: colonIndex)...])
        var pairs = [YAMLKeyValuePair(key: key, value: unquote(rawVal), parentCapKey: nil)]
        if rawVal.hasPrefix("{") && rawVal.hasSuffix("}") {
            appendFlowPairs(from: rawVal, parentKey: key, to: &pairs)
        }
        return pairs
    }

    static func extractJSONKeyValuePairs(from line: Substring) -> [(String, String?)] {
        var pairs: [(String, String?)] = []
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
            let isM = chars[idx] == "M" || chars[idx] == "m"
            let isB = chars[idx + 1] == "B" || chars[idx + 1] == "b"
            guard isM && isB else { continue }
            let prevIsWord = idx > 0 && isASCIILetterOrUnderscore(chars[idx - 1])
            let nextIsIdent = (idx + 2) < chars.count && isASCIIIdentChar(chars[idx + 2])
            if !prevIsWord && !nextIsIdent {
                return true
            }
        }
        return false
    }

    static func stripYAMLComment(_ line: Substring) -> Substring {
        var quoteChar: Character?
        var idx = line.startIndex
        while idx < line.endIndex {
            let character = line[idx]
            let prev: Character? = idx > line.startIndex ? line[line.index(before: idx)] : nil
            if let activeQuote = quoteChar {
                if character == activeQuote && prev != "\\" {
                    quoteChar = nil
                }
            } else if isQuoteOpener(character, precededBy: prev) {
                quoteChar = character
            } else if character == "#" && (prev == nil || prev.map(isWhitespace) == true) {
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

    private static func appendFlowPairs(
        from rawFlow: String,
        parentKey: String,
        to pairs: inout [YAMLKeyValuePair]
    ) {
        let inner = rawFlow.dropFirst().dropLast()
        for segment in inner.split(separator: ",") {
            let trimmed = trimASCIIWhitespace(segment)
            guard let colon = trimmed.firstIndex(of: ":") else { continue }
            let nestedKey = unquote(trimASCIIWhitespace(trimmed[..<colon]))
            guard isValidYAMLKeyToken(nestedKey) else { continue }
            let nestedVal = unquote(trimASCIIWhitespace(trimmed[trimmed.index(after: colon)...]))
            let capOwner = nestedKey == "value" ? parentKey : nil
            pairs.append(YAMLKeyValuePair(key: nestedKey, value: nestedVal, parentCapKey: capOwner))
        }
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
    ) -> (String?, String.Index) {
        guard start < line.endIndex else { return (nil, start) }
        let first = line[start]
        if first == "{" || first == "[" {
            return (nil, line.index(after: start))
        }
        if first == "\"", let (text, afterText) = scanJSONString(in: line, from: start) {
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

    private static func isQuoteOpener(_ character: Character, precededBy prev: Character?) -> Bool {
        guard character == "\"" || character == "'" else { return false }
        guard let prev else { return true }
        return isWhitespace(prev) || prev == ":" || prev == "," || prev == "[" || prev == "{"
    }

    private static func isValidYAMLKeyToken(_ key: String) -> Bool {
        !key.isEmpty && key.allSatisfy { isASCIIIdentChar($0) || $0 == "-" || $0 == "." }
    }

    private static func isASCIILetterOrUnderscore(_ character: Character) -> Bool {
        character.isLetter || character == "_"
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
