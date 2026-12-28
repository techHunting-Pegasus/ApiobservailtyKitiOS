//
//  APIAnalyticsConfiguration.swift
//  APIObservabilityKit
//

import Foundation

/// Settings for `APIAnalytics`. Every value has a sensible default except `apiKey`.
public struct APIAnalyticsConfiguration: Sendable {

    /// Sent as the `X-API-Key` header.
    public var apiKey: String

    /// Analytics ingestion endpoint.
    public var endpoint: URL

    /// `true`: each event is sent immediately and shown in the dashboard's live debug view.
    /// `false`: events are batched by `batchSize` and `flushInterval`.
    /// Can be changed later with `APIAnalytics.shared.setDebugEnabled(_:)`.
    public var debug: Bool

    /// Device name shown in the dashboard's debug view. Defaults to the device name
    /// (iOS 16+ reports a generic "iPhone", so set this to tell test devices apart).
    public var debugDeviceName: String?

    /// Seconds between automatic uploads of pending events.
    public var flushInterval: TimeInterval

    /// Upload as soon as this many events are pending, and the maximum events per request.
    public var batchSize: Int

    /// Automatically log `screen_view` for UIKit view controllers.
    /// SwiftUI screens use the `.trackScreen(_:)` modifier.
    public var autoTrackScreens: Bool

    /// A new session starts when the app returns after this many seconds in the background.
    public var sessionTimeout: TimeInterval

    /// Report crashes of the app as `app_crash` on the next launch. Handlers chain to
    /// any crash reporter installed earlier (Crashlytics, Sentry, ...). Set `false` to
    /// install no handlers at all.
    public var autoTrackCrashes: Bool

    /// Print each successful upload to the console: how many events, their names and
    /// properties. Works with `debug` on or off. Set `false` for release builds.
    public var logUploads: Bool

    /// Monitor performance: a resource sample every minute (memory, CPU, battery),
    /// CPU hotspots, main-thread hangs, memory spikes and warnings, battery drain
    /// and leaked view controllers, each with class / file / line where possible.
    public var autoTrackPerformance: Bool

    /// Memory hotspots with the allocating file:line. Uses the undocumented
    /// `malloc_logger` hook, so it is for Debug and TestFlight builds ONLY:
    /// never enable it in App Store builds. Needs `autoTrackPerformance`.
    public var performanceProfiling: Bool

    /// Player Observer: one small summary per AVPlayer video playback (content,
    /// buffering, errors), shown per user in the dashboard's Player Observer tab.
    /// Works with AVPlayerViewController, SwiftUI VideoPlayer and AVPlayerLayer
    /// with no code; add `setPlayerContent(_:id:title:)` for readable names.
    public var autoTrackPlayers: Bool

    /// Send this user's log lines to the dashboard's Realtime and Saved logs: `print`, `NSLog`,
    /// `APILog`, API calls, events, screens, player, crashes. Passwords and tokens are masked.
    /// `false` also turns off the dashboard's live debug switch for this app.
    public var captureLogs: Bool

    public init(
        apiKey: String,
        endpoint: URL = URL(string: "https://api-observability-backend.onrender.com/api/v1/analytics/events")!,
        debug: Bool = false,
        debugDeviceName: String? = nil,
        flushInterval: TimeInterval = 30,
        batchSize: Int = 20,
        autoTrackScreens: Bool = true,
        sessionTimeout: TimeInterval = 30 * 60,
        autoTrackCrashes: Bool = true,
        logUploads: Bool = true,
        autoTrackPerformance: Bool = true,
        performanceProfiling: Bool = false,
        autoTrackPlayers: Bool = true,
        captureLogs: Bool = true
    ) {
        self.apiKey = apiKey
        self.endpoint = endpoint
        self.debug = debug
        self.debugDeviceName = debugDeviceName
        self.flushInterval = max(1, flushInterval)
        self.batchSize = max(1, batchSize)
        self.autoTrackScreens = autoTrackScreens
        self.sessionTimeout = sessionTimeout
        self.autoTrackCrashes = autoTrackCrashes
        self.logUploads = logUploads
        self.autoTrackPerformance = autoTrackPerformance
        self.performanceProfiling = performanceProfiling
        self.autoTrackPlayers = autoTrackPlayers
        self.captureLogs = captureLogs
    }
}
