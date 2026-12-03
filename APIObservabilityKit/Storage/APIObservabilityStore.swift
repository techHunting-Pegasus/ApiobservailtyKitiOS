//
//  APIObservabilityStore.swift
//  APIObservabilityKit
//
//  Created by Ishpreet singh on 06/10/26.
//

import Foundation

/// Pending API logs waiting for upload.
///
/// Each log is also written to its own small file, so logs survive an app
/// kill and are uploaded on the next launch (before, they lived only in
/// memory and were lost). The store is capped by count and by bytes; when
/// full, the oldest logs are dropped first, so memory and disk stay bounded
/// even if the device is offline for days.
///
/// All state is touched only on `queue`, so the store is thread-safe.
final class APIObservabilityStore: @unchecked Sendable {

    static let shared = APIObservabilityStore()

    /// Upper bounds for pending logs (memory and disk).
    static let maxLogCount = 500
    static let maxTotalBytes = 5_000_000

    private struct StoredLog {
        let log: APIRequestLog
        let fileURL: URL?
        let byteCount: Int
    }

    private let queue =
        DispatchQueue(
            label: "com.apiobservability.store",
            qos: .utility
        )

    private var logs: [StoredLog] = []
    private var totalBytes = 0
    private let directory: URL?

    /// - Parameter directory: where log files live; `nil` keeps logs in
    ///   memory only (used when no writable directory exists).
    init(directory: URL? = APIObservabilityStore.defaultDirectory) {
        self.directory = directory
        queue.async { [weak self] in
            self?.loadSavedLogs()
        }
    }

    func save(
        _ log: APIRequestLog
    ) {

        queue.async { [weak self] in

            guard let self else {
                return
            }

            let data = (try? Self.encoder.encode(log)) ?? Data()
            guard data.count <= Self.maxTotalBytes else {
                APIObservabilityLogger.log(
                    "APIObservability: log \(log.requestId) dropped, larger than the store limit"
                )
                return
            }

            let fileURL = self.write(data, for: log)
            self.logs.append(StoredLog(log: log, fileURL: fileURL, byteCount: data.count))
            self.totalBytes += data.count
            self.dropOldestIfOverLimit()

            APIObservabilityLogger.log(
                "APIObservability: stored log \(log.requestId)"
            )

            APIObservability.shared.uploadPendingLogsIfBatchReady(
                pendingLogCount: self.logs.count
            )
        }
    }

    func pendingLogs(limit: Int) -> [APIRequestLog] {

        queue.sync {
            Array(logs.prefix(limit).map(\.log))
        }
    }

    func remove(
        requestIds: Set<String>
    ) {

        queue.async { [weak self] in
            self?.removeStored { requestIds.contains($0.log.requestId) }
        }
    }

    func removeAll() {

        queue.sync {
            removeStored { _ in true }
        }
    }

    // MARK: - Private (always on `queue`)

    private func removeStored(where shouldRemove: (StoredLog) -> Bool) {
        var kept: [StoredLog] = []
        for stored in logs {
            if shouldRemove(stored) {
                deleteFile(stored.fileURL)
                totalBytes -= stored.byteCount
            } else {
                kept.append(stored)
            }
        }
        logs = kept
    }

    private func dropOldestIfOverLimit() {
        while logs.count > Self.maxLogCount || totalBytes > Self.maxTotalBytes,
              let oldest = logs.first {
            deleteFile(oldest.fileURL)
            totalBytes -= oldest.byteCount
            logs.removeFirst()
        }
    }

    /// Writes one log file. Returns `nil` (memory only) if the disk fails,
    /// so a full disk never stops logging or affects the app.
    private func write(_ data: Data, for log: APIRequestLog) -> URL? {
        guard let directory else { return nil }
        // File names sort by time, so a restart restores the original order.
        let name = String(format: "%.6f", log.startedAt.timeIntervalSince1970)
            + "-" + log.id.uuidString + ".json"
        let fileURL = directory.appendingPathComponent(name)
        do {
            try Self.prepare(directory)
            try data.write(to: fileURL, options: [.atomic, Self.writeProtection])
            return fileURL
        } catch {
            APIObservabilityLogger.log(
                "APIObservability: could not save log to disk: \(error.localizedDescription)"
            )
            return nil
        }
    }

    private func deleteFile(_ fileURL: URL?) {
        guard let fileURL else { return }
        try? FileManager.default.removeItem(at: fileURL)
    }

    private func loadSavedLogs() {
        guard let directory,
              let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path)
        else {
            return
        }
        for name in names.sorted() where name.hasSuffix(".json") {
            let fileURL = directory.appendingPathComponent(name)
            guard let data = try? Data(contentsOf: fileURL),
                  let log = try? Self.decoder.decode(APIRequestLog.self, from: data)
            else {
                deleteFile(fileURL) // unreadable leftovers would block nothing, but waste space
                continue
            }
            logs.append(StoredLog(log: log, fileURL: fileURL, byteCount: data.count))
            totalBytes += data.count
        }
        dropOldestIfOverLimit()
    }

    // MARK: - Files

    static var defaultDirectory: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("APIObservability", isDirectory: true)
            .appendingPathComponent("pending-logs", isDirectory: true)
    }

    /// Creates the folder and keeps it out of iCloud/iTunes backups.
    private static func prepare(_ directory: URL) throws {
        guard !FileManager.default.fileExists(atPath: directory.path) else { return }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutableDirectory = directory
        try? mutableDirectory.setResourceValues(values)
    }

    /// Readable after the first unlock, so a next-launch upload works even
    /// if the app starts in the background (design section 7.3).
    private static var writeProtection: Data.WritingOptions {
        #if os(iOS) || os(tvOS) || os(watchOS)
        return .completeFileProtectionUntilFirstUserAuthentication
        #else
        return []
        #endif
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}
