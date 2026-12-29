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
        + "[--require-registered-base]"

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
        }

        private struct DeriveFailure: Error, CustomStringConvertible {
            let exitCode: Int32
            let description: String
        }

        private enum TrimScriptResult {
            case selected(outGGUF: String, sweepTable: String)
            case stopped(sweepTable: String, message: String)
        }

        private struct SweepModel05Context {
            let scriptURL: URL
            let repoRoot: URL
            let input: DerivationInput
            let opts: Options
            let sweepPath: String
        }

        private static let stopExitCode: Int32 = 3
        private static let derivedCleanupNames: [String] = [
            "pico-t-Q8_0.gguf",
            "pico-t-tokenizer.json",
            "tokenizer.json",
            "pico-t-derivation-record.prequal.json",
            "CALIBRATION.gguf.json",
            "CALIBRATION.json",
            "basal.json",
            "chat_template.jinja",
            "config.json",
            "tokenizer_config.json",
        ]

        private static func runMacOS(_ args: [String], writeError: (String) -> Void) -> Int32 {
            do {
                let opts = try parseOptions(args)
                if let inputJSON = opts.inputJSONPath {
                    try validateInputJSON(at: inputJSON)
                }
                let input = buildTypedInput(opts)
                let scriptURL = try resolveTrimScript(explicit: opts.scriptPath)
                let repoRoot = scriptURL.deletingLastPathComponent().deletingLastPathComponent()
                let trimResult = try runTrimScript(
                    scriptURL: scriptURL,
                    repoRoot: repoRoot,
                    input: input,
                    opts: opts,
                    forceQuota: nil
                )
                try finalizeDerivedArtifact(
                    scriptURL: scriptURL,
                    repoRoot: repoRoot,
                    input: input,
                    trimResult: trimResult,
                    opts: opts
                )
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
            scriptURL: URL,
            repoRoot: URL,
            input: DerivationInput,
            trimResult: TrimScriptResult,
            opts: Options
        ) throws {
            switch trimResult {
            case .stopped(let sweepPath, let stopMessage):
                defer {
                    cleanDerivedOutputs(
                        outDirPath: input.outputDirPath, explicitGGUF: opts.outGGUF
                    )
                }
                let ctx = SweepModel05Context(
                    scriptURL: scriptURL, repoRoot: repoRoot,
                    input: input, opts: opts, sweepPath: sweepPath
                )
                do {
                    _ = try measureSweepModel05(ctx, selectedGGUF: nil, selectedRecord: nil)
                } catch {
                    throw DeriveFailure(
                        exitCode: stopExitCode,
                        description: "\(stopMessage) (MODEL-05 sweep note: \(error))"
                    )
                }
                throw DeriveFailure(exitCode: stopExitCode, description: stopMessage)

            case .selected(let outGGUF, let sweepPath):
                try finalizeSelectedQuota(
                    ctx: SweepModel05Context(
                        scriptURL: scriptURL, repoRoot: repoRoot,
                        input: input, opts: opts, sweepPath: sweepPath
                    ),
                    initialGGUF: outGGUF
                )
            }
        }

        private static func finalizeSelectedQuota(
            ctx: SweepModel05Context,
            initialGGUF: String
        ) throws {
            let recordURL = URL(fileURLWithPath: ctx.input.outputDirPath)
                .appendingPathComponent("pico-t-derivation-record.prequal.json")
            var record = try loadAndValidateRecord(
                at: recordURL,
                contractDir: ctx.opts.contractDir,
                requireRegisteredBase: ctx.opts.requireRegisteredBase,
                requireModel05: false
            )
            let outcomesByTok = try measureSweepModel05(
                ctx, selectedGGUF: initialGGUF, selectedRecord: record
            )
            let selectedTok = record.tokenizerSHA256.rawValue
            if let outcome = outcomesByTok[selectedTok], outcome.report.exactPiecesPassed {
                try attachValidatedModel05(
                    record: &record, recordURL: recordURL, outcome: outcome, opts: ctx.opts
                )
                emitFinalSummary(
                    record: record, recordURL: recordURL, sweepPath: ctx.sweepPath,
                    enMaxDiff: outcome.enMaxAbsDiff, plMaxDiff: outcome.plMaxAbsDiff
                )
                return
            }
            if let alt = try pickAlternativePassingQuota(
                sweepPath: ctx.sweepPath, outcomesByTok: outcomesByTok
            ) {
                try reemitAndFinalizeAlternative(
                    ctx: ctx, alt: alt, recordURL: recordURL
                )
                return
            }
            try markSweepStopped(sweepPath: ctx.sweepPath)
            cleanDerivedOutputs(
                outDirPath: ctx.input.outputDirPath, explicitGGUF: ctx.opts.outGGUF
            )
            let measured = outcomesByTok[selectedTok]?.report.exactPiecesMaxAbsDiff ?? "unknown"
            throw DeriveFailure(
                exitCode: stopExitCode,
                description:
                    "STOP (MODEL-05 B3): no passing quota satisfied exact-pieces tolerance "
                    + "<= 0.01 (selected diff=\(measured)). Full sweep table: \(ctx.sweepPath)"
            )
        }

        private static func reemitAndFinalizeAlternative(
            ctx: SweepModel05Context,
            alt: AlternativeQuota,
            recordURL: URL
        ) throws {
            _ = try runTrimScript(
                scriptURL: ctx.scriptURL, repoRoot: ctx.repoRoot,
                input: ctx.input, opts: ctx.opts, forceQuota: alt.quota
            )
            var record = try loadAndValidateRecord(
                at: recordURL,
                contractDir: ctx.opts.contractDir,
                requireRegisteredBase: ctx.opts.requireRegisteredBase,
                requireModel05: false
            )
            guard record.tokenizerSHA256.rawValue == alt.tokSHA else {
                throw DeriveFailure(
                    exitCode: 1,
                    description: "MODEL-04: re-emitted quota \(alt.quota) tokenizer digest "
                        + "mismatches measured MODEL-05 candidate"
                )
            }
            try attachValidatedModel05(
                record: &record, recordURL: recordURL, outcome: alt.outcome, opts: ctx.opts
            )
            try updateSweepSelection(sweepPath: ctx.sweepPath, selectedQuota: alt.quota)
            emitFinalSummary(
                record: record, recordURL: recordURL, sweepPath: ctx.sweepPath,
                enMaxDiff: alt.outcome.enMaxAbsDiff, plMaxDiff: alt.outcome.plMaxAbsDiff
            )
        }

        private static func attachValidatedModel05(
            record: inout DerivationRecord,
            recordURL: URL,
            outcome: DecisionsCheckDerivationRunner.ComparisonOutcome,
            opts: Options
        ) throws {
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
        }

        private static func cleanDerivedOutputs(outDirPath: String, explicitGGUF: String?) {
            let outDir = URL(fileURLWithPath: outDirPath)
            for name in derivedCleanupNames {
                try? FileManager.default.removeItem(at: outDir.appendingPathComponent(name))
            }
            if let explicitGGUF {
                try? FileManager.default.removeItem(at: URL(fileURLWithPath: explicitGGUF))
            }
        }

        private static func parseOptions(_ args: [String]) throws -> Options {
            var opts = Options()
            var idx = 0
            while idx < args.count {
                let flag = args[idx]
                try rejectForbiddenFlag(flag)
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
            opts: Options,
            forceQuota: Int?
        ) throws -> TrimScriptResult {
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
            if let forceQuota {
                pyArgs.append(contentsOf: ["--force-quota", String(forceQuota)])
            }
            appendOptionalScriptArgs(opts, to: &pyArgs)
            let proc = try DecisionsCheckRuntimeRunner.spawnProcess(
                executable: "/usr/bin/env",
                arguments: ["python3"] + pyArgs
            )
            let sweepPath = URL(fileURLWithPath: input.outputDirPath)
                .appendingPathComponent("pico-t-sweep-table.json").path
            let hasSweepFile = FileManager.default.fileExists(atPath: sweepPath)
            if proc.status == stopExitCode && forceQuota == nil && hasSweepFile {
                let msg = proc.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                return .stopped(
                    sweepTable: sweepPath,
                    message: msg.isEmpty ? "STOP: no quota passed 33.7 gates" : msg
                )
            }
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
            return .selected(outGGUF: outGGUF, sweepTable: sweepTable)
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
                ),
                throwOnExactPiecesFailure: false
            )
        }

        private struct AlternativeQuota {
            let quota: Int
            let tokSHA: String
            let outcome: DecisionsCheckDerivationRunner.ComparisonOutcome
        }

        private static func measureSweepModel05(
            _ ctx: SweepModel05Context,
            selectedGGUF: String?,
            selectedRecord: DerivationRecord?
        ) throws -> [String: DecisionsCheckDerivationRunner.ComparisonOutcome] {
            let url = URL(fileURLWithPath: ctx.sweepPath)
            guard
                var root = try JSONSerialization.jsonObject(with: Data(contentsOf: url))
                    as? [String: Any],
                var rows = root["rows"] as? [[String: Any]]
            else { return [:] }

            var outcomesByTok: [String: DecisionsCheckDerivationRunner.ComparisonOutcome] = [:]
            for idx in rows.indices {
                guard (rows[idx]["fits_target"] as? Bool) == true,
                    let tokSHA = rows[idx]["tokenizer_sha256"] as? String,
                    let quota = StrictJSON.int(rows[idx]["polish_quota"])
                else { continue }
                if outcomesByTok[tokSHA] == nil {
                    outcomesByTok[tokSHA] = try measureCandidateModel05(
                        ctx: ctx, quota: quota, tokSHA: tokSHA,
                        selectedGGUF: selectedGGUF, selectedRecord: selectedRecord
                    )
                }
                if let outcome = outcomesByTok[tokSHA] {
                    rows[idx]["model_05"] = formatSweepModel05(outcome.report)
                }
            }
            root["rows"] = rows
            try writeSweepTable(root, to: url)
            return outcomesByTok
        }

        private static func measureCandidateModel05(
            ctx: SweepModel05Context,
            quota: Int,
            tokSHA: String,
            selectedGGUF: String?,
            selectedRecord: DerivationRecord?
        ) throws -> DecisionsCheckDerivationRunner.ComparisonOutcome {
            if let selectedGGUF, let selectedRecord {
                if selectedRecord.tokenizerSHA256.rawValue == tokSHA {
                    return try runDerivationModel05(
                        parentGGUF: ctx.input.sourceGGUFPath,
                        derivedGGUF: selectedGGUF,
                        derivedDir: URL(fileURLWithPath: ctx.input.outputDirPath),
                        record: selectedRecord,
                        opts: ctx.opts
                    )
                }
            }
            let scratchDir = FileManager.default.temporaryDirectory
                .appendingPathComponent(
                    "decisions-derive-sweep-\(UUID().uuidString)", isDirectory: true
                )
            try FileManager.default.createDirectory(
                at: scratchDir, withIntermediateDirectories: true
            )
            defer { try? FileManager.default.removeItem(at: scratchDir) }
            var scratchOpts = ctx.opts
            scratchOpts.outDir = scratchDir.path
            scratchOpts.outGGUF = nil
            let scratchInput = buildTypedInput(scratchOpts)
            guard
                case .selected(let candGGUF, _) = try runTrimScript(
                    scriptURL: ctx.scriptURL, repoRoot: ctx.repoRoot,
                    input: scratchInput, opts: scratchOpts, forceQuota: quota
                )
            else {
                throw DeriveFailure(
                    exitCode: 1, description: "failed to emit candidate for quota \(quota)")
            }
            let candRecord = try loadAndValidateRecord(
                at: scratchDir.appendingPathComponent("pico-t-derivation-record.prequal.json"),
                contractDir: ctx.opts.contractDir,
                requireRegisteredBase: false,
                requireModel05: false
            )
            return try runDerivationModel05(
                parentGGUF: ctx.input.sourceGGUFPath,
                derivedGGUF: candGGUF,
                derivedDir: scratchDir,
                record: candRecord,
                opts: scratchOpts
            )
        }

        private static func formatSweepModel05(_ report: DerivationModel05Report) -> [String: Any] {
            [
                "exact_pieces_max_abs_diff": report.exactPiecesMaxAbsDiff,
                "exact_pieces_passed": report.exactPiecesPassed,
                "corpus_divergence_max_abs_diff": report.corpusDivergenceMaxAbsDiff,
                "corpus_divergence_mean_abs_diff": report.corpusDivergenceMeanAbsDiff,
                "corpus_divergence_en_max_abs_diff": report.corpusDivergenceEnMaxAbsDiff,
                "corpus_divergence_pl_max_abs_diff": report.corpusDivergencePlMaxAbsDiff,
                "corpus_divergence_status": report.corpusDivergenceStatus.rawValue,
            ]
        }

        private static func pickAlternativePassingQuota(
            sweepPath: String,
            outcomesByTok: [String: DecisionsCheckDerivationRunner.ComparisonOutcome]
        ) throws -> AlternativeQuota? {
            let url = URL(fileURLWithPath: sweepPath)
            guard
                let root = try JSONSerialization.jsonObject(with: Data(contentsOf: url))
                    as? [String: Any],
                let rows = root["rows"] as? [[String: Any]]
            else { return nil }
            for row in rows {
                guard (row["passed"] as? Bool) == true,
                    let quota = StrictJSON.int(row["polish_quota"]),
                    let tokSHA = row["tokenizer_sha256"] as? String,
                    let outcome = outcomesByTok[tokSHA],
                    outcome.report.exactPiecesPassed
                else { continue }
                return AlternativeQuota(quota: quota, tokSHA: tokSHA, outcome: outcome)
            }
            return nil
        }

        private static func updateSweepSelection(sweepPath: String, selectedQuota: Int) throws {
            let url = URL(fileURLWithPath: sweepPath)
            guard
                var root = try JSONSerialization.jsonObject(with: Data(contentsOf: url))
                    as? [String: Any],
                var rows = root["rows"] as? [[String: Any]]
            else { return }
            for idx in rows.indices {
                rows[idx]["selected"] = StrictJSON.int(rows[idx]["polish_quota"]) == selectedQuota
            }
            root["rows"] = rows
            root["selected_polish_quota"] = selectedQuota
            try writeSweepTable(root, to: url)
        }

        private static func markSweepStopped(sweepPath: String) throws {
            let url = URL(fileURLWithPath: sweepPath)
            guard
                var root = try JSONSerialization.jsonObject(with: Data(contentsOf: url))
                    as? [String: Any],
                var rows = root["rows"] as? [[String: Any]]
            else { return }
            for idx in rows.indices { rows[idx]["selected"] = false }
            root["rows"] = rows
            root["selected_polish_quota"] = NSNull()
            try writeSweepTable(root, to: url)
        }

        private static func writeSweepTable(_ root: [String: Any], to url: URL) throws {
            let data = try JSONSerialization.data(
                withJSONObject: root, options: [.prettyPrinted, .sortedKeys]
            )
            try data.write(to: url, options: .atomic)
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
