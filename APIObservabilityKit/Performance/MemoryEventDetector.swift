//
//  MemoryEventDetector.swift
//  APIObservabilityKit
//
//  Memory spikes (checked every 5 s) and iOS memory warnings. Both report the
//  main thread's stack at that moment: it shows what the app was doing, not
//  necessarily the line that allocated (that needs `performanceProfiling`).
//

import Foundation

/// Finds sudden memory growth and memory pressure. Monitor queue only.
final class MemoryEventDetector {

    /// Footprint share of the memory limit that counts as a spike.
    static let limitShare = 0.5
    /// Growth between two 5 s checks that counts as a spike.
    static let growthBytes: UInt64 = 150 * 1_048_576
    static let minimumSpikeInterval: TimeInterval = 10 * 60

    private var previousFootprint: UInt64?
    private var lastSpike: Date?

    /// `true` when the footprint is a spike: half the limit or more, or 150 MB
    /// more than 5 s ago. `limit` is nil when iOS cannot tell it (Simulator).
    static func isSpike(footprint: UInt64, previous: UInt64?, limit: UInt64?) -> Bool {
        if let limit, limit > 0, Double(footprint) >= Double(limit) * limitShare {
            return true
        }
        if let previous, footprint > previous, footprint - previous >= growthBytes {
            return true
        }
        return false
    }

    /// Called every 5 s. `mainStack` is only called when there is something to report.
    func check(
        footprint: UInt64, limit: UInt64?, screen: String?,
        now: Date = Date(), mainStack: () -> [UInt64]
    ) -> PerformanceEvent? {
        let previous = previousFootprint
        previousFootprint = footprint
        guard Self.isSpike(footprint: footprint, previous: previous, limit: limit) else { return nil }
        if let lastSpike, now.timeIntervalSince(lastSpike) < Self.minimumSpikeInterval { return nil }
        lastSpike = now

        var metrics: [String: AnalyticsValue] = ["previousMb": .double(Self.megabytes(previous ?? 0))]
        if let limit { metrics["limitMb"] = .double(Self.megabytes(limit)) }
        return PerformanceEvent(
            kind: .memorySpike, value: Self.megabytes(footprint), screen: screen,
            metrics: metrics, frames: mainStack()
        )
    }

    /// Report for `UIApplication.didReceiveMemoryWarningNotification`.
    func warning(footprint: UInt64, limit: UInt64?, screen: String?, mainStack: [UInt64]) -> PerformanceEvent {
        var metrics: [String: AnalyticsValue] = [:]
        if let limit { metrics["limitMb"] = .double(Self.megabytes(limit)) }
        return PerformanceEvent(
            kind: .memoryWarning, value: Self.megabytes(footprint), screen: screen,
            metrics: metrics, frames: mainStack
        )
    }

    static func megabytes(_ bytes: UInt64) -> Double {
        PerformanceReportBuilder.roundedToTenth(Double(bytes) / ResourceReader.bytesPerMegabyte)
    }
}
