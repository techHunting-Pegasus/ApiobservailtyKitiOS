//
//  APIObservability.swift
//  APIObservabilityKit
//
//  Created by Ishpreet singh on 06/10/26.
//

import Foundation

public final class APIObservability: @unchecked Sendable {

    public static let shared =
        APIObservability()

    /// The active configuration, or `nil` when the SDK is stopped.
    /// Read from URLSession threads and written by `start`/`stop`, so access
    /// goes through `stateLock` (it was an unprotected var, a data race).
    public var configuration: APIObservabilityConfiguration? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return storedConfiguration
    }

    private let stateLock = NSLock()
    private var storedConfiguration: APIObservabilityConfiguration?

    /// True after `APIAnalytics.setUserId(nil)`: the configuration still names the user who
    /// logged out. The next `start` brings a new configuration and resets it.
    var isUserLoggedOut: Bool {
        get { stateLock.withLock { userLoggedOut } }
        set { stateLock.withLock { userLoggedOut = newValue } }
    }
    private var userLoggedOut = false // Guarded by stateLock.

    /// GCD timer instead of `Timer`: `Timer` only fires on a thread with a
    /// run loop, so auto-upload silently never ran when `start` was called
    /// from a background thread.
    private var flushTimer: DispatchSourceTimer?
    private let timerQueue = DispatchQueue(
        label: "com.apiobservability.timer",
        qos: .utility
    )

    private init() {}

    /// Call before creating each custom URLSession, as the last change to its configuration.
    /// Existing session settings and other protocol classes are preserved; the supplied
    /// configuration is copied.
    ///
    /// - Parameters:
    ///   - delegate: the delegate you give the URLSession. Needed when it handles logins,
    ///     certificates (SSL pinning) or redirects: the SDK asks it for captured requests.
    ///     Not needed for a delegate given per request. Kept weakly.
    ///   - delegateQueue: the queue you give the URLSession, e.g. `.main`. nil = any thread.
    public func configureURLSessionConfiguration(
        _ configuration: URLSessionConfiguration,
        delegate: URLSessionDelegate? = nil,
        delegateQueue: OperationQueue? = nil
    ) -> URLSessionConfiguration {
        let configured = configuration.copy() as! URLSessionConfiguration
        var protocols = configured.protocolClasses ?? []
        protocols.removeAll { $0 == APIObservabilityURLProtocol.self }
        protocols.insert(APIObservabilityURLProtocol.self, at: 0)
        configured.protocolClasses = protocols

        // iOS never runs a URLProtocol in a background session.
        guard configured.identifier == nil else { return configured }
        var headers = configured.httpAdditionalHeaders ?? [:]
        headers[ForwardingSessionPool.idHeader] = nil // Set when the app configures it twice.
        configured.httpAdditionalHeaders = headers
        headers[ForwardingSessionPool.idHeader] = ForwardingSessionPool.shared.register(
            ForwardingSession(configured, delegate: delegate, delegateQueue: delegateQueue)
        )
        configured.httpAdditionalHeaders = headers
        return configured
    }

    func shouldCapture(_ request: URLRequest) -> Bool {
        guard let configuration, configuration.enabled,
              let url = request.url,
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host?.lowercased(),
              !configuration.ignoredHosts.contains(host),
              configuration.includedHosts.isEmpty
                || configuration.includedHosts.contains(host)
        else {
            return false
        }

        // Never observe the SDK's own monitoring endpoint.
        let monitoringURL = configuration.monitoringURL
            ?? URL(string: "https://api-observability-backend.onrender.com/api/v1/monitoring/logs")!
        return !(url.scheme?.lowercased() == monitoringURL.scheme?.lowercased()
            && host == monitoringURL.host?.lowercased()
            && url.port == monitoringURL.port
            && url.path == monitoringURL.path)
    }

    public func start(
        configuration:
            APIObservabilityConfiguration =
                .init()
    ) {
        stateLock.lock()
        let alreadyStarted = storedConfiguration != nil
        if !alreadyStarted {
            storedConfiguration = configuration
            userLoggedOut = false
        }
        stateLock.unlock()

        guard !alreadyStarted else {
            return
        }

        URLProtocol.registerClass(
            APIObservabilityURLProtocol.self
        )
        if configuration.enabled && configuration.uploadLogs {
            startAutomaticUpload(interval: configuration.interval)
        }

        APIObservabilityLogger.log("APIObservability started")
    }

    public func stop() {
        APIObservabilityLogger.log("APIObservability stopped")

        timerQueue.sync {
            flushTimer?.cancel()
            flushTimer = nil
        }

        URLProtocol.unregisterClass(
            APIObservabilityURLProtocol.self
        )

        stateLock.lock()
        storedConfiguration = nil
        stateLock.unlock()
    }

    private func startAutomaticUpload(interval: Double) {
        // A zero or negative interval would spin the timer; use 10 s instead.
        let safeInterval = interval > 0 ? interval : 10.0
        timerQueue.sync {
            flushTimer?.cancel()
            let timer = DispatchSource.makeTimerSource(queue: timerQueue)
            timer.schedule(deadline: .now() + safeInterval, repeating: safeInterval)
            timer.setEventHandler { [weak self] in
                self?.uploadPendingLogs()
            }
            timer.resume()
            flushTimer = timer
        }

        // Upload anything saved by a previous launch right away.
        uploadPendingLogs()
    }

    private func uploadPendingLogs() {
        uploadPendingLogs(pendingLogCount: nil)
    }

    func uploadPendingLogsIfBatchReady(pendingLogCount: Int) {
        guard
            let configuration,
            configuration.enabled,
            configuration.uploadLogs,
            pendingLogCount >= configuration.batchSize
        else {
            return
        }

        uploadPendingLogs(pendingLogCount: pendingLogCount)
    }

    private func uploadPendingLogs(pendingLogCount: Int?) {
        guard let configuration, configuration.enabled, configuration.uploadLogs else {
            return
        }
        let url = configuration.monitoringURL
            ?? URL(string: "https://api-observability-backend.onrender.com/api/v1/monitoring/logs")

        guard let monitoringURL = url else {
            APIObservabilityLogger.log("APIObservability: monitoring URL is invalid")
            return
        }

        APIObservabilityUploader.shared.uploadPendingLogs(
            monitoringURL: monitoringURL,
            pendingLogCount: pendingLogCount
        )
    }


    
}
