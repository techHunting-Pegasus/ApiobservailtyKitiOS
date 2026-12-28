//
//  PlaybackSummary.swift
//  APIObservabilityKit
//
//  Turns the player's state changes into one small summary per playback:
//  watch time, startup time, buffering (count, total, longest), the error,
//  and at most 30 key events for the timeline. No per-second data.
//
//  Pure value type: every method takes the time as a parameter, so the rules
//  are unit tested without a real player.
//

import Foundation

/// The running summary of one playback. Only touched on the player monitor's queue.
struct PlaybackSummary {

    static let maxEvents = 30
    /// Shorter buffers are counted but not listed on the timeline.
    static let minListedBufferMs = 1_000
    /// A wait that starts this soon after a seek is loading the new position, not a stall.
    static let seekWaitWindow: TimeInterval = 1.5
    /// An item replaced this soon, before any frame and without an error, was swapped by
    /// the app itself (for example a new item after a DRM or token refresh), not watched.
    static let replacedGraceInterval: TimeInterval = 2

    let playbackId: String
    let startedAt: Date
    let url: String
    var contentId: String?
    var title: String?
    var screen: String?
    var userId: String?

    private(set) var events: [PlayerEventPayload] = []
    private(set) var watchMs = 0
    private(set) var startupMs: Int?
    private(set) var bufferCount = 0
    private(set) var bufferTotalMs = 0
    private(set) var longestBufferMs = 0
    private(set) var error: PlayerErrorPayload?

    private var playRequestedAt: Date?
    private var playingSince: Date?
    private var waitingSince: Date?
    private var waitingIsSeek = false
    private var lastSeekAt: Date?
    private var hasPlayed = false

    init(playbackId: String = UUID().uuidString.lowercased(), startedAt: Date, url: String,
         contentId: String? = nil, title: String? = nil, screen: String? = nil, userId: String? = nil) {
        self.playbackId = playbackId
        self.startedAt = startedAt
        self.url = url
        self.contentId = contentId
        self.title = title
        self.screen = screen
        self.userId = userId
        append(PlayerEventPayload(type: .start, atMs: 0))
    }

    // MARK: - Player state

    /// `timeControlStatus == .waitingToPlayAtSpecifiedRate`: loading before the first
    /// frame (startup), after a seek, or a real stall (buffering).
    mutating func playerWaiting(at date: Date) {
        if playRequestedAt == nil { playRequestedAt = date }
        closePlaying(at: date)
        guard hasPlayed, waitingSince == nil else { return }
        waitingSince = date
        waitingIsSeek = lastSeekAt.map { date.timeIntervalSince($0) <= Self.seekWaitWindow } ?? false
    }

    /// `timeControlStatus == .playing`.
    mutating func playerPlaying(at date: Date) {
        if playRequestedAt == nil { playRequestedAt = date }
        closeWaiting(at: date)
        if !hasPlayed, let requested = playRequestedAt {
            hasPlayed = true
            startupMs = Self.milliseconds(from: requested, to: date)
            append(PlayerEventPayload(type: .firstFrame, atMs: offset(date)))
        } else if playingSince == nil {
            append(PlayerEventPayload(type: .play, atMs: offset(date)))
        }
        if playingSince == nil { playingSince = date }
    }

    /// `timeControlStatus == .paused`.
    mutating func playerPaused(at date: Date) {
        let wasActive = playingSince != nil || waitingSince != nil
        closePlaying(at: date)
        closeWaiting(at: date)
        if hasPlayed && wasActive {
            append(PlayerEventPayload(type: .pause, atMs: offset(date)))
        }
    }

    /// The user (or the app) jumped to another position.
    mutating func seeked(at date: Date) {
        lastSeekAt = date
        append(PlayerEventPayload(type: .seek, atMs: offset(date)))
    }

    // MARK: - Errors

    /// A fatal error (item failed, failed to play to end). The same error again
    /// only raises its count; a different one replaces it (the last error is
    /// usually the one that stopped playback).
    mutating func recordError(_ newError: PlayerErrorPayload, at date: Date) {
        if var current = error, current.isSameError(as: newError) {
            current.count += 1
            error = current
            return
        }
        error = newError
        let detail = newError.httpStatus.map { "HTTP \($0)" } ?? newError.message
        append(PlayerEventPayload(type: .error, atMs: offset(date), detail: detail.map { String($0.prefix(200)) }))
    }

    /// A non-fatal error-log entry (a segment failed and the player recovered).
    mutating func recordWarning(_ detail: String, at date: Date) {
        let text = String(detail.prefix(200))
        if events.last?.type == .warning && events.last?.detail == text { return }
        append(PlayerEventPayload(type: .warning, atMs: offset(date), detail: text))
    }

    // MARK: - Result

    /// The first frame was shown.
    var hasStarted: Bool { hasPlayed }

    /// Worth uploading: play was asked for, or it failed. A player that was only
    /// prepared and never started (e.g. a paused preview) is not a playback.
    var isWorthReporting: Bool { playRequestedAt != nil || error != nil }

    /// An item the app replaced right away, before any frame and without an error.
    /// Dropped, so one video does not show up as extra 0 s rows. A longer startup
    /// wait, an error, or anything that showed a frame is still reported.
    func isAbandonedReplacement(endedAt: Date, reason: PlaybackEndReason) -> Bool {
        reason == .replaced
            && !hasPlayed
            && error == nil
            && endedAt.timeIntervalSince(startedAt) < Self.replacedGraceInterval
    }

    /// The payload as if the playback ended now. Does not change the running summary,
    /// so it also serves the periodic checkpoint saved for a crash or kill.
    func payload(endedAt: Date, reason: PlaybackEndReason, device: PlayerDeviceContext, networkType: String?) -> PlayerPlaybackPayload {
        var closed = self
        closed.closePlaying(at: endedAt)
        closed.closeWaiting(at: endedAt)
        closed.append(PlayerEventPayload(type: .end, atMs: closed.offset(endedAt), detail: reason.rawValue))

        return PlayerPlaybackPayload(
            playbackId: playbackId, userId: userId, deviceId: device.deviceId,
            contentId: contentId, title: title, url: url, screen: screen,
            startedAt: AnalyticsFormat.timestamp(startedAt), endedAt: AnalyticsFormat.timestamp(endedAt),
            watchMs: closed.watchMs, startupMs: closed.startupMs,
            bufferCount: closed.bufferCount, bufferTotalMs: closed.bufferTotalMs, longestBufferMs: closed.longestBufferMs,
            error: closed.error, events: closed.events, endReason: reason,
            appVersion: device.appVersion, osVersion: device.osVersion, deviceModel: device.deviceModel,
            networkType: networkType, sdkVersion: device.sdkVersion, isDebug: device.isDebug
        )
    }

    // MARK: - Private

    private mutating func closePlaying(at date: Date) {
        guard let since = playingSince else { return }
        watchMs += Self.milliseconds(from: since, to: date)
        playingSince = nil
    }

    private mutating func closeWaiting(at date: Date) {
        guard let since = waitingSince else { return }
        waitingSince = nil
        let duration = Self.milliseconds(from: since, to: date)
        if waitingIsSeek {
            // Loading after a seek is expected: listed when noticeable, never counted as buffering.
            if duration >= Self.minListedBufferMs {
                append(PlayerEventPayload(type: .seekWait, atMs: offset(since), durationMs: duration))
            }
            return
        }
        bufferCount += 1
        bufferTotalMs += duration
        longestBufferMs = max(longestBufferMs, duration)
        if duration >= Self.minListedBufferMs {
            append(PlayerEventPayload(type: .buffer, atMs: offset(since), durationMs: duration))
        }
    }

    /// Adds an event. When full, the oldest ordinary event makes room: the start
    /// and errors are kept, so the timeline still shows what went wrong.
    private mutating func append(_ event: PlayerEventPayload) {
        if events.count >= Self.maxEvents {
            if let index = events.firstIndex(where: { $0.type != .start && $0.type != .error }) {
                events.remove(at: index)
            } else if event.type != .error && event.type != .end {
                return
            } else {
                events.removeLast()
            }
        }
        events.append(event)
    }

    private func offset(_ date: Date) -> Int {
        Self.milliseconds(from: startedAt, to: date)
    }

    static func milliseconds(from start: Date, to end: Date) -> Int {
        max(0, Int((end.timeIntervalSince(start) * 1000).rounded()))
    }
}
