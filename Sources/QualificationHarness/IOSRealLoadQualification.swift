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
        itemIndex: Int, stateKey: String, filterCount: Int,
        physFootprintBytes: UInt64, physFootprintMiB: Double,
        physFootprintPeakBytes: UInt64, physFootprintPeakMiB: Double,
        ruMajfltDelta: UInt64, taskPageinsDelta: UInt64,
        prefillMS: Double, perQuestionMS: [Double], itemTotalMS: Double,
        stateReuseHits: Int, allFinite: Bool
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

/// Summary of one fresh-PID completion in a 3-run `078p` real-load suite (`29.8` rule 3).
public struct IOSRealLoadFreshPIDRun: Codable, Equatable, Hashable, Sendable {
    public let runIndex: Int
    public let pid: Int32
    public let processStartTimeMicros: Int64?
    public let safariTabsOpen: Int
    public let postCount: Int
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
    public let prefillP50MS: Double
    public let prefillP95MS: Double
    public let perQuestionP50MS: Double
    public let perQuestionP95MS: Double
    public let inFlightMarkerCleared: Bool
    public let items: [IOSRealLoadItemTelemetry]

    enum CodingKeys: String, CodingKey {
        case runIndex = "run_index"
        case pid
        case processStartTimeMicros = "process_start_time_micros"
        case safariTabsOpen = "safari_tabs_open"
        case postCount = "post_count"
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
        case inFlightMarkerCleared = "in_flight_marker_cleared"
        case items
    }

    public init(
        runIndex: Int, pid: Int32, processStartTimeMicros: Int64?,
        safariTabsOpen: Int, postCount: Int,
        idleBaselineBytes: UInt64, afterLoadBytes: UInt64,
        physFootprintPeakBytes: UInt64, physFootprintPeakMiB: Double,
        afterUnloadBytes: UInt64, loadMS: Double,
        ruMajfltDelta: UInt64?, taskPageinsDelta: UInt64?,
        duringPostsRuMajfltDelta: UInt64?, duringPostsTaskPageinsDelta: UInt64?,
        prefillP50MS: Double, prefillP95MS: Double,
        perQuestionP50MS: Double, perQuestionP95MS: Double,
        inFlightMarkerCleared: Bool,
        items: [IOSRealLoadItemTelemetry]
    ) {
        self.runIndex = runIndex
        self.pid = pid
        self.processStartTimeMicros = processStartTimeMicros
        self.safariTabsOpen = safariTabsOpen
        self.postCount = postCount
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
        self.inFlightMarkerCleared = inFlightMarkerCleared
        self.items = items
    }
}

/// Crash-log, XCTest, and in-flight marker audit paired with one `078p` real-load suite.
public struct IOSRealLoadCrashLogAudit: Codable, Equatable, Hashable, Sendable {
    public let jetsamKills: Int
    public let unmatchedTerminations: Int
    public let inFlightMarkerCleared: Bool
    public let uiTestPassed: Bool
    public let preRunLogCount: Int
    public let postRunLogCount: Int
    public let newCrashLogs: [String]
    public let unreadableCrashLogs: [String]

    enum CodingKeys: String, CodingKey {
        case jetsamKills = "jetsam_kills"
        case unmatchedTerminations = "unmatched_terminations"
        case inFlightMarkerCleared = "in_flight_marker_cleared"
        case uiTestPassed = "ui_test_passed"
        case preRunLogCount = "pre_run_log_count"
        case postRunLogCount = "post_run_log_count"
        case newCrashLogs = "new_crash_logs"
        case unreadableCrashLogs = "unreadable_crash_logs"
    }

    public init(
        jetsamKills: Int, unmatchedTerminations: Int, inFlightMarkerCleared: Bool,
        uiTestPassed: Bool = true, preRunLogCount: Int, postRunLogCount: Int,
        newCrashLogs: [String], unreadableCrashLogs: [String] = []
    ) {
        self.jetsamKills = jetsamKills
        self.unmatchedTerminations = unmatchedTerminations
        self.inFlightMarkerCleared = inFlightMarkerCleared
        self.uiTestPassed = uiTestPassed
        self.preRunLogCount = preRunLogCount
        self.postRunLogCount = postRunLogCount
        self.newCrashLogs = newCrashLogs
        self.unreadableCrashLogs = unreadableCrashLogs
    }
}

/// Raw suite telemetry input produced by the `078p` iOS real-load harness.
public struct IOSRealLoadSessionTelemetry: Codable, Equatable, Hashable, Sendable {
    public let schema: Int
    public let measuredAtUTC: String
    public let sourceCommit: String
    public let runtimeXCFrameworkTag: String
    public let runtimeBinarySHA256: String
    public let modelSHA256: String
    public let profile: String
    public let processRole: QualificationProcessRole
    public let deviceClass: String
    public let hardwareModel: String
    public let marketingName: String
    public let deviceRAMGiB: Int
    public let osVersion: String
    public let osBuild: String
    public let pid: Int32
    public let processStartTimeMicros: Int64?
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
    public let freshPIDRuns: [IOSRealLoadFreshPIDRun]
    public let items: [IOSRealLoadItemTelemetry]

    enum CodingKeys: String, CodingKey {
        case schema
        case measuredAtUTC = "measured_at_utc"
        case sourceCommit = "source_commit"
        case runtimeXCFrameworkTag = "runtime_xcframework_tag"
        case runtimeBinarySHA256 = "runtime_binary_sha256"
        case modelSHA256 = "model_sha256"
        case profile
        case processRole = "process_role"
        case deviceClass = "device_class"
        case hardwareModel = "hardware_model"
        case marketingName = "marketing_name"
        case deviceRAMGiB = "device_ram_gib"
        case osVersion = "os_version"
        case osBuild = "os_build"
        case pid
        case processStartTimeMicros = "process_start_time_micros"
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
        case freshPIDRuns = "fresh_pid_runs"
        case items
    }

    public init(
        schema: Int = 1,
        measuredAtUTC: String,
        sourceCommit: String,
        runtimeXCFrameworkTag: String = "llamacpp-b12110-54c34245c6b8",
        runtimeBinarySHA256: String,
        modelSHA256: String,
        profile: String = ModelProfileKind.iosDecision.rawValue,
        processRole: QualificationProcessRole = .safariWebExtensionHandler,
        deviceClass: String = "floor-mobile",
        hardwareModel: String,
        marketingName: String,
        deviceRAMGiB: Int,
        osVersion: String,
        osBuild: String,
        pid: Int32,
        processStartTimeMicros: Int64?,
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
        freshPIDRuns: [IOSRealLoadFreshPIDRun],
        items: [IOSRealLoadItemTelemetry]
    ) {
        self.schema = schema
        self.measuredAtUTC = measuredAtUTC
        self.sourceCommit = sourceCommit
        self.runtimeXCFrameworkTag = runtimeXCFrameworkTag
        self.runtimeBinarySHA256 = runtimeBinarySHA256
        self.modelSHA256 = modelSHA256
        self.profile = profile
        self.processRole = processRole
        self.deviceClass = deviceClass
        self.hardwareModel = hardwareModel
        self.marketingName = marketingName
        self.deviceRAMGiB = deviceRAMGiB
        self.osVersion = osVersion
        self.osBuild = osBuild
        self.pid = pid
        self.processStartTimeMicros = processStartTimeMicros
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
        self.freshPIDRuns = freshPIDRuns
        self.items = items
    }
}

/// Typed `078p` R1 iOS real-load gate violation (`078p-bdd` `B1`/`B2`/`B3`/`A1`).
public enum IOSRealLoadGateViolation: Equatable, Hashable, Sendable, CustomStringConvertible {
    case invalidProfile(actual: String)
    case nonBinaryMemoryUnit(actual: String)
    case invalidCapOrLimit(field: String, actual: Double, expected: Double)
    case decimalByteConversionDetected(
        peakBytes: UInt64, expectedMiB: Double, reportedMiB: Double)
    case nonExtensionProcess(actual: QualificationProcessRole)
    case insufficientDeviceRAM(actualGiB: Int, minimumGiB: Int)
    case invalidSafariTabCount(actual: Int, minTabs: Int, maxTabs: Int)
    case insufficientPosts(actual: Int, minimum: Int)
    case invalidFilterRange(minFilters: Int, maxFilters: Int)
    case insufficientFreshPIDCompletions(actual: Int, required: Int)
    case duplicateOrInvalidPID(runIndex: Int, pid: Int32)
    case missingOrInvalidProcessStartTime(runIndex: Int, pid: Int32)
    case jetsamKillsDetected(count: Int)
    case unmatchedTerminationsDetected(count: Int)
    case unreadableCrashLogsDetected(count: Int)
    case inFlightMarkerNotCleared
    case uiTestFailed
    case peakFootprintExceeded(peakBytes: UInt64, strictMaxBytes: UInt64)
    case missingRequiredTelemetryField(field: String)
    case invalidLatencyMetric(field: String, value: Double)
    case itemCountMismatch(declared: Int, recorded: Int)
    case invalidItemSequence(expectedIndex: Int, actualIndex: Int)
    case itemFilterCountOutOfRange(itemIndex: Int, filterCount: Int)
    case missingStressFilterCoverage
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
        case .invalidSafariTabCount(let actual, let minT, let maxT):
            return "B2: invalid_safari_tabs: \(actual) not in required \(minT)-\(maxT) active tabs"
        case .insufficientPosts(let actual, let minimum):
            return "B2: insufficient_posts: \(actual) < minimum \(minimum) sequential posts"
        case .invalidFilterRange(let minF, let maxF):
            return "B2: invalid_filter_range: expected 3-5 filters, got \(minF)-\(maxF)"
        case .insufficientFreshPIDCompletions(let actual, let required):
            return "B3: insufficient_fresh_pid_completions: got \(actual), required >= \(required)"
        case .duplicateOrInvalidPID(let idx, let pid):
            return "B3: duplicate_or_invalid_pid: run \(idx) recorded pid=\(pid)"
        case .missingOrInvalidProcessStartTime(let idx, let pid):
            return "B3: invalid_process_start_time: run \(idx) (pid=\(pid)) missing or duplicate "
                + "kernel process start time"
        case .jetsamKillsDetected(let count):
            return "B2: jetsam_kills_nonzero: recorded \(count) Jetsam kill(s) (limit 0)"
        case .unmatchedTerminationsDetected(let count):
            return "B3: unmatched_terminations_nonzero: recorded \(count) unmatched termination(s)"
        case .unreadableCrashLogsDetected(let count):
            return "B3: unreadable_crash_logs: \(count) candidate crash log(s) could not be read"
        case .inFlightMarkerNotCleared:
            return "B3: in_flight_marker_not_cleared: extension did not finish cleanly"
        case .uiTestFailed:
            return "B3: ui_test_failed: XCTest harness returned non-zero status"
        case .peakFootprintExceeded(let peakBytes, let strictMaxBytes):
            let peakStr = String(format: "%.3f", MiB(bytes: peakBytes).rawValue)
            let maxStr = String(format: "%.2f", MiB(bytes: strictMaxBytes).rawValue)
            return "B2: peak_mib_exceeded: peak_bytes=\(peakBytes) (\(peakStr) MiB) "
                + ">= strict limit \(maxStr) MiB"
        case .missingRequiredTelemetryField(let field):
            return "B1: missing_telemetry_field: required field '\(field)' is absent"
        case .invalidLatencyMetric(let field, let value):
            return "B1: invalid_latency_metric: \(field)=\(value) must be finite and > 0"
        case .itemCountMismatch(let declared, let recorded):
            return "B2: item_count_mismatch: declared \(declared) posts, recorded \(recorded) items"
        case .invalidItemSequence(let expected, let actual):
            return "B2: invalid_item_sequence: expected item_index \(expected), got \(actual)"
        case .itemFilterCountOutOfRange(let idx, let filters):
            return "B2: item_filter_count_out_of_range: item \(idx) ran \(filters) filters"
        case .missingStressFilterCoverage:
            return "B2: missing_stress_filter_coverage: "
                + "recorded items must cover both 3 and 4-5 filters"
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
    public static let strictPeakLimitBytes: UInt64 = 115 * MiB.bytesPerMiB
    public static let requiredFreshPIDRuns = 3
    public static let minimumSequentialPosts = 20
    public static let minimumSafariTabs = 12
    public static let maximumSafariTabs = 15
    public static let minimumProductionFilters = 3
    public static let minimumStressFilters = 4
    public static let maximumStressFilters = 5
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
        validateFreshPIDRuns(telemetry, violations: &violations)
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
                    field: "cap_mib", actual: telemetry.capMiB, expected: productCapMiB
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
                    actualGiB: telemetry.deviceRAMGiB, minimumGiB: minimumDeviceRAMGiB
                )
            )
        }
    }

    private static func validateWorkloadParameters(
        _ telemetry: IOSRealLoadSessionTelemetry,
        violations: inout [IOSRealLoadGateViolation]
    ) {
        let validTabs =
            telemetry.safariTabsOpen >= minimumSafariTabs
            && telemetry.safariTabsOpen <= maximumSafariTabs
        if !validTabs {
            violations.append(
                .invalidSafariTabCount(
                    actual: telemetry.safariTabsOpen,
                    minTabs: minimumSafariTabs,
                    maxTabs: maximumSafariTabs
                )
            )
        }
        if telemetry.postCount < minimumSequentialPosts {
            violations.append(
                .insufficientPosts(actual: telemetry.postCount, minimum: minimumSequentialPosts)
            )
        }
        let invalidFilters =
            telemetry.minFilterCount != minimumProductionFilters
            || telemetry.maxFilterCount < minimumStressFilters
            || telemetry.maxFilterCount > maximumStressFilters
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
        if telemetry.physFootprintPeakBytes == 0 {
            violations.append(.missingRequiredTelemetryField(field: "phys_footprint_peak_bytes"))
        }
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
        if telemetry.physFootprintPeakBytes >= strictPeakLimitBytes {
            violations.append(
                .peakFootprintExceeded(
                    peakBytes: telemetry.physFootprintPeakBytes,
                    strictMaxBytes: strictPeakLimitBytes
                )
            )
        }
        validateCrashAudit(telemetry.crashLogAudit, violations: &violations)
    }

    private static func validateCrashAudit(
        _ audit: IOSRealLoadCrashLogAudit,
        violations: inout [IOSRealLoadGateViolation]
    ) {
        if !audit.uiTestPassed { violations.append(.uiTestFailed) }
        if audit.jetsamKills != 0 {
            violations.append(.jetsamKillsDetected(count: audit.jetsamKills))
        }
        if audit.unmatchedTerminations != 0 {
            violations.append(.unmatchedTerminationsDetected(count: audit.unmatchedTerminations))
        }
        if !audit.unreadableCrashLogs.isEmpty {
            violations.append(.unreadableCrashLogsDetected(count: audit.unreadableCrashLogs.count))
        }
        if !audit.inFlightMarkerCleared { violations.append(.inFlightMarkerNotCleared) }
    }

    private static func validateRequiredTelemetryFields(
        _ telemetry: IOSRealLoadSessionTelemetry,
        violations: inout [IOSRealLoadGateViolation]
    ) {
        if telemetry.sourceCommit.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            violations.append(.missingRequiredTelemetryField(field: "source_commit"))
        }
        if telemetry.runtimeBinarySHA256.count != 64 {
            violations.append(.missingRequiredTelemetryField(field: "runtime_binary_sha256"))
        }
        if telemetry.modelSHA256.count != 64 {
            violations.append(.missingRequiredTelemetryField(field: "model_sha256"))
        }
        if (telemetry.processStartTimeMicros ?? 0) <= 0 {
            violations.append(.missingRequiredTelemetryField(field: "process_start_time_micros"))
        }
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
            if !value.isFinite || value <= 0.0 {
                violations.append(.invalidLatencyMetric(field: name, value: value))
            }
        }
    }
}

extension IOSRealLoadGateEvaluator {
    fileprivate static func validateFreshPIDRuns(
        _ telemetry: IOSRealLoadSessionTelemetry,
        violations: inout [IOSRealLoadGateViolation]
    ) {
        if telemetry.freshPIDRuns.count < requiredFreshPIDRuns {
            violations.append(
                .insufficientFreshPIDCompletions(
                    actual: telemetry.freshPIDRuns.count,
                    required: requiredFreshPIDRuns
                )
            )
        }
        var seenPIDs: Set<Int32> = []
        var seenStartTimes: Set<Int64> = []
        let maxFilter = max(telemetry.minFilterCount, telemetry.maxFilterCount)
        let filterRange = telemetry.minFilterCount...maxFilter
        for run in telemetry.freshPIDRuns {
            validateFreshPIDRun(
                run,
                filterRange: filterRange,
                seenPIDs: &seenPIDs,
                seenStartTimes: &seenStartTimes,
                violations: &violations
            )
        }
    }

    fileprivate static func validateFreshPIDRun(
        _ run: IOSRealLoadFreshPIDRun,
        filterRange: ClosedRange<Int>,
        seenPIDs: inout Set<Int32>,
        seenStartTimes: inout Set<Int64>,
        violations: inout [IOSRealLoadGateViolation]
    ) {
        if run.pid <= 0 || !seenPIDs.insert(run.pid).inserted {
            violations.append(.duplicateOrInvalidPID(runIndex: run.runIndex, pid: run.pid))
        }
        if let startMicros = run.processStartTimeMicros, startMicros > 0 {
            if !seenStartTimes.insert(startMicros).inserted {
                violations.append(
                    .missingOrInvalidProcessStartTime(runIndex: run.runIndex, pid: run.pid)
                )
            }
        } else {
            violations.append(
                .missingOrInvalidProcessStartTime(runIndex: run.runIndex, pid: run.pid)
            )
        }
        if run.physFootprintPeakBytes == 0 {
            violations.append(.missingRequiredTelemetryField(field: "phys_footprint_peak_bytes"))
        } else if run.physFootprintPeakBytes >= strictPeakLimitBytes {
            violations.append(
                .peakFootprintExceeded(
                    peakBytes: run.physFootprintPeakBytes,
                    strictMaxBytes: strictPeakLimitBytes
                )
            )
        }
        validateFreshPIDRunWorkload(run, filterRange: filterRange, violations: &violations)
    }

    fileprivate static func validateFreshPIDRunWorkload(
        _ run: IOSRealLoadFreshPIDRun,
        filterRange: ClosedRange<Int>,
        violations: inout [IOSRealLoadGateViolation]
    ) {
        if run.postCount < minimumSequentialPosts {
            violations.append(
                .insufficientPosts(actual: run.postCount, minimum: minimumSequentialPosts)
            )
        }
        if !(minimumSafariTabs...maximumSafariTabs).contains(run.safariTabsOpen) {
            violations.append(
                .invalidSafariTabCount(
                    actual: run.safariTabsOpen,
                    minTabs: minimumSafariTabs,
                    maxTabs: maximumSafariTabs
                )
            )
        }
        if !run.inFlightMarkerCleared { violations.append(.inFlightMarkerNotCleared) }
        if run.ruMajfltDelta == nil {
            violations.append(.missingRequiredTelemetryField(field: "ru_majflt_delta"))
        }
        if run.taskPageinsDelta == nil {
            violations.append(.missingRequiredTelemetryField(field: "task_pageins_delta"))
        }
        validateItemsArray(
            run.items,
            declaredPostCount: run.postCount,
            filterRange: filterRange,
            violations: &violations
        )
    }

    fileprivate static func validateItems(
        _ telemetry: IOSRealLoadSessionTelemetry,
        violations: inout [IOSRealLoadGateViolation]
    ) {
        let maxFilter = max(telemetry.minFilterCount, telemetry.maxFilterCount)
        let filterRange = telemetry.minFilterCount...maxFilter
        validateItemsArray(
            telemetry.items,
            declaredPostCount: telemetry.postCount,
            filterRange: filterRange,
            violations: &violations
        )
    }

    fileprivate static func validateItemsArray(
        _ items: [IOSRealLoadItemTelemetry],
        declaredPostCount: Int,
        filterRange: ClosedRange<Int>,
        violations: inout [IOSRealLoadGateViolation]
    ) {
        if items.count != declaredPostCount {
            violations.append(
                .itemCountMismatch(declared: declaredPostCount, recorded: items.count)
            )
        }
        var sawProduction = false
        var sawStress = false
        for (offset, item) in items.enumerated() {
            let expectedIdx = offset + 1
            if item.itemIndex != expectedIdx {
                violations.append(
                    .invalidItemSequence(expectedIndex: expectedIdx, actualIndex: item.itemIndex)
                )
            }
            let inRange =
                item.filterCount >= minimumProductionFilters
                && item.filterCount <= maximumStressFilters
                && filterRange.contains(item.filterCount)
            if !inRange {
                violations.append(
                    .itemFilterCountOutOfRange(
                        itemIndex: item.itemIndex, filterCount: item.filterCount
                    )
                )
            }
            if item.filterCount == minimumProductionFilters { sawProduction = true }
            if item.filterCount >= minimumStressFilters { sawStress = true }
            validateItemTelemetry(item, violations: &violations)
        }
        if !items.isEmpty && (!sawProduction || !sawStress) {
            violations.append(.missingStressFilterCoverage)
        }
    }

    fileprivate static func validateItemTelemetry(
        _ item: IOSRealLoadItemTelemetry,
        violations: inout [IOSRealLoadGateViolation]
    ) {
        if !item.allFinite {
            violations.append(.nonFiniteOutputDetected(itemIndex: item.itemIndex))
        }
        if item.physFootprintPeakBytes == 0 {
            violations.append(
                .missingRequiredTelemetryField(
                    field: "items[\(item.itemIndex)].phys_footprint_peak_bytes"
                )
            )
        }
        if !item.prefillMS.isFinite || item.prefillMS <= 0.0 {
            violations.append(
                .invalidLatencyMetric(
                    field: "items[\(item.itemIndex)].prefill_ms", value: item.prefillMS
                )
            )
        }
        if item.perQuestionMS.count != item.filterCount {
            violations.append(
                .missingRequiredTelemetryField(field: "items[\(item.itemIndex)].per_question_ms")
            )
        } else if let bad = item.perQuestionMS.first(where: { !$0.isFinite || $0 <= 0.0 }) {
            violations.append(
                .invalidLatencyMetric(
                    field: "items[\(item.itemIndex)].per_question_ms", value: bad
                )
            )
        }
        if item.stateReuseHits < item.filterCount {
            violations.append(
                .missingSequenceCopyReuse(
                    itemIndex: item.itemIndex,
                    expectedMinHits: item.filterCount,
                    actualHits: item.stateReuseHits
                )
            )
        }
    }
}
