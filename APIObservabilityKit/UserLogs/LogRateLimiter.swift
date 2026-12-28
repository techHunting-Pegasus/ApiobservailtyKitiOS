//
//  LogRateLimiter.swift
//  APIObservabilityKit
//

import Foundation

/// Lets at most 200 lines per second through, so an app that prints in a loop
/// can never fill the disk, the network or the CPU. Not thread-safe: `UserLogs` holds a lock.
struct LogRateLimiter {

    static let maxLinesPerSecond = 200

    private var windowStart: TimeInterval = 0
    private var linesInWindow = 0
    private var droppedInWindow = 0

    /// Counts one line. `droppedBefore` is how many lines the previous second lost,
    /// reported once so the gap is visible in the dashboard.
    /// `now` is seconds of a clock that never jumps (system uptime).
    mutating func countLine(now: TimeInterval) -> (isAllowed: Bool, droppedBefore: Int) {
        var droppedBefore = 0
        if now - windowStart >= 1 {
            droppedBefore = droppedInWindow
            windowStart = now
            linesInWindow = 0
            droppedInWindow = 0
        }
        guard linesInWindow < Self.maxLinesPerSecond else {
            droppedInWindow += 1
            return (false, droppedBefore)
        }
        linesInWindow += 1
        return (true, droppedBefore)
    }
}
