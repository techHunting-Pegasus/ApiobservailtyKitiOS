//
//  ThreadStackSampler.swift
//  APIObservabilityKit
//
//  Captures the stack of ANOTHER thread of the app: suspend it, read its
//  registers, walk the frame-pointer chain, resume it.
//
//  Why this is written so carefully: while the thread is suspended it may hold
//  the malloc lock (or any other lock). If this code allocated, printed or took a
//  lock in that window, it could wait forever for a thread that is frozen: the
//  app would deadlock. So between suspend and resume only plain loads, stores
//  and kernel calls happen, into a buffer allocated before the suspend.
//

import Darwin
import Foundation

/// Reads one thread's call stack: frame 0 is the exact PC, the rest are return addresses.
enum ThreadStackSampler {

    /// Most frames captured (the backend accepts 128).
    static let maxFrames = 128

    /// Removes pointer-authentication bits that arm64e signs into return
    /// addresses; without this the addresses fall in no binary image.
    static func stripPointerAuthentication(_ address: UInt64) -> UInt64 {
        #if arch(arm64)
        return address & 0x0000_000F_FFFF_FFFF
        #else
        return address
        #endif
    }

    /// The stack of `thread`, or [] when it is the calling thread (a thread cannot
    /// suspend itself and keep running) or any kernel call fails.
    static func captureStack(of thread: thread_t) -> [UInt64] {
        let current = mach_thread_self()
        defer { mach_port_deallocate(mach_task_self_, current) }
        guard thread != current else { return [] }

        // Allocated BEFORE suspending: no allocation may happen while suspended.
        let buffer = UnsafeMutablePointer<UInt64>.allocate(capacity: maxFrames)
        defer { buffer.deallocate() }

        guard thread_suspend(thread) == KERN_SUCCESS else { return [] }
        let count = walkSuspendedThread(thread, into: buffer)
        thread_resume(thread) // Always resumed, whatever the walk returned.

        return (0..<count).map { stripPointerAuthentication(buffer[$0]) }
    }

    /// Fills `buffer` with PC + return addresses of a SUSPENDED thread and returns
    /// how many were written. No allocation, no locks, no logging in here.
    private static func walkSuspendedThread(_ thread: thread_t, into buffer: UnsafeMutablePointer<UInt64>) -> Int {
        guard let registers = programCounterAndFramePointer(of: thread) else { return 0 }
        buffer[0] = registers.pc
        var count = 1
        var framePointer = registers.fp

        while count < maxFrames, framePointer != 0, framePointer % 8 == 0 {
            // A frame record is [previous frame pointer, return address].
            var record: (UInt64, UInt64) = (0, 0)
            guard readMemory(at: framePointer, into: &record) else { break }
            let (previous, returnAddress) = record
            if returnAddress == 0 { break }
            buffer[count] = returnAddress
            count += 1
            // The stack grows down, so callers' frames are at higher addresses.
            // Anything else means a corrupt chain: stop instead of looping.
            if previous <= framePointer { break }
            framePointer = previous
        }
        return count
    }

    /// Copies 16 bytes of this process's memory without faulting on a bad address.
    private static func readMemory(at address: UInt64, into record: inout (UInt64, UInt64)) -> Bool {
        var copied: vm_size_t = 0
        let size = vm_size_t(MemoryLayout<(UInt64, UInt64)>.size)
        let result = withUnsafeMutablePointer(to: &record) { pointer in
            vm_read_overwrite(
                mach_task_self_, vm_address_t(address), size,
                vm_address_t(UInt(bitPattern: pointer)), &copied
            )
        }
        return result == KERN_SUCCESS && copied == size
    }

    /// The thread's program counter and frame pointer registers.
    private static func programCounterAndFramePointer(of thread: thread_t) -> (pc: UInt64, fp: UInt64)? {
        #if arch(arm64)
        var state = arm_thread_state64_t()
        var count = mach_msg_type_number_t(MemoryLayout<arm_thread_state64_t>.size / MemoryLayout<UInt32>.size)
        let flavor = thread_state_flavor_t(ARM_THREAD_STATE64)
        let result = withUnsafeMutablePointer(to: &state) { pointer in
            pointer.withMemoryRebound(to: natural_t.self, capacity: Int(count)) {
                thread_get_state(thread, flavor, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        return (state.__pc, state.__fp)
        #elseif arch(x86_64)
        var state = x86_thread_state64_t()
        var count = mach_msg_type_number_t(MemoryLayout<x86_thread_state64_t>.size / MemoryLayout<UInt32>.size)
        let flavor = thread_state_flavor_t(x86_THREAD_STATE64)
        let result = withUnsafeMutablePointer(to: &state) { pointer in
            pointer.withMemoryRebound(to: natural_t.self, capacity: Int(count)) {
                thread_get_state(thread, flavor, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        return (state.__rip, state.__rbp)
        #else
        return nil
        #endif
    }
}
