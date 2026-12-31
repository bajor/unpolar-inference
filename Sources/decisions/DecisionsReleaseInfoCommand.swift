import DecisionContract
import Foundation

/// Host CLI command `decisions release-info <tag>` emitting canonical `release.json` (`078b`, `REL-02`).
enum DecisionsReleaseInfoCommand {
    private static let usage =
        "Usage: decisions release-info <tag> [--repo-root <path>] "
        + "[--evidence-ref <ref>] [--perf11-artifact <path>]"

    private struct Options {
        let tag: String
        let repoRoot: URL
        let evidenceRef: String?
        let perf11Artifact: URL?

        static func parse(_ args: [String]) -> Options? {
            var tag: String?
            var repoRootPath = FileManager.default.currentDirectoryPath
            var evidenceRef: String?
            var perf11ArtifactPath: String?
            var idx = 0
            while idx < args.count {
                let arg = args[idx]
                switch arg {
                case "--repo-root":
                    guard idx + 1 < args.count else { return nil }
                    repoRootPath = args[idx + 1]
                    idx += 2
                case "--evidence-ref":
                    guard idx + 1 < args.count else { return nil }
                    evidenceRef = args[idx + 1]
                    idx += 2
                case "--perf11-artifact":
                    guard idx + 1 < args.count else { return nil }
                    perf11ArtifactPath = args[idx + 1]
                    idx += 2
                default:
                    guard !arg.hasPrefix("-"), tag == nil else { return nil }
                    tag = arg
                    idx += 1
                }
            }
            guard let resolvedTag = tag else { return nil }
            return Options(
                tag: resolvedTag,
                repoRoot: URL(fileURLWithPath: repoRootPath, isDirectory: true),
                evidenceRef: evidenceRef,
                perf11Artifact: perf11ArtifactPath.map { URL(fileURLWithPath: $0) }
            )
        }
    }

    static func run(_ args: [String], writeError: (String) -> Void) -> Int32 {
        guard let opts = Options.parse(args) else {
            writeError(usage)
            return 2
        }
        do {
            let payload = try buildReleaseInfo(opts)
            print(payload.canonicalString())
            return 0
        } catch let error as ReleaseInfoError {
            writeError(error.message)
            return 1
        } catch {
            writeError("REL-02: \(error.localizedDescription)")
            return 1
        }
    }

    private static func buildReleaseInfo(_ opts: Options) throws -> CanonicalJSONValue {
        guard isValidReleaseTag(opts.tag) else {
            throw ReleaseInfoError(
                "REL-02: invalid release tag '\(opts.tag)' (expected vMAJOR.MINOR.0)"
            )
        }
        guard
            let sourceCommit = runGitText(
                repoRoot: opts.repoRoot,
                args: ["rev-parse", "--verify", "refs/tags/\(opts.tag)^{commit}"]
            )?.trimmingCharacters(in: .whitespacesAndNewlines),
            !sourceCommit.isEmpty
        else {
            throw ReleaseInfoError("REL-02: tag '\(opts.tag)' does not exist in git")
        }

        let contractVersion = try readContractVersion(repoRoot: opts.repoRoot, ref: sourceCommit)
        let binaryDigests = try loadBinaryDigests(repoRoot: opts.repoRoot, ref: sourceCommit)
        let historyEntries = try collectHistoryEntries(
            repoRoot: opts.repoRoot,
            sourceCommit: sourceCommit
        )
        let chartIndex = try collectChartIndex(repoRoot: opts.repoRoot, ref: sourceCommit)
        let artifactPayload = try loadPerf11Artifact(opts.perf11Artifact)

        if historyEntries.isEmpty && artifactPayload == nil {
            throw ReleaseInfoError(
                "REL-02: no matching PERF-11 measurement history entry found for \(opts.tag) "
                    + "(\(sourceCommit.prefix(12)))"
            )
        }

        var rootObj: [String: CanonicalJSONValue] = [
            "binary_digests": binaryDigests,
            "chart_index": chartIndex,
            "contract_version": .int(Int64(contractVersion)),
            "history_entries": .array(historyEntries),
            "schema": .int(1),
            "source_commit": .string(sourceCommit),
            "tag": .string(opts.tag),
        ]
        if let rawRef = opts.evidenceRef {
            let trimmedRef = rawRef.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedRef.isEmpty {
                rootObj["evidence_ref"] = .string(trimmedRef)
            }
        }
        if let artifactPayload {
            rootObj["perf11_artifact"] = artifactPayload
        }
        return .object(rootObj)
    }

    private static func isValidReleaseTag(_ tag: String) -> Bool {
        guard tag.hasPrefix("v") else { return false }
        let parts = tag.dropFirst().split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[2] == "0" else { return false }
        guard let major = Int(parts[0]), major >= 1, String(major) == parts[0] else { return false }
        guard let minor = Int(parts[1]), minor >= 0, String(minor) == parts[1] else { return false }
        return true
    }

    private static func readContractVersion(repoRoot: URL, ref: String) throws -> Int {
        guard
            let raw = runGitText(repoRoot: repoRoot, args: ["show", "\(ref):contract/VERSION"])?
                .trimmingCharacters(in: .whitespacesAndNewlines),
            let version = Int(raw),
            version >= 1,
            String(version) == raw
        else {
            throw ReleaseInfoError("REL-02: contract/VERSION missing or invalid at \(ref)")
        }
        return version
    }

    private static func loadPerf11Artifact(_ url: URL?) throws -> CanonicalJSONValue? {
        guard let url else { return nil }
        let rawData: Data
        do {
            rawData = try Data(contentsOf: url)
        } catch {
            throw ReleaseInfoError("REL-02: perf11 artifact not found: \(url.lastPathComponent)")
        }
        guard
            let obj = (try? JSONSerialization.jsonObject(with: rawData)) as? [String: Any],
            (obj["outcome"] as? String) == "pass"
        else {
            throw ReleaseInfoError("REL-02: perf11 artifact must record outcome == 'pass'")
        }
        return .object([
            "name": .string(url.lastPathComponent),
            "sha256": .string(PureSHA256.hash(Array(rawData)).rawValue),
        ])
    }
}

struct ReleaseInfoError: Error {
    let message: String
    init(_ message: String) { self.message = message }
}
