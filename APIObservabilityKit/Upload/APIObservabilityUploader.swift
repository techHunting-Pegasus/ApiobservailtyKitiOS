//
//  APIObservabilityUploader.swift
//  APIObservabilityKit
//
//  Created by Ishpreet singh on 06/10/26.
//

import Foundation

final class APIObservabilityUploader {
    
    static let shared =
    APIObservabilityUploader()
    
    private lazy var session: URLSession = {
        
        let configuration =
        URLSessionConfiguration.ephemeral
        
        // Important:
        // Monitoring API khud monitor nahi honi chahiye.
        configuration.protocolClasses = []
        
        return URLSession(
            configuration: configuration
        )
    }()
    
    private var isUploading = false
    private var uploadRequested = false
    private var inFlightLogCount = 0
    private var monitoringURL: URL?

    // Exponential backoff after failed uploads (network error, 408, 429,
    // 5xx). Before, a failing server was retried every interval forever.
    private var consecutiveFailures = 0
    private var retryNotBefore: Date?
    private static let maxBackoffSeconds: Double = 300
    
    private let queue =
    DispatchQueue(
        label: "com.apiobservability.uploader"
    )
    
    
    private init() {}
    
    func uploadPendingLogs(
        monitoringURL: URL,
        pendingLogCount: Int? = nil
    ) {
        
        queue.async { [weak self] in
            
            guard let self else {
                return
            }
            
            if let pendingLogCount {
                let batchSize =
                    APIObservability.shared.configuration?.batchSize ?? 20
                let waitingLogCount =
                    pendingLogCount - self.inFlightLogCount

                guard waitingLogCount >= batchSize else {
                    return
                }
            }

            self.monitoringURL = monitoringURL
            self.uploadRequested = true
            self.startNextUploadIfNeeded()
        }
    }

    private func startNextUploadIfNeeded() {
        if let retryNotBefore, Date() < retryNotBefore {
            // Still backing off; the next timer tick after this time retries.
            uploadRequested = false
            return
        }

        guard
            !isUploading,
            uploadRequested,
            let configuration = APIObservability.shared.configuration,
            configuration.enabled,
            configuration.uploadLogs,
            let monitoringURL
        else {
            return
        }

        let batchSize =
            APIObservability.shared.configuration?.batchSize ?? 20
        let logs =
            APIObservabilityStore.shared.pendingLogs(limit: batchSize)

        guard !logs.isEmpty else {
            uploadRequested = false
            return
        }

        uploadRequested = false
        isUploading = true
        inFlightLogCount = logs.count

        upload(
            logs: logs,
            monitoringURL: monitoringURL
        )
    }
    
    private func upload(
        logs: [APIRequestLog],
        monitoringURL: URL
    ) {
        
        let dtoLogs =
        logs.map {
            APIRequestLogDTO(
                requestId: $0.requestId,
                url: $0.url,
                method: $0.method,
                requestHeaders:
                    $0.requestHeaders,
                requestBody:
                    $0.requestBody,
                responseStatus:
                    $0.responseStatus,
                responseHeaders:
                    $0.responseHeaders,
                responseBody:
                    $0.responseBody,
                error:
                    $0.error,
                startedAt:
                    $0.startedAt,
                completedAt:
                    $0.completedAt,
                durationMs:
                    $0.durationMs,
                appVersion:
                    $0.appVersion,
                iosVersion:
                    $0.iosVersion,
                deviceModel:
                    $0.deviceModel,
                networkType:
                    $0.networkType,
                timezone:
                    $0.timezone,
                country:
                    $0.country,
                bundleId:  $0.bundleId,
                appUserId: $0.appUserId,
                appUserEmail: $0.appUserEmail,
                logintype: $0.logintype,
                deviceId: $0.deviceId,
                installId: $0.installId
            )
        }
        
        let payload =
        ["logs": dtoLogs]
        
        var request =
        URLRequest(
            url: monitoringURL
        )
        
        request.httpMethod = "POST"
        
        request.setValue(
            "application/json",
            forHTTPHeaderField:
                "Content-Type"
        )
        request.setValue(
            APIObservability.shared.configuration?.apikey,
            forHTTPHeaderField:
                "X-API-Key"
        )
        
        do {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            
            request.httpBody = try encoder.encode(payload)
        } catch {
            // Encoding the same logs again would fail again: drop them.
            APIObservabilityLogger.log(
                "APIObservability: could not encode logs, dropped: \(error.localizedDescription)"
            )
            APIObservabilityStore.shared.remove(
                requestIds: Set(logs.map(\.requestId))
            )
            finishUpload(outcome: .delivered)
            return
        }
        
        
        session.dataTask(
            with: request
        ) { [weak self] _, response, error in

            // MARK: - Network Error
            
            guard error == nil else {
                APIObservabilityLogger.log(
                    "APIObservability Upload Failed: \(error?.localizedDescription ?? "Unknown error"), will retry"
                )
                self?.finishUpload(outcome: .retryLater)
                return
            }
            
            // MARK: - HTTP Response
            
            guard let httpResponse = response as? HTTPURLResponse else {
                APIObservabilityLogger.log(
                    "APIObservability Upload Failed: Invalid HTTP response, will retry"
                )
                self?.finishUpload(outcome: .retryLater)
                return
            }
            
            // MARK: - Status Code
            
            guard (200...299).contains(
                httpResponse.statusCode
            ) else {
                
                let status = httpResponse.statusCode
                if Self.shouldRetry(status: status) {
                    APIObservabilityLogger.log(
                        "APIObservability Upload Failed. Status Code: \(status), will retry"
                    )
                    self?.finishUpload(outcome: .retryLater)
                } else {
                    // 4xx (bad key, invalid payload) would fail forever:
                    // drop this batch, like the analytics uploader does.
                    APIObservabilityLogger.log(
                        "APIObservability Upload Rejected. Status Code: \(status), \(logs.count) log(s) dropped"
                    )
                    APIObservabilityStore.shared.remove(
                        requestIds: Set(logs.map(\.requestId))
                    )
                    self?.finishUpload(outcome: .delivered)
                }
                return
            }
            
            // MARK: - Success
            
            APIObservabilityLogger.log(
                "APIObservability Upload Successful. Status Code: \(httpResponse.statusCode)"
            )
            
            APIObservabilityStore.shared.remove(
                requestIds: Set(
                    logs.map(\.requestId)
                )
            )
            self?.finishUpload(outcome: .delivered)

        }.resume()
        
        
    }
    
    enum UploadOutcome {
        /// Accepted (2xx) or permanently rejected (4xx): the batch is gone.
        case delivered
        /// Network error, 408, 429 or 5xx: keep the logs and back off.
        case retryLater
    }

    /// 408, 429 and 5xx are temporary; other non-2xx codes are permanent.
    static func shouldRetry(status: Int) -> Bool {
        status == 408 || status == 429 || status >= 500
    }

    /// Seconds to wait after `failures` failed uploads in a row: the upload
    /// interval doubled per failure, capped at 5 minutes, with ±20% jitter so
    /// many devices do not retry at the same moment.
    static func backoffDelay(failures: Int, interval: Double) -> Double {
        let base = max(1, interval) * pow(2, Double(max(0, failures - 1)))
        let capped = min(base, maxBackoffSeconds)
        return capped * Double.random(in: 0.8...1.2)
    }

    private func finishUpload(outcome: UploadOutcome) {

        queue.async { [weak self] in
            guard let self else {
                return
            }

            self.isUploading = false
            self.inFlightLogCount = 0

            switch outcome {
            case .delivered:
                self.consecutiveFailures = 0
                self.retryNotBefore = nil
                let batchSize =
                    APIObservability.shared.configuration?.batchSize ?? 20
                let pendingLogs =
                    APIObservabilityStore.shared.pendingLogs(limit: batchSize)
                self.uploadRequested = self.uploadRequested
                    || pendingLogs.count == batchSize
            case .retryLater:
                self.consecutiveFailures += 1
                let interval =
                    APIObservability.shared.configuration?.interval ?? 10
                let delay = Self.backoffDelay(
                    failures: self.consecutiveFailures,
                    interval: interval
                )
                self.retryNotBefore = Date().addingTimeInterval(delay)
            }

            self.startNextUploadIfNeeded()
        }
    }
}
