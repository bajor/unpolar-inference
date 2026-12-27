import CryptoKit
import DecisionContract
import Foundation
import ModelAdmission

package enum ArtifactMetadataReader {
    private static let streamChunkSize = 64 * 1024
    // Full basal-omni-pico/tokenizer.json is ~19.06 MiB; keep a bounded 64 MiB cap.
    private static let maxMetadataFileBytes = 64 * 1024 * 1024

    package static func scanReleaseFiles(
        in releaseDir: URL,
        manifestFilename: String,
        ignoredRelativePaths: Set<String> = []
    ) throws -> (digests: [String: BlobDigestSnapshot], refused: [ArtifactRefusalReason]) {
        let resolvedRoot = releaseDir.resolvingSymlinksInPath().standardizedFileURL
        let rootPath = resolvedRoot.path
        guard
            let enumerator = FileManager.default.enumerator(
                at: resolvedRoot,
                includingPropertiesForKeys: [
                    .isRegularFileKey, .isSymbolicLinkKey, .isDirectoryKey,
                ]
            )
        else {
            throw NSError(
                domain: "decisions.check",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Failed to enumerate release directory"]
            )
        }
        let context = ScanContext(
            rootPath: rootPath,
            manifestFilename: manifestFilename,
            ignoredRelativePaths: ignoredRelativePaths
        )
        var digests: [String: BlobDigestSnapshot] = [:]
        var refused: [ArtifactRefusalReason] = []
        for case let fileURL as URL in enumerator {
            try inspectEnumeratedEntry(
                fileURL: fileURL,
                enumerator: enumerator,
                context: context,
                digests: &digests,
                refused: &refused
            )
        }
        return (digests, refused)
    }

    private struct ScanContext {
        let rootPath: String
        let manifestFilename: String
        let ignoredRelativePaths: Set<String>
    }

    private static func inspectEnumeratedEntry(
        fileURL: URL,
        enumerator: FileManager.DirectoryEnumerator,
        context: ScanContext,
        digests: inout [String: BlobDigestSnapshot],
        refused: inout [ArtifactRefusalReason]
    ) throws {
        let values = try fileURL.resourceValues(
            forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .isDirectoryKey]
        )
        let rel = relativePath(of: fileURL, under: context.rootPath)
        if isIgnoredRelativePath(rel, ignored: context.ignoredRelativePaths) {
            if values.isDirectory == true { enumerator.skipDescendants() }
            return
        }
        if values.isSymbolicLink == true {
            refused.append(
                .missingOrContradictingContractField(
                    field: "blobs",
                    detail: "symlink '\(rel)' is forbidden in release directory"
                )
            )
            return
        }
        if values.isDirectory == true || rel == context.manifestFilename || rel == "release.sig" {
            return
        }
        guard values.isRegularFile == true else {
            refused.append(
                .missingOrContradictingContractField(
                    field: "blobs",
                    detail: "non-regular file '\(rel)' is forbidden in release directory"
                )
            )
            return
        }
        digests[rel] = try streamDigest(of: fileURL)
    }

    package static func readBasalDescriptor(
        releaseDir: URL,
        profile: ProfileArtifactManifest,
        optionCodeReader: (
            (URL, ProfileArtifactManifest) -> (counts: [String: Int], tokenIDs: [String: Int])
        )? = nil
    ) -> BasalDirectoryDescriptor {
        let resolvedRoot = releaseDir.resolvingSymlinksInPath().standardizedFileURL
        let basalJSON = readJSONObject(releaseDir: resolvedRoot, relPath: profile.basalJSONPath)
        let calibrationJSON = readJSONObject(
            releaseDir: resolvedRoot,
            relPath: profile.calibrationPath
        )
        let readout = basalJSON?["readout"] as? [String: Any]
        let (counts, tokenIDs): ([String: Int], [String: Int])
        if let optionCodeReader {
            (counts, tokenIDs) = optionCodeReader(resolvedRoot, profile)
        } else {
            let tokenizerJSON = readJSONObject(
                releaseDir: resolvedRoot,
                relPath: profile.tokenizerPath
            )
            (counts, tokenIDs) = parseOptionCodes(from: tokenizerJSON)
        }
        let modelURL = safeFileURL(releaseDir: resolvedRoot, relPath: profile.modelPath)
        let ggufArch = modelURL.flatMap(GGUFHeaderReader.readArchitecture)
        let fallbackArch =
            (basalJSON?["architecture"] as? String)
            ?? (basalJSON?["model_architecture"] as? String)

        return BasalDirectoryDescriptor(
            promptFormat: StrictJSON.int(basalJSON?["prompt"]),
            readoutKind: readout?["kind"] as? String,
            readoutCodeCount: StrictJSON.int(readout?["codes"]),
            readoutPrefill: readout?["prefill"] as? String,
            calibrationPromptFormat: StrictJSON.int(calibrationJSON?["prompt"]),
            calibrationTemperaturePerPrim: parseDoubleMap(
                calibrationJSON?["temperature_per_prim"]
            ),
            calibrationTemperaturePerBucket: parseNestedDoubleMap(
                calibrationJSON?["temperature_per_bucket"]
            ),
            optionCodeTokenCounts: counts,
            optionCodeTokenIDs: tokenIDs,
            declaredCategoryHead: extractForbiddenNonEmptyField(basalJSON?["category_head"]),
            bakedQuestions: extractForbiddenQuestions(basalJSON?["questions"]),
            ownPromptText: extractForbiddenNonEmptyField(basalJSON?["prompt_text"]),
            modelArchitecture: ggufArch ?? fallbackArch
        )
    }

    package static func streamDigest(of fileURL: URL) throws -> BlobDigestSnapshot {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        var totalBytes: UInt64 = 0
        while true {
            let chunk = try handle.read(upToCount: streamChunkSize) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
            totalBytes += UInt64(chunk.count)
        }
        guard let digest = SHA256Digest.fromBytes(hasher.finalize()) else {
            preconditionFailure("CryptoKit SHA256 produced invalid hex digest")
        }
        return BlobDigestSnapshot(bytes: totalBytes, sha256: digest)
    }

    private static func isIgnoredRelativePath(_ rel: String, ignored: Set<String>) -> Bool {
        if ignored.contains(rel) { return true }
        return ignored.contains { entry in
            let prefix = entry.hasSuffix("/") ? entry : entry + "/"
            return rel.hasPrefix(prefix)
        }
    }

    private static func relativePath(of fileURL: URL, under rootPath: String) -> String {
        let full = fileURL.standardizedFileURL.path
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        return full.hasPrefix(prefix)
            ? String(full.dropFirst(prefix.count))
            : fileURL.lastPathComponent
    }

    package static func safeFileURL(releaseDir: URL, relPath: String) -> URL? {
        guard !relPath.isEmpty, !relPath.hasPrefix("/") else { return nil }
        let components = relPath.split(separator: "/")
        guard !components.contains("..") && !components.contains(".") else { return nil }
        let resolvedRoot = releaseDir.resolvingSymlinksInPath().standardizedFileURL
        let rootPrefix =
            resolvedRoot.path.hasSuffix("/") ? resolvedRoot.path : resolvedRoot.path + "/"
        let candidate = resolvedRoot.appendingPathComponent(relPath).standardizedFileURL
        guard candidate.path.hasPrefix(rootPrefix) else { return nil }
        let values = try? candidate.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey])
        guard values?.isSymbolicLink != true, values?.isRegularFile == true else { return nil }
        let resolvedCandidate = candidate.resolvingSymlinksInPath().standardizedFileURL
        guard resolvedCandidate.path.hasPrefix(rootPrefix) else { return nil }
        return resolvedCandidate
    }
}

extension ArtifactMetadataReader {
    private static func readJSONObject(releaseDir: URL, relPath: String) -> [String: Any]? {
        guard let url = safeFileURL(releaseDir: releaseDir, relPath: relPath) else { return nil }
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? Int.max
        guard size <= maxMetadataFileBytes, let data = try? Data(contentsOf: url) else {
            return nil
        }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private static func parseOptionCodes(
        from tokenizerJSON: [String: Any]?
    ) -> (counts: [String: Int], tokenIDs: [String: Int]) {
        guard let tokenizerJSON else { return ([:], [:]) }
        if let rawExplicit = tokenizerJSON["option_code_tokens"] {
            return parseExplicitOptionCodes(rawExplicit)
        }
        let vocab = collectTokenizerVocab(from: tokenizerJSON)
        var counts: [String: Int] = [:]
        var tokenIDs: [String: Int] = [:]
        for code in BasalDirectoryDescriptor.minimumRequiredOptionCodes {
            if let tokenID = vocab[code] {
                counts[code] = 1
                tokenIDs[code] = tokenID
            }
        }
        return (counts, tokenIDs)
    }

    private static func parseExplicitOptionCodes(
        _ rawExplicit: Any
    ) -> (counts: [String: Int], tokenIDs: [String: Int]) {
        guard let explicit = rawExplicit as? [String: [Any]] else {
            return (["A": 0], [:])
        }
        var counts: [String: Int] = [:]
        var tokenIDs: [String: Int] = [:]
        for (code, rawIDs) in explicit {
            let parsedIDs = rawIDs.compactMap(StrictJSON.int)
            guard parsedIDs.count == rawIDs.count else {
                counts[code] = 0
                continue
            }
            counts[code] = parsedIDs.count
            if let first = parsedIDs.first {
                tokenIDs[code] = first
            }
        }
        return (counts, tokenIDs)
    }

    private static func collectTokenizerVocab(from tokenizerJSON: [String: Any]) -> [String: Int] {
        var vocab: [String: Int] = [:]
        let model = tokenizerJSON["model"] as? [String: Any]
        if let rawVocab = model?["vocab"] as? [String: Any] {
            for (token, rawID) in rawVocab {
                if let intID = StrictJSON.int(rawID) { vocab[token] = intID }
            }
        }
        if let added = tokenizerJSON["added_tokens"] as? [[String: Any]] {
            for entry in added {
                guard let content = entry["content"] as? String,
                    let intID = StrictJSON.int(entry["id"])
                else { continue }
                vocab[content] = intID
            }
        }
        return vocab
    }

    private static func extractForbiddenNonEmptyField(_ raw: Any?) -> String? {
        guard let raw, !(raw is NSNull) else { return nil }
        if let text = raw as? String {
            return text.isEmpty ? nil : text
        }
        if let num = raw as? NSNumber, StrictJSON.isBool(num) {
            return num.boolValue ? "true" : nil
        }
        return "<structured-value>"
    }

    private static func extractForbiddenQuestions(_ raw: Any?) -> [String] {
        guard let raw, !(raw is NSNull) else { return [] }
        if let array = raw as? [Any] {
            return array.isEmpty ? [] : array.map { ($0 as? String) ?? "<structured-question>" }
        }
        if let num = raw as? NSNumber, StrictJSON.isBool(num), !num.boolValue {
            return []
        }
        return ["<non-array-questions>"]
    }

    private static func parseDoubleMap(_ raw: Any?) -> [String: Double] {
        guard let raw else { return [:] }
        guard let dict = raw as? [String: Any] else {
            return ["<invalid>": Double.nan]
        }
        var result: [String: Double] = [:]
        for (key, value) in dict {
            if let num = value as? NSNumber, !StrictJSON.isBool(num) {
                result[key] = num.doubleValue
            } else {
                result[key] = Double.nan
            }
        }
        return result
    }

    private static func parseNestedDoubleMap(_ raw: Any?) -> [String: [String: Double]] {
        guard let raw, !(raw is NSNull) else { return [:] }
        guard let outer = raw as? [String: Any] else {
            return ["<invalid>": ["<invalid>": Double.nan]]
        }
        var result: [String: [String: Double]] = [:]
        for (key, value) in outer {
            result[key] = parseDoubleMap(value)
        }
        return result
    }
}

/// Streams `general.architecture` from a GGUF header without loading model weights.
private enum GGUFHeaderReader {
    private static let maxNestingDepth = 8
    private static let maxHeaderBytes: UInt64 = 64 * 1024 * 1024
    private static let maxKVCount: UInt64 = 65_536
    private static let maxStringBytes: UInt64 = 16 * 1024 * 1024
    private static let maxArrayCount: UInt64 = 1_048_576
    private static let chunkBytes = 64 * 1024
    private static let fixedScalarByteSizes: [UInt32: UInt64] = [
        0: 1, 1: 1, 7: 1,
        2: 2, 3: 2,
        4: 4, 5: 4, 6: 4,
        10: 8, 11: 8, 12: 8,
    ]

    static func readArchitecture(from url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var reader = BufferedReader(handle: handle, maxBytes: maxHeaderBytes)
        guard let magic = reader.readBytes(count: 4),
            magic == Data([0x47, 0x47, 0x55, 0x46]),
            let version = reader.readUInt32(), (2...3).contains(version),
            reader.readUInt64() != nil,
            let kvCount = reader.readUInt64()
        else { return nil }
        for _ in 0..<min(kvCount, maxKVCount) {
            guard let key = reader.readString(maxLength: maxStringBytes),
                let valueType = reader.readUInt32()
            else { return nil }
            if key == "general.architecture" && valueType == 8 {
                return reader.readString(maxLength: maxStringBytes)
            }
            if !skipValue(&reader, type: valueType, depth: 0) { return nil }
        }
        return nil
    }

    private static func skipValue(
        _ reader: inout BufferedReader,
        type: UInt32,
        depth: Int
    ) -> Bool {
        guard depth < maxNestingDepth else { return false }
        if let fixedSize = fixedScalarByteSizes[type] {
            return reader.skipBytes(count: fixedSize)
        }
        if type == 8 {
            guard let length = reader.readUInt64(), length <= maxStringBytes else { return false }
            return reader.skipBytes(count: length)
        }
        guard type == 9,
            let elemType = reader.readUInt32(),
            let count = reader.readUInt64(),
            count <= maxArrayCount
        else { return false }
        if let elemSize = fixedScalarByteSizes[elemType] {
            let (total, overflow) = count.multipliedReportingOverflow(by: elemSize)
            return !overflow && reader.skipBytes(count: total)
        }
        for _ in 0..<count where !skipValue(&reader, type: elemType, depth: depth + 1) {
            return false
        }
        return true
    }

    private struct BufferedReader {
        let handle: FileHandle
        let maxBytes: UInt64
        private var buffer = Data()
        private var cursor = 0
        private var totalConsumed: UInt64 = 0

        init(handle: FileHandle, maxBytes: UInt64) {
            self.handle = handle
            self.maxBytes = maxBytes
        }

        mutating func readUInt32() -> UInt32? {
            guard let bytes = readBytes(count: 4) else { return nil }
            let start = bytes.startIndex
            return UInt32(bytes[start])
                | (UInt32(bytes[start + 1]) << 8)
                | (UInt32(bytes[start + 2]) << 16)
                | (UInt32(bytes[start + 3]) << 24)
        }

        mutating func readUInt64() -> UInt64? {
            guard let bytes = readBytes(count: 8) else { return nil }
            let start = bytes.startIndex
            var value: UInt64 = 0
            for shift in 0..<8 {
                value |= UInt64(bytes[start + shift]) << UInt64(shift * 8)
            }
            return value
        }

        mutating func readString(maxLength: UInt64) -> String? {
            guard let rawLen = readUInt64(), rawLen <= maxLength,
                let bytes = readBytes(count: Int(rawLen))
            else { return nil }
            return String(data: bytes, encoding: .utf8)
        }

        mutating func readBytes(count: Int) -> Data? {
            guard count >= 0, reserveConsumed(UInt64(count)) else { return nil }
            if count == 0 { return Data() }
            if ensureBuffered(count: count) {
                let start = buffer.startIndex + cursor
                let slice = buffer[start..<(start + count)]
                cursor += count
                return Data(slice)
            }
            var out = Data()
            out.reserveCapacity(min(count, chunkBytes))
            let available = buffer.count - cursor
            if available > 0 {
                let start = buffer.startIndex + cursor
                out.append(buffer[start..<buffer.endIndex])
                buffer.removeAll(keepingCapacity: true)
                cursor = 0
            }
            while out.count < count {
                let remaining = count - out.count
                guard let chunk = try? handle.read(upToCount: min(remaining, chunkBytes)),
                    !chunk.isEmpty
                else { return nil }
                out.append(chunk)
            }
            return out
        }

        mutating func skipBytes(count: UInt64) -> Bool {
            guard reserveConsumed(count) else { return false }
            let buffered = UInt64(buffer.count - cursor)
            if count <= buffered {
                cursor += Int(count)
                return true
            }
            let remainingToSeek = count - buffered
            buffer.removeAll(keepingCapacity: true)
            cursor = 0
            guard let currentOffset = try? handle.offset() else { return false }
            let (targetOffset, overflow) = currentOffset.addingReportingOverflow(remainingToSeek)
            guard !overflow else { return false }
            do {
                try handle.seek(toOffset: targetOffset)
                return true
            } catch {
                return false
            }
        }

        private mutating func reserveConsumed(_ count: UInt64) -> Bool {
            let (nextTotal, overflow) = totalConsumed.addingReportingOverflow(count)
            guard !overflow, nextTotal <= maxBytes else { return false }
            totalConsumed = nextTotal
            return true
        }

        private mutating func ensureBuffered(count: Int) -> Bool {
            if buffer.count - cursor >= count { return true }
            if count > chunkBytes { return false }
            if cursor > 0 {
                let start = buffer.startIndex + cursor
                buffer = Data(buffer[start..<buffer.endIndex])
                cursor = 0
            }
            while buffer.count < count {
                guard let chunk = try? handle.read(upToCount: chunkBytes), !chunk.isEmpty else {
                    return false
                }
                buffer.append(chunk)
            }
            return true
        }
    }
}
