//
//  ResourceSampler.swift
//  APIObservabilityKit
//
//  One sample per minute: memory, CPU, battery, Low Power Mode and thermal
//  state, tagged with the screen on display. This is what the dashboard's
//  Memory / CPU / Battery charts and "heaviest screens" tables are built from.
//

import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// Battery level and state at one moment.
struct BatteryReading: Equatable {
    /// 0...1, nil when unknown (the Simulator reports -1).
    let level: Double?
    /// unknown | unplugged | charging | full
    let state: String

    /// Converts UIKit's raw level: a negative level means "unknown".
    init(rawLevel: Float, state: String) {
        level = rawLevel < 0 ? nil : Double(rawLevel)
        self.state = state
    }

    #if canImport(UIKit)
    /// Reads UIDevice. Main thread only (UIKit).
    static func current() -> BatteryReading {
        let device = UIDevice.current
        let state: String
        switch device.batteryState {
        case .unplugged: state = "unplugged"
        case .charging: state = "charging"
        case .full: state = "full"
        default: state = "unknown"
        }
        return BatteryReading(rawLevel: device.batteryLevel, state: state)
    }
    #endif
}

/// Battery drain in %/hour since the device was unplugged.
///
/// Why "since unplugged": the level only moves in 1 % steps, so a drain is only
/// meaningful over a longer window, and it restarts whenever charging resets it.
struct BatteryDrainTracker {

    /// Shorter windows give noisy numbers (a single 1 % step looks huge).
    static let minimumWindow: TimeInterval = 10 * 60

    private var start: (level: Double, time: Date)?

    /// Feeds one reading and returns the drain, or nil when it cannot be told yet.
    mutating func update(_ reading: BatteryReading, at now: Date) -> Double? {
        guard reading.state == "unplugged", let level = reading.level else {
            start = nil // Charging, full or unknown: the next unplug starts a new window.
            return nil
        }
        guard let start else {
            self.start = (level, now)
            return nil
        }
        let hours = now.timeIntervalSince(start.time) / 3600
        guard hours * 3600 >= Self.minimumWindow, level < start.level else { return nil }
        return (start.level - level) * 100 / hours
    }
}

/// Builds the per-minute samples and the battery_drain reports. Monitor queue only.
final class ResourceSampler {

    /// Drain that is worth a report: a full battery would last 5 hours or less.
    static let drainReportThreshold = 20.0
    static let drainReportInterval: TimeInterval = 60 * 60

    private let device: PerformanceDeviceContext
    private var drainTracker = BatteryDrainTracker()
    private var lastDrainReport: [String: Date] = [:]

    init(device: PerformanceDeviceContext) {
        self.device = device
    }

    /// One sample from the readers plus the battery reading taken on main.
    func makeSample(battery: BatteryReading, screen: String?, now: Date = Date()) -> PerformanceSample {
        PerformanceSample(
            sampleId: UUID().uuidString.lowercased(),
            recordedAt: AnalyticsFormat.timestamp(now),
            screen: screen,
            memoryMb: ResourceReader.memoryFootprintMb(),
            cpuPercent: ResourceReader.cpuPercent(),
            batteryLevel: battery.level.map { ($0 * 100).rounded() / 100 },
            batteryState: battery.state,
            batteryDrainPerHour: drainTracker.update(battery, at: now).map(PerformanceReportBuilder.roundedToTenth),
            lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled,
            thermalState: Self.thermalStateName(ProcessInfo.processInfo.thermalState),
            appVersion: device.appVersion,
            osVersion: device.osVersion,
            deviceModel: device.deviceModel,
            anonymousId: device.anonymousId,
            userId: AnalyticsUserId.current(),
            isDebug: device.isDebug
        )
    }

    /// A battery_drain report for a high drain, at most once per hour per screen.
    func drainReport(for sample: PerformanceSample, now: Date = Date()) -> PerformanceEvent? {
        guard let drain = sample.batteryDrainPerHour, drain >= Self.drainReportThreshold else { return nil }
        let key = sample.screen ?? ""
        if let last = lastDrainReport[key], now.timeIntervalSince(last) < Self.drainReportInterval {
            return nil
        }
        lastDrainReport[key] = now
        return PerformanceEvent(kind: .batteryDrain, value: drain, screen: sample.screen)
    }

    /// The names the backend accepts.
    static func thermalStateName(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        default: return "nominal"
        }
    }
}
