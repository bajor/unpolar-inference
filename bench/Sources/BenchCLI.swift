import BasalRuntime
import DecisionContract
import Foundation
import ModelPreparation
import QuantBenchmark

@main
struct BenchCLI {
    private static let reportUsage =
        "Usage: bench report --profile <ios-decision|macos-decision> "
        + "--peak-bytes <bytes> [--cache-bytes <bytes>] [--format json|markdown]"
    private static let validateGoldenUsage =
        "Usage: bench validate-golden --dataset <path.jsonl> [--require-author-range]"

    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        guard let subcommand = args.first else {
            let modules = [
                DecisionContractModule.moduleName,
                BasalRuntimeModule.moduleName,
                ModelPreparationModule.moduleName,
                QuantBenchmarkModule.moduleName,
            ]
            print("bench (DecisionKit harness): \(modules.joined(separator: ", "))")
            return
        }
        switch subcommand {
        case "report":
            let result = MemoryReportCommand.execute(
                arguments: Array(args.dropFirst()),
                usage: reportUsage
            )
            if let stdout = result.stdout { print(stdout) }
            if let stderr = result.stderr { writeError(stderr) }
            exit(result.exitCode)
        case "validate-golden":
            exit(runValidateGolden(Array(args.dropFirst())))
        default:
            writeError(
                "Unsupported subcommand '\(subcommand)'. Expected: report, validate-golden"
            )
            exit(2)
        }
    }

    private static func runValidateGolden(_ args: [String]) -> Int32 {
        var datasetPath: String?
        var requireAuthorRange = false
        var idx = 0
        while idx < args.count {
            if args[idx] == "--require-author-range" {
                requireAuthorRange = true
                idx += 1
            } else if args[idx] == "--dataset", idx + 1 < args.count {
                datasetPath = args[idx + 1]
                idx += 2
            } else {
                writeError(validateGoldenUsage)
                return 2
            }
        }
        guard let datasetPath else {
            writeError(validateGoldenUsage)
            return 2
        }
        do {
            let text = try String(contentsOfFile: datasetPath, encoding: .utf8)
            let records = try GoldenDatasetParser.parseJSONL(text)
            let plCount = records.filter { $0.language == .polish }.count
            let enCount = records.filter { $0.language == .english }.count
            guard plCount >= 1 && enCount >= 1 else {
                writeError("validate-golden: dataset requires >= 1 PL and >= 1 EN record")
                return 1
            }
            if requireAuthorRange && !(200...300).contains(records.count) {
                writeError(
                    "validate-golden: expected 200...300 records, got \(records.count)"
                )
                return 1
            }
            let summary = CanonicalJSONValue.object([
                "dataset_sha256": .string(GoldenDatasetParser.datasetSHA256(text).rawValue),
                "en_sample_count": .int(Int64(enCount)),
                "pl_sample_count": .int(Int64(plCount)),
                "sample_count": .int(Int64(records.count)),
                "status": .string("valid"),
            ])
            print(summary.canonicalString())
            return 0
        } catch {
            writeError("validate-golden: \(error)")
            return 1
        }
    }

    private static func writeError(_ message: String) {
        FileHandle.standardError.write(Data((message + "\n").utf8))
    }
}
