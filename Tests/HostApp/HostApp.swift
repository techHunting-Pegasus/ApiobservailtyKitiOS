//
//  HostApp.swift
//
//  A small UIKit app that uses the WHOLE SDK the way a real app does, only faster and
//  with everything going wrong. It exits with 0 at the end; a crash ends it earlier.
//  Run with scripts/test-host-app.sh (iOS Simulator).
//

import AVFoundation
import UIKit

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?

    func application(
        _ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = UINavigationController(rootViewController: HomeController())
        window.makeKeyAndVisible()
        self.window = window
        let arguments = ProcessInfo.processInfo.environment
        let test = HostAppTest(
            appServer: arguments["APP_SERVER"] ?? "", sdkServer: arguments["SDK_SERVER"] ?? "", window: window
        )
        Task { @MainActor in await test.run() }
        return true
    }
}

final class HomeController: UIViewController {}
final class DetailController: UIViewController {}
/// Never released: the leak detector must report it, not trip over it.
final class LeakyController: UIViewController {
    static var kept: [UIViewController] = []
}

@MainActor
final class HostAppTest {
    let appServer: String
    let sdkServer: String
    let window: UIWindow

    init(appServer: String, sdkServer: String, window: UIWindow) {
        self.appServer = appServer
        self.sdkServer = sdkServer
        self.window = window
    }

    func run() async {
        for round in 1...3 {
            report("round \(round): start, SDK server \(sdkServer)")
            startSDK()
            requests(count: 1_500)
            logsAndEvents()
            await screens()
            await players()
            await appLifecycle()
            report("round \(round): wait for the 3 s leak check and the 5 s and upload timers")
            await sleep(8)
            APIAnalytics.shared.stop()
            APIObservability.shared.stop()
            print("after stop")
            await sleep(0.5)
        }
        report("start and stop 50 times")
        for _ in 0..<50 {
            startSDK()
            print("switch")
            APIAnalytics.shared.stop()
            APIObservability.shared.stop()
        }
        await sleep(2)
        report("HOST APP PASS")
        exit(0)
    }

    private func startSDK() {
        APIObservability.shared.start(configuration: APIObservabilityConfiguration(
            interval: 1, batchSize: 5, monitoringURL: URL(string: sdkServer + "/api/v1/monitoring/logs"), apikey: "test"
        ))
        var configuration = APIAnalyticsConfiguration(
            apiKey: "test", endpoint: URL(string: sdkServer + "/api/v1/analytics/events")!, flushInterval: 1
        )
        configuration.batchSize = 7
        APIAnalytics.shared.start(configuration: configuration)
    }

    private func requests(count: Int) {
        report("\(count) requests, half of them cancelled")
        var kinds = ["ok", "empty", "html", "hang-up", "cut-off", "slow", "error500", "big"]
        if ProcessInfo.processInfo.environment["ONLY_NORMAL_ANSWERS"] == nil {
            kinds += ["garbage", "cut-json", "huge-number", "deep"]
        }
        for index in 0..<count {
            var request = URLRequest(url: URL(string: "\(appServer)/\(kinds[index % kinds.count])/\(index)")!)
            if index % 3 == 0 {
                request.httpMethod = "POST"
                request.httpBody = Data(repeating: UInt8(index % 256), count: 20_000)
            }
            let task = URLSession.shared.dataTask(with: request) { _, _, _ in }
            task.resume()
            if index % 2 == 0 {
                DispatchQueue.global().asyncAfter(deadline: .now() + .random(in: 0...3)) { task.cancel() }
            }
        }
        // The SDK reads and writes the user while requests end.
        DispatchQueue.global().async {
            for index in 0..<500 { APIAnalytics.shared.setUserId(index % 2 == 0 ? "user_\(index)" : nil) }
        }
    }

    private func logsAndEvents() {
        report("print, NSLog and events from many threads")
        for thread in 0..<8 {
            DispatchQueue.global().async {
                for index in 0..<400 {
                    print("thread \(thread) line \(index) token=abc 🙂 \(String(repeating: "x", count: index * 10))")
                    if index % 20 == 0 { NSLog("%@", "NSLog \(index)") }
                    APILog.error("error \(index)")
                    APIAnalytics.shared.logEvent("event_\(index % 5)", parameters: [
                        "nan": Double.nan, "infinite": Double.infinity, "big": Int.max, "text": "🙂é",
                        "date": Date(), "bad key!": 1,
                    ])
                    APIAnalytics.shared.logEvent("", parameters: [:])
                    APIAnalytics.shared.logError(NSError(domain: "", code: .min), context: String(repeating: "c", count: 500))
                }
            }
        }
    }

    private func screens() async {
        report("open and close screens")
        guard let navigation = window.rootViewController as? UINavigationController else { return }
        for index in 0..<15 {
            let screen: UIViewController = index % 5 == 0 ? LeakyController() : DetailController()
            if screen is LeakyController { LeakyController.kept.append(screen) }
            screen.addChild(DetailController())
            navigation.pushViewController(screen, animated: false)
            await sleep(0.05)
            navigation.popViewController(animated: false)
            let sheet = DetailController()
            navigation.present(sheet, animated: false)
            await sleep(0.05)
            await withCheckedContinuation { done in sheet.dismiss(animated: false) { done.resume() } }
        }
    }

    private func players() async {
        report("players with broken videos")
        let urls = ["ok", "garbage", "error500", "hang-up"].compactMap { URL(string: "\(appServer)/\($0)/video.m3u8") }
        for index in 0..<40 {
            var player: AVPlayer? = index % 2 == 0 ? AVPlayer() : AVQueuePlayer()
            player?.replaceCurrentItem(with: AVPlayerItem(url: urls[index % urls.count]))
            if let player { APIAnalytics.shared.setPlayerContent(player, id: "\(index)", title: "Video 🙂") }
            player?.play()
            if index % 3 == 0 { await sleep(0.05) }
            player?.replaceCurrentItem(with: AVPlayerItem(url: urls[(index + 1) % urls.count]))
            player?.playImmediately(atRate: 2)
            player?.replaceCurrentItem(with: nil)
            player = nil
        }
        // Some apps release the player on a background thread.
        for _ in 0..<20 {
            DispatchQueue.global().async {
                let player = AVPlayer(url: urls[0])
                player.play()
                player.pause()
            }
        }
        await sleep(1)
    }

    private func appLifecycle() async {
        report("background, foreground, memory warning")
        let center = NotificationCenter.default
        for _ in 0..<5 {
            center.post(name: UIApplication.didEnterBackgroundNotification, object: UIApplication.shared)
            await sleep(0.05)
            center.post(name: UIApplication.willEnterForegroundNotification, object: UIApplication.shared)
            center.post(name: UIApplication.didReceiveMemoryWarningNotification, object: UIApplication.shared)
            await sleep(0.05)
        }
    }

    private func sleep(_ seconds: Double) async {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    /// To a file, because the SDK is busy with stdout.
    private func report(_ text: String) {
        guard let path = ProcessInfo.processInfo.environment["REPORT_FILE"], let file = fopen(path, "a") else { return }
        fputs(text + "\n", file)
        fclose(file)
    }
}
