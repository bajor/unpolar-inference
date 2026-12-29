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
                let input = buildTypedInput(opts)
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
                requireRegisteredBase: opts.requireRegisteredBase,
                requireModel05: false
            )
            var enMaxDiff: String?
            var plMaxDiff: String?
            if !opts.skipModel05 {
                let outcome = try attachModel05AndValidate(
                    input: input,
                    trimOut: trimOut,
                    recordURL: recordURL,
                    record: &record,
                    opts: opts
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

        private static func attachModel05AndValidate(
            input: DerivationInput,
            trimOut: TrimScriptOutput,
            recordURL: URL,
            record: inout DerivationRecord,
            opts: Options
        ) throws -> DecisionsCheckDerivationRunner.ComparisonOutcome {
            let ggufURL = URL(fileURLWithPath: trimOut.outGGUF)
            let outcome: DecisionsCheckDerivationRunner.ComparisonOutcome
            do {
                outcome = try runDerivationModel05(
                    parentGGUF: input.sourceGGUFPath,
                    derivedGGUF: trimOut.outGGUF,
                    derivedDir: URL(fileURLWithPath: input.outputDirPath),
                    record: record,
                    opts: opts
                )
            } catch {
                try? FileManager.default.removeItem(at: ggufURL)
                try? FileManager.default.removeItem(at: recordURL)
                throw error
            }
            guard case .object(var entries) = record.canonicalJSON() else {
                throw DeriveFailure(exitCode: 1, description: "invalid canonical record JSON")
            }
            entries["model_05"] = outcome.report.canonicalJSON()
            try (CanonicalJSONValue.object(entries).canonicalString() + "\n")
                .write(to: recordURL, atomically: true, encoding: .utf8)
            record = try loadAndValidateRecord(
                at: recordURL,
                contractDir: opts.contractDir,
                requireRegisteredBase: opts.requireRegisteredBase,
                requireModel05: true
            )
            try annotateSweepTableWithModel05(
                sweepPath: trimOut.sweepTable,
                selectedRecord: record,
                report: outcome.report
            )
            return outcome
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

        private static func buildTypedInput(_ opts: Options) -> DerivationInput {
            DerivationInput(
                parentModelID: opts.parentModelID,
                sourceGGUFPath: opts.sourcePath ?? "",
                referenceDirPath: opts.referenceDir ?? "",
                outputDirPath: opts.outDir ?? "",
                targetTokens: opts.targetTokens,
                polishQuotaSweep: opts.quotaSweep
            )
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
            let proc = try DecisionsCheckRuntimeRunner.spawnProcess(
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
            requireRegisteredBase: Bool,
            requireModel05: Bool
        ) throws -> DerivationRecord {
            let record = try DerivationRecordCodec.decode(try Data(contentsOf: url))
            let register: BasalBaseRegister? =
                requireRegisteredBase
                ? (try ContractPackageLoader.load(explicitPath: contractDir).basalRegister)
                : nil
            let errors = DerivationRecordValidator.validate(
                record,
                basalRegister: register,
                requireModel05: requireModel05
            )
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
            opts: Options
        ) throws -> DecisionsCheckDerivationRunner.ComparisonOutcome {
            let refExec = try DecisionsCheckRuntimeRunner.resolveReferenceBinary(
                explicit: opts.referenceBin
            )
            let settings = try DecisionsCheckDerivationRunner.resolveComparisonSettings(
                contractDir: opts.contractDir
            )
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
                DecisionsCheckDerivationRunner.ComparisonRequest(
                    parentModelPath: parentGGUF,
                    derivedModelPath: derivedGGUF,
                    modelDir: modelDir,
                    renderer: renderer,
                    referenceBin: refExec,
                    settings: settings
                )
            )
        }

        private static func annotateSweepTableWithModel05(
            sweepPath: String,
            selectedRecord: DerivationRecord,
            report: DerivationModel05Report
        ) throws {
            let url = URL(fileURLWithPath: sweepPath)
            guard
                var root = try JSONSerialization.jsonObject(with: Data(contentsOf: url))
                    as? [String: Any],
                var rows = root["rows"] as? [[String: Any]]
            else { return }
            let m05Dict: [String: Any] = [
                "exact_pieces_max_abs_diff": report.exactPiecesMaxAbsDiff,
                "exact_pieces_passed": report.exactPiecesPassed,
                "corpus_divergence_max_abs_diff": report.corpusDivergenceMaxAbsDiff,
                "corpus_divergence_mean_abs_diff": report.corpusDivergenceMeanAbsDiff,
                "corpus_divergence_en_max_abs_diff": report.corpusDivergenceEnMaxAbsDiff,
                "corpus_divergence_pl_max_abs_diff": report.corpusDivergencePlMaxAbsDiff,
                "corpus_divergence_status": report.corpusDivergenceStatus.rawValue,
            ]
            for idx in rows.indices {
                let sameSelection =
                    StrictJSON.int(rows[idx]["kept_tokens"]) == selectedRecord.keptTokens
                    && StrictJSON.int(rows[idx]["kept_merges"]) == selectedRecord.keptMerges
                    && StrictJSON.int(rows[idx]["cutoff_merge_rank"])
                        == selectedRecord.cutoffMergeRank
                if (rows[idx]["selected"] as? Bool) == true || sameSelection {
                    rows[idx]["model_05"] = m05Dict
                }
            }
            root["rows"] = rows
            let updated = try JSONSerialization.data(
                withJSONObject: root, options: [.prettyPrinted, .sortedKeys]
            )
            try updated.write(to: url, options: .atomic)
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
    }
#endif
