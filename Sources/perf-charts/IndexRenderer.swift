import Foundation

enum IndexRenderer {
    static func render(
        entries: [HistoryEntryRecord],
        specs: [MetricChartSpec],
        releaseTagsByCommit: [String: [String]]
    ) -> String {
        var lines: [String] = [
            "# Inference Performance Charts (`HIST-02`)",
            "",
            "Generated deterministically from `docs/measurements/history/` by `make perf-charts` "
                + "(`ADR-0052` decision 3, task `078a`). Do not hand-edit.",
            "",
        ]
        appendCommitsTable(into: &lines, entries: entries, releaseTagsByCommit: releaseTagsByCommit)
        for profile in Array(Set(specs.map { $0.profile })).sorted() {
            appendProfileTable(into: &lines, profile: profile, specs: specs)
        }
        while lines.last == "" {
            lines.removeLast()
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private static func appendCommitsTable(
        into lines: inout [String],
        entries: [HistoryEntryRecord],
        releaseTagsByCommit: [String: [String]]
    ) {
        var commitOrder: [String] = []
        var commitDevices: [String: Set<String>] = [:]
        for entry in entries {
            let sha = entry.measuredCommit
            if commitDevices[sha] == nil {
                commitOrder.append(sha)
            }
            let label =
                if let build = entry.build, !build.isEmpty {
                    "\(entry.deviceOrHost) (\(build))"
                } else {
                    entry.deviceOrHost
                }
            commitDevices[sha, default: []].insert(label)
        }

        lines.append("## Measured Commits")
        lines.append("")
        lines.append("| Short SHA | Commit | Release Tags | Devices / Builds |")
        lines.append("|---|---|---|---|")
        if commitOrder.isEmpty {
            lines.append("| — | — | — | No measured commits recorded yet |")
        } else {
            for sha in commitOrder {
                let shortSHA = String(sha.prefix(7))
                let tags = releaseTagsByCommit[sha] ?? []
                let tagCell = tags.isEmpty ? "—" : tags.map { "`\($0)`" }.joined(separator: ", ")
                let devs = (commitDevices[sha] ?? []).sorted().joined(separator: ", ")
                lines.append("| `\(shortSHA)` | `\(sha)` | \(tagCell) | \(devs) |")
            }
        }
        lines.append("")
    }

    private static func appendProfileTable(
        into lines: inout [String],
        profile: String,
        specs: [MetricChartSpec]
    ) {
        lines.append("## Profile: `\(profile)`")
        lines.append("")
        lines.append("| Metric | Unit | Latest Median | Declared Limit | Chart |")
        lines.append("|---|---|---:|---|---|")
        for spec in specs where spec.profile == profile {
            let latestStr = formatLatestMedian(for: spec)
            let limitStr: String =
                if let limit = spec.declaredLimit {
                    "`\(ChartFormatting.formatNumber(limit.value, unit: limit.unit)) "
                        + "\(limit.unit)` (`\(limit.source)`)"
                } else {
                    "—"
                }
            let relPath = "\(spec.profile)/\(spec.metric).svg"
            lines.append(
                "| `\(spec.metric)` | `\(spec.unit)` | \(latestStr) | \(limitStr) | "
                    + "[\(spec.metric).svg](\(relPath)) |"
            )
        }
        lines.append("")
    }

    private static func formatLatestMedian(for spec: MetricChartSpec) -> String {
        let maxIndex = spec.series.compactMap { $0.points.last?.commitIndex }.max()
        guard let maxIndex else { return "—" }
        let atLatest: [(String, Double)] = spec.series.compactMap { series in
            guard let point = series.points.last, point.commitIndex == maxIndex else { return nil }
            return (series.label, point.median)
        }
        if atLatest.count == 1, let only = atLatest.first {
            return ChartFormatting.formatNumber(only.1, unit: spec.unit)
        }
        return
            atLatest
            .map { "\($0.0): \(ChartFormatting.formatNumber($0.1, unit: spec.unit))" }
            .joined(separator: "; ")
    }
}
