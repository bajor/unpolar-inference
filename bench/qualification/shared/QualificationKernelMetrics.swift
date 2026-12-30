import Darwin
import Foundation

/// Kernel memory, page-fault, and wired-page telemetry captured inside the live handler process (`078`).
struct KernelMetricsSnapshot: Sendable {
    let vmInfoValid: Bool
    let physFootprintBytes: UInt64
    let physFootprintPeakBytes: UInt64
    let limitBytesRemaining: UInt64
    let kernelLimitBytes: UInt64
    let majorPageFaults: UInt64
    let majorPageFaultsValid: Bool
    let pageins: UInt64
    let pageinsValid: Bool
    let hostWiredMiB: Double?

    static let bytesPerMiB: Double = 1_048_576.0

    var physFootprintMiB: Double {
        Double(physFootprintBytes) / Self.bytesPerMiB
    }

    var physFootprintPeakMiB: Double {
        Double(physFootprintPeakBytes) / Self.bytesPerMiB
    }

    func toStepDictionary(step: String) -> [String: Any] {
        var dict: [String: Any] = [
            "step": step,
            "physFootprintBytes": physFootprintBytes,
            "physFootprintPeakBytes": physFootprintPeakBytes,
            "physFootprintMiB": Self.round2(physFootprintMiB),
            "physFootprintPeakMiB": Self.round2(physFootprintPeakMiB),
            "majorPageFaults": majorPageFaults,
            "pageins": pageins,
        ]
        if let wired = hostWiredMiB {
            dict["hostWiredMiB"] = Self.round2(wired)
        }
        return dict
    }

    static func capture() -> KernelMetricsSnapshot {
        var vmInfo = task_vm_info_data_t()
        var vmCount = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size
        )
        let vmStatus = withUnsafeMutablePointer(to: &vmInfo) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(vmCount)) { rawPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), rawPtr, &vmCount)
            }
        }
        let vmInfoValid = vmStatus == KERN_SUCCESS && vmInfo.phys_footprint > 0
        let current = vmInfoValid ? UInt64(vmInfo.phys_footprint) : 0
        let peak = vmInfoValid
            ? max(current, UInt64(vmInfo.ledger_phys_footprint_peak))
            : 0
        let remaining = vmInfoValid && vmInfo.limit_bytes_remaining >= 0
            ? UInt64(vmInfo.limit_bytes_remaining)
            : 0
        let kernelLimit: UInt64
        if remaining > 0 && remaining != UInt64.max && current <= UInt64.max - remaining {
            kernelLimit = current + remaining
        } else {
            #if os(macOS)
                kernelLimit = 1_000 * 1_048_576
            #else
                kernelLimit = 180 * 1_048_576
            #endif
        }

        var rusageData = rusage()
        let majfltValid = getrusage(RUSAGE_SELF, &rusageData) == 0 && rusageData.ru_majflt >= 0
        let majflt: UInt64 = majfltValid ? UInt64(rusageData.ru_majflt) : 0

        var events = task_events_info_data_t()
        var eventsCount = mach_msg_type_number_t(
            MemoryLayout<task_events_info_data_t>.size / MemoryLayout<natural_t>.size
        )
        let eventsStatus = withUnsafeMutablePointer(to: &events) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(eventsCount)) { rawPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_EVENTS_INFO), rawPtr, &eventsCount)
            }
        }
        let pageinsValid = eventsStatus == KERN_SUCCESS && events.pageins >= 0
        let pageins = pageinsValid ? UInt64(events.pageins) : 0

        return KernelMetricsSnapshot(
            vmInfoValid: vmInfoValid,
            physFootprintBytes: current,
            physFootprintPeakBytes: peak,
            limitBytesRemaining: remaining,
            kernelLimitBytes: kernelLimit,
            majorPageFaults: majflt,
            majorPageFaultsValid: majfltValid,
            pageins: pageins,
            pageinsValid: pageinsValid,
            hostWiredMiB: readHostWiredMiB()
        )
    }

    private static func readHostWiredMiB() -> Double? {
        #if os(macOS)
            var stats = vm_statistics64_data_t()
            var count = mach_msg_type_number_t(
                MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size
            )
            let status = withUnsafeMutablePointer(to: &stats) { ptr in
                ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rawPtr in
                    host_statistics64(mach_host_self(), HOST_VM_INFO64, rawPtr, &count)
                }
            }
            guard status == KERN_SUCCESS else { return nil }
            var pageSize: vm_size_t = 0
            guard host_page_size(mach_host_self(), &pageSize) == KERN_SUCCESS else { return nil }
            let wiredBytes = UInt64(stats.wire_count) * UInt64(pageSize)
            return Double(wiredBytes) / bytesPerMiB
        #else
            return nil
        #endif
    }

    static func round2(_ value: Double) -> Double {
        (value * 100.0).rounded() / 100.0
    }

    static func readProcessStartTimeMicros() -> Int64? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        let status = mib.withUnsafeMutableBufferPointer { buf in
            sysctl(buf.baseAddress, u_int(buf.count), &info, &size, nil, 0)
        }
        guard status == 0, size > 0 else { return nil }
        let tv = info.kp_proc.p_starttime
        guard tv.tv_sec > 0 else { return nil }
        return Int64(tv.tv_sec) * 1_000_000 + Int64(tv.tv_usec)
    }
}
