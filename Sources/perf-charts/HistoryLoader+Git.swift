import Foundation

extension HistoryLoader {
    private static let evidencePrefixes: [String] = [
        "docs/measurements/history/",
        "docs/measurements/charts/",
    ]

    static func loadReleaseTags(
        repoRoot: URL,
        entries: [HistoryEntryRecord] = []
    ) -> [String: [String]] {
        let output = runGit(
            repoRoot: repoRoot,
            args: [
                "for-each-ref",
                "--format=%(objectname) %(*objectname) %(refname:short)",
                "refs/tags",
            ]
        )
        guard let output else { return [:] }

        var commitsByTreeHash: [String: Set<String>] = [:]
        for entry in entries {
            if let treeHash = entry.codeTreeHash, !treeHash.isEmpty {
                commitsByTreeHash[treeHash, default: []].insert(entry.measuredCommit)
            }
        }

        var byCommit: [String: Set<String>] = [:]
        for rawLine in output.split(separator: "\n") {
            let parts = rawLine.split(separator: " ", omittingEmptySubsequences: true)
            guard parts.count >= 2 else { continue }
            let tagName = String(parts.last ?? "")
            guard tagName.hasPrefix("v") else { continue }
            let commitSHA =
                parts.count >= 3 && !parts[1].isEmpty
                ? String(parts[1])
                : String(parts[0])
            recordTag(
                tagName: tagName,
                commitSHA: commitSHA,
                repoRoot: repoRoot,
                commitsByTreeHash: commitsByTreeHash,
                byCommit: &byCommit
            )
        }
        return byCommit.mapValues { $0.sorted() }
    }

    private static func recordTag(
        tagName: String,
        commitSHA: String,
        repoRoot: URL,
        commitsByTreeHash: [String: Set<String>],
        byCommit: inout [String: Set<String>]
    ) {
        byCommit[commitSHA, default: []].insert(tagName)
        let effectiveSHA = resolveEffectiveMeasuredCommit(repoRoot: repoRoot, commitSHA: commitSHA)
        if effectiveSHA != commitSHA {
            byCommit[effectiveSHA, default: []].insert(tagName)
        }
        guard !commitsByTreeHash.isEmpty,
            let treeHash = computeCodeTreeHash(repoRoot: repoRoot, commitSHA: effectiveSHA),
            let matchedCommits = commitsByTreeHash[treeHash]
        else { return }
        for matched in matchedCommits {
            byCommit[matched, default: []].insert(tagName)
        }
    }

    static func loadContractLimits(
        repoRoot: URL,
        commitSHA: String,
        fallbackEntry: HistoryEntryRecord?
    ) -> ContractLimits {
        if let yamlText = runGit(
            repoRoot: repoRoot,
            args: ["show", "\(commitSHA):contract/profiles.yaml"]
        ) {
            let parsed = parseProfilesYAML(yamlText)
            if !parsed.enginePeakMiB.isEmpty || !parsed.modelArtifactMiB.isEmpty {
                return parsed
            }
        }
        return ContractLimits(
            enginePeakMiB: fallbackEntry?.snapshotEnginePeakMiB ?? [:],
            modelArtifactMiB: fallbackEntry?.snapshotModelArtifactMiB ?? [:]
        )
    }

    private static func resolveEffectiveMeasuredCommit(repoRoot: URL, commitSHA: String) -> String {
        var cursor = commitSHA
        for _ in 0..<16 {
            guard
                let changedRaw = runGit(
                    repoRoot: repoRoot,
                    args: ["diff-tree", "--no-commit-id", "--name-only", "-r", "--root", cursor]
                )
            else {
                return cursor
            }
            let changed = changedRaw.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
            let allEvidence =
                !changed.isEmpty
                && changed.allSatisfy { path in
                    evidencePrefixes.contains { path.hasPrefix($0) }
                }
            guard allEvidence,
                let parent = runGit(
                    repoRoot: repoRoot, args: ["rev-parse", "--verify", "\(cursor)^"])
            else {
                return cursor
            }
            let trimmed = parent.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed == cursor {
                return cursor
            }
            cursor = trimmed
        }
        return cursor
    }

    private static func computeCodeTreeHash(repoRoot: URL, commitSHA: String) -> String? {
        guard let treeRaw = runGit(repoRoot: repoRoot, args: ["ls-tree", "-r", commitSHA]) else {
            return nil
        }
        var rows: [String] = []
        for rawLine in treeRaw.split(separator: "\n") {
            let line = String(rawLine)
            guard let tabIdx = line.firstIndex(of: "\t") else { continue }
            let relPath = String(line[line.index(after: tabIdx)...])
            if evidencePrefixes.contains(where: { relPath.hasPrefix($0) }) {
                continue
            }
            rows.append(line)
        }
        rows.sort()
        let payload = rows.joined(separator: "\n")
        return "sha256:\(SHA256Lite.hex(Data(payload.utf8)))"
    }

    static func runGit(repoRoot: URL, args: [String]) -> String? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        proc.arguments = ["git", "-C", repoRoot.path] + args
        let outPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = Pipe()
        var env = ProcessInfo.processInfo.environment
        for key in [
            "GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_INDEX_FILE",
            "GIT_OBJECT_DIRECTORY", "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_PREFIX",
        ] {
            env.removeValue(forKey: key)
        }
        proc.environment = env
        do {
            try proc.run()
        } catch {
            return nil
        }
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else { return nil }
        return String(data: outData, encoding: .utf8)
    }
}
