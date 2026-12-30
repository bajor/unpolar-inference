import Foundation

enum ChartSpecBuilder {
    private static let peakMetrics: Set<String> = [
        "engine_peak_mib",
        "phys_footprint_peak_mib",
        "peak_mib",
        "peak_handler_footprint_mib",
        "peak_service_footprint_mib",
    ]
    private static let mibBytes: Double = 1_048_576.0

    private struct MetricKey: Hashable, Comparable {
        let profile: String
        let metric: String

        static func < (lhs: MetricKey, rhs: MetricKey) -> Bool {
            lhs.profile != rhs.profile ? lhs.profile < rhs.profile : lhs.metric < rhs.metric
        }
    }

    private struct SampleItem {
        let entry: HistoryEntryRecord
        let point: HistoryValuePoint
        let seriesBase: String
    }

    static func buildChartSpecs(
        entries: [HistoryEntryRecord],
        repoRoot: URL,
        releaseTagsByCommit: [String: [String]]
    ) -> [MetricChartSpec] {
        var grouped: [MetricKey: [SampleItem]] = [:]
        for entry in entries {
            let baseSeries =
                if let build = entry.build, !build.isEmpty {
                    "\(entry.deviceOrHost) (\(build))"
                } else {
                    entry.deviceOrHost
                }
            for point in entry.values {
                let key = MetricKey(profile: point.profile, metric: point.metric)
                grouped[key, default: []].append(
                    SampleItem(entry: entry, point: point, seriesBase: baseSeries)
                )
            }
        }

        var limitsCache: [String: ContractLimits] = [:]
        return grouped.keys.sorted().compactMap { key in
            guard let items = grouped[key], !items.isEmpty else { return nil }
            return buildOneSpec(
                key: key,
                items: items,
                repoRoot: repoRoot,
                releaseTagsByCommit: releaseTagsByCommit,
                limitsCache: &limitsCache
            )
        }
    }

    private struct CommitMetadata {
        let order: [String]
        let entryByCommit: [String: HistoryEntryRecord]
        let workloadsPerBase: [String: Set<String>]
    }

    private static func buildOneSpec(
        key: MetricKey,
        items: [SampleItem],
        repoRoot: URL,
        releaseTagsByCommit: [String: [String]],
        limitsCache: inout [String: ContractLimits]
    ) -> MetricChartSpec {
        let unit = items[0].point.unit
        let meta = collectCommitMetadata(items)
        let commitIndexBySHA = Dictionary(
            uniqueKeysWithValues: meta.order.enumerated().map { ($0.element, $0.offset) }
        )

        let limitsByCommit: [DeclaredLimit?] = meta.order.map { sha in
            let limits = resolveCachedLimits(
                commitSHA: sha,
                fallbackEntry: meta.entryByCommit[sha],
                repoRoot: repoRoot,
                cache: &limitsCache
            )
            return resolveDeclaredLimit(
                profile: key.profile,
                metric: key.metric,
                unit: unit,
                limits: limits
            )
        }
        let latestLimit = limitsByCommit.reversed().compactMap { $0 }.first
        let noiseBand = resolveLatestNoiseBand(items: items)
        let series = buildSeries(
            items: items,
            workloadsPerBase: meta.workloadsPerBase,
            commitIndexBySHA: commitIndexBySHA,
            commitOrder: meta.order,
            limitsByCommit: limitsByCommit
        )
        let commits = meta.order.map { sha in
            CommitSlot(
                shortSHA: String(sha.prefix(7)),
                releaseTags: releaseTagsByCommit[sha] ?? []
            )
        }
        return MetricChartSpec(
            profile: key.profile,
            metric: key.metric,
            unit: unit,
            commits: commits,
            series: series,
            noiseBand: noiseBand,
            declaredLimit: latestLimit,
            limitsByCommit: limitsByCommit
        )
    }

    private static func collectCommitMetadata(_ items: [SampleItem]) -> CommitMetadata {
        var order: [String] = []
        var entryByCommit: [String: HistoryEntryRecord] = [:]
        var workloadsPerBase: [String: Set<String>] = [:]
        for item in items {
            let sha = item.entry.measuredCommit
            if entryByCommit[sha] == nil {
                order.append(sha)
            }
            entryByCommit[sha] = item.entry
            workloadsPerBase[item.seriesBase, default: []].insert(item.point.workload)
        }
        return CommitMetadata(
            order: order, entryByCommit: entryByCommit, workloadsPerBase: workloadsPerBase)
    }

    private static func resolveCachedLimits(
        commitSHA: String,
        fallbackEntry: HistoryEntryRecord?,
        repoRoot: URL,
        cache: inout [String: ContractLimits]
    ) -> ContractLimits {
        if let cached = cache[commitSHA] {
            return cached
        }
        let loaded = HistoryLoader.loadContractLimits(
            repoRoot: repoRoot,
            commitSHA: commitSHA,
            fallbackEntry: fallbackEntry
        )
        cache[commitSHA] = loaded
        return loaded
    }

    private static func resolveLatestNoiseBand(items: [SampleItem]) -> NoiseBand? {
        for item in items.reversed() {
            if let base = item.point.baselineValue, let thr = item.point.thresholdPct, thr > 0.0 {
                let margin = abs(base) * (thr / 100.0)
                return NoiseBand(
                    baselineValue: base,
                    lowerBound: base - margin,
                    upperBound: base + margin,
                    thresholdPct: thr
                )
            }
        }
        return nil
    }

    private static func buildSeries(
        items: [SampleItem],
        workloadsPerBase: [String: Set<String>],
        commitIndexBySHA: [String: Int],
        commitOrder: [String],
        limitsByCommit: [DeclaredLimit?]
    ) -> [ChartSeries] {
        var bySeriesCommit: [String: [Int: [SampleItem]]] = [:]
        for item in items {
            let distinctWorkloads = workloadsPerBase[item.seriesBase] ?? []
            let seriesLabel =
                distinctWorkloads.count > 1
                ? "\(item.seriesBase) [\(item.point.workload)]"
                : item.seriesBase
            guard let commitIdx = commitIndexBySHA[item.entry.measuredCommit] else { continue }
            bySeriesCommit[seriesLabel, default: [:]][commitIdx, default: []].append(item)
        }

        return bySeriesCommit.keys.sorted().map { label in
            let byCommit = bySeriesCommit[label] ?? [:]
            let aggPoints = byCommit.keys.sorted().compactMap { commitIdx in
                aggregateBucket(
                    bucket: byCommit[commitIdx] ?? [],
                    commitIdx: commitIdx,
                    shortSHA: String(commitOrder[commitIdx].prefix(7)),
                    declaredLimit: limitsByCommit[commitIdx]
                )
            }
            return ChartSeries(label: label, points: aggPoints)
        }
    }

    private static func aggregateBucket(
        bucket: [SampleItem],
        commitIdx: Int,
        shortSHA: String,
        declaredLimit: DeclaredLimit?
    ) -> AggregatedPoint? {
        guard !bucket.isEmpty else { return nil }
        let sortedValues = bucket.map { $0.point.value }.sorted()
        let median = computeMedian(sortedValues: sortedValues)
        let minVal = bucket.compactMap { $0.point.minValue ?? $0.point.value }.min() ?? median
        let maxVal = bucket.compactMap { $0.point.maxValue ?? $0.point.value }.max() ?? median
        let failed = bucket.contains { isPointFailed($0.point, limit: declaredLimit) }
        let aboveNoise = bucket.contains { isAboveNoiseBand($0.point) }
        return AggregatedPoint(
            commitIndex: commitIdx,
            shortSHA: shortSHA,
            median: median,
            minValue: min(minVal, median),
            maxValue: max(maxVal, median),
            runCount: bucket.count,
            failed: failed,
            aboveNoiseBand: aboveNoise
        )
    }

    private static func isPointFailed(_ point: HistoryValuePoint, limit: DeclaredLimit?) -> Bool {
        if point.outcome == "fail" {
            return true
        }
        guard let limit else { return false }
        let observed = max(point.value, point.maxValue ?? point.value)
        return observed > limit.value
    }

    private static func isAboveNoiseBand(_ point: HistoryValuePoint) -> Bool {
        guard let base = point.baselineValue, let thr = point.thresholdPct else {
            return false
        }
        if base == 0.0 {
            return point.value != 0.0
        }
        return abs((point.value - base) / abs(base) * 100.0) > thr
    }

    private static func resolveDeclaredLimit(
        profile: String,
        metric: String,
        unit: String,
        limits: ContractLimits
    ) -> DeclaredLimit? {
        if peakMetrics.contains(metric), let peak = limits.enginePeakMiB[profile] {
            return DeclaredLimit(
                value: peak, unit: unit.isEmpty ? "MiB" : unit, source: "contract/profiles.yaml")
        }
        if metric == "artifact_bytes", let capMiB = limits.modelArtifactMiB[profile] {
            return DeclaredLimit(
                value: capMiB * mibBytes, unit: "bytes", source: "contract/profiles.yaml")
        }
        return nil
    }

    private static func computeMedian(sortedValues: [Double]) -> Double {
        let mid = sortedValues.count / 2
        return sortedValues.count % 2 == 1
            ? sortedValues[mid] : (sortedValues[mid - 1] + sortedValues[mid]) / 2.0
    }
}
