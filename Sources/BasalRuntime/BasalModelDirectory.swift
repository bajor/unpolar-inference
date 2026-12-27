import DecisionContract
import Foundation

import struct CryptoKit.SHA256

/// Calibration selection policy when loading a `BasalRuntime`.
public enum BasalCalibrationMode: Equatable, Hashable, Sendable {
    /// Load `CALIBRATION.gguf.json` (preferred) or `CALIBRATION.json` from the model directory.
    case directoryDefault
    /// Load an explicit calibration JSON file path.
    case file(String)
    /// Serve raw uncalibrated probabilities (`T = 1.0`, used by `basal-selfcheck`).
    case uncalibrated
}

/// Explicit tokenizer digest-binding policy for `BasalModelDirectory.load` (`TOK-01`, `068`).
public enum TokenizerBindingPolicy: Equatable, Hashable, Sendable {
    /// Enforce exact SHA-256 and byte length from a validated model tuple manifest.
    case bound(TokenizerDigestBinding)
    /// Unbound host harness mode (e.g. `decisions serve` against a manifest-less directory).
    case unboundHarness
}

/// Parsed metadata from a basal format-2 model directory (`basal.json`, template, tokenizer, calibration).
public struct BasalModelDirectory: Equatable, Sendable {
    public let modelName: String
    public let ggufPath: String
    public let tokenizerBinding: TokenizerDigestBinding
    public let tokenizerBindingPolicy: TokenizerBindingPolicy
    public let chatTemplate: Format2ChatTemplate
    public let specialTokenNames: [String]
    public let requiresNFCBeforeTokenize: Bool
    public let calibration: Format2Calibration

    public static func load(
        directoryPath: String,
        explicitGGUFPath: String? = nil,
        explicitTokenizerPath: String? = nil,
        tokenizerBindingPolicy: TokenizerBindingPolicy,
        calibrationMode: BasalCalibrationMode = .directoryDefault
    ) throws(BasalRuntimeError) -> BasalModelDirectory {
        let dirURL = URL(fileURLWithPath: directoryPath, isDirectory: true)
        let modelName = try parseBasalJSON(at: dirURL.appendingPathComponent("basal.json"))
        let ggufPath = try resolveGGUFPath(in: dirURL, explicit: explicitGGUFPath)
        let tokenizerURL =
            explicitTokenizerPath.map { URL(fileURLWithPath: $0) }
            ?? dirURL.appendingPathComponent("tokenizer.json")
        let (observedTokenizer, headerPrefix) = try verifyTokenizerAndCaptureHeader(
            at: tokenizerURL,
            policy: tokenizerBindingPolicy
        )
        let (bosToken, configSpecials) = try parseTokenizerConfig(
            at: dirURL.appendingPathComponent("tokenizer_config.json")
        )
        let templateText = try readUTF8Text(
            at: dirURL.appendingPathComponent("chat_template.jinja"),
            label: "chat_template.jinja"
        )
        let chatTemplate: Format2ChatTemplate
        do {
            chatTemplate = try Format2ChatTemplate.detect(
                fromJinjaTemplate: templateText,
                bosToken: bosToken
            )
        } catch {
            throw .promptError(error)
        }
        let (addedSpecials, requiresNFC) = try parseTokenizerHeaderBytes(headerPrefix)
        let combinedSpecials = Array(Set(configSpecials).union(addedSpecials)).sorted()
        guard combinedSpecials.contains("<|im_start|>"), combinedSpecials.contains("<|im_end|>")
        else {
            throw .invalidModelDirectory(
                "tokenizer metadata missing required chat-template special tokens "
                    + "(<|im_start|>, <|im_end|>); refusing to disable B2 neutralization"
            )
        }
        let calibration = try loadCalibration(in: dirURL, mode: calibrationMode)

        return BasalModelDirectory(
            modelName: modelName,
            ggufPath: ggufPath,
            tokenizerBinding: observedTokenizer,
            tokenizerBindingPolicy: tokenizerBindingPolicy,
            chatTemplate: chatTemplate,
            specialTokenNames: combinedSpecials,
            requiresNFCBeforeTokenize: requiresNFC,
            calibration: calibration
        )
    }

    /// Loads a model directory strictly bound to a manifest profile's digest-pinned tokenizer (`TOK-01`).
    public static func loadBound(
        releaseDirectory: URL,
        profile: ProfileArtifactManifest,
        blobs: [BlobEntry],
        calibrationMode: BasalCalibrationMode = .directoryDefault
    ) throws(BasalRuntimeError) -> BasalModelDirectory {
        for relPath in [profile.modelPath, profile.tokenizerPath, profile.basalJSONPath] {
            guard !relPath.isEmpty,
                !relPath.hasPrefix("/"),
                !relPath.split(separator: "/").contains("..")
            else {
                throw .invalidModelDirectory(
                    "profile '\(profile.profile)' contains unsafe path '\(relPath)'"
                )
            }
        }
        let matchingBlobs = blobs.filter { $0.path == profile.tokenizerPath }
        guard matchingBlobs.count == 1, let binding = profile.tokenizerBinding(from: blobs) else {
            throw .invalidModelDirectory(
                "profile '\(profile.profile)' tokenizer_path '\(profile.tokenizerPath)' "
                    + "must appear exactly once in blobs"
            )
        }
        let modelURL = releaseDirectory.appendingPathComponent(profile.modelPath)
        let tokenizerURL = releaseDirectory.appendingPathComponent(profile.tokenizerPath)
        let modelDir = releaseDirectory.appendingPathComponent(profile.basalJSONPath)
            .deletingLastPathComponent()
        return try load(
            directoryPath: modelDir.path,
            explicitGGUFPath: modelURL.path,
            explicitTokenizerPath: tokenizerURL.path,
            tokenizerBindingPolicy: .bound(binding),
            calibrationMode: calibrationMode
        )
    }

    /// Streams SHA-256 of `url` in 64 KiB chunks while capturing the leading 256 KiB header from
    /// the same open file descriptor (zero TOCTOU window and zero full-file RAM spike).
    private static func verifyTokenizerAndCaptureHeader(
        at url: URL,
        policy: TokenizerBindingPolicy
    ) throws(BasalRuntimeError) -> (TokenizerDigestBinding, Data) {
        let (snapshot, headerPrefix) = try streamDigestAndHeaderPrefix(at: url, maxHeader: 262_144)
        switch policy {
        case .bound(let expected):
            if snapshot.sha256 != expected.sha256 || snapshot.bytes != expected.bytes {
                throw .tokenizerDigestMismatch(
                    path: expected.path,
                    expectedSHA256: expected.sha256,
                    expectedBytes: expected.bytes,
                    actualSHA256: snapshot.sha256,
                    actualBytes: snapshot.bytes
                )
            }
            return (expected, headerPrefix)
        case .unboundHarness:
            return (
                TokenizerDigestBinding(
                    path: url.path,
                    bytes: snapshot.bytes,
                    sha256: snapshot.sha256
                ),
                headerPrefix
            )
        }
    }

    private static func streamDigestAndHeaderPrefix(
        at url: URL,
        maxHeader: Int
    ) throws(BasalRuntimeError) -> (BlobDigestSnapshot, Data) {
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            var hasher = SHA256()
            var totalBytes: UInt64 = 0
            var prefix = Data()
            prefix.reserveCapacity(min(maxHeader, 65_536))
            while true {
                let chunk = try handle.read(upToCount: 64 * 1024) ?? Data()
                if chunk.isEmpty { break }
                hasher.update(data: chunk)
                totalBytes += UInt64(chunk.count)
                if prefix.count < maxHeader {
                    let take = min(chunk.count, maxHeader - prefix.count)
                    prefix.append(chunk.prefix(take))
                }
            }
            guard let digest = Qwen35BPETokenizer.formatSHA256Hex(hasher.finalize()) else {
                preconditionFailure("CryptoKit SHA256 produced invalid hex")
            }
            return (BlobDigestSnapshot(bytes: totalBytes, sha256: digest), trimUTF8Tail(prefix))
        } catch {
            throw .invalidModelDirectory(
                "failed hashing tokenizer '\(url.lastPathComponent)': \(error.localizedDescription)"
            )
        }
    }

    private static func trimUTF8Tail(_ chunk: Data) -> Data {
        var end = chunk.count
        while end > 0 && (chunk[end - 1] & 0b1100_0000) == 0b1000_0000 {
            end -= 1
        }
        if end > 0 && (chunk[end - 1] & 0b1000_0000) != 0 {
            end -= 1
        }
        return chunk.prefix(end)
    }

    private static func parseBasalJSON(at url: URL) throws(BasalRuntimeError) -> String {
        let data = try readFileData(at: url, label: "basal.json")
        let root: OrderedJSONValue
        do {
            root = try OrderedJSONValue.parse(data)
        } catch {
            throw .invalidModelDirectory("basal.json: \(error.description)")
        }
        let reqFmt = BasalDirectoryDescriptor.requiredPromptFormat
        guard let prompt = root.field("prompt")?.intValue, prompt == reqFmt else {
            throw .invalidModelDirectory("basal.json must declare \"prompt\": 2")
        }
        guard let readout = root.field("readout"),
            readout.field("kind")?.stringValue == BasalDirectoryDescriptor.requiredReadoutKind,
            readout.field("codes")?.intValue == BasalDirectoryDescriptor.requiredOptionCodeCount,
            readout.field("prefill")?.stringValue == BasalDirectoryDescriptor.requiredReadoutPrefill
        else {
            throw .invalidModelDirectory("basal.json readout does not match format-2 contract")
        }
        return root.field("name")?.stringValue ?? "basal-format2"
    }

    private static func resolveGGUFPath(
        in dirURL: URL,
        explicit: String?
    ) throws(BasalRuntimeError) -> String {
        if let explicit, !explicit.isEmpty {
            guard FileManager.default.fileExists(atPath: explicit) else {
                throw .invalidModelDirectory("GGUF file not found at '\(explicit)'")
            }
            return explicit
        }
        let entries: [String]
        do {
            entries = try FileManager.default.contentsOfDirectory(atPath: dirURL.path)
        } catch {
            throw .invalidModelDirectory(
                "failed listing '\(dirURL.path)': \(error.localizedDescription)"
            )
        }
        let ggufs = entries.filter { $0.lowercased().hasSuffix(".gguf") }.sorted()
        guard let first = ggufs.first else {
            throw .invalidModelDirectory("no .gguf file found in '\(dirURL.path)'; pass --gguf")
        }
        return dirURL.appendingPathComponent(first).path
    }

    private static let singleSpecialConfigKeys = [
        "bos_token", "eos_token", "unk_token", "pad_token", "sep_token", "cls_token",
        "mask_token", "audio_bos_token", "audio_eos_token", "audio_token",
        "image_token", "video_token", "vision_bos_token", "vision_eos_token",
    ]
}

extension BasalModelDirectory {
    private static func parseTokenizerConfig(
        at url: URL
    ) throws(BasalRuntimeError) -> (bosToken: String?, specialNames: [String]) {
        let data = try readFileData(at: url, label: "tokenizer_config.json")
        let root: OrderedJSONValue
        do {
            root = try OrderedJSONValue.parse(data)
        } catch {
            throw .invalidModelDirectory("tokenizer_config.json: \(error.description)")
        }
        let bos = extractTokenContent(root.field("bos_token"))
        var specials = Set(
            singleSpecialConfigKeys.compactMap { extractTokenContent(root.field($0)) })
        collectConfigSpecials(from: root, into: &specials)
        return (bos, specials.sorted())
    }

    private static func collectConfigSpecials(
        from root: OrderedJSONValue,
        into specials: inout Set<String>
    ) {
        if let additional = root.field("additional_special_tokens")?.arrayElements {
            for token in additional.compactMap(extractTokenContent) { specials.insert(token) }
        }
        if let modelSpecific = root.field("model_specific_special_tokens")?.objectEntries {
            for (_, item) in modelSpecific {
                if let token = extractTokenContent(item) { specials.insert(token) }
            }
        }
        if let decoder = root.field("added_tokens_decoder")?.objectEntries {
            for (_, entry) in decoder where entry.field("special") == .bool(true) {
                if let content = entry.field("content")?.stringValue { specials.insert(content) }
            }
        }
    }

    private static func extractTokenContent(_ value: OrderedJSONValue?) -> String? {
        value?.stringValue ?? value?.field("content")?.stringValue
    }

    /// Reads only the leading metadata header (`added_tokens` and `normalizer`) of `tokenizer.json`
    /// without deserializing the full ~20 MB vocabulary table (`M-2026-11-26` RAM guard).
    public static func readTokenizerHeaderMetadata(
        at url: URL
    ) throws(BasalRuntimeError) -> (specialNames: [String], requiresNFC: Bool) {
        let headerBytes = try readBoundedPrefix(at: url, maxBytes: 262_144)
        return try parseTokenizerHeaderBytes(headerBytes)
    }

    private static func parseTokenizerHeaderBytes(
        _ headerBytes: Data
    ) throws(BasalRuntimeError) -> (specialNames: [String], requiresNFC: Bool) {
        guard let headText = String(data: headerBytes, encoding: .utf8) else {
            throw .invalidModelDirectory("tokenizer.json header is not valid UTF-8")
        }
        let specials = try extractSpecialAddedTokens(in: headText)
        let requiresNFC = try extractNormalizerRequiresNFC(in: headText)
        return (specials.sorted(), requiresNFC)
    }

    private static func extractSpecialAddedTokens(
        in headText: String
    ) throws(BasalRuntimeError) -> [String] {
        guard let addedSlice = extractBalancedJSONValue(in: headText, afterKey: "\"added_tokens\"")
        else {
            throw .invalidModelDirectory("tokenizer.json missing parseable 'added_tokens' header")
        }
        let parsed: OrderedJSONValue
        do {
            parsed = try OrderedJSONValue.parse(addedSlice)
        } catch {
            throw .invalidModelDirectory("tokenizer.json invalid 'added_tokens': \(error)")
        }
        guard let items = parsed.arrayElements else {
            throw .invalidModelDirectory("tokenizer.json 'added_tokens' must be a JSON array")
        }
        return items.compactMap { item -> String? in
            guard item.field("special") == .bool(true) else { return nil }
            return item.field("content")?.stringValue
        }
    }

    private static func extractNormalizerRequiresNFC(
        in headText: String
    ) throws(BasalRuntimeError) -> Bool {
        guard let rawValue = extractJSONValueOrNull(in: headText, afterKey: "\"normalizer\"") else {
            throw .invalidModelDirectory("tokenizer.json missing parseable 'normalizer' header")
        }
        if rawValue == "null" {
            return false
        }
        let parsed: OrderedJSONValue
        do {
            parsed = try OrderedJSONValue.parse(rawValue)
        } catch {
            throw .invalidModelDirectory("tokenizer.json invalid 'normalizer': \(error)")
        }
        return parsed.field("type")?.stringValue == "NFC"
    }

    private static func extractJSONValueOrNull(in text: String, afterKey key: String) -> String? {
        guard let keyRange = text.range(of: key),
            let colonIdx = text[keyRange.upperBound...].firstIndex(of: ":")
        else {
            return nil
        }
        var idx = text.index(after: colonIdx)
        while idx < text.endIndex && text[idx].isWhitespace {
            idx = text.index(after: idx)
        }
        guard idx < text.endIndex else { return nil }
        if text[idx...].hasPrefix("null") {
            return "null"
        }
        return extractBalancedJSONValue(in: text, afterKey: key)
    }

    private static func readBoundedPrefix(
        at url: URL,
        maxBytes: Int
    ) throws(BasalRuntimeError) -> Data {
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            let chunk = try handle.read(upToCount: maxBytes) ?? Data()
            var end = chunk.count
            while end > 0 && (chunk[end - 1] & 0b1100_0000) == 0b1000_0000 {
                end -= 1
            }
            if end > 0 && (chunk[end - 1] & 0b1000_0000) != 0 {
                end -= 1
            }
            return chunk.prefix(end)
        } catch {
            throw .invalidModelDirectory(
                "failed reading tokenizer.json: \(error.localizedDescription)"
            )
        }
    }

    private static func extractBalancedJSONValue(in text: String, afterKey key: String) -> String? {
        guard let keyRange = text.range(of: key),
            let colonIdx = text[keyRange.upperBound...].firstIndex(of: ":")
        else {
            return nil
        }
        var idx = text.index(after: colonIdx)
        while idx < text.endIndex && text[idx].isWhitespace {
            idx = text.index(after: idx)
        }
        guard idx < text.endIndex else { return nil }
        let opener = text[idx]
        guard opener == "[" || opener == "{" else { return nil }
        let closer: Character = opener == "[" ? "]" : "}"
        return scanBalancedSlice(in: text, from: idx, opener: opener, closer: closer)
    }

    private static func scanBalancedSlice(
        in text: String,
        from start: String.Index,
        opener: Character,
        closer: Character
    ) -> String? {
        var depth = 0
        var inString = false
        var escaped = false
        var cursor = start
        while cursor < text.endIndex {
            let char = text[cursor]
            if inString {
                escaped = escaped ? false : (char == "\\")
                if !escaped && char == "\"" { inString = false }
            } else if char == "\"" {
                inString = true
            } else if char == opener {
                depth += 1
            } else if char == closer {
                depth -= 1
                if depth == 0 { return String(text[start...cursor]) }
            }
            cursor = text.index(after: cursor)
        }
        return nil
    }

    private static func loadCalibration(
        in dirURL: URL,
        mode: BasalCalibrationMode
    ) throws(BasalRuntimeError) -> Format2Calibration {
        switch mode {
        case .uncalibrated:
            return .uncalibrated
        case .file(let path):
            return try parseCalibrationFile(at: URL(fileURLWithPath: path), label: path)
        case .directoryDefault:
            let candidates = [
                dirURL.appendingPathComponent("CALIBRATION.gguf.json"),
                dirURL.appendingPathComponent("CALIBRATION.json"),
            ]
            for url in candidates where FileManager.default.fileExists(atPath: url.path) {
                return try parseCalibrationFile(at: url, label: url.lastPathComponent)
            }
            return .uncalibrated
        }
    }

    private static func parseCalibrationFile(
        at url: URL,
        label: String
    ) throws(BasalRuntimeError) -> Format2Calibration {
        let data = try readFileData(at: url, label: label)
        do {
            return try Format2Calibration.parse(jsonData: data)
        } catch {
            throw .calibrationError(error)
        }
    }

    private static func readFileData(at url: URL, label: String) throws(BasalRuntimeError) -> Data {
        do {
            return try Data(contentsOf: url)
        } catch {
            throw .invalidModelDirectory("failed reading \(label): \(error.localizedDescription)")
        }
    }

    private static func readUTF8Text(
        at url: URL,
        label: String
    ) throws(BasalRuntimeError) -> String {
        let data = try readFileData(at: url, label: label)
        guard let text = String(data: data, encoding: .utf8) else {
            throw .invalidModelDirectory("\(label) is not valid UTF-8")
        }
        return text
    }
}
