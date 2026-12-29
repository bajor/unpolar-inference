#if os(macOS)
    import Foundation
    import LlamaReference

    /// Shared Metal-free `LlamaReference` model/context/decode helpers used by
    /// `ReferenceDerivationCompare` and `ReferenceBatchScorer` (`071`, `071b`, `PERF-08`).
    enum ReferenceLlamaSupport {
        struct ContextConfig {
            let nCtx: Int
            let nBatch: Int
            let nUbatch: Int
            let nThreads: Int
            let normalizeNFC: Bool
            let optionCodeProbePrompt: String
            let optionCodes: [String]
        }

        struct DecodeContext {
            let ctx: OpaquePointer
            let codeIDs: [Int32]
            let vocabSize: Int
            let nBatch: Int
            let nCtx: Int
        }

        struct SupportError: Error, CustomStringConvertible {
            let description: String
        }

        static func withLoadedContext<T>(
            modelPath: String,
            config: ContextConfig,
            body: (OpaquePointer, DecodeContext) throws -> T
        ) throws -> T {
            let model = try loadModel(at: modelPath)
            defer { llama_model_free(model) }
            let ctx = try createContext(model: model, config: config, modelPath: modelPath)
            defer { llama_free(ctx) }
            guard let vocab = llama_model_get_vocab(model) else {
                throw SupportError(description: "missing vocab for '\(modelPath)'")
            }
            let evalCtx = DecodeContext(
                ctx: ctx,
                codeIDs: try resolveOptionCodes(vocab: vocab, config: config),
                vocabSize: Int(llama_vocab_n_tokens(vocab)),
                nBatch: config.nBatch,
                nCtx: config.nCtx
            )
            return try body(vocab, evalCtx)
        }

        static func decodeAndReadProbs(
            _ evalCtx: DecodeContext,
            tokens: [Int32],
            optionCount: Int,
            temperature: Float
        ) throws -> [Float] {
            guard tokens.count <= evalCtx.nCtx else {
                throw SupportError(
                    description: "prompt \(tokens.count) exceeds n_ctx \(evalCtx.nCtx)"
                )
            }
            guard let mem = llama_get_memory(evalCtx.ctx) else {
                throw SupportError(description: "llama_get_memory returned nil")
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
                    throw SupportError(description: "llama_decode failed with status \(status)")
                }
                offset = end
            }
            return try readCalibratedProbs(
                evalCtx,
                optionCount: optionCount,
                temperature: temperature
            )
        }

        static func tokenize(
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
                throw SupportError(description: "llama_tokenize failed with \(count)")
            }
            return Array(tokens.prefix(Int(count)))
        }

        private static func loadModel(at modelPath: String) throws -> OpaquePointer {
            var modelParams = llama_model_default_params()
            modelParams.load_mode = LLAMA_LOAD_MODE_MMAP
            modelParams.lazy_mode = LLAMA_LAZY_MODE_OFF
            modelParams.use_extra_bufts = false
            modelParams.vocab_only = false
            modelParams.n_gpu_layers = 0
            modelParams.devices = nil
            guard let model = modelPath.withCString({ llama_model_load_from_file($0, modelParams) })
            else {
                throw SupportError(description: "failed loading model '\(modelPath)'")
            }
            return model
        }

        private static func createContext(
            model: OpaquePointer,
            config: ContextConfig,
            modelPath: String
        ) throws -> OpaquePointer {
            var ctxParams = llama_context_default_params()
            ctxParams.n_ctx = UInt32(config.nCtx)
            ctxParams.n_batch = UInt32(config.nBatch)
            ctxParams.n_ubatch = UInt32(config.nUbatch)
            ctxParams.n_seq_max = 1
            ctxParams.n_outputs_max = 1
            ctxParams.n_rs_seq = 0
            ctxParams.n_threads = Int32(config.nThreads)
            ctxParams.n_threads_batch = Int32(config.nThreads)
            ctxParams.kv_unified = true
            ctxParams.flash_attn_type = LLAMA_FLASH_ATTN_TYPE_DISABLED
            ctxParams.offload_kqv = false
            ctxParams.op_offload = false
            guard let ctx = llama_init_from_model(model, ctxParams) else {
                throw SupportError(description: "llama_init_from_model failed for '\(modelPath)'")
            }
            return ctx
        }

        private static func resolveOptionCodes(
            vocab: OpaquePointer,
            config: ContextConfig
        ) throws -> [Int32] {
            let base = try tokenize(
                vocab: vocab,
                text: config.optionCodeProbePrompt,
                normalizeNFC: config.normalizeNFC
            )
            var out: [Int32] = []
            out.reserveCapacity(config.optionCodes.count)
            for code in config.optionCodes {
                let full = try tokenize(
                    vocab: vocab,
                    text: config.optionCodeProbePrompt + code,
                    normalizeNFC: config.normalizeNFC
                )
                guard full.count == base.count + 1, full.prefix(base.count).elementsEqual(base)
                else {
                    throw SupportError(description: "option code '\(code)' is not a single token")
                }
                out.append(full[full.count - 1])
            }
            return out
        }

        private static func readCalibratedProbs(
            _ evalCtx: DecodeContext,
            optionCount: Int,
            temperature: Float
        ) throws -> [Float] {
            guard let logitsPtr = llama_get_logits_ith(evalCtx.ctx, -1) else {
                throw SupportError(description: "llama_get_logits_ith returned nil")
            }
            guard optionCount > 0 && optionCount <= evalCtx.codeIDs.count else {
                throw SupportError(
                    description: "optionCount \(optionCount) out of range "
                        + "1...\(evalCtx.codeIDs.count)"
                )
            }
            var logits: [Float] = []
            logits.reserveCapacity(optionCount)
            for idx in 0..<optionCount {
                let tid = Int(evalCtx.codeIDs[idx])
                guard tid >= 0 && tid < evalCtx.vocabSize else {
                    throw SupportError(description: "option code ID \(tid) out of bounds")
                }
                logits.append(logitsPtr[tid])
            }
            let raw = softmax(logits)
            guard temperature != 1.0 else { return raw }
            return softmax(raw.map { logf(max($0, 1e-12)) / temperature })
        }

        private static func softmax(_ logits: [Float]) -> [Float] {
            let maxVal = logits.max() ?? 0
            let exps = logits.map { expf($0 - maxVal) }
            let sum = exps.reduce(0, +)
            return exps.map { $0 / sum }
        }
    }
#endif
