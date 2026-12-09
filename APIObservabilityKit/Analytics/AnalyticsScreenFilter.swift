//
//  AnalyticsScreenFilter.swift
//  APIObservabilityKit
//
//  Which view controller class names are never logged as screens automatically.
//  Kept free of UIKit so the rule is unit tested on macOS.
//

import Foundation

enum AnalyticsScreenFilter {

    /// Third-party controllers shown on top of the app's real screen. Counting them
    /// would replace the real screen name on events and player playbacks:
    /// FIRIAM = Firebase In-App Messaging, GAD = Google Mobile Ads, IMA = Google IMA video ads.
    static let ignoredClassPrefixes = ["FIRIAM", "GAD", "IMA"]

    /// True for a class that is an overlay or ad, not one of the app's screens.
    /// An app can still name such a screen itself with `AnalyticsScreenNaming` or `logScreen`.
    static func isIgnoredScreenClass(_ className: String) -> Bool {
        ignoredClassPrefixes.contains { className.hasPrefix($0) }
    }
}
