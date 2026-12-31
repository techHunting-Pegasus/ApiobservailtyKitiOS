//
//  APIAnalytics.swift
//  APIObservabilityKit
//
//  Firebase-style product analytics. Usage:
//
//      APIAnalytics.shared.start(configuration: .init(apiKey: "obs_xxx", debug: true))
//      APIAnalytics.shared.logEvent("add_to_cart", parameters: ["sku": "A1"])
//      APIAnalytics.shared.setDebugEnabled(false)
//
//  UIKit screens are tracked automatically; SwiftUI screens use `.trackScreen("Home")`.
//
//  Automatic events (no code needed in the app):
//      first_open, app_update, app_open, session_start, session_end, screen_view,
//      screen_duration, user_engagement, app_background, app_crash.
//  Manual error reporting: `logError(_:context:)` -> app_error.
//
//  Nothing in this file throws, force-unwraps or traps: a problem inside analytics
//  drops the event and prints a message, it never stops the host app.
//

import Foundation
#if canImport(UIKit)
import UIKit
#endif

public final class APIAnalytics: @unchecked Sendable {

    public static let shared = APIAnalytics()

    private enum EventType: String {
        case custom
        case screenView = "screen_view"
        case session
    }

    /// Device and install details, read once at start.
    private struct Context {
        let anonymousId: String
        let debugDevice: AnalyticsBatch.DebugDevice
        let appVersion: String
        let iosVersion: String
        let deviceModel: String
    }

    // All mutable state is only accessed on `queue`.
    private let queue = DispatchQueue(label: "com.apiobservability.analytics")
    private var configuration: APIAnalyticsConfiguration?
    private var context: Context?
    /// Has its own lock: `isDebugEnabled` is read on the main thread, which must never wait
    /// for `queue` while that writes events to disk.
    private var debug: Bool {
        get { debugLock.withLock { storedDebug } }
        set { debugLock.withLock { storedDebug = newValue } }
    }
    private let debugLock = NSLock()
    private var storedDebug = false // Guarded by debugLock.
    /// The dashboard's live debug switch for this user (see `AnalyticsBatch.liveDebug`).
    private var liveDebug = false
    private var didWarnNotStarted = false
    private lazy var store = AnalyticsEventStore()
    private let uploader = AnalyticsUploader()
    private var isUploading = false
    private var flushTimer: DispatchSourceTimer?
    private var lifecycleTokens: [NSObjectProtocol] = [] // Main thread only.

    // Session
    private var sessionId = AnalyticsFormat.newId()
    private var sessionStartedAt = Date()
    private var backgroundedAt: Date?

    // Foreground time (user_engagement) and the screen on display (screen_duration).
    private var foregroundSince: Date?
    private var currentScreen: (name: String, screenClass: String, loggedAt: Date)?
    private var screenVisibleSince: Date?

    private init() {}

    // MARK: - Public API

    /// Starts analytics, at launch or any time later. While it runs, more calls are ignored.
    /// Main thread. `stop()` turns everything off again.
    @MainActor
    public func start(configuration: APIAnalyticsConfiguration) {
        // The properties can be changed after `init`, which checks them: a batch size
        // below 1 would crash `prefix`, a zero interval would run the timer nonstop.
        var configuration = configuration
        configuration.batchSize = max(1, configuration.batchSize)
        configuration.flushInterval = max(1, configuration.flushInterval)

        #if canImport(UIKit)
        let isInBackground = UIApplication.shared.applicationState == .background
        #else
        let isInBackground = false
        #endif

        let context = Context(
            anonymousId: AnalyticsInstallId.current,
            debugDevice: .init(
                debugDeviceId: Self.persistentId(forKey: "debugDeviceId"),
                name: configuration.debugDeviceName ?? APIObservabilityDeviceInfo.deviceName
            ),
            appVersion: APIObservabilityDeviceInfo.appVersion,
            iosVersion: APIObservabilityDeviceInfo.iosVersion,
            deviceModel: APIObservabilityDeviceInfo.modelIdentifier
        )

        let alreadyStarted = queue.sync { () -> Bool in
            guard self.configuration == nil else { return true }
            self.configuration = configuration
            self.context = context
            self.debug = configuration.debug
            return false
        }
        guard !alreadyStarted else { return }

        // First, so the launch events below are already among the logs.
        if configuration.captureLogs {
            startUserLogs(configuration: configuration, context: context)
        }

        // Read the crash left by the previous run before our handlers are installed.
        let markerURL = AnalyticsCrashReporter.markerURL(in: Self.supportDirectory)
        let crash = configuration.autoTrackCrashes
            ? AnalyticsCrashReporter.takePendingReport(markerURL: markerURL)
            : nil
        if configuration.autoTrackCrashes {
            try? FileManager.default.createDirectory(
                at: Self.supportDirectory, withIntermediateDirectories: true
            )
            AnalyticsCrashReporter.install(markerURL: markerURL)
        }

        queue.async {
            self.startFlushTimer(interval: configuration.flushInterval)
            self.handleLaunch(previousCrash: crash, launchedInBackground: isInBackground)
        }

        #if canImport(UIKit)
        observeAppLifecycle()
        if configuration.autoTrackScreens {
            UIViewController.enableAnalyticsScreenTracking()
        }
        #endif

        if configuration.autoTrackPerformance {
            startPerformanceMonitoring(configuration: configuration, context: context)
        }
        if configuration.autoTrackPlayers {
            startPlayerObserver(configuration: configuration, context: context)
        }
    }

    /// Turns everything `start` turned on off again: events, crash reports, performance,
    /// player observer and logs. Data not sent yet stays on the device and is sent after
    /// the next `start`. API request logs are separate: call `APIObservability.shared.stop()` too.
    @MainActor
    public func stop() {
        let wasRunning = queue.sync { () -> Bool in
            guard let configuration else { return false }
            if configuration.captureLogs { ConsoleCapture.shared.stop() }
            flushTimer?.cancel()
            flushTimer = nil
            self.configuration = nil
            context = nil
            liveDebug = false
            foregroundSince = nil
            backgroundedAt = nil
            currentScreen = nil
            return true
        }
        guard wasRunning else { return }

        lifecycleTokens.forEach(NotificationCenter.default.removeObserver)
        lifecycleTokens = []
        AnalyticsCrashReporter.disable()
        PerformanceMonitor.shared.stop()
        #if canImport(AVFoundation)
        PlayerMonitor.shared.stop()
        #endif
        UserLogs.shared.stop()
        APIObservabilityLogger.log("APIAnalytics: stopped")
    }

    /// Sets the logged-in user's ID (e.g. your account ID, never an email or
    /// phone number). Shown on player playbacks, crash and performance reports.
    /// Saved across launches; call `setUserId(nil)` at logout to go back to a
    /// guest, who is identified by this install's device ID.
    public func setUserId(_ userId: String?) {
        AnalyticsUserId.set(userId)
        APIObservability.shared.isUserLoggedOut = AnalyticsUserId.isGuest(userId)
    }

    /// Logs a custom event. Names must start with a letter and contain only letters,
    /// digits and underscores (max 40). Supported values: String, Int, Double, Bool.
    public func logEvent(_ name: String, parameters: [String: Any] = [:]) {
        guard Self.isValidName(name) else {
            APIObservabilityLogger.write("APIAnalytics: invalid event name \"\(name)\", event dropped")
            return
        }
        let properties = Self.properties(from: parameters)
        queue.async { self.enqueue(name, type: .custom, properties: properties) }
    }

    /// Logs a handled error as `app_error`, e.g. from a `catch` block.
    public func logError(_ error: Error, context: String? = nil) {
        let nsError = error as NSError
        var properties: [String: AnalyticsValue] = [
            "error_domain": .string(Self.truncate(nsError.domain, 100)),
            "error_code": .int(nsError.code),
            "error_description": .string(Self.truncate(error.localizedDescription, 200)),
        ]
        if let context {
            properties["context"] = .string(Self.truncate(context, 100))
        }
        queue.async { self.enqueue("app_error", type: .custom, properties: properties) }
    }

    /// Logs a `screen_view`. Called automatically for UIKit and by `.trackScreen(_:)`.
    public func logScreen(_ name: String, screenClass: String? = nil) {
        queue.async {
            let now = Date()
            // The same screen reported twice in a row (e.g. by UIKit and SwiftUI) counts once.
            if let current = self.currentScreen, current.name == name,
               now.timeIntervalSince(current.loggedAt) < 1 {
                return
            }
            self.closeCurrentScreen(at: now)
            let screenClass = screenClass ?? name
            self.currentScreen = (name, screenClass, now)
            // Time only counts while the app is in the foreground.
            self.screenVisibleSince = self.foregroundSince == nil ? nil : now
            UserLogs.shared.setScreen(name)
            self.enqueue("screen_view", type: .screenView, properties: [
                "screen_name": .string(name),
                "screen_class": .string(screenClass),
            ])
        }
    }

    /// `true`: send every event immediately and show it in the dashboard's live debug view.
    /// `false`: batch events by `batchSize` and `flushInterval`.
    public func setDebugEnabled(_ enabled: Bool) {
        queue.async {
            self.debug = enabled
            self.flush(force: false)
        }
    }

    public var isDebugEnabled: Bool {
        debug
    }

    /// Uploads all pending events now.
    public func flush() {
        queue.async { self.flush(force: true) }
    }

    // MARK: - Queue

    private func enqueue(
        _ name: String,
        type: EventType,
        properties: [String: AnalyticsValue] = [:],
        date: Date = Date(),
        sessionId sessionIdOverride: String? = nil
    ) {
        guard let context else {
            // Once: an app may keep the SDK off on purpose and still call `logEvent` everywhere.
            if !didWarnNotStarted {
                didWarnNotStarted = true
                APIObservabilityLogger.write("APIAnalytics: not started, event \"\(name)\" and later ones are ignored")
            }
            return
        }
        let event = AnalyticsEvent(
            eventId: AnalyticsFormat.newId(),
            name: name,
            type: type.rawValue,
            properties: properties,
            timestamp: AnalyticsFormat.timestamp(date),
            sessionId: sessionIdOverride ?? sessionId,
            anonymousId: context.anonymousId,
            userId: AnalyticsUserId.current(),
            platform: "ios",
            appVersion: context.appVersion,
            iosVersion: context.iosVersion,
            deviceModel: context.deviceModel
        )
        store.append(PendingAnalyticsEvent(event: event, debug: debug))
        UserLogs.shared.add(UserLogFormat.event(name, properties: properties), at: date)
        if debug {
            APIObservabilityLogger.write("APIAnalytics [debug]: \(name) \(properties)")
        }
        flush(force: false)
    }

    /// Uploads the oldest pending events, one request at a time. Without `force`,
    /// only debug events (app or dashboard switch) or a full batch are sent; the timer sends the rest.
    private func flush(force: Bool) {
        guard
            let configuration, let context, !isUploading,
            let first = store.events.first,
            force || first.debug || liveDebug || store.events.count >= configuration.batchSize
        else {
            return
        }

        let events = store.events
            .prefix { $0.debug == first.debug }
            .prefix(configuration.batchSize)
            .map(\.event)
        let isLive = liveDebug && !first.debug
        let batch = AnalyticsBatch(
            batchId: AnalyticsFormat.newId(),
            sentAt: AnalyticsFormat.timestamp(),
            debug: first.debug,
            liveDebug: isLive ? true : nil,
            debugDevice: first.debug || isLive ? context.debugDevice : nil,
            events: events
        )

        isUploading = true
        uploader.send(batch, to: configuration.endpoint, apiKey: configuration.apiKey) { outcome in
            self.queue.async {
                self.isUploading = false
                if case .retryLater = outcome { return } // The next timer tick retries.
                self.store.remove(eventIds: Set(events.map(\.eventId)))
                if case .accepted(let status) = outcome, configuration.logUploads {
                    Self.printUpload(events, status: status, debug: batch.debug)
                }
                self.flush(force: force)
            }
        }
    }

    /// The dashboard's live debug switch arrived with a log upload. Turning it on
    /// also sends the events already waiting, so the Debug view starts with them.
    private func setLiveDebug(_ enabled: Bool) {
        queue.async {
            guard self.liveDebug != enabled, self.configuration != nil else { return }
            self.liveDebug = enabled
            self.flush(force: false)
        }
    }

    private func startFlushTimer(interval: TimeInterval) {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + interval, repeating: interval)
        timer.setEventHandler {
            // While in the foreground, keep the "last seen" time fresh so a session that
            // ends in a crash or kill still gets a close-to-real session_end next launch.
            if self.foregroundSince != nil {
                self.persistSession(lastActive: Date())
            }
            self.flush(force: true)
        }
        timer.resume()
        flushTimer = timer
    }

    // MARK: - Launch

    /// Runs once on the queue: reports what the previous run left behind, then the
    /// launch events (`first_open`, `app_update`, `session_start`, `app_open`).
    private func handleLaunch(previousCrash: AnalyticsCrashReporter.Report?, launchedInBackground: Bool) {
        let now = Date()

        // 1. The previous run: crash and/or a session that never got a session_end.
        let previous = loadPersistedSession()
        clearPersistedSession()
        let previousEnd = previous?.lastActive ?? now
        if let crash = previousCrash {
            enqueue(
                "app_crash", type: .custom, properties: crash.properties,
                date: previousEnd, sessionId: previous?.id
            )
        }
        handleCrashReports(previousCrash: previousCrash)
        if let previous {
            enqueue(
                "session_end", type: .session,
                properties: [
                    "duration_ms": .int(Self.milliseconds(from: previous.start, to: previous.lastActive)),
                    "reason": .string(previousCrash == nil ? "app_closed" : "crash"),
                ],
                date: previous.lastActive, sessionId: previous.id
            )
        }

        // 2. Install and update.
        let defaults = UserDefaults.standard
        let firstOpenKey = Self.defaultsKey("firstOpenLogged")
        let versionKey = Self.defaultsKey("lastAppVersion")
        let currentVersion = context?.appVersion ?? "Unknown"
        let lastVersion = defaults.string(forKey: versionKey)

        if !defaults.bool(forKey: firstOpenKey) {
            defaults.set(true, forKey: firstOpenKey)
            enqueue("first_open", type: .custom)
        } else if let lastVersion, lastVersion != currentVersion {
            enqueue("app_update", type: .custom, properties: [
                "previous_app_version": .string(lastVersion),
                "app_version": .string(currentVersion),
            ])
        }
        defaults.set(currentVersion, forKey: versionKey)

        // 3. A new session.
        sessionId = AnalyticsFormat.newId()
        sessionStartedAt = now
        persistSession(lastActive: now)
        enqueue("session_start", type: .session)

        if launchedInBackground {
            // Launched by the system (push, background fetch): not a user-visible open yet.
            backgroundedAt = now
        } else {
            foregroundSince = now
            enqueue("app_open", type: .custom, properties: ["source": .string("launch")])
        }
    }

    // MARK: - Crash reports

    /// Sends the full crash report (stack + loaded binaries) next to `app_crash`, and
    /// saves this launch's context for a crash that may happen during this run.
    /// Runs on `queue`, so walking the loaded images never touches the main thread.
    private func handleCrashReports(previousCrash: AnalyticsCrashReporter.Report?) {
        guard let configuration, configuration.autoTrackCrashes, let context else { return }

        // The crash belongs to the previous launch, so it goes with that launch's context.
        // Read it before this launch overwrites the file.
        let contextURL = CrashContext.fileURL(in: Self.supportDirectory)
        let crashedLaunchContext = CrashContext.load(from: contextURL)
        CrashContext.current().save(to: contextURL)

        let store = PendingCrashStore(supportDirectory: Self.supportDirectory)
        if let crash = previousCrash, let payload = CrashReportPayload.make(
            report: crash, context: crashedLaunchContext,
            anonymousId: context.anonymousId, isDebug: debug
        ) {
            store.save(payload)
        }

        guard let url = CrashReportUploader.crashesURL(analyticsEndpoint: configuration.endpoint) else {
            APIObservabilityLogger.log("APIAnalytics: no crash endpoint for \(configuration.endpoint), crash reports not sent")
            return
        }
        // Also retries reports a previous launch could not send.
        CrashReportUploader().uploadPending(from: store, to: url, apiKey: configuration.apiKey)
    }

    // MARK: - User logs

    /// Starts `UserLogs` and the capture of `print` and `NSLog`.
    private func startUserLogs(configuration: APIAnalyticsConfiguration, context: Context) {
        guard let url = UserLogUploader.endpoint(analyticsEndpoint: configuration.endpoint) else {
            APIObservabilityLogger.log("APIAnalytics: no log endpoint for \(configuration.endpoint), logs not sent")
            return
        }
        UserLogs.shared.start(UserLogs.Settings(
            uploader: UserLogUploader(url: url, apiKey: configuration.apiKey),
            installId: context.anonymousId,
            deviceModel: context.deviceModel,
            osVersion: context.iosVersion,
            appVersion: context.appVersion,
            supportDirectory: Self.supportDirectory,
            onDebugSwitch: { [weak self] in self?.setLiveDebug($0) }
        ))
        ConsoleCapture.shared.start { UserLogs.shared.add(.console, .info, $0) }
    }

    // MARK: - Performance

    /// Starts `PerformanceMonitor` with this launch's device details. Main thread.
    @MainActor
    private func startPerformanceMonitoring(configuration: APIAnalyticsConfiguration, context: Context) {
        guard let endpoints = PerformanceUploader.endpoints(analyticsEndpoint: configuration.endpoint) else {
            APIObservabilityLogger.log("APIAnalytics: no performance endpoint for \(configuration.endpoint), performance monitoring off")
            return
        }
        let info = Bundle.main.infoDictionary
        let device = PerformanceDeviceContext(
            appVersion: context.appVersion,
            buildNumber: info?["CFBundleVersion"] as? String ?? "Unknown",
            osVersion: context.iosVersion,
            deviceModel: context.deviceModel,
            anonymousId: context.anonymousId,
            isDebug: configuration.debug
        )
        PerformanceMonitor.shared.start(PerformanceMonitor.Settings(
            apiKey: configuration.apiKey,
            samplesURL: endpoints.samples,
            issuesURL: endpoints.issues,
            profiling: configuration.performanceProfiling,
            device: device,
            supportDirectory: Self.supportDirectory,
            screenName: { [weak self] in self?.currentScreenName() }
        ))
    }

    // MARK: - Player Observer

    /// Starts `PlayerMonitor`, which finds every AVPlayer through hooks.
    private func startPlayerObserver(configuration: APIAnalyticsConfiguration, context: Context) {
        #if canImport(AVFoundation)
        guard let url = PlayerUploader.endpoint(analyticsEndpoint: configuration.endpoint) else {
            APIObservabilityLogger.log("APIAnalytics: no player endpoint for \(configuration.endpoint), player observer off")
            return
        }
        let device = PlayerDeviceContext(
            deviceId: context.anonymousId,
            appVersion: context.appVersion,
            osVersion: context.iosVersion,
            deviceModel: context.deviceModel,
            sdkVersion: PlayerSDKVersion.current,
            isDebug: configuration.debug
        )
        PlayerMonitor.shared.start(PlayerMonitor.Settings(
            apiKey: configuration.apiKey,
            url: url,
            device: device,
            supportDirectory: Self.supportDirectory,
            screenName: { [weak self] in self?.currentScreenName() }
        ))
        #endif
    }

    /// The screen last logged with `screen_view`, for performance samples. Any queue
    /// except `queue` itself (it reads the state there).
    func currentScreenName() -> String? {
        queue.sync { currentScreen?.name }
    }

    // MARK: - Lifecycle

    #if canImport(UIKit)
    private func observeAppLifecycle() {
        let center = NotificationCenter.default

        lifecycleTokens = [
            center.addObserver(
                forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil
            ) { _ in
                self.queue.async { self.handleDidEnterBackground() }
            },
            center.addObserver(
                forName: UIApplication.willEnterForegroundNotification, object: nil, queue: nil
            ) { _ in
                self.queue.async { self.handleWillEnterForeground() }
            },
        ]
    }
    #endif

    private func handleDidEnterBackground() {
        guard configuration != nil else { return }
        let now = Date()
        backgroundedAt = now

        closeCurrentScreen(at: now)

        var foregroundMs = 0
        if let foregroundSince {
            foregroundMs = Self.milliseconds(from: foregroundSince, to: now)
            self.foregroundSince = nil
            if foregroundMs > 0 {
                enqueue("user_engagement", type: .custom, properties: [
                    "engagement_time_ms": .int(foregroundMs),
                ])
            }
        }
        enqueue("app_background", type: .custom, properties: [
            "foreground_duration_ms": .int(foregroundMs),
            "session_duration_ms": .int(Self.milliseconds(from: sessionStartedAt, to: now)),
        ])

        persistSession(lastActive: now)
        flush(force: true)
    }

    private func handleWillEnterForeground() {
        guard let configuration else { return }
        let now = Date()

        if let backgroundedAt, now.timeIntervalSince(backgroundedAt) >= configuration.sessionTimeout {
            // Away too long: the old session ended when the app went to the background.
            enqueue(
                "session_end", type: .session,
                properties: [
                    "duration_ms": .int(Self.milliseconds(from: sessionStartedAt, to: backgroundedAt)),
                    "reason": .string("timeout"),
                ],
                date: backgroundedAt, sessionId: sessionId
            )
            sessionId = AnalyticsFormat.newId()
            sessionStartedAt = now
            enqueue("session_start", type: .session)
        }
        backgroundedAt = nil

        foregroundSince = now
        if currentScreen != nil {
            screenVisibleSince = now
        }
        persistSession(lastActive: now)
        enqueue("app_open", type: .custom, properties: ["source": .string("foreground")])
    }

    /// Logs `screen_duration` for the screen on display, if it was visible.
    private func closeCurrentScreen(at now: Date) {
        guard let screen = currentScreen, let since = screenVisibleSince else { return }
        screenVisibleSince = nil
        let duration = Self.milliseconds(from: since, to: now)
        guard duration > 0 else { return }
        enqueue("screen_duration", type: .custom, properties: [
            "screen_name": .string(screen.name),
            "screen_class": .string(screen.screenClass),
            "duration_ms": .int(duration),
        ])
    }

    // MARK: - Session persistence

    private struct PersistedSession {
        let id: String
        let start: Date
        let lastActive: Date
    }

    /// Saved so a session that ends without a `session_end` (crash, kill) can be closed
    /// on the next launch.
    private func persistSession(lastActive: Date) {
        UserDefaults.standard.set(
            [
                "id": sessionId,
                "start": sessionStartedAt.timeIntervalSince1970,
                "last": lastActive.timeIntervalSince1970,
            ] as [String: Any],
            forKey: Self.defaultsKey("activeSession")
        )
    }

    private func loadPersistedSession() -> PersistedSession? {
        guard
            let stored = UserDefaults.standard.dictionary(forKey: Self.defaultsKey("activeSession")),
            let id = stored["id"] as? String,
            let start = stored["start"] as? Double,
            let last = stored["last"] as? Double,
            start.isFinite, last.isFinite
        else {
            return nil
        }
        return PersistedSession(
            id: id,
            start: Date(timeIntervalSince1970: start),
            lastActive: Date(timeIntervalSince1970: max(start, last))
        )
    }

    private func clearPersistedSession() {
        UserDefaults.standard.removeObject(forKey: Self.defaultsKey("activeSession"))
    }

    // MARK: - Helpers

    private static func defaultsKey(_ key: String) -> String {
        "com.apiobservability.analytics.\(key)"
    }

    private static func persistentId(forKey key: String) -> String {
        let defaultsKey = defaultsKey(key)
        if let id = UserDefaults.standard.string(forKey: defaultsKey) {
            return id
        }
        let id = AnalyticsFormat.newId()
        UserDefaults.standard.set(id, forKey: defaultsKey)
        return id
    }

    private static var supportDirectory: URL {
        AnalyticsEventStore.defaultFileURL.deletingLastPathComponent()
    }

    /// Whole milliseconds between two dates; never negative.
    private static func milliseconds(from start: Date, to end: Date) -> Int {
        let value = (end.timeIntervalSince(start) * 1000).rounded()
        guard value.isFinite, value > 0 else { return 0 }
        return value >= Double(Int.max) ? Int.max : Int(value)
    }

    /// Console summary of an accepted upload: how many events, which, and their properties.
    private static func printUpload(_ events: [AnalyticsEvent], status: Int, debug: Bool) {
        var lines = ["APIAnalytics ✅ uploaded \(events.count) event(s) (HTTP \(status), debug: \(debug))"]
        for event in events {
            let properties = event.properties
                .sorted { $0.key < $1.key }
                .map { "\($0.key): \($0.value)" }
                .joined(separator: ", ")
            lines.append("  • \(event.name) {\(properties)}")
        }
        APIObservabilityLogger.write(lines.joined(separator: "\n"))
    }

    private static func truncate(_ text: String, _ limit: Int) -> String {
        String(text.prefix(limit))
    }

    private static func isValidName(_ name: String) -> Bool {
        name.range(of: "^[A-Za-z][A-Za-z0-9_]{0,39}$", options: .regularExpression) != nil
    }

    private static func properties(from parameters: [String: Any]) -> [String: AnalyticsValue] {
        var properties: [String: AnalyticsValue] = [:]
        for (key, value) in parameters {
            guard isValidName(key), let value = AnalyticsValue(value) else {
                APIObservabilityLogger.write("APIAnalytics: parameter \"\(key)\" dropped (invalid name, unsupported type, NaN or infinity)")
                continue
            }
            properties[key] = value
        }
        return properties
    }
}
