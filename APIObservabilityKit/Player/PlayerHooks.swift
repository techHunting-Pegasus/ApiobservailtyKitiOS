//
//  PlayerHooks.swift
//  APIObservabilityKit
//
//  Finds every AVPlayer the app uses, with no code in the app: the first time a
//  player gets an item or is told to play, `PlayerMonitor` starts watching it.
//  Covers AVPlayerViewController, SwiftUI VideoPlayer, AVPlayerLayer and
//  AVQueuePlayer, because they all go through these AVPlayer methods:
//  play(), the rate setter, playImmediately(atRate:) and replaceCurrentItem(with:).
//
//  Why these methods and not init: AVPlayer has several initializers and some
//  are not overridable from Swift; every real playback calls one of these.
//  Each hook calls the original method FIRST, so the app's behaviour never changes.
//

#if canImport(AVFoundation)
import AVFoundation
import ObjectiveC

extension AVPlayer {

    /// Swaps the four methods once. Safe to call many times.
    static func enablePlayerObserverHooks() {
        _ = swizzleOnce
    }

    private static let swizzleOnce: Void = {
        exchange(#selector(AVPlayer.play), with: #selector(AVPlayer.apiobs_play))
        exchange(#selector(setter: AVPlayer.rate), with: #selector(AVPlayer.apiobs_setRate(_:)))
        exchange(#selector(AVPlayer.playImmediately(atRate:)), with: #selector(AVPlayer.apiobs_playImmediately(atRate:)))
        exchange(#selector(AVPlayer.replaceCurrentItem(with:)), with: #selector(AVPlayer.apiobs_replaceCurrentItem(with:)))
    }()

    private static func exchange(_ original: Selector, with replacement: Selector) {
        guard
            let originalMethod = class_getInstanceMethod(AVPlayer.self, original),
            let replacementMethod = class_getInstanceMethod(AVPlayer.self, replacement)
        else {
            APIObservabilityLogger.log("APIAnalytics: could not hook AVPlayer.\(original), players not tracked")
            return
        }
        method_exchangeImplementations(originalMethod, replacementMethod)
    }

    // After the exchange, each `apiobs_` name points to the original method.

    @objc private func apiobs_play() {
        apiobs_play()
        PlayerMonitor.shared.track(self)
    }

    @objc private func apiobs_setRate(_ rate: Float) {
        apiobs_setRate(rate)
        if rate != 0 {
            PlayerMonitor.shared.track(self)
        }
    }

    @objc private func apiobs_playImmediately(atRate rate: Float) {
        apiobs_playImmediately(atRate: rate)
        if rate != 0 {
            PlayerMonitor.shared.track(self)
        }
    }

    @objc private func apiobs_replaceCurrentItem(with item: AVPlayerItem?) {
        apiobs_replaceCurrentItem(with: item)
        if item != nil {
            PlayerMonitor.shared.track(self)
        }
    }
}
#endif
