#if os(macOS)
    import DecisionContract
    import DecisionsCheckSupport
    import Foundation

    /// Metal-free `LlamaReference` batch scorer for `decisions benchmark-quant` (`071b`, `PERF-08`).
    enum ReferenceBatchScorer {
        struct PromptCase {
            let fullPrompt: String
            let optionCount: Int
            let temperature: Float
        }

        struct Input {
            let config: ReferenceLlamaSupport.ContextConfig
            let cases: [PromptCase]
        }

        static func run(
            modelPath: String,
            inputPath: String,
            writeError: (String) -> Void
        ) -> Int32 {
            guard let input = parseInput(at: inputPath, writeError: writeError) else {
                return 2
            }
            do {
                let (probs, tokenCounts) = try ReferenceLlamaSupport.withLoadedContext(
                    modelPath: modelPath,
                    config: input.config
                ) { vocab, evalCtx in
                    var allProbs: [[Float]] = []
                    var allTokenCounts: [Int] = []
                    allProbs.reserveCapacity(input.cases.count)
                    allTokenCounts.reserveCapacity(input.cases.count)
                    for item in input.cases {
                        let tokens = try ReferenceLlamaSupport.tokenize(
                            vocab: vocab,
                            text: item.fullPrompt,
                            normalizeNFC: input.config.normalizeNFC
                        )
                        allTokenCounts.append(tokens.count)
                        allProbs.append(
                            try ReferenceLlamaSupport.decodeAndReadProbs(
                                evalCtx,
                                tokens: tokens,
                                optionCount: item.optionCount,
                                temperature: item.temperature
                            )
                        )
                    }
                    return (allProbs, allTokenCounts)
                }
                try emitResult(probs: probs, tokenCounts: tokenCounts)
                return 0
            } catch {
                writeError("decisions-reference score-batch: \(error)")
                return 1
            }
        }

        private static func emitResult(probs: [[Float]], tokenCounts: [Int]) throws {
            guard probs.allSatisfy({ row in row.allSatisfy(\.isFinite) }) else {
                throw ReferenceLlamaSupport.SupportError(
                    description: "model produced non-finite probability"
                )
            }
            let payload: [String: Any] = [
                "count": probs.count,
                "probabilities": probs.map { row in row.map(Double.init) },
                "prompt_tokens": tokenCounts,
            ]
            let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
            if let text = String(data: data, encoding: .utf8) {
                print(text)
            }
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
                writeError("decisions-reference score-batch: invalid input JSON '\(path)'")
                return nil
            }
            var parsed: [PromptCase] = []
            parsed.reserveCapacity(rawCases.count)
            for row in rawCases {
                guard let prompt = row["full_prompt"] as? String,
                    let optCount = StrictJSON.int(row["option_count"]),
                    let tempNum = row["temperature"] as? NSNumber
                else {
                    writeError("decisions-reference score-batch: malformed case entry")
                    return nil
                }
                parsed.append(
                    PromptCase(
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
