import Foundation
import LlamaReference

extension QualCPUXPCService {
    func evaluateGroup(
        ctx: OpaquePointer,
        vocab: OpaquePointer,
        prompts: [RenderedPromptSpec],
        useSequenceCopy: Bool,
        codeIDs: [Int32],
        normalizeNFC: Bool
    ) throws -> (probs: [[Double]], timesMS: [Double]) {
        guard let mem = llama_get_memory(ctx) else {
            throw NSError(domain: "CPUQual", code: 1, userInfo: nil)
        }
        var activePrefixString: String?
        var activePrefixTokens: [Int32] = []
        var outProbs: [[Double]] = []
        var outTimes: [Double] = []

        for prompt in prompts {
            let tq0 = DispatchTime.now().uptimeNanoseconds
            let fullTokens = try tokenize(
                vocab: vocab,
                text: prompt.fullPrompt,
                normalizeNFC: normalizeNFC
            )
            let probs: [Double]
            if useSequenceCopy, !prompt.statePrefix.isEmpty {
                if activePrefixString != prompt.statePrefix {
                    var pfx = try tokenize(
                        vocab: vocab,
                        text: prompt.statePrefix,
                        normalizeNFC: normalizeNFC
                    )
                    while !pfx.isEmpty && !fullTokens.starts(with: pfx) {
                        pfx.removeLast()
                    }
                    if !pfx.isEmpty && pfx.count < fullTokens.count {
                        llama_memory_clear(mem, true)
                        try decodeChunked(
                            ctx: ctx,
                            tokens: pfx,
                            startPos: 0,
                            seqID: 0,
                            requestLogitsAtEnd: false
                        )
                        activePrefixString = prompt.statePrefix
                        activePrefixTokens = pfx
                    } else {
                        activePrefixString = nil
                        activePrefixTokens = []
                    }
                }
                if !activePrefixTokens.isEmpty && fullTokens.starts(with: activePrefixTokens) {
                    _ = llama_memory_seq_rm(mem, 1, -1, -1)
                    llama_memory_seq_cp(mem, 0, 1, -1, -1)
                    let suffix = Array(fullTokens.dropFirst(activePrefixTokens.count))
                    probs = try decodeSingle(
                        ctx: ctx,
                        vocab: vocab,
                        tokens: suffix,
                        startPos: Int32(activePrefixTokens.count),
                        seqID: 1,
                        clearMem: false,
                        codeIDs: codeIDs,
                        optionCount: prompt.optionCount,
                        temperature: prompt.temperature
                    )
                } else {
                    probs = try decodeSingle(
                        ctx: ctx,
                        vocab: vocab,
                        tokens: fullTokens,
                        startPos: 0,
                        seqID: 0,
                        clearMem: true,
                        codeIDs: codeIDs,
                        optionCount: prompt.optionCount,
                        temperature: prompt.temperature
                    )
                }
            } else {
                activePrefixString = nil
                activePrefixTokens = []
                probs = try decodeSingle(
                    ctx: ctx,
                    vocab: vocab,
                    tokens: fullTokens,
                    startPos: 0,
                    seqID: 0,
                    clearMem: true,
                    codeIDs: codeIDs,
                    optionCount: prompt.optionCount,
                    temperature: prompt.temperature
                )
            }
            outProbs.append(probs)
            outTimes.append(elapsedMS(since: tq0))
        }
        return (outProbs, outTimes)
    }

    func withModelAndContext<T>(
        modelPath: String,
        nUbatch: Int,
        placementCounter: CPUPlacementCounter?,
        body: (OpaquePointer, OpaquePointer) throws -> T
    ) throws -> T {
        ggml_backend_load_all()
        var mParams = llama_model_default_params()
        mParams.load_mode = LLAMA_LOAD_MODE_MMAP
        mParams.lazy_mode = LLAMA_LAZY_MODE_OFF
        mParams.use_extra_bufts = false
        mParams.vocab_only = false
        mParams.n_gpu_layers = 0
        mParams.devices = nil
        guard let model = modelPath.withCString({ llama_model_load_from_file($0, mParams) }) else {
            throw NSError(domain: "CPUQual", code: 2, userInfo: nil)
        }
        defer { llama_model_free(model) }

        var cParams = llama_context_default_params()
        cParams.n_ctx = 2048
        cParams.n_batch = 512
        cParams.n_ubatch = UInt32(nUbatch)
        cParams.n_seq_max = 2
        cParams.n_outputs_max = 2
        cParams.n_rs_seq = 0
        cParams.n_threads = 4
        cParams.n_threads_batch = 4
        cParams.kv_unified = true
        cParams.flash_attn_type = LLAMA_FLASH_ATTN_TYPE_DISABLED
        cParams.offload_kqv = false
        cParams.op_offload = false
        if let placementCounter {
            cParams.cb_eval = CPUPlacementCounter.callback
            cParams.cb_eval_user_data = Unmanaged.passUnretained(placementCounter).toOpaque()
        }
        guard let ctx = llama_init_from_model(model, cParams) else {
            throw NSError(domain: "CPUQual", code: 3, userInfo: nil)
        }
        defer { llama_free(ctx) }
        guard let vocab = llama_model_get_vocab(model) else {
            throw NSError(domain: "CPUQual", code: 4, userInfo: nil)
        }
        return try body(vocab, ctx)
    }

    func decodeSingle(
        ctx: OpaquePointer,
        vocab: OpaquePointer,
        tokens: [Int32],
        startPos: Int32,
        seqID: Int32,
        clearMem: Bool,
        codeIDs: [Int32],
        optionCount: Int,
        temperature: Float
    ) throws -> [Double] {
        if clearMem, let mem = llama_get_memory(ctx) {
            llama_memory_clear(mem, true)
        }
        try decodeChunked(
            ctx: ctx,
            tokens: tokens,
            startPos: startPos,
            seqID: seqID,
            requestLogitsAtEnd: true
        )
        guard let logitsPtr = llama_get_logits_ith(ctx, -1) else {
            throw NSError(domain: "CPUQual", code: 5, userInfo: nil)
        }
        let vocabSize = Int(llama_vocab_n_tokens(vocab))
        var rawLogits: [Float] = []
        for idx in 0..<optionCount {
            let tid = Int(codeIDs[idx])
            guard tid >= 0 && tid < vocabSize else {
                throw NSError(domain: "CPUQual", code: 6, userInfo: nil)
            }
            rawLogits.append(logitsPtr[tid])
        }
        return calibrate(logits: rawLogits, temperature: temperature)
    }

    func decodeChunked(
        ctx: OpaquePointer,
        tokens: [Int32],
        startPos: Int32,
        seqID: Int32,
        requestLogitsAtEnd: Bool
    ) throws {
        let batchLimit = 512
        var offset = 0
        while offset < tokens.count {
            let end = min(offset + batchLimit, tokens.count)
            let isLast = end == tokens.count
            let count = end - offset
            var batch = llama_batch_init(Int32(count), 0, 1)
            defer { llama_batch_free(batch) }
            batch.n_tokens = Int32(count)
            for idx in 0..<count {
                batch.token[idx] = tokens[offset + idx]
                batch.pos[idx] = startPos + Int32(offset + idx)
                batch.n_seq_id[idx] = 1
                batch.seq_id[idx]?[0] = seqID
                batch.logits[idx] = (requestLogitsAtEnd && isLast && idx == count - 1) ? 1 : 0
            }
            let status = llama_decode(ctx, batch)
            guard status == 0 else {
                throw NSError(domain: "CPUQual", code: Int(status), userInfo: nil)
            }
            offset = end
        }
    }

    func calibrate(logits: [Float], temperature: Float) -> [Double] {
        let maxL = logits.max() ?? 0
        let exps = logits.map { exp(Double($0 - maxL)) }
        let sumExp = exps.reduce(0.0, +)
        let rawProbs = exps.map { $0 / sumExp }
        let eps = 1e-12
        let invT = 1.0 / Double(temperature)
        let scaled = rawProbs.map { log(max($0, eps)) * invT }
        let maxS = scaled.max() ?? 0
        let calExps = scaled.map { exp($0 - maxS) }
        let calSum = calExps.reduce(0.0, +)
        return calExps.map { Double(String(format: "%.6f", $0 / calSum)) ?? ($0 / calSum) }
    }

    func resolveOptionCodes(
        vocab: OpaquePointer,
        probePrompt: String,
        codes: [String],
        normalizeNFC: Bool
    ) throws -> [Int32] {
        let baseTokens = try tokenize(vocab: vocab, text: probePrompt, normalizeNFC: normalizeNFC)
        var ids: [Int32] = []
        ids.reserveCapacity(codes.count)
        for code in codes {
            let combined = try tokenize(
                vocab: vocab,
                text: probePrompt + code,
                normalizeNFC: normalizeNFC
            )
            guard combined.count == baseTokens.count + 1,
                combined.starts(with: baseTokens),
                let codeID = combined.last
            else {
                throw NSError(domain: "CPUQual", code: 7, userInfo: nil)
            }
            ids.append(codeID)
        }
        return ids
    }

    func tokenize(
        vocab: OpaquePointer,
        text: String,
        normalizeNFC: Bool
    ) throws -> [Int32] {
        let prepared = normalizeNFC ? text.precomposedStringWithCanonicalMapping : text
        let utf8 = Array(prepared.utf8)
        if utf8.isEmpty { return [] }
        let byteCount = Int32(utf8.count)
        func run(cap: Int) -> (Int32, [llama_token]) {
            var buf = [llama_token](repeating: 0, count: cap)
            let produced = utf8.withUnsafeBufferPointer { ptr in
                ptr.baseAddress!.withMemoryRebound(to: CChar.self, capacity: utf8.count) {
                    llama_tokenize(vocab, $0, byteCount, &buf, Int32(buf.count), false, true)
                }
            }
            return (produced, buf)
        }
        var (count, tokens) = run(cap: max(64, utf8.count + 16))
        if count < 0 {
            (count, tokens) = run(cap: Int(-count))
        }
        guard count >= 0 else {
            throw NSError(domain: "CPUQual", code: 8, userInfo: nil)
        }
        return Array(tokens.prefix(Int(count)))
    }

    func loadRenderedSuite(from url: URL) throws -> RenderedSuite {
        let data = try Data(contentsOf: url)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            let normalizeNFC = root["normalize_nfc"] as? Bool,
            let probePrompt = root["option_code_probe_prompt"] as? String,
            let optionCodes = root["option_codes"] as? [String],
            let shapeCases = root["shape_cases"] as? [[String: Any]],
            let rawAgree = root["agreement_prompts"] as? [[String: Any]],
            let rawReuse = root["state_reuse_prompts"] as? [[String: Any]],
            let rawTok = root["tok01_states"] as? [[String: Any]]
        else {
            throw NSError(domain: "CPUQual", code: 9, userInfo: nil)
        }
        let tokStates: [(key: String, text: String, charCount: Int, utf8Bytes: Int)] =
            rawTok.compactMap {
                guard let k = $0["stateKey"] as? String,
                    let t = $0["text"] as? String,
                    let c = ($0["charCount"] as? NSNumber)?.intValue,
                    let b = ($0["utf8Bytes"] as? NSNumber)?.intValue
                else { return nil }
                return (k, t, c, b)
            }
        return RenderedSuite(
            normalizeNFC: normalizeNFC,
            optionCodeProbePrompt: probePrompt,
            optionCodes: optionCodes,
            shapeCases: shapeCases,
            agreementPrompts: try rawAgree.map(parsePromptSpec),
            stateReusePrompts: try rawReuse.map(parsePromptSpec),
            tok01States: tokStates
        )
    }

    func parsePromptSpec(_ dict: [String: Any]) throws -> RenderedPromptSpec {
        guard let id = dict["id"] as? String,
            let prefix = dict["state_prefix"] as? String,
            let full = dict["full_prompt"] as? String,
            let count = (dict["option_count"] as? NSNumber)?.intValue,
            let temp = (dict["temperature"] as? NSNumber)?.floatValue
        else {
            throw NSError(domain: "CPUQual", code: 10, userInfo: nil)
        }
        return RenderedPromptSpec(
            id: id,
            statePrefix: prefix,
            fullPrompt: full,
            optionCount: count,
            temperature: temp
        )
    }

    func elapsedMS(since startNS: UInt64) -> Double {
        let now = DispatchTime.now().uptimeNanoseconds
        guard now >= startNS else { return 0.0 }
        return Double(now - startNS) / 1_000_000.0
    }

    func percentile(_ values: [Double], _ p: Double) -> Double {
        guard !values.isEmpty else { return 0.0 }
        let sorted = values.sorted()
        let rank = Int(ceil(p * Double(sorted.count))) - 1
        return sorted[max(0, min(sorted.count - 1, rank))]
    }

    func parseRequest(_ raw: String) -> [String: Any] {
        guard let data = raw.data(using: .utf8),
            let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [:] }
        return obj
    }

    func encodeJSON(_ dict: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]),
            let text = String(data: data, encoding: .utf8)
        else { return "{\"status\":\"error\",\"error\":\"json_encode_failed\"}" }
        return text
    }
}
