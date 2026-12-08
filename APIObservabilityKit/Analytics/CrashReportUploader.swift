//
//  CrashReportUploader.swift
//  APIObservabilityKit
//
//  Sends full crash reports (stack addresses + loaded binaries) to
//  `POST /api/v1/crashes`, where the backend turns them into readable stacks
//  with the app's uploaded dSYMs.
//
//  Flow on launch, when the previous run crashed:
//      marker + saved CrashContext -> CrashReportPayload -> file in pending-crashes/
//      -> upload every pending file -> delete it once the server has it (or rejects it).
//  Saving first means a report is never lost when the upload fails: it is retried
//  on the next launch, with the same crashId, so the backend can drop duplicates.
//

import Foundation

// MARK: - Payload

/// JSON body of `POST /api/v1/crashes` (backend contract).
struct CrashReportPayload: Codable, Equatable {

    /// One stack frame: the address only. The backend finds the function and line.
    struct Frame: Codable, Equatable {
        let address: String
    }

    let crashId: String
    let occurredAt: String
    let crashType: String
    var signal: String?
    var exceptionName: String?
    var reason: String?
    var appVersion: String?
    var buildNumber: String?
    var osVersion: String?
    var deviceModel: String?
    var userId: String?
    var anonymousId: String?
    let isDebug: Bool
    let frames: [Frame]
    let binaryImages: [CrashContext.BinaryImage]

    /// Most binary images per report (the backend accepts 512).
    static let maxImages = 512

    /// Builds the report for a crash. Returns nil when the marker has no stack
    /// (written by an older SDK): the backend needs at least one frame.
    /// `context` is the crashed launch's context, nil if that launch saved none.
    static func make(
        report: AnalyticsCrashReporter.Report,
        context: CrashContext?,
        anonymousId: String?,
        isDebug: Bool
    ) -> CrashReportPayload? {
        let addresses = Array(report.frames.prefix(AnalyticsCrashReporter.maxFrames))
        guard !addresses.isEmpty else { return nil }

        let properties = report.properties
        return CrashReportPayload(
            crashId: UUID().uuidString.lowercased(),
            occurredAt: AnalyticsFormat.timestamp(report.occurredAt),
            crashType: stringValue(properties["crash_type"]) ?? "signal",
            signal: stringValue(properties["signal"]),
            exceptionName: stringValue(properties["exception_name"]),
            reason: stringValue(properties["exception_reason"]),
            appVersion: context?.appVersion,
            buildNumber: context?.buildNumber,
            osVersion: context?.osVersion,
            deviceModel: context?.deviceModel,
            userId: AnalyticsUserId.current(), // Set by APIAnalytics.setUserId; nil for a guest.
            anonymousId: anonymousId,
            isDebug: isDebug,
            frames: addresses.map { Frame(address: CrashContext.hex($0)) },
            binaryImages: imagesContainingFrames(context?.binaryImages ?? [], addresses: addresses)
        )
    }

    /// Only the images a frame points into: a process loads hundreds of system
    /// libraries, and sending all of them would only make the report bigger.
    static func imagesContainingFrames(
        _ images: [CrashContext.BinaryImage], addresses: [UInt64]
    ) -> [CrashContext.BinaryImage] {
        let used = images.filter { image in
            addresses.contains { image.contains(address: $0) }
        }
        return Array(used.prefix(maxImages))
    }

    private static func stringValue(_ value: AnalyticsValue?) -> String? {
        if case .string(let text)? = value { return text }
        return nil
    }
}

extension CrashContext.BinaryImage {
    /// `true` if `address` lies in this image's code (`loadAddress ..< loadAddress + size`).
    func contains(address: UInt64) -> Bool {
        guard
            let start = UInt64(loadAddress.dropFirst(2), radix: 16),
            let length = UInt64(size.dropFirst(2), radix: 16)
        else {
            return false
        }
        return address >= start && address - start < length
    }
}

// MARK: - Pending reports on disk

/// Crash reports waiting to be uploaded, one JSON file each.
struct PendingCrashStore {

    /// Most reports kept; saving another removes the oldest. Keeps disk use bounded
    /// when the app crashes in a loop while the server is unreachable.
    static let maxFiles = 10

    let directory: URL

    /// `<supportDirectory>/pending-crashes/`
    init(supportDirectory: URL) {
        directory = supportDirectory.appendingPathComponent("pending-crashes", isDirectory: true)
    }

    /// Writes the report as `<crashId>.json`, then trims to `maxFiles`.
    func save(_ payload: CrashReportPayload) {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let url = directory.appendingPathComponent("\(payload.crashId).json")
            try JSONEncoder().encode(payload).write(to: url, options: .atomic)
        } catch {
            APIObservabilityLogger.log("APIAnalytics: could not save crash report: \(error.localizedDescription)")
            return
        }
        for oldFile in files().dropLast(Self.maxFiles) {
            remove(oldFile)
        }
    }

    /// Pending report files, oldest first.
    func files() -> [URL] {
        let keys: [URLResourceKey] = [.contentModificationDateKey]
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: keys
        )) ?? []
        return urls
            .filter { $0.pathExtension == "json" }
            .sorted { modificationDate($0) < modificationDate($1) }
    }

    func remove(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
    }

    private func modificationDate(_ url: URL) -> Date {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
    }
}

// MARK: - Upload

/// Uploads pending crash reports. Never blocks the caller: requests run on URLSession's queue.
struct CrashReportUploader {

    private let session: URLSession

    /// `session` is injectable for tests; the default is the analytics uploader's
    /// session, which has no protocol classes so the SDK never captures its own request.
    init(session: URLSession = AnalyticsUploader.session) {
        self.session = session
    }

    /// Sends every pending file. `completion` runs once all requests have finished.
    func uploadPending(
        from store: PendingCrashStore,
        to url: URL,
        apiKey: String,
        completion: (@Sendable () -> Void)? = nil
    ) {
        let group = DispatchGroup()
        for file in store.files() {
            guard let body = try? Data(contentsOf: file) else { continue }
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue(apiKey, forHTTPHeaderField: "X-API-Key")
            request.httpBody = body

            group.enter()
            session.dataTask(with: request) { _, response, error in
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                Self.handleResult(status: status, error: error, file: file, store: store)
                group.leave()
            }.resume()
        }
        group.notify(queue: .global(qos: .utility)) { completion?() }
    }

    /// Deletes the file when keeping it cannot help, and logs what happened.
    private static func handleResult(status: Int, error: Error?, file: URL, store: PendingCrashStore) {
        if shouldDelete(status: status) {
            store.remove(file)
        }
        if (200..<300).contains(status) {
            APIObservabilityLogger.log("APIAnalytics: crash report uploaded (HTTP \(status))")
        } else if shouldDelete(status: status) {
            APIObservabilityLogger.log("APIAnalytics: crash report rejected with HTTP \(status), dropped")
        } else {
            let reason = error?.localizedDescription ?? "HTTP \(status)"
            APIObservabilityLogger.log("APIAnalytics: crash report upload failed (\(reason)), will retry next launch")
        }
    }

    /// 2xx: the server has it. 4xx (except 408 timeout / 429 rate limit): the report
    /// is invalid and would be rejected again. Everything else (offline, 5xx): retry.
    static func shouldDelete(status: Int) -> Bool {
        switch status {
        case 200..<300: return true
        case 408, 429: return false
        case 400..<500: return true
        default: return false
        }
    }

    /// The crash endpoint on the same server as the analytics endpoint:
    /// `https://host/api/v1/analytics/events` -> `https://host/api/v1/crashes`.
    /// Anything in front of `/api/v1/` (a path prefix behind a proxy) is kept.
    static func crashesURL(analyticsEndpoint: URL) -> URL? {
        guard var components = URLComponents(url: analyticsEndpoint, resolvingAgainstBaseURL: false) else {
            return nil
        }
        let path = components.path
        let prefix = path.range(of: "/api/v1/").map { String(path[..<$0.lowerBound]) } ?? ""
        components.path = prefix + "/api/v1/crashes"
        components.query = nil
        return components.url
    }
}
