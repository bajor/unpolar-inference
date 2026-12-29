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
            let id: String
            let lang: String
            let fullPrompt: String
            let optionCount: Int
            let temperature: Float
        }

        struct Input {
            let nCtx: Int
            let nBatch: Int
            let nUbatch: Int
            let nThreads: Int
            let normalizeNFC: Bool
            let optionCodeProbePrompt: String
            let optionCodes: [String]
            let cases: [PromptCase]
        }

        private struct DerivedEvalSnapshot {
            let caseTokens: [[Int32]]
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

        private static func withLoadedModel<T>(
            modelPath: String,
            input: Input,
            body: (OpaquePointer, OpaquePointer) throws -> T
        ) throws -> T {
            var modelParams = llama_model_default_params()
            modelParams.load_mode = LLAMA_LOAD_MODE_MMAP
            modelParams.lazy_mode = LLAMA_LAZY_MODE_OFF
            modelParams.use_extra_bufts = false
            modelParams.vocab_only = false
            modelParams.n_gpu_layers = 0
            modelParams.devices = nil

            guard let model = modelPath.withCString({ llama_model_load_from_file($0, modelParams) })
            else {
                throw CompareError(description: "failed loading model '\(modelPath)'")
            }
            defer { llama_model_free(model) }

            var ctxParams = llama_context_default_params()
            ctxParams.n_ctx = UInt32(input.nCtx)
            ctxParams.n_batch = UInt32(input.nBatch)
            ctxParams.n_ubatch = UInt32(input.nUbatch)
            ctxParams.n_seq_max = 1
            ctxParams.n_outputs_max = 1
            ctxParams.n_rs_seq = 0
            ctxParams.n_threads = Int32(input.nThreads)
            ctxParams.n_threads_batch = Int32(input.nThreads)
            ctxParams.kv_unified = true
            ctxParams.flash_attn_type = LLAMA_FLASH_ATTN_TYPE_DISABLED
            ctxParams.offload_kqv = false
            ctxParams.op_offload = false

            guard let ctx = llama_init_from_model(model, ctxParams) else {
                throw CompareError(description: "llama_init_from_model failed for '\(modelPath)'")
            }
            defer { llama_free(ctx) }
            guard let vocab = llama_model_get_vocab(model) else {
                throw CompareError(description: "missing vocab for '\(modelPath)'")
            }
            return try body(vocab, ctx)
        }

        private struct DecodeEvalContext {
            let ctx: OpaquePointer
            let codeIDs: [Int32]
            let vocabSize: Int
            let nBatch: Int
            let nCtx: Int
        }

        private static func evaluateDerived(
            modelPath: String,
            input: Input
        ) throws -> DerivedEvalSnapshot {
            try withLoadedModel(modelPath: modelPath, input: input) { vocab, ctx in
                let evalCtx = DecodeEvalContext(
                    ctx: ctx,
                    codeIDs: try resolveOptionCodes(vocab: vocab, input: input),
                    vocabSize: Int(llama_vocab_n_tokens(vocab)),
                    nBatch: input.nBatch,
                    nCtx: input.nCtx
                )
                var allTokens: [[Int32]] = []
                var allPieces: [[String]] = []
                var allProbs: [[Float]] = []
                for item in input.cases {
                    let tokens = try tokenize(
                        vocab: vocab, text: item.fullPrompt, normalizeNFC: input.normalizeNFC
                    )
                    let pieces = try extractPieces(vocab: vocab, tokens: tokens)
                    let probs = try decodeAndReadProbs(evalCtx, tokens: tokens, item: item)
                    allTokens.append(tokens)
                    allPieces.append(pieces)
                    allProbs.append(probs)
                }
                return DerivedEvalSnapshot(
                    caseTokens: allTokens, casePieces: allPieces, probs: allProbs
                )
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
            try withLoadedModel(modelPath: modelPath, input: input) { vocab, ctx in
                let vocabSize = Int(llama_vocab_n_tokens(vocab))
                let evalCtx = DecodeEvalContext(
                    ctx: ctx,
                    codeIDs: try resolveOptionCodes(vocab: vocab, input: input),
                    vocabSize: vocabSize,
                    nBatch: input.nBatch,
                    nCtx: input.nCtx
                )
                let pieceToID = buildPieceLookup(vocab: vocab, vocabSize: vocabSize)
                var exactProbs: [[Float]] = []
                var nativeProbs: [[Float]] = []
                for (idx, item) in input.cases.enumerated() {
                    let mappedIDs = try derived.casePieces[idx].map { piece -> Int32 in
                        guard let parentID = pieceToID[piece] else {
                            throw CompareError(description: "piece '\(piece)' absent from parent")
                        }
                        return parentID
                    }
                    let exact = try decodeAndReadProbs(evalCtx, tokens: mappedIDs, item: item)
                    exactProbs.append(exact)
                    let nativeIDs = try tokenize(
                        vocab: vocab, text: item.fullPrompt, normalizeNFC: input.normalizeNFC
                    )
                    let native =
                        nativeIDs == mappedIDs
                        ? exact
                        : try decodeAndReadProbs(evalCtx, tokens: nativeIDs, item: item)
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

        private static func resolveOptionCodes(
            vocab: OpaquePointer,
            input: Input
        ) throws -> [Int32] {
            let base = try tokenize(
                vocab: vocab,
                text: input.optionCodeProbePrompt,
                normalizeNFC: input.normalizeNFC
            )
            var out: [Int32] = []
            out.reserveCapacity(input.optionCodes.count)
            for code in input.optionCodes {
                let full = try tokenize(
                    vocab: vocab,
                    text: input.optionCodeProbePrompt + code,
                    normalizeNFC: input.normalizeNFC
                )
                guard full.count == base.count + 1, full.prefix(base.count).elementsEqual(base)
                else {
                    throw CompareError(description: "option code '\(code)' is not a single token")
                }
                out.append(full[full.count - 1])
            }
            return out
        }

        private static func decodeAndReadProbs(
            _ evalCtx: DecodeEvalContext,
            tokens: [Int32],
            item: PromptCase
        ) throws -> [Float] {
            guard tokens.count <= evalCtx.nCtx else {
                throw CompareError(
                    description: "prompt \(tokens.count) exceeds n_ctx \(evalCtx.nCtx)")
            }
            guard let mem = llama_get_memory(evalCtx.ctx) else {
                throw CompareError(description: "llama_get_memory returned nil")
            }
            llama_memory_clear(mem, true)
            var offset = 0
            while offset < tokens.count {
                let end = min(offset + evalCtx.nBatch, tokens.count)
                let isLast = end == tokens.count
                let slice = Array(tokens[offset..<end])
                let count = slice.count
                var batch = llama_batch_init(Int32(count), 0, 1)
                defer { llama_batch_free(batch) }
                batch.n_tokens = Int32(count)
                for idx in 0..<count {
                    batch.token[idx] = slice[idx]
                    batch.pos[idx] = Int32(offset + idx)
                    batch.n_seq_id[idx] = 1
                    batch.seq_id[idx]?[0] = 0
                    batch.logits[idx] = (isLast && idx == count - 1) ? 1 : 0
                }
                let status = llama_decode(evalCtx.ctx, batch)
                guard status == 0 else {
                    throw CompareError(description: "llama_decode failed with status \(status)")
                }
                offset = end
            }
            return try readCalibratedLogits(evalCtx, item: item)
        }

        private static func readCalibratedLogits(
            _ evalCtx: DecodeEvalContext,
            item: PromptCase
        ) throws -> [Float] {
            guard let logitsPtr = llama_get_logits_ith(evalCtx.ctx, -1) else {
                throw CompareError(description: "llama_get_logits_ith returned nil")
            }
            var logits: [Float] = []
            logits.reserveCapacity(item.optionCount)
            for idx in 0..<item.optionCount {
                let tid = Int(evalCtx.codeIDs[idx])
                guard tid >= 0 && tid < evalCtx.vocabSize else {
                    throw CompareError(description: "option code ID \(tid) out of bounds")
                }
                logits.append(logitsPtr[tid])
            }
            let raw = softmax(logits)
            guard item.temperature != 1.0 else { return raw }
            return softmax(raw.map { logf(max($0, 1e-12)) / item.temperature })
        }

        private static func softmax(_ logits: [Float]) -> [Float] {
            let maxVal = logits.max() ?? 0
            let exps = logits.map { expf($0 - maxVal) }
            let sum = exps.reduce(0, +)
            return exps.map { $0 / sum }
        }

        private static func tokenize(
            vocab: OpaquePointer,
            text: String,
            normalizeNFC: Bool
        ) throws -> [Int32] {
            let prepared = normalizeNFC ? text.precomposedStringWithCanonicalMapping : text
            let utf8 = Array(prepared.utf8)
            if utf8.isEmpty { return [] }
            let byteCount = Int32(utf8.count)
            func invoke(capacity: Int) -> (Int32, [llama_token]) {
                var buffer = [llama_token](repeating: 0, count: capacity)
                let produced = utf8.withUnsafeBufferPointer { ptr in
                    ptr.baseAddress!.withMemoryRebound(to: CChar.self, capacity: utf8.count) {
                        llama_tokenize(
                            vocab,
                            $0,
                            byteCount,
                            &buffer,
                            Int32(buffer.count),
                            false,
                            true
                        )
                    }
                }
                return (produced, buffer)
            }
            var (count, tokens) = invoke(capacity: max(64, utf8.count + 16))
            if count < 0 {
                (count, tokens) = invoke(capacity: Int(-count))
            }
            guard count >= 0 else {
                throw CompareError(description: "llama_tokenize failed with \(count)")
            }
            return Array(tokens.prefix(Int(count)))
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
                guard let id = row["id"] as? String,
                    let lang = row["lang"] as? String,
                    let prompt = row["full_prompt"] as? String,
                    let optCount = StrictJSON.int(row["option_count"]),
                    let tempNum = row["temperature"] as? NSNumber
                else {
                    writeError("decisions-reference compare-derivation: malformed case entry")
                    return nil
                }
                parsed.append(
                    PromptCase(
                        id: id,
                        lang: lang,
                        fullPrompt: prompt,
                        optionCount: optCount,
                        temperature: tempNum.floatValue
                    )
                )
            }
            return Input(
                nCtx: nCtx,
                nBatch: nBatch,
                nUbatch: nUbatch,
                nThreads: nThreads,
                normalizeNFC: normalizeNFC,
                optionCodeProbePrompt: probePrompt,
                optionCodes: optionCodes,
                cases: parsed
            )
        }
    }
#endif
