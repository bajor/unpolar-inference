import BasalRuntime
import DecisionContract
import Foundation
import ModelAdmission
import ModelPreparation

@main
struct DecisionsCLI {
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
        if let yamlPath = optionValue("--profiles-yaml", in: args) {
            return checkProfilesYAML(at: yamlPath)
        }
        guard let profileRaw = optionValue("--profile", in: args),
            let profile = ModelProfileKind(rawValue: profileRaw),
            let peakRaw = optionValue("--peak-bytes", in: args),
            let peakBytes = UInt64(peakRaw)
        else {
            writeError(
                "Usage: decisions check --profiles-yaml <path> | "
                    + "--profile <ios-decision|macos-decision> --peak-bytes <bytes> "
                    + "[--cache-bytes <bytes>] [--format json|markdown]"
            )
            return 2
        }
        let cacheBytes: UInt64
        if let rawCache = optionValue("--cache-bytes", in: args) {
            guard let parsed = UInt64(rawCache) else {
                writeError("Invalid --cache-bytes value '\(rawCache)'")
                return 2
            }
            cacheBytes = parsed
        } else {
            cacheBytes = 0
        }
        let format = optionValue("--format", in: args) ?? "json"
        guard format == "json" || format == "markdown" else {
            writeError("Unsupported --format '\(format)'. Expected: json or markdown")
            return 2
        }
        let baseReport = MemoryBudgetReport(
            peakBytes: peakBytes,
            budget: ProfileMemoryBudget.defaultR1(for: profile)
        )
        let report =
            cacheBytes > 0 ? baseReport.addingAllocationBytes(cacheBytes) : baseReport
        print(
            format == "markdown"
                ? MemoryBudgetReport.renderMarkdownTable([report])
                : report.renderJSON()
        )
        return report.isCapCompliant ? 0 : 1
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

    private static func optionValue(_ flag: String, in args: [String]) -> String? {
        guard let idx = args.firstIndex(of: flag), idx + 1 < args.count else {
            return nil
        }
        return args[idx + 1]
    }

    private static func writeError(_ message: String) {
        FileHandle.standardError.write(Data((message + "\n").utf8))
    }
}
