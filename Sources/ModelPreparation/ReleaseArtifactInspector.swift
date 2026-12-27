import BasalRuntime
import CryptoKit
import DecisionContract
import Foundation
import ModelAdmission

/// Read-only streaming inspector computing blob digests and basal metadata without copying weights.
enum ReleaseArtifactInspector {
    private static let streamChunkSize = 64 * 1024
    private static let maxSmallJSONBytes = 1_048_576

    static func inspect(
        releaseDirectory: URL,
        manifest: ReleaseArtifactManifest,
        targetProfile: ModelProfileKind
    ) throws(ModelPreparationError) -> ArtifactInspectionInput {
        let resolvedRoot = releaseDirectory.resolvingSymlinksInPath().standardizedFileURL
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolvedRoot.path, isDirectory: &isDir),
            isDir.boolValue
        else {
            throw .invalidReleaseDirectory(
                "release directory does not exist: '\(resolvedRoot.path)'"
            )
        }

        let targetManifest = manifest.profiles.first { $0.profile == targetProfile.rawValue }
        let candidatePaths = collectInspectionPaths(manifest: manifest, profile: targetManifest)
        let digests = hashCandidatePaths(candidatePaths, under: resolvedRoot)
        let basalMetadata =
            targetManifest.map {
                readBasalDescriptor(releaseDir: resolvedRoot, profile: $0, digests: digests)
            }
            ?? BasalDirectoryDescriptor(
                promptFormat: nil,
                readoutKind: nil,
                readoutCodeCount: nil,
                readoutPrefill: nil,
                calibrationPromptFormat: nil,
                calibrationTemperaturePerPrim: [:],
                optionCodeTokenCounts: [:],
                optionCodeTokenIDs: [:]
            )
        return ArtifactInspectionInput(
            manifest: manifest,
            targetProfile: targetProfile,
            fileDigests: digests,
            basalMetadata: basalMetadata
        )
    }

    private static func collectInspectionPaths(
        manifest: ReleaseArtifactManifest,
        profile: ProfileArtifactManifest?
    ) -> [String] {
        var paths = Set(manifest.blobs.map(\.path))
        if let profile {
            for (_, relPath) in profile.referencedPaths {
                paths.insert(relPath)
            }
        }
        return paths.sorted()
    }

    private static func hashCandidatePaths(
        _ paths: [String],
        under resolvedRoot: URL
    ) -> [String: BlobDigestSnapshot] {
        var digests: [String: BlobDigestSnapshot] = [:]
        for relPath in paths {
            guard let fileURL = safeRegularFileURL(root: resolvedRoot, relPath: relPath),
                let snapshot = streamDigest(of: fileURL)
            else {
                continue
            }
            digests[relPath] = snapshot
        }
        return digests
    }

    private static func readBasalDescriptor(
        releaseDir: URL,
        profile: ProfileArtifactManifest,
        digests: [String: BlobDigestSnapshot]
    ) -> BasalDirectoryDescriptor {
        let basalJSON = readSmallOrderedJSON(root: releaseDir, relPath: profile.basalJSONPath)
        let calJSON = readSmallOrderedJSON(root: releaseDir, relPath: profile.calibrationPath)
        let readout = basalJSON?.field("readout")
        let (codeCounts, codeIDs) = readOptionCodes(
            releaseDir: releaseDir,
            profile: profile,
            observedDigest: digests[profile.tokenizerPath]
        )
        let modelURL = safeRegularFileURL(root: releaseDir, relPath: profile.modelPath)
        let ggufArch = modelURL.flatMap(GGUFArchitectureReader.readArchitecture)
        let fallbackArch =
            basalJSON?.field("architecture")?.stringValue
            ?? basalJSON?.field("model_architecture")?.stringValue

        return BasalDirectoryDescriptor(
            promptFormat: basalJSON?.field("prompt")?.intValue,
            readoutKind: readout?.field("kind")?.stringValue,
            readoutCodeCount: readout?.field("codes")?.intValue,
            readoutPrefill: readout?.field("prefill")?.stringValue,
            calibrationPromptFormat: calJSON?.field("prompt")?.intValue,
            calibrationTemperaturePerPrim: parseDoubleMap(calJSON?.field("temperature_per_prim")),
            calibrationTemperaturePerBucket: parseNestedDoubleMap(
                calJSON?.field("temperature_per_bucket")
            ),
            optionCodeTokenCounts: codeCounts,
            optionCodeTokenIDs: codeIDs,
            declaredCategoryHead: extractForbiddenString(basalJSON?.field("category_head")),
            bakedQuestions: extractForbiddenQuestions(basalJSON?.field("questions")),
            ownPromptText: extractForbiddenString(basalJSON?.field("prompt_text")),
            modelArchitecture: ggufArch ?? fallbackArch
        )
    }

    /// Reads option-code token mappings via the zero-DOM `Qwen35BPETokenizer` scanner (no 20 MB DOM).
    private static func readOptionCodes(
        releaseDir: URL,
        profile: ProfileArtifactManifest,
        observedDigest: BlobDigestSnapshot?
    ) -> (counts: [String: Int], tokenIDs: [String: Int]) {
        guard
            let tokenizerURL = safeRegularFileURL(root: releaseDir, relPath: profile.tokenizerPath),
            let observed = observedDigest,
            let tokenizer = try? Qwen35BPETokenizer.load(
                fromTokenizerJSON: tokenizerURL,
                pathLabel: profile.tokenizerPath,
                expectedSHA256: observed.sha256,
                expectedBytes: observed.bytes
            )
        else {
            return ([:], [:])
        }
        var counts: [String: Int] = [:]
        var tokenIDs: [String: Int] = [:]
        for code in BasalDirectoryDescriptor.minimumRequiredOptionCodes {
            if let tokens = try? tokenizer.tokenize(code) {
                counts[code] = tokens.count
                if let first = tokens.first {
                    tokenIDs[code] = Int(first)
                }
            }
        }
        return (counts, tokenIDs)
    }

    private static func safeRegularFileURL(root: URL, relPath: String) -> URL? {
        guard !relPath.isEmpty, !relPath.hasPrefix("/") else { return nil }
        let components = relPath.split(separator: "/")
        guard !components.contains("..") && !components.contains(".") else { return nil }
        let candidate = root.appendingPathComponent(relPath).standardizedFileURL
        let rootPrefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        guard candidate.path.hasPrefix(rootPrefix) else { return nil }
        let values = try? candidate.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey])
        guard values?.isSymbolicLink != true, values?.isRegularFile == true else { return nil }
        return candidate
    }

    private static func streamDigest(of fileURL: URL) -> BlobDigestSnapshot? {
        do {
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
                return nil
            }
            return BlobDigestSnapshot(bytes: totalBytes, sha256: digest)
        } catch {
            return nil
        }
    }

    private static func readSmallOrderedJSON(root: URL, relPath: String) -> OrderedJSONValue? {
        guard let url = safeRegularFileURL(root: root, relPath: relPath) else { return nil }
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? Int.max
        guard size <= maxSmallJSONBytes, let data = try? Data(contentsOf: url) else { return nil }
        return try? OrderedJSONValue.parse(data)
    }

    private static func extractForbiddenString(_ value: OrderedJSONValue?) -> String? {
        guard let value, value != .null else { return nil }
        switch value {
        case .string(let text):
            return text.isEmpty ? nil : text
        case .bool(let flag):
            return flag ? "true" : nil
        default:
            return "<structured-value>"
        }
    }

    private static func extractForbiddenQuestions(_ value: OrderedJSONValue?) -> [String] {
        guard let value, value != .null else { return [] }
        switch value {
        case .array(let items):
            return items.map { $0.stringValue ?? "<structured-question>" }
        case .bool(let flag):
            return flag ? ["<non-array-questions>"] : []
        default:
            return ["<non-array-questions>"]
        }
    }

    private static func parseDoubleMap(_ value: OrderedJSONValue?) -> [String: Double] {
        guard let value, value != .null else { return [:] }
        guard case .object(let entries) = value else {
            return ["<invalid>": Double.nan]
        }
        var result: [String: Double] = [:]
        for (key, item) in entries {
            result[key] = item.doubleValue ?? Double.nan
        }
        return result
    }

    private static func parseNestedDoubleMap(
        _ value: OrderedJSONValue?
    ) -> [String: [String: Double]] {
        guard let value, value != .null else { return [:] }
        guard case .object(let entries) = value else {
            return ["<invalid>": ["<invalid>": Double.nan]]
        }
        var result: [String: [String: Double]] = [:]
        for (key, item) in entries {
            result[key] = parseDoubleMap(item)
        }
        return result
    }
}

/// Compact streaming GGUF `general.architecture` reader that never loads model weights.
private enum GGUFArchitectureReader {
    private static let maxHeaderBytes: UInt64 = 16 * 1024 * 1024
    private static let maxKVCount: UInt64 = 65_536
    private static let maxStringBytes: UInt64 = 1_048_576
    private static let maxArrayCount: UInt64 = 1_048_576
    private static let scalarSizes: [UInt32: UInt64] = [
        0: 1, 1: 1, 7: 1, 2: 2, 3: 2, 4: 4, 5: 4, 6: 4, 10: 8, 11: 8, 12: 8,
    ]

    static func readArchitecture(from url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var consumed: UInt64 = 0
        guard readBytes(4, handle: handle, consumed: &consumed) == Data([0x47, 0x47, 0x55, 0x46]),
            let version = readUInt32(handle: handle, consumed: &consumed),
            (2...3).contains(version),
            readUInt64(handle: handle, consumed: &consumed) != nil,
            let kvCount = readUInt64(handle: handle, consumed: &consumed)
        else { return nil }
        for _ in 0..<min(kvCount, maxKVCount) {
            guard let key = readString(handle: handle, consumed: &consumed),
                let valueType = readUInt32(handle: handle, consumed: &consumed)
            else { return nil }
            if key == "general.architecture" && valueType == 8 {
                return readString(handle: handle, consumed: &consumed)
            }
            if !skipValue(type: valueType, depth: 0, handle: handle, consumed: &consumed) {
                return nil
            }
        }
        return nil
    }

    private static func skipValue(
        type: UInt32,
        depth: Int,
        handle: FileHandle,
        consumed: inout UInt64
    ) -> Bool {
        guard depth < 8 else { return false }
        if let fixed = scalarSizes[type] {
            return skipBytes(fixed, handle: handle, consumed: &consumed)
        }
        if type == 8 {
            guard let len = readUInt64(handle: handle, consumed: &consumed),
                len <= maxStringBytes
            else { return false }
            return skipBytes(len, handle: handle, consumed: &consumed)
        }
        guard type == 9,
            let elemType = readUInt32(handle: handle, consumed: &consumed),
            let count = readUInt64(handle: handle, consumed: &consumed),
            count <= maxArrayCount
        else { return false }
        if let elemSize = scalarSizes[elemType] {
            let (total, overflow) = count.multipliedReportingOverflow(by: elemSize)
            return !overflow && skipBytes(total, handle: handle, consumed: &consumed)
        }
        for _ in 0..<count
        where !skipValue(type: elemType, depth: depth + 1, handle: handle, consumed: &consumed) {
            return false
        }
        return true
    }

    private static func readUInt32(handle: FileHandle, consumed: inout UInt64) -> UInt32? {
        guard let bytes = readBytes(4, handle: handle, consumed: &consumed) else { return nil }
        return UInt32(bytes[0]) | (UInt32(bytes[1]) << 8)
            | (UInt32(bytes[2]) << 16) | (UInt32(bytes[3]) << 24)
    }

    private static func readUInt64(handle: FileHandle, consumed: inout UInt64) -> UInt64? {
        guard let bytes = readBytes(8, handle: handle, consumed: &consumed) else { return nil }
        var out: UInt64 = 0
        for idx in 0..<8 {
            out |= UInt64(bytes[idx]) << UInt64(idx * 8)
        }
        return out
    }

    private static func readString(handle: FileHandle, consumed: inout UInt64) -> String? {
        guard let len = readUInt64(handle: handle, consumed: &consumed),
            len <= maxStringBytes,
            let data = readBytes(Int(len), handle: handle, consumed: &consumed)
        else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func readBytes(
        _ count: Int,
        handle: FileHandle,
        consumed: inout UInt64
    ) -> Data? {
        guard count >= 0 else { return nil }
        let (next, overflow) = consumed.addingReportingOverflow(UInt64(count))
        guard !overflow, next <= maxHeaderBytes else { return nil }
        consumed = next
        if count == 0 { return Data() }
        guard let data = try? handle.read(upToCount: count), data.count == count else {
            return nil
        }
        return data
    }

    private static func skipBytes(
        _ count: UInt64,
        handle: FileHandle,
        consumed: inout UInt64
    ) -> Bool {
        let (next, overflow) = consumed.addingReportingOverflow(count)
        guard !overflow, next <= maxHeaderBytes,
            let current = try? handle.offset()
        else { return false }
        let (target, seekOverflow) = current.addingReportingOverflow(count)
        guard !seekOverflow else { return false }
        do {
            try handle.seek(toOffset: target)
            consumed = next
            return true
        } catch {
            return false
        }
    }
}
