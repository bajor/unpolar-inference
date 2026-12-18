/// Exact binary megabyte value (`1 MiB = 1,048,576 bytes`, ADR-0072).
public struct MiB: Equatable, Hashable, Comparable, Sendable {
    public static let bytesPerMiB: UInt64 = 1_048_576
    public static let bytesPerMiBDouble: Double = 1_048_576.0
    public static let maxFormatDecimalPlaces = 6
    private static let maxExactScaledMagnitude = Double(Int64.max / 2)

    public let rawValue: Double

    public init(_ value: Double) {
        precondition(value.isFinite, "MiB value must be finite")
        self.rawValue = value
    }

    public init(bytes: UInt64) {
        self.rawValue = Double(bytes) / Self.bytesPerMiBDouble
    }

    public init(exactMiB: UInt64) {
        self.rawValue = Double(exactMiB)
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public static func + (lhs: Self, rhs: Self) -> Self {
        Self(lhs.rawValue + rhs.rawValue)
    }

    public static func - (lhs: Self, rhs: Self) -> Self {
        Self(lhs.rawValue - rhs.rawValue)
    }

    /// Formats the binary-MiB value with fixed decimal precision using only the Swift stdlib.
    public func formatted(decimalPlaces: Int = 2) -> String {
        precondition(
            (0...Self.maxFormatDecimalPlaces).contains(decimalPlaces),
            "decimalPlaces must be in 0...6"
        )
        var factor = 1.0
        for _ in 0..<decimalPlaces {
            factor *= 10.0
        }
        let scaled = (rawValue * factor).rounded()
        guard scaled.isFinite, abs(scaled) < Self.maxExactScaledMagnitude else {
            return String(rawValue)
        }
        let isNegative = scaled < 0
        let magnitude = Int64(isNegative ? -scaled : scaled)
        let intFactor = Int64(factor)
        let whole = magnitude / intFactor
        let sign = isNegative ? "-" : ""
        if decimalPlaces == 0 {
            return "\(sign)\(whole)"
        }
        let frac = String(magnitude % intFactor)
        let padding = String(repeating: "0", count: max(0, decimalPlaces - frac.count))
        return "\(sign)\(whole).\(padding)\(frac)"
    }
}

extension MiB: CustomStringConvertible {
    public var description: String {
        "\(formatted()) MiB"
    }
}

/// Output format for `decisions check` and `bench report` MiB reports.
public enum MemoryReportFormat: String, Equatable, Hashable, Sendable {
    case json
    case markdown
}

/// Standardized R1 binary-MiB caps and kernel limits for a DecisionKit profile (`ADR-0072`).
public struct ProfileMemoryBudget: Equatable, Hashable, Sendable {
    public static let binaryMemoryUnit = "MiB"
    public static let standardResultCacheBytes: UInt64 = 2 * MiB.bytesPerMiB
    public static let maxRepresentableMiB: UInt64 = UInt64.max / MiB.bytesPerMiB

    public let profile: ModelProfileKind
    public let peakFootprintCapMiB: UInt64
    public let kernelLimitMiB: MiB
    public let realLoadQualificationPeakMaxMiB: UInt64?
    public let modelArtifactCapMiB: UInt64

    public init(
        profile: ModelProfileKind,
        peakFootprintCapMiB: UInt64,
        kernelLimitMiB: MiB,
        realLoadQualificationPeakMaxMiB: UInt64?,
        modelArtifactCapMiB: UInt64
    ) {
        precondition(
            peakFootprintCapMiB > 0 && peakFootprintCapMiB <= Self.maxRepresentableMiB,
            "peakFootprintCapMiB must be positive and representable in bytes"
        )
        precondition(
            modelArtifactCapMiB > 0 && modelArtifactCapMiB <= Self.maxRepresentableMiB,
            "modelArtifactCapMiB must be positive and representable in bytes"
        )
        precondition(kernelLimitMiB.rawValue > 0.0, "kernelLimitMiB must be positive")
        self.profile = profile
        self.peakFootprintCapMiB = peakFootprintCapMiB
        self.kernelLimitMiB = kernelLimitMiB
        self.realLoadQualificationPeakMaxMiB = realLoadQualificationPeakMaxMiB
        self.modelArtifactCapMiB = modelArtifactCapMiB
    }

    /// Authoritative YAML cap key derived from `profile` so mismatched keys are unconstructable.
    public var peakFootprintCapKey: String {
        switch profile {
        case .iosDecision:
            return "peak_handler_footprint_mib"
        case .macosDecision:
            return "peak_service_footprint_mib"
        }
    }

    public var peakFootprintCapBytes: UInt64 {
        peakFootprintCapMiB * MiB.bytesPerMiB
    }

    public var modelArtifactCapBytes: UInt64 {
        modelArtifactCapMiB * MiB.bytesPerMiB
    }

    public var peakFootprintCap: MiB {
        MiB(exactMiB: peakFootprintCapMiB)
    }

    public var realLoadQualificationPeakMax: MiB? {
        realLoadQualificationPeakMaxMiB.map { MiB(exactMiB: $0) }
    }

    public static let iosDecision = ProfileMemoryBudget(
        profile: .iosDecision,
        peakFootprintCapMiB: 124,
        kernelLimitMiB: MiB(180.0),
        realLoadQualificationPeakMaxMiB: 115,
        modelArtifactCapMiB: 572
    )

    public static let macosDecision = ProfileMemoryBudget(
        profile: .macosDecision,
        peakFootprintCapMiB: 730,
        kernelLimitMiB: MiB(1000.0),
        realLoadQualificationPeakMaxMiB: nil,
        modelArtifactCapMiB: 858
    )

    public static func defaultR1(for profile: ModelProfileKind) -> ProfileMemoryBudget {
        switch profile {
        case .iosDecision:
            return .iosDecision
        case .macosDecision:
            return .macosDecision
        }
    }

    /// Canonical `contract/profiles.yaml` binary-MiB key/value pairs for this profile.
    public func canonicalProfileSchemaFields() -> [(key: String, value: String)] {
        var fields: [(key: String, value: String)] = [
            ("model_artifact_mib", String(modelArtifactCapMiB)),
            (peakFootprintCapKey, String(peakFootprintCapMiB)),
            ("kernel_limit_mib", kernelLimitMiB.formatted(decimalPlaces: 1)),
        ]
        if let realLoadMax = realLoadQualificationPeakMaxMiB {
            fields.append(("real_load_qualification_peak_max_mib", String(realLoadMax)))
        }
        return fields
    }

    /// Renders canonical `contract/profiles.yaml` memory keys for all R1 profiles.
    public static func canonicalProfilesYAMLFragment() -> String {
        var lines = [
            "memory_unit: \(binaryMemoryUnit)",
            "profiles:",
        ]
        for profile in ModelProfileKind.allCases {
            let budget = defaultR1(for: profile)
            lines.append("  \(profile.rawValue):")
            for field in budget.canonicalProfileSchemaFields() {
                lines.append("    \(field.key): \(field.value)")
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }
}

/// Explicit binary-MiB memory budget and headroom evaluation (`ADR-0072`).
public struct MemoryBudgetReport: Equatable, Hashable, Sendable {
    public let profile: ModelProfileKind
    public let peakBytes: UInt64
    public let peakMiB: MiB
    public let capMiB: MiB
    public let kernelLimitMiB: MiB
    public let capHeadroomMiB: MiB
    public let jetsamHeadroomMiB: MiB
    public let realLoadQualificationPeakMaxMiB: MiB?

    public init(
        profile: ModelProfileKind,
        peakBytes: UInt64,
        capMiB: MiB,
        kernelLimitMiB: MiB,
        realLoadQualificationPeakMaxMiB: MiB? = nil
    ) {
        let peak = MiB(bytes: peakBytes)
        self.profile = profile
        self.peakBytes = peakBytes
        self.peakMiB = peak
        self.capMiB = capMiB
        self.kernelLimitMiB = kernelLimitMiB
        self.capHeadroomMiB = capMiB - peak
        self.jetsamHeadroomMiB = kernelLimitMiB - peak
        self.realLoadQualificationPeakMaxMiB = realLoadQualificationPeakMaxMiB
    }

    public init(peakBytes: UInt64, budget: ProfileMemoryBudget) {
        self.init(
            profile: budget.profile,
            peakBytes: peakBytes,
            capMiB: budget.peakFootprintCap,
            kernelLimitMiB: budget.kernelLimitMiB,
            realLoadQualificationPeakMaxMiB: budget.realLoadQualificationPeakMax
        )
    }

    /// Returns a report adding a steady byte allocation, or `nil` on `UInt64` overflow.
    public func addingAllocationBytes(_ additionalBytes: UInt64) -> MemoryBudgetReport? {
        let (totalBytes, overflow) = peakBytes.addingReportingOverflow(additionalBytes)
        guard !overflow else { return nil }
        return MemoryBudgetReport(
            profile: profile,
            peakBytes: totalBytes,
            capMiB: capMiB,
            kernelLimitMiB: kernelLimitMiB,
            realLoadQualificationPeakMaxMiB: realLoadQualificationPeakMaxMiB
        )
    }

    /// True when peak `phys_footprint` stays at or under `cap_mib` (`cap_headroom_mib >= 0`).
    public var isCapCompliant: Bool {
        capHeadroomMiB.rawValue >= 0.0
    }

    /// True when peak `phys_footprint` stays strictly below `kernel_limit_mib`.
    public var isWithinKernelLimit: Bool {
        jetsamHeadroomMiB.rawValue > 0.0
    }

    /// True when peak stays under both the product cap and optional real-load ceiling.
    public var isRealLoadQualificationCompliant: Bool {
        guard let maxMiB = realLoadQualificationPeakMaxMiB else {
            return isCapCompliant
        }
        return peakMiB < maxMiB && isCapCompliant
    }

    /// Renders a strictly binary-MiB JSON report for `decisions check` and `bench/`.
    public func renderJSON() -> String {
        var entries: [String] = [
            "\"memory_unit\": \"\(ProfileMemoryBudget.binaryMemoryUnit)\"",
            "\"profile\": \"\(profile.rawValue)\"",
            "\"peak_bytes\": \(peakBytes)",
            "\"peak_mib\": \(peakMiB.formatted())",
            "\"cap_mib\": \(capMiB.formatted())",
            "\"kernel_limit_mib\": \(kernelLimitMiB.formatted())",
            "\"cap_headroom_mib\": \(capHeadroomMiB.formatted())",
            "\"jetsam_headroom_mib\": \(jetsamHeadroomMiB.formatted())",
            "\"cap_compliant\": \(isCapCompliant ? "true" : "false")",
        ]
        if let realLoadMax = realLoadQualificationPeakMaxMiB {
            entries.append(
                "\"real_load_qualification_peak_max_mib\": \(realLoadMax.formatted())"
            )
            entries.append(
                "\"real_load_qualification_compliant\": "
                    + "\(isRealLoadQualificationCompliant ? "true" : "false")"
            )
        }
        return "{\n  " + entries.joined(separator: ",\n  ") + "\n}"
    }

    /// Renders a strictly binary-MiB Markdown table without a trailing newline.
    public static func renderMarkdownTable(_ reports: [MemoryBudgetReport]) -> String {
        let header =
            "| Profile | Peak (MiB) | Cap (MiB) | Cap Headroom (MiB) "
            + "| Kernel Limit (MiB) | Jetsam Headroom (MiB) | Compliant |"
        let divider = "| --- | ---: | ---: | ---: | ---: | ---: | --- |"
        let rows = reports.map { report in
            let status = report.isCapCompliant ? "PASS" : "FAIL"
            return "| \(report.profile.rawValue) | \(report.peakMiB.formatted()) "
                + "| \(report.capMiB.formatted()) | \(report.capHeadroomMiB.formatted()) "
                + "| \(report.kernelLimitMiB.formatted()) "
                + "| \(report.jetsamHeadroomMiB.formatted()) | \(status) |"
        }
        return ([header, divider] + rows).joined(separator: "\n")
    }
}

/// Pure result of executing the shared MiB memory report command (`PURE-01`).
public struct MemoryReportCommandResult: Equatable, Hashable, Sendable {
    public let exitCode: Int32
    public let stdout: String?
    public let stderr: String?

    public init(exitCode: Int32, stdout: String? = nil, stderr: String? = nil) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }
}

/// Shared pure argument parser and MiB report renderer for `decisions check` and `bench report`.
public enum MemoryReportCommand: Sendable {
    public static func execute(
        arguments: [String],
        usage: String
    ) -> MemoryReportCommandResult {
        switch parseOptions(arguments, usage: usage) {
        case .failure(let message):
            return MemoryReportCommandResult(exitCode: 2, stderr: message)
        case .success(let parsed):
            return evaluate(parsed)
        }
    }

    private struct ParsedOptions {
        let profile: ModelProfileKind
        let peakBytes: UInt64
        let cacheBytes: UInt64
        let format: MemoryReportFormat
    }

    private enum ParseOutcome {
        case success(ParsedOptions)
        case failure(String)
    }

    private static func evaluate(_ options: ParsedOptions) -> MemoryReportCommandResult {
        let baseReport = MemoryBudgetReport(
            peakBytes: options.peakBytes,
            budget: ProfileMemoryBudget.defaultR1(for: options.profile)
        )
        let finalReport: MemoryBudgetReport
        if options.cacheBytes > 0 {
            guard let combined = baseReport.addingAllocationBytes(options.cacheBytes) else {
                return MemoryReportCommandResult(
                    exitCode: 2,
                    stderr: "Byte sum overflows UInt64 (--peak-bytes + --cache-bytes)"
                )
            }
            finalReport = combined
        } else {
            finalReport = baseReport
        }
        let output =
            options.format == .markdown
            ? MemoryBudgetReport.renderMarkdownTable([finalReport])
            : finalReport.renderJSON()
        return MemoryReportCommandResult(
            exitCode: finalReport.isCapCompliant ? 0 : 1,
            stdout: output
        )
    }

    private static func parseOptions(_ args: [String], usage: String) -> ParseOutcome {
        var flags: [String: String] = [:]
        var index = 0
        while index < args.count {
            let flag = args[index]
            guard isKnownFlag(flag) else {
                return .failure("Unknown argument '\(flag)'. \(usage)")
            }
            guard index + 1 < args.count else {
                return .failure("Missing value for '\(flag)'. \(usage)")
            }
            guard flags[flag] == nil else {
                return .failure("Duplicate flag '\(flag)'. \(usage)")
            }
            flags[flag] = args[index + 1]
            index += 2
        }
        return decodeOptions(flags, usage: usage)
    }

    private static func decodeOptions(_ flags: [String: String], usage: String) -> ParseOutcome {
        guard let profileRaw = flags["--profile"],
            let profile = ModelProfileKind(rawValue: profileRaw),
            let peakRaw = flags["--peak-bytes"],
            let peakBytes = UInt64(peakRaw)
        else {
            return .failure(usage)
        }
        let cacheBytes: UInt64
        if let rawCache = flags["--cache-bytes"] {
            guard let parsed = UInt64(rawCache) else {
                return .failure("Invalid --cache-bytes value '\(rawCache)'")
            }
            cacheBytes = parsed
        } else {
            cacheBytes = 0
        }
        let formatRaw = flags["--format"] ?? MemoryReportFormat.json.rawValue
        guard let format = MemoryReportFormat(rawValue: formatRaw) else {
            return .failure("Unsupported --format '\(formatRaw)'. Expected: json or markdown")
        }
        return .success(
            ParsedOptions(
                profile: profile,
                peakBytes: peakBytes,
                cacheBytes: cacheBytes,
                format: format
            )
        )
    }

    private static func isKnownFlag(_ flag: String) -> Bool {
        flag == "--profile" || flag == "--peak-bytes" || flag == "--cache-bytes"
            || flag == "--format"
    }
}
