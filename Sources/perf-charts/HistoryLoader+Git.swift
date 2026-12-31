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
        // Exclude release tags on the newest measured commit so post-merge release tagging on
        // main never invalidates checked-in HIST-02 charts for that commit or later docs-only PRs.
        let latestEntry = entries.max {
            ($0.recordedAtUTC, $0.fileName) < ($1.recordedAtUTC, $1.fileName)
        }
        let latestMeasuredCommit = latestEntry?.measuredCommit
        let latestTreeHash = latestEntry?.codeTreeHash

        let context = ReleaseTagContext(
            repoRoot: repoRoot,
            commitsByTreeHash: commitsByTreeHash,
            latestMeasuredCommit: latestMeasuredCommit,
            latestTreeHash: latestTreeHash
        )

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
                context: context,
                byCommit: &byCommit
            )
        }
        return byCommit.mapValues { $0.sorted() }
    }

    private struct ReleaseTagContext {
        let repoRoot: URL
        let commitsByTreeHash: [String: Set<String>]
        let latestMeasuredCommit: String?
        let latestTreeHash: String?
    }

    private static func recordTag(
        tagName: String,
        commitSHA: String,
        context: ReleaseTagContext,
        byCommit: inout [String: Set<String>]
    ) {
        let effectiveSHA = resolveEffectiveMeasuredCommit(
            repoRoot: context.repoRoot, commitSHA: commitSHA
        )
        let treeHash = computeCodeTreeHash(repoRoot: context.repoRoot, commitSHA: effectiveSHA)
        let matchesLatestCommit =
            context.latestMeasuredCommit == commitSHA
            || context.latestMeasuredCommit == effectiveSHA
        let matchesLatestTree =
            context.latestTreeHash.map { !$0.isEmpty && treeHash == $0 } ?? false
        if matchesLatestCommit || matchesLatestTree {
            return
        }
        byCommit[commitSHA, default: []].insert(tagName)
        if effectiveSHA != commitSHA {
            byCommit[effectiveSHA, default: []].insert(tagName)
        }
        guard !context.commitsByTreeHash.isEmpty,
            let treeHash,
            let matchedCommits = context.commitsByTreeHash[treeHash]
        else { return }
        for matched in matchedCommits where matched != context.latestMeasuredCommit {
            byCommit[matched, default: []].insert(tagName)
        }
    }

    static func loadContractLimits(
        repoRoot: URL,
        commitSHA: String,
        fallbackEntry: HistoryEntryRecord?
    ) -> ContractLimits {
        if let parsed = loadProfilesYAML(repoRoot: repoRoot, commitSHA: commitSHA) {
            return parsed
        }
        if let entry = fallbackEntry, let treeHash = entry.codeTreeHash, !treeHash.isEmpty {
            let matched = resolveRebasedCommit(
                repoRoot: repoRoot, entryFileName: entry.fileName, targetHash: treeHash
            )
            if let matched, let parsed = loadProfilesYAML(repoRoot: repoRoot, commitSHA: matched) {
                return parsed
            }
        }
        return ContractLimits(
            enginePeakMiB: fallbackEntry?.snapshotEnginePeakMiB ?? [:],
            modelArtifactMiB: fallbackEntry?.snapshotModelArtifactMiB ?? [:]
        )
    }

    private static func loadProfilesYAML(repoRoot: URL, commitSHA: String) -> ContractLimits? {
        guard
            let yamlText = runGit(
                repoRoot: repoRoot,
                args: ["show", "\(commitSHA):contract/profiles.yaml"]
            )
        else {
            return nil
        }
        let parsed = parseProfilesYAML(yamlText)
        guard !parsed.enginePeakMiB.isEmpty || !parsed.modelArtifactMiB.isEmpty else {
            return nil
        }
        return parsed
    }

    private static func resolveRebasedCommit(
        repoRoot: URL,
        entryFileName: String,
        targetHash: String
    ) -> String? {
        // O(1) primary path matching Python resolve_entry_commit: find the commit that added
        // this history file, step back past evidence-only commits, and confirm code_tree_hash.
        if let addingRaw = runGit(
            repoRoot: repoRoot,
            args: [
                "log", "--diff-filter=A", "--format=%H", "-n", "1",
                "--", "docs/measurements/history/\(entryFileName)",
            ]
        ) {
            let addingSHA = addingRaw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !addingSHA.isEmpty {
                let effective = resolveEffectiveMeasuredCommit(
                    repoRoot: repoRoot, commitSHA: addingSHA)
                if computeCodeTreeHash(repoRoot: repoRoot, commitSHA: effective) == targetHash {
                    return effective
                }
            }
        }
        // Fallback for uncommitted working-tree entries (tests or pre-commit renders): walk
        // first-parent HEAD history without an artificial depth cap.
        guard
            let revList = runGit(repoRoot: repoRoot, args: ["rev-list", "--first-parent", "HEAD"])
        else {
            return nil
        }
        for rawSHA in revList.split(separator: "\n") {
            let candidate = String(rawSHA).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !candidate.isEmpty else { continue }
            if computeCodeTreeHash(repoRoot: repoRoot, commitSHA: candidate) == targetHash {
                return candidate
            }
        }
        return nil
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
        guard let treeRaw = runGit(repoRoot: repoRoot, args: ["ls-tree", "-r", "-z", commitSHA])
        else {
            return nil
        }
        var rows: [String] = []
        for rawEntry in treeRaw.split(separator: "\0") {
            let line = String(rawEntry)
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
