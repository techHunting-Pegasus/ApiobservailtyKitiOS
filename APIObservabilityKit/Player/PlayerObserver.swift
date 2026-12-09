//
//  PlayerObserver.swift
//  APIObservabilityKit
//
//  Watches ONE AVPlayer and forwards what happens to `PlayerMonitor`:
//      timeControlStatus      -> playing / waiting (buffering) / paused
//      currentItem            -> a new playback starts, the old one ends
//      item status .failed    -> fatal error
//      item notifications     -> played to end, failed to play to end,
//                                error-log entry (warning), time jumped (seek)
//
//  It never keeps the player alive (weak reference) and never calls back into
//  it on the main thread except to read cheap properties inside KVO callbacks.
//  The observer is attached to its player as an associated object, so it goes
//  away together with the player; its deinit ends the playback as "closed".
//

#if canImport(AVFoundation)
import AVFoundation
import Foundation

/// Observes one player. Created only by `PlayerMonitor.track(_:)`.
final class PlayerObserver: NSObject {

    /// Fixed for the observer's life, so any thread may read it.
    let key = UUID().uuidString
    private weak var player: AVPlayer?
    /// The shared monitor: a singleton, so holding it strongly creates no cycle.
    private let monitor: PlayerMonitor

    // Only touched on the thread that delivers the KVO callback for the player
    // (in practice the main thread) and guarded by `lock` for safety.
    private let lock = NSLock()
    private var playerObservations: [NSKeyValueObservation] = []
    private var itemObservation: NSKeyValueObservation?
    private var itemTokens: [NSObjectProtocol] = []

    init(player: AVPlayer, monitor: PlayerMonitor) {
        self.player = player
        self.monitor = monitor
        super.init()
        observePlayer(player)
    }

    deinit {
        lock.lock()
        let tokens = itemTokens
        lock.unlock()
        tokens.forEach(NotificationCenter.default.removeObserver)
        monitor.playerClosed(key: key)
    }

    // MARK: - Player

    private func observePlayer(_ player: AVPlayer) {
        let itemChange = player.observe(\.currentItem, options: [.initial, .new]) { [weak self] player, _ in
            self?.currentItemChanged(player.currentItem, of: player)
        }
        let statusChange = player.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
            guard let self else { return }
            self.monitor.statusChanged(key: self.key, status: player.timeControlStatus, at: Date())
        }
        lock.lock()
        playerObservations = [itemChange, statusChange]
        lock.unlock()
    }

    /// The player switched to another item (or to none).
    private func currentItemChanged(_ item: AVPlayerItem?, of player: AVPlayer) {
        stopObservingItem()
        let now = Date()
        guard let item else {
            monitor.itemChanged(key: key, to: nil, at: now)
            return
        }
        let info = PlayerMonitor.ItemInfo(
            url: (item.asset as? AVURLAsset)?.url,
            content: PlayerContent.of(item: item, player: player)
        )
        monitor.itemChanged(key: key, to: info, at: now)
        // The status at this moment: an item may already be playing or waiting.
        monitor.statusChanged(key: key, status: player.timeControlStatus, at: now)
        observeItem(item)
    }

    // MARK: - Item

    private func observeItem(_ item: AVPlayerItem) {
        // Locals, so the closures never capture the observer itself.
        let key = self.key
        let monitor = self.monitor
        let statusChange = item.observe(\.status, options: [.initial, .new]) { [monitor] item, _ in
            guard item.status == .failed else { return }
            let error = PlayerErrorInfo.make(error: item.error, logEntry: PlayerErrorInfo.lastLogEntry(of: item))
            monitor.fatalError(key: key, error: error, at: Date())
        }

        let center = NotificationCenter.default
        var tokens: [NSObjectProtocol] = []
        tokens.append(center.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: nil) { [monitor] _ in
            monitor.playedToEnd(key: key, at: Date())
        })
        tokens.append(center.addObserver(forName: AVPlayerItem.failedToPlayToEndTimeNotification, object: item, queue: nil) { [monitor] note in
            let error = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
            let payload = PlayerErrorInfo.make(error: error, logEntry: PlayerErrorInfo.lastLogEntry(of: item))
            monitor.fatalError(key: key, error: payload, at: Date())
        })
        tokens.append(center.addObserver(forName: AVPlayerItem.newErrorLogEntryNotification, object: item, queue: nil) { [monitor] _ in
            guard let entry = PlayerErrorInfo.lastLogEntry(of: item) else { return }
            monitor.warning(key: key, entry: entry, at: Date())
        })
        tokens.append(center.addObserver(forName: AVPlayerItem.timeJumpedNotification, object: item, queue: nil) { [monitor] _ in
            monitor.seeked(key: key, at: Date())
        })

        lock.lock()
        itemObservation = statusChange
        itemTokens = tokens
        lock.unlock()
    }

    private func stopObservingItem() {
        lock.lock()
        let tokens = itemTokens
        itemTokens = []
        itemObservation?.invalidate()
        itemObservation = nil
        lock.unlock()
        tokens.forEach(NotificationCenter.default.removeObserver)
    }
}
#endif
