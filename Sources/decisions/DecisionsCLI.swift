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
        + "[--contract-dir <dir>] [--report <path>] [--reference-bin <path>] [--manifest-only] | "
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
        default:
            writeError(
                "Unsupported subcommand '\(subcommand)'. Expected: check, backends, serve, tokenize-swift"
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

    private static func writeError(_ message: String) {
        FileHandle.standardError.write(Data((message + "\n").utf8))
    }
}
