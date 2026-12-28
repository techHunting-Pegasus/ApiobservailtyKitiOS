// Player Observer tests: URL cleaning, error details, the playback summary
// rules (startup, buffering, seeks, event cap), the disk store (cap, checkpoints),
// the uploader (batches of 20, keep/delete rules, backoff), the user ID, content
// tags, and a live AVPlayer playing a real audio file through PlayerMonitor.
// Run with `bash scripts/test-player.sh` (macOS, no simulator needed).
import AVFoundation
import Foundation

/// Answers uploads by the first path component: /s202/..., /s422/..., /s500/...; /offline/... fails like no network.
private final class MockPlayerServer: URLProtocol {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var bodies: [Data] = []

    static func takeBodies() -> [Data] {
        lock.lock(); defer { lock.unlock() }
        let result = bodies
        bodies = []
        return result
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        if let body = request.httpBody ?? request.httpBodyStream.map(Self.read) {
            Self.lock.lock(); Self.bodies.append(body); Self.lock.unlock()
        }
        let first = request.url?.pathComponents.dropFirst().first ?? ""
        guard first != "offline", let url = request.url, let status = Int(first.dropFirst()) else {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data())
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func read(_ stream: InputStream) -> Data {
        stream.open(); defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }
}

@main
enum PlayerTests {
    static func check(_ condition: @autoclosure () -> Bool, _ message: String) {
        guard condition() else { fatalError(message) }
    }

    static let device = PlayerDeviceContext(deviceId: "device-1", appVersion: "1.0", osVersion: "17.0",
                                            deviceModel: "iPhone15,2", sdkVersion: PlayerSDKVersion.current, isDebug: true)
    static let mockSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockPlayerServer.self]
        return URLSession(configuration: configuration)
    }()

    static func main() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("player-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        testURLSanitizer()
        testErrorInfo()
        testSummaryStartupAndBuffering()
        testSummarySeeksAndShortBuffers()
        testSummaryErrorsAndEventCap()
        testSummaryWorthReporting()
        testAbandonedReplacement()
        testIgnoredScreenClasses()
        testPayloadJSON()
        testStoreCapKeepsProblems(directory)
        testCheckpointRecovery(directory)
        testUploader(directory)
        testUploaderBatches(directory)
        testRetryDelay()
        testEndpoint()
        testUserId()
        testContentTags()
        try testLivePlayback(directory)
        try testLiveFailure(directory)
        // Last: it starts PlayerMonitor.shared (the hooks report to it), which the tests above do not use.
        try testLivePlayImmediately(directory)
        print("Player tests passed")
    }

    // MARK: - URL and errors

    static func testURLSanitizer() {
        let signed = URL(string: "https://cdn.example.com/v/movie/master.m3u8?token=abc&Signature=xyz")
        check(PlayerURLSanitizer.sanitize(signed) == "https://cdn.example.com/v/movie/master.m3u8", "query not stripped")
        let jwt = URL(string: "https://cdn.example.com/eyJhbGciOiJIUzI1NiJ9.e30.sig/index.m3u8")
        check(PlayerURLSanitizer.sanitize(jwt) == "https://cdn.example.com/:token/index.m3u8", "JWT segment not hidden")
        let key = URL(string: "https://cdn.example.com/a1B2c3D4e5F6g7H8i9J0k1L2m3N4o5P6q7/seg.ts")
        check(PlayerURLSanitizer.sanitize(key) == "https://cdn.example.com/:token/seg.ts", "long key not hidden")
        let uuid = URL(string: "https://cdn.example.com/0E7D1D9C-2C55-4D3A-9E43-6C4D1F3B8A11/seg.ts")
        check(PlayerURLSanitizer.sanitize(uuid).contains("0E7D1D9C"), "UUID wrongly hidden")
        check(PlayerURLSanitizer.sanitize(URL(string: "http://host:8080/a.mp4")) == "http://host:8080/a.mp4", "port lost")
        check(PlayerURLSanitizer.sanitize(URL(fileURLWithPath: "/Users/jane/Movies/clip.mov")) == "file:///clip.mov", "file path leaked")
        check(PlayerURLSanitizer.sanitize(nil) == "unknown", "nil URL")
        check(PlayerURLSanitizer.sanitize(URL(string: "data:abc")) == "unknown", "data URL")
    }

    static func testErrorInfo() {
        let underlying = NSError(domain: NSURLErrorDomain, code: -1009, userInfo: [NSLocalizedDescriptionKey: "Offline"])
        let error = NSError(domain: "AVFoundationErrorDomain", code: -11800,
                            userInfo: [NSLocalizedDescriptionKey: "The operation could not be completed", NSUnderlyingErrorKey: underlying])
        let log = PlayerErrorInfo.LogEntry(domain: "CoreMediaErrorDomain", statusCode: -12938,
                                           comment: "HTTP 404: File Not Found", uri: "https://cdn/x/seg.ts?token=1")
        let payload = PlayerErrorInfo.make(error: error, logEntry: log)
        check(payload?.domain == "AVFoundationErrorDomain" && payload?.code == -11800, "top error lost")
        check(payload?.underlyingDomain == NSURLErrorDomain && payload?.underlyingCode == -1009, "underlying lost")
        check(payload?.httpStatus == 404, "HTTP status not read from comment")
        check(payload?.uri == "https://cdn/x/seg.ts", "error URI not sanitized")

        let logOnly = PlayerErrorInfo.make(error: nil, logEntry: .init(domain: "CoreMediaErrorDomain", statusCode: 403, comment: nil, uri: nil))
        check(logOnly?.domain == "CoreMediaErrorDomain" && logOnly?.httpStatus == 403, "log-only error")
        check(PlayerErrorInfo.make(error: nil, logEntry: nil) == nil, "nothing should give nil")
        check(PlayerErrorInfo.httpStatus(statusCode: -1, comment: "HTTP 999") == nil, "999 is not HTTP")
    }

    // MARK: - Summary

    static let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    static func at(_ seconds: Double) -> Date { t0.addingTimeInterval(seconds) }

    static func testSummaryStartupAndBuffering() {
        var summary = PlaybackSummary(startedAt: at(0), url: "https://x/a.m3u8")
        summary.playerWaiting(at: at(0.2))      // asked to play, loading
        summary.playerPlaying(at: at(1.2))      // first frame after 1 s
        summary.playerWaiting(at: at(11.2))     // stall
        summary.playerPlaying(at: at(17.2))     // 6 s buffer
        summary.playerWaiting(at: at(20))
        summary.playerPlaying(at: at(20.5))     // 0.5 s buffer, counted but not listed
        summary.playerPaused(at: at(30.5))

        check(summary.startupMs == 1_000, "startup \(String(describing: summary.startupMs))")
        check(summary.bufferCount == 2 && summary.bufferTotalMs == 6_500 && summary.longestBufferMs == 6_000,
              "buffers \(summary.bufferCount) \(summary.bufferTotalMs) \(summary.longestBufferMs)")
        check(summary.watchMs == 10_000 + 2_800 + 10_000, "watch \(summary.watchMs)")
        let kinds = summary.events.map(\.type)
        check(kinds == [.start, .firstFrame, .buffer, .play, .play, .pause], "events \(kinds)")
        check(summary.events[2].durationMs == 6_000 && summary.events[2].atMs == 11_200, "buffer event")
    }

    static func testSummarySeeksAndShortBuffers() {
        var summary = PlaybackSummary(startedAt: at(0), url: "u")
        summary.playerPlaying(at: at(0.5))
        summary.seeked(at: at(5))
        summary.playerWaiting(at: at(5.1))
        summary.playerPlaying(at: at(7.1))      // 2 s after a seek: not buffering
        check(summary.bufferCount == 0, "seek wait counted as buffering")
        check(summary.events.contains { $0.type == .seekWait && $0.durationMs == 2_000 }, "seek wait not listed")

        summary.playerWaiting(at: at(20))       // long after the seek: real stall
        summary.playerPlaying(at: at(21))
        check(summary.bufferCount == 1, "stall after seek window not counted")
    }

    static func testSummaryErrorsAndEventCap() {
        var summary = PlaybackSummary(startedAt: at(0), url: "u")
        summary.playerPlaying(at: at(0.1))
        let error = PlayerErrorPayload(domain: "CoreMediaErrorDomain", code: -12938, httpStatus: 404)
        summary.recordError(error, at: at(1))
        summary.recordError(error, at: at(2))
        check(summary.error?.count == 2, "same error not merged")
        check(summary.events.filter { $0.type == .error }.count == 1, "same error listed twice")

        for index in 0..<50 { summary.seeked(at: at(3 + Double(index))) }
        check(summary.events.count == PlaybackSummary.maxEvents, "cap \(summary.events.count)")
        check(summary.events.first?.type == .start, "start dropped")
        check(summary.events.contains { $0.type == .error }, "error dropped by the cap")

        let other = PlayerErrorPayload(domain: "AVFoundationErrorDomain", code: -11800)
        summary.recordError(other, at: at(60))
        check(summary.error?.code == -11800 && summary.error?.count == 1, "different error should replace")

        summary.recordWarning("HTTP 503", at: at(61))
        summary.recordWarning("HTTP 503", at: at(62))
        check(summary.events.filter { $0.type == .warning }.count == 1, "repeated warning listed twice")
    }

    static func testSummaryWorthReporting() {
        var idle = PlaybackSummary(startedAt: at(0), url: "u")
        idle.playerPaused(at: at(10))
        check(!idle.isWorthReporting, "never-played item should be skipped")
        var asked = PlaybackSummary(startedAt: at(0), url: "u")
        asked.playerWaiting(at: at(1))
        check(asked.isWorthReporting, "startup failure must be reported")
    }

    static func testAbandonedReplacement() {
        var instant = PlaybackSummary(startedAt: at(0), url: "u")
        instant.playerWaiting(at: at(0.2))
        check(instant.isAbandonedReplacement(endedAt: at(1.5), reason: .replaced), "replaced < 2 s with no frame must be dropped")
        check(!instant.isAbandonedReplacement(endedAt: at(1.5), reason: .closed), "only a replaced item is dropped")
        check(!instant.isAbandonedReplacement(endedAt: at(5), reason: .replaced), "startup wait > 2 s must be reported")

        var failed = instant
        failed.recordError(PlayerErrorPayload(domain: "AVFoundationErrorDomain", code: -11800), at: at(1))
        check(!failed.isAbandonedReplacement(endedAt: at(1.5), reason: .replaced), "replaced < 2 s with an error must be reported")

        var watched = PlaybackSummary(startedAt: at(0), url: "u")
        watched.playerWaiting(at: at(0.1))
        watched.playerPlaying(at: at(0.5))
        check(!watched.isAbandonedReplacement(endedAt: at(1.5), reason: .replaced), "replaced after the first frame must be reported")
    }

    static func testIgnoredScreenClasses() {
        for name in ["FIRIAMCardViewController", "GADFullScreenAdViewController", "IMAAdViewController"] {
            check(AnalyticsScreenFilter.isIgnoredScreenClass(name), "\(name) should not be a screen")
        }
        for name in ["AOLVideoDetailViewController", "HomeViewController", "Gadget"] {
            check(!AnalyticsScreenFilter.isIgnoredScreenClass(name), "\(name) wrongly ignored")
        }
    }

    static func testPayloadJSON() {
        var summary = PlaybackSummary(startedAt: at(0), url: "https://x/a.m3u8", contentId: "movie_1", title: "Movie", screen: "PlayerVC", userId: "user_9")
        summary.playerPlaying(at: at(1))
        let payload = summary.payload(endedAt: at(11), reason: .ended, device: device, networkType: "WiFi")
        check(payload.watchMs == 10_000 && payload.endReason == .ended && payload.events.last?.type == .end, "payload values")
        check(summary.events.last?.type != .end, "payload must not change the running summary")

        let data = try! JSONEncoder().encode(PlayerPlaybackBatch(playbacks: [payload]))
        let json = try! JSONSerialization.jsonObject(with: data) as! [String: Any]
        check(json["schemaVersion"] as? Int == 1, "schemaVersion")
        let first = (json["playbacks"] as! [[String: Any]])[0]
        for key in ["playbackId", "deviceId", "url", "startedAt", "endedAt", "watchMs", "bufferCount", "events", "endReason", "sdkVersion"] {
            check(first[key] != nil, "JSON misses \(key)")
        }
        check(first["userId"] as? String == "user_9" && first["contentId"] as? String == "movie_1", "ids")
        check(UUID(uuidString: payload.playbackId) != nil, "playbackId must be a UUID (the backend checks it)")
        let events = first["events"] as! [[String: Any]]
        check(events.contains { $0["type"] as? String == "first_frame" }, "first_frame spelling")
    }

    // MARK: - Store

    static func playback(longBuffer: Bool = false, error: Bool = false) -> PlayerPlaybackPayload {
        var summary = PlaybackSummary(startedAt: Date(), url: "u")
        summary.playerPlaying(at: Date())
        if error { summary.recordError(PlayerErrorPayload(httpStatus: 404), at: Date()) }
        var payload = summary.payload(endedAt: Date(), reason: .ended, device: device, networkType: nil)
        if longBuffer {
            payload = PlayerPlaybackPayload(
                playbackId: payload.playbackId, userId: nil, deviceId: payload.deviceId, url: payload.url,
                startedAt: payload.startedAt, endedAt: payload.endedAt, watchMs: 1, bufferCount: 1,
                bufferTotalMs: 9_000, longestBufferMs: 9_000, events: payload.events, endReason: .ended,
                appVersion: "1", osVersion: "1", deviceModel: "m", sdkVersion: "1", isDebug: false)
        }
        return payload
    }

    static func testStoreCapKeepsProblems(_ directory: URL) {
        let store = PlayerStore(supportDirectory: directory.appendingPathComponent("cap"))
        let problem = playback(error: true)
        let slow = playback(longBuffer: true)
        store.saveFinished(problem)
        store.saveFinished(slow)
        for _ in 0..<PlayerStore.maxPendingFiles { store.saveFinished(playback()) }
        let names = Set(store.pendingFiles().map { $0.deletingPathExtension().lastPathComponent })
        check(names.count == PlayerStore.maxPendingFiles, "cap: \(names.count) files")
        check(names.contains(problem.playbackId) && names.contains(slow.playbackId), "problem playbacks dropped before healthy ones")
    }

    static func testCheckpointRecovery(_ directory: URL) {
        let store = PlayerStore(supportDirectory: directory.appendingPathComponent("checkpoints"))
        let running = playback()
        store.saveCheckpoint(running)
        store.saveCheckpoint(playback()) // overwritten by a later one in real use; here a second player
        try? Data("broken".utf8).write(to: store.activeDirectory.appendingPathComponent("bad.json"))
        check(store.pendingFiles().isEmpty, "checkpoint must not be pending yet")

        store.recoverCheckpoints()
        let recovered = store.pendingFiles().compactMap { try? JSONDecoder().decode(PlayerPlaybackPayload.self, from: Data(contentsOf: $0)) }
        check(recovered.count == 2 && recovered.allSatisfy { $0.endReason == .appKilled }, "recovery \(recovered.map(\.endReason))")
        check(recovered.allSatisfy { $0.events.last?.detail == "app_killed" }, "end event detail")
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: store.activeDirectory.path)) ?? []
        check(leftovers.isEmpty, "checkpoints left: \(leftovers)")

        let finished = playback()
        store.saveCheckpoint(finished)
        store.saveFinished(finished)
        check(!FileManager.default.fileExists(atPath: store.activeDirectory.appendingPathComponent("\(finished.playbackId).json").path),
              "finishing must remove the checkpoint")
    }

    // MARK: - Upload

    static func upload(_ store: PlayerStore, path: String) -> Bool {
        let uploader = PlayerUploader(url: URL(string: "https://mock/\(path)/player/playbacks")!, apiKey: "obs_test", session: mockSession)
        let queue = DispatchQueue(label: "test.player.upload")
        let done = DispatchSemaphore(value: 0)
        var result = false
        queue.async { uploader.uploadPending(from: store, queue: queue) { success in result = success; done.signal() } }
        check(done.wait(timeout: .now() + 10) == .success, "upload \(path) did not finish")
        return queue.sync { result }
    }

    static func testUploader(_ directory: URL) {
        for (path, kept) in [("s202", false), ("s422", false), ("s500", true), ("s429", true), ("offline", true)] {
            let store = PlayerStore(supportDirectory: directory.appendingPathComponent("upload-\(path)"))
            (0..<3).forEach { _ in store.saveFinished(playback()) }
            let success = upload(store, path: path)
            check(success == !kept, "\(path): success \(success)")
            check(store.pendingFiles().count == (kept ? 3 : 0), "\(path): \(store.pendingFiles().count) left")
        }
        _ = MockPlayerServer.takeBodies()
    }

    static func testUploaderBatches(_ directory: URL) {
        let store = PlayerStore(supportDirectory: directory.appendingPathComponent("batches"))
        (0..<45).forEach { _ in store.saveFinished(playback()) }
        _ = MockPlayerServer.takeBodies()
        check(upload(store, path: "s202"), "batch upload failed")
        let sizes = MockPlayerServer.takeBodies().map { body -> Int in
            let batch = try! JSONDecoder().decode(PlayerPlaybackBatch.self, from: body)
            return batch.playbacks.count
        }
        check(sizes == [20, 20, 5], "batch sizes \(sizes)")
    }

    static func testRetryDelay() {
        check(PlayerUploader.retryDelay(failures: 0) == 0, "no failure, no wait")
        check(PlayerUploader.retryDelay(failures: 1) == 5 && PlayerUploader.retryDelay(failures: 2) == 10, "backoff start")
        check(PlayerUploader.retryDelay(failures: 50) == 600, "backoff cap")
    }

    static func testEndpoint() {
        let url = PlayerUploader.endpoint(analyticsEndpoint: URL(string: "https://host/proxy/api/v1/analytics/events")!)
        check(url?.absoluteString == "https://host/proxy/api/v1/player/playbacks", "endpoint \(String(describing: url))")
    }

    // MARK: - User and content

    static func testUserId() {
        let defaults = UserDefaults(suiteName: "player-tests-\(UUID().uuidString)")!
        check(AnalyticsUserId.current(defaults: defaults) == nil, "guest by default")
        AnalyticsUserId.set("  user_42 ", defaults: defaults)
        check(AnalyticsUserId.current(defaults: defaults) == "user_42", "trimmed id")
        AnalyticsUserId.set(String(repeating: "a", count: 500), defaults: defaults)
        check(AnalyticsUserId.current(defaults: defaults)?.count == 200, "id not capped")
        AnalyticsUserId.set("", defaults: defaults)
        check(AnalyticsUserId.current(defaults: defaults) == nil, "empty id = logout")
        AnalyticsUserId.set(nil, defaults: defaults)
        check(AnalyticsUserId.current(defaults: defaults) == nil, "nil id = logout")
        testConfiguredUser(defaults: defaults)
    }

    /// An app may name the user only in `APIObservabilityConfiguration`.
    static func testConfiguredUser(defaults: UserDefaults) {
        let configuration = APIObservabilityConfiguration(appUserId: "config_user", appUserEmail: "a@b.co")
        func user() -> String? { AnalyticsUserId.current(defaults: defaults, configuration: configuration) }
        func email() -> String? { AnalyticsUserId.currentEmail(defaults: defaults, configuration: configuration) }
        check(user() == "config_user" && email() == "a@b.co", "the configuration's user")
        AnalyticsUserId.set("user_42", defaults: defaults)
        check(user() == "user_42" && email() == nil, "setUserId wins, without the other user's email")
        AnalyticsUserId.set(nil, defaults: defaults)
        APIObservability.shared.isUserLoggedOut = true
        check(user() == nil && email() == nil, "logged out = guest, although the configuration has a user")
        APIObservability.shared.start(configuration: APIObservabilityConfiguration(enabled: false))
        check(user() == "config_user", "a new start uses its configuration's user again")
        APIObservability.shared.stop()
    }

    static func testContentTags() {
        let player = AVPlayer()
        PlayerContent.set(PlayerContent(id: " movie_7 ", title: ""), on: player)
        let item = AVPlayerItem(url: URL(fileURLWithPath: "/tmp/a.mp4"))
        check(PlayerContent.of(item: item, player: player) == PlayerContent(id: "movie_7", title: nil), "pending tag")
        let next = AVPlayerItem(url: URL(fileURLWithPath: "/tmp/b.mp4"))
        check(PlayerContent.of(item: next, player: player) == nil, "pending tag reused for the next item")
        check(PlayerContent.of(item: item, player: player)?.id == "movie_7", "tag moved to item")
    }

    // MARK: - Live AVPlayer

    /// 1 s of silent 8 kHz mono WAV: real media that AVPlayer plays without network.
    static func writeSilentWAV(to url: URL) throws {
        let samples = 8_000
        var data = Data()
        func append<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        data.append(contentsOf: Array("RIFF".utf8)); append(UInt32(36 + samples * 2))
        data.append(contentsOf: Array("WAVEfmt ".utf8)); append(UInt32(16)); append(UInt16(1)); append(UInt16(1))
        append(UInt32(8_000)); append(UInt32(16_000)); append(UInt16(2)); append(UInt16(16))
        data.append(contentsOf: Array("data".utf8)); append(UInt32(samples * 2))
        data.append(Data(count: samples * 2))
        try data.write(to: url)
    }

    static func startMonitor(_ directory: URL) -> (PlayerMonitor, PlayerStore) {
        let support = directory.appendingPathComponent("live-\(UUID().uuidString)")
        let monitor = PlayerMonitor()
        // s500: uploads fail, so finished playbacks stay on disk for the test to read.
        monitor.start(.init(apiKey: "obs_test", url: URL(string: "https://mock/s500/player/playbacks")!,
                            device: device, supportDirectory: support, screenName: { "PlayerScreen" }, session: mockSession))
        return (monitor, PlayerStore(supportDirectory: support))
    }

    /// Waits (running the main run loop, where AVPlayer delivers KVO) for a finished playback.
    static func waitForPlayback(_ monitor: PlayerMonitor, _ store: PlayerStore, seconds: Double) -> PlayerPlaybackPayload? {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            monitor.waitUntilIdle()
            if let file = store.pendingFiles().first, let data = try? Data(contentsOf: file) {
                return try? JSONDecoder().decode(PlayerPlaybackPayload.self, from: data)
            }
        }
        return nil
    }

    static func testLivePlayback(_ directory: URL) throws {
        let wav = directory.appendingPathComponent("silence.wav")
        try writeSilentWAV(to: wav)
        let (monitor, store) = startMonitor(directory)
        let player = AVPlayer(url: wav)
        player.isMuted = true
        APIAnalyticsTestHooks.setContent(player, id: "wav_1", title: "Silence")
        monitor.track(player)
        monitor.track(player) // a second call must not add a second observer
        player.play()

        guard let result = waitForPlayback(monitor, store, seconds: 10) else {
            return check(false, "live: no playback finished within 10 s")
        }
        check(result.endReason == .ended, "live: end reason \(result.endReason)")
        check(result.watchMs >= 500 && result.watchMs <= 3_000, "live: watch \(result.watchMs)")
        check(result.startupMs != nil, "live: no startup time")
        check(result.contentId == "wav_1" && result.title == "Silence", "live: content tag lost")
        check(result.url == "file:///silence.wav" && result.screen == "PlayerScreen", "live: url/screen \(result.url) \(String(describing: result.screen))")
        check(result.error == nil, "live: unexpected error \(String(describing: result.error))")
        check(store.pendingFiles().count == 1, "live: one playback expected, got \(store.pendingFiles().count)")
    }

    static func testLiveFailure(_ directory: URL) throws {
        let broken = directory.appendingPathComponent("not-media.mp4")
        try Data("this is not a video".utf8).write(to: broken)
        let (monitor, store) = startMonitor(directory)
        let player = AVPlayer(url: broken)
        monitor.track(player)
        player.play()

        guard let result = waitForPlayback(monitor, store, seconds: 10) else {
            return check(false, "live failure: no playback finished within 10 s")
        }
        check(result.endReason == .error && result.error != nil, "live failure: \(result.endReason) \(String(describing: result.error))")
        check(result.error?.domain != nil, "live failure: error without domain")
        print("  live failure captured: \(result.error?.domain ?? "") \(result.error?.code ?? 0) \(result.error?.message ?? "")")
    }
}

extension PlayerTests {
    /// A player started only with playImmediately(atRate:) (no play(), no rate setter)
    /// is still found by the hooks and reported.
    static func testLivePlayImmediately(_ directory: URL) throws {
        let wav = directory.appendingPathComponent("silence-immediate.wav")
        try writeSilentWAV(to: wav)
        // Made before the shared monitor starts, so creating it and setting its item track nothing:
        // only the playImmediately call below can.
        let player = AVPlayer(url: wav)
        player.isMuted = true
        let support = directory.appendingPathComponent("shared-\(UUID().uuidString)")
        PlayerMonitor.shared.start(.init(apiKey: "obs_test", url: URL(string: "https://mock/s500/player/playbacks")!,
                                         device: device, supportDirectory: support, screenName: { "PlayerScreen" }, session: mockSession))
        let store = PlayerStore(supportDirectory: support)
        player.playImmediately(atRate: 1)

        guard let result = waitForPlayback(PlayerMonitor.shared, store, seconds: 10) else {
            return check(false, "playImmediately: no playback finished within 10 s")
        }
        check(result.endReason == .ended && result.url == "file:///silence-immediate.wav", "playImmediately: \(result.endReason) \(result.url)")
    }
}

/// `APIAnalytics` is not compiled into this test, so tag the content directly,
/// the same way `setPlayerContent` does.
enum APIAnalyticsTestHooks {
    static func setContent(_ player: AVPlayer, id: String, title: String) {
        PlayerContent.set(PlayerContent(id: id, title: title), on: player)
    }
}
