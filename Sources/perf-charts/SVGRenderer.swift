import Foundation

struct PlotGeometry {
    static let width = 880.0
    static let height = 440.0
    static let padLeft = 88.0
    static let padRight = 36.0
    static let padTop = 76.0
    static let padBottom = 104.0

    let plotWidth: Double
    let plotHeight: Double
    let commitCount: Int
    let yMin: Double
    let yMax: Double
    let ySpan: Double

    init(spec: MetricChartSpec) {
        self.plotWidth = Self.width - Self.padLeft - Self.padRight
        self.plotHeight = Self.height - Self.padTop - Self.padBottom
        self.commitCount = spec.commits.count
        let bounds = Self.computeYBounds(spec)
        self.yMin = bounds.0
        self.yMax = bounds.1
        self.ySpan = max(bounds.1 - bounds.0, 1e-9)
    }

    func xCoord(for commitIndex: Int) -> Double {
        if commitCount <= 1 {
            return Self.padLeft + plotWidth / 2.0
        }
        let frac = Double(commitIndex) / Double(commitCount - 1)
        return Self.padLeft + frac * plotWidth
    }

    func yCoord(for value: Double) -> Double {
        let frac = (value - yMin) / ySpan
        return Self.padTop + plotHeight * (1.0 - frac)
    }

    private static func computeYBounds(_ spec: MetricChartSpec) -> (Double, Double) {
        var values: [Double] = []
        for series in spec.series {
            for point in series.points {
                values.append(point.minValue)
                values.append(point.median)
                values.append(point.maxValue)
            }
        }
        if let band = spec.noiseBand {
            values.append(band.lowerBound)
            values.append(band.upperBound)
        }
        if let limit = spec.declaredLimit {
            values.append(limit.value)
        }
        for commitLimit in spec.limitsByCommit {
            if let commitLimit {
                values.append(commitLimit.value)
            }
        }
        guard let rawMin = values.min(), let rawMax = values.max() else {
            return (0.0, 1.0)
        }
        var lower = rawMin >= 0.0 ? min(rawMin, 0.0) : rawMin
        var upper = rawMax
        if abs(upper - lower) < 1e-9 {
            let delta = max(abs(upper) * 0.2, 1.0)
            upper += delta
            if lower < 0.0 { lower -= delta }
        } else {
            let pad = (upper - lower) * 0.12
            upper += pad
            if lower < 0.0 { lower -= pad }
        }
        return (lower, upper)
    }
}

enum SVGRenderer {
    static let seriesColors: [String] = [
        "#1d4ed8",
        "#047857",
        "#7c3aed",
        "#b45309",
        "#0e7490",
        "#be185d",
    ]

    static func render(_ spec: MetricChartSpec) -> String {
        let geom = PlotGeometry(spec: spec)
        var lines = renderHeader(spec: spec, geom: geom)
        appendYAxis(into: &lines, unit: spec.unit, geom: geom)
        appendNoiseBand(into: &lines, band: spec.noiseBand, geom: geom)
        appendDeclaredLimit(into: &lines, spec: spec, geom: geom)
        appendXAxis(into: &lines, commits: spec.commits, geom: geom)
        appendSeries(into: &lines, spec: spec, geom: geom)
        appendLegend(into: &lines, spec: spec)
        lines.append("</svg>")
        return lines.joined(separator: "\n") + "\n"
    }

    private static func renderHeader(spec: MetricChartSpec, geom: PlotGeometry) -> [String] {
        let title = "\(spec.profile) — \(spec.metric) (\(spec.unit))"
        let ariaLabel = ChartFormatting.xmlEscape(title)
        let widthInt = Int(PlotGeometry.width)
        let heightInt = Int(PlotGeometry.height)
        let leftInt = Int(PlotGeometry.padLeft)
        return [
            "<?xml version=\"1.0\" encoding=\"UTF-8\"?>",
            "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"\(widthInt)\" "
                + "height=\"\(heightInt)\" viewBox=\"0 0 \(widthInt) \(heightInt)\" "
                + "role=\"img\" aria-label=\"\(ariaLabel)\" "
                + "data-profile=\"\(ChartFormatting.xmlEscape(spec.profile))\" "
                + "data-metric=\"\(ChartFormatting.xmlEscape(spec.metric))\" "
                + "data-unit=\"\(ChartFormatting.xmlEscape(spec.unit))\">",
            "  <style>",
            "    text { font-family: -apple-system, BlinkMacSystemFont, 'Segoe UI', "
                + "Helvetica, Arial, sans-serif; }",
            "  </style>",
            "  <rect x=\"0\" y=\"0\" width=\"\(widthInt)\" height=\"\(heightInt)\" "
                + "fill=\"#ffffff\" />",
            "  <text x=\"\(leftInt)\" y=\"32\" font-size=\"17\" font-weight=\"700\" "
                + "fill=\"#0f172a\">\(ariaLabel)</text>",
            "  <text x=\"\(leftInt)\" y=\"52\" font-size=\"11\" fill=\"#475569\">"
                + "Measured commits in history order (HIST-02; do not hand-edit)</text>",
            "  <rect x=\"\(ChartFormatting.formatCoord(PlotGeometry.padLeft))\" "
                + "y=\"\(ChartFormatting.formatCoord(PlotGeometry.padTop))\" "
                + "width=\"\(ChartFormatting.formatCoord(geom.plotWidth))\" "
                + "height=\"\(ChartFormatting.formatCoord(geom.plotHeight))\" "
                + "fill=\"#f8fafc\" stroke=\"#cbd5e1\" stroke-width=\"1\" />",
        ]
    }

    private static func appendYAxis(
        into lines: inout [String],
        unit: String,
        geom: PlotGeometry
    ) {
        let tickCount = 5
        lines.append("  <g id=\"y-axis\" data-unit=\"\(ChartFormatting.xmlEscape(unit))\">")
        for idx in 0...tickCount {
            let val = geom.yMin + (geom.yMax - geom.yMin) * (Double(idx) / Double(tickCount))
            let posY = geom.yCoord(for: val)
            let yStr = ChartFormatting.formatCoord(posY)
            lines.append(
                "    <line x1=\"\(ChartFormatting.formatCoord(PlotGeometry.padLeft))\" "
                    + "y1=\"\(yStr)\" "
                    + "x2=\"\(ChartFormatting.formatCoord(PlotGeometry.padLeft + geom.plotWidth))\" "
                    + "y2=\"\(yStr)\" stroke=\"#e2e8f0\" stroke-width=\"1\" />"
            )
            let label = ChartFormatting.xmlEscape(ChartFormatting.formatNumber(val, unit: unit))
            lines.append(
                "    <text x=\"\(ChartFormatting.formatCoord(PlotGeometry.padLeft - 8.0))\" "
                    + "y=\"\(ChartFormatting.formatCoord(posY + 4.0))\" text-anchor=\"end\" "
                    + "font-size=\"11\" fill=\"#475569\">\(label)</text>"
            )
        }
        let unitLabel = ChartFormatting.xmlEscape(unit)
        let midY = PlotGeometry.padTop + geom.plotHeight / 2.0
        lines.append(
            "    <text x=\"18\" y=\"\(ChartFormatting.formatCoord(midY))\" "
                + "text-anchor=\"middle\" font-size=\"12\" font-weight=\"600\" fill=\"#334155\" "
                + "transform=\"rotate(-90 18 \(ChartFormatting.formatCoord(midY)))\">"
                + "\(unitLabel)</text>"
        )
        lines.append("  </g>")
    }

    private static func appendNoiseBand(
        into lines: inout [String],
        band: NoiseBand?,
        geom: PlotGeometry
    ) {
        guard let band else { return }
        let yTop = geom.yCoord(for: band.upperBound)
        let yBottom = geom.yCoord(for: band.lowerBound)
        let bandH = max(yBottom - yTop, 1.0)
        lines.append(
            "  <g id=\"noise-band\" class=\"noise-band\" "
                + "data-baseline=\"\(ChartFormatting.formatCoord(band.baselineValue))\" "
                + "data-threshold-pct=\"\(ChartFormatting.formatCoord(band.thresholdPct))\">"
        )
        lines.append(
            "    <rect x=\"\(ChartFormatting.formatCoord(PlotGeometry.padLeft))\" "
                + "y=\"\(ChartFormatting.formatCoord(yTop))\" "
                + "width=\"\(ChartFormatting.formatCoord(geom.plotWidth))\" "
                + "height=\"\(ChartFormatting.formatCoord(bandH))\" "
                + "fill=\"#93c5fd\" fill-opacity=\"0.22\" />"
        )
        let baseY = ChartFormatting.formatCoord(geom.yCoord(for: band.baselineValue))
        lines.append(
            "    <line x1=\"\(ChartFormatting.formatCoord(PlotGeometry.padLeft))\" "
                + "y1=\"\(baseY)\" "
                + "x2=\"\(ChartFormatting.formatCoord(PlotGeometry.padLeft + geom.plotWidth))\" "
                + "y2=\"\(baseY)\" stroke=\"#60a5fa\" stroke-width=\"1\" "
                + "stroke-dasharray=\"3 3\" />"
        )
        lines.append("  </g>")
    }

    private static func appendDeclaredLimit(
        into lines: inout [String],
        spec: MetricChartSpec,
        geom: PlotGeometry
    ) {
        guard let latestLimit = spec.declaredLimit else { return }
        let valFormatted = ChartFormatting.formatNumber(latestLimit.value, unit: latestLimit.unit)
        let label = ChartFormatting.xmlEscape(
            "Declared limit: \(valFormatted) \(latestLimit.unit) (\(latestLimit.source))"
        )
        lines.append(
            "  <g id=\"declared-limit\" class=\"declared-limit\" "
                + "data-limit=\"\(ChartFormatting.xmlEscape(valFormatted))\" "
                + "data-limit-source=\"\(ChartFormatting.xmlEscape(latestLimit.source))\">"
        )
        let distinctValues = Set(spec.limitsByCommit.compactMap { $0?.value })
        if distinctValues.count <= 1 || spec.commits.count <= 1 {
            let posY = geom.yCoord(for: latestLimit.value)
            let yStr = ChartFormatting.formatCoord(posY)
            lines.append(
                "    <line x1=\"\(ChartFormatting.formatCoord(PlotGeometry.padLeft))\" "
                    + "y1=\"\(yStr)\" "
                    + "x2=\"\(ChartFormatting.formatCoord(PlotGeometry.padLeft + geom.plotWidth))\" "
                    + "y2=\"\(yStr)\" stroke=\"#dc2626\" stroke-width=\"1.8\" "
                    + "stroke-dasharray=\"6 4\" />"
            )
            lines.append(
                "    <text x=\"\(ChartFormatting.formatCoord(PlotGeometry.padLeft + geom.plotWidth - 4.0))\" "
                    + "y=\"\(ChartFormatting.formatCoord(posY - 5.0))\" text-anchor=\"end\" "
                    + "font-size=\"11\" font-weight=\"600\" fill=\"#b91c1c\">\(label)</text>"
            )
        } else {
            appendSteppedDeclaredLimit(into: &lines, spec: spec, geom: geom, label: label)
        }
        lines.append("  </g>")
    }

    private static func appendSteppedDeclaredLimit(
        into lines: inout [String],
        spec: MetricChartSpec,
        geom: PlotGeometry,
        label: String
    ) {
        var coords: [String] = []
        var lastPosY = geom.yCoord(for: spec.declaredLimit?.value ?? 0.0)
        for (idx, commitLimit) in spec.limitsByCommit.enumerated() {
            guard let commitLimit else { continue }
            let posX = geom.xCoord(for: idx)
            let posY = geom.yCoord(for: commitLimit.value)
            if !coords.isEmpty && abs(posY - lastPosY) > 1e-6 {
                coords.append(
                    "\(ChartFormatting.formatCoord(posX)),\(ChartFormatting.formatCoord(lastPosY))")
            }
            coords.append(
                "\(ChartFormatting.formatCoord(posX)),\(ChartFormatting.formatCoord(posY))")
            lastPosY = posY
        }
        if !coords.isEmpty {
            lines.append(
                "    <polyline fill=\"none\" stroke=\"#dc2626\" stroke-width=\"1.8\" "
                    + "stroke-dasharray=\"6 4\" points=\"\(coords.joined(separator: " "))\" />"
            )
            lines.append(
                "    <text x=\"\(ChartFormatting.formatCoord(PlotGeometry.padLeft + geom.plotWidth - 4.0))\" "
                    + "y=\"\(ChartFormatting.formatCoord(lastPosY - 5.0))\" text-anchor=\"end\" "
                    + "font-size=\"11\" font-weight=\"600\" fill=\"#b91c1c\">\(label)</text>"
            )
        }
    }

    private static func appendXAxis(
        into lines: inout [String],
        commits: [CommitSlot],
        geom: PlotGeometry
    ) {
        let axisY = PlotGeometry.padTop + geom.plotHeight
        let axisYStr = ChartFormatting.formatCoord(axisY)
        lines.append("  <g id=\"x-axis\">")
        lines.append(
            "    <line x1=\"\(ChartFormatting.formatCoord(PlotGeometry.padLeft))\" "
                + "y1=\"\(axisYStr)\" "
                + "x2=\"\(ChartFormatting.formatCoord(PlotGeometry.width - PlotGeometry.padRight))\" "
                + "y2=\"\(axisYStr)\" stroke=\"#64748b\" stroke-width=\"1.2\" />"
        )
        for (idx, commit) in commits.enumerated() {
            appendCommitTick(
                into: &lines, commit: commit, posX: geom.xCoord(for: idx), axisY: axisY)
        }
        lines.append("  </g>")
    }

    private static func appendCommitTick(
        into lines: inout [String],
        commit: CommitSlot,
        posX: Double,
        axisY: Double
    ) {
        let xStr = ChartFormatting.formatCoord(posX)
        let axisYStr = ChartFormatting.formatCoord(axisY)
        let tagAttr =
            commit.releaseTags.isEmpty
            ? ""
            : " data-release-tag=\""
                + ChartFormatting.xmlEscape(commit.releaseTags.joined(separator: ","))
                + "\""
        lines.append("    <g class=\"commit-tick\" data-commit=\"\(commit.shortSHA)\"\(tagAttr)>")
        lines.append(
            "      <line x1=\"\(xStr)\" y1=\"\(axisYStr)\" "
                + "x2=\"\(xStr)\" y2=\"\(ChartFormatting.formatCoord(axisY + 5.0))\" "
                + "stroke=\"#64748b\" stroke-width=\"1\" />"
        )
        lines.append(
            "      <text x=\"\(xStr)\" y=\"\(ChartFormatting.formatCoord(axisY + 20.0))\" "
                + "text-anchor=\"middle\" font-size=\"11\" fill=\"#1e293b\">"
                + "\(ChartFormatting.xmlEscape(commit.shortSHA))</text>"
        )
        if !commit.releaseTags.isEmpty {
            let tagText = ChartFormatting.xmlEscape(commit.releaseTags.joined(separator: ", "))
            lines.append(
                "      <text x=\"\(xStr)\" y=\"\(ChartFormatting.formatCoord(axisY + 35.0))\" "
                    + "text-anchor=\"middle\" font-size=\"10\" font-weight=\"700\" "
                    + "fill=\"#047857\">\(tagText)</text>"
            )
        }
        lines.append("    </g>")
    }
}
