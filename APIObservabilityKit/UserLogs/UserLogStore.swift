//
//  UserLogStore.swift
//  APIObservabilityKit
//
//  Log lines waiting for upload:
//      <supportDirectory>/user-logs/<time>-<number>.jsonl
//
//  First line of a file: its owner (session and user). Then one JSON object per
//  log line. Each line is appended at once, so the last lines before a crash are
//  kept. One file is one upload. Not thread-safe: only used on `UserLogs`' queue.
//

import Foundation

final class UserLogStore {

    /// The backend accepts at most 200 lines per batch.
    static let maxLinesPerFile = 200
    static let maxBytesPerFile = 256 * 1024
    /// A device that stays offline loses its OLDEST lines above this size.
    static let maxTotalBytes = 5 * 1024 * 1024

    private struct OpenFile {
        let url: URL
        let handle: FileHandle
        let owner: UserLogOwner
        var lines = 0
        var bytes = 0
    }

    private let directory: URL
    private let maxTotalBytes: Int
    private var openFile: OpenFile?
    private var fileNumber = 0

    init(supportDirectory: URL, maxTotalBytes: Int = UserLogStore.maxTotalBytes) {
        directory = supportDirectory.appendingPathComponent("user-logs", isDirectory: true)
        self.maxTotalBytes = maxTotalBytes
    }

    /// Adds a line to the open file, or to a new one when the owner changed or the file is full.
    func append(_ entry: UserLogEntry, owner: UserLogOwner) {
        guard let data = Self.jsonLine(entry) else { return }
        if let file = openFile,
           file.owner != owner || file.lines >= Self.maxLinesPerFile || file.bytes >= Self.maxBytesPerFile {
            closeOpenFile()
        }
        if openFile == nil { openFile = makeFile(owner: owner) }
        do {
            try openFile?.handle.write(contentsOf: data)
            openFile?.lines += 1
            openFile?.bytes += data.count
        } catch {
            APIObservabilityLogger.log("APIAnalytics: could not save a log line: \(error.localizedDescription)")
        }
    }

    /// The oldest file to upload. The open file is closed for it only when it is the
    /// last one, so an offline device fills whole files instead of making many small ones.
    func nextFile() -> URL? {
        if let oldest = closedFiles().first { return oldest }
        closeOpenFile()
        return closedFiles().first
    }

    var isEmpty: Bool {
        openFile == nil && closedFiles().isEmpty
    }

    /// nil when the file is damaged. A line cut off by a crash is skipped.
    func read(_ file: URL) -> (owner: UserLogOwner, entries: [UserLogEntry])? {
        guard let lines = try? Data(contentsOf: file).split(separator: UInt8(ascii: "\n")),
              let first = lines.first,
              let owner = try? JSONDecoder().decode(UserLogOwner.self, from: first) else { return nil }
        let entries = lines.dropFirst().compactMap { try? JSONDecoder().decode(UserLogEntry.self, from: $0) }
        return entries.isEmpty ? nil : (owner, entries)
    }

    func remove(_ file: URL) {
        try? FileManager.default.removeItem(at: file)
    }

    func closeOpenFile() {
        try? openFile?.handle.close()
        openFile = nil
    }

    // MARK: - Files

    private func makeFile(owner: UserLogOwner) -> OpenFile? {
        removeOldestFilesAboveLimit()
        fileNumber += 1
        // Fixed width, so sorting by name is sorting by time.
        let name = String(format: "%014ld-%06ld.jsonl", Int(Date().timeIntervalSince1970 * 1000), fileNumber)
        let url = directory.appendingPathComponent(name)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Self.jsonLine(owner)?.write(to: url)
            let handle = try FileHandle(forWritingTo: url)
            try handle.seekToEnd()
            return OpenFile(url: url, handle: handle, owner: owner)
        } catch {
            APIObservabilityLogger.log("APIAnalytics: could not create a log file: \(error.localizedDescription)")
            return nil
        }
    }

    /// Oldest first.
    private func closedFiles() -> [URL] {
        let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey])
        return (files ?? [])
            .filter { $0.lastPathComponent != openFile?.url.lastPathComponent }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private func removeOldestFilesAboveLimit() {
        let files = closedFiles()
        var total = files.reduce(0) { $0 + Self.size(of: $1) }
        for file in files where total > maxTotalBytes {
            total -= Self.size(of: file)
            remove(file)
        }
    }

    private static func size(of file: URL) -> Int {
        (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
    }

    private static func jsonLine<Value: Encodable>(_ value: Value) -> Data? {
        guard var data = try? JSONEncoder().encode(value) else { return nil }
        data.append(UInt8(ascii: "\n"))
        return data
    }
}
