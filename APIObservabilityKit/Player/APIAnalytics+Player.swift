//
//  APIAnalytics+Player.swift
//  APIObservabilityKit
//
//  The Player Observer's only public call. Players are found automatically;
//  this just gives a playback a readable name in the dashboard:
//
//      let player = AVPlayer(url: videoURL)
//      APIAnalytics.shared.setPlayerContent(player, id: "movie_123", title: "Big Buck Bunny")
//

#if canImport(AVFoundation)
import AVFoundation

public extension APIAnalytics {

    /// Names the video that `player` plays now (or, if it has no item yet, the
    /// next one it gets). `id` is your own content ID; both values are optional.
    /// Call it again after `replaceCurrentItem(with:)` for the new video.
    /// Cheap and safe from any thread; it never changes the player.
    func setPlayerContent(_ player: AVPlayer, id: String?, title: String? = nil) {
        let content = PlayerContent(id: id, title: title)
        PlayerContent.set(content, on: player)
        // The player may already be tracked (e.g. AVPlayerViewController set it up first).
        PlayerMonitor.shared.contentSet(content, on: player)
    }
}
#endif
