import BasalRuntime
import DecisionContract
import DecisionsCheckSupport
import Foundation
import ModelAdmission
import ModelPreparation

@main
struct DecisionsCLI {
    private static let checkUsage =
        "Usage: decisions check --manifest <release.json> [--profile <ios-decision|macos-decision>] "
        + "[--contract-dir <dir>] [--report <path>] [--reference-bin <path>] [--manifest-only] "
        + "[--derivation-record <path>] [--parent-model <path>] | "
        + "--derivation-record <path> [--contract-dir <dir>] [--require-registered-base] | "
        + "--profiles-yaml <path> | "
        + "--profile <ios-decision|macos-decision> --peak-bytes <bytes> "
        + "[--cache-bytes <bytes>] [--format json|markdown]"

    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        guard let subcommand = args.first else {
            let modules = [
                DecisionContractModule.moduleName,
                ModelAdmissionModule.moduleName,
                BasalRuntimeModule.moduleName,
                ModelPreparationModule.moduleName,
            ]
            print("decisions (DecisionKit): \(modules.joined(separator: ", "))")
            return
        }
        switch subcommand {
        case "check":
            exit(runCheck(Array(args.dropFirst())))
        case "derive":
            exit(DecisionsDeriveCommand.run(Array(args.dropFirst()), writeError: writeError))
        case "benchmark-quant":
            exit(
                DecisionsBenchmarkQuantCommand.run(
                    Array(args.dropFirst()),
                    writeError: writeError
                )
            )
        case "backends", "runtime-info":
            exit(runBackends())
        case "serve":
            #if os(macOS)
                exit(DecisionsServeCommand.run(Array(args.dropFirst()), writeError: writeError))
            #else
                writeError("decisions serve is a macOS host-only command")
                exit(2)
            #endif
        case "tokenize-swift":
            exit(DecisionsTokenizeSwiftCommand.run(Array(args.dropFirst()), writeError: writeError))
        case "release-info":
            exit(DecisionsReleaseInfoCommand.run(Array(args.dropFirst()), writeError: writeError))
        default:
            writeError(
                "Unsupported subcommand '\(subcommand)'. "
                    + "Expected: check, derive, benchmark-quant, backends, serve, tokenize-swift, release-info"
            )
            exit(2)
        }
    }

    private static func runBackends() -> Int32 {
        do {
            let report = try BasalRuntimeModule.inspectStartupBackends()
            let payload = CanonicalJSONValue.object([
                "backends": .array(
                    report.registeredBackends.map {
                        .object([
                            "description": .string($0.description),
                            "device_type": .string($0.deviceType.rawValue),
                            "name": .string($0.name),
                        ])
                    }
                ),
                "profile": .string(report.profile.rawValue),
                "runtime": .string("llama.cpp"),
                "slice": .string(report.slice.rawValue),
            ])
            print(payload.canonicalString())
            return 0
        } catch {
            writeError("\(error)")
            return 1
        }
    }

    private static func runCheck(_ args: [String]) -> Int32 {
        if args.first == "--profiles-yaml" {
            guard args.count == 2 else {
                writeError(checkUsage)
                return 2
            }
            return checkProfilesYAML(at: args[1])
        }
        if args.contains("--manifest") {
            let outcome: ManifestCheckOutcome
            switch ManifestReleaseChecker.evaluateStatic(arguments: args, usage: checkUsage) {
            case .earlyOutcome(let early):
                outcome = early
            case .admitted(let context):
                outcome = DecisionsCheckRuntimeRunner.run(context: context)
            }
            if let stdout = outcome.stdout {
                print(stdout)
            }
            if let stderr = outcome.stderr {
                writeError(stderr)
            }
            return outcome.exitCode
        }
        if args.contains("--derivation-record") {
            return checkStandaloneDerivationRecord(args)
        }
        let result = MemoryReportCommand.execute(arguments: args, usage: checkUsage)
        if let stdout = result.stdout {
            print(stdout)
        }
        if let stderr = result.stderr {
            writeError(stderr)
        }
        return result.exitCode
    }

    private static func checkProfilesYAML(at path: String) -> Int32 {
        let yaml: String
        do {
            yaml = try String(contentsOfFile: path, encoding: .utf8)
        } catch {
            writeError("Failed to read '\(path)': \(error.localizedDescription)")
            return 2
        }
        let violations = MemoryContractValidator.validateProfilesYAML(yaml)
        guard violations.isEmpty else {
            for violation in violations {
                writeError("MEMORY-CONTRACT: \(violation)")
            }
            return 1
        }
        print("decisions check: PASS (memory_unit: \(ProfileMemoryBudget.binaryMemoryUnit))")
        return 0
    }

    private static func checkStandaloneDerivationRecord(_ args: [String]) -> Int32 {
        guard let parsed = parseStandaloneDerivationArgs(args) else {
            writeError(checkUsage)
            return 2
        }
        do {
            let data = try Data(contentsOf: URL(fileURLWithPath: parsed.recordPath))
            let record = try DerivationRecordCodec.decode(data)
            let register =
                parsed.requireRegisteredBase
                ? (try ContractPackageLoader.load(explicitPath: parsed.contractDir).basalRegister)
                : nil
            let errors = DerivationRecordValidator.validate(record, basalRegister: register)
            guard errors.isEmpty else {
                for err in errors { writeError("REFUSED: \(err)") }
                return 1
            }
            print(standaloneRecordReport(record).canonicalString())
            return 0
        } catch {
            writeError("REFUSED: \(error)")
            return 1
        }
    }

    private struct StandaloneDerivationArgs {
        let recordPath: String
        let contractDir: String?
        let requireRegisteredBase: Bool
    }

    private static func parseStandaloneDerivationArgs(
        _ args: [String]
    ) -> StandaloneDerivationArgs? {
        var recordPath: String?
        var contractDir: String?
        var requireRegisteredBase = false
        var idx = 0
        while idx < args.count {
            if args[idx] == "--require-registered-base" {
                requireRegisteredBase = true
                idx += 1
                continue
            }
            guard idx + 1 < args.count else { return nil }
            if args[idx] == "--derivation-record" {
                recordPath = args[idx + 1]
            } else if args[idx] == "--contract-dir" {
                contractDir = args[idx + 1]
            } else {
                return nil
            }
            idx += 2
        }
        guard let recordPath else { return nil }
        return StandaloneDerivationArgs(
            recordPath: recordPath,
            contractDir: contractDir,
            requireRegisteredBase: requireRegisteredBase
        )
    }

    private static func standaloneRecordReport(_ record: DerivationRecord) -> CanonicalJSONValue {
        var payload: [String: CanonicalJSONValue] = [
            "artifact_sha256": .string(record.artifactSHA256.rawValue),
            "derivation_record_sha256": .string(record.recordSHA256().rawValue),
            "kept_tokens": .int(Int64(record.keptTokens)),
            "parent_base_sha256": .string(record.parentBaseSHA256.rawValue),
            "recipe_sha256": .string(record.recipeSHA256.rawValue),
            "status": .string("valid"),
        ]
        if let model05 = record.model05 {
            payload["model_05"] = model05.canonicalJSON()
        }
        return .object(payload)
    }

    private static func writeError(_ message: String) {
        FileHandle.standardError.write(Data((message + "\n").utf8))
    }
}
