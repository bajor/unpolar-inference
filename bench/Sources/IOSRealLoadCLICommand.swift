import Foundation
import QualificationHarness

enum IOSRealLoadCLICommand {
    private static let usage =
        "Usage: bench evaluate-ios-real-load --input <telemetry.json> "
        + "[--out-json <report.json>] [--out-md <index.md>]"

    private struct Options {
        let inputPath: String
        let outJSONPath: String?
        let outMDPath: String?
    }

    static func run(_ args: [String], writeError: (String) -> Void) -> Int32 {
        guard let options = parseOptions(args, writeError: writeError) else {
            return 2
        }
        do {
            let data = try Data(contentsOf: URL(fileURLWithPath: options.inputPath))
            let telemetry = try JSONDecoder().decode(IOSRealLoadSessionTelemetry.self, from: data)
            let report = IOSRealLoadReportSerializer.buildReport(from: telemetry)
            let jsonText = try IOSRealLoadReportSerializer.renderJSON(report)
            let mdText = IOSRealLoadReportSerializer.renderMarkdown(report)
            if let outJSONPath = options.outJSONPath {
                try jsonText.write(toFile: outJSONPath, atomically: true, encoding: .utf8)
            }
            if let outMDPath = options.outMDPath {
                try mdText.write(toFile: outMDPath, atomically: true, encoding: .utf8)
            }
            print(jsonText, terminator: "")
            for violation in report.violations {
                writeError("078p gate FAIL: \(violation)")
            }
            return report.gatePassed ? 0 : 1
        } catch {
            writeError("evaluate-ios-real-load: \(error)")
            return 1
        }
    }

    private static func parseOptions(
        _ args: [String],
        writeError: (String) -> Void
    ) -> Options? {
        var flags: [String: String] = [:]
        var idx = 0
        while idx < args.count {
            guard idx + 1 < args.count else {
                writeError(usage)
                return nil
            }
            let flag = args[idx]
            guard flag == "--input" || flag == "--out-json" || flag == "--out-md" else {
                writeError(usage)
                return nil
            }
            flags[flag] = args[idx + 1]
            idx += 2
        }
        guard let inputPath = flags["--input"] else {
            writeError(usage)
            return nil
        }
        return Options(
            inputPath: inputPath,
            outJSONPath: flags["--out-json"],
            outMDPath: flags["--out-md"]
        )
    }
}
