//
//  PerformanceUploader.swift
//  APIObservabilityKit
//
//  Sends pending samples (batches of max 500) and then each pending issue report.
//  Same rules as crash reports: delete on 2xx and on 4xx (except 408/429, the
//  data would be rejected again), keep on network errors, 408, 429 and 5xx.
//

import Foundation

/// Uploads what `PerformanceStore` holds. Never blocks the caller.
struct PerformanceUploader {

    /// The backend accepts at most 500 samples per request.
    static let maxSamplesPerRequest = 500

    let samplesURL: URL
    let issuesURL: URL
    let apiKey: String
    private let session: URLSession

    /// `session` is injectable for tests. The default has no protocol classes, so
    /// the SDK's network monitoring never captures the SDK's own requests.
    init(samplesURL: URL, issuesURL: URL, apiKey: String, session: URLSession = AnalyticsUploader.session) {
        self.samplesURL = samplesURL
        self.issuesURL = issuesURL
        self.apiKey = apiKey
        self.session = session
    }

    /// Endpoints on the same server as the analytics endpoint, e.g.
    /// `https://host/api/v1/analytics/events` -> `https://host/api/v1/performance/samples`.
    static func endpoints(analyticsEndpoint: URL) -> (samples: URL, issues: URL)? {
        guard let crashes = CrashReportUploader.crashesURL(analyticsEndpoint: analyticsEndpoint) else { return nil }
        let base = crashes.deletingLastPathComponent().appendingPathComponent("performance")
        return (base.appendingPathComponent("samples"), base.appendingPathComponent("issues"))
    }

    /// Uploads samples, then issues. `queue` is where the store is touched (the
    /// monitor queue); `completion` runs there when everything has finished.
    func uploadPending(from store: PerformanceStore, queue: DispatchQueue, completion: @escaping () -> Void) {
        uploadNextSampleBatch(from: store, queue: queue) {
            self.uploadIssues(from: store, queue: queue, completion: completion)
        }
    }

    // MARK: - Samples

    /// Sends the oldest batch; on success continues with the next one. Stops at
    /// the first failure so an offline device does not loop.
    private func uploadNextSampleBatch(from store: PerformanceStore, queue: DispatchQueue, done: @escaping () -> Void) {
        let batch = Array(store.loadSamples().prefix(Self.maxSamplesPerRequest))
        guard !batch.isEmpty, let body = try? JSONEncoder().encode(PerformanceSampleBatch(samples: batch)) else {
            return done()
        }
        post(body, to: samplesURL) { status, error in
            queue.async {
                let shouldDelete = CrashReportUploader.shouldDelete(status: status)
                Self.log("\(batch.count) performance sample(s)", status: status, error: error)
                guard shouldDelete else { return done() }
                // Disk full: the same samples would be sent again and again without a pause.
                guard store.removeSamples(ids: Set(batch.map(\.sampleId))) else { return done() }
                self.uploadNextSampleBatch(from: store, queue: queue, done: done)
            }
        }
    }

    // MARK: - Issues

    /// Sends every pending report file, one request each.
    private func uploadIssues(from store: PerformanceStore, queue: DispatchQueue, completion: @escaping () -> Void) {
        let group = DispatchGroup()
        for file in store.issueFiles() {
            guard let body = try? Data(contentsOf: file) else { continue }
            group.enter()
            post(body, to: issuesURL) { status, error in
                queue.async {
                    if CrashReportUploader.shouldDelete(status: status) {
                        store.remove(file)
                    }
                    Self.log("performance report \(file.deletingPathExtension().lastPathComponent)", status: status, error: error)
                    group.leave()
                }
            }
        }
        group.notify(queue: queue, execute: completion)
    }

    // MARK: - Helpers

    private func post(_ body: Data, to url: URL, completion: @escaping (Int, Error?) -> Void) {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "X-API-Key")
        request.httpBody = body
        session.dataTask(with: request) { _, response, error in
            completion((response as? HTTPURLResponse)?.statusCode ?? 0, error)
        }.resume()
    }

    /// One console line per request, so a developer can see what happened.
    private static func log(_ what: String, status: Int, error: Error?) {
        if (200..<300).contains(status) {
            APIObservabilityLogger.log("APIAnalytics: uploaded \(what) (HTTP \(status))")
        } else if CrashReportUploader.shouldDelete(status: status) {
            APIObservabilityLogger.log("APIAnalytics: \(what) rejected with HTTP \(status), dropped")
        } else {
            let reason = error?.localizedDescription ?? "HTTP \(status)"
            APIObservabilityLogger.log("APIAnalytics: \(what) not sent (\(reason)), will retry")
        }
    }
}
