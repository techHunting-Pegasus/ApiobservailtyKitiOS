//
//  CPUHotspotDetector.swift
//  APIObservabilityKit
//
//  When the app uses a lot of CPU, find WHERE: sample the busiest thread 20
//  times, 50 ms apart, and report the app function that shows up most often.
//  A function that is on the stack in most samples is the one burning the CPU.
//

import Darwin
import Foundation

/// Finds the code behind high CPU use. Monitor queue only.
final class CPUHotspotDetector {

    /// App CPU % (100 = one core) that triggers a capture.
    static let threshold = 70.0
    /// At most one capture per minute: sampling itself costs about a second of the monitor queue.
    static let cooldown: TimeInterval = 60
    static let sampleCount = 20
    static let sampleSpacing: useconds_t = 50_000

    private let images: BinaryImageCache
    private let mainThread: thread_t
    private var lastCapture: Date?

    /// `mainThread` is the main thread's port, to label the report "main" or "background".
    init(images: BinaryImageCache, mainThread: thread_t) {
        self.images = images
        self.mainThread = mainThread
    }

    /// Called every 5 s with the current CPU %. Returns a report when a hotspot was found.
    func check(cpuPercent: Double, screen: String?, now: Date = Date()) -> PerformanceEvent? {
        guard cpuPercent >= Self.threshold else { return nil }
        if let lastCapture, now.timeIntervalSince(lastCapture) < Self.cooldown { return nil }
        lastCapture = now

        let current = mach_thread_self()
        defer { mach_port_deallocate(mach_task_self_, current) }
        guard let busiest = ResourceReader.busiestThread(excluding: current) else { return nil }
        defer { mach_port_deallocate(mach_task_self_, busiest.thread) }

        let stacks = sampleStacks(of: busiest.thread)
        _ = images.images(covering: stacks.flatMap { $0 })
        guard let hotspot = Self.mostFrequentAppStack(
            stacks, isAppCode: images.isAppCode, functionStart: Self.functionStart
        ) else {
            APIObservabilityLogger.log("APIAnalytics: high CPU (\(cpuPercent) %) but no app code in the samples")
            return nil
        }
        return PerformanceEvent(
            kind: .cpuHotspot, value: cpuPercent, screen: screen,
            metrics: [
                "samples": .int(stacks.count),
                "hits": .int(hotspot.hits),
                "thread": .string(busiest.thread == mainThread ? "main" : "background"),
            ],
            frames: hotspot.stack
        )
    }

    /// `sampleCount` stacks of the thread, `sampleSpacing` apart. Empty stacks are dropped.
    private func sampleStacks(of thread: thread_t) -> [[UInt64]] {
        var stacks: [[UInt64]] = []
        for index in 0..<Self.sampleCount {
            let stack = ThreadStackSampler.captureStack(of: thread)
            if !stack.isEmpty { stacks.append(stack) }
            if index < Self.sampleCount - 1 { usleep(Self.sampleSpacing) }
        }
        return stacks
    }

    /// Groups stacks by the function of their first app frame and returns the
    /// most frequent stack of the biggest group with the group's size. nil when
    /// no stack has an app frame. Why the first app frame: system frames on top
    /// (memcpy, objc_msgSend) say nothing; the first frame in the app's own code
    /// is the line to look at. Why by function: a busy loop is caught at a
    /// different instruction in every sample, but it is always the same function.
    static func mostFrequentAppStack(
        _ stacks: [[UInt64]],
        isAppCode: (UInt64) -> Bool,
        functionStart: (UInt64) -> UInt64 = { $0 }
    ) -> (stack: [UInt64], hits: Int)? {
        // (first app frame, stack) of every stack that has app code.
        let keyed = stacks.compactMap { stack in stack.first(where: isAppCode).map { ($0, stack) } }
        guard let function = mostFrequent(keyed.map { functionStart($0.0) }) else { return nil }
        let group = keyed.filter { functionStart($0.0) == function }
        // Inside the function, the most common spot is the hottest line.
        guard let spot = mostFrequent(group.map(\.0)), let stack = group.first(where: { $0.0 == spot })?.1 else {
            return nil
        }
        return (stack, group.count)
    }

    /// The value seen most often; ties go to the one seen first, so results are stable.
    private static func mostFrequent(_ values: [UInt64]) -> UInt64? {
        var counts: [UInt64: Int] = [:]
        for value in values { counts[value, default: 0] += 1 }
        return values.max { (counts[$0] ?? 0) < (counts[$1] ?? 0) }
    }

    /// Start address of the function containing `address` (from the symbol
    /// table), or the address itself when there is no symbol.
    static func functionStart(_ address: UInt64) -> UInt64 {
        var info = Dl_info()
        guard dladdr(UnsafeRawPointer(bitPattern: UInt(address)), &info) != 0, let start = info.dli_saddr else {
            return address
        }
        return UInt64(UInt(bitPattern: start))
    }
}
