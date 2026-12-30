import Foundation

struct HistoryValuePoint: Equatable, Sendable {
    let metric: String
    let unit: String
    let value: Double
    let minValue: Double?
    let maxValue: Double?
    let profile: String
    let workload: String
    let thresholdPct: Double?
    let baselineValue: Double?
    let outcome: String
}

struct HistoryEntryRecord: Equatable, Sendable {
    let fileName: String
    let recordedAtUTC: String
    let measuredCommit: String
    let codeTreeHash: String?
    let deviceOrHost: String
    let build: String?
    let values: [HistoryValuePoint]
    let snapshotEnginePeakMiB: [String: Double]
    let snapshotModelArtifactMiB: [String: Double]
}

struct CommitSlot: Equatable, Sendable {
    let shortSHA: String
    let releaseTags: [String]
}

struct AggregatedPoint: Equatable, Sendable {
    let commitIndex: Int
    let shortSHA: String
    let median: Double
    let minValue: Double
    let maxValue: Double
    let runCount: Int
    let failed: Bool
    let aboveNoiseBand: Bool
}

struct ChartSeries: Equatable, Sendable {
    let label: String
    let points: [AggregatedPoint]
}

struct NoiseBand: Equatable, Sendable {
    let baselineValue: Double
    let lowerBound: Double
    let upperBound: Double
    let thresholdPct: Double
}

struct DeclaredLimit: Equatable, Sendable {
    let value: Double
    let unit: String
    let source: String
}

struct MetricChartSpec: Equatable, Sendable {
    let profile: String
    let metric: String
    let unit: String
    let commits: [CommitSlot]
    let series: [ChartSeries]
    let noiseBand: NoiseBand?
    let declaredLimit: DeclaredLimit?
    let limitsByCommit: [DeclaredLimit?]
}

enum ChartFormatting {
    static let posixLocale = Locale(identifier: "en_US_POSIX")

    static func formatNumber(_ value: Double, unit: String) -> String {
        if unit == "bytes" || unit == "count" {
            if abs(value.rounded() - value) < 1e-6 {
                return String(format: "%.0f", locale: posixLocale, value)
            }
        }
        if unit == "prob" {
            if abs(value) < 1e-9 {
                return "0"
            }
            return String(format: "%.6f", locale: posixLocale, value)
        }
        if abs(value) >= 1000.0 && abs(value.rounded() - value) < 1e-4 {
            return String(format: "%.0f", locale: posixLocale, value)
        }
        return String(format: "%.2f", locale: posixLocale, value)
    }

    static func formatCoord(_ value: Double) -> String {
        String(format: "%.2f", locale: posixLocale, value)
    }

    static func xmlEscape(_ text: String) -> String {
        var result = ""
        result.reserveCapacity(text.count)
        for character in text {
            switch character {
            case "&":
                result.append("&amp;")
            case "<":
                result.append("&lt;")
            case ">":
                result.append("&gt;")
            case "\"":
                result.append("&quot;")
            case "'":
                result.append("&apos;")
            default:
                result.append(character)
            }
        }
        return result
    }
}
