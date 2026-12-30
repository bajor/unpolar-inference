import BasalRuntime
import DecisionContract
import Foundation
import ModelPreparation
import QualificationHarness
import QuantBenchmark

@main
struct BenchCLI {
    private static let reportUsage =
        "Usage: bench report --profile <ios-decision|macos-decision> "
        + "--peak-bytes <bytes> [--cache-bytes <bytes>] [--format json|markdown]"
    private static let validateGoldenUsage =
        "Usage: bench validate-golden --dataset <path.jsonl> [--require-author-range]"
    private static let validateFixturesUsage =
        "Usage: bench validate-fixtures --fixtures <path> [--format tsv|jsonl]"
    private static let evaluateQualUsage =
        "Usage: bench evaluate-qualification --input <bundle.json> [--out-json <verdict.json>]"
    private static let renderQualUsage =
        "Usage: bench render-qual-prompts --model-dir <dir> --fixtures <json> --out <json>"

    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        guard let subcommand = args.first else {
            let modules = [
                DecisionContractModule.moduleName,
                BasalRuntimeModule.moduleName,
                ModelPreparationModule.moduleName,
                QuantBenchmarkModule.moduleName,
                "QualificationHarness",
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
        case "validate-fixtures":
            exit(runValidateFixtures(Array(args.dropFirst())))
        case "evaluate-qualification":
            exit(runEvaluateQualification(Array(args.dropFirst())))
        case "evaluate-ios-real-load":
            exit(IOSRealLoadCLICommand.run(Array(args.dropFirst()), writeError: writeError))
        case "render-qual-prompts":
            exit(runRenderQualPrompts(Array(args.dropFirst())))
        default:
            writeError(
                "Unsupported subcommand '\(subcommand)'. Expected: "
                    + "report, validate-golden, validate-fixtures, "
                    + "evaluate-qualification, evaluate-ios-real-load, render-qual-prompts"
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

    private static func runValidateFixtures(_ args: [String]) -> Int32 {
        var fixturesPath: String?
        var format = "tsv"
        var idx = 0
        while idx < args.count {
            if args[idx] == "--fixtures", idx + 1 < args.count {
                fixturesPath = args[idx + 1]
                idx += 2
            } else if args[idx] == "--format", idx + 1 < args.count {
                format = args[idx + 1]
                idx += 2
            } else {
                writeError(validateFixturesUsage)
                return 2
            }
        }
        guard let fixturesPath else {
            writeError(validateFixturesUsage)
            return 2
        }
        let loader = QualificationFixtureLoader()
        do {
            let rows: [QualificationFixtureRow]
            switch format {
            case "tsv":
                rows = try loader.loadTSVFile(atPath: fixturesPath)
            case "jsonl":
                rows = try loader.loadJSONLFile(atPath: fixturesPath)
            default:
                writeError("validate-fixtures: unsupported format '\(format)' (expected tsv|jsonl)")
                return 2
            }
            let summary = CanonicalJSONValue.object([
                "format": .string(format),
                "row_count": .int(Int64(rows.count)),
                "status": .string("valid"),
            ])
            print(summary.canonicalString())
            return 0
        } catch {
            writeError("validate-fixtures: \(error)")
            return 1
        }
    }

    private static func runEvaluateQualification(_ args: [String]) -> Int32 {
        var inputPath: String?
        var outPath: String?
        var idx = 0
        while idx < args.count {
            if args[idx] == "--input", idx + 1 < args.count {
                inputPath = args[idx + 1]
                idx += 2
            } else if args[idx] == "--out-json", idx + 1 < args.count {
                outPath = args[idx + 1]
                idx += 2
            } else {
                writeError(evaluateQualUsage)
                return 2
            }
        }
        guard let inputPath else {
            writeError(evaluateQualUsage)
            return 2
        }
        do {
            let data = try Data(contentsOf: URL(fileURLWithPath: inputPath))
            let bundle = try JSONDecoder().decode(QualificationSuiteBundle.self, from: data)
            let verdict = QualificationEvaluator.evaluate(bundle)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let encoded = try encoder.encode(verdict)
            if let outPath {
                try encoded.write(to: URL(fileURLWithPath: outPath), options: .atomic)
            }
            if let text = String(data: encoded, encoding: .utf8) {
                print(text)
            }
            return verdict.allQualified ? 0 : 1
        } catch {
            writeError("evaluate-qualification: \(error)")
            return 1
        }
    }

    private static func runRenderQualPrompts(_ args: [String]) -> Int32 {
        var modelDir: String?
        var fixturesPath: String?
        var outPath: String?
        var idx = 0
        while idx < args.count {
            guard idx + 1 < args.count else {
                writeError(renderQualUsage)
                return 2
            }
            switch args[idx] {
            case "--model-dir": modelDir = args[idx + 1]
            case "--fixtures": fixturesPath = args[idx + 1]
            case "--out": outPath = args[idx + 1]
            default:
                writeError(renderQualUsage)
                return 2
            }
            idx += 2
        }
        guard let modelDir, let fixturesPath, let outPath else {
            writeError(renderQualUsage)
            return 2
        }
        do {
            try QualificationPromptRenderer.renderSuite(
                modelDirPath: modelDir,
                fixturesPath: fixturesPath,
                outPath: outPath
            )
            print("{\"status\":\"ok\"}")
            return 0
        } catch {
            writeError("render-qual-prompts: \(error)")
            return 1
        }
    }

    private static func writeError(_ message: String) {
        FileHandle.standardError.write(Data((message + "\n").utf8))
    }
}
