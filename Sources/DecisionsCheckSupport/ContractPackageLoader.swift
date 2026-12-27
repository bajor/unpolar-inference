import DecisionContract
import Foundation

package struct LoadedContractPackage: Sendable {
    package let contractDir: URL
    package let contractVersion: Int
    package let basalRegister: BasalBaseRegister
    package let profiles: [ModelProfileKind: ProfileContractSpec]
}

package enum ContractPackageError: Error, CustomStringConvertible {
    case contractDirNotFound(String)
    case invalidContractFile(String)

    package var description: String {
        switch self {
        case .contractDirNotFound(let detail):
            return "CONTRACT-NOT-FOUND: \(detail)"
        case .invalidContractFile(let detail):
            return "CONTRACT-INVALID: \(detail)"
        }
    }
}

package enum ContractPackageLoader {
    package static func resolveContractDirectory(explicitPath: String?) throws -> URL {
        if let explicitPath {
            let url = URL(fileURLWithPath: explicitPath).standardizedFileURL
            let versionPath = url.appendingPathComponent("VERSION").path
            guard FileManager.default.fileExists(atPath: versionPath) else {
                throw ContractPackageError.contractDirNotFound(
                    "'\(explicitPath)' does not contain contract/VERSION"
                )
            }
            return url
        }
        let searchRoots = [
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath),
            URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
                .deletingLastPathComponent(),
        ]
        for start in searchRoots {
            if let found = walkUpForContractDir(from: start) {
                return found
            }
        }
        throw ContractPackageError.contractDirNotFound(
            "could not locate contract/VERSION; pass --contract-dir <path>"
        )
    }

    package static func load(explicitPath: String?) throws -> LoadedContractPackage {
        let dir = try resolveContractDirectory(explicitPath: explicitPath)
        let version = try loadVersion(from: dir.appendingPathComponent("VERSION"))
        let register = try loadBasalRegister(
            from: dir.appendingPathComponent("basal-register.json"))
        let profilesYAML = try readUTF8(dir.appendingPathComponent("profiles.yaml"))
        let memoryViolations = MemoryContractValidator.validateProfilesYAML(profilesYAML)
        if !memoryViolations.isEmpty {
            let summary = memoryViolations.map { "\($0)" }.joined(separator: "; ")
            throw ContractPackageError.invalidContractFile(
                "profiles.yaml failed ADR-0072 MiB check: \(summary)"
            )
        }
        let profiles = try ProfilesYAMLSpecBuilder.parse(profilesYAML, contractVersion: version)
        return LoadedContractPackage(
            contractDir: dir,
            contractVersion: version,
            basalRegister: register,
            profiles: profiles
        )
    }

    private static func walkUpForContractDir(from start: URL) -> URL? {
        var current = start.standardizedFileURL
        while true {
            let candidate = current.appendingPathComponent("contract", isDirectory: true)
            let versionFile = candidate.appendingPathComponent("VERSION")
            if FileManager.default.fileExists(atPath: versionFile.path) {
                return candidate
            }
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path {
                return nil
            }
            current = parent
        }
    }

    private static func readUTF8(_ url: URL) throws -> String {
        do {
            return try String(contentsOf: url, encoding: .utf8)
        } catch {
            throw ContractPackageError.invalidContractFile(
                "failed to read '\(url.lastPathComponent)': \(error.localizedDescription)"
            )
        }
    }

    private static func loadVersion(from url: URL) throws -> Int {
        let raw = try readUTF8(url).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let version = Int(raw), version > 0, String(version) == raw else {
            throw ContractPackageError.invalidContractFile(
                "invalid contract/VERSION '\(raw)' (expected positive integer)"
            )
        }
        return version
    }

    private static func loadBasalRegister(from url: URL) throws -> BasalBaseRegister {
        let raw = try readUTF8(url)
        guard
            let root = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any],
            let schema = StrictJSON.int(root["schema"]),
            schema == 1,
            let rawEntries = root["entries"] as? [[String: Any]]
        else {
            throw ContractPackageError.invalidContractFile(
                "basal-register.json must contain schema == 1 and entries[]"
            )
        }
        return BasalBaseRegister(schema: schema, entries: try rawEntries.map(parseBasalEntry))
    }

    private static func parseBasalEntry(_ dict: [String: Any]) throws -> BasalBaseEntry {
        guard
            let id = dict["id"] as? String,
            let source = dict["source"] as? String,
            let revision = dict["revision"] as? String,
            let filename = dict["filename"] as? String,
            let shaRaw = dict["sha256"] as? String,
            let sha256 = SHA256Digest(rawValue: shaRaw),
            let bytes = StrictJSON.uint64(dict["bytes"]),
            let architecture = dict["architecture"] as? String,
            let promptFormat = StrictJSON.int(dict["prompt_format"]),
            let optionCodes = StrictJSON.int(dict["option_codes"]),
            let license = dict["license"] as? String,
            let rawProfiles = dict["allowed_profiles"] as? [String]
        else {
            throw ContractPackageError.invalidContractFile("malformed entry in basal-register.json")
        }
        let allowed = try Set(
            rawProfiles.map { raw -> ModelProfileKind in
                guard let kind = ModelProfileKind(rawValue: raw) else {
                    throw ContractPackageError.invalidContractFile(
                        "unknown profile '\(raw)' in basal-register.json"
                    )
                }
                return kind
            }
        )
        return BasalBaseEntry(
            id: id,
            source: source,
            revision: revision,
            filename: filename,
            sha256: sha256,
            bytes: bytes,
            architecture: architecture,
            promptFormat: promptFormat,
            optionCodes: optionCodes,
            license: license,
            allowedProfiles: allowed
        )
    }
}

private enum ProfilesYAMLSpecBuilder {
    static func parse(
        _ yaml: String,
        contractVersion: Int
    ) throws -> [ModelProfileKind: ProfileContractSpec] {
        let parsed = SimpleYAMLMapParser.parse(yaml)
        var specs: [ModelProfileKind: ProfileContractSpec] = [:]
        for kind in ModelProfileKind.allCases {
            specs[kind] = try buildSpec(parsed, kind: kind, contractVersion: contractVersion)
        }
        return specs
    }

    private static func buildSpec(
        _ parsed: SimpleYAMLMapParser.Document,
        kind: ModelProfileKind,
        contractVersion: Int
    ) throws -> ProfileContractSpec {
        let prefix = "profiles.\(kind.rawValue)"
        guard let capMiB = parsed.uint64("\(prefix).model_artifact_mib") else {
            throw ContractPackageError.invalidContractFile(
                "profiles.yaml missing \(prefix).model_artifact_mib"
            )
        }
        let minPost = try requireInt(parsed, "\(prefix).min_post_token_allowance")
        let maxEmpty = try requireInt(parsed, "\(prefix).max_empty_state_prompt_tokens")
        let loadIncrement = try optionalValidUInt64(
            parsed,
            "\(prefix).engine_load_increment_bytes.value"
        )
        let envelope = try parseEnvelope(parsed, prefix: "\(prefix).envelope")
        let budget = ProfileMemoryBudget.defaultR1(for: kind)
        let adjustedBudget = ProfileMemoryBudget(
            profile: kind,
            peakFootprintCapMiB: budget.peakFootprintCapMiB,
            kernelLimitMiB: budget.kernelLimitMiB,
            realLoadQualificationPeakMaxMiB: budget.realLoadQualificationPeakMaxMiB,
            modelArtifactCapMiB: capMiB
        )
        return ProfileContractSpec(
            profile: kind,
            contractVersion: contractVersion,
            memoryBudget: adjustedBudget,
            modelArtifactCapBytes: capMiB * MiB.bytesPerMiB,
            engineLoadIncrementBytes: loadIncrement,
            inputContract: InputContractDescriptor(
                contractVersion: contractVersion,
                profile: kind,
                minPostTokenAllowance: minPost,
                maxEmptyStatePromptTokens: maxEmpty
            ),
            envelope: envelope
        )
    }

    private static func parseEnvelope(
        _ parsed: SimpleYAMLMapParser.Document,
        prefix: String
    ) throws -> RuntimeEnvelope {
        let backendRaw = try requireString(parsed, "\(prefix).backend")
        let metalRaw = try requireString(parsed, "\(prefix).metal")
        guard
            let backend = RuntimeBackend(rawValue: backendRaw),
            let metal = MetalPolicy(rawValue: metalRaw)
        else {
            throw ContractPackageError.invalidContractFile("invalid backend/metal in \(prefix)")
        }
        let gpuPrefix = "\(prefix).gpu_offload"
        let hasGPUOffload = parsed.hasChildren(under: gpuPrefix)
        let gpuOffload: GPUOffloadEnvelope? =
            hasGPUOffload
            ? try parseGPUOffload(parsed, prefix: gpuPrefix)
            : nil
        let stateReuseRaw = parsed.optionalString("\(prefix).state_reuse.value")
        let stateReuse = try stateReuseRaw.map(parseStateReuse)
        return RuntimeEnvelope(
            runtime: try requireString(parsed, "\(prefix).runtime"),
            runtimeVersion: try requireString(parsed, "\(prefix).runtime_version"),
            buildBinarySHA256: try parseBinaryDigests(
                parsed,
                prefix: "\(prefix).build.binary_sha256"
            ),
            backend: backend,
            metal: metal,
            gpuOffload: gpuOffload,
            loadMode: try requireString(parsed, "\(prefix).load_mode"),
            useExtraBufts: try requireBool(parsed, "\(prefix).use_extra_bufts"),
            kvUnified: try requireBool(parsed, "\(prefix).kv_unified"),
            flashAttnType: try requireString(parsed, "\(prefix).flash_attn_type"),
            lazyMode: try requireString(parsed, "\(prefix).lazy_mode"),
            sequencesPerDecode: try requireInt(parsed, "\(prefix).sequences_per_decode"),
            nRsSeq: try requireInt(parsed, "\(prefix).n_rs_seq"),
            nSeqMax: try optionalValidInt(parsed, "\(prefix).n_seq_max.value"),
            nCtx: try optionalValidInt(parsed, "\(prefix).n_ctx.value"),
            nBatch: try optionalValidInt(parsed, "\(prefix).n_batch.value"),
            nUbatch: try optionalValidInt(parsed, "\(prefix).n_ubatch.value"),
            nOutputsMax: try optionalValidInt(parsed, "\(prefix).n_outputs_max.value"),
            nThreads: try optionalValidInt(parsed, "\(prefix).n_threads.value"),
            stateReuse: stateReuse
        )
    }

    private static func parseStateReuse(_ raw: String) throws -> StateReuseMode {
        guard let mode = StateReuseMode(rawValue: raw) else {
            throw ContractPackageError.invalidContractFile("invalid state_reuse '\(raw)'")
        }
        return mode
    }

    private static func parseBinaryDigests(
        _ parsed: SimpleYAMLMapParser.Document,
        prefix: String
    ) throws -> [String: SHA256Digest?] {
        let children = parsed.directChildren(of: prefix)
        guard !children.isEmpty else {
            throw ContractPackageError.invalidContractFile("missing \(prefix) entries")
        }
        var result: [String: SHA256Digest?] = [:]
        for (slice, rawValue) in children {
            if rawValue.isNull {
                result.updateValue(nil, forKey: slice)
            } else {
                guard let digest = SHA256Digest(rawValue: rawValue.scalar) else {
                    throw ContractPackageError.invalidContractFile(
                        "invalid SHA-256 for \(prefix).\(slice)"
                    )
                }
                result[slice] = digest
            }
        }
        return result
    }

    private static func parseGPUOffload(
        _ parsed: SimpleYAMLMapParser.Document,
        prefix: String
    ) throws -> GPUOffloadEnvelope {
        GPUOffloadEnvelope(
            devices: parsed.optionalStringList("\(prefix).devices"),
            nGPULayers: try requireInt(parsed, "\(prefix).n_gpu_layers"),
            splitMode: try requireString(parsed, "\(prefix).split_mode"),
            mainGPU: try requireInt(parsed, "\(prefix).main_gpu"),
            offloadKQV: try requireBool(parsed, "\(prefix).offload_kqv"),
            opOffload: try requireBool(parsed, "\(prefix).op_offload")
        )
    }

    private static func requireString(
        _ parsed: SimpleYAMLMapParser.Document,
        _ key: String
    ) throws -> String {
        guard let value = parsed.optionalString(key) else {
            throw ContractPackageError.invalidContractFile("profiles.yaml missing '\(key)'")
        }
        return value
    }

    private static func requireInt(
        _ parsed: SimpleYAMLMapParser.Document,
        _ key: String
    ) throws -> Int {
        guard let value = parsed.optionalInt(key) else {
            throw ContractPackageError.invalidContractFile("profiles.yaml missing integer '\(key)'")
        }
        return value
    }

    private static func optionalValidInt(
        _ parsed: SimpleYAMLMapParser.Document,
        _ key: String
    ) throws -> Int? {
        guard let raw = parsed.optionalString(key) else { return nil }
        guard let value = Int(raw) else {
            throw ContractPackageError.invalidContractFile(
                "profiles.yaml invalid integer '\(raw)' for '\(key)'"
            )
        }
        return value
    }

    private static func optionalValidUInt64(
        _ parsed: SimpleYAMLMapParser.Document,
        _ key: String
    ) throws -> UInt64? {
        guard let raw = parsed.optionalString(key) else { return nil }
        guard let value = UInt64(raw) else {
            throw ContractPackageError.invalidContractFile(
                "profiles.yaml invalid unsigned integer '\(raw)' for '\(key)'"
            )
        }
        return value
    }

    private static func requireBool(
        _ parsed: SimpleYAMLMapParser.Document,
        _ key: String
    ) throws -> Bool {
        guard let value = parsed.optionalBool(key) else {
            throw ContractPackageError.invalidContractFile("profiles.yaml missing bool '\(key)'")
        }
        return value
    }
}

/// Minimal indentation-based YAML mapper for `contract/profiles.yaml` (no external deps).
enum SimpleYAMLMapParser {
    struct ScalarValue {
        let scalar: String
        var isNull: Bool {
            let lowered = scalar.lowercased()
            return scalar.isEmpty || lowered == "null" || lowered == "~"
        }
    }

    struct Document {
        let values: [String: ScalarValue]
        let lists: [String: [String]]

        func optionalString(_ path: String) -> String? {
            guard let entry = values[path], !entry.isNull else { return nil }
            return entry.scalar
        }

        func optionalInt(_ path: String) -> Int? {
            optionalString(path).flatMap(Int.init)
        }

        func uint64(_ path: String) -> UInt64? {
            optionalString(path).flatMap(UInt64.init)
        }

        func optionalBool(_ path: String) -> Bool? {
            guard let raw = optionalString(path)?.lowercased() else { return nil }
            if raw == "true" { return true }
            if raw == "false" { return false }
            return nil
        }

        func optionalStringList(_ path: String) -> [String]? {
            if let blockList = lists[path] {
                return blockList
            }
            guard let raw = optionalString(path) else { return nil }
            guard raw.hasPrefix("[") && raw.hasSuffix("]") else { return [raw] }
            let inner = raw.dropFirst().dropLast().trimmingCharacters(in: .whitespaces)
            if inner.isEmpty { return [] }
            return inner.split(separator: ",").map {
                unquote($0.trimmingCharacters(in: .whitespaces))
            }
        }

        func hasChildren(under prefix: String) -> Bool {
            let needle = prefix + "."
            return values.keys.contains { $0.hasPrefix(needle) }
                || lists.keys.contains { $0.hasPrefix(needle) }
        }

        func directChildren(of prefix: String) -> [(String, ScalarValue)] {
            let needle = prefix + "."
            return values.compactMap { key, val in
                guard key.hasPrefix(needle) else { return nil }
                let tail = String(key.dropFirst(needle.count))
                guard !tail.contains(".") else { return nil }
                return (tail, val)
            }.sorted { $0.0 < $1.0 }
        }
    }

    static func parse(_ yaml: String) -> Document {
        var values: [String: ScalarValue] = [:]
        var lists: [String: [String]] = [:]
        var stack: [(indent: Int, key: String)] = []
        var skipBlockIndent: Int?

        for rawLine in yaml.split(separator: "\n", omittingEmptySubsequences: false) {
            let cleaned = stripComment(String(rawLine))
            let trimmed = cleaned.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }
            let indent = cleaned.prefix { $0 == " " }.count
            if let skipIndent = skipBlockIndent {
                if indent > skipIndent { continue }
                skipBlockIndent = nil
            }
            if trimmed.hasPrefix("- ") {
                recordBlockSequenceItem(trimmed, indent: indent, stack: &stack, lists: &lists)
                continue
            }
            while let last = stack.last, indent <= last.indent { stack.removeLast() }
            guard let colon = trimmed.firstIndex(of: ":") else { continue }
            let key = unquote(trimmed[..<colon].trimmingCharacters(in: .whitespaces))
            let rawVal = trimmed[trimmed.index(after: colon)...]
                .trimmingCharacters(in: .whitespaces)
            let path = (stack.map(\.key) + [key]).joined(separator: ".")
            if rawVal == ">" || rawVal == ">-" || rawVal == "|" || rawVal == "|-" {
                skipBlockIndent = indent
            } else if rawVal.isEmpty {
                stack.append((indent, key))
            } else if rawVal.hasPrefix("{") && rawVal.hasSuffix("}") {
                recordFlowMapping(rawVal, prefix: path, into: &values)
            } else {
                values[path] = ScalarValue(scalar: unquote(rawVal))
            }
        }
        return Document(values: values, lists: lists)
    }

    private static func recordBlockSequenceItem(
        _ trimmed: String,
        indent: Int,
        stack: inout [(indent: Int, key: String)],
        lists: inout [String: [String]]
    ) {
        while let last = stack.last, indent < last.indent { stack.removeLast() }
        let item = String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces)
        if !item.contains(":"), !stack.isEmpty {
            let listPath = stack.map(\.key).joined(separator: ".")
            lists[listPath, default: []].append(unquote(item))
        }
    }

    private static func recordFlowMapping(
        _ raw: String,
        prefix: String,
        into values: inout [String: ScalarValue]
    ) {
        let inner = String(raw.dropFirst().dropLast())
        for segment in splitTopLevel(inner, separator: ",") {
            guard let colon = segment.firstIndex(of: ":") else { continue }
            let key = unquote(segment[..<colon].trimmingCharacters(in: .whitespaces))
            let val = segment[segment.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            let path = "\(prefix).\(key)"
            if val.hasPrefix("{") && val.hasSuffix("}") {
                recordFlowMapping(val, prefix: path, into: &values)
            } else {
                values[path] = ScalarValue(scalar: unquote(val))
            }
        }
    }

    private static func splitTopLevel(_ text: String, separator: Character) -> [String] {
        var result: [String] = []
        var current = ""
        var depth = 0
        var quote: Character?
        for char in text {
            if let activeQuote = quote {
                if char == activeQuote { quote = nil }
                current.append(char)
                continue
            }
            if char == "\"" || char == "'" {
                quote = char
                current.append(char)
            } else if char == "{" || char == "[" {
                depth += 1
                current.append(char)
            } else if char == "}" || char == "]" {
                depth = max(0, depth - 1)
                current.append(char)
            } else if char == separator && depth == 0 {
                result.append(current)
                current = ""
            } else {
                current.append(char)
            }
        }
        if !current.isEmpty { result.append(current) }
        return result
    }

    private static func stripComment(_ line: String) -> String {
        var quote: Character?
        var prev: Character?
        for (idx, char) in line.enumerated() {
            if let active = quote {
                if char == active { quote = nil }
            } else if isQuoteOpener(char, precededBy: prev) {
                quote = char
            } else if char == "#" && (prev == nil || prev == " " || prev == "\t") {
                return String(line.prefix(idx))
            }
            prev = char
        }
        return line
    }

    private static func isQuoteOpener(_ char: Character, precededBy prev: Character?) -> Bool {
        guard char == "\"" || char == "'" else { return false }
        guard let prev else { return true }
        return prev == " " || prev == "\t" || prev == ":" || prev == "," || prev == "["
            || prev == "{"
    }

    private static func unquote(_ value: String) -> String {
        guard value.count >= 2 else { return value }
        let isDouble = value.hasPrefix("\"") && value.hasSuffix("\"")
        let isSingle = value.hasPrefix("'") && value.hasSuffix("'")
        return (isDouble || isSingle) ? String(value.dropFirst().dropLast()) : value
    }
}
