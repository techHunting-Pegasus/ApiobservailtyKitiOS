//
//  PlayerStore.swift
//  APIObservabilityKit
//
//  Playbacks waiting for upload, on disk so nothing is lost offline or when
//  the app is killed:
//      <supportDirectory>/pending-player/<playbackId>.json         finished, max 300
//      <supportDirectory>/pending-player/active/<playbackId>.json  still playing
//
//  An "active" file is a checkpoint saved every minute while a video plays. If
//  the app is killed or crashes, the next launch turns it into a finished
//  playback with endReason "app_killed", so the dashboard still shows it.
//  Only used on the player monitor's queue (not thread-safe).
//

import Foundation

/// Files of playbacks not uploaded yet.
struct PlayerStore {

    /// About 300 x 3 KB = 1 MB at most on disk.
    static let maxPendingFiles = 300

    let directory: URL
    var activeDirectory: URL { directory.appendingPathComponent("active", isDirectory: true) }

    /// `<supportDirectory>/pending-player/`
    init(supportDirectory: URL) {
        directory = supportDirectory.appendingPathComponent("pending-player", isDirectory: true)
    }

    // MARK: - Finished playbacks

    /// Saves a finished playback, removes its checkpoint, then trims to `maxPendingFiles`.
    func saveFinished(_ playback: PlayerPlaybackPayload) {
        guard write(playback, to: directory) else { return }
        try? FileManager.default.removeItem(at: activeURL(for: playback.playbackId))
        trimPending()
    }

    /// Pending finished playbacks, oldest first.
    func pendingFiles() -> [URL] {
        PendingCrashStore(directory: directory).files()
    }

    func remove(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
    }

    // MARK: - Checkpoints

    /// Saves (overwrites) the checkpoint of a playback that is still running.
    func saveCheckpoint(_ playback: PlayerPlaybackPayload) {
        write(playback, to: activeDirectory)
    }

    /// Removes the checkpoint of a playback that ended without being worth uploading.
    func removeCheckpoint(playbackId: String) {
        remove(activeURL(for: playbackId))
    }

    /// Turns every checkpoint left by an earlier run into a finished playback with
    /// endReason `app_killed`. Call once at start, before any new playback begins.
    func recoverCheckpoints() {
        for file in PendingCrashStore(directory: activeDirectory).files() {
            if let data = try? Data(contentsOf: file),
               let playback = try? JSONDecoder().decode(PlayerPlaybackPayload.self, from: data) {
                saveFinished(playback.withEndReason(.appKilled))
            }
            remove(file) // Unreadable checkpoints are dropped too: they would never upload.
        }
    }

    // MARK: - Private

    private func activeURL(for playbackId: String) -> URL {
        activeDirectory.appendingPathComponent("\(playbackId).json")
    }

    @discardableResult
    private func write(_ playback: PlayerPlaybackPayload, to folder: URL) -> Bool {
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let url = folder.appendingPathComponent("\(playback.playbackId).json")
            try JSONEncoder().encode(playback).write(to: url, options: .atomic)
            return true
        } catch {
            APIObservabilityLogger.log("APIAnalytics: could not save player playback: \(error.localizedDescription)")
            return false
        }
    }

    /// Over the cap, drops the oldest healthy playbacks first, so the playbacks
    /// with errors or long buffering (the ones worth looking at) survive longest.
    private func trimPending() {
        let files = pendingFiles()
        var extra = files.count - Self.maxPendingFiles
        guard extra > 0 else { return }
        for file in files where extra > 0 && isHealthy(file) {
            remove(file)
            extra -= 1
        }
        for file in pendingFiles().prefix(max(0, extra)) {
            remove(file)
        }
    }

    private func isHealthy(_ file: URL) -> Bool {
        guard let data = try? Data(contentsOf: file),
              let playback = try? JSONDecoder().decode(PlayerPlaybackPayload.self, from: data) else {
            return true // Unreadable: the cheapest file to lose.
        }
        return playback.error == nil
            && playback.longestBufferMs <= PlayerStatusHint.longBufferMs
            && playback.bufferTotalMs <= PlayerStatusHint.totalBufferMs
    }
}

/// The backend's default "yellow" limits. Only used to decide what to drop first
/// when the device is offline for long; the backend sets the real status.
enum PlayerStatusHint {
    static let longBufferMs = 5_000
    static let totalBufferMs = 15_000
}

extension PlayerPlaybackPayload {
    /// The same playback with another end reason (e.g. a checkpoint recovered as `app_killed`).
    func withEndReason(_ reason: PlaybackEndReason) -> PlayerPlaybackPayload {
        PlayerPlaybackPayload(
            playbackId: playbackId, userId: userId, deviceId: deviceId,
            contentId: contentId, title: title, url: url, screen: screen,
            startedAt: startedAt, endedAt: endedAt, watchMs: watchMs, startupMs: startupMs,
            bufferCount: bufferCount, bufferTotalMs: bufferTotalMs, longestBufferMs: longestBufferMs,
            error: error, events: events.map { $0.type == .end ? $0.withDetail(reason.rawValue) : $0 },
            endReason: reason, appVersion: appVersion, osVersion: osVersion, deviceModel: deviceModel,
            networkType: networkType, sdkVersion: sdkVersion, isDebug: isDebug
        )
    }
}

extension PlayerEventPayload {
    func withDetail(_ newDetail: String) -> PlayerEventPayload {
        var copy = self
        copy.detail = newDetail
        return copy
    }
}
