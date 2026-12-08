//
//  PlayerUploader.swift
//  APIObservabilityKit
//
//  Sends pending playbacks, 20 per request, to POST /api/v1/player/playbacks.
//  Same rules as crash and performance reports: delete on 2xx and on 4xx
//  (except 408/429, the data would be rejected again), keep on network errors,
//  408, 429 and 5xx. A failed upload is retried later with a growing delay.
//

import Foundation

/// Uploads what `PlayerStore` holds. Never blocks the caller.
struct PlayerUploader {

    static let maxPlaybacksPerRequest = 20

    let url: URL
    let apiKey: String
    private let session: URLSession

    /// `session` is injectable for tests. The default has no protocol classes, so
    /// the SDK's network monitoring never captures the SDK's own requests.
    init(url: URL, apiKey: String, session: URLSession = AnalyticsUploader.session) {
        self.url = url
        self.apiKey = apiKey
        self.session = session
    }

    /// `https://host/api/v1/analytics/events` -> `https://host/api/v1/player/playbacks`.
    static func endpoint(analyticsEndpoint: URL) -> URL? {
        guard let crashes = CrashReportUploader.crashesURL(analyticsEndpoint: analyticsEndpoint) else { return nil }
        return crashes.deletingLastPathComponent()
            .appendingPathComponent("player")
            .appendingPathComponent("playbacks")
    }

    /// Sends batches until the store is empty or one fails. `queue` is where the
    /// store is touched; `completion(success)` runs there. `success == false` means
    /// "retry later".
    func uploadPending(from store: PlayerStore, queue: DispatchQueue, completion: @escaping (Bool) -> Void) {
        let files = Array(store.pendingFiles().prefix(Self.maxPlaybacksPerRequest))
        guard !files.isEmpty else { return completion(true) }

        var playbacks: [PlayerPlaybackPayload] = []
        for file in files {
            if let data = try? Data(contentsOf: file),
               let playback = try? JSONDecoder().decode(PlayerPlaybackPayload.self, from: data) {
                playbacks.append(playback)
            } else {
                store.remove(file) // Unreadable: it could never be sent.
            }
        }
        guard !playbacks.isEmpty,
              let body = try? JSONEncoder().encode(PlayerPlaybackBatch(playbacks: playbacks)) else {
            return completion(true)
        }

        post(body) { status, error in
            queue.async {
                Self.log(count: playbacks.count, status: status, error: error)
                guard CrashReportUploader.shouldDelete(status: status) else { return completion(false) }
                files.forEach(store.remove)
                self.uploadPending(from: store, queue: queue, completion: completion)
            }
        }
    }

    /// Wait before the next try after `failures` failed uploads in a row:
    /// 5 s, 10 s, 20 s ... capped at 10 minutes, so an offline device stays quiet.
    static func retryDelay(failures: Int) -> TimeInterval {
        guard failures > 0 else { return 0 }
        let delay = 5 * pow(2, Double(min(failures - 1, 10)))
        return min(delay, 10 * 60)
    }

    // MARK: - Helpers

    private func post(_ body: Data, completion: @escaping (Int, Error?) -> Void) {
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
    private static func log(count: Int, status: Int, error: Error?) {
        if (200..<300).contains(status) {
            APIObservabilityLogger.log("APIAnalytics: uploaded \(count) player playback(s) (HTTP \(status))")
        } else if CrashReportUploader.shouldDelete(status: status) {
            APIObservabilityLogger.log("APIAnalytics: \(count) player playback(s) rejected with HTTP \(status), dropped")
        } else {
            let reason = error?.localizedDescription ?? "HTTP \(status)"
            APIObservabilityLogger.log("APIAnalytics: \(count) player playback(s) not sent (\(reason)), will retry")
        }
    }
}
