//
//  ForwardingSessionPool.swift
//  APIObservabilityKit
//

import Foundation

/// Finds the `ForwardingSession` that belongs to the app session a request came from.
///
/// iOS does not tell a URLProtocol which URLSession a request belongs to. So
/// `configureURLSessionConfiguration` adds a hidden header with an id to the app's
/// configuration, and the URLProtocol removes it before the request is sent.
final class ForwardingSessionPool: @unchecked Sendable {

    static let shared = ForwardingSessionPool()

    static let idHeader = "X-APIObservability-Session"

    /// Bounds memory for an app that makes a new session for every request.
    static let maxSessions = 50

    /// For `URLSession.shared`, which uses the same shared cookies, cache and logins.
    private let sharedSession = ForwardingSession(.default)
    /// For a session dropped from the pool: private, so its cookies never reach the shared storage.
    private let fallbackSession = ForwardingSession(.ephemeral)

    private let lock = NSLock()
    private var sessions: [String: ForwardingSession] = [:] // Guarded by lock.
    private var recentIds: [String] = [] // Guarded by lock. Least recently used first.

    /// Remembers the app's configuration and returns the id for the hidden header.
    func register(_ session: ForwardingSession) -> String {
        let id = UUID().uuidString
        let dropped = lock.withLock { () -> ForwardingSession? in
            sessions[id] = session
            recentIds.append(id)
            guard recentIds.count > Self.maxSessions else { return nil }
            return sessions.removeValue(forKey: recentIds.removeFirst())
        }
        dropped?.retire()
        return id
    }

    /// The session for a request's hidden header; no header means `URLSession.shared`.
    func session(forId id: String?) -> ForwardingSession {
        guard let id else { return sharedSession }
        return lock.withLock {
            guard let session = sessions[id] else { return fallbackSession }
            recentIds.removeAll { $0 == id }
            recentIds.append(id)
            return session
        }
    }
}
