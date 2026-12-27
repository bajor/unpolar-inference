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
        + "tokenize --model <gguf> --text <str>>"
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
            case "tokenize":
                exit(runTokenize(Array(args.dropFirst())))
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

    #if os(macOS)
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
            guard let (modelPath, text) = parseTokenizeArgs(args) else {
                writeError(usage)
                return 2
            }
            do {
                try BackendRegistrationValidator.validate(
                    backends: registeredBackends(),
                    for: .iosDecision
                )
            } catch {
                writeError("\(error)")
                return 1
            }
            guard let tokens = tokenizeWithReferenceModel(modelPath: modelPath, text: text) else {
                return 1
            }
            emitTokens(tokens)
            return 0
        }

        private static func parseTokenizeArgs(_ args: [String]) -> (String, String)? {
            var modelPath: String?
            var text: String?
            var idx = 0
            while idx < args.count {
                switch args[idx] {
                case "--model" where idx + 1 < args.count:
                    modelPath = args[idx + 1]
                    idx += 2
                case "--text" where idx + 1 < args.count:
                    text = args[idx + 1]
                    idx += 2
                default:
                    return nil
                }
            }
            guard let modelPath, let text else { return nil }
            return (modelPath, text)
        }

        private static func tokenizeWithReferenceModel(
            modelPath: String,
            text: String
        ) -> [llama_token]? {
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
            let byteCount = Int32(text.utf8.count)
            var tokens = [llama_token](repeating: 0, count: max(64, Int(byteCount) + 16))
            var count = text.withCString {
                llama_tokenize(vocab, $0, byteCount, &tokens, Int32(tokens.count), false, true)
            }
            if count < 0 {
                tokens = [llama_token](repeating: 0, count: Int(-count))
                count = text.withCString {
                    llama_tokenize(vocab, $0, byteCount, &tokens, Int32(tokens.count), false, true)
                }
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
    #endif
}
