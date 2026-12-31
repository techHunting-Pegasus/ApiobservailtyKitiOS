//
//  AnalyticsEventStore.swift
//  APIObservabilityKit
//

import Foundation

/// Pending events, saved to disk so they survive an app kill.
///
/// The file has one JSON event per line (JSON Lines), so a new event only adds one line.
/// Rewriting every pending event each time got slower with each event kept offline.
/// Not thread-safe: only `APIAnalytics` uses it, on its serial queue.
final class AnalyticsEventStore {

    private static let maxEvents = 1_000
    /// Extra events allowed before the oldest are dropped, so a full store does not
    /// rewrite its file for every new event.
    private static let trimSlack = 100

    private(set) var events: [PendingAnalyticsEvent]
    private let fileURL: URL

    init(fileURL: URL = AnalyticsEventStore.defaultFileURL) {
        self.fileURL = fileURL
        let data = (try? Data(contentsOf: fileURL)) ?? Data()
        events = data.split(separator: Self.newline).compactMap {
            try? JSONDecoder().decode(PendingAnalyticsEvent.self, from: $0)
        }
        importOldFile()
        // The app was killed while writing the last line: the next event must not join it.
        if let lastByte = data.last, lastByte != Self.newline { save() }
    }

    func append(_ event: PendingAnalyticsEvent) {
        events.append(event)
        // Drop the oldest events when the device has been offline for a long time.
        if events.count > Self.maxEvents + Self.trimSlack {
            events.removeFirst(events.count - Self.maxEvents)
            save()
        } else {
            appendLine(event)
        }
    }

    func remove(eventIds: Set<String>) {
        events.removeAll { eventIds.contains($0.event.eventId) }
        save()
    }

    // MARK: - File

    private static let newline = UInt8(ascii: "\n")

    private func appendLine(_ event: PendingAnalyticsEvent) {
        // Fails when there is no file yet: `save` creates it.
        guard let handle = try? FileHandle(forWritingTo: fileURL) else { return save() }
        defer { try? handle.close() }
        do {
            try handle.seekToEnd()
            try handle.write(contentsOf: Self.line(event))
        } catch {
            logSaveError(error)
        }
    }

    private func save() {
        do {
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            var data = Data()
            for event in events { data.append(try Self.line(event)) }
            try data.write(to: fileURL, options: .atomic)
        } catch {
            logSaveError(error)
        }
    }

    private static func line(_ event: PendingAnalyticsEvent) throws -> Data {
        try JSONEncoder().encode(event) + [newline]
    }

    private func logSaveError(_ error: Error) {
        APIObservabilityLogger.write("APIAnalytics: could not save pending events: \(error.localizedDescription)")
    }

    /// Older SDK versions kept the events in one JSON array. Without this, events still
    /// waiting when the app updates would be lost.
    private func importOldFile() {
        let oldFileURL = fileURL.deletingPathExtension().appendingPathExtension("json")
        guard let data = try? Data(contentsOf: oldFileURL) else { return }
        events = ((try? JSONDecoder().decode([PendingAnalyticsEvent].self, from: data)) ?? []) + events
        save()
        try? FileManager.default.removeItem(at: oldFileURL)
    }

    static var defaultFileURL: URL {
        // `first` instead of `[0]`: never trap, fall back to the temp directory.
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base
            .appendingPathComponent("APIObservability", isDirectory: true)
            .appendingPathComponent("analytics-events.jsonl")
    }
}
