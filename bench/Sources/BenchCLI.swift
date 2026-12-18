import BasalRuntime
import DecisionContract
import Foundation
import ModelPreparation

@main
struct BenchCLI {
    private static let reportUsage =
        "Usage: bench report --profile <ios-decision|macos-decision> "
        + "--peak-bytes <bytes> [--cache-bytes <bytes>] [--format json|markdown]"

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
        let result = MemoryReportCommand.execute(
            arguments: Array(args.dropFirst()),
            usage: reportUsage
        )
        if let stdout = result.stdout {
            print(stdout)
        }
        if let stderr = result.stderr {
            writeError(stderr)
        }
        exit(result.exitCode)
    }

    private static func writeError(_ message: String) {
        FileHandle.standardError.write(Data((message + "\n").utf8))
    }
}
