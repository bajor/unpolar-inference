import Foundation
import Testing

extension Tag {
    @Tag static var task066: Self
    @Tag static var task066a: Self
    @Tag static var task066c: Self
    @Tag static var task066m: Self
    @Tag static var task068: Self
    @Tag static var task069: Self
    @Tag static var task069p: Self
    @Tag static var task070: Self
    @Tag static var task071: Self
    @Tag static var task071b: Self
    @Tag static var task072: Self
    @Tag static var task078a: Self
    @Tag static var task078b: Self
    @Tag static var taskM05: Self
    @Tag static var reqBasalModels: Self
    @Tag static var reqCommercialUse: Self
    @Tag static var reqEfficiency: Self
    @Tag static var reqModelAtomic: Self
    @Tag static var reqModelChoice: Self
    @Tag static var reqOneTraining: Self
    @Tag static var reqOpenSource: Self
    @Tag static var reqRuntimePrompts: Self
}

struct CommandResult: Sendable {
    let status: Int32
    let stdout: String
    let stderr: String

    var combinedOutput: String {
        [stdout, stderr].filter { !$0.isEmpty }.joined(separator: "\n")
    }
}

enum RepositoryFixture {
    static let repoRoot: URL = {
        var current = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        while current.path != "/" {
            let manifest = current.appendingPathComponent("Package.swift").path
            if FileManager.default.fileExists(atPath: manifest) {
                return current
            }
            current.deleteLastPathComponent()
        }
        return URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    }()

    private static let scrubbedEnvironmentVariables = [
        "BASE_SHA",
        "MAKEFLAGS",
        "MFLAGS",
        "MAKELEVEL",
        "STAGED",
        "GITHUB_EVENT_NAME",
        "GITHUB_REF",
        "GITHUB_STEP_SUMMARY",
        "GITHUB_OUTPUT",
        "GIT_DIR",
        "GIT_WORK_TREE",
        "GIT_COMMON_DIR",
        "GIT_INDEX_FILE",
        "GIT_OBJECT_DIRECTORY",
        "GIT_ALTERNATE_OBJECT_DIRECTORIES",
        "GIT_PREFIX",
        "GIT_IMPLICIT_WORK_TREE",
        "GIT_GRAFT_FILE",
        "GIT_SHALLOW_FILE",
        "GIT_CONFIG",
        "GIT_CONFIG_PARAMETERS",
        "GIT_CONFIG_COUNT",
        "GIT_NO_REPLACE_OBJECTS",
        "GIT_REPLACE_REF_BASE",
    ]

    static func run(
        _ executable: String,
        arguments: [String],
        in directory: URL,
        environment: [String: String] = [:]
    ) throws -> CommandResult {
        #if os(macOS)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            process.currentDirectoryURL = directory

            var mergedEnv = ProcessInfo.processInfo.environment
            for leakedVar in scrubbedEnvironmentVariables {
                mergedEnv.removeValue(forKey: leakedVar)
            }
            mergedEnv["UNPOLAR_IN_SWIFT_TEST"] = "1"
            for (key, value) in environment {
                mergedEnv[key] = value
            }
            process.environment = mergedEnv

            let tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("unpolar-cmd-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(
                at: tempDir,
                withIntermediateDirectories: true
            )
            defer { try? FileManager.default.removeItem(at: tempDir) }

            let stdoutURL = tempDir.appendingPathComponent("stdout")
            let stderrURL = tempDir.appendingPathComponent("stderr")
            FileManager.default.createFile(atPath: stdoutURL.path, contents: nil)
            FileManager.default.createFile(atPath: stderrURL.path, contents: nil)
            let stdoutHandle = try FileHandle(forWritingTo: stdoutURL)
            let stderrHandle = try FileHandle(forWritingTo: stderrURL)
            process.standardOutput = stdoutHandle
            process.standardError = stderrHandle

            try process.run()
            process.waitUntilExit()
            try stdoutHandle.close()
            try stderrHandle.close()

            let stdoutData = (try? Data(contentsOf: stdoutURL)) ?? Data()
            let stderrData = (try? Data(contentsOf: stderrURL)) ?? Data()

            return CommandResult(
                status: process.terminationStatus,
                stdout: String(bytes: stdoutData, encoding: .utf8) ?? "",
                stderr: String(bytes: stderrData, encoding: .utf8) ?? ""
            )
        #else
            throw FixtureError.unsupportedPlatform
        #endif
    }

    static func dumpPackageJSON() throws -> [String: Any] {
        let scratchDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("unpolar-spm-dump-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratchDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratchDir) }

        let dump = try run(
            "/usr/bin/swift",
            arguments: ["package", "--scratch-path", scratchDir.path, "dump-package"],
            in: repoRoot
        )
        try #require(dump.status == 0, "\(dump.combinedOutput)")
        return try #require(
            JSONSerialization.jsonObject(with: Data(dump.stdout.utf8)) as? [String: Any]
        )
    }

    static func parseWorkflowJobBlocks() throws -> [String: [String]] {
        let workflowURL = repoRoot.appendingPathComponent(".github/workflows/ci.yml")
        let workflowText = try String(contentsOf: workflowURL, encoding: .utf8)
        var blocks: [String: [String]] = [:]
        var inJobs = false
        var currentJob: String?
        for line in workflowText.components(separatedBy: .newlines) {
            if line == "jobs:" {
                inJobs = true
                continue
            }
            guard inJobs else { continue }
            if line.hasPrefix("  ") && !line.hasPrefix("   ") && line.hasSuffix(":") {
                let key = String(line.dropFirst(2).dropLast())
                if !key.hasPrefix("#") {
                    currentJob = key
                    blocks[key] = []
                }
                continue
            }
            if let job = currentJob {
                blocks[job, default: []].append(line)
            }
        }
        return blocks
    }

    static func runInference(_ arguments: [String], in directory: URL) throws -> CommandResult {
        try run("/usr/bin/python3", arguments: ["tools/inference"] + arguments, in: directory)
    }

    static func decisionsBinaryPath() throws -> String {
        try productBinaryPath(named: "decisions")
    }

    static func decisionsReferenceBinaryPath() throws -> String {
        try productBinaryPath(named: "decisions-reference")
    }

    static func perfChartsBinaryPath() throws -> String {
        try productBinaryPath(named: "perf-charts")
    }

    private static func productBinaryPath(named name: String) throws -> String {
        for bundle in Bundle.allBundles where bundle.bundlePath.hasSuffix(".xctest") {
            let candidate = URL(fileURLWithPath: bundle.bundlePath)
                .deletingLastPathComponent()
                .appendingPathComponent(name).path
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        let binPath = try run(
            "/usr/bin/env",
            arguments: ["swift", "build", "--disable-keychain", "--show-bin-path"],
            in: repoRoot
        )
        try #require(binPath.status == 0, "\(binPath.combinedOutput)")
        let dir = binPath.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        let executable = URL(fileURLWithPath: dir).appendingPathComponent(name).path
        if !FileManager.default.isExecutableFile(atPath: executable) {
            let build = try run(
                "/usr/bin/env",
                arguments: ["swift", "build", "--disable-keychain", "--product", name],
                in: repoRoot
            )
            try #require(build.status == 0, "\(build.combinedOutput)")
        }
        return executable
    }

    static func writeAndStage(
        _ relativePath: String,
        content: String,
        in repo: URL
    ) throws {
        let fileURL = repo.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try content.write(to: fileURL, atomically: true, encoding: .utf8)
        let stage = try run("/usr/bin/git", arguments: ["add", relativePath], in: repo)
        try #require(stage.status == 0, "\(stage.combinedOutput)")
    }

    static func commitFile(
        _ relativePath: String,
        content: String,
        message: String,
        in repo: URL
    ) throws {
        try writeAndStage(relativePath, content: content, in: repo)
        let commit = try run("/usr/bin/git", arguments: ["commit", "-m", message], in: repo)
        try #require(commit.status == 0, "\(commit.combinedOutput)")
    }

    static func gitTags(in repo: URL) throws -> Set<String> {
        let result = try run("/usr/bin/git", arguments: ["tag", "-l"], in: repo)
        try #require(result.status == 0, "\(result.combinedOutput)")
        return Set(result.stdout.split(separator: "\n").map(String.init))
    }

    static func withDisposableRepo(_ body: (URL) throws -> Void) throws {
        let name = "unpolar-inference-fixture-\(UUID().uuidString)"
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: tempRoot)
        }

        try copyWorkingTree(from: repoRoot, to: tempRoot)
        // Strip commit-bound metrics history & derived charts because `git init` discards prior SHAs.
        pruneCommitBoundHistory(in: tempRoot)
        try initGitRepo(at: tempRoot)
        try body(tempRoot)
    }

    private static func pruneCommitBoundHistory(in repo: URL) {
        let fileManager = FileManager.default
        let historyDir = repo.appendingPathComponent("docs/measurements/history", isDirectory: true)
        let items =
            (try? fileManager.contentsOfDirectory(at: historyDir, includingPropertiesForKeys: nil))
            ?? []
        for item in items where item.pathExtension.lowercased() == "json" {
            try? fileManager.removeItem(at: item)
        }
        let chartsDir = repo.appendingPathComponent("docs/measurements/charts", isDirectory: true)
        if fileManager.fileExists(atPath: chartsDir.path) {
            try? fileManager.removeItem(at: chartsDir)
        }
    }

    static func copyWorkingTree(from source: URL, to destination: URL) throws {
        let excluded: Set<String> = [".git", ".build", ".swiftpm", "build", "DerivedData"]
        let items = try FileManager.default.contentsOfDirectory(
            at: source,
            includingPropertiesForKeys: nil
        )
        for item in items where !excluded.contains(item.lastPathComponent) {
            let target = destination.appendingPathComponent(item.lastPathComponent)
            try FileManager.default.copyItem(at: item, to: target)
        }
    }

    private static func initGitRepo(at directory: URL) throws {
        let commands: [[String]] = [
            ["init", "-b", "main"],
            ["config", "user.name", "DecisionKit Fixture"],
            ["config", "user.email", "fixture@unpolar.invalid"],
            ["add", "-A"],
            ["commit", "-m", "Initial fixture snapshot"],
        ]
        for args in commands {
            let result = try run("/usr/bin/git", arguments: args, in: directory)
            guard result.status == 0 else {
                Issue.record("git \(args.joined(separator: " ")) failed: \(result.combinedOutput)")
                throw FixtureError.gitSetupFailed(result.combinedOutput)
            }
        }
    }
}

enum FixtureError: Error {
    case gitSetupFailed(String)
    case unsupportedPlatform
}
