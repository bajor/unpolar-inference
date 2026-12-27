import BasalRuntime
import DecisionContract
import Foundation
import ModelAdmission

/// Generates a deterministic, ~200 KB valid 2-layer hybrid `qwen35` GGUF v3 file in temp storage
/// directly from `contract/tok01-parity/fixture-tokenizer.json` so `llama.cpp b12110` loads,
/// tokenizes (`TOK-01`), validates 255 option codes (`DEC-01`), and runs `llama_memory_seq_cp`
/// (`MODEL-05`) with zero `.gguf` weights committed to git (`HYG-01`, `072`).
enum SyntheticQwen35GGUFBuilder {
    static let qwen35ChatTemplate =
        "{% for message in messages %}"
        + "<|im_start|>{{ message.role }}\n{{ message.content }}<|im_end|>\n"
        + "{% endfor %}<|im_start|>assistant\n<think>\n\n</think>\n\n"

    static let defaultTokenizerConfigJSON =
        "{\"bos_token\":null,\"eos_token\":\"<|endoftext|>\","
        + "\"additional_special_tokens\":[\"<|im_start|>\",\"<|im_end|>\"]}\n"

    private struct TensorSpec {
        let name: String
        let dims: [UInt64]
        let values: [Float]
    }

    private struct VocabData {
        let tokens: [String]
        let tokenTypes: [Int32]
        let merges: [String]
    }

    static func buildGGUFData(fromFixtureTokenizerURL url: URL) throws -> Data {
        let vocab = try parseFixtureTokenizer(at: url)
        let tensors = buildTinyQwen35Tensors(vocabSize: vocab.tokens.count)
        return encodeGGUF(vocab: vocab, tensors: tensors)
    }

    private static func parseFixtureTokenizer(at url: URL) throws -> VocabData {
        let data = try Data(contentsOf: url)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            let model = root["model"] as? [String: Any],
            let rawVocab = model["vocab"] as? [String: Any],
            let rawMerges = model["merges"] as? [[String]]
        else {
            throw NSError(
                domain: "SyntheticQwen35GGUFBuilder",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Invalid fixture-tokenizer.json"]
            )
        }
        var maxID = -1
        var byID: [Int: (token: String, type: Int32)] = [:]
        for (piece, idAny) in rawVocab {
            guard let id = idAny as? Int else { continue }
            byID[id] = (piece, 1)
            maxID = max(maxID, id)
        }
        if let added = root["added_tokens"] as? [[String: Any]] {
            for entry in added {
                guard let id = entry["id"] as? Int,
                    let content = entry["content"] as? String
                else { continue }
                let isSpecial = (entry["special"] as? Bool) ?? false
                // LLAMA_TOKEN_TYPE_CONTROL = 3, LLAMA_TOKEN_TYPE_USER_DEFINED = 4
                byID[id] = (content, isSpecial ? 3 : 4)
                maxID = max(maxID, id)
            }
        }
        let count = maxID + 1
        var tokens = [String](repeating: "", count: count)
        var types = [Int32](repeating: 1, count: count)
        for idx in 0..<count {
            if let item = byID[idx] {
                tokens[idx] = item.token
                types[idx] = item.type
            }
        }
        let merges = rawMerges.compactMap { pair -> String? in
            guard pair.count == 2 else { return nil }
            return "\(pair[0]) \(pair[1])"
        }
        return VocabData(tokens: tokens, tokenTypes: types, merges: merges)
    }

    private static func buildTinyQwen35Tensors(vocabSize: Int) -> [TensorSpec] {
        let embd = 32
        var list: [TensorSpec] = [
            makeTensor("output_norm.weight", dims: [UInt64(embd)], fill: 1.0),
            makeDeterministicMatrix(
                "token_embd.weight",
                dims: [UInt64(embd), UInt64(vocabSize)],
                scale: 0.08,
                seed: 1
            ),
        ]
        appendDeltaNetLayer(embd: embd, ffn: 64, into: &list)
        appendFullAttentionLayer(embd: embd, ffn: 64, into: &list)
        return list
    }

    private static func appendDeltaNetLayer(embd: Int, ffn: Int, into list: inout [TensorSpec]) {
        let ssmState = 16
        let ssmInner = 32
        let ssmRank = 2
        list.append(makeTensor("blk.0.attn_norm.weight", dims: [UInt64(embd)], fill: 1.0))
        list.append(makeTensor("blk.0.post_attention_norm.weight", dims: [UInt64(embd)], fill: 1.0))
        list.append(
            makeDeterministicMatrix(
                "blk.0.attn_gate.weight", dims: [UInt64(embd), UInt64(ssmInner)], scale: 0.04,
                seed: 2)
        )
        list.append(
            makeDeterministicMatrix(
                "blk.0.attn_qkv.weight", dims: [UInt64(embd), UInt64(3 * ssmInner)], scale: 0.04,
                seed: 3)
        )
        list.append(
            makeDeterministicMatrix(
                "blk.0.ssm_conv1d.weight", dims: [4, UInt64(3 * ssmInner)], scale: 0.05, seed: 4)
        )
        list.append(makeTensor("blk.0.ssm_a", dims: [UInt64(ssmRank)], fill: -0.5))
        list.append(
            makeDeterministicMatrix(
                "blk.0.ssm_alpha.weight", dims: [UInt64(embd), UInt64(ssmRank)], scale: 0.03,
                seed: 5)
        )
        list.append(
            makeDeterministicMatrix(
                "blk.0.ssm_beta.weight", dims: [UInt64(embd), UInt64(ssmRank)], scale: 0.03,
                seed: 6)
        )
        list.append(makeTensor("blk.0.ssm_dt.bias", dims: [UInt64(ssmRank)], fill: 0.1))
        list.append(makeTensor("blk.0.ssm_norm.weight", dims: [UInt64(ssmState)], fill: 1.0))
        list.append(
            makeDeterministicMatrix(
                "blk.0.ssm_out.weight", dims: [UInt64(ssmInner), UInt64(embd)], scale: 0.04,
                seed: 7)
        )
        appendFFN(prefix: "blk.0", embd: embd, ffn: ffn, seedBase: 10, into: &list)
    }

    private static func appendFullAttentionLayer(
        embd: Int,
        ffn: Int,
        into list: inout [TensorSpec]
    ) {
        let headDim = 16
        list.append(makeTensor("blk.1.attn_norm.weight", dims: [UInt64(embd)], fill: 1.0))
        list.append(makeTensor("blk.1.post_attention_norm.weight", dims: [UInt64(embd)], fill: 1.0))
        list.append(
            makeDeterministicMatrix(
                "blk.1.attn_q.weight",
                dims: [UInt64(embd), UInt64(4 * headDim)],
                scale: 0.04,
                seed: 20
            )
        )
        list.append(
            makeDeterministicMatrix(
                "blk.1.attn_k.weight",
                dims: [UInt64(embd), UInt64(headDim)],
                scale: 0.04,
                seed: 21
            )
        )
        list.append(
            makeDeterministicMatrix(
                "blk.1.attn_v.weight",
                dims: [UInt64(embd), UInt64(headDim)],
                scale: 0.04,
                seed: 22
            )
        )
        list.append(makeTensor("blk.1.attn_q_norm.weight", dims: [UInt64(headDim)], fill: 1.0))
        list.append(makeTensor("blk.1.attn_k_norm.weight", dims: [UInt64(headDim)], fill: 1.0))
        list.append(
            makeDeterministicMatrix(
                "blk.1.attn_output.weight",
                dims: [UInt64(2 * headDim), UInt64(embd)],
                scale: 0.04,
                seed: 23
            )
        )
        appendFFN(prefix: "blk.1", embd: embd, ffn: ffn, seedBase: 30, into: &list)
    }

    private static func appendFFN(
        prefix: String,
        embd: Int,
        ffn: Int,
        seedBase: Int,
        into list: inout [TensorSpec]
    ) {
        list.append(
            makeDeterministicMatrix(
                "\(prefix).ffn_gate.weight",
                dims: [UInt64(embd), UInt64(ffn)],
                scale: 0.04,
                seed: seedBase
            )
        )
        list.append(
            makeDeterministicMatrix(
                "\(prefix).ffn_up.weight",
                dims: [UInt64(embd), UInt64(ffn)],
                scale: 0.04,
                seed: seedBase + 1
            )
        )
        list.append(
            makeDeterministicMatrix(
                "\(prefix).ffn_down.weight",
                dims: [UInt64(ffn), UInt64(embd)],
                scale: 0.04,
                seed: seedBase + 2
            )
        )
    }

    private static func makeTensor(_ name: String, dims: [UInt64], fill: Float) -> TensorSpec {
        let count = Int(dims.reduce(1, *))
        return TensorSpec(name: name, dims: dims, values: [Float](repeating: fill, count: count))
    }

    private static func makeDeterministicMatrix(
        _ name: String,
        dims: [UInt64],
        scale: Float,
        seed: Int
    ) -> TensorSpec {
        let count = Int(dims.reduce(1, *))
        var values = [Float](repeating: 0, count: count)
        var state: UInt64 = UInt64(seed) &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        for idx in 0..<count {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            let unit = Float(Double(state >> 40) / Double(1 << 24)) * 2.0 - 1.0
            values[idx] = unit * scale
        }
        return TensorSpec(name: name, dims: dims, values: values)
    }
}

extension SyntheticQwen35GGUFBuilder {
    private static let ggufAlign = 32

    private static func encodeGGUF(vocab: VocabData, tensors: [TensorSpec]) -> Data {
        var header = Data([0x47, 0x47, 0x55, 0x46])
        appendUInt32(&header, 3)
        appendUInt64(&header, UInt64(tensors.count))
        appendUInt64(&header, 29)
        appendQwen35Metadata(&header, vocab: vocab)
        appendTensorTableAndData(&header, tensors: tensors)
        return header
    }

    private static func appendQwen35Metadata(_ header: inout Data, vocab: VocabData) {
        appendStringKV(&header, "general.architecture", "qwen35")
        appendStringKV(&header, "general.type", "model")
        appendStringKV(&header, "general.name", "synthetic-qwen35-fixture")
        appendUInt32KV(&header, "qwen35.block_count", 2)
        appendUInt32KV(&header, "qwen35.context_length", 2048)
        appendUInt32KV(&header, "qwen35.embedding_length", 32)
        appendUInt32KV(&header, "qwen35.feed_forward_length", 64)
        appendUInt32KV(&header, "qwen35.attention.head_count", 2)
        appendUInt32KV(&header, "qwen35.attention.head_count_kv", 1)
        appendUInt32KV(&header, "qwen35.attention.key_length", 16)
        appendUInt32KV(&header, "qwen35.attention.value_length", 16)
        appendFloat32KV(&header, "qwen35.attention.layer_norm_rms_epsilon", 1e-6)
        appendFloat32KV(&header, "qwen35.rope.freq_base", 10_000_000.0)
        appendUInt32KV(&header, "qwen35.rope.dimension_count", 16)
        appendInt32ArrayKV(&header, "qwen35.rope.dimension_sections", [4, 2, 2, 0])
        appendUInt32KV(&header, "qwen35.ssm.conv_kernel", 4)
        appendUInt32KV(&header, "qwen35.ssm.state_size", 16)
        appendUInt32KV(&header, "qwen35.ssm.group_count", 2)
        appendUInt32KV(&header, "qwen35.ssm.time_step_rank", 2)
        appendUInt32KV(&header, "qwen35.ssm.inner_size", 32)
        appendUInt32KV(&header, "qwen35.full_attention_interval", 2)
        appendBoolArrayKV(&header, "qwen35.attention.recurrent_layers", [true, false])
        appendStringKV(&header, "tokenizer.ggml.model", "gpt2")
        appendStringKV(&header, "tokenizer.ggml.pre", "qwen35")
        appendUInt32KV(&header, "tokenizer.ggml.eos_token_id", 680)
        appendBoolKV(&header, "tokenizer.ggml.add_bos_token", false)
        appendStringArrayKV(&header, "tokenizer.ggml.tokens", vocab.tokens)
        appendInt32ArrayKV(&header, "tokenizer.ggml.token_type", vocab.tokenTypes)
        appendStringArrayKV(&header, "tokenizer.ggml.merges", vocab.merges)
    }

    private static func appendTensorTableAndData(_ header: inout Data, tensors: [TensorSpec]) {
        var tensorData = Data()
        var offsets: [UInt64] = []
        offsets.reserveCapacity(tensors.count)
        for spec in tensors {
            padToAlign(&tensorData, alignment: ggufAlign)
            offsets.append(UInt64(tensorData.count))
            spec.values.withUnsafeBufferPointer { buf in
                tensorData.append(contentsOf: UnsafeRawBufferPointer(buf))
            }
        }
        for (spec, offset) in zip(tensors, offsets) {
            appendString(&header, spec.name)
            appendUInt32(&header, UInt32(spec.dims.count))
            for dim in spec.dims {
                appendUInt64(&header, dim)
            }
            appendUInt32(&header, 0)
            appendUInt64(&header, offset)
        }
        padToAlign(&header, alignment: ggufAlign)
        header.append(tensorData)
    }

    private static func padToAlign(_ data: inout Data, alignment: Int) {
        let rem = data.count % alignment
        if rem != 0 {
            data.append(Data(count: alignment - rem))
        }
    }

    private static func appendUInt32(_ data: inout Data, _ value: UInt32) {
        var little = value.littleEndian
        withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
    }

    private static func appendInt32(_ data: inout Data, _ value: Int32) {
        var little = value.littleEndian
        withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
    }

    private static func appendUInt64(_ data: inout Data, _ value: UInt64) {
        var little = value.littleEndian
        withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
    }

    private static func appendFloat32(_ data: inout Data, _ value: Float) {
        appendUInt32(&data, value.bitPattern)
    }

    private static func appendString(_ data: inout Data, _ value: String) {
        let bytes = Data(value.utf8)
        appendUInt64(&data, UInt64(bytes.count))
        data.append(bytes)
    }

    private static func appendStringKV(_ data: inout Data, _ key: String, _ value: String) {
        appendString(&data, key)
        appendUInt32(&data, 8)
        appendString(&data, value)
    }

    private static func appendUInt32KV(_ data: inout Data, _ key: String, _ value: UInt32) {
        appendString(&data, key)
        appendUInt32(&data, 4)
        appendUInt32(&data, value)
    }

    private static func appendFloat32KV(_ data: inout Data, _ key: String, _ value: Float) {
        appendString(&data, key)
        appendUInt32(&data, 6)
        appendFloat32(&data, value)
    }

    private static func appendBoolKV(_ data: inout Data, _ key: String, _ value: Bool) {
        appendString(&data, key)
        appendUInt32(&data, 7)
        data.append(value ? 1 : 0)
    }

    private static func appendStringArrayKV(_ data: inout Data, _ key: String, _ values: [String]) {
        appendString(&data, key)
        appendUInt32(&data, 9)
        appendUInt32(&data, 8)
        appendUInt64(&data, UInt64(values.count))
        for item in values {
            appendString(&data, item)
        }
    }

    private static func appendInt32ArrayKV(_ data: inout Data, _ key: String, _ values: [Int32]) {
        appendString(&data, key)
        appendUInt32(&data, 9)
        appendUInt32(&data, 5)
        appendUInt64(&data, UInt64(values.count))
        for item in values {
            appendInt32(&data, item)
        }
    }

    private static func appendBoolArrayKV(_ data: inout Data, _ key: String, _ values: [Bool]) {
        appendString(&data, key)
        appendUInt32(&data, 9)
        appendUInt32(&data, 7)
        appendUInt64(&data, UInt64(values.count))
        for item in values {
            data.append(item ? 1 : 0)
        }
    }
}
