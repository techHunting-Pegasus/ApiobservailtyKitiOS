//
//  PerformanceReportBuilder.swift
//  APIObservabilityKit
//
//  The JSON the backend expects for performance data, and how a detector's
//  finding becomes one. Frames and binary images use the same format as crash
//  reports, so the backend symbolicates both with the same code.
//

import Foundation

// MARK: - What a detector reports

/// The kinds the backend accepts (`kind` in the issue payload).
enum PerformanceKind: String, Codable {
    case leak
    case memoryHotspot = "memory_hotspot"
    case memorySpike = "memory_spike"
    case memoryWarning = "memory_warning"
    case cpuHotspot = "cpu_hotspot"
    case cpuException = "cpu_exception"
    case hang
    case batteryDrain = "battery_drain"
}

/// One problem found by a detector, before device details and images are added.
struct PerformanceEvent {
    let kind: PerformanceKind
    /// Unit depends on kind: MB (memory), % (CPU), CPU seconds (cpu_exception),
    /// ms (hang), %/h (battery). nil for leaks.
    var value: Double?
    var className: String?
    var screen: String?
    var metrics: [String: AnalyticsValue] = [:]
    /// Frame 0 first. Exact PC for sampled stacks, return addresses otherwise.
    var frames: [UInt64] = []
    /// Address of a method of the leaked class (the backend finds its file:line).
    var definitionAddress: UInt64?
    var occurredAt = Date()
    /// MetricKit stacks come from an earlier launch with their own images.
    var binaryImages: [CrashContext.BinaryImage]?
}

/// Device details sent with every sample and issue. Read once at start.
struct PerformanceDeviceContext {
    let appVersion: String
    let buildNumber: String
    let osVersion: String
    let deviceModel: String
    let anonymousId: String?
    let isDebug: Bool
}

// MARK: - Wire format

/// Body of `POST /api/v1/performance/issues` (one report per request).
struct PerformanceIssuePayload: Codable, Equatable {
    let reportId: String
    let kind: PerformanceKind
    let occurredAt: String
    var className: String?
    var screen: String?
    var value: Double?
    let metrics: [String: AnalyticsValue]
    var definitionAddress: String?
    let appVersion: String
    let buildNumber: String
    let osVersion: String
    let deviceModel: String
    var userId: String?
    var anonymousId: String?
    let isDebug: Bool
    let frames: [CrashReportPayload.Frame]
    let binaryImages: [CrashContext.BinaryImage]
}

/// One per-minute resource sample, as `POST /api/v1/performance/samples` expects.
struct PerformanceSample: Codable, Equatable {
    let sampleId: String
    let recordedAt: String
    var screen: String?
    let memoryMb: Double
    let cpuPercent: Double
    var batteryLevel: Double?
    let batteryState: String
    var batteryDrainPerHour: Double?
    let lowPowerMode: Bool
    let thermalState: String
    let appVersion: String
    let osVersion: String
    let deviceModel: String
    var anonymousId: String?
    /// nil for a guest, and in samples saved by older SDK versions.
    var userId: String?
    let isDebug: Bool
}

/// `{ "samples": [...] }`
struct PerformanceSampleBatch: Codable {
    let samples: [PerformanceSample]
}

// MARK: - Builder

/// Turns detector findings into payloads.
enum PerformanceReportBuilder {

    /// Builds the issue payload. A new `reportId` is made here and saved with the
    /// payload, so a retried upload keeps the same id and the backend skips duplicates.
    static func makeIssue(
        _ event: PerformanceEvent,
        device: PerformanceDeviceContext,
        images: [CrashContext.BinaryImage]
    ) -> PerformanceIssuePayload {
        let frames = Array(event.frames.prefix(ThreadStackSampler.maxFrames))
        return PerformanceIssuePayload(
            reportId: UUID().uuidString.lowercased(),
            kind: event.kind,
            occurredAt: AnalyticsFormat.timestamp(event.occurredAt),
            className: event.className,
            screen: event.screen,
            value: event.value.map(roundedToTenth),
            metrics: event.metrics,
            definitionAddress: event.definitionAddress.map(CrashContext.hex),
            appVersion: device.appVersion,
            buildNumber: device.buildNumber,
            osVersion: device.osVersion,
            deviceModel: device.deviceModel,
            userId: AnalyticsUserId.current(), // Set by APIAnalytics.setUserId; nil for a guest.
            anonymousId: device.anonymousId,
            isDebug: device.isDebug,
            frames: frames.map { CrashReportPayload.Frame(address: CrashContext.hex($0)) },
            binaryImages: CrashReportPayload.imagesContainingFrames(
                event.binaryImages ?? images,
                addresses: frames + [event.definitionAddress].compactMap { $0 }
            )
        )
    }

    /// One decimal is plenty for MB, %, ms; keeps the JSON short.
    static func roundedToTenth(_ value: Double) -> Double {
        (value * 10).rounded() / 10
    }
}

// MARK: - Loaded images

/// The process's binary images, read once and re-read only when an address
/// falls outside all of them (a framework loaded later with dlopen).
/// Only used on the monitor queue.
final class BinaryImageCache {

    private(set) var images: [CrashContext.BinaryImage] = []
    private let appBundlePath: String

    init(appBundlePath: String = Bundle.main.bundlePath) {
        self.appBundlePath = appBundlePath
    }

    /// The images, refreshed first if any of `addresses` is not inside one.
    func images(covering addresses: [UInt64]) -> [CrashContext.BinaryImage] {
        let missing = addresses.contains { address in !images.contains { $0.contains(address: address) } }
        if images.isEmpty || missing {
            images = CrashContext.loadedBinaryImages(appBundlePath: appBundlePath)
        }
        return images
    }

    /// `true` if the address is in the app's own code, not the SDK's: the first
    /// such frame is "the line in your app" for a CPU hotspot. Uses the cached
    /// list (call `images(covering:)` first) so a loop over many frames stays cheap.
    func isAppCode(_ address: UInt64) -> Bool {
        guard let image = images.first(where: { $0.contains(address: address) }) else {
            return false
        }
        return image.isApp && image.name != "APIObservabilityKit"
    }
}
