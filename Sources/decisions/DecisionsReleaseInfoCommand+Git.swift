import DecisionContract
import Foundation

extension DecisionsReleaseInfoCommand {
    private static let evidencePrefixes = [
        "docs/measurements/history/",
        "docs/measurements/charts/",
    ]
    private static let historyDir = "docs/measurements/history"
    private static let chartsDir = "docs/measurements/charts"

    private struct BinaryTargetEntry {
        let url: String
        let checksum: String
        let releaseTag: String
    }

    static func loadBinaryDigests(repoRoot: URL, ref: String) throws -> CanonicalJSONValue {
        guard
            let pkgText = runGitText(repoRoot: repoRoot, args: ["show", "\(ref):Package.swift"])
        else {
            throw ReleaseInfoError("REL-02: Package.swift missing at \(ref)")
        }
        let targets = try parseBinaryTargets(pkgText)
        for required in ["LlamaRuntime", "LlamaReference"] where targets[required] == nil {
            throw ReleaseInfoError(
                "REL-02: Package.swift at \(ref) missing required .binaryTarget '\(required)'"
            )
        }

        guard
            let profText = runGitText(
                repoRoot: repoRoot,
                args: ["show", "\(ref):contract/profiles.yaml"]
            )
        else {
            throw ReleaseInfoError("REL-02: contract/profiles.yaml missing at \(ref)")
        }
        let facts = try parseProfilesYAMLBinaryFacts(profText)
        for (name, rec) in targets {
            if let expected = facts.expectedXcf[name] {
                if !expected.tag.isEmpty && rec.releaseTag != expected.tag {
                    throw ReleaseInfoError(
                        "REL-02: .binaryTarget '\(name)' release tag '\(rec.releaseTag)' != "
                            + "contract/profiles.yaml '\(expected.tag)'"
                    )
                }
                if !expected.sha.isEmpty && rec.checksum != expected.sha {
                    throw ReleaseInfoError(
                        "REL-02: .binaryTarget '\(name)' checksum '\(rec.checksum)' != "
                            + "contract/profiles.yaml '\(expected.sha)'"
                    )
                }
            }
        }

        var xcfObj: [String: CanonicalJSONValue] = [:]
        for (name, rec) in targets {
            xcfObj[name] = .object([
                "checksum": .string(rec.checksum),
                "release_tag": .string(rec.releaseTag),
                "url": .string(rec.url),
            ])
        }
        return .object([
            "models": .object(facts.models),
            "slices": .object(facts.slices),
            "xcframeworks": .object(xcfObj),
        ])
    }

    static func collectHistoryEntries(
        repoRoot: URL,
        sourceCommit: String
    ) throws -> [CanonicalJSONValue] {
        let effectiveCommit = resolveEffectiveMeasuredCommit(
            repoRoot: repoRoot,
            commitSHA: sourceCommit
        )
        guard
            let expectedTreeHash = computeCodeTreeHash(
                repoRoot: repoRoot,
                commitSHA: effectiveCommit
            )
        else {
            throw ReleaseInfoError(
                "REL-02: failed to compute code_tree_hash for \(effectiveCommit)"
            )
        }
        guard
            let lsOutput = runGitData(
                repoRoot: repoRoot,
                args: ["ls-tree", "-r", "--name-only", "-z", sourceCommit, "--", historyDir]
            )
        else {
            return []
        }
        let paths =
            lsOutput
            .split(separator: 0)
            .compactMap { String(data: $0, encoding: .utf8) }
            .sorted()
        var entries: [CanonicalJSONValue] = []
        for rel in paths {
            if let entry = loadHistoryEntry(
                repoRoot: repoRoot,
                sourceCommit: sourceCommit,
                rel: rel,
                expectedTreeHash: expectedTreeHash
            ) {
                entries.append(entry)
            }
        }
        return entries
    }

    static func validatePerf11Artifact(
        _ url: URL,
        repoRoot: URL,
        sourceCommit: String
    ) throws -> [CanonicalJSONValue] {
        let rawData: Data
        do {
            rawData = try Data(contentsOf: url)
        } catch {
            throw ReleaseInfoError("REL-02: perf11 artifact not found: \(url.lastPathComponent)")
        }
        guard
            let doc = (try? JSONSerialization.jsonObject(with: rawData)) as? [String: Any],
            (doc["outcome"] as? String) == "pass"
        else {
            throw ReleaseInfoError("REL-02: perf11 artifact must record outcome == 'pass'")
        }
        let effective = resolveEffectiveMeasuredCommit(repoRoot: repoRoot, commitSHA: sourceCommit)
        guard let expectedTree = computeCodeTreeHash(repoRoot: repoRoot, commitSHA: effective)
        else {
            throw ReleaseInfoError("REL-02: failed to compute code_tree_hash for \(effective)")
        }
        let artTree = (doc["code_tree_hash"] as? String) ?? ""
        guard artTree == expectedTree else {
            throw ReleaseInfoError(
                "REL-02: perf11 artifact code_tree_hash '\(artTree)' != tagged tree '\(expectedTree)'"
            )
        }
        let artHead = (doc["head_commit"] as? String) ?? ""
        let artMeasured = (doc["measured_commit"] as? String) ?? ""
        guard artHead == sourceCommit && artMeasured == effective else {
            throw ReleaseInfoError("REL-02: perf11 artifact commit does not match tagged commit")
        }
        guard let rawEntries = doc["history_entries"] as? [[String: Any]], !rawEntries.isEmpty
        else {
            throw ReleaseInfoError("REL-02: perf11 artifact must contain non-empty history_entries")
        }
        let committed = try collectHistoryEntries(repoRoot: repoRoot, sourceCommit: sourceCommit)
        return try normalizeArtifactEntries(
            rawEntries, expectedTree: expectedTree, committedEntries: committed
        )
    }

    private struct NormalizedArtifactRow {
        let path: String
        let device: String
        let build: String
        let json: CanonicalJSONValue
    }

    private static func normalizeArtifactEntries(
        _ rawEntries: [[String: Any]],
        expectedTree: String,
        committedEntries: [CanonicalJSONValue]
    ) throws -> [CanonicalJSONValue] {
        let committedByPath = indexCommittedEntries(committedEntries)
        let mobileClasses: Set<String> = ["floor-mobile", "floor-ipad", "floor-iphone"]
        var seenBuilds: Set<String> = []
        var hasMobile = false
        var rows: [NormalizedArtifactRow] = []
        for item in rawEntries {
            let row = try parseAndValidateArtifactRow(
                item, expectedTree: expectedTree, committedByPath: committedByPath
            )
            seenBuilds.insert("\(row.device):\(row.build)")
            if mobileClasses.contains(row.device) && row.build == "ios-cpu-blas" {
                hasMobile = true
            }
            rows.append(row)
        }
        guard seenBuilds.contains("floor-mac:macos-metal"),
            seenBuilds.contains("floor-mac:macos-cpu-ref"),
            hasMobile
        else {
            throw ReleaseInfoError("REL-02: perf11 artifact missing required floor-device builds")
        }
        return rows.sorted { $0.path < $1.path }.map(\.json)
    }

    private static func indexCommittedEntries(
        _ committedEntries: [CanonicalJSONValue]
    ) -> [String: [String: String]] {
        var committedByPath: [String: [String: String]] = [:]
        for entry in committedEntries {
            guard case .object(let dict) = entry,
                case .string(let path) = dict["path"]
            else { continue }
            var flat: [String: String] = [:]
            for (key, val) in dict {
                if case .string(let str) = val { flat[key] = str }
            }
            committedByPath[path] = flat
        }
        return committedByPath
    }

    private static func parseAndValidateArtifactRow(
        _ item: [String: Any],
        expectedTree: String,
        committedByPath: [String: [String: String]]
    ) throws -> NormalizedArtifactRow {
        let dev = (item["device_or_host"] as? String) ?? ""
        let bld = (item["build"] as? String) ?? ""
        let outcome = (item["outcome"] as? String) ?? ""
        let entryTree = (item["code_tree_hash"] as? String) ?? ""
        let path = (item["path"] as? String) ?? ""
        let recordId = (item["record_id"] as? String) ?? ""
        let sha = ((item["sha256"] as? String) ?? "").lowercased()
        guard path.hasPrefix("\(historyDir)/"),
            !recordId.isEmpty,
            SHA256Digest(rawValue: sha) != nil
        else {
            throw ReleaseInfoError(
                "REL-02: perf11 artifact entry for \(dev) (\(bld)) missing valid path, record_id, or sha256"
            )
        }
        guard outcome == "pass", entryTree == expectedTree else {
            throw ReleaseInfoError(
                "REL-02: perf11 artifact entry for \(dev) (\(bld)) failed outcome or tree check"
            )
        }
        let committed = committedByPath[path]
        let matchesCommitted =
            committed?["sha256"] == sha && committed?["outcome"] == "pass"
            && committed?["device_or_host"] == dev && committed?["build"] == bld
            && committed?["record_id"] == recordId
        guard matchesCommitted else {
            throw ReleaseInfoError(
                "REL-02: perf11 artifact entry '\(path)' mismatches committed floor record"
            )
        }
        let json: CanonicalJSONValue = .object([
            "build": .string(bld), "code_tree_hash": .string(entryTree),
            "device_or_host": .string(dev), "outcome": .string(outcome),
            "path": .string(path), "record_id": .string(recordId), "sha256": .string(sha),
        ])
        return NormalizedArtifactRow(path: path, device: dev, build: bld, json: json)
    }

    static func collectChartIndex(repoRoot: URL, ref: String) throws -> CanonicalJSONValue {
        let indexPath = "\(chartsDir)/README.md"
        guard
            let indexBlob = runGitData(repoRoot: repoRoot, args: ["show", "\(ref):\(indexPath)"])
        else {
            throw ReleaseInfoError("REL-02: missing chart index '\(indexPath)' at \(ref)")
        }
        let lsData = runGitData(
            repoRoot: repoRoot,
            args: ["ls-tree", "-r", "--name-only", "-z", ref, "--", chartsDir]
        )
        let svgCount =
            lsData?
            .split(separator: 0)
            .compactMap { String(data: $0, encoding: .utf8) }
            .filter { $0.lowercased().hasSuffix(".svg") }
            .count ?? 0
        return .object([
            "chart_count": .int(Int64(svgCount)),
            "path": .string(indexPath),
            "sha256": .string(PureSHA256.hash(Array(indexBlob)).rawValue),
        ])
    }

    static func runGitText(repoRoot: URL, args: [String]) -> String? {
        guard let data = runGitData(repoRoot: repoRoot, args: args) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func runGitData(repoRoot: URL, args: [String]) -> Data? {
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
        let data = outPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        return proc.terminationStatus == 0 ? data : nil
    }

    private static func loadHistoryEntry(
        repoRoot: URL,
        sourceCommit: String,
        rel: String,
        expectedTreeHash: String
    ) -> CanonicalJSONValue? {
        let fileName = (rel as NSString).lastPathComponent
        if fileName.hasPrefix(".") || !fileName.lowercased().hasSuffix(".json") {
            return nil
        }
        guard
            let blob = runGitData(repoRoot: repoRoot, args: ["show", "\(sourceCommit):\(rel)"]),
            let obj = (try? JSONSerialization.jsonObject(with: blob)) as? [String: Any]
        else {
            return nil
        }
        let entryTree = (obj["code_tree_hash"] as? String) ?? ""
        guard entryTree == expectedTreeHash else { return nil }
        let recordId =
            (obj["record_id"] as? String) ?? ((fileName as NSString).deletingPathExtension)
        let blobSHA = PureSHA256.hash(Array(blob)).rawValue
        return .object([
            "build": .string((obj["build"] as? String) ?? ""),
            "code_tree_hash": .string(entryTree),
            "device_or_host": .string((obj["device_or_host"] as? String) ?? ""),
            "outcome": .string((obj["outcome"] as? String) ?? ""),
            "path": .string(rel),
            "record_id": .string(recordId),
            "sha256": .string(blobSHA),
        ])
    }

    private static func parseBinaryTargets(
        _ packageText: String
    ) throws -> [String: BinaryTargetEntry] {
        let clean = stripSwiftComments(packageText)
        let nsText = clean as NSString
        let regex = try NSRegularExpression(pattern: "\\.binaryTarget\\s*\\(")
        let matches = regex.matches(in: clean, range: NSRange(location: 0, length: nsText.length))
        var results: [String: BinaryTargetEntry] = [:]
        for match in matches {
            let openIdx = match.range.location + match.range.length - 1
            guard let body = extractBalancedParens(clean, openUTF16Index: openIdx) else {
                throw ReleaseInfoError("REL-02: unclosed .binaryTarget(...) block in Package.swift")
            }
            if !body.contains("url:") && !body.contains("checksum:") { continue }
            guard
                let name = firstRegexCapture(in: body, pattern: "\\bname\\s*:\\s*\"([^\"]+)\""),
                let urlExpr = firstRegexCapture(
                    in: body,
                    pattern: "\\burl\\s*:\\s*([\\s\\S]*?),\\s*checksum\\s*:"
                ),
                let checksum = firstRegexCapture(
                    in: body,
                    pattern: "\\bchecksum\\s*:\\s*\"([^\"]+)\""
                ),
                let url = parseStringConcat(urlExpr)
            else {
                throw ReleaseInfoError(
                    "REL-02: malformed .binaryTarget(name:url:checksum:) in Package.swift"
                )
            }
            guard let releaseTag = parseLlamaCppReleaseTag(from: url) else {
                throw ReleaseInfoError(
                    "REL-02: .binaryTarget '\(name)' url '\(url)' must point to an immutable "
                        + "llamacpp-* XCFramework asset on github.com/bajor/unpolar-inference Releases"
                )
            }
            let lowerChecksum = checksum.lowercased()
            guard SHA256Digest(rawValue: lowerChecksum) != nil else {
                throw ReleaseInfoError("REL-02: .binaryTarget '\(name)' has invalid SHA-256")
            }
            results[name] = BinaryTargetEntry(
                url: url,
                checksum: lowerChecksum,
                releaseTag: releaseTag
            )
        }
        return results
    }

    private static func parseLlamaCppReleaseTag(from url: String) -> String? {
        let prefix = "https://github.com/bajor/unpolar-inference/releases/download/"
        guard url.hasPrefix(prefix) else { return nil }
        let parts = url.dropFirst(prefix.count).split(
            separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let tag = String(parts[0])
        let asset = String(parts[1])
        guard tag.hasPrefix("llamacpp-"), asset.hasSuffix(".xcframework.zip") else { return nil }
        return tag
    }

    private struct ExpectedXCFramework {
        let tag: String
        let sha: String
    }

    private struct ProfilesBinaryFacts {
        let slices: [String: CanonicalJSONValue]
        let models: [String: CanonicalJSONValue]
        let expectedXcf: [String: ExpectedXCFramework]
    }

    private struct ProfileParseState {
        var slices: [String: String] = [:]
        var models: [String: [String: String]] = [:]
        var xcfMeta: [String: [String: String]] = [:]
    }

    private struct XCFPathSpec {
        let path: [String]
        let bucket: String
        let field: String
    }

    private static func parseProfilesYAMLBinaryFacts(
        _ yamlText: String
    ) throws -> ProfilesBinaryFacts {
        var state = ProfileParseState()
        var stack: [(indent: Int, key: String)] = []

        for rawLine in yamlText.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            let indent = rawLine.prefix(while: { $0 == " " }).count
            while let last = stack.last, indent <= last.indent { stack.removeLast() }
            guard let colonIdx = trimmed.firstIndex(of: ":") else { continue }
            let key = String(trimmed[..<colonIdx]).trimmingCharacters(in: .whitespaces)
            let rawVal = stripYAMLInlineComment(String(trimmed[trimmed.index(after: colonIdx)...]))
                .trimmingCharacters(in: .whitespaces)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            if rawVal.isEmpty {
                stack.append((indent, key))
                continue
            }
            recordProfileFact(path: stack.map(\.key) + [key], value: rawVal, state: &state)
        }
        return try buildProfilesJSON(state: state)
    }

    private static func stripYAMLInlineComment(_ raw: String) -> String {
        var inSingle = false
        var inDouble = false
        var prevWasSpace = true
        var result = ""
        for char in raw {
            if char == "'" && !inDouble {
                inSingle.toggle()
            } else if char == "\"" && !inSingle {
                inDouble.toggle()
            } else if char == "#" && !inSingle && !inDouble && prevWasSpace {
                break
            }
            result.append(char)
            prevWasSpace = (char == " " || char == "\t")
        }
        return result
    }

    private static func buildProfilesJSON(state: ProfileParseState) throws -> ProfilesBinaryFacts {
        let requiredSlices = [
            "ios-arm64", "ios-arm64-simulator", "macos-arm64", "reference-macos-arm64",
        ]
        var sliceJSON: [String: CanonicalJSONValue] = [:]
        for key in requiredSlices {
            guard let hex = state.slices[key]?.lowercased(), SHA256Digest(rawValue: hex) != nil
            else {
                throw ReleaseInfoError(
                    "REL-02: contract/profiles.yaml missing valid binary_sha256 '\(key)'"
                )
            }
            sliceJSON[key] = .string(hex)
        }

        var modelJSON: [String: CanonicalJSONValue] = [:]
        for prof in ["ios-decision", "macos-decision"] {
            guard
                let name = state.models[prof]?["value"], !name.isEmpty,
                let sha = state.models[prof]?["sha256"]?.lowercased(),
                SHA256Digest(rawValue: sha) != nil
            else {
                throw ReleaseInfoError(
                    "REL-02: contract/profiles.yaml missing model value/sha256 for '\(prof)'"
                )
            }
            modelJSON[prof] = .object(["model": .string(name), "sha256": .string(sha)])
        }

        let iosTag = state.xcfMeta["ios-runtime"]?["tag"] ?? ""
        let iosSha = (state.xcfMeta["ios-runtime"]?["sha"] ?? "").lowercased()
        let macTag = state.xcfMeta["mac-runtime"]?["tag"] ?? ""
        let macSha = (state.xcfMeta["mac-runtime"]?["sha"] ?? "").lowercased()
        if iosTag != macTag || iosSha != macSha {
            throw ReleaseInfoError(
                "REL-02: ios-decision and macos-decision LlamaRuntime xcframework metadata differ"
            )
        }
        let refTag = state.xcfMeta["mac-ref"]?["tag"] ?? ""
        let refSha = (state.xcfMeta["mac-ref"]?["sha"] ?? "").lowercased()
        let expectedXcf: [String: ExpectedXCFramework] = [
            "LlamaRuntime": ExpectedXCFramework(tag: iosTag, sha: iosSha),
            "LlamaReference": ExpectedXCFramework(tag: refTag, sha: refSha),
        ]
        return ProfilesBinaryFacts(slices: sliceJSON, models: modelJSON, expectedXcf: expectedXcf)
    }

    private static let slicePathMappings: [([String], String)] = [
        (
            ["profiles", "ios-decision", "envelope", "build", "binary_sha256", "ios-arm64"],
            "ios-arm64"
        ),
        (
            [
                "profiles", "ios-decision", "envelope", "build", "binary_sha256",
                "ios-arm64-simulator",
            ],
            "ios-arm64-simulator"
        ),
        (
            ["profiles", "macos-decision", "envelope", "build", "binary_sha256", "macos-arm64"],
            "macos-arm64"
        ),
        (
            [
                "profiles", "macos-decision", "envelope", "reference_build", "binary_sha256",
                "macos-arm64",
            ],
            "reference-macos-arm64"
        ),
    ]

    private static let xcfPathSpecs: [XCFPathSpec] = [
        XCFPathSpec(
            path: ["profiles", "ios-decision", "envelope", "build", "xcframework_release_tag"],
            bucket: "ios-runtime", field: "tag"
        ),
        XCFPathSpec(
            path: ["profiles", "ios-decision", "envelope", "build", "xcframework_zip_sha256"],
            bucket: "ios-runtime", field: "sha"
        ),
        XCFPathSpec(
            path: ["profiles", "macos-decision", "envelope", "build", "xcframework_release_tag"],
            bucket: "mac-runtime", field: "tag"
        ),
        XCFPathSpec(
            path: ["profiles", "macos-decision", "envelope", "build", "xcframework_zip_sha256"],
            bucket: "mac-runtime", field: "sha"
        ),
        XCFPathSpec(
            path: [
                "profiles", "macos-decision", "envelope", "reference_build",
                "xcframework_release_tag",
            ],
            bucket: "mac-ref", field: "tag"
        ),
        XCFPathSpec(
            path: [
                "profiles", "macos-decision", "envelope", "reference_build",
                "xcframework_zip_sha256",
            ],
            bucket: "mac-ref", field: "sha"
        ),
    ]

    private static func recordProfileFact(
        path: [String],
        value: String,
        state: inout ProfileParseState
    ) {
        if let match = slicePathMappings.first(where: { $0.0 == path }) {
            state.slices[match.1] = value
            return
        }
        if let spec = xcfPathSpecs.first(where: { $0.path == path }) {
            state.xcfMeta[spec.bucket, default: [:]][spec.field] = value
            return
        }
        guard path.count == 4, path[0] == "profiles", path[2] == "model" else { return }
        if path[3] == "value" || path[3] == "sha256" {
            state.models[path[1], default: [:]][path[3]] = value
        }
    }

    private static func resolveEffectiveMeasuredCommit(repoRoot: URL, commitSHA: String) -> String {
        var cursor = commitSHA
        while true {
            guard
                let raw = runGitText(
                    repoRoot: repoRoot,
                    args: ["diff-tree", "--no-commit-id", "--name-only", "-r", "--root", cursor]
                )
            else {
                return cursor
            }
            let changed = raw.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
            let allEvidence =
                !changed.isEmpty
                && changed.allSatisfy { path in evidencePrefixes.contains { path.hasPrefix($0) } }
            guard allEvidence,
                let parent = runGitText(
                    repoRoot: repoRoot,
                    args: ["rev-parse", "--verify", "\(cursor)^"]
                )?.trimmingCharacters(in: .whitespacesAndNewlines),
                !parent.isEmpty,
                parent != cursor
            else {
                return cursor
            }
            cursor = parent
        }
    }

    private static func computeCodeTreeHash(repoRoot: URL, commitSHA: String) -> String? {
        guard let raw = runGitData(repoRoot: repoRoot, args: ["ls-tree", "-r", "-z", commitSHA])
        else {
            return nil
        }
        var rows: [String] = []
        for entryData in raw.split(separator: 0) {
            guard let line = String(data: entryData, encoding: .utf8),
                let tabIdx = line.firstIndex(of: "\t")
            else { continue }
            let relPath = String(line[line.index(after: tabIdx)...])
            if evidencePrefixes.contains(where: { relPath.hasPrefix($0) }) { continue }
            rows.append(line)
        }
        rows.sort()
        return "sha256:\(PureSHA256.hashUTF8(rows.joined(separator: "\n")).rawValue)"
    }

    private static func stripSwiftComments(_ text: String) -> String {
        let chars = Array(text)
        var out: [Character] = []
        var idx = 0
        var inString = false
        while idx < chars.count {
            let char = chars[idx]
            let nxt: Character? = idx + 1 < chars.count ? chars[idx + 1] : nil
            if inString {
                out.append(char)
                if char == "\\", let escaped = nxt {
                    out.append(escaped)
                    idx += 2
                    continue
                }
                if char == "\"" { inString = false }
                idx += 1
            } else if char == "\"" {
                inString = true
                out.append(char)
                idx += 1
            } else if char == "/", nxt == "/" {
                idx += 2
                while idx < chars.count && chars[idx] != "\n" { idx += 1 }
            } else if char == "/", nxt == "*" {
                idx += 2
                while idx + 1 < chars.count && !(chars[idx] == "*" && chars[idx + 1] == "/") {
                    idx += 1
                }
                idx += 2
            } else {
                out.append(char)
                idx += 1
            }
        }
        return String(out)
    }

    private static func extractBalancedParens(_ text: String, openUTF16Index: Int) -> String? {
        let utf16 = text.utf16
        guard
            let start = utf16.index(
                utf16.startIndex,
                offsetBy: openUTF16Index,
                limitedBy: utf16.endIndex
            )
        else { return nil }
        var idx = start
        var depth = 0
        var inString = false
        var escaped = false
        while idx < utf16.endIndex {
            let unit = utf16[idx]
            if inString {
                if escaped {
                    escaped = false
                } else if unit == 0x5c {
                    escaped = true
                } else if unit == 0x22 {
                    inString = false
                }
            } else if unit == 0x22 {
                inString = true
            } else if unit == 0x28 {
                depth += 1
            } else if unit == 0x29 {
                depth -= 1
                if depth == 0 {
                    let bodyStart = utf16.index(after: start)
                    return String(utf16[bodyStart..<idx])
                }
            }
            idx = utf16.index(after: idx)
        }
        return nil
    }

    private static func firstRegexCapture(in text: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let nsText = text as NSString
        guard
            let match = regex.firstMatch(
                in: text, range: NSRange(location: 0, length: nsText.length)),
            match.numberOfRanges >= 2
        else { return nil }
        return nsText.substring(with: match.range(at: 1))
    }

    private static func parseStringConcat(_ expr: String) -> String? {
        let pat = "\"([^\"\\\\]*(?:\\\\.[^\"\\\\]*)*)\""
        guard let regex = try? NSRegularExpression(pattern: pat) else { return nil }
        let nsExpr = expr as NSString
        let matches = regex.matches(in: expr, range: NSRange(location: 0, length: nsExpr.length))
        guard !matches.isEmpty else { return nil }
        let pieces = matches.map { nsExpr.substring(with: $0.range(at: 1)) }
        let remainder = regex.stringByReplacingMatches(
            in: expr,
            range: NSRange(location: 0, length: nsExpr.length),
            withTemplate: ""
        )
        let leftover = remainder.replacingOccurrences(of: "+", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return leftover.isEmpty ? pieces.joined() : nil
    }
}
