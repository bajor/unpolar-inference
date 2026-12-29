import DecisionContract
import DecisionsCheckSupport
import Foundation
import ModelAdmission
import RuntimeExperiments

#if os(macOS)
    import LlamaReference
#endif

/// Metal-free macOS CPU reference executable linking `LlamaReference.xcframework` (`GGML_METAL=OFF`).
///
/// Routes host-side `ios-decision` `decisions check` and `TOK-01` (`llama_tokenize`) checks on
/// headless `macos-26` CI without initializing Metal (`069`, `ADR-0037` decision 2).
@main
struct DecisionsReferenceCLI {
    private static let usage =
        "Usage: decisions-reference <backends|check --manifest <release.json> ...|"
        + "runtime-check --model <gguf> --input <json-path>|"
        + "compare-derivation --parent-model <gguf> --derived-model <gguf> --input <json-path>|"
        + "score-batch --model <gguf> --input <json-path>|"
        + "tokenize --model <gguf> --text <str> [--normalize-nfc]|"
        + "tokenize-batch --model <gguf> --input <json-array-path> [--normalize-nfc]>"
    private static let checkUsage =
        "Usage: decisions-reference check --manifest <release.json> "
        + "[--profile <ios-decision|macos-decision>] [--contract-dir <dir>] [--report <path>]"

    static func main() {
        #if os(macOS)
            let args = Array(CommandLine.arguments.dropFirst())
            guard let subcommand = args.first else {
                exit(runBackends())
            }
            switch subcommand {
            case "backends", "runtime-info":
                exit(runBackends())
            case "check":
                exit(runCheck(Array(args.dropFirst())))
            case "runtime-check":
                exit(runRuntimeCheck(Array(args.dropFirst())))
            case "compare-derivation":
                exit(runCompareDerivation(Array(args.dropFirst())))
            case "score-batch":
                exit(runScoreBatch(Array(args.dropFirst())))
            case "tokenize":
                exit(runTokenize(Array(args.dropFirst())))
            case "tokenize-batch":
                exit(runTokenizeBatch(Array(args.dropFirst())))
            default:
                writeError("Unsupported subcommand '\(subcommand)'. \(usage)")
                exit(2)
            }
        #else
            writeError("decisions-reference is a macOS host-only reference executable")
            exit(2)
        #endif
    }

    private static func writeError(_ message: String) {
        FileHandle.standardError.write(Data((message + "\n").utf8))
    }
}

#if os(macOS)
    extension DecisionsReferenceCLI {
        private struct ModelValueArgs {
            let modelPath: String
            let value: String
            let normalizeNFC: Bool
        }

        private static func runCheck(_ args: [String]) -> Int32 {
            let outcome = ManifestReleaseChecker.run(arguments: args, usage: checkUsage)
            if let stdout = outcome.stdout {
                print(stdout)
            }
            if let stderr = outcome.stderr {
                writeError(stderr)
            }
            return outcome.exitCode
        }

        private static func runRuntimeCheck(_ args: [String]) -> Int32 {
            guard let parsed = parseModelArgs(args, valueFlag: "--input") else {
                writeError(usage)
                return 2
            }
            guard validateNoMetalBackends() else { return 1 }
            return ReferenceRuntimeCheck.run(
                modelPath: parsed.modelPath,
                inputPath: parsed.value,
                writeError: writeError
            )
        }

        private static func runScoreBatch(_ args: [String]) -> Int32 {
            guard let parsed = parseModelArgs(args, valueFlag: "--input") else {
                writeError(usage)
                return 2
            }
            guard validateNoMetalBackends() else { return 1 }
            return ReferenceBatchScorer.run(
                modelPath: parsed.modelPath,
                inputPath: parsed.value,
                writeError: writeError
            )
        }

        private static func runCompareDerivation(_ args: [String]) -> Int32 {
            var parentPath: String?
            var derivedPath: String?
            var inputPath: String?
            var idx = 0
            while idx < args.count {
                switch args[idx] {
                case "--parent-model" where idx + 1 < args.count:
                    parentPath = args[idx + 1]
                    idx += 2
                case "--derived-model" where idx + 1 < args.count:
                    derivedPath = args[idx + 1]
                    idx += 2
                case "--input" where idx + 1 < args.count:
                    inputPath = args[idx + 1]
                    idx += 2
                default:
                    writeError(usage)
                    return 2
                }
            }
            guard let parentPath, let derivedPath, let inputPath else {
                writeError(usage)
                return 2
            }
            guard validateNoMetalBackends() else { return 1 }
            return ReferenceDerivationCompare.run(
                parentModelPath: parentPath,
                derivedModelPath: derivedPath,
                inputPath: inputPath,
                writeError: writeError
            )
        }

        private static func registeredBackends() -> [RegisteredBackendInfo] {
            ggml_backend_load_all()
            let count = ggml_backend_dev_count()
            var result: [RegisteredBackendInfo] = []
            result.reserveCapacity(count)
            for idx in 0..<count {
                guard let dev = ggml_backend_dev_get(idx) else { continue }
                let name = ggml_backend_dev_name(dev).map { String(cString: $0) } ?? ""
                let desc = ggml_backend_dev_description(dev).map { String(cString: $0) } ?? ""
                let mapped: RegisteredBackendDeviceType
                switch ggml_backend_dev_type(dev) {
                case GGML_BACKEND_DEVICE_TYPE_CPU:
                    mapped = .cpu
                case GGML_BACKEND_DEVICE_TYPE_GPU:
                    mapped = .gpu
                case GGML_BACKEND_DEVICE_TYPE_IGPU:
                    mapped = .integratedGPU
                case GGML_BACKEND_DEVICE_TYPE_ACCEL:
                    mapped = .accelerator
                default:
                    mapped = .unknown
                }
                result.append(
                    RegisteredBackendInfo(name: name, description: desc, deviceType: mapped)
                )
            }
            return result
        }

        private static func runBackends() -> Int32 {
            let backends = registeredBackends()
            do {
                try BackendRegistrationValidator.validate(backends: backends, for: .iosDecision)
            } catch {
                writeError("\(error)")
                return 1
            }
            let payload = CanonicalJSONValue.object([
                "backends": .array(
                    backends.map {
                        .object([
                            "description": .string($0.description),
                            "device_type": .string($0.deviceType.rawValue),
                            "name": .string($0.name),
                        ])
                    }
                ),
                "metal_linked": .bool(false),
                "runtime": .string("llama.cpp"),
                "slice": .string("reference-macos-arm64"),
            ])
            print(payload.canonicalString())
            return 0
        }

        private static func runTokenize(_ args: [String]) -> Int32 {
            guard let parsed = parseModelArgs(args, valueFlag: "--text") else {
                writeError(usage)
                return 2
            }
            guard validateNoMetalBackends() else { return 1 }
            guard
                let batch = tokenizeBatchWithReferenceModel(
                    modelPath: parsed.modelPath,
                    texts: [parsed.value],
                    normalizeNFC: parsed.normalizeNFC
                ),
                let tokens = batch.first
            else {
                return 1
            }
            emitTokens(tokens)
            return 0
        }

        private static func runTokenizeBatch(_ args: [String]) -> Int32 {
            guard let parsed = parseModelArgs(args, valueFlag: "--input") else {
                writeError(usage)
                return 2
            }
            guard validateNoMetalBackends() else { return 1 }
            let texts: [String]
            do {
                let data = try Data(contentsOf: URL(fileURLWithPath: parsed.value))
                guard let decoded = try JSONSerialization.jsonObject(with: data) as? [String] else {
                    writeError("decisions-reference: --input must be a JSON array of strings")
                    return 2
                }
                texts = decoded
            } catch {
                writeError("decisions-reference: failed reading '\(parsed.value)': \(error)")
                return 2
            }
            guard
                let batch = tokenizeBatchWithReferenceModel(
                    modelPath: parsed.modelPath,
                    texts: texts,
                    normalizeNFC: parsed.normalizeNFC
                )
            else {
                return 1
            }
            let payload = CanonicalJSONValue.object([
                "batch": .array(
                    batch.map { seq in .array(seq.map { .int(Int64($0)) }) }
                ),
                "count": .int(Int64(batch.count)),
            ])
            print(payload.canonicalString())
            return 0
        }

        private static func validateNoMetalBackends() -> Bool {
            do {
                try BackendRegistrationValidator.validate(
                    backends: registeredBackends(),
                    for: .iosDecision
                )
                return true
            } catch {
                writeError("\(error)")
                return false
            }
        }

        private static func parseModelArgs(
            _ args: [String],
            valueFlag: String
        ) -> ModelValueArgs? {
            var modelPath: String?
            var value: String?
            var normalizeNFC = false
            var idx = 0
            while idx < args.count {
                switch args[idx] {
                case "--model" where idx + 1 < args.count:
                    modelPath = args[idx + 1]
                    idx += 2
                case valueFlag where idx + 1 < args.count:
                    value = args[idx + 1]
                    idx += 2
                case "--normalize-nfc":
                    normalizeNFC = true
                    idx += 1
                default:
                    return nil
                }
            }
            guard let modelPath, let value else { return nil }
            return ModelValueArgs(modelPath: modelPath, value: value, normalizeNFC: normalizeNFC)
        }

        private static func tokenizeBatchWithReferenceModel(
            modelPath: String,
            texts: [String],
            normalizeNFC: Bool
        ) -> [[llama_token]]? {
            var params = llama_model_default_params()
            params.load_mode = LLAMA_LOAD_MODE_MMAP
            params.lazy_mode = LLAMA_LAZY_MODE_OFF
            params.use_extra_bufts = false
            params.vocab_only = true
            params.n_gpu_layers = 0

            guard
                let model = modelPath.withCString({ llama_model_load_from_file($0, params) })
            else {
                writeError("decisions-reference: failed to load vocab from '\(modelPath)'")
                return nil
            }
            defer { llama_model_free(model) }
            guard let vocab = llama_model_get_vocab(model) else {
                writeError("decisions-reference: model missing vocab")
                return nil
            }
            var out: [[llama_token]] = []
            out.reserveCapacity(texts.count)
            for raw in texts {
                guard
                    let seq = tokenizeSingleText(
                        vocab: vocab,
                        text: normalizeNFC ? raw.precomposedStringWithCanonicalMapping : raw
                    )
                else {
                    return nil
                }
                out.append(seq)
            }
            return out
        }

        private static func tokenizeSingleText(
            vocab: OpaquePointer,
            text: String
        ) -> [llama_token]? {
            let utf8 = Array(text.utf8)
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
                writeError("decisions-reference: llama_tokenize failed with \(count)")
                return nil
            }
            return Array(tokens.prefix(Int(count)))
        }

        private static func emitTokens(_ tokens: [llama_token]) {
            let payload = CanonicalJSONValue.object([
                "count": .int(Int64(tokens.count)),
                "tokens": .array(tokens.map { .int(Int64($0)) }),
            ])
            print(payload.canonicalString())
        }
    }
#endif
