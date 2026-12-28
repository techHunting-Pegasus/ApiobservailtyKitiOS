//
//  PlayerMonitor.swift
//  APIObservabilityKit
//
//  The Player Observer's centre. One serial background queue (QoS utility)
//  owns every running playback, so the host app's main thread only does the
//  tiny KVO callbacks in `PlayerObserver`.
//
//      PlayerHooks ──track(player)──▶ PlayerMonitor ◀── PlayerObserver (KVO, notifications)
//                                          │ PlaybackSummary per player (in memory)
//                                          ▼ playback ended
//                                     PlayerStore (disk) ──▶ PlayerUploader ──▶ backend
//
//  Every 60 s a running playback is saved as a checkpoint, so a crash or kill
//  still reports it on the next launch ("app_killed").
//

#if canImport(AVFoundation)
import AVFoundation
import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// Owns all player tracking. State is only touched on `queue`.
final class PlayerMonitor: @unchecked Sendable {

    static let shared = PlayerMonitor()

    /// What the monitor needs from the analytics configuration.
    struct Settings {
        let apiKey: String
        let url: URL
        let device: PlayerDeviceContext
        let supportDirectory: URL
        /// The screen the analytics part last logged; any queue except analytics'.
        let screenName: () -> String?
        /// Injectable for tests.
        var session: URLSession = AnalyticsUploader.session
    }

    /// The item a player switched to, read on the KVO thread.
    struct ItemInfo {
        let url: URL?
        let content: PlayerContent?
    }

    /// One player's running playback.
    private struct Active {
        var summary: PlaybackSummary?
        var lastItem: ItemInfo?
        var status: AVPlayer.TimeControlStatus = .paused
    }

    static let checkpointInterval: TimeInterval = 60

    private let queue = DispatchQueue(label: "com.apiobservability.player", qos: .utility)
    private let trackLock = NSLock()
    private var isStarted = false // Guarded by trackLock.
    private var backgroundToken: NSObjectProtocol? // Set by start, removed by stop.

    // Queue only.
    private var settings: Settings?
    private var store: PlayerStore?
    private var uploader: PlayerUploader?
    private var players: [String: Active] = [:]
    private var timer: DispatchSourceTimer?
    private var isUploading = false
    private var uploadFailures = 0
    private var nextUploadAt = Date.distantPast

    private static var observerKey: UInt8 = 0

    init() {}

    // MARK: - Start

    /// Starts tracking once; later calls are ignored. Sends what earlier launches
    /// left behind, including checkpoints of playbacks cut off by a kill.
    func start(_ settings: Settings) {
        trackLock.lock()
        let alreadyStarted = isStarted
        isStarted = true
        trackLock.unlock()
        guard !alreadyStarted else { return }

        queue.async { self.setUp(settings) }
        #if canImport(UIKit)
        observeAppNotifications()
        #endif
        AVPlayer.enablePlayerObserverHooks()
    }

    /// Stops tracking. A running playback is saved and sent on the next start.
    /// The AVPlayer hooks stay installed but do nothing.
    func stop() {
        trackLock.lock()
        let wasStarted = isStarted
        isStarted = false
        trackLock.unlock()
        guard wasStarted else { return }

        if let backgroundToken { NotificationCenter.default.removeObserver(backgroundToken) }
        backgroundToken = nil
        queue.async {
            self.timer?.cancel()
            self.timer = nil
            self.saveCheckpoints()
            self.players = [:]
            self.uploader = nil
            self.store = nil
            self.settings = nil
        }
    }

    private func setUp(_ settings: Settings) {
        self.settings = settings
        let store = PlayerStore(supportDirectory: settings.supportDirectory)
        store.recoverCheckpoints()
        self.store = store
        uploader = PlayerUploader(url: settings.url, apiKey: settings.apiKey, session: settings.session)

        let timer = DispatchSource.makeTimerSource(queue: queue)
        let interval = Self.checkpointInterval
        timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .seconds(6))
        timer.setEventHandler { self.minuteTick() }
        timer.resume()
        self.timer = timer

        uploadPending()
        APIObservabilityLogger.log("APIAnalytics: player observer started")
    }

    // MARK: - Players

    /// Starts watching `player` once. Any thread; called by the AVPlayer hooks.
    func track(_ player: AVPlayer) {
        trackLock.lock()
        defer { trackLock.unlock() }
        guard isStarted, objc_getAssociatedObject(player, &Self.observerKey) == nil else { return }
        // Tied to the player: released (and the playback closed) with it.
        let observer = PlayerObserver(player: player, monitor: self)
        objc_setAssociatedObject(player, &Self.observerKey, observer, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }

    /// The app named the content after the playback began: rename the running playback.
    func contentSet(_ content: PlayerContent, on player: AVPlayer) {
        guard player.currentItem != nil,
              let observer = objc_getAssociatedObject(player, &Self.observerKey) as? PlayerObserver else { return }
        let key = observer.key
        queue.async {
            self.update(key) { summary in
                summary.contentId = content.id
                summary.title = content.title
            }
        }
    }

    // MARK: - Events from PlayerObserver (any thread)

    func itemChanged(key: String, to item: ItemInfo?, at date: Date) {
        queue.async {
            self.finish(key: key, reason: item == nil ? .closed : .replaced, at: date)
            self.players[key, default: Active()].lastItem = item
            if let item { self.begin(key: key, item: item, at: date) }
        }
    }

    func statusChanged(key: String, status: AVPlayer.TimeControlStatus, at date: Date) {
        queue.async {
            guard var active = self.players[key] else { return }
            active.status = status
            self.players[key] = active
            if status != .paused, active.summary == nil, let item = active.lastItem {
                // Played again after it ended (e.g. replay): a new playback of the same item.
                self.begin(key: key, item: item, at: date)
            }
            self.update(key) { summary in
                switch status {
                case .playing:
                    if !summary.hasStarted { summary.screen = self.settings?.screenName() ?? summary.screen }
                    summary.playerPlaying(at: date)
                case .waitingToPlayAtSpecifiedRate:
                    summary.playerWaiting(at: date)
                default:
                    summary.playerPaused(at: date)
                }
            }
        }
    }

    func fatalError(key: String, error: PlayerErrorPayload?, at date: Date) {
        queue.async {
            let payload = error ?? PlayerErrorPayload(message: "Unknown player error")
            self.update(key) { $0.recordError(payload, at: date) }
            self.finish(key: key, reason: .error, at: date)
        }
    }

    func warning(key: String, entry: PlayerErrorInfo.LogEntry, at date: Date) {
        queue.async {
            let status = PlayerErrorInfo.httpStatus(statusCode: entry.statusCode, comment: entry.comment)
            let detail = status.map { "HTTP \($0)" } ?? entry.comment ?? "Error \(entry.statusCode)"
            self.update(key) { $0.recordWarning(detail, at: date) }
            if let summary = self.players[key]?.summary { self.log(.warning, "problem: \(detail)", summary) }
        }
    }

    func seeked(key: String, at date: Date) {
        queue.async {
            // Before the first frame, a time jump is the player settling, not the user.
            self.update(key) { if $0.hasStarted { $0.seeked(at: date) } }
        }
    }

    func playedToEnd(key: String, at date: Date) {
        queue.async { self.finish(key: key, reason: .ended, at: date) }
    }

    /// The player was released.
    func playerClosed(key: String) {
        let now = Date()
        queue.async {
            self.finish(key: key, reason: .closed, at: now)
            self.players[key] = nil
        }
    }

    /// Waits until every queued event is handled. Tests only.
    func waitUntilIdle() {
        queue.sync {}
    }

    // MARK: - Playbacks (queue)

    private func begin(key: String, item: ItemInfo, at date: Date) {
        guard settings != nil else { return } // Stopped.
        let summary = PlaybackSummary(
            startedAt: date,
            url: PlayerURLSanitizer.sanitize(item.url),
            contentId: item.content?.id,
            title: item.content?.title,
            screen: settings?.screenName(),
            userId: AnalyticsUserId.current()
        )
        players[key, default: Active()].summary = summary
        log(.info, "loading", summary)
    }

    private func update(_ key: String, _ change: (inout PlaybackSummary) -> Void) {
        guard var summary = players[key]?.summary else { return }
        change(&summary)
        players[key]?.summary = summary
    }

    /// Ends the player's playback, saves it and starts an upload.
    private func finish(key: String, reason: PlaybackEndReason, at date: Date) {
        guard var summary = players[key]?.summary, let store else { return }
        players[key]?.summary = nil
        guard summary.isWorthReporting, !summary.isAbandonedReplacement(endedAt: date, reason: reason) else {
            store.removeCheckpoint(playbackId: summary.playbackId)
            return
        }
        // A user who logged in during the video still owns it.
        if summary.userId == nil { summary.userId = AnalyticsUserId.current() }
        guard let payload = makePayload(summary, endedAt: date, reason: reason) else { return }
        store.saveFinished(payload)
        logEnd(payload, of: summary)
        uploadPending()
    }

    /// `Video "Intro" loading`
    private func log(_ level: UserLogLevel, _ what: String, _ summary: PlaybackSummary) {
        let name = summary.title ?? summary.contentId ?? summary.url
        UserLogs.shared.add(.player, level, "Video \"\(name)\" \(what)", refId: summary.playbackId)
    }

    private func logEnd(_ payload: PlayerPlaybackPayload, of summary: PlaybackSummary) {
        if let error = payload.error {
            log(.error, "failed: \(error.message ?? "unknown error")", summary)
        }
        log(.info, "ended (\(payload.endReason.rawValue)): watched \(payload.watchMs / 1000) s, buffered \(payload.bufferCount) time(s)", summary)
    }

    private func makePayload(_ summary: PlaybackSummary, endedAt: Date, reason: PlaybackEndReason) -> PlayerPlaybackPayload? {
        guard let settings else { return nil }
        return summary.payload(endedAt: endedAt, reason: reason, device: settings.device,
                               networkType: APINetworkInfo.shared.networkType)
    }

    // MARK: - Checkpoints and upload (queue)

    private func minuteTick() {
        saveCheckpoints()
        uploadPending()
    }

    private func saveCheckpoints() {
        let now = Date()
        for active in players.values {
            guard let summary = active.summary, summary.isWorthReporting,
                  let payload = makePayload(summary, endedAt: now, reason: .appKilled) else { continue }
            store?.saveCheckpoint(payload)
        }
    }

    /// Uploads unless one is running or the last failure asked to wait.
    private func uploadPending(completion: (() -> Void)? = nil) {
        guard let store, let uploader, !isUploading, Date() >= nextUploadAt else {
            completion?()
            return
        }
        isUploading = true
        uploader.uploadPending(from: store, queue: queue) { success in
            self.isUploading = false
            self.uploadFailures = success ? 0 : self.uploadFailures + 1
            self.nextUploadAt = Date().addingTimeInterval(PlayerUploader.retryDelay(failures: self.uploadFailures))
            completion?()
        }
    }

    // MARK: - App lifecycle

    /// Going to the background: a paused video is over; one still playing
    /// (background audio, Picture in Picture) is saved as a checkpoint.
    private func handleDidEnterBackground(completion: @escaping () -> Void) {
        let now = Date()
        for (key, active) in players where active.summary != nil && active.status == .paused {
            finish(key: key, reason: .appBackgrounded, at: now)
        }
        saveCheckpoints()
        nextUploadAt = .distantPast // Last chance before iOS may kill the app.
        uploadPending(completion: completion)
    }

    #if canImport(UIKit)
    private func observeAppNotifications() {
        backgroundToken = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { _ in
            self.handleBackgroundOnMain()
        }
    }

    /// Asks iOS for time to finish the upload. Main thread.
    private func handleBackgroundOnMain() {
        let application = UIApplication.shared
        var task = UIBackgroundTaskIdentifier.invalid
        let endTask = {
            guard task != .invalid else { return }
            application.endBackgroundTask(task)
            task = .invalid
        }
        task = application.beginBackgroundTask(withName: "APIObservability.player", expirationHandler: endTask)
        queue.async {
            self.handleDidEnterBackground { DispatchQueue.main.async(execute: endTask) }
        }
    }
    #endif
}
#endif
