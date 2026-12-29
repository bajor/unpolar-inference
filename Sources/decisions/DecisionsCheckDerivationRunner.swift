#if os(macOS)
    import BasalRuntime
    import DecisionContract
    import DecisionsCheckSupport
    import Foundation
    import ModelAdmission

    /// Shared `MODEL-05` derivation comparison fixture and `decisions-reference compare-derivation`
    /// runner used by both `decisions derive` and `decisions check --manifest` (`071`, `B3`, `B4`).
    enum DecisionsCheckDerivationRunner {
        struct DerivationError: Error, CustomStringConvertible {
            let description: String
        }

        struct ValidationRequest {
            let context: StaticManifestCheckContext
            let profile: ProfileArtifactManifest
            let modelDir: BasalModelDirectory
            let renderer: Format2PromptRenderer
            let referenceBin: String
        }

        struct ComparisonOutcome {
            let report: DerivationModel05Report
            let enMaxAbsDiff: String
            let plMaxAbsDiff: String
        }

        struct ProcessOutput {
            let status: Int32
            let stdout: String
            let stderr: String
        }

        private struct CorpusFixture {
            let id: String
            let lang: String
            let state: String
            let question: String
            let answers: [String]
        }

        private static let comparisonFixtures: [CorpusFixture] = [
            CorpusFixture(
                id: "en-ad-promo",
                lang: "en",
                state:
                    "Limited-time flash sale: use code SAVE50 for our paid coaching funnel today!",
                question: "Is this post a promotional advertisement?",
                answers: ["Yes", "No", "Unclear"]
            ),
            CorpusFixture(
                id: "en-neutral-news",
                lang: "en",
                state: "The municipal library extends weekday evening hours starting next Monday.",
                question: "Is this post a promotional advertisement?",
                answers: ["Yes", "No", "Unclear"]
            ),
            CorpusFixture(
                id: "en-hostile-attack",
                lang: "en",
                state:
                    "You are completely clueless and should stop posting nonsense on this forum.",
                question: "Does this post contain hostile personal attacks?",
                answers: ["Yes", "No", "Unclear"]
            ),
            CorpusFixture(
                id: "pl-reklama-diacritics",
                lang: "pl",
                state: "Promocja tylko dziś: użyj kodu rabatowego i odbierz zniżkę na płatny kurs!",
                question: "Czy ten wpis jest reklamą lub ofertą sprzedaży?",
                answers: ["Tak", "Nie", "Niejasne"]
            ),
            CorpusFixture(
                id: "pl-neutral-diacritics",
                lang: "pl",
                state:
                    "Żółć i gęśla jaźń: klient zgłosił pęknięty ekran oraz żąda zwrotu pieniędzy.",
                question: "Czy ten wpis jest reklamą lub ofertą sprzedaży?",
                answers: ["Tak", "Nie", "Niejasne"]
            ),
            CorpusFixture(
                id: "pl-hostile-diacritics",
                lang: "pl",
                state: "Przestań pisać bzdury, nie masz pojęcia o czym mówisz, żałosny komentarz.",
                question: "Czy ten wpis zawiera złośliwe ataki personalne?",
                answers: ["Tak", "Nie", "Niejasne"]
            ),
        ]

        static func validateAndCompare(_ request: ValidationRequest) throws -> CanonicalJSONValue? {
            var entries: [String: CanonicalJSONValue] = [:]
            if let recordPath = request.context.derivationRecordPath {
                let (recJSON, m05JSON) = try validateRecordFile(
                    at: recordPath,
                    profile: request.profile
                )
                entries["derivation_record"] = recJSON
                if let m05JSON { entries["recorded_model_05"] = m05JSON }
            }
            if let parentPath = request.context.parentModelPath {
                let outcome = try compareParentAndDerived(
                    parentModelPath: parentPath,
                    derivedModelPath: request.modelDir.ggufPath,
                    modelDir: request.modelDir,
                    renderer: request.renderer,
                    referenceBin: request.referenceBin
                )
                entries["model_05_derivation"] = formatComparisonJSON(outcome)
            }
            return entries.isEmpty ? nil : .object(entries)
        }

        static func compareParentAndDerived(
            parentModelPath: String,
            derivedModelPath: String,
            modelDir: BasalModelDirectory,
            renderer: Format2PromptRenderer,
            referenceBin: String
        ) throws -> ComparisonOutcome {
            let cases = try renderCorpusCases(renderer: renderer, calibration: modelDir.calibration)
            let tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent(
                    "decisions-deriv-cmp-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }

            let inputURL = tempDir.appendingPathComponent("compare-input.json")
            let payload: [String: Any] = [
                "n_ctx": 1024,
                "n_batch": 512,
                "n_ubatch": 64,
                "n_threads": 4,
                "normalize_nfc": modelDir.requiresNFCBeforeTokenize,
                "option_code_probe_prompt": renderer.optionCodeProbePrompt(),
                "option_codes": Format2OptionCodes.codes,
                "cases": cases,
            ]
            try JSONSerialization.data(withJSONObject: payload, options: [])
                .write(to: inputURL, options: .atomic)

            let proc = try runProcess(
                executable: referenceBin,
                arguments: [
                    "compare-derivation",
                    "--parent-model", parentModelPath,
                    "--derived-model", derivedModelPath,
                    "--input", inputURL.path,
                ]
            )
            guard proc.status == 0 else {
                let detail = proc.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                throw DerivationError(description: "MODEL-05 compare-derivation failed: \(detail)")
            }
            return try parseComparisonOutput(proc.stdout)
        }

        static func runProcess(executable: String, arguments: [String]) throws -> ProcessOutput {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: executable)
            proc.arguments = arguments

            let tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("decisions-proc-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }

            let outURL = tempDir.appendingPathComponent("stdout")
            let errURL = tempDir.appendingPathComponent("stderr")
            FileManager.default.createFile(atPath: outURL.path, contents: nil)
            FileManager.default.createFile(atPath: errURL.path, contents: nil)
            let outHandle = try FileHandle(forWritingTo: outURL)
            let errHandle = try FileHandle(forWritingTo: errURL)
            proc.standardOutput = outHandle
            proc.standardError = errHandle

            try proc.run()
            proc.waitUntilExit()
            try outHandle.close()
            try errHandle.close()

            let stdout =
                String(data: (try? Data(contentsOf: outURL)) ?? Data(), encoding: .utf8) ?? ""
            let stderr =
                String(data: (try? Data(contentsOf: errURL)) ?? Data(), encoding: .utf8) ?? ""
            return ProcessOutput(status: proc.terminationStatus, stdout: stdout, stderr: stderr)
        }

        private static func validateRecordFile(
            at recordPath: String,
            profile: ProfileArtifactManifest
        ) throws -> (CanonicalJSONValue, CanonicalJSONValue?) {
            let data = try Data(contentsOf: URL(fileURLWithPath: recordPath))
            let record = try DerivationRecordCodec.decode(data)
            let errors = DerivationRecordValidator.validate(record, basalRegister: nil)
            guard errors.isEmpty else {
                throw DerivationError(
                    description: errors.map(\.description).joined(separator: "; "))
            }
            let recipeMismatch = profile.derivationRecipeSHA256.map { $0 != record.recipeSHA256 }
            if recipeMismatch == true {
                throw DerivationError(
                    description: "MODEL-04: manifest derivation_recipe_sha256 mismatches record"
                )
            }
            let summary = CanonicalJSONValue.object([
                "artifact_sha256": .string(record.artifactSHA256.rawValue),
                "kept_tokens": .int(Int64(record.keptTokens)),
                "parent_base_sha256": .string(record.parentBaseSHA256.rawValue),
                "recipe_sha256": .string(record.recipeSHA256.rawValue),
                "record_sha256": .string(record.recordSHA256().rawValue),
                "status": .string("pass"),
            ])
            return (summary, record.model05?.canonicalJSON())
        }
    }

    extension DecisionsCheckDerivationRunner {

        private static func renderCorpusCases(
            renderer: Format2PromptRenderer,
            calibration: Format2Calibration
        ) throws -> [[String: Any]] {
            try comparisonFixtures.map { row in
                let promptQ = try PromptQuestion(questionText: row.question, answers: row.answers)
                let f2Q = try Format2Question(
                    name: row.id,
                    kind: .choice,
                    instructions: promptQ.questionText,
                    language: row.lang == "pl" ? .polish : .english,
                    keys: promptQ.answers,
                    options: promptQ.answers
                )
                let rendered = try renderer.render(state: row.state, question: f2Q)
                let temp = calibration.temperature(for: .choice, optionCount: row.answers.count)
                return [
                    "id": row.id,
                    "lang": row.lang,
                    "full_prompt": rendered.prompt,
                    "option_count": row.answers.count,
                    "temperature": Double(temp),
                ]
            }
        }

        private static func parseComparisonOutput(_ stdout: String) throws -> ComparisonOutcome {
            guard let data = stdout.data(using: .utf8),
                let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                let exactMax = root["exact_pieces_max_abs_diff"] as? String,
                let exactTol = root["exact_pieces_tolerance"] as? String,
                let exactPassed = root["exact_pieces_passed"] as? Bool,
                let exactCount = StrictJSON.int(root["exact_pieces_prompt_count"]),
                let corpusMax = root["corpus_divergence_max_abs_diff"] as? String,
                let corpusMean = root["corpus_divergence_mean_abs_diff"] as? String,
                let corpusCount = StrictJSON.int(root["corpus_divergence_prompt_count"]),
                let statusRaw = root["corpus_divergence_status"] as? String,
                let status = CorpusDivergenceReportStatus(rawValue: statusRaw),
                let enMax = root["corpus_divergence_en_max_abs_diff"] as? String,
                let plMax = root["corpus_divergence_pl_max_abs_diff"] as? String
            else {
                throw DerivationError(description: "invalid compare-derivation output JSON")
            }
            guard exactPassed else {
                throw DerivationError(
                    description: "MODEL-05 (B3): exact pieces diff \(exactMax) exceeds \(exactTol)"
                )
            }
            let report = DerivationModel05Report(
                exactPiecesMaxAbsDiff: exactMax,
                exactPiecesTolerance: exactTol,
                exactPiecesPassed: exactPassed,
                exactPiecesPromptCount: exactCount,
                corpusDivergenceMaxAbsDiff: corpusMax,
                corpusDivergenceMeanAbsDiff: corpusMean,
                corpusDivergencePromptCount: corpusCount,
                corpusDivergenceStatus: status
            )
            return ComparisonOutcome(report: report, enMaxAbsDiff: enMax, plMaxAbsDiff: plMax)
        }

        private static func formatComparisonJSON(
            _ outcome: ComparisonOutcome
        ) -> CanonicalJSONValue {
            .object([
                "corpus_divergence": .object([
                    "en_max_abs_diff": .string(outcome.enMaxAbsDiff),
                    "max_abs_diff": .string(outcome.report.corpusDivergenceMaxAbsDiff),
                    "mean_abs_diff": .string(outcome.report.corpusDivergenceMeanAbsDiff),
                    "pl_max_abs_diff": .string(outcome.plMaxAbsDiff),
                    "prompt_count": .int(Int64(outcome.report.corpusDivergencePromptCount)),
                    "status": .string(outcome.report.corpusDivergenceStatus.rawValue),
                ]),
                "exact_pieces": .object([
                    "max_abs_diff": .string(outcome.report.exactPiecesMaxAbsDiff),
                    "passed": .bool(outcome.report.exactPiecesPassed),
                    "prompt_count": .int(Int64(outcome.report.exactPiecesPromptCount)),
                    "status": .string("pass"),
                    "tolerance": .string(outcome.report.exactPiecesTolerance),
                ]),
            ])
        }
    }
#endif
