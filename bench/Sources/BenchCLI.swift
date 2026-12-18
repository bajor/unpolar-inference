import BasalRuntime
import DecisionContract
import Foundation
import ModelPreparation

@main
struct BenchCLI {
    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        guard let subcommand = args.first else {
            let modules = [
                DecisionContractModule.moduleName,
                BasalRuntimeModule.moduleName,
                ModelPreparationModule.moduleName,
            ]
            print("bench (DecisionKit harness skeleton): \(modules.joined(separator: ", "))")
            return
        }
        guard subcommand == "report" else {
            writeError("Unsupported subcommand '\(subcommand)'. Expected: report")
            exit(2)
        }
        exit(runReport(Array(args.dropFirst())))
    }

    private static func runReport(_ args: [String]) -> Int32 {
        guard let profileRaw = optionValue("--profile", in: args),
            let profile = ModelProfileKind(rawValue: profileRaw),
            let peakRaw = optionValue("--peak-bytes", in: args),
            let peakBytes = UInt64(peakRaw)
        else {
            writeError(
                "Usage: bench report --profile <ios-decision|macos-decision> "
                    + "--peak-bytes <bytes> [--cache-bytes <bytes>] [--format json|markdown]"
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
