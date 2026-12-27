import BasalRuntime
import Darwin
import DecisionContract
import Foundation

/// Errors thrown by `PreparationStampStore` for unrecoverable I/O or lock-screen permission failures.
public enum PreparationStampStoreError: Error, Equatable, Sendable, CustomStringConvertible {
    case invalidFileName(String)
    case invalidDirectory(String)
    case permissionDenied(path: String, errnoCode: Int32)
    case ioFailed(operation: String, path: String, errnoCode: Int32)
    case attributesFailed(path: String, detail: String)

    public var description: String {
        switch self {
        case .invalidFileName(let name):
            return "PreparationStampStore: invalid stamp filename '\(name)'"
        case .invalidDirectory(let detail):
            return "PreparationStampStore: invalid stamp directory: \(detail)"
        case .permissionDenied(let path, let code):
            return "PreparationStampStore: permission denied reading '\(path)' (errno \(code))"
        case .ioFailed(let operation, let path, let code):
            return "PreparationStampStore: \(operation) failed at '\(path)' (errno \(code))"
        case .attributesFailed(let path, let detail):
            return "PreparationStampStore: failed setting protection attributes on '\(path)': "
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

    private static let allowedKeys: Set<String> = Set(
        PreparationStampField.allCases.map(\.rawValue)
    )

    public init() {}

    /// Serializes `stamp` to canonical UTF-8 JSON (strictly 5 fields, ~260 bytes).
    public static func encode(_ stamp: PreparationStamp) -> Data {
        Data((stamp.canonicalJSON().canonicalString() + "\n").utf8)
    }

    /// Strictly decodes a 5-field `PreparationStamp` JSON payload, returning `.corrupted`
    /// on any structural, type, or unknown-field error.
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
        if let missing = allowedKeys.subtracting(keys).sorted().first {
            return .corrupted("missing required field '\(missing)'")
        }
        return buildStamp(from: root)
    }

    /// Writes `stamp` atomically inside `stampDirectory` via temp-file + `fsync` + POSIX `rename(2)`.
    ///
    /// Guarantees that any write, attribute, or rename failure removes the temporary file and
    /// leaves no partial or newly valid stamp behind (`070`, `A2`).
    @discardableResult
    public func writeAtomically(
        _ stamp: PreparationStamp,
        to stampDirectory: URL,
        fileName: String = PreparationStampStore.defaultFileName
    ) throws(PreparationStampStoreError) -> URL {
        try validateFileName(fileName)
        let directory = try ensureWritableDirectory(stampDirectory)
        let finalURL = directory.appendingPathComponent(fileName, isDirectory: false)
        let tempName = ".preparation-stamp.\(UUID().uuidString).tmp"
        let tempURL = directory.appendingPathComponent(tempName, isDirectory: false)
        let payload = Self.encode(stamp)

        try writeAndSyncTempFile(payload, to: tempURL)
        do {
            try applyPrivacyAttributes(to: tempURL)
        } catch {
            _ = Darwin.unlink(tempURL.path)
            throw error
        }
        if Darwin.rename(tempURL.path, finalURL.path) != 0 {
            let err = errno
            _ = Darwin.unlink(tempURL.path)
            throw .ioFailed(operation: "rename", path: finalURL.path, errnoCode: err)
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
        try validateFileName(fileName)
        let resolvedDir = stampDirectory.standardizedFileURL
        let stampURL = resolvedDir.appendingPathComponent(fileName, isDirectory: false)
        let readResult = try readStampBytesLockFree(at: stampURL)
        switch readResult {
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
        at url: URL
    ) throws(PreparationStampStoreError) -> LockFreeReadResult {
        let fileDescriptor = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW)
        if fileDescriptor < 0 {
            let err = errno
            switch err {
            case ENOENT, ENOTDIR:
                return .missing
            case EACCES, EPERM:
                throw .permissionDenied(path: url.path, errnoCode: err)
            case ELOOP:
                return .corrupted("stamp path is a symlink")
            default:
                throw .ioFailed(operation: "open", path: url.path, errnoCode: err)
            }
        }
        defer { _ = Darwin.close(fileDescriptor) }

        var info = stat()
        guard Darwin.fstat(fileDescriptor, &info) == 0 else {
            throw .ioFailed(operation: "fstat", path: url.path, errnoCode: errno)
        }
        guard (info.st_mode & S_IFMT) == S_IFREG else {
            return .corrupted("stamp path is not a regular file")
        }
        guard info.st_size >= 0 && info.st_size <= off_t(Self.maxStampBytes) else {
            return .corrupted("stamp exceeds \(Self.maxStampBytes) bytes")
        }
        return try drainFileDescriptor(fileDescriptor, path: url.path)
    }

    private func drainFileDescriptor(
        _ fileDescriptor: Int32,
        path: String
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
            } else if errno == EINTR {
                continue
            } else if errno == EACCES || errno == EPERM {
                throw .permissionDenied(path: path, errnoCode: errno)
            } else {
                throw .ioFailed(operation: "read", path: path, errnoCode: errno)
            }
        }
    }

    private func writeAndSyncTempFile(
        _ payload: Data,
        to tempURL: URL
    ) throws(PreparationStampStoreError) {
        let fileDescriptor = Darwin.open(
            tempURL.path,
            O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW,
            0o600
        )
        guard fileDescriptor >= 0 else {
            throw .ioFailed(operation: "open", path: tempURL.path, errnoCode: errno)
        }
        var closed = false
        func cleanupOnError() {
            if !closed {
                _ = Darwin.close(fileDescriptor)
                closed = true
            }
            _ = Darwin.unlink(tempURL.path)
        }

        if let writeErr = writeAllBytes(payload, to: fileDescriptor) {
            cleanupOnError()
            throw .ioFailed(operation: "write", path: tempURL.path, errnoCode: writeErr)
        }
        if Darwin.fsync(fileDescriptor) != 0 {
            let err = errno
            cleanupOnError()
            throw .ioFailed(operation: "fsync", path: tempURL.path, errnoCode: err)
        }
        if Darwin.close(fileDescriptor) != 0 {
            let err = errno
            closed = true
            _ = Darwin.unlink(tempURL.path)
            throw .ioFailed(operation: "close", path: tempURL.path, errnoCode: err)
        }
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
                } else if step < 0 && errno == EINTR {
                    continue
                } else {
                    return errno
                }
            }
            return nil
        }
    }

    private func applyPrivacyAttributes(to fileURL: URL) throws(PreparationStampStoreError) {
        var mutableURL = fileURL
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        do {
            try mutableURL.setResourceValues(values)
        } catch {
            throw .attributesFailed(path: fileURL.path, detail: error.localizedDescription)
        }
        #if os(iOS)
            do {
                try FileManager.default.setAttributes(
                    [.protectionKey: FileProtectionType.complete],
                    ofItemAtPath: fileURL.path
                )
            } catch {
                throw .attributesFailed(path: fileURL.path, detail: error.localizedDescription)
            }
        #endif
    }

    private func syncDirectoryBestEffort(at directory: URL) {
        let dirFD = Darwin.open(directory.path, O_RDONLY)
        guard dirFD >= 0 else { return }
        _ = Darwin.fsync(dirFD)
        _ = Darwin.close(dirFD)
    }

    private func ensureWritableDirectory(
        _ directory: URL
    ) throws(PreparationStampStoreError) -> URL {
        let standardized = directory.standardizedFileURL
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: standardized.path, isDirectory: &isDir) {
            guard isDir.boolValue else {
                throw .invalidDirectory("'\(standardized.path)' exists and is not a directory")
            }
            return standardized
        }
        do {
            try FileManager.default.createDirectory(
                at: standardized,
                withIntermediateDirectories: true
            )
            return standardized
        } catch {
            throw .invalidDirectory(error.localizedDescription)
        }
    }

    private func validateFileName(_ fileName: String) throws(PreparationStampStoreError) {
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

    private static func buildStamp(
        from root: OrderedJSONValue
    ) -> PreparationStampDecodeResult {
        guard
            let artifactHex = root.field(PreparationStampField.artifactDigest.rawValue)?
                .stringValue,
            let artifactDigest = SHA256Digest(rawValue: artifactHex)
        else {
            return .corrupted("invalid artifact_digest")
        }
        guard
            let version = root.field(PreparationStampField.artifactValidationVersion.rawValue)?
                .intValue
        else {
            return .corrupted("invalid artifact_validation_version")
        }
        guard
            let runtimeHex = root.field(PreparationStampField.runtimeBinaryDigest.rawValue)?
                .stringValue,
            let runtimeBinaryDigest = SHA256Digest(rawValue: runtimeHex)
        else {
            return .corrupted("invalid runtime_binary_digest")
        }
        guard let tokHex = root.field(PreparationStampField.tokenizerDigest.rawValue)?.stringValue,
            let tokenizerDigest = SHA256Digest(rawValue: tokHex)
        else {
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
}
