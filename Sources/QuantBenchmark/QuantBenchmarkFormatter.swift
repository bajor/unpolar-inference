import DecisionContract

/// Pure, locale-independent JSON and Markdown serializer for `QuantBenchmarkReport` (`B1`).
public enum QuantBenchmarkFormatter: Sendable {
    /// Formats a finite `Double` with fixed decimal places using integer scaling (zero locale drift).
    public static func formatFixed(_ value: Double, places: Int) -> String {
        guard value.isFinite else { return "0" }
        let clampedPlaces = min(9, max(0, places))
        var scale: Double = 1.0
        for _ in 0..<clampedPlaces { scale *= 10.0 }
        let rounded = (value * scale).rounded()
        guard rounded.isFinite && abs(rounded) < Double(UInt64.max / 2) else { return "0" }
        let negative = rounded < 0
        let absUnits = UInt64(abs(rounded))
        let intScale = UInt64(scale)
        let whole = absUnits / intScale
        let frac = absUnits % intScale
        let sign = (negative && absUnits != 0) ? "-" : ""
        if clampedPlaces == 0 {
            return "\(sign)\(whole)"
        }
        let fracText = String(frac)
        let padded =
            String(repeating: "0", count: max(0, clampedPlaces - fracText.count)) + fracText
        return "\(sign)\(whole).\(padded)"
    }

    /// Formats a finite decimal JSON number without trailing fractional zeroes (`0.02`, `1.25`, `0`).
    static func formatJSONNumber(_ value: Double, maxPlaces: Int = 6) -> String {
        let fixed = formatFixed(value, places: maxPlaces)
        guard fixed.contains(".") else { return fixed }
        var trimmed = fixed
        while trimmed.last == "0" {
            trimmed.removeLast()
        }
        if trimmed.last == "." {
            trimmed.removeLast()
        }
        return trimmed == "-0" ? "0" : trimmed
    }

    /// Serializes `report` to deterministic, sorted-key JSON matching `picot-benchmark-golden.schema.json`.
    public static func formatJSON(_ report: QuantBenchmarkReport) -> String {
        let entries: [(String, String)] = [
            ("dataset_kind", escapeString(report.datasetKind.rawValue)),
            ("dataset_sha256", escapeString(report.datasetSHA256.rawValue)),
            ("quantization_variants", formatQuantVariantsArray(report.quantizationVariants)),
            ("reference_model", formatReferenceModel(report.referenceModel)),
            ("schema_version", String(report.schemaVersion)),
            ("thresholds", formatThresholds(report.thresholds)),
            ("vocab_trim_report", formatVocabTrimReport(report.vocabTrimReport)),
        ]
        return formatObject(entries, indent: 0) + "\n"
    }

    /// Renders a deterministic Markdown report with separate Vocab-Trim and Quantization sections.
    public static func formatMarkdown(_ report: QuantBenchmarkReport) -> String {
        var lines = formatMarkdownHeader(report)
        lines.append(contentsOf: formatVocabTrimSection(report.vocabTrimReport))
        lines.append(contentsOf: formatQuantizationSection(report.quantizationVariants))
        lines.append(contentsOf: formatVerdictFooter(report.breachedGates))
        return lines.joined(separator: "\n") + "\n"
    }

    private static func formatMarkdownHeader(_ report: QuantBenchmarkReport) -> [String] {
        let vocab = report.vocabTrimReport
        let ref = report.referenceModel
        return [
            "# `pico-t` Quantization and Polish Vocabulary Benchmark Report",
            "",
            "- **Dataset kind:** `\(report.datasetKind.rawValue)`",
            "- **Dataset SHA-256:** `\(report.datasetSHA256.rawValue)`",
            "- **Samples:** \(vocab.sampleCount) total "
                + "(\(vocab.plSampleCount) PL, \(vocab.enSampleCount) EN)",
            "- **Reference model:** `\(ref.name)` (`\(ref.quantization)`, "
                + "SHA-256 `\(ref.sha256.rawValue)`, "
                + "ECE=\(formatFixed(ref.ece10Bin, places: 4)), "
                + "Brier=\(formatFixed(ref.brierScore, places: 4)))",
            "- **Hard tokenizer gates (Reference 1):** "
                + "`pl_token_inflation_ratio <= "
                + "\(formatJSONNumber(report.thresholds.maxPLTokenInflationRatio))x`, "
                + "`pl_byte_fallback_rate <= "
                + "\(formatPercent(report.thresholds.maxPLByteFallbackRate))`",
            "- **Hard quantization gates (Reference 2):** "
                + "`drift_vs_picot_q8.flip_rate_0_7 <= "
                + "\(formatPercent(report.thresholds.maxQuantFlipRateAt070))`, "
                + "`drift_vs_picot_q8.delta_ece <= "
                + "\(formatJSONNumber(report.thresholds.maxQuantDeltaECE))`",
            "",
        ]
    }

    private static func formatVocabTrimSection(_ vocab: VocabTrimReport) -> [String] {
        [
            "## Vocab-Trim Drift (`pico-t Q8_0` 40k vs `basal-omni-pico Q8_0` 248k)",
            "",
            "| Variant | Artifact (MiB) | PL Inflation | PL Byte-Fallback | ECE (10-bin) "
                + "| Delta ECE vs 248k | Brier | Flip@0.5 | Flip@0.7 | Flip@0.85 "
                + "| p95 Abs Drift | Tokenizer Gates |",
            "|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---|",
            formatVocabTrimRow(vocab),
            "",
            "> Note: `drift_vs_pico_248k` (`Delta ECE`, `Flip@0.5/0.7/0.85`, `p95 Abs Drift`) "
                + "is reported for owner acceptance review and is never pre-gated.",
            "",
        ]
    }

    private static func formatQuantizationSection(
        _ variants: [QuantizationVariantReport]
    ) -> [String] {
        var lines = [
            "## Quantization Drift (`Q5_K_M` / `Q4_K_M` vs `pico-t Q8_0` 40k)",
            "",
            "| Variant | Quant | Artifact (MiB) | ECE (10-bin) | Delta ECE vs pico-t Q8 "
                + "| Brier | Flip@0.5 | Flip@0.7 | Flip@0.85 | p95 Abs Drift "
                + "| Diagnostic Flip@0.7 vs 248k | Quantization Gates |",
            "|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---|",
        ]
        for variant in variants {
            lines.append(formatQuantVariantRow(variant))
        }
        lines.append("")
        return lines
    }

    private static func formatVerdictFooter(_ failures: [QuantBenchmarkGateFailure]) -> [String] {
        guard !failures.isEmpty else { return ["**Overall gate verdict:** PASS"] }
        return ["**Overall gate verdict:** FAIL", "", "Breached gates:"]
            + failures.map { "- `\($0.description)`" }
    }
}

extension QuantBenchmarkFormatter {
    private static func formatPercent(_ value: Double) -> String {
        "\(formatFixed(value * 100.0, places: 2))%"
    }

    private static func formatVocabTrimRow(_ vocab: VocabTrimReport) -> String {
        let drift = vocab.driftVsPico248k
        let verdict = vocab.tokenizerGatesPassed ? "PASS" : "FAIL"
        return "| `\(vocab.variant)` "
            + "| \(formatFixed(vocab.artifactMiB, places: 2)) "
            + "| \(formatFixed(vocab.plTokenInflationRatio, places: 4))x "
            + "| \(formatPercent(vocab.plByteFallbackRate)) "
            + "| \(formatFixed(vocab.ece10Bin, places: 4)) "
            + "| \(formatFixed(drift.deltaECE, places: 4)) "
            + "| \(formatFixed(vocab.brierScore, places: 4)) "
            + "| \(formatPercent(drift.flipRateAt050)) "
            + "| \(formatPercent(drift.flipRateAt070)) "
            + "| \(formatPercent(drift.flipRateAt085)) "
            + "| \(formatFixed(drift.p95AbsProbDrift, places: 4)) "
            + "| **\(verdict)** |"
    }

    private static func formatQuantVariantRow(_ variant: QuantizationVariantReport) -> String {
        let drift = variant.driftVsPicotQ8
        let diagFlip =
            variant.driftVsPico248k.map { formatPercent($0.flipRateAt070) } ?? "n/a"
        let verdict = variant.quantizationGatesPassed ? "PASS" : "FAIL"
        return "| `\(variant.variant)` "
            + "| `\(variant.quantization.rawValue)` "
            + "| \(formatFixed(variant.artifactMiB, places: 2)) "
            + "| \(formatFixed(variant.ece10Bin, places: 4)) "
            + "| \(formatFixed(drift.deltaECE, places: 4)) "
            + "| \(formatFixed(variant.brierScore, places: 4)) "
            + "| \(formatPercent(drift.flipRateAt050)) "
            + "| \(formatPercent(drift.flipRateAt070)) "
            + "| \(formatPercent(drift.flipRateAt085)) "
            + "| \(formatFixed(drift.p95AbsProbDrift, places: 4)) "
            + "| \(diagFlip) "
            + "| **\(verdict)** |"
    }

    private static func formatReferenceModel(_ ref: ReferenceModelSummary) -> String {
        formatObject(
            [
                ("brier_score", formatJSONNumber(ref.brierScore)),
                ("ece_10_bin", formatJSONNumber(ref.ece10Bin)),
                ("name", escapeString(ref.name)),
                ("quantization", escapeString(ref.quantization)),
                ("sha256", escapeString(ref.sha256.rawValue)),
            ],
            indent: 2
        )
    }

    private static func formatThresholds(_ thresholds: QuantBenchmarkGateThresholds) -> String {
        formatObject(
            [
                ("max_pl_byte_fallback_rate", formatJSONNumber(thresholds.maxPLByteFallbackRate)),
                (
                    "max_pl_token_inflation_ratio",
                    formatJSONNumber(thresholds.maxPLTokenInflationRatio)
                ),
                ("max_quant_delta_ece", formatJSONNumber(thresholds.maxQuantDeltaECE)),
                (
                    "max_quant_flip_rate_at_0_7",
                    formatJSONNumber(thresholds.maxQuantFlipRateAt070)
                ),
            ],
            indent: 2
        )
    }

    private static func formatDrift(_ drift: DriftMetrics, indent: Int) -> String {
        formatObject(
            [
                ("delta_ece", formatJSONNumber(drift.deltaECE)),
                ("flip_rate_0_5", formatJSONNumber(drift.flipRateAt050)),
                ("flip_rate_0_7", formatJSONNumber(drift.flipRateAt070)),
                ("flip_rate_0_85", formatJSONNumber(drift.flipRateAt085)),
                ("p95_abs_prob_drift", formatJSONNumber(drift.p95AbsProbDrift)),
            ],
            indent: indent
        )
    }

    private static func formatVocabTrimReport(_ vocab: VocabTrimReport) -> String {
        formatObject(
            [
                ("artifact_mib", formatJSONNumber(vocab.artifactMiB)),
                ("brier_score", formatJSONNumber(vocab.brierScore)),
                ("drift_vs_pico_248k", formatDrift(vocab.driftVsPico248k, indent: 4)),
                ("ece_10_bin", formatJSONNumber(vocab.ece10Bin)),
                ("en_sample_count", String(vocab.enSampleCount)),
                ("pl_byte_fallback_rate", formatJSONNumber(vocab.plByteFallbackRate)),
                ("pl_sample_count", String(vocab.plSampleCount)),
                ("pl_token_inflation_ratio", formatJSONNumber(vocab.plTokenInflationRatio)),
                ("quantization", escapeString(vocab.quantization)),
                ("sample_count", String(vocab.sampleCount)),
                ("sha256", escapeString(vocab.sha256.rawValue)),
                ("tokenizer_gates_passed", vocab.tokenizerGatesPassed ? "true" : "false"),
                ("variant", escapeString(vocab.variant)),
            ],
            indent: 2
        )
    }

    private static func formatQuantVariantsArray(
        _ variants: [QuantizationVariantReport]
    ) -> String {
        let items = variants.map { formatQuantVariant($0) }
        let innerIndent = String(repeating: " ", count: 4)
        let closeIndent = String(repeating: " ", count: 2)
        return "[\n" + items.map { innerIndent + $0 }.joined(separator: ",\n")
            + "\n\(closeIndent)]"
    }

    private static func formatQuantVariant(_ variant: QuantizationVariantReport) -> String {
        var entries: [(String, String)] = [
            ("artifact_mib", formatJSONNumber(variant.artifactMiB)),
            ("brier_score", formatJSONNumber(variant.brierScore)),
        ]
        if let diag = variant.driftVsPico248k {
            entries.append(("drift_vs_pico_248k", formatDrift(diag, indent: 6)))
        }
        entries.append(contentsOf: [
            ("drift_vs_picot_q8", formatDrift(variant.driftVsPicotQ8, indent: 6)),
            ("ece_10_bin", formatJSONNumber(variant.ece10Bin)),
            ("en_sample_count", String(variant.enSampleCount)),
            ("pl_sample_count", String(variant.plSampleCount)),
            ("quantization", escapeString(variant.quantization.rawValue)),
            ("quantization_gates_passed", variant.quantizationGatesPassed ? "true" : "false"),
            ("sample_count", String(variant.sampleCount)),
            ("sha256", escapeString(variant.sha256.rawValue)),
            ("variant", escapeString(variant.variant)),
        ])
        return formatObject(entries, indent: 4)
    }

    private static func formatObject(_ entries: [(String, String)], indent: Int) -> String {
        let sorted = entries.sorted { $0.0 < $1.0 }
        let fieldPad = String(repeating: " ", count: indent + 2)
        let closePad = String(repeating: " ", count: indent)
        let body = sorted.map { "\(fieldPad)\(escapeString($0.0)): \($0.1)" }
            .joined(separator: ",\n")
        return "{\n\(body)\n\(closePad)}"
    }

    private static func escapeString(_ text: String) -> String {
        CanonicalJSONValue.string(text).canonicalString()
    }
}
