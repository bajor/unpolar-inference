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
        state.finalize()
        return state.violations
    }

    /// Validates a `bench/` JSON report for MiB-only keys, binary conversion, and headroom math.
    public static func validateBenchJSONReport(_ json: String) -> [MemoryContractViolation] {
        var scanState = JSONScanState()
        for (index, rawLine) in json.split(
            separator: "\n",
            omittingEmptySubsequences: false
        ).enumerated() {
            scanState.process(rawLine: rawLine, lineNumber: index + 1)
        }
        if !scanState.sawTopLevelMemoryUnit {
            scanState.violations.append(.missingBinaryMemoryUnitDeclaration)
        }
        validateBenchJSONMath(fields: scanState.topLevelFields, violations: &scanState.violations)
        return scanState.violations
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
        let peakBytes = parseUInt64Field("peak_bytes", fields: fields, violations: &violations)
        let names = [
            "peak_mib", "cap_mib", "kernel_limit_mib",
            "cap_headroom_mib", "jetsam_headroom_mib",
        ]
        var doubles: [Double] = []
        for name in names {
            if let value = parseDoubleField(name, fields: fields, violations: &violations) {
                doubles.append(value)
            }
        }
        guard let peakBytes, doubles.count == names.count else {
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

    private static func parseDoubleField(
        _ name: String,
        fields: [String: (value: String, line: Int)],
        violations: inout [MemoryContractViolation]
    ) -> Double? {
        guard let entry = fields[name] else {
            violations.append(.missingRequiredField(field: name))
            return nil
        }
        guard let value = Double(entry.value), value.isFinite else {
            violations.append(
                .invalidMemoryMetricValue(key: name, rawValue: entry.value, line: entry.line)
            )
            return nil
        }
        return value
    }

    private static func parseUInt64Field(
        _ name: String,
        fields: [String: (value: String, line: Int)],
        violations: inout [MemoryContractViolation]
    ) -> UInt64? {
        guard let entry = fields[name] else {
            violations.append(.missingRequiredField(field: name))
            return nil
        }
        guard let parsed = UInt64(entry.value) else {
            violations.append(
                .invalidMemoryMetricValue(key: name, rawValue: entry.value, line: entry.line)
            )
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
        if !expected.isFinite || abs(actual - expected) > headroomRoundingToleranceMiB {
            let expectedText = expected.isFinite ? MiB(expected).formatted() : String(expected)
            violations.append(
                .mixedUnitHeadroomArithmetic(
                    field: field,
                    expectedMiB: expectedText,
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

private struct JSONScanState {
    var braceDepth = 0
    var sawTopLevelMemoryUnit = false
    var topLevelFields: [String: (value: String, line: Int)] = [:]
    var violations: [MemoryContractViolation] = []

    mutating func process(rawLine: Substring, lineNumber: Int) {
        var cursor = rawLine.startIndex
        while cursor < rawLine.endIndex {
            let character = rawLine[cursor]
            if character == "{" {
                braceDepth += 1
                cursor = rawLine.index(after: cursor)
            } else if character == "}" {
                braceDepth = max(0, braceDepth - 1)
                cursor = rawLine.index(after: cursor)
            } else if character == "\"" {
                cursor = consumeKeyOrString(in: rawLine, from: cursor, lineNumber: lineNumber)
            } else {
                cursor = rawLine.index(after: cursor)
            }
        }
    }

    private mutating func consumeKeyOrString(
        in line: Substring,
        from start: String.Index,
        lineNumber: Int
    ) -> String.Index {
        guard let (token, afterToken) = MemoryContractLexer.scanJSONString(in: line, from: start)
        else {
            return line.endIndex
        }
        let afterSpace = MemoryContractLexer.skipWhitespace(in: line, from: afterToken)
        guard afterSpace < line.endIndex, line[afterSpace] == ":" else {
            return afterToken
        }
        let valStart = MemoryContractLexer.skipWhitespace(
            in: line,
            from: line.index(after: afterSpace)
        )
        let (scalar, nextCursor) = MemoryContractLexer.scanJSONValue(
            in: line,
            from: valStart,
            braceDepth: &braceDepth
        )
        recordPair(key: token, value: scalar, depth: braceDepth, lineNumber: lineNumber)
        return nextCursor
    }

    private mutating func recordPair(
        key: String,
        value: String?,
        depth: Int,
        lineNumber: Int
    ) {
        if MemoryContractValidator.isAmbiguousDecimalMBKey(key) {
            violations.append(.ambiguousDecimalMBKey(key: key, line: lineNumber))
        }
        if key == "memory_unit", let scalar = value {
            if depth == 1 {
                sawTopLevelMemoryUnit = true
            }
            if scalar != ProfileMemoryBudget.binaryMemoryUnit {
                violations.append(.nonBinaryMemoryUnit(actual: scalar, line: lineNumber))
            }
        }
        guard depth == 1, let scalar = value else { return }
        if topLevelFields[key] != nil {
            violations.append(
                .invalidMemoryMetricValue(key: key, rawValue: "duplicate", line: lineNumber)
            )
            return
        }
        topLevelFields[key] = (value: scalar, line: lineNumber)
    }
}

private struct PendingBlockCap {
    let profile: ModelProfileKind
    let key: String
    let indent: Int
    let lineNumber: Int
    var sawValue = false
}

private struct YAMLScanState {
    var sawMemoryUnit = false
    var activeProfile: ModelProfileKind?
    var profileIndent: Int?
    var pendingCap: PendingBlockCap?
    var seenProfiles: Set<ModelProfileKind> = []
    var violations: [MemoryContractViolation] = []

    mutating func process(rawLine: Substring, lineNumber: Int) {
        let content = MemoryContractLexer.stripYAMLComment(rawLine)
        let trimmed = MemoryContractLexer.trimASCIIWhitespace(content)
        guard !trimmed.isEmpty else { return }

        let indent = content.prefix { $0 == " " }.count
        closeEndedScopes(atIndent: indent)
        for pair in MemoryContractLexer.extractYAMLKeyValuePairs(from: trimmed) {
            inspectPair(pair, indent: indent, lineNumber: lineNumber)
        }
    }

    mutating func finalize() {
        closePendingBlockCap()
        if !sawMemoryUnit {
            violations.append(.missingBinaryMemoryUnitDeclaration)
        }
        if seenProfiles.isEmpty {
            violations.append(.missingRequiredField(field: "profiles"))
        }
    }

    private mutating func closeEndedScopes(atIndent indent: Int) {
        if let pending = pendingCap, indent <= pending.indent {
            closePendingBlockCap()
        }
        if let currentIndent = profileIndent, indent <= currentIndent {
            activeProfile = nil
            profileIndent = nil
        }
    }

    private mutating func closePendingBlockCap() {
        if let pending = pendingCap, !pending.sawValue {
            violations.append(
                .invalidMemoryMetricValue(
                    key: pending.key,
                    rawValue: "",
                    line: pending.lineNumber
                )
            )
        }
        pendingCap = nil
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
            recordMemoryUnit(pair, indent: indent, lineNumber: lineNumber)
        }
        if let matchedProfile = ModelProfileKind(rawValue: pair.key) {
            enterProfileScope(matchedProfile, pair: pair, indent: indent, lineNumber: lineNumber)
            return
        }
        if recordPendingCapValue(pair, indent: indent, lineNumber: lineNumber) {
            return
        }
        if let profile = pair.explicitProfile ?? activeProfile {
            validateProfileCapEntry(pair, profile: profile, indent: indent, lineNumber: lineNumber)
        }
    }

    private mutating func recordMemoryUnit(
        _ pair: YAMLKeyValuePair,
        indent: Int,
        lineNumber: Int
    ) {
        if indent == 0 && !pair.isFlowEntry {
            sawMemoryUnit = true
        }
        if pair.value != ProfileMemoryBudget.binaryMemoryUnit {
            violations.append(.nonBinaryMemoryUnit(actual: pair.value, line: lineNumber))
        }
    }

    private mutating func recordPendingCapValue(
        _ pair: YAMLKeyValuePair,
        indent: Int,
        lineNumber: Int
    ) -> Bool {
        guard var pending = pendingCap, indent > pending.indent, pair.key == "value" else {
            return false
        }
        pending.sawValue = true
        pendingCap = pending
        validateCapScalar(
            key: pending.key,
            rawValue: pair.value,
            profile: pending.profile,
            lineNumber: lineNumber
        )
        return true
    }

    private mutating func enterProfileScope(
        _ profile: ModelProfileKind,
        pair: YAMLKeyValuePair,
        indent: Int,
        lineNumber: Int
    ) {
        if pair.value.isEmpty && !pair.isFlowEntry {
            activeProfile = profile
            profileIndent = indent
            seenProfiles.insert(profile)
            return
        }
        if pair.isFlowMapping {
            seenProfiles.insert(profile)
            return
        }
        violations.append(
            .invalidMemoryMetricValue(key: pair.key, rawValue: pair.value, line: lineNumber)
        )
    }

    private mutating func validateProfileCapEntry(
        _ pair: YAMLKeyValuePair,
        profile: ModelProfileKind,
        indent: Int,
        lineNumber: Int
    ) {
        let effectiveKey = pair.parentCapKey ?? pair.key
        guard standardCapLimit(for: effectiveKey, profile: profile) != nil else { return }
        if pair.parentCapKey == nil && pair.value.isEmpty {
            pendingCap = PendingBlockCap(
                profile: profile,
                key: effectiveKey,
                indent: indent,
                lineNumber: lineNumber
            )
            return
        }
        if pair.parentCapKey == nil && pair.isFlowMapping {
            if !pair.hasNestedFlowValue {
                violations.append(
                    .invalidMemoryMetricValue(
                        key: effectiveKey, rawValue: pair.value, line: lineNumber)
                )
            }
            return
        }
        validateCapScalar(
            key: effectiveKey,
            rawValue: pair.value,
            profile: profile,
            lineNumber: lineNumber
        )
    }

    private mutating func validateCapScalar(
        key: String,
        rawValue: String,
        profile: ModelProfileKind,
        lineNumber: Int
    ) {
        guard let limit = standardCapLimit(for: key, profile: profile) else {
            return
        }
        guard let numeric = Double(rawValue), numeric.isFinite, numeric > 0.0 else {
            violations.append(
                .invalidMemoryMetricValue(key: key, rawValue: rawValue, line: lineNumber)
            )
            return
        }
        if numeric > limit {
            violations.append(
                .capExceedsStandardR1Limit(
                    profile: profile,
                    key: key,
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
    let hasNestedFlowValue: Bool
    let isFlowMapping: Bool
    let isFlowEntry: Bool
    let explicitProfile: ModelProfileKind?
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
        let isFlow = rawVal.hasPrefix("{") && rawVal.hasSuffix("}")
        let flowPairs =
            isFlow
            ? extractFlowPairs(
                from: rawVal,
                parentKey: key,
                explicitProfile: ModelProfileKind(rawValue: key)
            )
            : []
        let hasFlowValue = flowPairs.contains { $0.parentCapKey == key && $0.key == "value" }
        let topPair = YAMLKeyValuePair(
            key: key,
            value: unquote(rawVal),
            parentCapKey: nil,
            hasNestedFlowValue: hasFlowValue,
            isFlowMapping: isFlow,
            isFlowEntry: false,
            explicitProfile: nil
        )
        return [topPair] + flowPairs
    }

    static func containsStandaloneDecimalMBToken(_ line: Substring) -> Bool {
        let chars = Array(line)
        guard chars.count >= 2 else { return false }
        for idx in 0..<(chars.count - 1) {
            let isM = chars[idx] == "M" || chars[idx] == "m"
            let isB = chars[idx + 1] == "B" || chars[idx + 1] == "b"
            guard isM && isB else { continue }
            let prevIsLetter = idx > 0 && isASCIILetter(chars[idx - 1])
            let nextIsAlphaNum = (idx + 2) < chars.count && isASCIIAlphaNumeric(chars[idx + 2])
            if !prevIsLetter && !nextIsAlphaNum {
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
            let isCommentStart =
                quoteChar == nil && character == "#"
                && (prev == nil || prev.map(isWhitespace) == true)
            if let activeQuote = quoteChar, character == activeQuote && prev != "\\" {
                quoteChar = nil
            } else if quoteChar == nil && isQuoteOpener(character, precededBy: prev) {
                quoteChar = character
            } else if isCommentStart {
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

    static func scanJSONString(
        in line: Substring,
        from start: String.Index
    ) -> (String, String.Index)? {
        guard start < line.endIndex, line[start] == "\"" else { return nil }
        var idx = line.index(after: start)
        var escaped = false
        while idx < line.endIndex {
            let character = line[idx]
            if escaped {
                escaped = false
            } else if character == "\\" {
                escaped = true
            } else if character == "\"" {
                let text = String(line[line.index(after: start)..<idx])
                return (text, line.index(after: idx))
            }
            idx = line.index(after: idx)
        }
        return nil
    }

    static func scanJSONValue(
        in line: Substring,
        from start: String.Index,
        braceDepth: inout Int
    ) -> (String?, String.Index) {
        guard start < line.endIndex else { return (nil, start) }
        let first = line[start]
        if first == "{" {
            braceDepth += 1
            return (nil, line.index(after: start))
        }
        if first == "[" {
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

    static func skipWhitespace(
        in line: Substring,
        from start: String.Index
    ) -> String.Index {
        var idx = start
        while idx < line.endIndex && isWhitespace(line[idx]) {
            idx = line.index(after: idx)
        }
        return idx
    }

    private static func extractFlowPairs(
        from rawFlow: String,
        parentKey: String,
        explicitProfile: ModelProfileKind?
    ) -> [YAMLKeyValuePair] {
        var result: [YAMLKeyValuePair] = []
        let inner = String(rawFlow.dropFirst().dropLast())
        for segment in splitTopLevelFlowSegments(inner) {
            result += parseFlowSegment(
                segment,
                parentKey: parentKey,
                explicitProfile: explicitProfile
            )
        }
        return result
    }

    private static func parseFlowSegment(
        _ segment: String,
        parentKey: String,
        explicitProfile: ModelProfileKind?
    ) -> [YAMLKeyValuePair] {
        let trimmed = trimASCIIWhitespace(segment)
        guard let colon = trimmed.firstIndex(of: ":") else { return [] }
        let nestedKey = unquote(trimASCIIWhitespace(trimmed[..<colon]))
        guard isValidYAMLKeyToken(nestedKey) else { return [] }
        let rawVal = trimASCIIWhitespace(trimmed[trimmed.index(after: colon)...])
        let isFlow = rawVal.hasPrefix("{") && rawVal.hasSuffix("}")
        let nestedProfile = ModelProfileKind(rawValue: nestedKey) ?? explicitProfile
        let nestedFlow =
            isFlow
            ? extractFlowPairs(
                from: rawVal,
                parentKey: nestedKey,
                explicitProfile: nestedProfile
            )
            : []
        let hasNestedValue = nestedFlow.contains {
            $0.parentCapKey == nestedKey && $0.key == "value"
        }
        let pair = YAMLKeyValuePair(
            key: nestedKey,
            value: unquote(rawVal),
            parentCapKey: nestedKey == "value" ? parentKey : nil,
            hasNestedFlowValue: hasNestedValue,
            isFlowMapping: isFlow,
            isFlowEntry: true,
            explicitProfile: explicitProfile
        )
        return [pair] + nestedFlow
    }

    private static func splitTopLevelFlowSegments(_ text: String) -> [String] {
        var segments: [String] = []
        var current = ""
        var braceDepth = 0
        var quoteChar: Character?
        var prev: Character?
        for character in text {
            let isClosingQuote =
                quoteChar != nil && character == quoteChar
                && !(quoteChar == "\"" && prev == "\\")
            if isClosingQuote {
                quoteChar = nil
                current.append(character)
            } else if quoteChar != nil {
                current.append(character)
            } else if isQuoteOpener(character, precededBy: prev) {
                quoteChar = character
                current.append(character)
            } else if character == "," && braceDepth == 0 {
                segments.append(current)
                current = ""
            } else {
                braceDepth += character == "{" ? 1 : (character == "}" ? -min(1, braceDepth) : 0)
                current.append(character)
            }
            prev = character
        }
        if !current.isEmpty { segments.append(current) }
        return segments
    }

    private static func isQuoteOpener(_ character: Character, precededBy prev: Character?) -> Bool {
        guard character == "\"" || character == "'" else { return false }
        guard let prev else { return true }
        return isWhitespace(prev) || prev == ":" || prev == "," || prev == "[" || prev == "{"
    }

    private static func isValidYAMLKeyToken(_ key: String) -> Bool {
        !key.isEmpty
            && key.allSatisfy {
                isASCIIAlphaNumeric($0) || $0 == "_" || $0 == "-" || $0 == "."
            }
    }

    private static func isASCIILetter(_ character: Character) -> Bool {
        character.isASCII && character.isLetter
    }

    private static func isASCIIAlphaNumeric(_ character: Character) -> Bool {
        character.isASCII && (character.isLetter || character.isNumber)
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
