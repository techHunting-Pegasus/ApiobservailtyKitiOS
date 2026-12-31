import Foundation

/// Usage: applab <case> <root>. The whole SDK on macOS.
@main enum AppLab {
    static func report(_ name: String, _ value: Any) { FileHandle.standardError.write(Data("R|\(name)|\(value)\n".utf8)) }
    static func ms(_ work: () -> Void) -> Double {
        let s = DispatchTime.now().uptimeNanoseconds; work(); return Double(DispatchTime.now().uptimeNanoseconds - s) / 1e6
    }
    @MainActor static func start(_ endpoint: String, performance: Bool = false) {
        APIAnalytics.shared.start(configuration: .init(apiKey: "k", endpoint: URL(string: endpoint)!, flushInterval: 3600, batchSize: 100_000,
            autoTrackCrashes: false, logUploads: false, autoTrackPerformance: performance, autoTrackPlayers: false, captureLogs: false))
    }
    static func depth(_ n: Int) -> Int { var a = [Int](repeating: n, count: 4); a[n % 4] += 1; return n < 0 ? 0 : depth(n + 1) + a[n % 4] }

    @MainActor static func main() {
        let root = CommandLine.arguments[2]
        switch CommandLine.arguments[1] {
        case "nan":
            start(root + "/api/v1/analytics/events"); Thread.sleep(forTimeInterval: 0.5)
            APIAnalytics.shared.logEvent("good_before")
            APIAnalytics.shared.logEvent("bad", parameters: ["speed": Double.nan, "city": "Delhi"])
            for i in 0..<5 { APIAnalytics.shared.logEvent("good_after_\(i)") }
            Thread.sleep(forTimeInterval: 0.5)
            let saved = (try? String(contentsOf: AnalyticsEventStore.defaultFileURL, encoding: .utf8)) ?? ""
            report("8 saved on disk: good_before / bad / good_after", "\(saved.contains("good_before")) / \(saved.contains("\"bad\"")) / \(saved.contains("good_after_4"))")
            APIAnalytics.shared.flush(); Thread.sleep(forTimeInterval: 1.5)
            let names = try? String(contentsOf: URL(string: root + "/events")!, encoding: .utf8)
            report("8 events that reached the server", names ?? "none")
        case "wait":
            start("http://127.0.0.1:9/api/v1/analytics/events"); Thread.sleep(forTimeInterval: 0.5)
            for i in 0..<20 { APIAnalytics.shared.logEvent("tap", parameters: ["i": i]) }
            report("4 main thread waits after 20 quick events", String(format: "%.1f ms", ms { _ = APIAnalytics.shared.isDebugEnabled }))
            Thread.sleep(forTimeInterval: 1)
            for i in 0..<1000 { APIAnalytics.shared.logEvent("tap", parameters: ["i": i]) }
            report("4 main thread waits after 1,000 quick events", String(format: "%.1f ms", ms { _ = APIAnalytics.shared.isDebugEnabled }))
            Thread.sleep(forTimeInterval: 15)
            for i in 0..<1 { APIAnalytics.shared.logEvent("tap", parameters: ["i": i]) }
            let saved = AnalyticsEventStore().events.count
            report("4 events a new launch can read", saved)
        case "store":
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let store = AnalyticsEventStore(fileURL: url)
            func event() -> PendingAnalyticsEvent { PendingAnalyticsEvent(event: AnalyticsEvent(eventId: AnalyticsFormat.newId(), name: "tap", type: "custom", properties: ["i": .int(1)], timestamp: AnalyticsFormat.timestamp(), sessionId: AnalyticsFormat.newId(), anonymousId: AnalyticsFormat.newId(), userId: nil, platform: "ios", appVersion: "1", iosVersion: "1", deviceModel: "x"), debug: false) }
            for target in [20, 950] {
                while store.events.count < target { store.append(event()) }
                let t = ms { for _ in 0..<20 { store.append(event()) } } / 20
                report("4 saving one event with \(target) waiting", String(format: "%.2f ms", t))
            }
        case "overflow-main", "overflow-thread":
            AnalyticsCrashReporter.install(markerURL: AnalyticsCrashReporter.markerURL(in: FileManager.default.temporaryDirectory))
            if CommandLine.arguments[1] == "overflow-main" { print(depth(1)) } else { Thread { print(depth(1)) }.start(); Thread.sleep(forTimeInterval: 5) }
        case "overflow-read":
            let r = AnalyticsCrashReporter.takePendingReport(markerURL: AnalyticsCrashReporter.markerURL(in: FileManager.default.temporaryDirectory))
            report("7 " + root, r.map { "\($0.properties["signal"]!), \($0.frames.count) stack lines" } ?? "NO RECORD")
        case "freeze": // Killed from outside after 4 s.
            start("http://127.0.0.1:9/api/v1/analytics/events", performance: true)
            RunLoop.main.run(until: Date().addingTimeInterval(3)); Thread.sleep(forTimeInterval: Double(root)!)
            RunLoop.main.run(until: Date().addingTimeInterval(1.5))
        case "freeze-read":
            let dir = AnalyticsEventStore.defaultFileURL.deletingLastPathComponent().appendingPathComponent("pending-performance/issues")
            let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
            let texts = files.compactMap { try? String(contentsOf: $0, encoding: .utf8) }.filter { $0.contains("\"hang\"") }
            report("16 " + root, "\(texts.count) hang report(s), marked app_killed: \(texts.filter { $0.contains("app_killed") }.count)")
        default: break
        }
    }
}
