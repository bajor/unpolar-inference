import CryptoKit
import DecisionContract
import Foundation
import ModelAdmission

enum ArtifactMetadataReader {
    private static let streamChunkSize = 64 * 1024
    private static let maxMetadataFileBytes = 16 * 1024 * 1024

    static func scanReleaseFiles(
        in releaseDir: URL,
        manifestFilename: String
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
        var digests: [String: BlobDigestSnapshot] = [:]
        var refused: [ArtifactRefusalReason] = []
        for case let fileURL as URL in enumerator {
            let values = try fileURL.resourceValues(
                forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .isDirectoryKey]
            )
            let rel = relativePath(of: fileURL, under: rootPath)
            if values.isSymbolicLink == true {
                refused.append(
                    .missingOrContradictingContractField(
                        field: "blobs",
                        detail: "symlink '\(rel)' is forbidden in release directory"
                    )
                )
                continue
            }
            if values.isDirectory == true || rel == manifestFilename || rel == "release.sig" {
                continue
            }
            guard values.isRegularFile == true else {
                refused.append(
                    .missingOrContradictingContractField(
                        field: "blobs",
                        detail: "non-regular file '\(rel)' is forbidden in release directory"
                    )
                )
                continue
            }
            digests[rel] = try streamDigest(of: fileURL)
        }
        return (digests, refused)
    }

    static func readBasalDescriptor(
        releaseDir: URL,
        profile: ProfileArtifactManifest
    ) -> BasalDirectoryDescriptor {
        let resolvedRoot = releaseDir.resolvingSymlinksInPath().standardizedFileURL
        let basalJSON = readJSONObject(releaseDir: resolvedRoot, relPath: profile.basalJSONPath)
        let calibrationJSON = readJSONObject(
            releaseDir: resolvedRoot,
            relPath: profile.calibrationPath
        )
        let tokenizerJSON = readJSONObject(
            releaseDir: resolvedRoot,
            relPath: profile.tokenizerPath
        )
        let readout = basalJSON?["readout"] as? [String: Any]
        let (counts, tokenIDs) = parseOptionCodes(from: tokenizerJSON)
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

    static func streamDigest(of fileURL: URL) throws -> BlobDigestSnapshot {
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
        let hex = hasher.finalize().map { byte in
            let text = String(byte, radix: 16)
            return text.count == 1 ? "0" + text : text
        }.joined()
        guard let digest = SHA256Digest(rawValue: hex) else {
            preconditionFailure("CryptoKit SHA256 produced invalid hex digest")
        }
        return BlobDigestSnapshot(bytes: totalBytes, sha256: digest)
    }

    private static func relativePath(of fileURL: URL, under rootPath: String) -> String {
        let full = fileURL.standardizedFileURL.path
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        return full.hasPrefix(prefix)
            ? String(full.dropFirst(prefix.count))
            : fileURL.lastPathComponent
    }

    private static func safeFileURL(releaseDir: URL, relPath: String) -> URL? {
        guard !relPath.isEmpty, !relPath.hasPrefix("/") else { return nil }
        let components = relPath.split(separator: "/")
        guard !components.contains("..") && !components.contains(".") else { return nil }
        let candidate = releaseDir.appendingPathComponent(relPath).standardizedFileURL
        let rootPrefix = releaseDir.standardizedFileURL.path + "/"
        guard candidate.path.hasPrefix(rootPrefix) else { return nil }
        let values = try? candidate.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey])
        guard values?.isSymbolicLink != true, values?.isRegularFile == true else { return nil }
        return candidate
    }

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

/// Reads `general.architecture` from a GGUF header without loading model weights.
private enum GGUFHeaderReader {
    private static let maxNestingDepth = 8
    private static let fixedScalarByteSizes: [UInt32: Int] = [
        0: 1, 1: 1, 7: 1,
        2: 2, 3: 2,
        4: 4, 5: 4, 6: 4,
        10: 8, 11: 8, 12: 8,
    ]

    static func readArchitecture(from url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 256 * 1024), header.count >= 24 else {
            return nil
        }
        guard header[0] == 0x47, header[1] == 0x47, header[2] == 0x55, header[3] == 0x46 else {
            return nil
        }
        var cursor = 4
        guard let version = readUInt32(header, at: &cursor), (2...3).contains(version),
            readUInt64(header, at: &cursor) != nil,
            let kvCount = readUInt64(header, at: &cursor)
        else { return nil }
        for _ in 0..<min(kvCount, 4096) {
            guard let key = readString(header, at: &cursor),
                let valueType = readUInt32(header, at: &cursor)
            else { return nil }
            if key == "general.architecture" && valueType == 8 {
                return readString(header, at: &cursor)
            }
            if !skipValue(header, type: valueType, at: &cursor, depth: 0) { return nil }
        }
        return nil
    }

    private static func readUInt32(_ data: Data, at cursor: inout Int) -> UInt32? {
        guard cursor + 4 <= data.count else { return nil }
        let value =
            UInt32(data[cursor])
            | (UInt32(data[cursor + 1]) << 8)
            | (UInt32(data[cursor + 2]) << 16)
            | (UInt32(data[cursor + 3]) << 24)
        cursor += 4
        return value
    }

    private static func readUInt64(_ data: Data, at cursor: inout Int) -> UInt64? {
        guard cursor + 8 <= data.count else { return nil }
        var value: UInt64 = 0
        for shift in 0..<8 {
            value |= UInt64(data[cursor + shift]) << UInt64(shift * 8)
        }
        cursor += 8
        return value
    }

    private static func readString(_ data: Data, at cursor: inout Int) -> String? {
        guard let rawLen = readUInt64(data, at: &cursor), rawLen <= 65_536 else { return nil }
        let length = Int(rawLen)
        guard cursor + length <= data.count else { return nil }
        let slice = data[cursor..<(cursor + length)]
        cursor += length
        return String(data: slice, encoding: .utf8)
    }

    private static func skipValue(
        _ data: Data,
        type: UInt32,
        at cursor: inout Int,
        depth: Int
    ) -> Bool {
        guard depth < maxNestingDepth else { return false }
        if let fixedSize = fixedScalarByteSizes[type] {
            guard cursor + fixedSize <= data.count else { return false }
            cursor += fixedSize
            return true
        }
        if type == 8 {
            return readString(data, at: &cursor) != nil
        }
        guard type == 9,
            let elemType = readUInt32(data, at: &cursor),
            let count = readUInt64(data, at: &cursor),
            count <= 65_536
        else { return false }
        for _ in 0..<count where !skipValue(data, type: elemType, at: &cursor, depth: depth + 1) {
            return false
        }
        return true
    }
}
