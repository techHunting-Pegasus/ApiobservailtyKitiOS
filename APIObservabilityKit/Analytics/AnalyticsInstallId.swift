//
//  AnalyticsInstallId.swift
//  APIObservabilityKit
//

import Foundation

/// Random ID of this install. It identifies a guest (nobody logged in) in the
/// dashboard, and stays the same until the app is deleted.
enum AnalyticsInstallId {

    // The key keeps its first name, so installs keep the ID they already have.
    private static let defaultsKey = "com.apiobservability.analytics.anonymousId"

    /// Read or created once per launch; `static let` makes that safe on any thread.
    static let current: String = {
        if let saved = UserDefaults.standard.string(forKey: defaultsKey) { return saved }
        let id = AnalyticsFormat.newId()
        UserDefaults.standard.set(id, forKey: defaultsKey)
        return id
    }()
}
