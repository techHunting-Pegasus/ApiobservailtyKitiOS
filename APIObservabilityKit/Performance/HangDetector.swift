//
//  HangDetector.swift
//  APIObservabilityKit
//
//  Main-thread watchdog. Every second the monitor queue sends the main thread a
//  tiny block ("ping"). If the block has not run after 2 s, the main thread is
//  stuck: its stack is captured right then (it shows what is blocking), and
//  when the block finally runs the hang is reported with its duration.
//

import Darwin
import Foundation

/// Detects main-thread hangs of 2 s or more. Monitor queue only.
final class HangDetector {

    static let threshold: TimeInterval = 2
    /// At most one report per 30 s, so a sluggish app does not flood the backend.
    static let minimumReportInterval: TimeInterval = 30

    private let mainThread: thread_t
    private var pingSentAt: Date?
    /// The main thread's stack while it is stuck; nil when it is not.
    private(set) var hangStack: [UInt64]?
    private var lastReport: Date?
    private var isInBackground = false

    /// `mainThread` is the main thread's port, captured on the main thread at start.
    init(mainThread: thread_t) {
        self.mainThread = mainThread
    }

    /// Called every second. Returns true when a new ping must be sent to main.
    /// Only one ping is in flight at a time, so a long hang is one hang.
    /// The caller also calls `checkStuck` `threshold` seconds after each ping, so a
    /// hang is caught exactly at 2 s and not up to a second later (when the
    /// block may already have ended and its stack would be lost).
    func tick(now: Date = Date()) -> Bool {
        guard !isInBackground else { return false }
        guard pingSentAt != nil else {
            pingSentAt = now
            return true
        }
        checkStuck(now: now)
        return false
    }

    /// Captures the main stack once if the current ping is unanswered for 2 s.
    func checkStuck(now: Date = Date()) {
        guard let pingSentAt, hangStack == nil, now.timeIntervalSince(pingSentAt) >= Self.threshold else { return }
        // Captured while main is still stuck: this is the blocking code.
        hangStack = ThreadStackSampler.captureStack(of: mainThread)
    }

    /// The ping ran on main at `answeredAt`. Returns a hang report if main was stuck.
    func pongReceived(at answeredAt: Date, screen: String?) -> PerformanceEvent? {
        defer {
            pingSentAt = nil
            hangStack = nil
        }
        guard let pingSentAt, let stack = hangStack, !stack.isEmpty else { return nil }
        // Main answered in time, but the answer reached this queue after `checkStuck`: no hang.
        let duration = answeredAt.timeIntervalSince(pingSentAt)
        guard duration >= Self.threshold else { return nil }
        if let lastReport, answeredAt.timeIntervalSince(lastReport) < Self.minimumReportInterval { return nil }
        lastReport = answeredAt
        return PerformanceEvent(kind: .hang, value: (duration * 1000).rounded(), screen: screen, frames: stack)
    }

    /// In the background iOS may not run main at all: that is not a hang.
    func setInBackground(_ inBackground: Bool) {
        isInBackground = inBackground
        pingSentAt = nil
        hangStack = nil
    }
}
