//
//  AllocationTracker.swift
//  APIObservabilityKit
//
//  Memory hotspots with the allocating line. ONLY with `performanceProfiling`:
//  it uses `malloc_logger`, an undocumented libmalloc hook, so it is meant for
//  Debug and TestFlight builds. Never enable it in App Store builds.
//
//  How: libmalloc calls our C callback after every malloc / free / realloc.
//  About one allocation per 512 KB allocated is "sampled": its call stack and
//  size are kept in fixed tables until it is freed. Every minute the live
//  sampled bytes are summed per stack and the biggest stacks are reported.
//
//  The golden rule inside the callback: it runs INSIDE malloc, on any thread.
//  It must not allocate (that would call malloc again, forever), must not touch
//  Swift arrays, strings or classes (they allocate and retain), and must not
//  log. It only uses raw buffers created up front and one os_unfair_lock.
//  The callback-path functions use plain `while` loops: in unoptimised builds a
//  `for in 0..<n` may build generic type metadata the first time, and that
//  allocates. `install()` also runs the whole path once before installing.
//

import Darwin
import Foundation
import os

// MARK: - Tables (pure functions on raw buffers, unit tested)

/// Fixed-size tables of sampled allocations and their stacks. All memory is
/// allocated once in `make()` and never freed or resized.
struct AllocationTable {

    static let slotCount = 65_536
    static let maxStacks = 4_096
    static let maxDepth = 32
    /// Probing stops after this many slots, so a full table costs a bounded time.
    static let maxProbes = 64

    // Allocation slots: address 0 = empty, 1 = deleted (a "tombstone").
    let slotAddresses: UnsafeMutablePointer<UInt>
    let slotSizes: UnsafeMutablePointer<UInt>
    let slotStacks: UnsafeMutablePointer<Int32>
    // Stacks: depth 0 = empty. Frames of stack i are at i * maxDepth.
    let stackHashes: UnsafeMutablePointer<UInt64>
    let stackDepths: UnsafeMutablePointer<Int32>
    let stackFrames: UnsafeMutablePointer<UInt>
    // Output of `aggregate`, per stack.
    let liveBytes: UnsafeMutablePointer<UInt64>
    let liveCounts: UnsafeMutablePointer<UInt32>
    /// [0] = allocations dropped because a table was full.
    let counters: UnsafeMutablePointer<Int>

    /// Allocates and zeroes every buffer (about 3 MB in total).
    static func make() -> AllocationTable {
        func zeroed<T>(_ type: T.Type, _ count: Int, _ value: T) -> UnsafeMutablePointer<T> {
            let pointer = UnsafeMutablePointer<T>.allocate(capacity: count)
            pointer.initialize(repeating: value, count: count)
            return pointer
        }
        return AllocationTable(
            slotAddresses: zeroed(UInt.self, slotCount, 0),
            slotSizes: zeroed(UInt.self, slotCount, 0),
            slotStacks: zeroed(Int32.self, slotCount, 0),
            stackHashes: zeroed(UInt64.self, maxStacks, 0),
            stackDepths: zeroed(Int32.self, maxStacks, 0),
            stackFrames: zeroed(UInt.self, maxStacks * maxDepth, 0),
            liveBytes: zeroed(UInt64.self, maxStacks, 0),
            liveCounts: zeroed(UInt32.self, maxStacks, 0),
            counters: zeroed(Int.self, 1, 0)
        )
    }

    /// Index of the stack (found or added), or -1 when the stack table is full.
    func stackIndex(frames: UnsafePointer<UInt>, depth requestedDepth: Int) -> Int32 {
        let depth = requestedDepth < Self.maxDepth ? requestedDepth : Self.maxDepth
        let hash = Self.hash(frames, depth)
        var probe = 0
        while probe < Self.maxProbes {
            let index = Int((hash &+ UInt64(probe)) % UInt64(Self.maxStacks))
            if stackDepths[index] == 0 {
                let stored = stackFrames + index * Self.maxDepth
                var frame = 0
                while frame < depth {
                    stored[frame] = frames[frame]
                    frame += 1
                }
                stackHashes[index] = hash
                stackDepths[index] = Int32(depth > 0 ? depth : 1)
                return Int32(index)
            }
            if stackHashes[index] == hash, sameFrames(at: index, frames, depth) {
                return Int32(index)
            }
            probe += 1
        }
        return -1
    }

    /// Remembers a sampled allocation. false (and counted as dropped) when full.
    @discardableResult
    func insert(address: UInt, size: UInt, stack: Int32) -> Bool {
        guard address > 1, stack >= 0 else { return false }
        let start = Self.slot(for: address)
        var probe = 0
        while probe < Self.maxProbes {
            let index = (start + probe) & (Self.slotCount - 1)
            if slotAddresses[index] <= 1 { // Empty or deleted: reuse it.
                slotAddresses[index] = address
                slotSizes[index] = size
                slotStacks[index] = stack
                return true
            }
            probe += 1
        }
        counters[0] += 1
        return false
    }

    /// Forgets a freed allocation. false when it was not sampled.
    @discardableResult
    func remove(address: UInt) -> Bool {
        guard address > 1 else { return false }
        let start = Self.slot(for: address)
        var probe = 0
        while probe < Self.maxProbes {
            let index = (start + probe) & (Self.slotCount - 1)
            if slotAddresses[index] == address {
                slotAddresses[index] = 1 // Tombstone keeps later entries reachable.
                return true
            }
            if slotAddresses[index] == 0 { return false }
            probe += 1
        }
        return false
    }

    /// Fills `liveBytes` / `liveCounts` per stack. Each sampled allocation stands
    /// for about `sampleInterval` bytes (or its own size when bigger), which
    /// scales the sample back to an estimate of all live memory of that stack.
    /// Runs under the lock, so it follows the callback's rules (no allocation).
    func aggregate(sampleInterval: UInt) {
        var stack = 0
        while stack < Self.maxStacks {
            liveBytes[stack] = 0
            liveCounts[stack] = 0
            stack += 1
        }
        var index = 0
        while index < Self.slotCount {
            if slotAddresses[index] > 1 {
                let owner = Int(slotStacks[index])
                let size = slotSizes[index]
                liveBytes[owner] += UInt64(size > sampleInterval ? size : sampleInterval)
                liveCounts[owner] += 1
            }
            index += 1
        }
    }

    /// After `aggregate`: up to `limit` stacks with at least `minimumBytes`, biggest first.
    /// Allocates, so call it outside the lock.
    func topStacks(minimumBytes: UInt64, limit: Int) -> [(stack: Int, bytes: UInt64, count: Int)] {
        let all = (0..<Self.maxStacks)
            .filter { liveBytes[$0] >= minimumBytes && liveBytes[$0] > 0 }
            .map { (stack: $0, bytes: liveBytes[$0], count: Int(liveCounts[$0])) }
        return Array(all.sorted { $0.bytes > $1.bytes }.prefix(limit))
    }

    /// The frames of one stack. Stacks are never changed once written.
    func frames(ofStack index: Int) -> [UInt64] {
        let depth = Int(stackDepths[index])
        return (0..<depth).map { UInt64(stackFrames[index * Self.maxDepth + $0]) }
    }

    private func sameFrames(at index: Int, _ frames: UnsafePointer<UInt>, _ depth: Int) -> Bool {
        guard Int(stackDepths[index]) == (depth > 0 ? depth : 1) else { return false }
        let stored = stackFrames + index * Self.maxDepth
        var frame = 0
        while frame < depth {
            if stored[frame] != frames[frame] { return false }
            frame += 1
        }
        return true
    }

    /// FNV-1a over the frame addresses: fast and allocation free.
    private static func hash(_ frames: UnsafePointer<UInt>, _ depth: Int) -> UInt64 {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        var index = 0
        while index < depth {
            hash = (hash ^ UInt64(frames[index])) &* 0x0000_0100_0000_01b3
            index += 1
        }
        return hash
    }

    /// Malloc returns 16-byte aligned addresses: drop the always-zero low bits.
    private static func slot(for address: UInt) -> Int {
        Int(truncatingIfNeeded: (address >> 4) &* 0x9E37_79B9_7F4A_7C15) & (slotCount - 1)
    }
}

// MARK: - The malloc hook

/// Shared state of the callback: created once, before the hook is installed,
/// and never replaced, so the callback can read it without any locking of Swift data.
private struct HookState {
    let table = AllocationTable.make()
    let lock: UnsafeMutablePointer<os_unfair_lock> = {
        let lock = UnsafeMutablePointer<os_unfair_lock>.allocate(capacity: 1)
        lock.initialize(to: os_unfair_lock())
        return lock
    }()
    /// [0] = bytes left until the next sampled allocation.
    let countdown: UnsafeMutablePointer<Int> = {
        let pointer = UnsafeMutablePointer<Int>.allocate(capacity: 1)
        pointer.initialize(to: AllocationTracker.sampleInterval)
        return pointer
    }()
    let backtraceBuffer = UnsafeMutablePointer<UnsafeMutableRawPointer?>.allocate(capacity: AllocationTable.maxDepth + 1)
    let frameBuffer = UnsafeMutablePointer<UInt>.allocate(capacity: AllocationTable.maxDepth)
}

/// A `let` global: initialised once (before installing), then only read.
private let hookState = HookState()

private let mallocLogTypeAllocate: UInt32 = 2
private let mallocLogTypeDeallocate: UInt32 = 4
private let mallocLogTypeHasZone: UInt32 = 8

private typealias MallocLogger = @convention(c) (UInt32, UInt, UInt, UInt, UInt, UInt32) -> Void

/// Called by libmalloc. No allocation, no Swift collections, no logging in here.
private func mallocLoggerCallback(type: UInt32, arg1: UInt, arg2: UInt, arg3: UInt, result: UInt, skip: UInt32) {
    let hasZone = type & mallocLogTypeHasZone != 0
    let isAllocate = type & mallocLogTypeAllocate != 0
    let isDeallocate = type & mallocLogTypeDeallocate != 0
    let state = hookState
    os_unfair_lock_lock(state.lock)
    if isAllocate && isDeallocate { // realloc: old = arg2, new size = arg3, new = result
        state.table.remove(address: arg2)
        recordAllocation(state, address: result, size: arg3)
    } else if isAllocate {
        recordAllocation(state, address: result, size: hasZone ? arg2 : arg1)
    } else if isDeallocate {
        state.table.remove(address: hasZone ? arg2 : arg1)
    }
    os_unfair_lock_unlock(state.lock)
}

/// Samples about one allocation per `sampleInterval` bytes. Lock held by the caller.
private func recordAllocation(_ state: HookState, address: UInt, size: UInt) {
    state.countdown[0] -= Int(truncatingIfNeeded: size)
    guard state.countdown[0] <= 0, size >= AllocationTracker.minimumSize, address != 0 else { return }
    state.countdown[0] = AllocationTracker.sampleInterval

    // +1 frame: frame 0 is this callback, which says nothing about the app.
    let captured = Int(backtrace(state.backtraceBuffer, Int32(AllocationTable.maxDepth + 1)))
    let depth = captured > 1 ? captured - 1 : 0
    var index = 0
    while index < depth {
        state.frameBuffer[index] = UInt(bitPattern: state.backtraceBuffer[index + 1])
        index += 1
    }
    let stack = state.table.stackIndex(frames: state.frameBuffer, depth: depth)
    if stack < 0 {
        state.table.counters[0] += 1
        return
    }
    state.table.insert(address: address, size: size, stack: stack)
}

// MARK: - Tracker

/// Installs the hook and turns its tables into memory_hotspot reports.
/// `report()` runs on the monitor queue.
final class AllocationTracker {

    static let sampleInterval = 512 * 1024
    static let minimumSize: UInt = 256
    static let minimumReportBytes: UInt64 = 5 * 1_048_576
    static let maxReportsPerCheck = 3
    static let reportCooldown: TimeInterval = 10 * 60

    private var loggerVariable: UnsafeMutablePointer<MallocLogger?>?
    private var lastReport: [Int: Date] = [:]

    /// Installs the malloc hook. Logs and does nothing when the symbol is missing.
    func install() {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "malloc_logger") else { // RTLD_DEFAULT
            APIObservabilityLogger.log("APIAnalytics: malloc_logger not found, memory profiling is off")
            return
        }
        Self.warmUpCallbackPath()

        let variable = symbol.assumingMemoryBound(to: MallocLogger?.self)
        guard variable.pointee == nil else {
            APIObservabilityLogger.log("APIAnalytics: another malloc logger is installed, memory profiling is off")
            return
        }
        variable.pointee = mallocLoggerCallback
        loggerVariable = variable
        APIObservabilityLogger.log("APIAnalytics: memory profiling on (Debug / TestFlight only)")
    }

    /// Runs every branch of the callback once with a fake address, so lazy setup
    /// (globals, runtime metadata, symbol binding) happens now and never inside malloc.
    private static func warmUpCallbackPath() {
        let fake: UInt = 0x10
        let hasZone = mallocLogTypeHasZone
        mallocLoggerCallback(type: mallocLogTypeAllocate | hasZone, arg1: 0, arg2: UInt(sampleInterval), arg3: 0, result: fake, skip: 0)
        mallocLoggerCallback(type: mallocLogTypeAllocate | mallocLogTypeDeallocate | hasZone,
                             arg1: 0, arg2: fake, arg3: UInt(sampleInterval), result: fake, skip: 0)
        mallocLoggerCallback(type: mallocLogTypeDeallocate | hasZone, arg1: 0, arg2: fake, arg3: 0, result: 0, skip: 0)
        hookState.table.aggregate(sampleInterval: UInt(sampleInterval))
        hookState.countdown[0] = sampleInterval
    }

    /// Removes the hook. The tables stay allocated: the callback may still be
    /// running on another thread for a moment.
    func uninstall() {
        loggerVariable?.pointee = nil
        loggerVariable = nil
    }

    /// The biggest live stacks as memory_hotspot reports (top 3, >= 5 MB, each
    /// stack at most once per 10 min). Takes the lock only to sum the tables.
    func report(screen: String?, now: Date = Date()) -> [PerformanceEvent] {
        guard loggerVariable != nil else { return [] }
        let state = hookState
        os_unfair_lock_lock(state.lock)
        state.table.aggregate(sampleInterval: UInt(Self.sampleInterval))
        os_unfair_lock_unlock(state.lock)
        return events(from: state.table, screen: screen, now: now)
    }

    /// Reports for the stacks of an aggregated table, honouring the cooldown.
    func events(from table: AllocationTable, screen: String?, now: Date) -> [PerformanceEvent] {
        var events: [PerformanceEvent] = []
        for top in table.topStacks(minimumBytes: Self.minimumReportBytes, limit: Self.maxReportsPerCheck) {
            if let last = lastReport[top.stack], now.timeIntervalSince(last) < Self.reportCooldown { continue }
            lastReport[top.stack] = now
            events.append(PerformanceEvent(
                kind: .memoryHotspot,
                value: MemoryEventDetector.megabytes(top.bytes),
                screen: screen,
                metrics: ["liveAllocations": .int(top.count), "sampled": .bool(true)],
                frames: table.frames(ofStack: top.stack).map(ThreadStackSampler.stripPointerAuthentication)
            ))
        }
        return events
    }
}
