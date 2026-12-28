//
//  MetricKitReceiver.swift
//  APIObservabilityKit
//
//  iOS itself watches the app for CPU exceptions (too much CPU over a long
//  time) and hangs, and hands the diagnostics to MetricKit subscribers, often
//  on the next launch. This turns them into cpu_exception and hang reports.
//
//  MetricKit stacks come as JSON frames with binaryUUID + offset. They are
//  converted to the same frames + binaryImages format as every other report,
//  so the backend symbolicates them with the app's dSYMs.
//

import Foundation
#if os(iOS)
import MetricKit
#endif

/// Pure conversion of a MetricKit call stack tree (unit tested on macOS).
enum MetricKitStackConverter {

    /// Frames (frame 0 first) and the images they belong to, from
    /// `MXCallStackTree.jsonRepresentation()`. nil when the JSON has no frames.
    /// `appImageUUIDs`: uppercase UUIDs of the app's own images (isApp).
    static func convert(
        callStackTree json: Data, appImageUUIDs: Set<String>
    ) -> (frames: [UInt64], images: [CrashContext.BinaryImage])? {
        guard
            let root = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
            let stacks = root["callStacks"] as? [[String: Any]],
            let stack = stacks.first(where: { $0["threadAttributed"] as? Bool == true }) ?? stacks.first,
            let firstFrame = (stack["callStackRootFrames"] as? [[String: Any]])?.first
        else {
            return nil
        }
        let frames = framesFollowingFirstChild(from: firstFrame)
        guard !frames.isEmpty else { return nil }
        return (frames.map(\.address), images(for: frames, appImageUUIDs: appImageUUIDs))
    }

    /// One frame of the JSON.
    struct Frame {
        let address: UInt64
        let offset: UInt64
        let uuid: String
        let name: String
    }

    /// The root frame is the innermost call; each `subFrames[0]` is its caller.
    private static func framesFollowingFirstChild(from first: [String: Any]) -> [Frame] {
        var frames: [Frame] = []
        var node: [String: Any]? = first
        while let current = node, frames.count < ThreadStackSampler.maxFrames {
            if let frame = frame(from: current) { frames.append(frame) }
            node = (current["subFrames"] as? [[String: Any]])?.first
        }
        return frames
    }

    private static func frame(from json: [String: Any]) -> Frame? {
        guard
            let address = (json["address"] as? NSNumber)?.uint64Value,
            let offset = (json["offsetIntoBinaryTextSegment"] as? NSNumber)?.uint64Value,
            let uuid = json["binaryUUID"] as? String, address >= offset
        else {
            return nil
        }
        return Frame(address: address, offset: offset, uuid: uuid.uppercased(), name: json["binaryName"] as? String ?? "unknown")
    }

    /// One image per UUID: load address = address - offset. The size is not in
    /// the JSON, so it covers up to the highest frame seen (enough for lookup).
    private static func images(for frames: [Frame], appImageUUIDs: Set<String>) -> [CrashContext.BinaryImage] {
        var order: [String] = []
        var byUUID: [String: (frame: Frame, end: UInt64)] = [:]
        for frame in frames {
            let end = frame.offset + 1
            if let known = byUUID[frame.uuid] {
                byUUID[frame.uuid] = (known.frame, max(known.end, end))
            } else {
                byUUID[frame.uuid] = (frame, end)
                order.append(frame.uuid)
            }
        }
        return order.compactMap { uuid in
            guard let entry = byUUID[uuid] else { return nil }
            return CrashContext.BinaryImage(
                name: entry.frame.name, uuid: uuid,
                loadAddress: CrashContext.hex(entry.frame.address - entry.frame.offset),
                size: CrashContext.hex(entry.end), isApp: appImageUUIDs.contains(uuid)
            )
        }
    }
}

#if os(iOS)
/// Receives MetricKit diagnostics and forwards them as reports. Lives as long as the monitor.
final class MetricKitReceiver: NSObject, MXMetricManagerSubscriber {

    private let appImageUUIDs: () -> Set<String>
    private let report: (PerformanceEvent) -> Void

    /// `report` is called on MetricKit's queue; the monitor hops to its own queue.
    init(appImageUUIDs: @escaping () -> Set<String>, report: @escaping (PerformanceEvent) -> Void) {
        self.appImageUUIDs = appImageUUIDs
        self.report = report
        super.init()
        MXMetricManager.shared.add(self)
    }

    func stop() {
        MXMetricManager.shared.remove(self)
    }

    /// Diagnostics of earlier launches (or this one, on iOS 15+).
    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        let uuids = appImageUUIDs()
        for payload in payloads {
            for diagnostic in payload.cpuExceptionDiagnostics ?? [] {
                let seconds = diagnostic.totalCPUTime.converted(to: .seconds).value
                forward(.cpuException, value: seconds, tree: diagnostic.callStackTree, uuids: uuids)
            }
            for diagnostic in payload.hangDiagnostics ?? [] {
                let milliseconds = diagnostic.hangDuration.converted(to: .milliseconds).value
                forward(.hang, value: milliseconds, tree: diagnostic.callStackTree, uuids: uuids)
            }
        }
    }

    private func forward(_ kind: PerformanceKind, value: Double, tree: MXCallStackTree, uuids: Set<String>) {
        guard let stack = MetricKitStackConverter.convert(callStackTree: tree.jsonRepresentation(), appImageUUIDs: uuids) else {
            APIObservabilityLogger.log("APIAnalytics: MetricKit \(kind.rawValue) without a usable stack, skipped")
            return
        }
        report(PerformanceEvent(
            kind: kind, value: value, metrics: ["source": .string("metrickit")],
            frames: stack.frames, binaryImages: stack.images
        ))
    }
}
#endif
