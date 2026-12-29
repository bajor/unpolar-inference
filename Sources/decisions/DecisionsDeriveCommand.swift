import BasalRuntime
import DecisionContract
import DecisionsCheckSupport
import Foundation
import ModelAdmission
import RuntimeExperiments

/// Executes corpus-free `decisions derive` wrapping versioned `tools/trim_vocab.py` (`071`).
enum DecisionsDeriveCommand {
    private static let usage =
        "Usage: decisions derive --source <parent.gguf> --reference-dir <dir> --out-dir <dir> "
        + "[--out-gguf <path>] [--parent-model-id <id>] [--target-tokens <int>] "
        + "[--pl-quota-sweep <q1,q2,...>] [--script-path <trim_vocab.py>] "
        + "[--reference-bin <path>] [--contract-dir <dir>] [--input-json <path>] "
        + "[--n-ctx <int>] [--max-post-tokens <int>] [--max-empty-state-tokens <int>] "
        + "[--max-pl-inflation <float>] [--max-pl-byte-fallback <float>] "
        + "[--require-registered-base] [--skip-model05]"

    static func run(_ args: [String], writeError: (String) -> Void) -> Int32 {
        #if os(macOS)
            return runMacOS(args, writeError: writeError)
        #else
            writeError("decisions derive is supported on macOS hosts only")
            return 2
        #endif
    }
}

#if os(macOS)
    extension DecisionsDeriveCommand {
        private struct Options {
            var sourcePath: String?
            var referenceDir: String?
            var outDir: String?
            var outGGUF: String?
            var parentModelID = "basal-omni-pico-q8_0"
            var targetTokens = EnPlQuotaParameters.defaultTargetTokens
            var quotaSweep = EnPlQuotaParameters.defaultQuotaSweep
            var scriptPath: String?
            var referenceBin: String?
            var contractDir: String?
            var inputJSONPath: String?
            var nCtx: Int?
            var maxPostTokens: Int?
            var maxEmptyStateTokens: Int?
            var maxPLInflation: String?
            var maxPLByteFallback: String?
            var requireRegisteredBase = false
            var skipModel05 = false
        }

        private struct DeriveFailure: Error, CustomStringConvertible {
            let exitCode: Int32
            let description: String
        }

        private struct TrimScriptOutput {
            let outGGUF: String
            let sweepTable: String
        }

        private static func runMacOS(_ args: [String], writeError: (String) -> Void) -> Int32 {
            do {
                let opts = try parseOptions(args)
                if let inputJSON = opts.inputJSONPath {
                    try validateInputJSON(at: inputJSON)
                }
                let input = try buildTypedInput(opts)
                let scriptURL = try resolveTrimScript(explicit: opts.scriptPath)
                let repoRoot = scriptURL.deletingLastPathComponent().deletingLastPathComponent()
                let trimOut = try runTrimScript(
                    scriptURL: scriptURL,
                    repoRoot: repoRoot,
                    input: input,
                    opts: opts
                )
                try finalizeDerivedArtifact(input: input, trimOut: trimOut, opts: opts)
                return 0
            } catch let fail as DeriveFailure {
                writeError(fail.description)
                return fail.exitCode
            } catch {
                writeError("decisions derive: \(error)")
                return 1
            }
        }

        private static func finalizeDerivedArtifact(
            input: DerivationInput,
            trimOut: TrimScriptOutput,
            opts: Options
        ) throws {
            let recordURL = URL(fileURLWithPath: input.outputDirPath)
                .appendingPathComponent("pico-t-derivation-record.prequal.json")
            var record = try loadAndValidateRecord(
                at: recordURL,
                contractDir: opts.contractDir,
                requireRegisteredBase: opts.requireRegisteredBase
            )
            var enMaxDiff: String?
            var plMaxDiff: String?
            if !opts.skipModel05 {
                let outcome = try runDerivationModel05(
                    parentGGUF: input.sourceGGUFPath,
                    derivedGGUF: trimOut.outGGUF,
                    derivedDir: URL(fileURLWithPath: input.outputDirPath),
                    record: record,
                    referenceBin: opts.referenceBin
                )
                record = withModel05(record, report: outcome.report)
                try (record.canonicalJSON().canonicalString() + "\n")
                    .write(to: recordURL, atomically: true, encoding: .utf8)
                _ = try loadAndValidateRecord(
                    at: recordURL,
                    contractDir: opts.contractDir,
                    requireRegisteredBase: opts.requireRegisteredBase
                )
                enMaxDiff = outcome.enMaxAbsDiff
                plMaxDiff = outcome.plMaxAbsDiff
            }
            emitFinalSummary(
                record: record,
                recordURL: recordURL,
                sweepPath: trimOut.sweepTable,
                enMaxDiff: enMaxDiff,
                plMaxDiff: plMaxDiff
            )
        }

        private static func parseOptions(_ args: [String]) throws -> Options {
            var opts = Options()
            var idx = 0
            while idx < args.count {
                let flag = args[idx]
                try rejectForbiddenFlag(flag)
                if flag == "--skip-model05" {
                    opts.skipModel05 = true
                    idx += 1
                    continue
                }
                if flag == "--require-registered-base" {
                    opts.requireRegisteredBase = true
                    idx += 1
                    continue
                }
                guard idx + 1 < args.count else {
                    throw DeriveFailure(exitCode: 2, description: usage)
                }
                try applyValueFlag(flag, value: args[idx + 1], to: &opts)
                idx += 2
            }
            guard opts.sourcePath != nil, opts.referenceDir != nil, opts.outDir != nil else {
                throw DeriveFailure(exitCode: 2, description: usage)
            }
            return opts
        }

        private static func rejectForbiddenFlag(_ flag: String) throws {
            let cleaned = flag.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
                .replacingOccurrences(of: "-", with: "_")
                .lowercased()
            if DerivationRecordValidator.forbiddenTrainingKeys.contains(cleaned) {
                throw DeriveFailure(
                    exitCode: 2,
                    description: "MODEL-04 (A2): forbidden training/dataset flag '\(flag)'"
                )
            }
        }

        private static func applyValueFlag(
            _ flag: String,
            value: String,
            to opts: inout Options
        ) throws {
            if applyPathFlag(flag, value: value, to: &opts) { return }
            if try applyLimitFlag(flag, value: value, to: &opts) { return }
            throw DeriveFailure(exitCode: 2, description: "unknown flag '\(flag)'\n\(usage)")
        }

        private static func applyPathFlag(
            _ flag: String,
            value: String,
            to opts: inout Options
        ) -> Bool {
            switch flag {
            case "--source": opts.sourcePath = value
            case "--reference-dir": opts.referenceDir = value
            case "--out-dir": opts.outDir = value
            case "--out-gguf": opts.outGGUF = value
            case "--parent-model-id": opts.parentModelID = value
            case "--script-path": opts.scriptPath = value
            case "--reference-bin": opts.referenceBin = value
            case "--contract-dir": opts.contractDir = value
            case "--input-json": opts.inputJSONPath = value
            default: return false
            }
            return true
        }

        private static func applyLimitFlag(
            _ flag: String,
            value: String,
            to opts: inout Options
        ) throws -> Bool {
            switch flag {
            case "--target-tokens":
                guard let num = Int(value), num > 0 else {
                    throw DeriveFailure(exitCode: 2, description: "invalid --target-tokens")
                }
                opts.targetTokens = num
            case "--pl-quota-sweep":
                let parsed = value.split(separator: ",")
                    .compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
                guard !parsed.isEmpty else {
                    throw DeriveFailure(exitCode: 2, description: "invalid --pl-quota-sweep")
                }
                opts.quotaSweep = parsed
            case "--n-ctx": opts.nCtx = Int(value)
            case "--max-post-tokens": opts.maxPostTokens = Int(value)
            case "--max-empty-state-tokens": opts.maxEmptyStateTokens = Int(value)
            case "--max-pl-inflation": opts.maxPLInflation = value
            case "--max-pl-byte-fallback": opts.maxPLByteFallback = value
            default: return false
            }
            return true
        }

        private static func validateInputJSON(at path: String) throws {
            let data = try Data(contentsOf: URL(fileURLWithPath: path))
            let rawObj = try JSONSerialization.jsonObject(with: data)
            do {
                try DerivationRecordCodec.checkForbiddenRecursive(rawObj)
            } catch {
                throw DeriveFailure(exitCode: 2, description: "\(error)")
            }
        }

        private static func buildTypedInput(_ opts: Options) throws -> DerivationInput {
            let sourcePath = opts.sourcePath ?? ""
            let sourceSHA = try sha256OfFile(atPath: sourcePath)
            return DerivationInput(
                parentModelID: opts.parentModelID,
                parentBaseSHA256: sourceSHA,
                sourceGGUFPath: sourcePath,
                referenceDirPath: opts.referenceDir ?? "",
                outputDirPath: opts.outDir ?? "",
                targetTokens: opts.targetTokens,
                polishQuotaSweep: opts.quotaSweep
            )
        }

        private static func sha256OfFile(atPath path: String) throws -> SHA256Digest {
            let output = try DecisionsCheckDerivationRunner.runProcess(
                executable: "/usr/bin/shasum",
                arguments: ["-a", "256", path]
            )
            guard output.status == 0 else {
                throw DeriveFailure(
                    exitCode: 1, description: "failed hashing '\(path)': \(output.stderr)")
            }
            guard let digest = SHA256Digest(rawValue: String(output.stdout.prefix(64))) else {
                throw DeriveFailure(exitCode: 1, description: "invalid shasum output for '\(path)'")
            }
            return digest
        }

        private static func resolveTrimScript(explicit: String?) throws -> URL {
            if let explicit {
                let url = URL(fileURLWithPath: explicit).standardizedFileURL
                guard FileManager.default.fileExists(atPath: url.path) else {
                    throw DeriveFailure(exitCode: 2, description: "missing script '\(explicit)'")
                }
                return url
            }
            let searchRoots = [
                URL(fileURLWithPath: FileManager.default.currentDirectoryPath),
                URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
                    .deletingLastPathComponent(),
            ]
            for start in searchRoots {
                var cur = start
                while true {
                    let candidate = cur.appendingPathComponent("tools/trim_vocab.py")
                    if FileManager.default.fileExists(atPath: candidate.path) { return candidate }
                    let parent = cur.deletingLastPathComponent()
                    if parent.path == cur.path { break }
                    cur = parent
                }
            }
            throw DeriveFailure(exitCode: 2, description: "could not locate tools/trim_vocab.py")
        }

        private static func runTrimScript(
            scriptURL: URL,
            repoRoot: URL,
            input: DerivationInput,
            opts: Options
        ) throws -> TrimScriptOutput {
            let selfBin = URL(fileURLWithPath: CommandLine.arguments[0])
                .resolvingSymlinksInPath()
                .standardizedFileURL.path
            var pyArgs = [
                scriptURL.path,
                "--source", input.sourceGGUFPath,
                "--reference-dir", input.referenceDirPath,
                "--out-dir", input.outputDirPath,
                "--parent-model-id", input.parentModelID,
                "--target-tokens", String(input.targetTokens),
                "--pl-quota-sweep", input.polishQuotaSweep.map(String.init).joined(separator: ","),
                "--decisions-bin", selfBin,
                "--repo-root", repoRoot.path,
            ]
            appendOptionalScriptArgs(opts, to: &pyArgs)
            let proc = try DecisionsCheckDerivationRunner.runProcess(
                executable: "/usr/bin/env",
                arguments: ["python3"] + pyArgs
            )
            guard proc.status == 0 else {
                let msg = proc.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                throw DeriveFailure(
                    exitCode: proc.status,
                    description: msg.isEmpty ? "trim_vocab.py failed with \(proc.status)" : msg
                )
            }
            guard let data = proc.stdout.data(using: .utf8),
                let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                let outGGUF = root["out_gguf"] as? String,
                let sweepTable = root["sweep_table"] as? String
            else {
                throw DeriveFailure(
                    exitCode: 1, description: "invalid JSON output from trim_vocab.py")
            }
            return TrimScriptOutput(outGGUF: outGGUF, sweepTable: sweepTable)
        }

        private static func appendOptionalScriptArgs(_ opts: Options, to args: inout [String]) {
            if let outGGUF = opts.outGGUF { args.append(contentsOf: ["--out-gguf", outGGUF]) }
            if let nCtx = opts.nCtx { args.append(contentsOf: ["--n-ctx", String(nCtx)]) }
            if let maxPost = opts.maxPostTokens {
                args.append(contentsOf: ["--max-post-tokens", String(maxPost)])
            }
            if let maxEmpty = opts.maxEmptyStateTokens {
                args.append(contentsOf: ["--max-empty-state-tokens", String(maxEmpty)])
            }
            if let maxInfl = opts.maxPLInflation {
                args.append(contentsOf: ["--max-pl-inflation", maxInfl])
            }
            if let maxFB = opts.maxPLByteFallback {
                args.append(contentsOf: ["--max-pl-byte-fallback", maxFB])
            }
            if let inputJSON = opts.inputJSONPath {
                args.append(contentsOf: ["--input-json", inputJSON])
            }
        }

        private static func loadAndValidateRecord(
            at url: URL,
            contractDir: String?,
            requireRegisteredBase: Bool
        ) throws -> DerivationRecord {
            let record = try DerivationRecordCodec.decode(try Data(contentsOf: url))
            let register: BasalBaseRegister? =
                requireRegisteredBase
                ? (try ContractPackageLoader.load(explicitPath: contractDir).basalRegister)
                : nil
            let errors = DerivationRecordValidator.validate(record, basalRegister: register)
            if !errors.isEmpty {
                throw DeriveFailure(
                    exitCode: 1, description: errors.map(\.description).joined(separator: "\n"))
            }
            return record
        }

        private static func runDerivationModel05(
            parentGGUF: String,
            derivedGGUF: String,
            derivedDir: URL,
            record: DerivationRecord,
            referenceBin: String?
        ) throws -> DecisionsCheckDerivationRunner.ComparisonOutcome {
            let refExec = try resolveReferenceBinary(explicit: referenceBin)
            let binding = TokenizerDigestBinding(
                path: "tokenizer.json",
                bytes: record.tokenizerBytes,
                sha256: record.tokenizerSHA256
            )
            let modelDir = try BasalModelDirectory.load(
                directoryPath: derivedDir.path,
                explicitGGUFPath: derivedGGUF,
                tokenizerBindingPolicy: .bound(binding),
                calibrationMode: .directoryDefault
            )
            let renderer = Format2PromptRenderer(
                chatTemplate: modelDir.chatTemplate,
                neutralizer: Format2Neutralizer(specialTokenNames: modelDir.specialTokenNames)
            )
            return try DecisionsCheckDerivationRunner.compareParentAndDerived(
                parentModelPath: parentGGUF,
                derivedModelPath: derivedGGUF,
                modelDir: modelDir,
                renderer: renderer,
                referenceBin: refExec
            )
        }

        private static func withModel05(
            _ record: DerivationRecord,
            report: DerivationModel05Report
        ) -> DerivationRecord {
            DerivationRecord(
                schema: record.schema,
                kind: record.kind,
                stage: record.stage,
                derivation: record.derivation,
                parentModelID: record.parentModelID,
                parentBaseSHA256: record.parentBaseSHA256,
                parentTupleSHA256: record.parentTupleSHA256,
                parentArchitecture: record.parentArchitecture,
                derivedArchitecture: record.derivedArchitecture,
                parentStockDigests: record.parentStockDigests,
                recipe: record.recipe,
                recipeSHA256: record.recipeSHA256,
                cutoffMergeRank: record.cutoffMergeRank,
                sourceTokens: record.sourceTokens,
                keptTokens: record.keptTokens,
                sourceMerges: record.sourceMerges,
                keptMerges: record.keptMerges,
                byteTokensKept: record.byteTokensKept,
                controlTokensKept: record.controlTokensKept,
                optionCodesKept: record.optionCodesKept,
                polishDiacriticTokensKept: record.polishDiacriticTokensKept,
                asciiTokensKept: record.asciiTokensKept,
                tokenEmbdBytesBefore: record.tokenEmbdBytesBefore,
                tokenEmbdBytesAfter: record.tokenEmbdBytesAfter,
                artifactBytes: record.artifactBytes,
                artifactSHA256: record.artifactSHA256,
                tokenizerBytes: record.tokenizerBytes,
                tokenizerSHA256: record.tokenizerSHA256,
                calibrationBytes: record.calibrationBytes,
                calibrationSHA256: record.calibrationSHA256,
                model05: report
            )
        }

        private static func emitFinalSummary(
            record: DerivationRecord,
            recordURL: URL,
            sweepPath: String,
            enMaxDiff: String?,
            plMaxDiff: String?
        ) {
            var dict: [String: CanonicalJSONValue] = [
                "artifact_bytes": .uint(record.artifactBytes),
                "artifact_sha256": .string(record.artifactSHA256.rawValue),
                "derivation_record_path": .string(recordURL.path),
                "derivation_record_sha256": .string(record.recordSHA256().rawValue),
                "kept_merges": .int(Int64(record.keptMerges)),
                "kept_tokens": .int(Int64(record.keptTokens)),
                "polish_diacritic_quota": .int(
                    Int64(record.recipe.enPlQuotaParams.polishDiacriticQuota)),
                "recipe_sha256": .string(record.recipeSHA256.rawValue),
                "status": .string("derived"),
                "sweep_table_path": .string(sweepPath),
                "tokenizer_sha256": .string(record.tokenizerSHA256.rawValue),
            ]
            if let model05 = record.model05 { dict["model_05"] = model05.canonicalJSON() }
            if let enMaxDiff { dict["corpus_divergence_en_max_abs_diff"] = .string(enMaxDiff) }
            if let plMaxDiff { dict["corpus_divergence_pl_max_abs_diff"] = .string(plMaxDiff) }
            print(CanonicalJSONValue.object(dict).canonicalString())
        }

        private static func resolveReferenceBinary(explicit: String?) throws -> String {
            if let explicit {
                guard FileManager.default.isExecutableFile(atPath: explicit) else {
                    throw DeriveFailure(
                        exitCode: 2,
                        description: "PERF-08: --reference-bin '\(explicit)' is not executable"
                    )
                }
                return explicit
            }
            let selfURL = URL(fileURLWithPath: CommandLine.arguments[0])
                .resolvingSymlinksInPath()
                .standardizedFileURL
            let sibling = selfURL.deletingLastPathComponent()
                .appendingPathComponent("decisions-reference")
            guard FileManager.default.isExecutableFile(atPath: sibling.path) else {
                throw DeriveFailure(
                    exitCode: 2,
                    description: "PERF-08: missing sibling Metal-free 'decisions-reference'"
                )
            }
            return sibling.path
        }
    }
#endif
