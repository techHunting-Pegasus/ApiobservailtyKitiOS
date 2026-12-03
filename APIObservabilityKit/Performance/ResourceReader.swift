//
//  ResourceReader.swift
//  APIObservabilityKit
//
//  Pure readers of the app's own memory and CPU use, straight from the Mach
//  kernel. No state, no UIKit: safe to call from any thread and unit testable.
//

import Darwin
import Foundation

/// Reads memory and CPU numbers of the current process.
enum ResourceReader {

    /// Bytes in one megabyte (MiB), the unit the dashboard shows.
    static let bytesPerMegabyte = 1_048_576.0

    /// `phys_footprint` in bytes: the number iOS compares with the app's memory
    /// limit (the one Xcode's memory gauge shows). 0 if the kernel call fails.
    static func memoryFootprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size
        )
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { raw in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), raw, &count)
            }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : 0
    }

    /// Footprint in MB, rounded to one decimal.
    static func memoryFootprintMb() -> Double {
        (Double(memoryFootprint()) / bytesPerMegabyte * 10).rounded() / 10
    }

    /// How much the app may use before iOS kills it: footprint + what is still
    /// available. nil when the OS cannot tell (macOS, some simulators return 0).
    static func memoryLimit() -> UInt64? {
        #if os(iOS) || os(tvOS)
        let available = UInt64(os_proc_available_memory())
        return available > 0 ? memoryFootprint() + available : nil
        #else
        return nil
        #endif
    }

    /// CPU use of the whole app in percent (100 = one full core). Sum of every
    /// non-idle thread's usage, the same number Xcode's CPU gauge shows.
    static func cpuPercent() -> Double {
        let total = withThreads { threads in
            threads.reduce(0.0) { $0 + (cpuPercent(of: $1) ?? 0) }
        }
        return (total * 10).rounded() / 10
    }

    /// The thread using the most CPU, other than `excluded` (the caller's own thread).
    /// The returned port is the caller's: release it with `mach_port_deallocate`.
    static func busiestThread(excluding excluded: thread_t) -> (thread: thread_t, cpuPercent: Double)? {
        withThreads { threads in
            var best: (thread: thread_t, cpuPercent: Double)?
            for thread in threads where thread != excluded {
                guard let usage = cpuPercent(of: thread), usage > (best?.cpuPercent ?? -1) else { continue }
                best = (thread, usage)
            }
            // withThreads releases every port it listed; keep one extra right on the winner.
            if let best {
                mach_port_mod_refs(mach_task_self_, best.thread, MACH_PORT_RIGHT_SEND, 1)
            }
            return best
        }
    }

    /// Calls `body` with every thread of the task, then releases the ports and the
    /// list the kernel allocated (forgetting that leaks a port per thread per call).
    static func withThreads<Result>(_ body: ([thread_t]) -> Result) -> Result {
        var list: thread_act_array_t?
        var count: mach_msg_type_number_t = 0
        guard task_threads(mach_task_self_, &list, &count) == KERN_SUCCESS, let list else {
            return body([])
        }
        let threads = (0..<Int(count)).map { list[$0] }
        let result = body(threads)
        for thread in threads {
            mach_port_deallocate(mach_task_self_, thread)
        }
        let size = vm_size_t(Int(count) * MemoryLayout<thread_t>.stride)
        vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: list)), size)
        return result
    }

    /// CPU % of one thread, or nil when the thread is idle or the call fails.
    static func cpuPercent(of thread: thread_t) -> Double? {
        var info = thread_basic_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<thread_basic_info_data_t>.size / MemoryLayout<integer_t>.size
        )
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { raw in
                thread_info(thread, thread_flavor_t(THREAD_BASIC_INFO), raw, &count)
            }
        }
        guard result == KERN_SUCCESS, info.flags & TH_FLAGS_IDLE == 0 else { return nil }
        return Double(info.cpu_usage) / Double(TH_USAGE_SCALE) * 100
    }
}
