#if os(macOS)
    import BasalRuntime
    import DecisionContract
    import DecisionsCheckSupport
    import Foundation
    import ModelAdmission
    import RuntimeExperiments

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

        struct ComparisonRequest {
            let parentModelPath: String
            let derivedModelPath: String
            let modelDir: BasalModelDirectory
            let renderer: Format2PromptRenderer
            let referenceBin: String
            let settings: RuntimeSettings
        }

        static func resolveComparisonSettings(contractDir: String?) throws -> RuntimeSettings {
            try resolveComparisonSettings(
                from: try ContractPackageLoader.load(explicitPath: contractDir)
            )
        }

        static func resolveComparisonSettings(
            from pkg: LoadedContractPackage
        ) throws -> RuntimeSettings {
            guard let spec = pkg.profiles[.iosDecision] else {
                throw DerivationError(description: "missing ios-decision profile in contract")
            }
            let defaults = ExperimentalEnvelopeOverride.preQualificationDefaults(for: .iosDecision)
            return try defaults.resolveSettings(
                for: .iosDecision,
                slice: .iosArm64,
                baseEnvelope: spec.envelope
            )
        }

        static func validateAndCompare(_ request: ValidationRequest) throws -> CanonicalJSONValue? {
            var entries: [String: CanonicalJSONValue] = [:]
            var validatedRecord: DerivationRecord?
            if let recordPath = request.context.derivationRecordPath {
                let validated = try validateRecordFile(
                    at: recordPath,
                    request: request
                )
                validatedRecord = validated.record
                entries["derivation_record"] = validated.summary
                if let m05JSON = validated.recordedModel05 {
                    entries["recorded_model_05"] = m05JSON
                }
            }
            if let parentPath = request.context.parentModelPath {
                try verifyParentModelDigest(
                    parentPath: parentPath,
                    profile: request.profile,
                    record: validatedRecord
                )
                let settings = try resolveComparisonSettings(from: request.context.contractPackage)
                let outcome = try compareParentAndDerived(
                    ComparisonRequest(
                        parentModelPath: parentPath,
                        derivedModelPath: request.modelDir.ggufPath,
                        modelDir: request.modelDir,
                        renderer: request.renderer,
                        referenceBin: request.referenceBin,
                        settings: settings
                    )
                )
                entries["model_05_derivation"] = formatComparisonJSON(outcome)
            }
            return entries.isEmpty ? nil : .object(entries)
        }

        static func compareParentAndDerived(
            _ request: ComparisonRequest,
            throwOnExactPiecesFailure: Bool = true
        ) throws -> ComparisonOutcome {
            let cases = try renderCorpusCases(
                renderer: request.renderer, calibration: request.modelDir.calibration
            )
            let tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent(
                    "decisions-deriv-cmp-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }

            let inputURL = tempDir.appendingPathComponent("compare-input.json")
            let payload: [String: Any] = [
                "n_ctx": request.settings.nCtx,
                "n_batch": request.settings.nBatch,
                "n_ubatch": request.settings.nUbatch,
                "n_threads": request.settings.nThreads,
                "normalize_nfc": request.modelDir.requiresNFCBeforeTokenize,
                "option_code_probe_prompt": request.renderer.optionCodeProbePrompt(),
                "option_codes": Format2OptionCodes.codes,
                "cases": cases,
            ]
            try JSONSerialization.data(withJSONObject: payload, options: [])
                .write(to: inputURL, options: .atomic)

            let proc = try DecisionsCheckRuntimeRunner.spawnProcess(
                executable: request.referenceBin,
                arguments: [
                    "compare-derivation",
                    "--parent-model", request.parentModelPath,
                    "--derived-model", request.derivedModelPath,
                    "--input", inputURL.path,
                ]
            )
            if proc.status != 0 {
                if !throwOnExactPiecesFailure {
                    let parsed = try? parseComparisonOutput(
                        proc.stdout, throwOnExactPiecesFailure: false
                    )
                    if let parsed { return parsed }
                }
                let detail = [proc.stderr, proc.stdout]
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                    .joined(separator: " | ")
                throw DerivationError(description: "MODEL-05 compare-derivation failed: \(detail)")
            }
            return try parseComparisonOutput(
                proc.stdout, throwOnExactPiecesFailure: throwOnExactPiecesFailure
            )
        }
    }

    extension DecisionsCheckDerivationRunner {
        private static func verifyParentModelDigest(
            parentPath: String,
            profile: ProfileArtifactManifest,
            record: DerivationRecord?
        ) throws {
            let snap = try ArtifactMetadataReader.streamDigest(of: URL(fileURLWithPath: parentPath))
            if let record, snap.sha256 != record.parentBaseSHA256 {
                throw DerivationError(
                    description:
                        "MODEL-04: --parent-model digest \(snap.sha256) mismatches "
                        + "record parent_base_sha256 \(record.parentBaseSHA256)"
                )
            }
            if snap.sha256 != profile.basalBaseSHA256 {
                throw DerivationError(
                    description:
                        "MODEL-04: --parent-model digest \(snap.sha256) mismatches "
                        + "manifest basal_base_sha256 \(profile.basalBaseSHA256)"
                )
            }
        }

        private struct ValidatedRecordSummary {
            let record: DerivationRecord
            let summary: CanonicalJSONValue
            let recordedModel05: CanonicalJSONValue?
        }

        private static func validateRecordFile(
            at recordPath: String,
            request: ValidationRequest
        ) throws -> ValidatedRecordSummary {
            let data = try Data(contentsOf: URL(fileURLWithPath: recordPath))
            let record = try DerivationRecordCodec.decode(data)
            let errors = DerivationRecordValidator.validate(
                record,
                basalRegister: request.context.contractPackage.basalRegister,
                requireModel05: true
            )
            guard errors.isEmpty else {
                throw DerivationError(
                    description: errors.map(\.description).joined(separator: "; "))
            }
            try verifyRecordManifestBindings(record: record, request: request)
            let summary = CanonicalJSONValue.object([
                "artifact_sha256": .string(record.artifactSHA256.rawValue),
                "kept_tokens": .int(Int64(record.keptTokens)),
                "parent_base_sha256": .string(record.parentBaseSHA256.rawValue),
                "recipe_sha256": .string(record.recipeSHA256.rawValue),
                "record_sha256": .string(record.recordSHA256().rawValue),
                "status": .string("pass"),
            ])
            return ValidatedRecordSummary(
                record: record,
                summary: summary,
                recordedModel05: record.model05?.canonicalJSON()
            )
        }

        private static func verifyRecordManifestBindings(
            record: DerivationRecord,
            request: ValidationRequest
        ) throws {
            let profile = request.profile
            guard record.parentBaseSHA256 == profile.basalBaseSHA256 else {
                throw DerivationError(
                    description: "MODEL-04: manifest basal_base_sha256 mismatches record")
            }
            guard profile.derivationRecipeSHA256 == record.recipeSHA256 else {
                throw DerivationError(
                    description: "MODEL-04: manifest derivation_recipe_sha256 mismatches record")
            }
            guard profile.derivationRecordSHA256 == record.recordSHA256() else {
                throw DerivationError(
                    description: "MODEL-04: manifest derivation_record_sha256 mismatches record")
            }
            let blobsByPath = Dictionary(
                uniqueKeysWithValues: request.context.manifest.blobs.map { ($0.path, $0) }
            )
            guard blobsByPath[profile.modelPath]?.sha256 == record.artifactSHA256 else {
                throw DerivationError(
                    description: "MODEL-04: manifest model blob sha256 mismatches record")
            }
            guard blobsByPath[profile.tokenizerPath]?.sha256 == record.tokenizerSHA256 else {
                throw DerivationError(
                    description: "MODEL-04: manifest tokenizer blob sha256 mismatches record")
            }
        }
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
                    "lang": row.lang,
                    "full_prompt": rendered.prompt,
                    "option_count": row.answers.count,
                    "temperature": Double(temp),
                ]
            }
        }

        private static func parseComparisonOutput(
            _ stdout: String,
            throwOnExactPiecesFailure: Bool
        ) throws -> ComparisonOutcome {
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
            if throwOnExactPiecesFailure && !exactPassed {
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
                corpusDivergenceEnMaxAbsDiff: enMax,
                corpusDivergencePlMaxAbsDiff: plMax,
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
