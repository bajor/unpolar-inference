import DecisionContract
import Foundation

/// Per-post telemetry captured inside `SafariWebExtensionHandler` during `078p` real-load runs.
public struct IOSRealLoadItemTelemetry: Codable, Equatable, Hashable, Sendable {
    public let itemIndex: Int
    public let stateKey: String
    public let filterCount: Int
    public let physFootprintBytes: UInt64
    public let physFootprintMiB: Double
    public let physFootprintPeakBytes: UInt64
    public let physFootprintPeakMiB: Double
    public let ruMajfltDelta: UInt64
    public let taskPageinsDelta: UInt64
    public let prefillMS: Double
    public let perQuestionMS: [Double]
    public let itemTotalMS: Double
    public let stateReuseHits: Int
    public let allFinite: Bool

    enum CodingKeys: String, CodingKey {
        case itemIndex = "item_index"
        case stateKey = "state_key"
        case filterCount = "filter_count"
        case physFootprintBytes = "phys_footprint_bytes"
        case physFootprintMiB = "phys_footprint_mib"
        case physFootprintPeakBytes = "phys_footprint_peak_bytes"
        case physFootprintPeakMiB = "phys_footprint_peak_mib"
        case ruMajfltDelta = "ru_majflt_delta"
        case taskPageinsDelta = "task_pageins_delta"
        case prefillMS = "prefill_ms"
        case perQuestionMS = "per_question_ms"
        case itemTotalMS = "item_total_ms"
        case stateReuseHits = "state_reuse_hits"
        case allFinite = "all_finite"
    }

    public init(
        itemIndex: Int,
        stateKey: String,
        filterCount: Int,
        physFootprintBytes: UInt64,
        physFootprintMiB: Double,
        physFootprintPeakBytes: UInt64,
        physFootprintPeakMiB: Double,
        ruMajfltDelta: UInt64,
        taskPageinsDelta: UInt64,
        prefillMS: Double,
        perQuestionMS: [Double],
        itemTotalMS: Double,
        stateReuseHits: Int,
        allFinite: Bool
    ) {
        self.itemIndex = itemIndex
        self.stateKey = stateKey
        self.filterCount = filterCount
        self.physFootprintBytes = physFootprintBytes
        self.physFootprintMiB = physFootprintMiB
        self.physFootprintPeakBytes = physFootprintPeakBytes
        self.physFootprintPeakMiB = physFootprintPeakMiB
        self.ruMajfltDelta = ruMajfltDelta
        self.taskPageinsDelta = taskPageinsDelta
        self.prefillMS = prefillMS
        self.perQuestionMS = perQuestionMS
        self.itemTotalMS = itemTotalMS
        self.stateReuseHits = stateReuseHits
        self.allFinite = allFinite
    }
}

/// Crash-log and in-flight marker audit paired with one `078p` real-load session.
public struct IOSRealLoadCrashLogAudit: Codable, Equatable, Hashable, Sendable {
    public let jetsamKills: Int
    public let unmatchedTerminations: Int
    public let inFlightMarkerCleared: Bool
    public let preRunLogCount: Int
    public let postRunLogCount: Int
    public let newCrashLogs: [String]

    enum CodingKeys: String, CodingKey {
        case jetsamKills = "jetsam_kills"
        case unmatchedTerminations = "unmatched_terminations"
        case inFlightMarkerCleared = "in_flight_marker_cleared"
        case preRunLogCount = "pre_run_log_count"
        case postRunLogCount = "post_run_log_count"
        case newCrashLogs = "new_crash_logs"
    }

    public init(
        jetsamKills: Int,
        unmatchedTerminations: Int,
        inFlightMarkerCleared: Bool,
        preRunLogCount: Int,
        postRunLogCount: Int,
        newCrashLogs: [String]
    ) {
        self.jetsamKills = jetsamKills
        self.unmatchedTerminations = unmatchedTerminations
        self.inFlightMarkerCleared = inFlightMarkerCleared
        self.preRunLogCount = preRunLogCount
        self.postRunLogCount = postRunLogCount
        self.newCrashLogs = newCrashLogs
    }
}

/// Raw session telemetry input produced by the `078p` iOS real-load harness.
public struct IOSRealLoadSessionTelemetry: Codable, Equatable, Hashable, Sendable {
    public let schema: Int
    public let measuredAtUTC: String
    public let profile: String
    public let processRole: QualificationProcessRole
    public let deviceClass: String
    public let hardwareModel: String
    public let marketingName: String
    public let deviceRAMGiB: Int
    public let osVersion: String
    public let osBuild: String
    public let pid: Int32
    public let memoryUnit: String
    public let capMiB: Double
    public let kernelLimitMiB: Double
    public let safariTabsOpen: Int
    public let postCount: Int
    public let minFilterCount: Int
    public let maxFilterCount: Int
    public let idleBaselineBytes: UInt64
    public let afterLoadBytes: UInt64
    public let physFootprintPeakBytes: UInt64
    public let physFootprintPeakMiB: Double
    public let afterUnloadBytes: UInt64
    public let loadMS: Double
    public let ruMajfltDelta: UInt64?
    public let taskPageinsDelta: UInt64?
    public let duringPostsRuMajfltDelta: UInt64?
    public let duringPostsTaskPageinsDelta: UInt64?
    public let prefillP50MS: Double?
    public let prefillP95MS: Double?
    public let perQuestionP50MS: Double?
    public let perQuestionP95MS: Double?
    public let crashLogAudit: IOSRealLoadCrashLogAudit
    public let items: [IOSRealLoadItemTelemetry]

    enum CodingKeys: String, CodingKey {
        case schema
        case measuredAtUTC = "measured_at_utc"
        case profile
        case processRole = "process_role"
        case deviceClass = "device_class"
        case hardwareModel = "hardware_model"
        case marketingName = "marketing_name"
        case deviceRAMGiB = "device_ram_gib"
        case osVersion = "os_version"
        case osBuild = "os_build"
        case pid
        case memoryUnit = "memory_unit"
        case capMiB = "cap_mib"
        case kernelLimitMiB = "kernel_limit_mib"
        case safariTabsOpen = "safari_tabs_open"
        case postCount = "post_count"
        case minFilterCount = "min_filter_count"
        case maxFilterCount = "max_filter_count"
        case idleBaselineBytes = "idle_baseline_bytes"
        case afterLoadBytes = "after_load_bytes"
        case physFootprintPeakBytes = "phys_footprint_peak_bytes"
        case physFootprintPeakMiB = "phys_footprint_peak_mib"
        case afterUnloadBytes = "after_unload_bytes"
        case loadMS = "load_ms"
        case ruMajfltDelta = "ru_majflt_delta"
        case taskPageinsDelta = "task_pageins_delta"
        case duringPostsRuMajfltDelta = "during_posts_ru_majflt_delta"
        case duringPostsTaskPageinsDelta = "during_posts_task_pageins_delta"
        case prefillP50MS = "prefill_p50_ms"
        case prefillP95MS = "prefill_p95_ms"
        case perQuestionP50MS = "per_question_p50_ms"
        case perQuestionP95MS = "per_question_p95_ms"
        case crashLogAudit = "crash_log_audit"
        case items
    }

    public init(
        schema: Int = 1,
        measuredAtUTC: String,
        profile: String = ModelProfileKind.iosDecision.rawValue,
        processRole: QualificationProcessRole = .safariWebExtensionHandler,
        deviceClass: String = "floor-mobile",
        hardwareModel: String,
        marketingName: String,
        deviceRAMGiB: Int,
        osVersion: String,
        osBuild: String,
        pid: Int32,
        memoryUnit: String = ProfileMemoryBudget.binaryMemoryUnit,
        capMiB: Double = 124.0,
        kernelLimitMiB: Double = 180.0,
        safariTabsOpen: Int,
        postCount: Int,
        minFilterCount: Int,
        maxFilterCount: Int,
        idleBaselineBytes: UInt64,
        afterLoadBytes: UInt64,
        physFootprintPeakBytes: UInt64,
        physFootprintPeakMiB: Double,
        afterUnloadBytes: UInt64,
        loadMS: Double,
        ruMajfltDelta: UInt64?,
        taskPageinsDelta: UInt64?,
        duringPostsRuMajfltDelta: UInt64? = nil,
        duringPostsTaskPageinsDelta: UInt64? = nil,
        prefillP50MS: Double?,
        prefillP95MS: Double?,
        perQuestionP50MS: Double?,
        perQuestionP95MS: Double?,
        crashLogAudit: IOSRealLoadCrashLogAudit,
        items: [IOSRealLoadItemTelemetry]
    ) {
        self.schema = schema
        self.measuredAtUTC = measuredAtUTC
        self.profile = profile
        self.processRole = processRole
        self.deviceClass = deviceClass
        self.hardwareModel = hardwareModel
        self.marketingName = marketingName
        self.deviceRAMGiB = deviceRAMGiB
        self.osVersion = osVersion
        self.osBuild = osBuild
        self.pid = pid
        self.memoryUnit = memoryUnit
        self.capMiB = capMiB
        self.kernelLimitMiB = kernelLimitMiB
        self.safariTabsOpen = safariTabsOpen
        self.postCount = postCount
        self.minFilterCount = minFilterCount
        self.maxFilterCount = maxFilterCount
        self.idleBaselineBytes = idleBaselineBytes
        self.afterLoadBytes = afterLoadBytes
        self.physFootprintPeakBytes = physFootprintPeakBytes
        self.physFootprintPeakMiB = physFootprintPeakMiB
        self.afterUnloadBytes = afterUnloadBytes
        self.loadMS = loadMS
        self.ruMajfltDelta = ruMajfltDelta
        self.taskPageinsDelta = taskPageinsDelta
        self.duringPostsRuMajfltDelta = duringPostsRuMajfltDelta
        self.duringPostsTaskPageinsDelta = duringPostsTaskPageinsDelta
        self.prefillP50MS = prefillP50MS
        self.prefillP95MS = prefillP95MS
        self.perQuestionP50MS = perQuestionP50MS
        self.perQuestionP95MS = perQuestionP95MS
        self.crashLogAudit = crashLogAudit
        self.items = items
    }
}

/// Typed `078p` R1 iOS real-load gate violation (`078p-bdd` `B1`/`B2`/`A1`).
public enum IOSRealLoadGateViolation: Equatable, Hashable, Sendable, CustomStringConvertible {
    case invalidProfile(actual: String)
    case nonBinaryMemoryUnit(actual: String)
    case invalidCapOrLimit(field: String, actual: Double, expected: Double)
    case decimalByteConversionDetected(
        peakBytes: UInt64, expectedMiB: Double, reportedMiB: Double)
    case nonExtensionProcess(actual: QualificationProcessRole)
    case insufficientDeviceRAM(actualGiB: Int, minimumGiB: Int)
    case insufficientSafariTabs(actual: Int, minimum: Int)
    case insufficientPosts(actual: Int, minimum: Int)
    case invalidFilterRange(minFilters: Int, maxFilters: Int)
    case jetsamKillsDetected(count: Int)
    case unmatchedTerminationsDetected(count: Int)
    case inFlightMarkerNotCleared
    case peakFootprintExceeded(peakMiB: Double, strictMaxMiB: Double)
    case missingRequiredTelemetryField(field: String)
    case invalidLatencyMetric(field: String, value: Double)
    case itemCountMismatch(declared: Int, recorded: Int)
    case nonFiniteOutputDetected(itemIndex: Int)
    case missingSequenceCopyReuse(itemIndex: Int, expectedMinHits: Int, actualHits: Int)

    public var description: String {
        switch self {
        case .invalidProfile(let actual):
            return "B2: invalid_profile: expected 'ios-decision', got '\(actual)'"
        case .nonBinaryMemoryUnit(let actual):
            return "A1: non_binary_memory_unit: expected 'MiB', got '\(actual)'"
        case .invalidCapOrLimit(let field, let actual, let expected):
            return "A1: invalid_cap_or_limit: \(field)=\(actual) (expected \(expected))"
        case .decimalByteConversionDetected(let bytes, let expected, let reported):
            let exp = String(format: "%.2f", expected)
            let rep = String(format: "%.2f", reported)
            return "A1: binary_mib_mismatch: peak_bytes=\(bytes) -> expected \(exp) MiB, "
                + "got \(rep) MiB"
        case .nonExtensionProcess(let actual):
            return "B3: non_extension_process: expected safari_web_extension_handler, "
                + "got '\(actual.rawValue)'"
        case .insufficientDeviceRAM(let actual, let minimum):
            return "B3: insufficient_device_ram: \(actual) GiB < required \(minimum) GiB floor"
        case .insufficientSafariTabs(let actual, let minimum):
            return "B2: insufficient_safari_tabs: \(actual) < minimum \(minimum) active tabs"
        case .insufficientPosts(let actual, let minimum):
            return "B2: insufficient_posts: \(actual) < minimum \(minimum) sequential posts"
        case .invalidFilterRange(let minF, let maxF):
            return "B2: invalid_filter_range: expected 3-5 filters, got \(minF)-\(maxF)"
        case .jetsamKillsDetected(let count):
            return "B2: jetsam_kills_nonzero: recorded \(count) Jetsam kill(s) (limit 0)"
        case .unmatchedTerminationsDetected(let count):
            return "B3: unmatched_terminations_nonzero: recorded \(count) unmatched termination(s)"
        case .inFlightMarkerNotCleared:
            return "B3: in_flight_marker_not_cleared: extension did not finish cleanly"
        case .peakFootprintExceeded(let peak, let strictMax):
            let peakStr = String(format: "%.2f", peak)
            let maxStr = String(format: "%.2f", strictMax)
            return "B2: peak_mib_exceeded: phys_footprint_peak_mib=\(peakStr) MiB "
                + ">= strict limit \(maxStr) MiB"
        case .missingRequiredTelemetryField(let field):
            return "B1: missing_telemetry_field: required field '\(field)' is absent"
        case .invalidLatencyMetric(let field, let value):
            return "B1: invalid_latency_metric: \(field)=\(value) must be finite and >= 0"
        case .itemCountMismatch(let declared, let recorded):
            return "B2: item_count_mismatch: declared \(declared) posts, recorded \(recorded) items"
        case .nonFiniteOutputDetected(let idx):
            return "B3: non_finite_output: item \(idx) produced non-finite probabilities"
        case .missingSequenceCopyReuse(let idx, let expected, let actual):
            return "B1: missing_seq_cp_reuse: item \(idx) recorded \(actual) sequence-copy "
                + "hit(s), expected >= \(expected)"
        }
    }
}

/// Pure evaluator enforcing the `078p` R1 iOS real-load Jetsam & `mmap` thrashing gate.
public enum IOSRealLoadGateEvaluator: Sendable {
    public static let productCapMiB: Double = 124.0
    public static let kernelJetsamLimitMiB: Double = 180.0
    public static let strictPeakLimitMiB: Double = 115.0
    public static let minimumSequentialPosts = 20
    public static let minimumSafariTabs = 12
    public static let minimumProductionFilters = 3
    public static let minimumStressFilters = 4
    public static let minimumDeviceRAMGiB = 8
    private static let peakRoundingToleranceMiB = 0.015

    public static func evaluate(
        _ telemetry: IOSRealLoadSessionTelemetry
    ) -> [IOSRealLoadGateViolation] {
        var violations: [IOSRealLoadGateViolation] = []
        validateEnvelopeAndHardware(telemetry, violations: &violations)
        validateWorkloadParameters(telemetry, violations: &violations)
        validateMemoryAndCrashAudit(telemetry, violations: &violations)
        validateRequiredTelemetryFields(telemetry, violations: &violations)
        validateItems(telemetry, violations: &violations)
        return violations
    }

    private static func validateEnvelopeAndHardware(
        _ telemetry: IOSRealLoadSessionTelemetry,
        violations: inout [IOSRealLoadGateViolation]
    ) {
        if telemetry.profile != ModelProfileKind.iosDecision.rawValue {
            violations.append(.invalidProfile(actual: telemetry.profile))
        }
        if telemetry.memoryUnit != ProfileMemoryBudget.binaryMemoryUnit {
            violations.append(.nonBinaryMemoryUnit(actual: telemetry.memoryUnit))
        }
        if abs(telemetry.capMiB - productCapMiB) > 0.001 {
            violations.append(
                .invalidCapOrLimit(
                    field: "cap_mib",
                    actual: telemetry.capMiB,
                    expected: productCapMiB
                )
            )
        }
        if abs(telemetry.kernelLimitMiB - kernelJetsamLimitMiB) > 0.001 {
            violations.append(
                .invalidCapOrLimit(
                    field: "kernel_limit_mib",
                    actual: telemetry.kernelLimitMiB,
                    expected: kernelJetsamLimitMiB
                )
            )
        }
        if !telemetry.processRole.isQualifying(for: .iosDecision) {
            violations.append(.nonExtensionProcess(actual: telemetry.processRole))
        }
        if telemetry.deviceRAMGiB < minimumDeviceRAMGiB {
            violations.append(
                .insufficientDeviceRAM(
                    actualGiB: telemetry.deviceRAMGiB,
                    minimumGiB: minimumDeviceRAMGiB
                )
            )
        }
    }

    private static func validateWorkloadParameters(
        _ telemetry: IOSRealLoadSessionTelemetry,
        violations: inout [IOSRealLoadGateViolation]
    ) {
        if telemetry.safariTabsOpen < minimumSafariTabs {
            violations.append(
                .insufficientSafariTabs(
                    actual: telemetry.safariTabsOpen,
                    minimum: minimumSafariTabs
                )
            )
        }
        if telemetry.postCount < minimumSequentialPosts {
            violations.append(
                .insufficientPosts(
                    actual: telemetry.postCount,
                    minimum: minimumSequentialPosts
                )
            )
        }
        let invalidFilters =
            telemetry.minFilterCount < minimumProductionFilters
            || telemetry.maxFilterCount < minimumStressFilters
            || telemetry.minFilterCount > telemetry.maxFilterCount
        if invalidFilters {
            violations.append(
                .invalidFilterRange(
                    minFilters: telemetry.minFilterCount,
                    maxFilters: telemetry.maxFilterCount
                )
            )
        }
    }

    private static func validateMemoryAndCrashAudit(
        _ telemetry: IOSRealLoadSessionTelemetry,
        violations: inout [IOSRealLoadGateViolation]
    ) {
        let computedMiB = MiB(bytes: telemetry.physFootprintPeakBytes).rawValue
        let mismatch =
            !telemetry.physFootprintPeakMiB.isFinite
            || abs(telemetry.physFootprintPeakMiB - computedMiB) > peakRoundingToleranceMiB
        if mismatch {
            violations.append(
                .decimalByteConversionDetected(
                    peakBytes: telemetry.physFootprintPeakBytes,
                    expectedMiB: computedMiB,
                    reportedMiB: telemetry.physFootprintPeakMiB
                )
            )
        }
        let reportedPeak =
            telemetry.physFootprintPeakMiB.isFinite ? telemetry.physFootprintPeakMiB : 0.0
        let effectivePeak = max(computedMiB, reportedPeak)
        if effectivePeak >= strictPeakLimitMiB {
            violations.append(
                .peakFootprintExceeded(peakMiB: effectivePeak, strictMaxMiB: strictPeakLimitMiB)
            )
        }
        if telemetry.crashLogAudit.jetsamKills != 0 {
            violations.append(.jetsamKillsDetected(count: telemetry.crashLogAudit.jetsamKills))
        }
        if telemetry.crashLogAudit.unmatchedTerminations != 0 {
            violations.append(
                .unmatchedTerminationsDetected(count: telemetry.crashLogAudit.unmatchedTerminations)
            )
        }
        if !telemetry.crashLogAudit.inFlightMarkerCleared {
            violations.append(.inFlightMarkerNotCleared)
        }
    }

    private static func validateRequiredTelemetryFields(
        _ telemetry: IOSRealLoadSessionTelemetry,
        violations: inout [IOSRealLoadGateViolation]
    ) {
        if telemetry.ruMajfltDelta == nil {
            violations.append(.missingRequiredTelemetryField(field: "ru_majflt_delta"))
        }
        if telemetry.taskPageinsDelta == nil {
            violations.append(.missingRequiredTelemetryField(field: "task_pageins_delta"))
        }
        let latencyFields: [(String, Double?)] = [
            ("prefill_p50_ms", telemetry.prefillP50MS),
            ("prefill_p95_ms", telemetry.prefillP95MS),
            ("per_question_p50_ms", telemetry.perQuestionP50MS),
            ("per_question_p95_ms", telemetry.perQuestionP95MS),
        ]
        for (name, optValue) in latencyFields {
            guard let value = optValue else {
                violations.append(.missingRequiredTelemetryField(field: name))
                continue
            }
            if !value.isFinite || value < 0.0 {
                violations.append(.invalidLatencyMetric(field: name, value: value))
            }
        }
    }

    private static func validateItems(
        _ telemetry: IOSRealLoadSessionTelemetry,
        violations: inout [IOSRealLoadGateViolation]
    ) {
        if telemetry.items.count != telemetry.postCount {
            violations.append(
                .itemCountMismatch(declared: telemetry.postCount, recorded: telemetry.items.count)
            )
        }
        for item in telemetry.items {
            if !item.allFinite {
                violations.append(.nonFiniteOutputDetected(itemIndex: item.itemIndex))
            }
            let expectedMinReuse = max(0, item.filterCount - 1)
            if item.stateReuseHits < expectedMinReuse {
                violations.append(
                    .missingSequenceCopyReuse(
                        itemIndex: item.itemIndex,
                        expectedMinHits: expectedMinReuse,
                        actualHits: item.stateReuseHits
                    )
                )
            }
        }
    }
}
