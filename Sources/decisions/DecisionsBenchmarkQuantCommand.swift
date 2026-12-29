import BasalRuntime
import DecisionContract
import DecisionsCheckSupport
import Foundation
import QuantBenchmark
import RuntimeExperiments

/// Executes `decisions benchmark-quant` implementing `071b` (`ADR-0072`, `B1`–`B5`).
enum DecisionsBenchmarkQuantCommand {
    private static let usage =
        "Usage: decisions benchmark-quant --pico-reference <pico-q8.gguf> "
        + "--picot-q8 <pico-t-q8.gguf> --quant-variants Q5_K_M=<path>[,Q4_K_M=<path>] "
        + "--dataset <golden.jsonl> --out-json <report.json> --out-md <report.md> "
        + "[--pico-dir <dir>] [--picot-dir <dir>] [--picot-tokenizer <path>] "
        + "[--dataset-kind synthetic-scaffold|author-apache2-200-300] "
        + "[--contract-dir <dir>] [--reference-bin <path>] [--n-threads <int>]"

    static func run(_ args: [String], writeError: (String) -> Void) -> Int32 {
        #if os(macOS)
            return runMacOS(args, writeError: writeError)
        #else
            writeError("decisions benchmark-quant is supported on macOS hosts only")
            return 2
        #endif
    }
}

#if os(macOS)
    extension DecisionsBenchmarkQuantCommand {
        private struct QuantVariantSpec {
            let kind: QuantizationKind
            let path: String
        }

        private struct Options {
            var picoReferencePath: String?
            var picotQ8Path: String?
            var quantVariants: [QuantVariantSpec] = []
            var datasetPath: String?
            var outJSONPath: String?
            var outMDPath: String?
            var picoDir: String?
            var picotDir: String?
            var picotTokenizerPath: String?
            var datasetKind: GoldenDatasetKind?
            var contractDir: String?
            var referenceBin: String?
            var nThreads: Int?
        }

        private struct CLIError: Error, CustomStringConvertible {
            let exitCode: Int32
            let description: String
        }

        private struct ScoringContext {
            let referenceBin: String
            let settings: RuntimeSettings
            let nThreads: Int
            let normalizeNFC: Bool
            let renderer: Format2PromptRenderer
            let cases: [[String: Any]]
        }

        private static func runMacOS(_ args: [String], writeError: (String) -> Void) -> Int32 {
            do {
                let opts = try parseOptions(args)
                let report = try executeBenchmark(opts)
                try writeOutputs(report: report, opts: opts)
                emitSummary(report: report, opts: opts)
                if !report.allGatesPassed {
                    for failure in report.breachedGates {
                        writeError("GATE FAILED: \(failure.description)")
                    }
                    return 1
                }
                return 0
            } catch let cliErr as CLIError {
                writeError(cliErr.description)
                return cliErr.exitCode
            } catch {
                writeError("decisions benchmark-quant: \(error)")
                return 1
            }
        }

        private struct LoadedDataset {
            let kind: GoldenDatasetKind
            let sha256: SHA256Digest
            let records: [GoldenRecord]
        }

        private struct PolishTokenizationResult {
            let refCounts: [Int]
            let candIDs: [[Int32]]
            let byteFallbackIDs: Set<Int32>
        }

        private static func executeBenchmark(_ opts: Options) throws -> QuantBenchmarkReport {
            let dataset = try loadDataset(opts)
            let picoRefPath = opts.picoReferencePath ?? ""
            let picotQ8Path = opts.picotQ8Path ?? ""
            let picoDirURL = resolveDirectory(explicit: opts.picoDir, fallbackFile: picoRefPath)
            let picoModelDir = try BasalModelDirectory.load(
                directoryPath: picoDirURL.path,
                explicitGGUFPath: picoRefPath,
                tokenizerBindingPolicy: .unboundHarness,
                calibrationMode: .directoryDefault
            )
            let picotTokURL = try resolvePicotTokenizerURL(
                opts: opts,
                picotQ8Path: picotQ8Path
            )
            let tokData = try tokenizePolishSamples(
                records: dataset.records,
                picoTokenizerURL: picoDirURL.appendingPathComponent("tokenizer.json"),
                picotTokenizerURL: picotTokURL
            )
            let scoringCtx = try buildScoringContext(
                opts: opts,
                modelDir: picoModelDir,
                records: dataset.records
            )
            return try scoreAndEvaluate(
                opts: opts,
                dataset: dataset,
                tokData: tokData,
                scoringCtx: scoringCtx
            )
        }

        private static func scoreAndEvaluate(
            opts: Options,
            dataset: LoadedDataset,
            tokData: PolishTokenizationResult,
            scoringCtx: ScoringContext
        ) throws -> QuantBenchmarkReport {
            let picoRefPath = opts.picoReferencePath ?? ""
            let picotQ8Path = opts.picotQ8Path ?? ""
            let refSnap = try ArtifactMetadataReader.streamDigest(
                of: URL(fileURLWithPath: picoRefPath)
            )
            let refProbs = try scoreGGUF(modelPath: picoRefPath, ctx: scoringCtx)
            let picotSnap = try ArtifactMetadataReader.streamDigest(
                of: URL(fileURLWithPath: picotQ8Path)
            )
            let picotProbs = try scoreGGUF(modelPath: picotQ8Path, ctx: scoringCtx)
            let quantInputs = try opts.quantVariants.map { spec in
                let snap = try ArtifactMetadataReader.streamDigest(
                    of: URL(fileURLWithPath: spec.path)
                )
                return QuantBenchmarkEvaluationInput.QuantVariantScores(
                    variant: "pico-t-\(spec.kind.rawValue)",
                    quantization: spec.kind,
                    sha256: snap.sha256,
                    artifactBytes: snap.bytes,
                    optionProbabilities: try scoreGGUF(modelPath: spec.path, ctx: scoringCtx)
                )
            }
            let evalInput = QuantBenchmarkEvaluationInput(
                datasetKind: dataset.kind,
                datasetSHA256: dataset.sha256,
                records: dataset.records,
                referenceModel: .init(
                    variant: ReferenceModelSummary.canonicalName,
                    sha256: refSnap.sha256,
                    artifactBytes: refSnap.bytes,
                    optionProbabilities: refProbs
                ),
                picotQ8: .init(
                    variant: "pico-t-Q8_0",
                    sha256: picotSnap.sha256,
                    artifactBytes: picotSnap.bytes,
                    optionProbabilities: picotProbs
                ),
                referencePLTokenCounts: tokData.refCounts,
                picotPLTokenIDs: tokData.candIDs,
                picotByteFallbackTokenIDs: tokData.byteFallbackIDs,
                quantizationVariants: quantInputs
            )
            return try QuantBenchmarkEvaluator.evaluate(evalInput)
        }

        private static func loadDataset(_ opts: Options) throws -> LoadedDataset {
            let path = opts.datasetPath ?? ""
            let url = URL(fileURLWithPath: path)
            let data: Data
            do {
                data = try Data(contentsOf: url)
            } catch {
                throw CLIError(
                    exitCode: 2,
                    description: "failed reading dataset '\(path)': \(error.localizedDescription)"
                )
            }
            guard let text = String(data: data, encoding: .utf8) else {
                throw CLIError(exitCode: 2, description: "dataset '\(path)' is not valid UTF-8")
            }
            let records = try GoldenDatasetParser.parseJSONL(text)
            let sha = GoldenDatasetParser.datasetSHA256(text)
            let inferred: GoldenDatasetKind =
                (200...300).contains(records.count) ? .authorApache2 : .syntheticScaffold
            let kind = opts.datasetKind ?? inferred
            if kind == .authorApache2 && !(200...300).contains(records.count) {
                throw CLIError(
                    exitCode: 2,
                    description: "author-apache2-200-300 requires 200...300 records "
                        + "(got \(records.count))"
                )
            }
            return LoadedDataset(kind: kind, sha256: sha, records: records)
        }

        private static func resolveDirectory(explicit: String?, fallbackFile: String) -> URL {
            if let explicit {
                return URL(fileURLWithPath: explicit, isDirectory: true)
            }
            return URL(fileURLWithPath: fallbackFile).deletingLastPathComponent()
        }

        private static func resolvePicotTokenizerURL(
            opts: Options,
            picotQ8Path: String
        ) throws -> URL {
            if let explicit = opts.picotTokenizerPath {
                return URL(fileURLWithPath: explicit)
            }
            let dir = resolveDirectory(explicit: opts.picotDir, fallbackFile: picotQ8Path)
            let preferred = dir.appendingPathComponent("pico-t-tokenizer.json")
            if FileManager.default.fileExists(atPath: preferred.path) {
                return preferred
            }
            let fallback = dir.appendingPathComponent("tokenizer.json")
            if FileManager.default.fileExists(atPath: fallback.path) {
                return fallback
            }
            throw CLIError(
                exitCode: 2,
                description: "missing pico-t-tokenizer.json or tokenizer.json in '\(dir.path)'; "
                    + "pass --picot-tokenizer"
            )
        }

        private static func tokenizePolishSamples(
            records: [GoldenRecord],
            picoTokenizerURL: URL,
            picotTokenizerURL: URL
        ) throws -> PolishTokenizationResult {
            let picoTok = try Qwen35BPETokenizer.load(fromTokenizerJSON: picoTokenizerURL)
            let picotTok = try Qwen35BPETokenizer.load(fromTokenizerJSON: picotTokenizerURL)
            let plTexts = records.filter { $0.language == .polish }.map(\.stateText)
            let refCounts = try plTexts.map { try picoTok.tokenize($0).count }
            let candIDs = try plTexts.map { try picotTok.tokenize($0) }
            // Bytes 0x80...0xFF are non-ASCII UTF-8 byte-fallback tokens in GPT-2/Qwen3.5 BPE.
            let fallbackIDs = Set(picotTok.byteToTokenID[128..<256])
            return PolishTokenizationResult(
                refCounts: refCounts,
                candIDs: candIDs,
                byteFallbackIDs: fallbackIDs
            )
        }

        private static func buildScoringContext(
            opts: Options,
            modelDir: BasalModelDirectory,
            records: [GoldenRecord]
        ) throws -> ScoringContext {
            let refBin = try DecisionsCheckRuntimeRunner.resolveReferenceBinary(
                explicit: opts.referenceBin
            )
            let settings = try DecisionsCheckDerivationRunner.resolveComparisonSettings(
                contractDir: opts.contractDir
            )
            let renderer = Format2PromptRenderer(
                chatTemplate: modelDir.chatTemplate,
                neutralizer: Format2Neutralizer(specialTokenNames: modelDir.specialTokenNames)
            )
            let cases: [[String: Any]] = try records.map { rec in
                let lang = Format2Language.detect(
                    state: rec.stateText,
                    instructions: rec.question
                )
                let f2Q = try Format2Question(
                    name: rec.id,
                    kind: .choice,
                    instructions: rec.question,
                    language: lang,
                    keys: rec.answers,
                    options: rec.answers
                )
                let rendered = try renderer.render(state: rec.stateText, question: f2Q)
                let temp = modelDir.calibration.temperature(
                    for: .choice,
                    optionCount: rec.answers.count
                )
                return [
                    "full_prompt": rendered.prompt,
                    "option_count": rec.answers.count,
                    "temperature": Double(temp),
                ]
            }
            return ScoringContext(
                referenceBin: refBin,
                settings: settings,
                nThreads: opts.nThreads ?? settings.nThreads,
                normalizeNFC: modelDir.requiresNFCBeforeTokenize,
                renderer: renderer,
                cases: cases
            )
        }

        private static func scoreGGUF(
            modelPath: String,
            ctx: ScoringContext
        ) throws -> [[Double]] {
            let tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("decisions-bquant-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }

            let inputURL = tempDir.appendingPathComponent("score-input.json")
            let payload: [String: Any] = [
                "n_ctx": ctx.settings.nCtx,
                "n_batch": ctx.settings.nBatch,
                "n_ubatch": ctx.settings.nUbatch,
                "n_threads": ctx.nThreads,
                "normalize_nfc": ctx.normalizeNFC,
                "option_code_probe_prompt": ctx.renderer.optionCodeProbePrompt(),
                "option_codes": Format2OptionCodes.codes,
                "cases": ctx.cases,
            ]
            try JSONSerialization.data(withJSONObject: payload, options: [])
                .write(to: inputURL, options: .atomic)

            let proc = try DecisionsCheckRuntimeRunner.spawnProcess(
                executable: ctx.referenceBin,
                arguments: [
                    "score-batch",
                    "--model", modelPath,
                    "--input", inputURL.path,
                ]
            )
            guard proc.status == 0 else {
                let detail = [proc.stderr, proc.stdout]
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                    .joined(separator: " | ")
                throw CLIError(
                    exitCode: 1,
                    description: "score-batch failed for '\(modelPath)': \(detail)"
                )
            }
            guard let data = proc.stdout.data(using: .utf8),
                let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                let rawProbs = root["probabilities"] as? [[NSNumber]]
            else {
                throw CLIError(
                    exitCode: 1,
                    description: "invalid JSON output from decisions-reference score-batch"
                )
            }
            return rawProbs.map { row in row.map(\.doubleValue) }
        }

        private static func writeOutputs(report: QuantBenchmarkReport, opts: Options) throws {
            let jsonText = QuantBenchmarkFormatter.formatJSON(report)
            let mdText = QuantBenchmarkFormatter.formatMarkdown(report)
            try writeTextAtomically(jsonText, toPath: opts.outJSONPath ?? "")
            try writeTextAtomically(mdText, toPath: opts.outMDPath ?? "")
        }

        private static func writeTextAtomically(_ text: String, toPath path: String) throws {
            let url = URL(fileURLWithPath: path)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try Data(text.utf8).write(to: url, options: .atomic)
        }

        private static func emitSummary(report: QuantBenchmarkReport, opts: Options) {
            let payload = CanonicalJSONValue.object([
                "all_gates_passed": .bool(report.allGatesPassed),
                "dataset_kind": .string(report.datasetKind.rawValue),
                "dataset_sha256": .string(report.datasetSHA256.rawValue),
                "out_json": .string(opts.outJSONPath ?? ""),
                "out_md": .string(opts.outMDPath ?? ""),
                "tokenizer_gates_passed": .bool(report.vocabTrimReport.tokenizerGatesPassed),
                "variants_evaluated": .int(Int64(report.quantizationVariants.count)),
            ])
            print(payload.canonicalString())
        }

        private static func parseOptions(_ args: [String]) throws -> Options {
            var opts = Options()
            var idx = 0
            while idx < args.count {
                let flag = args[idx]
                guard idx + 1 < args.count else {
                    throw CLIError(exitCode: 2, description: usage)
                }
                let value = args[idx + 1]
                try applyFlag(flag, value: value, to: &opts)
                idx += 2
            }
            guard opts.picoReferencePath != nil,
                opts.picotQ8Path != nil,
                !opts.quantVariants.isEmpty,
                opts.datasetPath != nil,
                opts.outJSONPath != nil,
                opts.outMDPath != nil
            else {
                throw CLIError(exitCode: 2, description: usage)
            }
            return opts
        }

        private static func applyFlag(
            _ flag: String,
            value: String,
            to opts: inout Options
        ) throws {
            if applyRequiredPathFlag(flag, value: value, to: &opts) { return }
            if applyOptionalPathFlag(flag, value: value, to: &opts) { return }
            if try applyConfigFlag(flag, value: value, to: &opts) { return }
            throw CLIError(exitCode: 2, description: "unknown flag '\(flag)'\n\(usage)")
        }

        private static func applyRequiredPathFlag(
            _ flag: String,
            value: String,
            to opts: inout Options
        ) -> Bool {
            switch flag {
            case "--pico-reference": opts.picoReferencePath = value
            case "--picot-q8": opts.picotQ8Path = value
            case "--dataset": opts.datasetPath = value
            case "--out-json": opts.outJSONPath = value
            case "--out-md": opts.outMDPath = value
            default: return false
            }
            return true
        }

        private static func applyOptionalPathFlag(
            _ flag: String,
            value: String,
            to opts: inout Options
        ) -> Bool {
            switch flag {
            case "--pico-dir": opts.picoDir = value
            case "--picot-dir": opts.picotDir = value
            case "--picot-tokenizer": opts.picotTokenizerPath = value
            case "--contract-dir": opts.contractDir = value
            case "--reference-bin": opts.referenceBin = value
            default: return false
            }
            return true
        }

        private static func applyConfigFlag(
            _ flag: String,
            value: String,
            to opts: inout Options
        ) throws -> Bool {
            switch flag {
            case "--quant-variants":
                opts.quantVariants = try parseQuantVariants(value)
            case "--dataset-kind":
                guard let kind = GoldenDatasetKind(rawValue: value) else {
                    throw CLIError(exitCode: 2, description: "invalid --dataset-kind '\(value)'")
                }
                opts.datasetKind = kind
            case "--n-threads":
                guard let num = Int(value), num > 0 else {
                    throw CLIError(exitCode: 2, description: "invalid --n-threads '\(value)'")
                }
                opts.nThreads = num
            default:
                return false
            }
            return true
        }

        private static func parseQuantVariants(_ raw: String) throws -> [QuantVariantSpec] {
            var specs: [QuantVariantSpec] = []
            var seen: Set<QuantizationKind> = []
            for entry in raw.split(separator: ",") {
                let parts = entry.split(separator: "=", maxSplits: 1)
                guard parts.count == 2 else {
                    throw CLIError(
                        exitCode: 2,
                        description: "invalid --quant-variants entry '\(entry)' "
                            + "(expected QUANT=PATH)"
                    )
                }
                let quantRaw = String(parts[0]).trimmingCharacters(in: .whitespaces)
                let path = String(parts[1]).trimmingCharacters(in: .whitespaces)
                guard let kind = QuantizationKind(rawValue: quantRaw), !path.isEmpty else {
                    throw CLIError(
                        exitCode: 2,
                        description: "unsupported quantization variant '\(quantRaw)' "
                            + "(expected Q5_K_M or Q4_K_M)"
                    )
                }
                guard seen.insert(kind).inserted else {
                    throw CLIError(
                        exitCode: 2,
                        description: "duplicate quantization variant '\(quantRaw)'"
                    )
                }
                specs.append(QuantVariantSpec(kind: kind, path: path))
            }
            return specs
        }
    }
#endif
