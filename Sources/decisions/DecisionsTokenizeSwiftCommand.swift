import BasalRuntime
import DecisionContract
import Foundation

/// Host CLI command `decisions tokenize-swift` for pure-Swift BPE parity verification (`TOK-01`, `068`).
enum DecisionsTokenizeSwiftCommand {
    private static let usage =
        "Usage: decisions tokenize-swift --tokenizer <tokenizer.json|table.utok> "
        + "[--expected-sha256 <hex>] [--expected-bytes <n>] "
        + "(--text <str> | --input <json-array-path>) [--check-option-codes]"

    private struct Options {
        var tokenizerPath: String?
        var expectedSHA256: SHA256Digest?
        var expectedBytes: UInt64?
        var text: String?
        var inputPath: String?
        var checkOptionCodes = false

        static func parse(_ args: [String]) -> Options? {
            var opts = Options()
            var idx = 0
            while idx < args.count {
                guard let step = opts.consumeFlag(args, at: idx) else { return nil }
                idx += step
            }
            guard opts.tokenizerPath != nil else { return nil }
            let hasInput = (opts.text != nil) != (opts.inputPath != nil)
            guard hasInput || opts.checkOptionCodes else { return nil }
            return opts
        }

        private mutating func consumeFlag(_ args: [String], at idx: Int) -> Int? {
            let flag = args[idx]
            if flag == "--check-option-codes" {
                checkOptionCodes = true
                return 1
            }
            guard idx + 1 < args.count else { return nil }
            let value = args[idx + 1]
            switch flag {
            case "--tokenizer":
                tokenizerPath = value
            case "--expected-sha256":
                guard let digest = SHA256Digest(rawValue: value) else { return nil }
                expectedSHA256 = digest
            case "--expected-bytes":
                guard let parsed = UInt64(value) else { return nil }
                expectedBytes = parsed
            case "--text":
                text = value
            case "--input":
                inputPath = value
            default:
                return nil
            }
            return 2
        }
    }

    static func run(_ args: [String], writeError: (String) -> Void) -> Int32 {
        guard let opts = Options.parse(args), let tokenizerPath = opts.tokenizerPath else {
            writeError(usage)
            return 2
        }
        let tokenizer: Qwen35BPETokenizer
        do {
            let url = URL(fileURLWithPath: tokenizerPath)
            if url.pathExtension.lowercased() == "utok" {
                tokenizer = try Qwen35BPETokenizer.loadCompactTable(
                    from: url,
                    expectedTokenizerSHA256: opts.expectedSHA256,
                    expectedTokenizerBytes: opts.expectedBytes
                )
            } else {
                tokenizer = try Qwen35BPETokenizer.load(
                    fromTokenizerJSON: url,
                    expectedSHA256: opts.expectedSHA256,
                    expectedBytes: opts.expectedBytes
                )
            }
        } catch {
            writeError("\(error)")
            return 1
        }
        return executeTokenization(tokenizer: tokenizer, opts: opts, writeError: writeError)
    }

    private static func executeTokenization(
        tokenizer: Qwen35BPETokenizer,
        opts: Options,
        writeError: (String) -> Void
    ) -> Int32 {
        var resultEntries: [String: CanonicalJSONValue] = [
            "tokenizer_bytes": .uint(tokenizer.sourceBytes),
            "tokenizer_sha256": .string(tokenizer.sourceSHA256.rawValue),
        ]
        do {
            if opts.checkOptionCodes {
                let counter = Format2PromptTokenCounter(tokenizer: tokenizer)
                let codeIDs = try counter.validateOptionCodes()
                resultEntries["code_ids"] = .array(codeIDs.map { .int(Int64($0)) })
            }
            if let text = opts.text {
                let ids = try tokenizer.tokenize(text)
                resultEntries["count"] = .int(Int64(ids.count))
                resultEntries["tokens"] = .array(ids.map { .int(Int64($0)) })
            } else if let inputPath = opts.inputPath {
                let raw = try Data(contentsOf: URL(fileURLWithPath: inputPath))
                guard let texts = try JSONSerialization.jsonObject(with: raw) as? [String] else {
                    writeError("decisions tokenize-swift: --input must be a JSON array of strings")
                    return 2
                }
                var batch: [CanonicalJSONValue] = []
                batch.reserveCapacity(texts.count)
                for item in texts {
                    let ids = try tokenizer.tokenize(item)
                    batch.append(.array(ids.map { .int(Int64($0)) }))
                }
                resultEntries["batch"] = .array(batch)
            }
        } catch {
            writeError("\(error)")
            return 1
        }
        print(CanonicalJSONValue.object(resultEntries).canonicalString())
        return 0
    }
}
