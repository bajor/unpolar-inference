import DecisionContract
import Foundation

/// Evaluated `078p` iOS real-load report serialized to JSON and Markdown (`078p-bdd` `B1`/`A1`).
public struct IOSRealLoadQualificationReport: Codable, Equatable, Hashable, Sendable {
    public let schema: Int
    public let ticket: String
    public let measuredAtUTC: String
    public let sourceCommit: String
    public let runtimeXCFrameworkTag: String
    public let runtimeBinarySHA256: String
    public let modelSHA256: String
    public let profile: String
    public let processRole: String
    public let deviceClass: String
    public let hardwareModel: String
    public let marketingName: String
    public let deviceRAMGiB: Int
    public let osVersion: String
    public let osBuild: String
    public let pid: Int32
    public let processStartTimeMicros: Int64?
    public let memoryUnit: String
    public let peakBytes: UInt64
    public let peakMiB: Double
    public let physFootprintPeakMiB: Double
    public let capMiB: Double
    public let kernelLimitMiB: Double
    public let capHeadroomMiB: Double
    public let jetsamHeadroomMiB: Double
    public let realLoadPeakMaxMiB: Double
    public let idleBaselineMiB: Double
    public let afterLoadMiB: Double
    public let afterUnloadMiB: Double
    public let loadMS: Double
    public let safariTabsOpen: Int
    public let postCount: Int
    public let minFilterCount: Int
    public let maxFilterCount: Int
    public let ruMajfltDelta: UInt64?
    public let taskPageinsDelta: UInt64?
    public let duringPostsRuMajfltDelta: UInt64?
    public let duringPostsTaskPageinsDelta: UInt64?
    public let prefillP50MS: Double?
    public let prefillP95MS: Double?
    public let perQuestionP50MS: Double?
    public let perQuestionP95MS: Double?
    public let jetsamKills: Int
    public let unmatchedTerminations: Int
    public let inFlightMarkerCleared: Bool
    public let uiTestPassed: Bool
    public let preRunLogCount: Int
    public let postRunLogCount: Int
    public let newCrashLogs: [String]
    public let unreadableCrashLogs: [String]
    public let gatePassed: Bool
    public let violations: [String]
    public let freshPIDRuns: [IOSRealLoadFreshPIDRun]
    public let items: [IOSRealLoadItemTelemetry]

    enum CodingKeys: String, CodingKey {
        case schema
        case ticket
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
        case peakBytes = "peak_bytes"
        case peakMiB = "peak_mib"
        case physFootprintPeakMiB = "phys_footprint_peak_mib"
        case capMiB = "cap_mib"
        case kernelLimitMiB = "kernel_limit_mib"
        case capHeadroomMiB = "cap_headroom_mib"
        case jetsamHeadroomMiB = "jetsam_headroom_mib"
        case realLoadPeakMaxMiB = "real_load_peak_max_mib"
        case idleBaselineMiB = "idle_baseline_mib"
        case afterLoadMiB = "after_load_mib"
        case afterUnloadMiB = "after_unload_mib"
        case loadMS = "load_ms"
        case safariTabsOpen = "safari_tabs_open"
        case postCount = "post_count"
        case minFilterCount = "min_filter_count"
        case maxFilterCount = "max_filter_count"
        case ruMajfltDelta = "ru_majflt_delta"
        case taskPageinsDelta = "task_pageins_delta"
        case duringPostsRuMajfltDelta = "during_posts_ru_majflt_delta"
        case duringPostsTaskPageinsDelta = "during_posts_task_pageins_delta"
        case prefillP50MS = "prefill_p50_ms"
        case prefillP95MS = "prefill_p95_ms"
        case perQuestionP50MS = "per_question_p50_ms"
        case perQuestionP95MS = "per_question_p95_ms"
        case jetsamKills = "jetsam_kills"
        case unmatchedTerminations = "unmatched_terminations"
        case inFlightMarkerCleared = "in_flight_marker_cleared"
        case uiTestPassed = "ui_test_passed"
        case preRunLogCount = "pre_run_log_count"
        case postRunLogCount = "post_run_log_count"
        case newCrashLogs = "new_crash_logs"
        case unreadableCrashLogs = "unreadable_crash_logs"
        case gatePassed = "gate_passed"
        case violations
        case freshPIDRuns = "fresh_pid_runs"
        case items
    }
}

/// Builds and renders strictly binary-MiB JSON and Markdown reports for `078p` (`B1`, `A1`).
public enum IOSRealLoadReportSerializer: Sendable {
    public static func buildReport(
        from telemetry: IOSRealLoadSessionTelemetry
    ) -> IOSRealLoadQualificationReport {
        let violations = IOSRealLoadGateEvaluator.evaluate(telemetry)
        let peakMiB = round2(MiB(bytes: telemetry.physFootprintPeakBytes).rawValue)
        let audit = telemetry.crashLogAudit
        return IOSRealLoadQualificationReport(
            schema: telemetry.schema, ticket: "078p", measuredAtUTC: telemetry.measuredAtUTC,
            sourceCommit: telemetry.sourceCommit,
            runtimeXCFrameworkTag: telemetry.runtimeXCFrameworkTag,
            runtimeBinarySHA256: telemetry.runtimeBinarySHA256,
            modelSHA256: telemetry.modelSHA256, profile: telemetry.profile,
            processRole: telemetry.processRole.rawValue, deviceClass: telemetry.deviceClass,
            hardwareModel: telemetry.hardwareModel, marketingName: telemetry.marketingName,
            deviceRAMGiB: telemetry.deviceRAMGiB, osVersion: telemetry.osVersion,
            osBuild: telemetry.osBuild, pid: telemetry.pid,
            processStartTimeMicros: telemetry.processStartTimeMicros,
            memoryUnit: telemetry.memoryUnit,
            peakBytes: telemetry.physFootprintPeakBytes, peakMiB: peakMiB,
            physFootprintPeakMiB: peakMiB, capMiB: round2(telemetry.capMiB),
            kernelLimitMiB: round2(telemetry.kernelLimitMiB),
            capHeadroomMiB: round2(telemetry.capMiB - peakMiB),
            jetsamHeadroomMiB: round2(telemetry.kernelLimitMiB - peakMiB),
            realLoadPeakMaxMiB: IOSRealLoadGateEvaluator.strictPeakLimitMiB,
            idleBaselineMiB: round2(MiB(bytes: telemetry.idleBaselineBytes).rawValue),
            afterLoadMiB: round2(MiB(bytes: telemetry.afterLoadBytes).rawValue),
            afterUnloadMiB: round2(MiB(bytes: telemetry.afterUnloadBytes).rawValue),
            loadMS: round2(telemetry.loadMS), safariTabsOpen: telemetry.safariTabsOpen,
            postCount: telemetry.postCount, minFilterCount: telemetry.minFilterCount,
            maxFilterCount: telemetry.maxFilterCount, ruMajfltDelta: telemetry.ruMajfltDelta,
            taskPageinsDelta: telemetry.taskPageinsDelta,
            duringPostsRuMajfltDelta: telemetry.duringPostsRuMajfltDelta,
            duringPostsTaskPageinsDelta: telemetry.duringPostsTaskPageinsDelta,
            prefillP50MS: telemetry.prefillP50MS.map(round2),
            prefillP95MS: telemetry.prefillP95MS.map(round2),
            perQuestionP50MS: telemetry.perQuestionP50MS.map(round2),
            perQuestionP95MS: telemetry.perQuestionP95MS.map(round2),
            jetsamKills: audit.jetsamKills, unmatchedTerminations: audit.unmatchedTerminations,
            inFlightMarkerCleared: audit.inFlightMarkerCleared, uiTestPassed: audit.uiTestPassed,
            preRunLogCount: audit.preRunLogCount, postRunLogCount: audit.postRunLogCount,
            newCrashLogs: audit.newCrashLogs, unreadableCrashLogs: audit.unreadableCrashLogs,
            gatePassed: violations.isEmpty, violations: violations.map(\.description),
            freshPIDRuns: telemetry.freshPIDRuns, items: telemetry.items
        )
    }

    public static func renderJSON(_ report: IOSRealLoadQualificationReport) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(report)
        guard let text = String(bytes: data, encoding: .utf8) else {
            throw NSError(
                domain: "IOSRealLoadReportSerializer",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "UTF-8 JSON encoding failed"]
            )
        }
        return text + "\n"
    }

    public static func renderMarkdown(_ report: IOSRealLoadQualificationReport) -> String {
        let verdictText = report.gatePassed ? "PASS" : "FAIL"
        var lines: [String] = [
            "# 078p Measurement Record: iOS Real-Load Jetsam & `mmap` Thrashing Qualification",
            "",
            "Date (UTC): `\(report.measuredAtUTC)`",
            "Ticket: `078p` (admitted `>= 8 GiB` mobile floor, ADR-0072 / ADR-0085)",
            "Source commit: `\(report.sourceCommit)`",
            "Runtime build: `\(report.runtimeXCFrameworkTag)` (`ios-arm64` SHA-256 `\(report.runtimeBinarySHA256)`)",
            "Model: `pico-t-Q8_0.gguf` (SHA-256 `\(report.modelSHA256)`)",
            "Device: `\(report.marketingName)` (`\(report.hardwareModel)`, "
                + "`\(report.deviceRAMGiB) GiB` RAM, `\(report.osVersion)` `\(report.osBuild)`)",
            "Process: `\(report.processRole)` "
                + "(`\(report.freshPIDRuns.count)` fresh-PID runs; peak PID `\(report.pid)`)",
            "Memory unit: **binary MiB** (`1 MiB = 1,048,576 bytes`)",
            "Gate verdict: **\(verdictText)**",
            "",
            "## 1. Session Summary",
            "",
            "| Profile | Peak (`phys_footprint_peak_mib`) | Cap (MiB) | Cap Headroom (MiB) "
                + "| Kernel Limit (MiB) | Jetsam Headroom (MiB) | Real-Load Limit (MiB) | Verdict |",
            "| --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |",
            "| `\(report.profile)` | `\(fmt(report.physFootprintPeakMiB))` "
                + "| `\(fmt(report.capMiB))` | `\(fmt(report.capHeadroomMiB))` "
                + "| `\(fmt(report.kernelLimitMiB))` | `\(fmt(report.jetsamHeadroomMiB))` "
                + "| `< \(fmt(report.realLoadPeakMaxMiB))` | **\(verdictText)** |",
            "",
        ]
        appendTelemetryTable(report, to: &lines)
        appendFreshPIDRuns(report, to: &lines)
        appendViolationsAndItems(report, to: &lines)
        return lines.joined(separator: "\n") + "\n"
    }

    private static func appendTelemetryTable(
        _ report: IOSRealLoadQualificationReport,
        to lines: inout [String]
    ) {
        lines.append(contentsOf: [
            "## 2. Telemetry & Gate Criteria",
            "",
            "| Metric | Value | Gate |",
            "| --- | ---: | --- |",
            "| `phys_footprint_peak_mib` | `\(fmt(report.physFootprintPeakMiB)) MiB` | `< 115.00 MiB` |",
            "| `cap_headroom_mib` | `\(fmt(report.capHeadroomMiB)) MiB` | `> 9.00 MiB` (`124.0 - peak`) |",
            "| `jetsam_headroom_mib` | `\(fmt(report.jetsamHeadroomMiB)) MiB` | `> 65.00 MiB` (`180.0 - peak`) |",
            "| `idle_baseline_mib` / `after_load_mib` / `after_unload_mib` | "
                + "`\(fmt(report.idleBaselineMiB))` / `\(fmt(report.afterLoadMiB))` "
                + "/ `\(fmt(report.afterUnloadMiB)) MiB` | diagnostic |",
            "| `ru_majflt_delta` (session) | `\(optUInt(report.ruMajfltDelta))` | required |",
            "| `task_pageins_delta` (session) | `\(optUInt(report.taskPageinsDelta))` | required |",
            "| `during_posts_ru_majflt_delta` | "
                + "`\(optUInt(report.duringPostsRuMajfltDelta))` | thrashing check |",
            "| `during_posts_task_pageins_delta` | "
                + "`\(optUInt(report.duringPostsTaskPageinsDelta))` | thrashing check |",
            "| `prefill_p50_ms` / `prefill_p95_ms` | `\(optMS(report.prefillP50MS))` "
                + "/ `\(optMS(report.prefillP95MS)) ms` | required (`seq 0`) |",
            "| `per_question_p50_ms` / `per_question_p95_ms` | `\(optMS(report.perQuestionP50MS))` "
                + "/ `\(optMS(report.perQuestionP95MS)) ms` | required (post-`llama_memory_seq_cp`) |",
            "| Observed active Safari tabs | `\(report.safariTabsOpen)` | `12–15` |",
            "| Sequential posts x filters | `\(report.postCount)` x "
                + "`\(report.minFilterCount)–\(report.maxFilterCount)` | `>= 20` x `3–5` |",
            "| Consecutive fresh-PID runs | `\(report.freshPIDRuns.count)` | `>= 3` distinct PIDs |",
            "| `jetsam_kills` / `unmatched_terminations` | "
                + "`\(report.jetsamKills)` / `\(report.unmatchedTerminations)` | `0` / `0` |",
            "| `in_flight_marker_cleared` / `ui_test_passed` | "
                + "`\(report.inFlightMarkerCleared)` / `\(report.uiTestPassed)` | `true` / `true` |",
            "| `systemCrashLogs` count (pre -> post) | "
                + "`\(report.preRunLogCount)` -> `\(report.postRunLogCount)` | audited |",
            "",
        ])
    }

    private static func appendFreshPIDRuns(
        _ report: IOSRealLoadQualificationReport,
        to lines: inout [String]
    ) {
        lines.append("## 3. Consecutive Fresh-PID Completions")
        lines.append("")
        lines.append(
            "| Run | PID | Start (us) | Tabs | Posts | Peak (MiB) | `ru_majflt_delta` "
                + "| `task_pageins_delta` | Prefill p50/p95 (ms) | Post-`seq_cp` p50/p95 (ms) |"
        )
        lines.append("| ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- | --- |")
        for run in report.freshPIDRuns {
            let prefill = "\(fmt(run.prefillP50MS)) / \(fmt(run.prefillP95MS))"
            let perQ = "\(fmt(run.perQuestionP50MS)) / \(fmt(run.perQuestionP95MS))"
            let startStr = run.processStartTimeMicros.map(String.init) ?? "missing"
            lines.append(
                "| \(run.runIndex) | `\(run.pid)` | `\(startStr)` | \(run.safariTabsOpen) "
                    + "| \(run.postCount) | \(fmt(run.physFootprintPeakMiB)) "
                    + "| \(optUInt(run.ruMajfltDelta)) | \(optUInt(run.taskPageinsDelta)) "
                    + "| \(prefill) | \(perQ) |"
            )
        }
        lines.append("")
    }

    private static func appendViolationsAndItems(
        _ report: IOSRealLoadQualificationReport,
        to lines: inout [String]
    ) {
        if !report.violations.isEmpty {
            lines.append("## Gate Violations")
            lines.append("")
            for violation in report.violations {
                lines.append("- \(violation)")
            }
            lines.append("")
        }
        lines.append("## Per-Item Telemetry (Peak Fresh-PID Run)")
        lines.append("")
        lines.append(
            "| # | State | Filters | Current (MiB) | Peak (MiB) | `ru_majflt_delta` "
                + "| `task_pageins_delta` | Prefill (ms) | Post-`seq_cp` q (ms) | Total (ms) |"
        )
        lines.append("| ---: | --- | ---: | ---: | ---: | ---: | ---: | ---: | --- | ---: |")
        for item in report.items {
            let perQ = item.perQuestionMS.map { fmt($0) }.joined(separator: ", ")
            lines.append(
                "| \(item.itemIndex) | `\(item.stateKey)` | \(item.filterCount) "
                    + "| \(fmt(item.physFootprintMiB)) | \(fmt(item.physFootprintPeakMiB)) "
                    + "| \(item.ruMajfltDelta) | \(item.taskPageinsDelta) "
                    + "| \(fmt(item.prefillMS)) | \(perQ) | \(fmt(item.itemTotalMS)) |"
            )
        }
    }

    private static func round2(_ value: Double) -> Double {
        guard value.isFinite else { return value }
        return (value * 100.0).rounded() / 100.0
    }

    private static func fmt(_ value: Double) -> String {
        String(format: "%.2f", value)
    }

    private static func optUInt(_ value: UInt64?) -> String {
        value.map(String.init) ?? "missing"
    }

    private static func optMS(_ value: Double?) -> String {
        value.map(fmt) ?? "missing"
    }
}
