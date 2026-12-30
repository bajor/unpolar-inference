import Foundation

#if canImport(CoreFoundation)
    import CoreFoundation
#endif

enum HistoryLoaderError: Error, CustomStringConvertible {
    case unreadableDirectory(String)
    case invalidJSON(String, String)

    var description: String {
        switch self {
        case .unreadableDirectory(let msg):
            return "HIST-02: \(msg)"
        case .invalidJSON(let file, let msg):
            return "HIST-02: \(file): \(msg)"
        }
    }
}

struct ContractLimits: Equatable, Sendable {
    let enginePeakMiB: [String: Double]
    let modelArtifactMiB: [String: Double]
}

enum HistoryLoader {
    private static let mobileFloorClasses: Set<String> = [
        "floor-mobile",
        "floor-ipad",
        "floor-iphone",
    ]

    static func loadEntries(from historyDir: URL) throws -> [HistoryEntryRecord] {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: historyDir.path) else {
            return []
        }
        let items: [URL]
        do {
            items = try fileManager.contentsOfDirectory(
                at: historyDir,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]
            )
        } catch {
            throw HistoryLoaderError.unreadableDirectory(
                "cannot list history directory '\(historyDir.path)': \(error)"
            )
        }

        var records: [HistoryEntryRecord] = []
        for url in items.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let name = url.lastPathComponent
            if name == "README.md" || url.pathExtension.lowercased() != "json" {
                continue
            }
            let data = try Data(contentsOf: url)
            let rawObj: Any
            do {
                rawObj = try JSONSerialization.jsonObject(with: data)
            } catch {
                throw HistoryLoaderError.invalidJSON(name, "invalid JSON: \(error)")
            }
            guard let dict = rawObj as? [String: Any] else {
                throw HistoryLoaderError.invalidJSON(name, "root must be a JSON object")
            }
            if let parsed = parseEntry(dict: dict, fileName: name) {
                records.append(parsed)
            }
        }
        records.sort { lhs, rhs in
            if lhs.recordedAtUTC != rhs.recordedAtUTC {
                return lhs.recordedAtUTC < rhs.recordedAtUTC
            }
            return lhs.fileName < rhs.fileName
        }
        return records
    }

    static func parseProfilesYAML(_ text: String) -> ContractLimits {
        var parser = ProfilesYAMLParser()
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
            parser.consume(line: String(rawLine))
        }
        return ContractLimits(
            enginePeakMiB: parser.peaks,
            modelArtifactMiB: parser.artifactCaps
        )
    }

    private static func parseEntry(
        dict: [String: Any],
        fileName: String
    ) -> HistoryEntryRecord? {
        guard
            dict["record_id"] is String,
            let recordedAt = dict["recorded_at_utc"] as? String,
            let measuredCommit = dict["measured_commit"] as? String,
            let deviceOrHost = dict["device_or_host"] as? String,
            let rawValues = dict["values"] as? [[String: Any]]
        else {
            return nil
        }

        let build = (dict["build"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let treeHash = (dict["code_tree_hash"] as? String)?.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        let snapshots = parseEnvelopeSnapshots(dict["envelope_snapshot"])
        let parsedValues = rawValues.compactMap { parseValuePoint($0, deviceOrHost: deviceOrHost) }
        return HistoryEntryRecord(
            fileName: fileName,
            recordedAtUTC: recordedAt,
            measuredCommit: measuredCommit,
            codeTreeHash: (treeHash?.isEmpty == true) ? nil : treeHash,
            deviceOrHost: deviceOrHost,
            build: (build?.isEmpty == true) ? nil : build,
            values: parsedValues,
            snapshotEnginePeakMiB: snapshots.peaks,
            snapshotModelArtifactMiB: snapshots.artifactCaps
        )
    }

    private static func parseEnvelopeSnapshots(
        _ rawSnapshot: Any?
    ) -> (peaks: [String: Double], artifactCaps: [String: Double]) {
        var peaks: [String: Double] = [:]
        var artifactCaps: [String: Double] = [:]
        guard let snapshot = rawSnapshot as? [String: Any],
            let profiles = snapshot["profiles"] as? [String: Any]
        else {
            return (peaks, artifactCaps)
        }
        for (profName, profAny) in profiles {
            guard let profDict = profAny as? [String: Any] else { continue }
            if let peakNode = profDict["engine_peak_mib"] as? [String: Any] {
                if let peakVal = extractDouble(peakNode["value"]) {
                    peaks[profName] = peakVal
                }
            }
            if let capVal = extractDouble(profDict["model_artifact_mib"]) {
                artifactCaps[profName] = capVal
            }
        }
        return (peaks, artifactCaps)
    }

    private static func parseValuePoint(
        _ item: [String: Any],
        deviceOrHost: String
    ) -> HistoryValuePoint? {
        let status = (item["status"] as? String) ?? ""
        let outcome = (item["outcome"] as? String) ?? "none"
        if status == "blocked" || outcome == "blocked" {
            return nil
        }
        guard let numericVal = extractDouble(item["value"]), numericVal.isFinite else {
            return nil
        }
        guard
            let metric = item["metric"] as? String,
            item["statistic"] is String,
            let unit = item["unit"] as? String,
            let workload = item["workload"] as? String
        else {
            return nil
        }
        let profile = inferProfile(
            explicit: item["profile"] as? String,
            workload: workload,
            deviceOrHost: deviceOrHost
        )
        return HistoryValuePoint(
            metric: metric,
            unit: unit,
            value: numericVal,
            minValue: extractDouble(item["min_value"]),
            maxValue: extractDouble(item["max_value"]),
            profile: profile,
            workload: workload,
            thresholdPct: extractDouble(item["threshold_pct"]),
            baselineValue: extractDouble(item["baseline_value"]),
            outcome: outcome
        )
    }

    private static func inferProfile(
        explicit: String?,
        workload: String,
        deviceOrHost: String
    ) -> String {
        if let explicit, explicit == "ios-decision" || explicit == "macos-decision" {
            return explicit
        }
        if workload.contains("ios-decision") || workload.contains(":ios-") {
            return "ios-decision"
        }
        if workload.contains("macos-decision") || workload.contains(":macos-") {
            return "macos-decision"
        }
        return mobileFloorClasses.contains(deviceOrHost) ? "ios-decision" : "macos-decision"
    }

    private static func extractDouble(_ raw: Any?) -> Double? {
        guard let raw else { return nil }
        #if canImport(CoreFoundation)
            if let number = raw as? NSNumber {
                if CFGetTypeID(number) == CFBooleanGetTypeID() {
                    return nil
                }
                return number.doubleValue
            }
        #else
            if raw is Bool { return nil }
            if let dbl = raw as? Double { return dbl }
            if let intVal = raw as? Int { return Double(intVal) }
            if let number = raw as? NSNumber { return number.doubleValue }
        #endif
        if let dbl = raw as? Double { return dbl }
        if let intVal = raw as? Int { return Double(intVal) }
        return nil
    }
}

private struct ProfilesYAMLParser {
    var peaks: [String: Double] = [:]
    var artifactCaps: [String: Double] = [:]
    private var inProfiles = false
    private var currentProfile: String?
    private var profileIndent = -1
    private var inEnginePeak = false
    private var enginePeakIndent = -1

    mutating func consume(line: String) {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty || trimmed.hasPrefix("#") {
            return
        }
        let indent = line.prefix(while: { $0 == " " }).count
        if indent == 0 {
            inProfiles = trimmed == "profiles:"
            currentProfile = nil
            inEnginePeak = false
            return
        }
        guard inProfiles else { return }
        if currentProfile != nil && indent <= profileIndent {
            currentProfile = nil
            inEnginePeak = false
        }
        if inEnginePeak && indent <= enginePeakIndent {
            inEnginePeak = false
        }
        if currentProfile == nil {
            tryEnterProfile(trimmed: trimmed, indent: indent)
            return
        }
        if let profile = currentProfile {
            consumeProfileField(profile: profile, trimmed: trimmed, indent: indent)
        }
    }

    private mutating func tryEnterProfile(trimmed: String, indent: Int) {
        guard trimmed.hasSuffix(":") else { return }
        let candidate = String(trimmed.dropLast())
        if candidate == "ios-decision" || candidate == "macos-decision" {
            currentProfile = candidate
            profileIndent = indent
        }
    }

    private mutating func consumeProfileField(profile: String, trimmed: String, indent: Int) {
        if let num = parseScalarAfter(prefix: "model_artifact_mib:", trimmed: trimmed) {
            artifactCaps[profile] = num
        } else if trimmed.hasPrefix("engine_peak_mib:") {
            if let num = parseScalarAfter(prefix: "engine_peak_mib:", trimmed: trimmed) {
                peaks[profile] = num
                inEnginePeak = false
            } else {
                inEnginePeak = true
                enginePeakIndent = indent
            }
        } else if inEnginePeak, let num = parseScalarAfter(prefix: "value:", trimmed: trimmed) {
            peaks[profile] = num
        }
    }

    private func parseScalarAfter(prefix: String, trimmed: String) -> Double? {
        guard trimmed.hasPrefix(prefix) else { return nil }
        return Double(trimmed.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces))
    }
}
