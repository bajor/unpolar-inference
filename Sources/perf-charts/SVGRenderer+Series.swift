import Foundation

extension SVGRenderer {
    static func appendSeries(
        into lines: inout [String],
        spec: MetricChartSpec,
        geom: PlotGeometry
    ) {
        for (idx, series) in spec.series.enumerated() {
            let color = seriesColors[idx % seriesColors.count]
            let labelAttr = ChartFormatting.xmlEscape(series.label)
            lines.append("  <g class=\"series\" data-series=\"\(labelAttr)\" stroke=\"\(color)\">")
            if series.points.count >= 2 {
                let coords = series.points.map { point in
                    "\(ChartFormatting.formatCoord(geom.xCoord(for: point.commitIndex))),"
                        + "\(ChartFormatting.formatCoord(geom.yCoord(for: point.median)))"
                }.joined(separator: " ")
                lines.append(
                    "    <polyline fill=\"none\" stroke=\"\(color)\" stroke-width=\"2\" "
                        + "points=\"\(coords)\" />"
                )
            }
            for point in series.points {
                appendPoint(
                    into: &lines,
                    point: point,
                    unit: spec.unit,
                    color: color,
                    geom: geom
                )
            }
            lines.append("  </g>")
        }
    }

    private static func appendPoint(
        into lines: inout [String],
        point: AggregatedPoint,
        unit: String,
        color: String,
        geom: PlotGeometry
    ) {
        let posX = geom.xCoord(for: point.commitIndex)
        let pyMed = geom.yCoord(for: point.median)
        let pyMin = geom.yCoord(for: point.minValue)
        let pyMax = geom.yCoord(for: point.maxValue)
        let xStr = ChartFormatting.formatCoord(posX)
        let medStr = ChartFormatting.formatNumber(point.median, unit: unit)
        let minStr = ChartFormatting.formatNumber(point.minValue, unit: unit)
        let maxStr = ChartFormatting.formatNumber(point.maxValue, unit: unit)
        let outcomeAttr = point.failed ? "fail" : "pass"

        lines.append(
            "    <g class=\"point\" data-commit=\"\(point.shortSHA)\" "
                + "data-median=\"\(medStr)\" data-min=\"\(minStr)\" "
                + "data-max=\"\(maxStr)\" data-runs=\"\(point.runCount)\" "
                + "data-outcome=\"\(outcomeAttr)\" "
                + "data-above-noise-band=\"\(point.aboveNoiseBand ? "true" : "false")\">"
        )
        if abs(point.maxValue - point.minValue) > 1e-9 {
            appendMinMaxWhisker(
                into: &lines,
                posX: posX,
                pyMin: pyMin,
                pyMax: pyMax,
                color: color
            )
        }
        if point.aboveNoiseBand {
            lines.append(
                "      <circle class=\"above-noise-band\" cx=\"\(xStr)\" "
                    + "cy=\"\(ChartFormatting.formatCoord(pyMed))\" r=\"7\" "
                    + "fill=\"none\" stroke=\"#d97706\" stroke-width=\"1.6\" />"
            )
        }
        appendPointMarker(
            into: &lines,
            posX: posX,
            pyMed: pyMed,
            failed: point.failed,
            color: color
        )
        lines.append("    </g>")
    }

    private static func appendMinMaxWhisker(
        into lines: inout [String],
        posX: Double,
        pyMin: Double,
        pyMax: Double,
        color: String
    ) {
        let xStr = ChartFormatting.formatCoord(posX)
        let leftX = ChartFormatting.formatCoord(posX - 4.0)
        let rightX = ChartFormatting.formatCoord(posX + 4.0)
        let maxY = ChartFormatting.formatCoord(pyMax)
        let minY = ChartFormatting.formatCoord(pyMin)
        lines.append(
            "      <line class=\"minmax-bar\" x1=\"\(xStr)\" y1=\"\(maxY)\" "
                + "x2=\"\(xStr)\" y2=\"\(minY)\" stroke=\"\(color)\" stroke-width=\"1.4\" />"
        )
        lines.append(
            "      <line x1=\"\(leftX)\" y1=\"\(maxY)\" x2=\"\(rightX)\" y2=\"\(maxY)\" "
                + "stroke=\"\(color)\" stroke-width=\"1.4\" />"
        )
        lines.append(
            "      <line x1=\"\(leftX)\" y1=\"\(minY)\" x2=\"\(rightX)\" y2=\"\(minY)\" "
                + "stroke=\"\(color)\" stroke-width=\"1.4\" />"
        )
    }

    private static func appendPointMarker(
        into lines: inout [String],
        posX: Double,
        pyMed: Double,
        failed: Bool,
        color: String
    ) {
        if failed {
            let leftX = ChartFormatting.formatCoord(posX - 5.0)
            let rightX = ChartFormatting.formatCoord(posX + 5.0)
            let topY = ChartFormatting.formatCoord(pyMed - 5.0)
            let bottomY = ChartFormatting.formatCoord(pyMed + 5.0)
            lines.append(
                "      <path class=\"failed-run\" "
                    + "d=\"M \(leftX) \(topY) L \(rightX) \(bottomY) "
                    + "M \(rightX) \(topY) L \(leftX) \(bottomY)\" "
                    + "stroke=\"#dc2626\" stroke-width=\"2.2\" fill=\"none\" />"
            )
            return
        }
        lines.append(
            "      <circle class=\"median-point\" cx=\"\(ChartFormatting.formatCoord(posX))\" "
                + "cy=\"\(ChartFormatting.formatCoord(pyMed))\" r=\"4\" "
                + "fill=\"\(color)\" stroke=\"#ffffff\" stroke-width=\"1.2\" />"
        )
    }

    static func appendLegend(into lines: inout [String], spec: MetricChartSpec) {
        var curY = PlotGeometry.height - 34.0
        var curX = PlotGeometry.padLeft
        let maxRight = PlotGeometry.width - PlotGeometry.padRight
        lines.append("  <g id=\"legend\">")
        for (idx, series) in spec.series.enumerated() {
            let color = seriesColors[idx % seriesColors.count]
            let label = ChartFormatting.xmlEscape(series.label)
            let itemWidth = Double(series.label.count) * 6.4 + 28.0
            if curX > PlotGeometry.padLeft && curX + itemWidth > maxRight {
                curX = PlotGeometry.padLeft
                curY += 15.0
            }
            lines.append(
                "    <circle cx=\"\(ChartFormatting.formatCoord(curX + 5.0))\" "
                    + "cy=\"\(ChartFormatting.formatCoord(curY - 4.0))\" r=\"4\" "
                    + "fill=\"\(color)\" />"
            )
            lines.append(
                "    <text x=\"\(ChartFormatting.formatCoord(curX + 14.0))\" "
                    + "y=\"\(ChartFormatting.formatCoord(curY))\" font-size=\"10.5\" "
                    + "fill=\"#1e293b\">\(label)</text>"
            )
            curX += itemWidth
        }
        appendLegendFooter(
            into: &lines, hasNoiseBand: spec.noiseBand != nil, curX: &curX, curY: &curY,
            maxRight: maxRight)
        lines.append("  </g>")
    }

    private static func appendLegendFooter(
        into lines: inout [String],
        hasNoiseBand: Bool,
        curX: inout Double,
        curY: inout Double,
        maxRight: Double
    ) {
        if hasNoiseBand {
            if curX + 92.0 > maxRight {
                curX = PlotGeometry.padLeft
                curY += 15.0
            }
            lines.append(
                "    <rect x=\"\(ChartFormatting.formatCoord(curX))\" "
                    + "y=\"\(ChartFormatting.formatCoord(curY - 9.0))\" width=\"12\" height=\"10\" "
                    + "fill=\"#93c5fd\" fill-opacity=\"0.35\" stroke=\"#60a5fa\" "
                    + "stroke-width=\"0.8\" />"
            )
            lines.append(
                "    <text x=\"\(ChartFormatting.formatCoord(curX + 17.0))\" "
                    + "y=\"\(ChartFormatting.formatCoord(curY))\" font-size=\"10.5\" "
                    + "fill=\"#334155\">noise band</text>"
            )
            curX += 92.0
        }
        if curX + 180.0 > maxRight {
            curX = PlotGeometry.padLeft
            curY += 15.0
        }
        lines.append(
            "    <text x=\"\(ChartFormatting.formatCoord(curX))\" "
                + "y=\"\(ChartFormatting.formatCoord(curY))\" font-size=\"10.5\" "
                + "fill=\"#64748b\">X = failed run | bars = min/max</text>"
        )
    }
}
