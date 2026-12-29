#if os(macOS)
    import DecisionContract
    import DecisionsCheckSupport
    import Foundation
    import LlamaReference

    /// Metal-free `LlamaReference` comparator measuring both `MODEL-05` derivation numbers (`071`):
    /// 1. Identical token pieces (`<= 0.01`, `B3`): derived token pieces mapped to parent IDs.
    /// 2. Corpus divergence (`B4`): each model tokenizes the fixture corpus natively; reported
    ///    strictly as `reported_for_owner_decision` and never labeled within tolerance.
    enum ReferenceDerivationCompare {
        struct PromptCase {
            let lang: String
            let fullPrompt: String
            let optionCount: Int
            let temperature: Float
        }

        struct Input {
            let config: ReferenceLlamaSupport.ContextConfig
            let cases: [PromptCase]
        }

        private struct DerivedEvalSnapshot {
            let casePieces: [[String]]
            let probs: [[Float]]
        }

        private struct ParentEvalSnapshot {
            let exactPiecesProbs: [[Float]]
            let nativeProbs: [[Float]]
        }

        private struct CompareError: Error, CustomStringConvertible {
            let description: String
        }

        static let exactPiecesTolerance: Double = 0.01

        static func run(
            parentModelPath: String,
            derivedModelPath: String,
            inputPath: String,
            writeError: (String) -> Void
        ) -> Int32 {
            guard let input = parseInput(at: inputPath, writeError: writeError) else {
                return 2
            }
            do {
                let derived = try evaluateDerived(modelPath: derivedModelPath, input: input)
                let parent = try evaluateParent(
                    modelPath: parentModelPath,
                    input: input,
                    derived: derived
                )
                let payload = try buildSummary(input: input, derived: derived, parent: parent)
                print(payload.json.canonicalString())
                return payload.exactPiecesPassed ? 0 : 1
            } catch {
                writeError("decisions-reference compare-derivation: \(error)")
                return 1
            }
        }
    }

    extension ReferenceDerivationCompare {
        private struct SummaryPayload {
            let json: CanonicalJSONValue
            let exactPiecesPassed: Bool
        }

        private static func evaluateDerived(
            modelPath: String,
            input: Input
        ) throws -> DerivedEvalSnapshot {
            try ReferenceLlamaSupport.withLoadedContext(
                modelPath: modelPath,
                config: input.config
            ) { vocab, evalCtx in
                var allPieces: [[String]] = []
                var allProbs: [[Float]] = []
                for item in input.cases {
                    let tokens = try ReferenceLlamaSupport.tokenize(
                        vocab: vocab,
                        text: item.fullPrompt,
                        normalizeNFC: input.config.normalizeNFC
                    )
                    allPieces.append(try extractPieces(vocab: vocab, tokens: tokens))
                    allProbs.append(
                        try ReferenceLlamaSupport.decodeAndReadProbs(
                            evalCtx,
                            tokens: tokens,
                            optionCount: item.optionCount,
                            temperature: item.temperature
                        )
                    )
                }
                return DerivedEvalSnapshot(casePieces: allPieces, probs: allProbs)
            }
        }

        private static func extractPieces(
            vocab: OpaquePointer,
            tokens: [Int32]
        ) throws -> [String] {
            try tokens.map { tid -> String in
                guard let cstr = llama_vocab_get_text(vocab, tid) else {
                    throw CompareError(description: "missing piece text for token \(tid)")
                }
                return String(cString: cstr)
            }
        }

        private static func buildPieceLookup(
            vocab: OpaquePointer,
            vocabSize: Int
        ) -> [String: Int32] {
            var map: [String: Int32] = [:]
            map.reserveCapacity(vocabSize)
            for tid in 0..<Int32(vocabSize) {
                if let cstr = llama_vocab_get_text(vocab, tid) {
                    let piece = String(cString: cstr)
                    if map[piece] == nil { map[piece] = tid }
                }
            }
            return map
        }

        private static func evaluateParent(
            modelPath: String,
            input: Input,
            derived: DerivedEvalSnapshot
        ) throws -> ParentEvalSnapshot {
            try ReferenceLlamaSupport.withLoadedContext(
                modelPath: modelPath,
                config: input.config
            ) { vocab, evalCtx in
                let pieceToID = buildPieceLookup(vocab: vocab, vocabSize: evalCtx.vocabSize)
                var exactProbs: [[Float]] = []
                var nativeProbs: [[Float]] = []
                for (idx, item) in input.cases.enumerated() {
                    let mappedIDs = try derived.casePieces[idx].map { piece -> Int32 in
                        guard let parentID = pieceToID[piece] else {
                            throw CompareError(description: "piece '\(piece)' absent from parent")
                        }
                        return parentID
                    }
                    let exact = try ReferenceLlamaSupport.decodeAndReadProbs(
                        evalCtx,
                        tokens: mappedIDs,
                        optionCount: item.optionCount,
                        temperature: item.temperature
                    )
                    exactProbs.append(exact)
                    let nativeIDs = try ReferenceLlamaSupport.tokenize(
                        vocab: vocab,
                        text: item.fullPrompt,
                        normalizeNFC: input.config.normalizeNFC
                    )
                    let native =
                        nativeIDs == mappedIDs
                        ? exact
                        : try ReferenceLlamaSupport.decodeAndReadProbs(
                            evalCtx,
                            tokens: nativeIDs,
                            optionCount: item.optionCount,
                            temperature: item.temperature
                        )
                    nativeProbs.append(native)
                }
                return ParentEvalSnapshot(exactPiecesProbs: exactProbs, nativeProbs: nativeProbs)
            }
        }

        private struct DiffAccumulator {
            var exactMax = 0.0
            var exactAllFinite = true
            var corpusMax = 0.0
            var corpusSum = 0.0
            var enMax = 0.0
            var plMax = 0.0
            var corpusAllFinite = true

            mutating func recordCase(
                lang: String,
                derived: [Float],
                exact: [Float],
                native: [Float]
            ) {
                var caseCorpusMax = 0.0
                for optIdx in 0..<derived.count {
                    let dVal = derived[optIdx]
                    let eVal = exact[optIdx]
                    let nVal = native[optIdx]
                    if !dVal.isFinite || !eVal.isFinite {
                        exactAllFinite = false
                    } else {
                        exactMax = max(exactMax, abs(Double(dVal) - Double(eVal)))
                    }
                    if !dVal.isFinite || !nVal.isFinite {
                        corpusAllFinite = false
                    } else {
                        caseCorpusMax = max(caseCorpusMax, abs(Double(dVal) - Double(nVal)))
                    }
                }
                corpusMax = max(corpusMax, caseCorpusMax)
                corpusSum += caseCorpusMax
                if lang == "pl" {
                    plMax = max(plMax, caseCorpusMax)
                } else {
                    enMax = max(enMax, caseCorpusMax)
                }
            }
        }

        private static func buildSummary(
            input: Input,
            derived: DerivedEvalSnapshot,
            parent: ParentEvalSnapshot
        ) throws -> SummaryPayload {
            var acc = DiffAccumulator()
            for (idx, item) in input.cases.enumerated() {
                acc.recordCase(
                    lang: item.lang,
                    derived: derived.probs[idx],
                    exact: parent.exactPiecesProbs[idx],
                    native: parent.nativeProbs[idx]
                )
            }
            guard acc.corpusAllFinite else {
                throw CompareError(description: "non-finite probability during corpus comparison")
            }
            let count = input.cases.count
            let exactPassed = acc.exactAllFinite && acc.exactMax <= exactPiecesTolerance
            let meanDiv = count > 0 ? acc.corpusSum / Double(count) : 0.0
            let json = CanonicalJSONValue.object([
                "corpus_divergence_en_max_abs_diff": .string(String(format: "%.7f", acc.enMax)),
                "corpus_divergence_max_abs_diff": .string(String(format: "%.7f", acc.corpusMax)),
                "corpus_divergence_mean_abs_diff": .string(String(format: "%.7f", meanDiv)),
                "corpus_divergence_pl_max_abs_diff": .string(String(format: "%.7f", acc.plMax)),
                "corpus_divergence_prompt_count": .int(Int64(count)),
                "corpus_divergence_status": .string(
                    CorpusDivergenceReportStatus.reportedForOwnerDecision.rawValue
                ),
                "exact_pieces_all_finite": .bool(acc.exactAllFinite),
                "exact_pieces_max_abs_diff": .string(String(format: "%.7f", acc.exactMax)),
                "exact_pieces_passed": .bool(exactPassed),
                "exact_pieces_prompt_count": .int(Int64(count)),
                "exact_pieces_tolerance": .string(String(format: "%.2f", exactPiecesTolerance)),
            ])
            return SummaryPayload(json: json, exactPiecesPassed: exactPassed)
        }

        private static func parseInput(
            at path: String,
            writeError: (String) -> Void
        ) -> Input? {
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
                let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                let nCtx = StrictJSON.int(root["n_ctx"]),
                let nBatch = StrictJSON.int(root["n_batch"]),
                let nUbatch = StrictJSON.int(root["n_ubatch"]),
                let nThreads = StrictJSON.int(root["n_threads"]),
                let normalizeNFC = root["normalize_nfc"] as? Bool,
                let probePrompt = root["option_code_probe_prompt"] as? String,
                let optionCodes = root["option_codes"] as? [String],
                let rawCases = root["cases"] as? [[String: Any]]
            else {
                writeError("decisions-reference compare-derivation: invalid input JSON '\(path)'")
                return nil
            }
            var parsed: [PromptCase] = []
            for row in rawCases {
                guard let lang = row["lang"] as? String,
                    let prompt = row["full_prompt"] as? String,
                    let optCount = StrictJSON.int(row["option_count"]),
                    let tempNum = row["temperature"] as? NSNumber
                else {
                    writeError("decisions-reference compare-derivation: malformed case entry")
                    return nil
                }
                parsed.append(
                    PromptCase(
                        lang: lang,
                        fullPrompt: prompt,
                        optionCount: optCount,
                        temperature: tempNum.floatValue
                    )
                )
            }
            let config = ReferenceLlamaSupport.ContextConfig(
                nCtx: nCtx,
                nBatch: nBatch,
                nUbatch: nUbatch,
                nThreads: nThreads,
                normalizeNFC: normalizeNFC,
                optionCodeProbePrompt: probePrompt,
                optionCodes: optionCodes
            )
            return Input(config: config, cases: parsed)
        }
    }
#endif
