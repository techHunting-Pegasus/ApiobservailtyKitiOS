//
//  PerformanceStore.swift
//  APIObservabilityKit
//
//  Performance data waiting for upload, on disk so nothing is lost when the app
//  is killed or offline:
//      <supportDirectory>/pending-performance/samples.json      (max 2,000 samples)
//      <supportDirectory>/pending-performance/issues/<id>.json  (max 50 reports)
//      <supportDirectory>/pending-performance/open-hang.json    (only while the app is frozen)
//  Both caps drop the OLDEST data, so a device that stays offline for days
//  never fills the disk. Only used on the monitor queue (not thread-safe).
//

import Foundation

/// Files of samples and issue reports not uploaded yet.
struct PerformanceStore {

    /// About 33 hours of one-per-minute samples.
    static let maxSamples = 2_000
    static let maxIssueFiles = 50

    let directory: URL
    var samplesURL: URL { directory.appendingPathComponent("samples.json") }
    var issuesDirectory: URL { directory.appendingPathComponent("issues", isDirectory: true) }

    /// `<supportDirectory>/pending-performance/`
    init(supportDirectory: URL) {
        directory = supportDirectory.appendingPathComponent("pending-performance", isDirectory: true)
    }

    // MARK: - Samples

    /// Every pending sample, oldest first. [] when there is no (readable) file.
    func loadSamples() -> [PerformanceSample] {
        guard let data = try? Data(contentsOf: samplesURL) else { return [] }
        return (try? JSONDecoder().decode([PerformanceSample].self, from: data)) ?? []
    }

    /// Adds samples and keeps the newest `maxSamples`.
    func append(_ samples: [PerformanceSample]) {
        write(Array((loadSamples() + samples).suffix(Self.maxSamples)))
    }

    /// Removes uploaded (or rejected) samples by id. false when the file could not be written.
    @discardableResult
    func removeSamples(ids: Set<String>) -> Bool {
        write(loadSamples().filter { !ids.contains($0.sampleId) })
    }

    @discardableResult
    private func write(_ samples: [PerformanceSample]) -> Bool {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try JSONEncoder().encode(samples).write(to: samplesURL, options: .atomic)
            return true
        } catch {
            APIObservabilityLogger.log("APIAnalytics: could not save performance samples: \(error.localizedDescription)")
            return false
        }
    }

    // MARK: - Open hang

    private var openHangURL: URL { directory.appendingPathComponent("open-hang.json") }

    /// Saves a hang that is still going on. Kept apart from `issues`, so it is only
    /// uploaded when the app never recovered from it.
    func saveOpenHang(_ hang: PerformanceIssuePayload) {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try JSONEncoder().encode(hang).write(to: openHangURL, options: .atomic)
        } catch {
            APIObservabilityLogger.log("APIAnalytics: could not save the open hang: \(error.localizedDescription)")
        }
    }

    func removeOpenHang() {
        remove(openHangURL)
    }

    /// At launch: a hang still open means the app was killed while frozen, so report it.
    func reportOpenHangOfLastRun() {
        guard let data = try? Data(contentsOf: openHangURL) else { return }
        removeOpenHang()
        guard let hang = try? JSONDecoder().decode(PerformanceIssuePayload.self, from: data) else { return }
        save(hang)
    }

    // MARK: - Issues

    /// Writes the report as `issues/<reportId>.json`, then trims to `maxIssueFiles`.
    func save(_ issue: PerformanceIssuePayload) {
        do {
            try FileManager.default.createDirectory(at: issuesDirectory, withIntermediateDirectories: true)
            let url = issuesDirectory.appendingPathComponent("\(issue.reportId).json")
            try JSONEncoder().encode(issue).write(to: url, options: .atomic)
        } catch {
            APIObservabilityLogger.log("APIAnalytics: could not save performance report: \(error.localizedDescription)")
            return
        }
        for oldFile in issueFiles().dropLast(Self.maxIssueFiles) {
            remove(oldFile)
        }
    }

    /// Pending report files, oldest first.
    func issueFiles() -> [URL] {
        // Same ordering rules as the pending crash reports.
        PendingCrashStore(directory: issuesDirectory).files()
    }

    func remove(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
    }
}

extension PendingCrashStore {
    /// A store over any directory, to reuse its "oldest first" file listing.
    init(directory: URL) {
        self.directory = directory
    }
}
