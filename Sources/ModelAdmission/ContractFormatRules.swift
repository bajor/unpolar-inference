import DecisionContract

/// Pure format and range predicates for manifest fields and calibration buckets (`PURE-01`).
enum ContractFormatRules {
    static let maxSafeInteger: UInt64 = 9_007_199_254_740_991

    static func isValidIdentifier(_ value: String) -> Bool {
        let utf8 = value.utf8
        return (1...128).contains(utf8.count) && utf8.allSatisfy(isIdentifierByte)
    }

    static func isValidRelativePath(_ path: String) -> Bool {
        guard (1...256).contains(path.utf8.count) else {
            return false
        }
        let segments = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !segments.isEmpty else {
            return false
        }
        for (index, segment) in segments.enumerated() {
            guard !segment.isEmpty, segment != ".", segment != ".." else {
                return false
            }
            let isLast = index == segments.count - 1
            if !isLast && !segment.utf8.allSatisfy(isIdentifierByte) {
                return false
            }
            if isLast && !isValidFilenameSegment(segment) {
                return false
            }
        }
        return true
    }

    static func isValidSemver(_ value: String) -> Bool {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 3 && parts.allSatisfy(isDigitsOnly)
    }

    static func isValidMajorMinor(_ value: String) -> Bool {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 2 && parts.allSatisfy(isDigitsOnly)
    }

    static func isValidBucketKey(_ key: String) -> Bool {
        let parts = key.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2,
            isDigitsOnly(parts[0]),
            isDigitsOnly(parts[1]),
            let low = Int(parts[0]),
            let high = Int(parts[1])
        else {
            return false
        }
        return low >= 1 && low <= high && high <= BasalDirectoryDescriptor.requiredOptionCodeCount
    }

    private static func isIdentifierByte(_ byte: UInt8) -> Bool {
        (byte >= 48 && byte <= 57)
            || (byte >= 65 && byte <= 90)
            || (byte >= 97 && byte <= 122)
            || byte == 95
            || byte == 45
    }

    private static func isValidFilenameSegment(_ segment: Substring) -> Bool {
        let parts = segment.split(separator: ".", omittingEmptySubsequences: false)
        return !parts.isEmpty
            && parts.allSatisfy { !$0.isEmpty && $0.utf8.allSatisfy(isIdentifierByte) }
    }

    private static func isDigitsOnly(_ segment: Substring) -> Bool {
        !segment.isEmpty && segment.utf8.allSatisfy { $0 >= 48 && $0 <= 57 }
    }
}
