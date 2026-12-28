//
//  PlayerTestView.swift
//  observerdemo
//
//  Manual test screen for the Player Observer. Each button plays a video that
//  should show up in the dashboard (Project > Player Observer) with its colour:
//      Good stream    -> green (or yellow if your network buffers > 5 s)
//      Missing video  -> red, "HTTP 404"
//      Bad host       -> red, "cannot find server"
//  For a yellow (long buffering) row, slow the network with the Network Link
//  Conditioner (Settings > Developer) and play the good stream.
//  The SDK finds the player by itself; `setPlayerContent` only names the video.
//

import AVKit
import SwiftUI
import APIObservabilityKit

struct PlayerTestView: View {

    private struct TestVideo: Identifiable {
        let id: String
        let title: String
        let url: String
    }

    private let videos = [
        TestVideo(id: "bipbop_good", title: "Good stream (Apple sample)",
                  url: "https://devstreaming-cdn.apple.com/videos/streaming/examples/img_bipbop_adv_example_fmp4/master.m3u8"),
        TestVideo(id: "missing_404", title: "Missing video (404)",
                  url: "https://devstreaming-cdn.apple.com/videos/streaming/examples/does-not-exist/master.m3u8"),
        TestVideo(id: "bad_host", title: "Bad host",
                  url: "https://video.invalid/stream/master.m3u8?token=secret123"),
    ]

    @State private var player: AVPlayer?
    @State private var userText = "Guest"

    var body: some View {
        VStack(spacing: 12) {
            if let player {
                VideoPlayer(player: player).frame(height: 220)
            } else {
                Text("Pick a video").frame(height: 220)
            }

            ForEach(videos) { video in
                Button(video.title) { play(video) }
                    .buttonStyle(.bordered)
            }

            Button("Close player") {
                // Releasing the player ends the playback ("closed") and uploads it.
                player?.pause()
                player = nil
            }

            HStack {
                Button("Log in as user_42") {
                    APIAnalytics.shared.setUserId("user_42")
                    userText = "user_42"
                }
                Button("Log out") {
                    APIAnalytics.shared.setUserId(nil)
                    userText = "Guest"
                }
            }
            .buttonStyle(.bordered)
            Text("User: \(userText)").font(.footnote)
        }
        .padding()
        .trackScreen("PlayerTest")
        .onDisappear { player = nil }
    }

    private func play(_ video: TestVideo) {
        guard let url = URL(string: video.url) else { return }
        player?.pause() // Otherwise the previous video keeps playing until it is released.
        let newPlayer = AVPlayer(url: url)
        APIAnalytics.shared.setPlayerContent(newPlayer, id: video.id, title: video.title)
        player = newPlayer
        newPlayer.play()
    }
}

#Preview {
    PlayerTestView()
}
