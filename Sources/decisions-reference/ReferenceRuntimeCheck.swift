#if os(macOS)
    import Darwin
    import DecisionContract
    import DecisionsCheckSupport
    import Foundation
    import LlamaReference

    /// Metal-free `LlamaReference` runtime check executing `DEC-01` (255 option codes), `TOK-01`
    /// (`llama_tokenize`), `MODEL-05` (sequence-copy state reuse vs fresh whole-prompt decode),
    /// and host `phys_footprint` load increment (`072` Deliver 3, `B5`/`A2`).
    enum ReferenceRuntimeCheck {
        struct Model05PromptCase {
            let statePrefix: String
            let fullPrompt: String
            let optionCount: Int
            let temperature: Float
        }

        struct Input {
            let nCtx: Int
            let nBatch: Int
            let nUbatch: Int
            let nSeqMax: Int
            let nOutputsMax: Int
            let nThreads: Int
            let normalizeNFC: Bool
            let optionCodeProbePrompt: String
            let optionCodes: [String]
            let tok01Texts: [String]
            let model05Cases: [Model05PromptCase]
        }

        private struct FootprintSnapshot {
            let current: UInt64
            let peak: UInt64
        }

        private struct LoadFootprintSummary {
            let beforeBytes: UInt64
            let afterBytes: UInt64
            let incrementBytes: UInt64
            let peakBytes: UInt64
        }

        private struct ReferenceRuntimeHandles {
            let vocab: OpaquePointer
            let ctx: OpaquePointer
        }

        private struct DecodeRequest {
            let tokens: [Int32]
            let startPos: Int32
            let seqID: Int32
            let nBatch: Int
            let requestLogitsAtEnd: Bool
        }

        static func run(
            modelPath: String,
            inputPath: String,
            writeError: (String) -> Void
        ) -> Int32 {
            guard let input = parseInput(at: inputPath, writeError: writeError) else {
                return 2
            }
            let before = readFootprintBytes()

            var modelParams = llama_model_default_params()
            modelParams.load_mode = LLAMA_LOAD_MODE_MMAP
            modelParams.lazy_mode = LLAMA_LAZY_MODE_OFF
            modelParams.use_extra_bufts = false
            modelParams.vocab_only = false
            modelParams.n_gpu_layers = 0
            modelParams.devices = nil

            guard let model = modelPath.withCString({ llama_model_load_from_file($0, modelParams) })
            else {
                writeError("decisions-reference: failed loading model '\(modelPath)'")
                return 1
            }
            defer { llama_model_free(model) }

            var ctxParams = llama_context_default_params()
            ctxParams.n_ctx = UInt32(input.nCtx)
            ctxParams.n_batch = UInt32(input.nBatch)
            ctxParams.n_ubatch = UInt32(input.nUbatch)
            ctxParams.n_seq_max = UInt32(input.nSeqMax)
            ctxParams.n_outputs_max = UInt32(input.nOutputsMax)
            ctxParams.n_rs_seq = 0
            ctxParams.n_threads = Int32(input.nThreads)
            ctxParams.n_threads_batch = Int32(input.nThreads)
            ctxParams.kv_unified = true
            ctxParams.flash_attn_type = LLAMA_FLASH_ATTN_TYPE_DISABLED
            ctxParams.offload_kqv = false
            ctxParams.op_offload = false

            guard let ctx = llama_init_from_model(model, ctxParams) else {
                writeError("decisions-reference: llama_init_from_model returned nil")
                return 1
            }
            defer { llama_free(ctx) }

            let after = readFootprintBytes()
            guard let vocab = llama_model_get_vocab(model) else {
                writeError("decisions-reference: model missing vocab")
                return 1
            }

            return executeChecks(
                handles: ReferenceRuntimeHandles(vocab: vocab, ctx: ctx),
                input: input,
                before: before,
                after: after,
                writeError: writeError
            )
        }

        private static func executeChecks(
            handles: ReferenceRuntimeHandles,
            input: Input,
            before: FootprintSnapshot,
            after: FootprintSnapshot,
            writeError: (String) -> Void
        ) -> Int32 {
            let codeIDs: [Int32]
            do {
                codeIDs = try validateOptionCodes(
                    vocab: handles.vocab,
                    probePrompt: input.optionCodeProbePrompt,
                    codes: input.optionCodes,
                    normalizeNFC: input.normalizeNFC
                )
            } catch {
                writeError("DEC-01: \(error)")
                return 1
            }

            var tok01Batch: [[Int32]] = []
            tok01Batch.reserveCapacity(input.tok01Texts.count)
            for text in input.tok01Texts {
                guard
                    let ids = tokenize(
                        vocab: handles.vocab,
                        text: text,
                        normalizeNFC: input.normalizeNFC
                    )
                else {
                    writeError("TOK-01: llama_tokenize failed")
                    return 1
                }
                tok01Batch.append(ids)
            }

            let model05: Model05Outcome
            do {
                model05 = try evaluateModel05(handles: handles, codeIDs: codeIDs, input: input)
            } catch {
                writeError("MODEL-05: \(error)")
                return 1
            }

            let finalFootprint = readFootprintBytes()
            let loadSummary = LoadFootprintSummary(
                beforeBytes: before.current,
                afterBytes: after.current,
                incrementBytes: after.current > before.current ? after.current - before.current : 0,
                peakBytes: max(finalFootprint.peak, after.peak)
            )
            let payload = buildOutputPayload(
                codeIDs: codeIDs,
                tok01Batch: tok01Batch,
                model05: model05,
                footprint: loadSummary
            )
            print(payload.canonicalString())
            return model05.passed ? 0 : 1
        }
    }

    extension ReferenceRuntimeCheck {
        private struct Model05Outcome {
            let passed: Bool
            let allFinite: Bool
            let maxAbsDiff: Double
            let reusedProbs: [[Float]]
            let freshProbs: [[Float]]
            let reusedPrefillCount: Int
        }

        private struct CheckFailure: Error, CustomStringConvertible {
            let description: String
        }

        private static func validateOptionCodes(
            vocab: OpaquePointer,
            probePrompt: String,
            codes: [String],
            normalizeNFC: Bool
        ) throws -> [Int32] {
            guard
                let baseTokens = tokenize(
                    vocab: vocab, text: probePrompt, normalizeNFC: normalizeNFC)
            else {
                throw CheckFailure(description: "failed tokenizing option-code probe prompt")
            }
            var resolved: [Int32] = []
            resolved.reserveCapacity(codes.count)
            var seen: Set<Int32> = []
            for code in codes {
                guard
                    let full = tokenize(
                        vocab: vocab,
                        text: probePrompt + code,
                        normalizeNFC: normalizeNFC
                    )
                else {
                    throw CheckFailure(description: "failed tokenizing option code '\(code)'")
                }
                guard full.count == baseTokens.count + 1,
                    full.prefix(baseTokens.count).elementsEqual(baseTokens)
                else {
                    throw CheckFailure(
                        description:
                            "option code '\(code)' is not a single token at answer position"
                    )
                }
                let tokenID = full[full.count - 1]
                guard seen.insert(tokenID).inserted else {
                    throw CheckFailure(
                        description: "option code '\(code)' shares duplicate token ID \(tokenID)"
                    )
                }
                resolved.append(tokenID)
            }
            return resolved
        }

        static let model05Tolerance: Double = 0.01

        private static func evaluateModel05(
            handles: ReferenceRuntimeHandles,
            codeIDs: [Int32],
            input: Input
        ) throws -> Model05Outcome {
            let vocabSize = Int(llama_vocab_n_tokens(handles.vocab))
            guard let mem = llama_get_memory(handles.ctx) else {
                throw CheckFailure(description: "llama_get_memory returned nil")
            }
            let (reusedProbs, reusedPrefills) = try evaluateReusedPass(
                handles: handles,
                mem: mem,
                codeIDs: codeIDs,
                vocabSize: vocabSize,
                input: input
            )
            let freshProbs = try evaluateFreshPass(
                handles: handles,
                mem: mem,
                codeIDs: codeIDs,
                vocabSize: vocabSize,
                input: input
            )
            return comparePassProbabilities(
                reusedProbs: reusedProbs,
                freshProbs: freshProbs,
                reusedPrefillCount: reusedPrefills
            )
        }

        private static func evaluateReusedPass(
            handles: ReferenceRuntimeHandles,
            mem: llama_memory_t,
            codeIDs: [Int32],
            vocabSize: Int,
            input: Input
        ) throws -> (probs: [[Float]], prefills: Int) {
            var activePrefixText: String?
            var activePrefixTokens: [Int32] = []
            var reusedPrefills = 0
            var reusedProbs: [[Float]] = []
            reusedProbs.reserveCapacity(input.model05Cases.count)

            for item in input.model05Cases {
                let fullTokens = try requireTokens(
                    vocab: handles.vocab,
                    text: item.fullPrompt,
                    normalizeNFC: input.normalizeNFC,
                    label: "MODEL-05 prompt"
                )
                guard fullTokens.count <= input.nCtx else {
                    throw CheckFailure(
                        description: "prompt \(fullTokens.count) exceeds n_ctx \(input.nCtx)"
                    )
                }
                if activePrefixText != item.statePrefix {
                    activePrefixTokens = try prefillStatePrefix(
                        handles: handles,
                        mem: mem,
                        prefixText: item.statePrefix,
                        fullTokens: fullTokens,
                        input: input
                    )
                    activePrefixText = item.statePrefix
                    reusedPrefills += 1
                }
                let probs = try evaluateCopiedSuffix(
                    handles: handles,
                    mem: mem,
                    request: SuffixEvalRequest(
                        suffix: Array(fullTokens.dropFirst(activePrefixTokens.count)),
                        startPos: Int32(activePrefixTokens.count),
                        codeIDs: codeIDs,
                        vocabSize: vocabSize,
                        item: item,
                        nBatch: input.nBatch
                    )
                )
                reusedProbs.append(probs)
            }
            return (reusedProbs, reusedPrefills)
        }

        private struct SuffixEvalRequest {
            let suffix: [Int32]
            let startPos: Int32
            let codeIDs: [Int32]
            let vocabSize: Int
            let item: Model05PromptCase
            let nBatch: Int
        }

        private static func evaluateCopiedSuffix(
            handles: ReferenceRuntimeHandles,
            mem: llama_memory_t,
            request: SuffixEvalRequest
        ) throws -> [Float] {
            _ = llama_memory_seq_rm(mem, 1, -1, -1)
            llama_memory_seq_cp(mem, 0, 1, -1, -1)
            try decodeChunks(
                ctx: handles.ctx,
                request: DecodeRequest(
                    tokens: request.suffix,
                    startPos: request.startPos,
                    seqID: 1,
                    nBatch: request.nBatch,
                    requestLogitsAtEnd: true
                )
            )
            return try readCalibratedProbs(
                ctx: handles.ctx,
                codeIDs: request.codeIDs,
                vocabSize: request.vocabSize,
                optionCount: request.item.optionCount,
                temperature: request.item.temperature
            )
        }

        private static func prefillStatePrefix(
            handles: ReferenceRuntimeHandles,
            mem: llama_memory_t,
            prefixText: String,
            fullTokens: [Int32],
            input: Input
        ) throws -> [Int32] {
            var prefixTokens = try requireTokens(
                vocab: handles.vocab,
                text: prefixText,
                normalizeNFC: input.normalizeNFC,
                label: "MODEL-05 state prefix"
            )
            while !prefixTokens.isEmpty && !fullTokens.starts(with: prefixTokens) {
                prefixTokens.removeLast()
            }
            guard !prefixTokens.isEmpty && prefixTokens.count < fullTokens.count else {
                throw CheckFailure(description: "invalid MODEL-05 state prefix boundary")
            }
            llama_memory_clear(mem, true)
            try decodeChunks(
                ctx: handles.ctx,
                request: DecodeRequest(
                    tokens: prefixTokens,
                    startPos: 0,
                    seqID: 0,
                    nBatch: input.nBatch,
                    requestLogitsAtEnd: false
                )
            )
            return prefixTokens
        }

        private static func evaluateFreshPass(
            handles: ReferenceRuntimeHandles,
            mem: llama_memory_t,
            codeIDs: [Int32],
            vocabSize: Int,
            input: Input
        ) throws -> [[Float]] {
            var freshProbs: [[Float]] = []
            freshProbs.reserveCapacity(input.model05Cases.count)
            for item in input.model05Cases {
                let fullTokens = try requireTokens(
                    vocab: handles.vocab,
                    text: item.fullPrompt,
                    normalizeNFC: input.normalizeNFC,
                    label: "MODEL-05 fresh prompt"
                )
                llama_memory_clear(mem, true)
                try decodeChunks(
                    ctx: handles.ctx,
                    request: DecodeRequest(
                        tokens: fullTokens,
                        startPos: 0,
                        seqID: 0,
                        nBatch: input.nBatch,
                        requestLogitsAtEnd: true
                    )
                )
                freshProbs.append(
                    try readCalibratedProbs(
                        ctx: handles.ctx,
                        codeIDs: codeIDs,
                        vocabSize: vocabSize,
                        optionCount: item.optionCount,
                        temperature: item.temperature
                    )
                )
            }
            return freshProbs
        }

        private static func comparePassProbabilities(
            reusedProbs: [[Float]],
            freshProbs: [[Float]],
            reusedPrefillCount: Int
        ) -> Model05Outcome {
            var maxDiff = 0.0
            var allFinite = true
            for (reused, fresh) in zip(reusedProbs, freshProbs) {
                for (lhs, rhs) in zip(reused, fresh) {
                    guard lhs.isFinite && rhs.isFinite else {
                        allFinite = false
                        continue
                    }
                    maxDiff = max(maxDiff, abs(Double(lhs) - Double(rhs)))
                }
            }
            return Model05Outcome(
                passed: allFinite && maxDiff <= model05Tolerance,
                allFinite: allFinite,
                maxAbsDiff: maxDiff,
                reusedProbs: reusedProbs,
                freshProbs: freshProbs,
                reusedPrefillCount: reusedPrefillCount
            )
        }

        private static func requireTokens(
            vocab: OpaquePointer,
            text: String,
            normalizeNFC: Bool,
            label: String
        ) throws -> [Int32] {
            guard let tokens = tokenize(vocab: vocab, text: text, normalizeNFC: normalizeNFC) else {
                throw CheckFailure(description: "failed tokenizing \(label)")
            }
            return tokens
        }

        private static func decodeChunks(
            ctx: OpaquePointer,
            request: DecodeRequest
        ) throws {
            var offset = 0
            while offset < request.tokens.count {
                let end = min(offset + request.nBatch, request.tokens.count)
                let isLast = end == request.tokens.count
                let slice = Array(request.tokens[offset..<end])
                let count = slice.count
                var batch = llama_batch_init(Int32(count), 0, 1)
                defer { llama_batch_free(batch) }
                batch.n_tokens = Int32(count)
                for idx in 0..<count {
                    batch.token[idx] = slice[idx]
                    batch.pos[idx] = request.startPos + Int32(offset + idx)
                    batch.n_seq_id[idx] = 1
                    batch.seq_id[idx]?[0] = request.seqID
                    batch.logits[idx] =
                        (request.requestLogitsAtEnd && isLast && idx == count - 1) ? 1 : 0
                }
                let status = llama_decode(ctx, batch)
                guard status == 0 else {
                    throw CheckFailure(description: "llama_decode failed with status \(status)")
                }
                offset = end
            }
        }

        private static func readCalibratedProbs(
            ctx: OpaquePointer,
            codeIDs: [Int32],
            vocabSize: Int,
            optionCount: Int,
            temperature: Float
        ) throws -> [Float] {
            guard let logitsPtr = llama_get_logits_ith(ctx, -1) else {
                throw CheckFailure(description: "llama_get_logits_ith returned nil")
            }
            var logits: [Float] = []
            logits.reserveCapacity(optionCount)
            for idx in 0..<optionCount {
                let tid = Int(codeIDs[idx])
                guard tid >= 0 && tid < vocabSize else {
                    throw CheckFailure(description: "option code token ID \(tid) out of bounds")
                }
                let value = logitsPtr[tid]
                guard value.isFinite else {
                    throw CheckFailure(description: "non-finite logit at option index \(idx)")
                }
                logits.append(value)
            }
            let raw = softmax(logits)
            guard temperature != 1.0 else { return raw }
            let scaled = raw.map { logf(max($0, 1e-12)) / temperature }
            return softmax(scaled)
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
        ) -> [Int32]? {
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
            guard count >= 0 else { return nil }
            return Array(tokens.prefix(Int(count)))
        }

        private static func readFootprintBytes() -> FootprintSnapshot {
            var info = task_vm_info_data_t()
            var count = mach_msg_type_number_t(
                MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size
            )
            let status = withUnsafeMutablePointer(to: &info) { infoPtr in
                infoPtr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rawPtr in
                    task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), rawPtr, &count)
                }
            }
            guard status == KERN_SUCCESS else { return FootprintSnapshot(current: 0, peak: 0) }
            let current = UInt64(info.phys_footprint)
            return FootprintSnapshot(
                current: current,
                peak: max(current, UInt64(info.ledger_phys_footprint_peak))
            )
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
                let nSeqMax = StrictJSON.int(root["n_seq_max"]),
                let nOutputsMax = StrictJSON.int(root["n_outputs_max"]),
                let nThreads = StrictJSON.int(root["n_threads"]),
                let normalizeNFC = root["normalize_nfc"] as? Bool,
                let probePrompt = root["option_code_probe_prompt"] as? String,
                let optionCodes = root["option_codes"] as? [String],
                let tok01Texts = root["tok01_texts"] as? [String],
                let rawCases = root["model05_cases"] as? [[String: Any]]
            else {
                writeError("decisions-reference runtime-check: invalid input JSON at '\(path)'")
                return nil
            }
            var cases: [Model05PromptCase] = []
            for rawCase in rawCases {
                guard let prefix = rawCase["state_prefix"] as? String,
                    let prompt = rawCase["full_prompt"] as? String,
                    let optionCount = StrictJSON.int(rawCase["option_count"]),
                    let tempNum = rawCase["temperature"] as? NSNumber
                else {
                    writeError("decisions-reference runtime-check: malformed model05_cases entry")
                    return nil
                }
                cases.append(
                    Model05PromptCase(
                        statePrefix: prefix,
                        fullPrompt: prompt,
                        optionCount: optionCount,
                        temperature: tempNum.floatValue
                    )
                )
            }
            return Input(
                nCtx: nCtx,
                nBatch: nBatch,
                nUbatch: nUbatch,
                nSeqMax: nSeqMax,
                nOutputsMax: nOutputsMax,
                nThreads: nThreads,
                normalizeNFC: normalizeNFC,
                optionCodeProbePrompt: probePrompt,
                optionCodes: optionCodes,
                tok01Texts: tok01Texts,
                model05Cases: cases
            )
        }

        private static func buildOutputPayload(
            codeIDs: [Int32],
            tok01Batch: [[Int32]],
            model05: Model05Outcome,
            footprint: LoadFootprintSummary
        ) -> CanonicalJSONValue {
            let probsToJSON: ([[Float]]) -> CanonicalJSONValue = { list in
                .array(
                    list.map { row in
                        .array(row.map { .string(String(format: "%.7f", Double($0))) })
                    }
                )
            }
            return .object([
                "host_load_increment": .object([
                    "after_bytes": .uint(footprint.afterBytes),
                    "backend": .string("cpu-reference"),
                    "before_bytes": .uint(footprint.beforeBytes),
                    "increment_bytes": .uint(footprint.incrementBytes),
                    "increment_mib": .string(MiB(bytes: footprint.incrementBytes).formatted()),
                    "peak_bytes": .uint(footprint.peakBytes),
                    "peak_mib": .string(MiB(bytes: footprint.peakBytes).formatted()),
                ]),
                "model_05": .object([
                    "all_finite": .bool(model05.allFinite),
                    "fresh_probabilities": probsToJSON(model05.freshProbs),
                    "max_abs_diff": .string(String(format: "%.7f", model05.maxAbsDiff)),
                    "passed": .bool(model05.passed),
                    "question_count": .int(Int64(model05.reusedProbs.count)),
                    "reused_prefill_count": .int(Int64(model05.reusedPrefillCount)),
                    "reused_probabilities": probsToJSON(model05.reusedProbs),
                    "tolerance": .string(String(format: "%.2f", model05Tolerance)),
                ]),
                "option_code_ids": .array(codeIDs.map { .int(Int64($0)) }),
                "tok01_batch": .array(
                    tok01Batch.map { seq in .array(seq.map { .int(Int64($0)) }) }
                ),
            ])
        }
    }
#endif
