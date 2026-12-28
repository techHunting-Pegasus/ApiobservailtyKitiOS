//
//  UserLogs.swift
//  APIObservabilityKit
//
//  The centre of the dashboard's Realtime and Saved logs tabs. Every source adds
//  its lines here:
//
//      print / NSLog ─▶ ConsoleCapture ─┐
//      APILog (public) ─────────────────┤
//      API requests, events, screens, ──┼─▶ add() ─▶ LogRateLimiter ─▶ LogMasker ─▶ UserLogStore (disk)
//      crashes, player, performance     │                                               │ every 2 s
//                                       ┘                            backend ◀─ UserLogUploader
//
//  The answer of each upload carries the dashboard's live debug switch.
//

import Foundation

/// Collects, saves and uploads log lines. `add` is safe on any thread and returns at once.
final class UserLogs: @unchecked Sendable {

    static let shared = UserLogs()

    /// What the logs need from the analytics configuration.
    struct Settings {
        let uploader: UserLogUploader
        let installId: String
        let deviceModel: String
        let osVersion: String
        let appVersion: String
        let supportDirectory: URL
        /// Called after each upload with the dashboard's live debug switch.
        let onDebugSwitch: (Bool) -> Void
    }

    /// The backend keeps at most this many characters per line.
    static let maxMessageLength = 8_000

    private let queue = DispatchQueue(label: "com.apiobservability.user-logs", qos: .utility)

    private let lock = NSLock()
    private var isStarted = false             // Guarded by lock.
    private var rateLimiter = LogRateLimiter() // Guarded by lock.

    // Queue only.
    private var settings: Settings?
    private var store: UserLogStore?
    private var sessionId = ""
    private var nextSeq = 0
    private var currentScreen: String?
    private var isUploadScheduled = false
    private var isUploading = false
    private var failures = 0

    init() {}

    // MARK: - Start and stop

    /// Starts once; later calls are ignored until `stop`.
    func start(_ settings: Settings) {
        lock.lock()
        let alreadyStarted = isStarted
        isStarted = true
        lock.unlock()
        guard !alreadyStarted else { return }

        queue.async {
            self.settings = settings
            self.store = UserLogStore(supportDirectory: settings.supportDirectory)
            self.sessionId = AnalyticsFormat.newId()
            self.nextSeq = 0
            self.failures = 0
            self.scheduleUpload() // Sends what earlier launches left behind.
        }
    }

    /// Stops collecting and uploading. Lines not sent yet stay on disk for the next start.
    func stop() {
        lock.lock()
        isStarted = false
        lock.unlock()
        queue.async {
            self.store?.closeOpenFile()
            self.store = nil
            self.settings = nil
            self.currentScreen = nil
        }
    }

    // MARK: - Lines

    /// Adds one line. Does nothing while the SDK is off.
    func add(
        _ type: UserLogType, _ level: UserLogLevel, _ message: @autoclosure () -> String,
        refId: String? = nil, at date: Date = Date()
    ) {
        lock.lock()
        guard isStarted else { return lock.unlock() }
        let line = rateLimiter.countLine(now: ProcessInfo.processInfo.systemUptime)
        lock.unlock()

        guard line.isAllowed else { return }
        let message = message()
        queue.async {
            if line.droppedBefore > 0 {
                self.save(.system, .warning, "\(line.droppedBefore) log line(s) dropped: more than \(LogRateLimiter.maxLinesPerSecond) per second", refId: nil, at: date)
            }
            self.save(type, level, message, refId: refId, at: date)
        }
    }

    /// Later lines carry this screen name.
    func setScreen(_ name: String) {
        queue.async { self.currentScreen = name }
    }

    private func save(_ type: UserLogType, _ level: UserLogLevel, _ message: String, refId: String?, at date: Date) {
        guard let store else { return }
        let entry = UserLogEntry(
            seq: nextSeq,
            at: AnalyticsFormat.timestamp(date),
            type: type,
            level: level,
            // Cut first: masking a huge text would be slow.
            message: LogMasker.mask(String(message.prefix(Self.maxMessageLength))),
            screen: currentScreen,
            refId: refId
        )
        nextSeq += 1
        store.append(entry, owner: UserLogOwner(
            sessionId: sessionId,
            userId: AnalyticsUserId.current(),
            email: AnalyticsUserId.currentEmail()
        ))
        scheduleUpload()
    }

    // MARK: - Upload

    /// Uploads 2 seconds after the first waiting line. There is no repeating timer,
    /// so an idle app is never woken up.
    private func scheduleUpload() {
        guard !isUploadScheduled, !isUploading else { return }
        isUploadScheduled = true
        queue.asyncAfter(deadline: .now() + UserLogUploader.delay(failures: failures)) {
            self.isUploadScheduled = false
            self.uploadNextFile()
        }
    }

    /// Sends the oldest file, then the next one, until nothing is left.
    private func uploadNextFile() {
        guard !isUploading, let settings, let store, let file = store.nextFile() else { return }
        guard let content = store.read(file) else {
            store.remove(file) // Damaged: it would block the files after it.
            // Later, not now: a file that cannot be deleted either would repeat this forever.
            failures += 1
            return scheduleUpload()
        }
        let batch = UserLogBatch(
            installId: settings.installId,
            sessionId: content.owner.sessionId,
            userId: content.owner.userId,
            email: content.owner.email,
            deviceModel: settings.deviceModel,
            osVersion: settings.osVersion,
            appVersion: settings.appVersion,
            sentAt: AnalyticsFormat.timestamp(),
            logs: content.entries
        )
        isUploading = true
        settings.uploader.send(batch) { outcome in
            self.queue.async { self.uploadFinished(file, outcome: outcome) }
        }
    }

    private func uploadFinished(_ file: URL, outcome: UserLogUploader.Outcome) {
        isUploading = false
        // Stopped in the meantime: the file is sent again later, and the backend ignores repeated lines.
        guard let settings, let store else { return }
        switch outcome {
        case .accepted(let debugEnabled):
            failures = 0
            store.remove(file)
            settings.onDebugSwitch(debugEnabled)
        case .rejected:
            failures = 0
            store.remove(file)
        case .retryLater:
            failures += 1
        }
        if !store.isEmpty { scheduleUpload() }
    }

    /// Waits until every added line is handled. Tests only.
    func waitUntilIdle() {
        queue.sync {}
    }
}
