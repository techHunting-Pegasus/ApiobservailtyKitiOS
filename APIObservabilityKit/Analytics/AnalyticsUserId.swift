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

    /// The current user ID, or nil for a guest. Every kind of data uses this one, so
    /// all of a user's data lands under the same user in the dashboard. An app that only
    /// passes `appUserId` to `APIObservabilityConfiguration` does not need `setUserId`.
    static func current(
        defaults: UserDefaults = .standard,
        configuration: APIObservabilityConfiguration? = APIObservability.shared.configuration
    ) -> String? {
        defaults.string(forKey: defaultsKey) ?? configuredUserId(configuration)
    }

    /// The email of the current user. The configuration's email belongs to its `appUserId`,
    /// so it is left out when `setUserId` named somebody else or nobody.
    static func currentEmail(
        defaults: UserDefaults = .standard,
        configuration: APIObservabilityConfiguration? = APIObservability.shared.configuration
    ) -> String? {
        guard let configuration, !APIObservability.shared.isUserLoggedOut else { return nil }
        let userId = current(defaults: defaults, configuration: configuration)
        let belongsToUser = configuration.appUserId == nil || userId == configuredUserId(configuration)
        return belongsToUser ? configuration.appUserEmail : nil
    }

    private static func configuredUserId(_ configuration: APIObservabilityConfiguration?) -> String? {
        guard !APIObservability.shared.isUserLoggedOut else { return nil }
        let userId = configuration?.appUserId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return userId.isEmpty ? nil : String(userId.prefix(maxLength))
    }

    /// nil and blank IDs mean that nobody is logged in.
    static func isGuest(_ userId: String?) -> Bool {
        (userId ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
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
