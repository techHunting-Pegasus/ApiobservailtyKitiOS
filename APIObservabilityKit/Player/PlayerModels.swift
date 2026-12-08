//
//  PlayerModels.swift
//  APIObservabilityKit
//
//  What the Player Observer sends: one summary per video playback, as
//  `POST /api/v1/player/playbacks` expects (`{ schemaVersion, playbacks: [...] }`).
//  New fields may be added later; existing names never change.
//

import Foundation

/// The player's own error. Built by `PlayerErrorInfo`.
struct PlayerErrorPayload: Codable, Equatable {
    var domain: String?
    var code: Int?
    var message: String?
    var underlyingDomain: String?
    var underlyingCode: Int?
    var underlyingMessage: String?
    /// From the item's error log (e.g. 404), the most useful value when present.
    var httpStatus: Int?
    var uri: String?
    var comment: String?
    /// How many times the same error happened in this playback.
    var count: Int = 1

    /// Same kind of error: merged into one entry with a count instead of many rows.
    func isSameError(as other: PlayerErrorPayload) -> Bool {
        domain == other.domain && code == other.code && httpStatus == other.httpStatus
            && underlyingDomain == other.underlyingDomain && underlyingCode == other.underlyingCode
    }
}

/// One key moment of a playback, for the dashboard timeline.
struct PlayerEventPayload: Codable, Equatable {
    enum Kind: String, Codable {
        case start, firstFrame = "first_frame", play, pause, seek, buffer
        case seekWait = "seek_wait", warning, error, end
    }

    let type: Kind
    /// Milliseconds since the playback started.
    let atMs: Int
    var durationMs: Int?
    var detail: String?
}

/// Why a playback ended.
enum PlaybackEndReason: String, Codable {
    case ended, replaced, closed
    case appBackgrounded = "app_backgrounded"
    case appKilled = "app_killed"
    case error
}

/// One finished playback.
struct PlayerPlaybackPayload: Codable, Equatable {
    let playbackId: String
    var userId: String?
    let deviceId: String
    var contentId: String?
    var title: String?
    let url: String
    var screen: String?
    let startedAt: String
    let endedAt: String
    let watchMs: Int
    var startupMs: Int?
    let bufferCount: Int
    let bufferTotalMs: Int
    let longestBufferMs: Int
    var error: PlayerErrorPayload?
    let events: [PlayerEventPayload]
    let endReason: PlaybackEndReason
    let appVersion: String
    let osVersion: String
    let deviceModel: String
    var networkType: String?
    let sdkVersion: String
    let isDebug: Bool
}

/// `{ "schemaVersion": 1, "playbacks": [...] }`
struct PlayerPlaybackBatch: Codable {
    static let currentSchemaVersion = 1

    var schemaVersion = PlayerPlaybackBatch.currentSchemaVersion
    let playbacks: [PlayerPlaybackPayload]
}

/// Device and app details shared by every playback of this launch.
struct PlayerDeviceContext: Equatable {
    let deviceId: String
    let appVersion: String
    let osVersion: String
    let deviceModel: String
    let sdkVersion: String
    let isDebug: Bool
}

/// The SDK version sent with each playback, so the backend can tell old clients apart.
enum PlayerSDKVersion {
    static let current = "1.4.0"
}
