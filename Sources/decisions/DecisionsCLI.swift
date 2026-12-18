import BasalRuntime
import DecisionContract
import Foundation
import ModelAdmission
import ModelPreparation

@main
struct DecisionsCLI {
    private static let checkUsage =
        "Usage: decisions check --profiles-yaml <path> | "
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
            print("decisions (DecisionKit skeleton): \(modules.joined(separator: ", "))")
            return
        }
        guard subcommand == "check" else {
            writeError("Unsupported subcommand '\(subcommand)'. Expected: check")
            exit(2)
        }
        exit(runCheck(Array(args.dropFirst())))
    }

    private static func runCheck(_ args: [String]) -> Int32 {
        if args.first == "--profiles-yaml" {
            guard args.count == 2 else {
                writeError(checkUsage)
                return 2
            }
            return checkProfilesYAML(at: args[1])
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
