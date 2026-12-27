import BasalRuntime
import Darwin
import DecisionContract
import Foundation

/// Errors thrown by `PreparationStampStore` for unrecoverable I/O or lock-screen permission failures.
public enum PreparationStampStoreError: Error, Equatable, Sendable, CustomStringConvertible {
    case invalidFileName(String)
    case invalidDirectory(String)
    case permissionDenied(fileName: String, errnoCode: Int32)
    case ioFailed(operation: String, fileName: String, errnoCode: Int32)
    case attributesFailed(fileName: String, detail: String)

    public var description: String {
        switch self {
        case .invalidFileName(let name):
            return "PreparationStampStore: invalid stamp filename '\(name)'"
        case .invalidDirectory(let detail):
            return "PreparationStampStore: invalid stamp directory: \(detail)"
        case .permissionDenied(let fileName, let code):
            return "PreparationStampStore: permission denied reading '\(fileName)' (errno \(code))"
        case .ioFailed(let operation, let fileName, let code):
            return "PreparationStampStore: \(operation) failed for '\(fileName)' (errno \(code))"
        case .attributesFailed(let fileName, let detail):
            return "PreparationStampStore: failed setting protection attributes on '\(fileName)': "
                + detail
        }
    }
}

/// Typed outcome of decoding a persisted `PreparationStamp` JSON payload.
public enum PreparationStampDecodeResult: Equatable, Hashable, Sendable {
    case decoded(PreparationStamp)
    case corrupted(String)
}

/// Atomic temp-file + POSIX `rename(2)` persistence and lock-free reader for `PreparationStamp`.
public struct PreparationStampStore: Sendable {
    public static let defaultFileName = "preparation-stamp.json"
    public static let maxStampBytes = 4_096

    private static let tempFilePrefix = ".preparation-stamp."
    private static let tempFileSuffix = ".tmp"
    private static let allowedKeys: Set<String> = Set(
        PreparationStampField.allCases.map(\.rawValue)
    )

    public init() {}

    /// Serializes `stamp` to canonical UTF-8 JSON (strictly 5 fields, ~260 bytes).
    public static func encode(_ stamp: PreparationStamp) -> Data {
        Data((stamp.canonicalJSON().canonicalString() + "\n").utf8)
    }

    /// Strictly decodes a 5-field `PreparationStamp` JSON payload, rejecting malformed JSON,
    /// oversized buffers, duplicate keys, unexpected fields, or invalid values.
    public static func decode(_ data: Data) -> PreparationStampDecodeResult {
        guard data.count <= maxStampBytes else {
            return .corrupted("stamp exceeds \(maxStampBytes) bytes")
        }
        let root: OrderedJSONValue
        do {
            root = try OrderedJSONValue.parse(data)
        } catch {
            return .corrupted("invalid JSON: \(error.description)")
        }
        guard case .object(let entries) = root else {
            return .corrupted("stamp root must be a JSON object")
        }
        let keys = Set(entries.map(\.0))
        if let extra = keys.subtracting(allowedKeys).sorted().first {
            return .corrupted("unexpected field '\(extra)'")
        }
        guard countTopLevelObjectMembers(in: data) == allowedKeys.count else {
            return .corrupted("duplicate or missing field in stamp JSON")
        }
        return buildStamp(from: root)
    }

    /// Validates that `fileName` is a single safe path component inside a stamp directory.
    public static func validateFileName(_ fileName: String) throws(PreparationStampStoreError) {
        guard !fileName.isEmpty,
            fileName != ".",
            fileName != "..",
            !fileName.contains("/"),
            !fileName.contains("\\"),
            !fileName.contains("\0")
        else {
            throw .invalidFileName(fileName)
        }
    }

    /// Removes any pre-existing stamp at `stampDirectory/fileName` (ignoring `ENOENT`/`ENOTDIR`).
    public func removeStampIfPresent(
        in stampDirectory: URL,
        fileName: String = PreparationStampStore.defaultFileName
    ) throws(PreparationStampStoreError) {
        try Self.validateFileName(fileName)
        let stampURL = stampDirectory.standardizedFileURL.appendingPathComponent(
            fileName,
            isDirectory: false
        )
        if Darwin.unlink(stampURL.path) != 0 {
            let err = errno
            guard err == ENOENT || err == ENOTDIR else {
                throw .ioFailed(operation: "unlink", fileName: fileName, errnoCode: err)
            }
        }
    }

    /// Writes `stamp` atomically inside `stampDirectory` via temp-file + full-fsync + `rename(2)`.
    ///
    /// Applies `NSFileProtectionComplete` before writing any payload bytes on iOS (`PRIV-03`),
    /// cleans up stale crash temp files in `stampDirectory`, and removes its temp file on failure.
    @discardableResult
    public func writeAtomically(
        _ stamp: PreparationStamp,
        to stampDirectory: URL,
        fileName: String = PreparationStampStore.defaultFileName
    ) throws(PreparationStampStoreError) -> URL {
        try Self.validateFileName(fileName)
        let directory = try ensureWritableDirectory(stampDirectory)
        let finalURL = directory.appendingPathComponent(fileName, isDirectory: false)
        let tempName = "\(Self.tempFilePrefix)\(UUID().uuidString)\(Self.tempFileSuffix)"
        let tempURL = directory.appendingPathComponent(tempName, isDirectory: false)

        sweepStaleTempFiles(in: directory, keeping: tempName)
        try writeAndSyncTempFile(Self.encode(stamp), to: tempURL, label: fileName)
        do {
            try applyBackupExclusion(to: tempURL, label: fileName)
        } catch {
            _ = Darwin.unlink(tempURL.path)
            throw error
        }
        if Darwin.rename(tempURL.path, finalURL.path) != 0 {
            let err = errno
            _ = Darwin.unlink(tempURL.path)
            throw .ioFailed(operation: "rename", fileName: fileName, errnoCode: err)
        }
        syncDirectoryBestEffort(at: directory)
        return finalURL
    }

    /// Lock-free POSIX read and pure comparison requiring zero model bytes (`MODEL-03`, `A1`).
    ///
    /// - Missing stamp file (`ENOENT`) yields `.needsPreparation(.missingStamp)`.
    /// - Corrupted, symlinked, or oversized stamp yields `.needsPreparation(.corruptedStamp(...))`.
    /// - Permission error (`EACCES`/`EPERM`, e.g. iOS screen-lock `NSFileProtectionComplete`)
    ///   throws `.permissionDenied` so callers can surface `Paused(locked)` fail-open.
    public func readAndEvaluate(
        in stampDirectory: URL,
        fileName: String = PreparationStampStore.defaultFileName,
        against expected: PreparationConstants
    ) throws(PreparationStampStoreError) -> PreparationReadiness {
        try Self.validateFileName(fileName)
        let stampURL = stampDirectory.standardizedFileURL.appendingPathComponent(
            fileName,
            isDirectory: false
        )
        switch try readStampBytesLockFree(at: stampURL, label: fileName) {
        case .missing:
            return .needsPreparation(.missingStamp)
        case .corrupted(let reason):
            return .needsPreparation(.corruptedStamp(reason))
        case .bytes(let data):
            switch Self.decode(data) {
            case .decoded(let stamp):
                return PreparationStamp.evaluate(stamp, against: expected)
            case .corrupted(let reason):
                return .needsPreparation(.corruptedStamp(reason))
            }
        }
    }
}

extension PreparationStampStore {
    private enum LockFreeReadResult {
        case missing
        case corrupted(String)
        case bytes(Data)
    }

    private func readStampBytesLockFree(
        at url: URL,
        label: String
    ) throws(PreparationStampStoreError) -> LockFreeReadResult {
        let fileDescriptor = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW)
        if fileDescriptor < 0 {
            let err = errno
            switch err {
            case ENOENT, ENOTDIR:
                return .missing
            case EACCES, EPERM:
                throw .permissionDenied(fileName: label, errnoCode: err)
            case ELOOP:
                return .corrupted("stamp path is a symlink")
            default:
                throw .ioFailed(operation: "open", fileName: label, errnoCode: err)
            }
        }
        defer { _ = Darwin.close(fileDescriptor) }

        var info = stat()
        guard Darwin.fstat(fileDescriptor, &info) == 0 else {
            throw .ioFailed(operation: "fstat", fileName: label, errnoCode: errno)
        }
        guard (info.st_mode & S_IFMT) == S_IFREG else {
            return .corrupted("stamp path is not a regular file")
        }
        guard info.st_size >= 0 && info.st_size <= off_t(Self.maxStampBytes) else {
            return .corrupted("stamp exceeds \(Self.maxStampBytes) bytes")
        }
        return try drainFileDescriptor(fileDescriptor, label: label)
    }

    private func drainFileDescriptor(
        _ fileDescriptor: Int32,
        label: String
    ) throws(PreparationStampStoreError) -> LockFreeReadResult {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1_024)
        while true {
            let count = buffer.withUnsafeMutableBytes { raw in
                Darwin.read(fileDescriptor, raw.baseAddress, raw.count)
            }
            if count > 0 {
                if data.count + count > Self.maxStampBytes {
                    return .corrupted("stamp exceeds \(Self.maxStampBytes) bytes")
                }
                data.append(contentsOf: buffer.prefix(count))
            } else if count == 0 {
                return .bytes(data)
            } else {
                let err = errno
                if err == EINTR {
                    continue
                } else if err == EACCES || err == EPERM {
                    throw .permissionDenied(fileName: label, errnoCode: err)
                } else {
                    throw .ioFailed(operation: "read", fileName: label, errnoCode: err)
                }
            }
        }
    }

    private func writeAndSyncTempFile(
        _ payload: Data,
        to tempURL: URL,
        label: String
    ) throws(PreparationStampStoreError) {
        let fileDescriptor = Darwin.open(
            tempURL.path,
            O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW,
            0o600
        )
        guard fileDescriptor >= 0 else {
            throw .ioFailed(operation: "open", fileName: label, errnoCode: errno)
        }
        func cleanupOnError() {
            _ = Darwin.close(fileDescriptor)
            _ = Darwin.unlink(tempURL.path)
        }

        #if os(iOS)
            // Apply NSFileProtectionComplete on the empty temp inode before writing payload bytes (PRIV-03).
            do {
                try FileManager.default.setAttributes(
                    [.protectionKey: FileProtectionType.complete],
                    ofItemAtPath: tempURL.path
                )
            } catch {
                cleanupOnError()
                throw .attributesFailed(fileName: label, detail: Self.sanitizeError(error))
            }
        #endif

        if let writeErr = writeAllBytes(payload, to: fileDescriptor) {
            cleanupOnError()
            throw .ioFailed(operation: "write", fileName: label, errnoCode: writeErr)
        }
        if let syncErr = flushFileDescriptor(fileDescriptor) {
            cleanupOnError()
            throw .ioFailed(operation: "fsync", fileName: label, errnoCode: syncErr)
        }
        if Darwin.close(fileDescriptor) != 0 {
            let err = errno
            _ = Darwin.unlink(tempURL.path)
            throw .ioFailed(operation: "close", fileName: label, errnoCode: err)
        }
    }

    private func flushFileDescriptor(_ fileDescriptor: Int32) -> Int32? {
        if Darwin.fcntl(fileDescriptor, F_FULLFSYNC) == 0 {
            return nil
        }
        if Darwin.fsync(fileDescriptor) == 0 {
            return nil
        }
        return errno
    }

    private func writeAllBytes(_ payload: Data, to fileDescriptor: Int32) -> Int32? {
        payload.withUnsafeBytes { rawBuffer -> Int32? in
            guard let base = rawBuffer.baseAddress else { return nil }
            var written = 0
            while written < rawBuffer.count {
                let step = Darwin.write(
                    fileDescriptor,
                    base.advanced(by: written),
                    rawBuffer.count - written
                )
                if step > 0 {
                    written += step
                } else if step == 0 {
                    return EIO
                } else if errno == EINTR {
                    continue
                } else {
                    return errno
                }
            }
            return nil
        }
    }

    private func applyBackupExclusion(
        to fileURL: URL,
        label: String
    ) throws(PreparationStampStoreError) {
        var mutableURL = fileURL
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        do {
            try mutableURL.setResourceValues(values)
        } catch {
            throw .attributesFailed(fileName: label, detail: Self.sanitizeError(error))
        }
    }

    private func sweepStaleTempFiles(in directory: URL, keeping activeTempName: String) {
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: directory.path)
        else { return }
        let now = Darwin.time(nil)
        let staleAgeSeconds = 60
        for name in entries {
            let isCandidate =
                name != activeTempName
                && name.hasPrefix(Self.tempFilePrefix)
                && name.hasSuffix(Self.tempFileSuffix)
            guard isCandidate else { continue }
            let path = directory.appendingPathComponent(name).path
            var info = stat()
            if Darwin.lstat(path, &info) == 0, now - info.st_mtimespec.tv_sec >= staleAgeSeconds {
                _ = Darwin.unlink(path)
            }
        }
    }

    private func syncDirectoryBestEffort(at directory: URL) {
        let dirFD = Darwin.open(directory.path, O_RDONLY)
        guard dirFD >= 0 else { return }
        _ = Darwin.fsync(dirFD)
        _ = Darwin.close(dirFD)
    }

    /// Ensures `directory` exists without creating ancestor directories outside caller's container (`A2`).
    private func ensureWritableDirectory(
        _ directory: URL
    ) throws(PreparationStampStoreError) -> URL {
        let standardized = directory.standardizedFileURL
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: standardized.path, isDirectory: &isDir) {
            guard isDir.boolValue else {
                throw .invalidDirectory("target path exists and is not a directory")
            }
            return standardized
        }
        do {
            try FileManager.default.createDirectory(
                at: standardized,
                withIntermediateDirectories: false
            )
            return standardized
        } catch {
            throw .invalidDirectory(Self.sanitizeError(error))
        }
    }

    private static func sanitizeError(_ error: any Error) -> String {
        let nsError = error as NSError
        return "\(nsError.domain) code \(nsError.code)"
    }

    private static func buildStamp(
        from root: OrderedJSONValue
    ) -> PreparationStampDecodeResult {
        guard let artifactDigest = parseDigest(.artifactDigest, in: root) else {
            return .corrupted("invalid artifact_digest")
        }
        guard
            let version = root.field(PreparationStampField.artifactValidationVersion.rawValue)?
                .intValue
        else {
            return .corrupted("invalid artifact_validation_version")
        }
        guard let runtimeBinaryDigest = parseDigest(.runtimeBinaryDigest, in: root) else {
            return .corrupted("invalid runtime_binary_digest")
        }
        guard let tokenizerDigest = parseDigest(.tokenizerDigest, in: root) else {
            return .corrupted("invalid tokenizer_digest")
        }
        guard let nUbatch = root.field(PreparationStampField.nUbatch.rawValue)?.intValue else {
            return .corrupted("invalid n_ubatch")
        }
        do {
            let stamp = try PreparationStamp(
                artifactDigest: artifactDigest,
                artifactValidationVersion: version,
                runtimeBinaryDigest: runtimeBinaryDigest,
                tokenizerDigest: tokenizerDigest,
                nUbatch: nUbatch
            )
            return .decoded(stamp)
        } catch {
            return .corrupted(error.description)
        }
    }

    private static func parseDigest(
        _ field: PreparationStampField,
        in root: OrderedJSONValue
    ) -> SHA256Digest? {
        root.field(field.rawValue)?.stringValue.flatMap(SHA256Digest.init(rawValue:))
    }

    private static func countTopLevelObjectMembers(in data: Data) -> Int {
        var depth = 0
        var inString = false
        var escaped = false
        var colonCount = 0
        for byte in data {
            if inString {
                if escaped {
                    escaped = false
                } else if byte == UInt8(ascii: "\\") {
                    escaped = true
                } else if byte == UInt8(ascii: "\"") {
                    inString = false
                }
                continue
            }
            switch byte {
            case UInt8(ascii: "\""):
                inString = true
            case UInt8(ascii: "{"), UInt8(ascii: "["):
                depth += 1
            case UInt8(ascii: "}"), UInt8(ascii: "]"):
                depth -= 1
            case UInt8(ascii: ":") where depth == 1:
                colonCount += 1
            default:
                break
            }
        }
        return colonCount
    }
}
