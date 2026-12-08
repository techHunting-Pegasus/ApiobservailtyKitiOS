//
//  AnalyticsUserId.swift
//  APIObservabilityKit
//
//  The host app's user ID, set with `APIAnalytics.shared.setUserId(_:)`.
//
//  Why it is saved in UserDefaults: apps usually call `setUserId` once at login,
//  not on every launch, and a crash is reported on the NEXT launch. Saving it
//  keeps the user on player playbacks, crash and performance reports until the
//  app calls `setUserId(nil)` at logout.
//

import Foundation

/// Reads and writes the current user ID. UserDefaults is thread-safe, so any queue may call it.
enum AnalyticsUserId {

    /// The backend keeps at most 200 characters.
    static let maxLength = 200

    private static let defaultsKey = "com.apiobservability.analytics.userId"

    /// The saved user ID, or nil for a guest.
    static func current(defaults: UserDefaults = .standard) -> String? {
        defaults.string(forKey: defaultsKey)
    }

    /// Saves a trimmed ID; nil or an empty string means a guest (logged out).
    static func set(_ userId: String?, defaults: UserDefaults = .standard) {
        let trimmed = userId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty {
            defaults.removeObject(forKey: defaultsKey)
        } else {
            defaults.set(String(trimmed.prefix(maxLength)), forKey: defaultsKey)
        }
    }
}
