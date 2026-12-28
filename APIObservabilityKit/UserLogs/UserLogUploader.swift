//
//  UserLogUploader.swift
//  APIObservabilityKit
//

import Foundation

/// Sends one batch of log lines. Never blocks the caller.
struct UserLogUploader {

    enum Outcome {
        /// Stored by the server: delete the lines.
        case accepted(debugEnabled: Bool)
        /// Refused for good (4xx): delete the lines, they would be refused again.
        case rejected
        /// Offline, 408, 429 or 5xx: keep the lines and try again later.
        case retryLater
    }

    let url: URL
    let apiKey: String
    /// Injectable for tests. The default is not captured by the SDK's own network monitoring.
    var session: URLSession = AnalyticsUploader.session

    /// `https://host/api/v1/analytics/events` -> `https://host/api/v1/user-logs/batch`
    static func endpoint(analyticsEndpoint: URL) -> URL? {
        CrashReportUploader.crashesURL(analyticsEndpoint: analyticsEndpoint)?
            .deletingLastPathComponent().appendingPathComponent("user-logs/batch")
    }

    func send(_ batch: UserLogBatch, completion: @escaping (Outcome) -> Void) {
        guard let body = try? JSONEncoder().encode(batch) else { return completion(.rejected) }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "X-API-Key")
        request.httpBody = body
        session.dataTask(with: request) { data, response, _ in
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if (200..<300).contains(status) {
                let answer = data.flatMap { try? JSONDecoder().decode(UserLogBatchAnswer.self, from: $0) }
                completion(.accepted(debugEnabled: answer?.debugEnabled ?? false))
            } else if CrashReportUploader.shouldDelete(status: status) {
                APIObservabilityLogger.log("APIAnalytics: \(batch.logs.count) log line(s) rejected with HTTP \(status), dropped")
                completion(.rejected)
            } else {
                completion(.retryLater)
            }
        }.resume()
    }

    /// Seconds until the next upload: 2 s normally, doubled per failure in a row, at most 60 s.
    static func delay(failures: Int) -> TimeInterval {
        min(60, 2 * pow(2, Double(min(failures, 10))))
    }
}
