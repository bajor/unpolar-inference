import Foundation

private struct CLIArgError: Error {
    let message: String
}

private struct CLIOptions {
    var repoRootPath = FileManager.default.currentDirectoryPath
    var historyDirArg: String?
    var chartsDirArg: String?
    var checkMode = false
    var showHelp = false
}

@main
struct PerfChartsCLI {
    private static let usage =
        "Usage: perf-charts [--repo-root <dir>] [--history-dir <dir>] "
        + "[--charts-dir <dir>] [--check]"

    static func main() {
        exit(run(Array(CommandLine.arguments.dropFirst())))
    }

    static func run(_ args: [String]) -> Int32 {
        let options: CLIOptions
        switch parseArgs(args) {
        case .success(let parsed):
            options = parsed
        case .failure(let error):
            writeError(error.message)
            return 2
        }
        if options.showHelp {
            print(usage)
            return 0
        }

        let repoRoot = URL(fileURLWithPath: options.repoRootPath).standardizedFileURL
        let historyDir = resolveDir(
            arg: options.historyDirArg,
            defaultRel: "docs/measurements/history",
            repoRoot: repoRoot
        )
        let chartsDir = resolveDir(
            arg: options.chartsDirArg,
            defaultRel: "docs/measurements/charts",
            repoRoot: repoRoot
        )
        return execute(
            repoRoot: repoRoot, historyDir: historyDir, chartsDir: chartsDir,
            check: options.checkMode)
    }

    private static func parseArgs(_ args: [String]) -> Result<CLIOptions, CLIArgError> {
        var options = CLIOptions()
        var idx = 0
        while idx < args.count {
            let arg = args[idx]
            switch arg {
            case "--check":
                options.checkMode = true
                idx += 1
            case "-h", "--help":
                options.showHelp = true
                return .success(options)
            case "--repo-root", "--history-dir", "--charts-dir":
                guard idx + 1 < args.count else {
                    return .failure(
                        CLIArgError(message: "Invalid or incomplete argument '\(arg)'. \(usage)"))
                }
                let next = args[idx + 1]
                if arg == "--repo-root" {
                    options.repoRootPath = next
                } else if arg == "--history-dir" {
                    options.historyDirArg = next
                } else {
                    options.chartsDirArg = next
                }
                idx += 2
            default:
                return .failure(
                    CLIArgError(message: "Invalid or incomplete argument '\(arg)'. \(usage)"))
            }
        }
        return .success(options)
    }

    private static func execute(
        repoRoot: URL,
        historyDir: URL,
        chartsDir: URL,
        check: Bool
    ) -> Int32 {
        do {
            let rendered = try renderAllFiles(
                repoRoot: repoRoot,
                historyDir: historyDir,
                chartsDir: chartsDir,
                checkMode: check
            )
            if check {
                let drift = verifyCharts(rendered: rendered, chartsDir: chartsDir)
                if !drift.isEmpty {
                    for line in drift { writeError(line) }
                    return 1
                }
                print("perf-charts: PASS (\(rendered.count) files verified)")
                return 0
            }
            try writeRenderedFiles(rendered: rendered, chartsDir: chartsDir)
            print("perf-charts: wrote \(rendered.count) files to \(chartsDir.path)")
            return 0
        } catch {
            writeError("\(error)")
            return 1
        }
    }

    private static func resolveDir(arg: String?, defaultRel: String, repoRoot: URL) -> URL {
        guard let arg else {
            return repoRoot.appendingPathComponent(defaultRel, isDirectory: true)
        }
        if arg.hasPrefix("/") {
            return URL(fileURLWithPath: arg, isDirectory: true).standardizedFileURL
        }
        return repoRoot.appendingPathComponent(arg, isDirectory: true).standardizedFileURL
    }

    private static func renderAllFiles(
        repoRoot: URL,
        historyDir: URL,
        chartsDir: URL,
        checkMode: Bool
    ) throws -> [String: Data] {
        let entries = try HistoryLoader.loadEntries(from: historyDir)
        let snapshot = try HistoryLoader.loadReleaseTagSnapshot(
            repoRoot: repoRoot,
            chartsDir: chartsDir,
            entries: entries,
            checkMode: checkMode
        )
        let tags = snapshot.tagsByCommit
        let specs = ChartSpecBuilder.buildChartSpecs(
            entries: entries,
            repoRoot: repoRoot,
            releaseTagsByCommit: tags
        )

        var files: [String: Data] = [:]
        for spec in specs {
            files["\(spec.profile)/\(spec.metric).svg"] = Data(SVGRenderer.render(spec).utf8)
        }
        let readme = IndexRenderer.render(
            entries: entries,
            specs: specs,
            releaseTagsByCommit: tags
        )
        files["README.md"] = Data(readme.utf8)
        files[HistoryLoader.chartTagSnapshotFileName] = snapshot.snapshotJSON
        return files
    }

    private static func collectExistingFiles(in chartsDir: URL) -> [String: Data] {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: chartsDir.path),
            let enumerator = fileManager.enumerator(
                at: chartsDir,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]
            )
        else {
            return [:]
        }
        var found: [String: Data] = [:]
        let basePath = chartsDir.standardizedFileURL.path
        for case let url as URL in enumerator {
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey])
            guard values?.isRegularFile == true else { continue }
            let full = url.standardizedFileURL.path
            let rel =
                full.hasPrefix(basePath + "/")
                ? String(full.dropFirst(basePath.count + 1))
                : url.lastPathComponent
            if let data = try? Data(contentsOf: url) {
                found[rel] = data
            }
        }
        return found
    }

    private static func verifyCharts(rendered: [String: Data], chartsDir: URL) -> [String] {
        let existing = collectExistingFiles(in: chartsDir)
        var errors: [String] = []
        let expectedKeys = Set(rendered.keys)
        let actualKeys = Set(existing.keys)

        for missing in expectedKeys.subtracting(actualKeys).sorted() {
            errors.append(
                "HIST-02: missing chart '\(missing)' under '\(chartsDir.path)' (run 'make perf-charts')"
            )
        }
        for extra in actualKeys.subtracting(expectedKeys).sorted() {
            errors.append(
                "HIST-02: unexpected chart '\(extra)' under '\(chartsDir.path)' (run 'make perf-charts')"
            )
        }
        for key in expectedKeys.intersection(actualKeys).sorted()
        where rendered[key] != existing[key] {
            errors.append(
                "HIST-02: chart '\(key)' differs from a fresh render (run 'make perf-charts')"
            )
        }
        return errors
    }

    private static func writeRenderedFiles(
        rendered: [String: Data],
        chartsDir: URL
    ) throws {
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: chartsDir, withIntermediateDirectories: true)

        let existing = collectExistingFiles(in: chartsDir)
        for stale in Set(existing.keys).subtracting(rendered.keys).sorted() {
            try? fileManager.removeItem(at: chartsDir.appendingPathComponent(stale))
        }

        for relPath in rendered.keys.sorted() {
            guard let data = rendered[relPath] else { continue }
            let outURL = chartsDir.appendingPathComponent(relPath)
            try fileManager.createDirectory(
                at: outURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try data.write(to: outURL, options: .atomic)
        }
    }

    private static func writeError(_ message: String) {
        FileHandle.standardError.write(Data((message + "\n").utf8))
    }
}
