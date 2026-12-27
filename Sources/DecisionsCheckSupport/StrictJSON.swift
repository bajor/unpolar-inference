import Foundation

/// Strict JSON numeric helpers rejecting Darwin `NSNumber` bool/float coercion.
package enum StrictJSON {
    package static func isBool(_ number: NSNumber) -> Bool {
        CFGetTypeID(number) == CFBooleanGetTypeID()
    }

    package static func int(_ raw: Any?) -> Int? {
        guard let num = raw as? NSNumber, !isBool(num), !CFNumberIsFloatType(num) else {
            return nil
        }
        return num.intValue
    }

    package static func uint64(_ raw: Any?) -> UInt64? {
        guard
            let num = raw as? NSNumber,
            !isBool(num),
            !CFNumberIsFloatType(num),
            num.int64Value >= 0
        else {
            return nil
        }
        return num.uint64Value
    }
}
